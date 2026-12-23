#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include "audio/out/ao_avfoundation_iec.h"

#define MP_TIME_MS_TO_NS(x) ((int64_t)(x) * 1000000LL)
#define MP_TIME_S_TO_NS(x) ((int64_t)(x) * 1000000000LL)
#define MPMAX(a, b) ((a) > (b) ? (a) : (b))
#define MPMIN(a, b) ((a) < (b) ? (a) : (b))
#define MPCLAMP(x, low, high) ((x) < (low) ? (low) : (x) > (high) ? (high) : (x))
#define MP_WARN(...) ((void)0)
#define MP_VERBOSE(...) ((void)0)
#define MP_ERR(...) ((void)0)
#define MP_TRACE(...) ((void)0)
#define mp_mutex_lock pthread_mutex_lock
#define mp_mutex_unlock pthread_mutex_unlock
typedef pthread_mutex_t mp_mutex;
typedef pthread_cond_t mp_cond;
typedef pthread_t mp_thread;
struct mp_pcm_state {
    double delay;
};
static int64_t now;
static int64_t mp_time_ns(void) { return now; }

// Only platform observations and AO event delivery are simulated. policy.h
// contains the current patched production functions, extracted by run.py.
@interface TestItem : NSObject
@property AVPlayerItemStatus status;
@property(retain) NSError *error;
@property CMTimebaseRef timebase;
@property CMTime observedTime;
@property int seeks;
@property BOOL canPlaySlowForward;
- (CMTime)currentTime;
- (void)seekToTime:(CMTime)time completionHandler:(void (^)(BOOL))completion;
@end
@implementation TestItem
- (CMTime)currentTime {
    return self.observedTime;
}
- (void)seekToTime:(CMTime)time completionHandler:(void (^)(BOOL))completion {
    (void)time;
    (void)completion;
    self.seeks++;
}
- (void)dealloc {
    [_error release];
    [super dealloc];
}
@end

@interface TestPlayer : NSObject
@property(nonatomic) float rate;
@property float volume;
@property BOOL muted;
@property(retain) NSError *error;
@property AVPlayerTimeControlStatus timeControlStatus;
@property int hostTimedRates;
@end
// How long the player takes to accept a rate.
static int64_t rate_call_ns;
@implementation TestPlayer
- (void)setRate:(float)rate {
    _rate = rate;
    now += rate_call_ns;
}
- (void)setRate:(float)rate time:(CMTime)itemTime atHostTime:(CMTime)hostClockTime {
    (void)itemTime;
    (void)hostClockTime;
    self.rate = rate;
    self.hostTimedRates++;
}
- (void)dealloc {
    [_error release];
    [super dealloc];
}
@end

// What the player asks the output's resource for.
@interface TestInformationRequest : NSObject
@property(copy) NSString *contentType;
@property long long contentLength;
@property BOOL byteRangeAccessSupported;
@end
@implementation TestInformationRequest
- (void)dealloc {
    [_contentType release];
    [super dealloc];
}
@end
@interface TestDataRequest : NSObject
@property long long requestedOffset, currentOffset;
@property NSInteger requestedLength;
@property BOOL requestsAllDataToEndOfResource;
@property(retain) NSMutableData *received;
- (void)respondWithData:(NSData *)data;
@end
@implementation TestDataRequest
- (void)respondWithData:(NSData *)data {
    [self.received appendData:data];
    self.currentOffset += data.length;
}
- (void)dealloc {
    [_received release];
    [super dealloc];
}
@end
@interface TestLoadingRequest : NSObject
@property BOOL finished, cancelled;
@property(retain) TestInformationRequest *contentInformationRequest;
@property(retain) TestDataRequest *dataRequest;
@property(retain) NSError *error;
- (void)finishLoading;
- (void)finishLoadingWithError:(NSError *)error;
@end
@implementation TestLoadingRequest
- (void)finishLoading {
    self.finished = YES;
}
- (void)finishLoadingWithError:(NSError *)error {
    self.finished = YES;
    self.error = error;
}
- (void)dealloc {
    [_contentInformationRequest release];
    [_dataRequest release];
    [_error release];
    [super dealloc];
}
@end
@interface TestLoader : NSObject {
  @public
    NSMutableArray *requests;
}
@end
@implementation TestLoader
@end
#define AVAssetResourceLoadingRequest TestLoadingRequest
#define AVAssetResourceLoadingContentInformationRequest TestInformationRequest
#define AVAssetResourceLoadingDataRequest TestDataRequest

struct priv {
    TestItem *item;
    TestPlayer *player;
    bool spdif_reload_requested, timer_idle, avp_gain_warned, avp_muted;
    float avp_volume;
    bool avp_playing, avp_eof, avp_rate_applied, avp_start_seeked;
    int64_t es_pts, avp_start_deadline, avp_last_position, avp_last_progress;
    int64_t avp_primed_pts, avp_lead_ns;
    int spdif_rate, stash_len, stash_size, es_len, es_size;
    uint8_t *es_buf;
    TestLoader *loader;
    const char *spdif_uti;
    int64_t avp_info_deadline;
    bool avp_bounded_length, avp_eof_response;
    int64_t es_served_until, es_head;
    int64_t avp_eof_parked_since, avp_eof_parked_position, avp_eof_parked_end;
    double speed;
};
struct ao {
    struct priv *priv;
    _Atomic float gain;
    int fallback_requests, stopped_clocks, speed_changes;
    struct buffer_state *buffer_state;
    bool device_clock;
};
static void avp_timer_idle(struct priv *p) { p->timer_idle = true; }
static void ao_request_pcm_fallback(struct ao *ao) { ao->fallback_requests++; }
static void ao_update_streaming_clock(struct ao *ao, int64_t delay, double rate, bool playing) {
    assert(delay == 0 && rate == 0 && !playing);
    ao->stopped_clocks++;
}
// The engine's own clock of the output.
#include "clock.h"
#define ao_output_speed_changed(ao, ...) ((ao)->speed_changes++, ao_output_speed_changed(ao, __VA_ARGS__))
#include "policy.h"

static struct priv state(void) {
    TestItem *item = [[[TestItem alloc] init] autorelease];
    item.observedTime = kCMTimeZero;
    item.status = AVPlayerItemStatusReadyToPlay;
    TestPlayer *player = [[[TestPlayer alloc] init] autorelease];
    player.timeControlStatus = AVPlayerTimeControlStatusPaused;
    return (struct priv){.item = item, .player = player, .avp_volume = 1, .spdif_rate = 48000, .avp_lead_ns = MP_TIME_S_TO_NS(5), .speed = 1};
}

static struct buffer_state clock_state(void) {
    return (struct buffer_state){.lock = PTHREAD_MUTEX_INITIALIZER, .wakeup = PTHREAD_COND_INITIALIZER, .playing = true, .output_speed = 1};
}

static void test_iec(void) {
    uint8_t data[24576] = {0x72, 0xf8, 0x1f, 0x4e};
    for (int codec = 0; codec < 2; codec++) {
        int type = codec ? 0x15 : 1, period = codec ? 24576 : 6144;
        data[4] = type;
        int encoded = codec ? 100 : 800;
        data[6] = encoded & 255;
        data[7] = encoded >> 8;
        data[8] = 0x77;
        data[9] = 0x0b;
        int payload = -1;
        for (int size = 0; size < period; size++)
            assert(avfoundation_iec_payload(data, size, type, period, &payload) == 0);
        assert(avfoundation_iec_payload(data, period, type, period, &payload) == 1 && payload == 100);
        data[4] |= 0x80;
        assert(avfoundation_iec_payload(data, period, type, period, &payload) == -1);
        data[4] = type;
        data[8] = 0;
        assert(avfoundation_iec_payload(data, period, type, period, &payload) == -1);
        data[8] = 0x77;
        for (int length = 0; length <= 65535; length++) {
            data[6] = length & 255;
            data[7] = length >> 8;
            int decoded = codec ? length : length / 8;
            bool valid = (codec || length % 8 == 0) && decoded >= 8 && !(decoded & 1) && decoded <= period - 8;
            assert(avfoundation_iec_payload(data, period, type, period, &payload) == (valid ? 1 : -1));
        }
        assert(avfoundation_iec_payload(data, -1, type, period, &payload) == -1);
        assert(avfoundation_iec_payload(data, period, type, period - 1, &payload) == -1);
    }
}

static void test_ranges(void) {
    int64_t end = 0;
    assert(!avfoundation_request_end(-1, 0, false, &end));
    assert(!avfoundation_request_end(0, -1, false, &end));
    assert(!avfoundation_request_end(INT64_MAX, 1, false, &end));
    assert(avfoundation_request_end(INT64_MAX - 1, 1, false, &end) && end == INT64_MAX);
    assert(avfoundation_request_end(100, -1, true, &end) && end == INT64_MAX);
    assert(avfoundation_request_end(0, 0, false, &end) && end == 0);
}

static TestLoadingRequest *loading_request(struct priv *p, NSInteger length) {
    TestLoadingRequest *request = [[[TestLoadingRequest alloc] init] autorelease];
    request.dataRequest = [[[TestDataRequest alloc] init] autorelease];
    request.dataRequest.requestedLength = length;
    request.dataRequest.requestsAllDataToEndOfResource = length > 2;
    request.dataRequest.received = [NSMutableData data];
    [p->loader->requests addObject:request];
    return request;
}

// The player reads two bytes first and comes back for all of them later. The
// startup lead of a high bit rate is more than the history kept while playing,
// so nothing goes before the clock runs.
static void test_startup_window(void) {
    enum { written = 3 << 20, history = 2 << 20 };
    struct priv p = state();
    struct ao a = {.priv = &p};
    p.loader = [[[TestLoader alloc] init] autorelease];
    p.loader->requests = [NSMutableArray array];
    p.es_size = written + (1 << 20);
    p.es_buf = malloc(p.es_size);
    for (int i = 0; i < written; i++)
        p.es_buf[i] = i >> 12;
    p.es_len = written;
    p.stash_size = 1;
    p.avp_start_deadline = MP_TIME_S_TO_NS(1);

    TestLoadingRequest *first = loading_request(&p, 2);
    avp_serve_requests(&a);
    assert(first.finished && !first.error && first.dataRequest.received.length == 2);
    TestLoadingRequest *all = loading_request(&p, INT32_MAX);
    avp_serve_requests(&a);
    assert(!all.finished && all.dataRequest.received.length == written);
    assert(!memcmp(all.dataRequest.received.bytes, p.es_buf, written));

    // Playing, only the history stays, and it stays in place.
    p.avp_start_deadline = -1;
    avp_serve_requests(&a);
    assert(p.es_head == written - history && p.es_len == history);
    assert(p.es_buf[0] == (uint8_t)(p.es_head >> 12) && p.es_buf[history - 1] == (uint8_t)((written - 1) >> 12));
    free(p.es_buf);
}

static void test_clock(void) {
    struct priv p = state();
    struct ao a = {.priv = &p, .gain = 1};
    p.es_pts = MP_TIME_S_TO_NS(4200);
    p.item.observedTime = CMTimeMake(MP_TIME_S_TO_NS(4199), 1000000000);
    assert(avp_current_time_ns(&a) == MP_TIME_S_TO_NS(4199));
    p.item.observedTime = CMTimeMake(MP_TIME_S_TO_NS(4300), 1000000000);
    assert(avp_current_time_ns(&a) == p.es_pts);
    p.item.observedTime = CMTimeMake(-1, 1);
    assert(avp_current_time_ns(&a) == 0);
    p.item.observedTime = kCMTimeInvalid;
    assert(avp_current_time_ns(&a) == 0);
    p.item = nil;
    assert(avp_current_time_ns(&a) == 0);
}

static void test_startup(void) {
    struct priv p = state();
    struct ao a = {.priv = &p, .gain = 1};
    now = MP_TIME_S_TO_NS(1);
    avp_update_transport(&a);
    assert(!p.avp_rate_applied);
    p.avp_playing = true;
    avp_update_transport(&a);
    assert(!p.avp_rate_applied);
    p.es_pts = MP_TIME_S_TO_NS(10);
    avp_update_transport(&a);
    assert(p.avp_rate_applied && p.player.rate == 1);
    now += AVP_START_GRACE_NS + 1;
    avp_update_transport(&a);
    assert(p.item.seeks == 1 && !a.fallback_requests);
    now += AVP_START_GRACE_NS + 1;
    avp_update_transport(&a);
    assert(a.fallback_requests == 1 && a.stopped_clocks == 1 && p.timer_idle && p.player.rate == 0);
    avp_update_transport(&a);
    assert(a.fallback_requests == 1);
    struct priv slow = state();
    struct ao b = {.priv = &slow, .gain = 1};
    slow.avp_playing = true;
    slow.es_pts = AVP_START_MIN_NS;
    avp_update_transport(&b);
    now += AVP_START_GRACE_NS + 1;
    slow.es_pts += AVP_START_MIN_NS;
    avp_update_transport(&b);
    assert(!b.fallback_requests && slow.item.seeks == 0);
    slow.item.observedTime = CMTimeMake(1, 2);
    avp_update_transport(&b);
    assert(slow.avp_start_deadline < 0 && slow.avp_last_position == 500000000);
}

static void test_stalls(void) {
    for (int eof = 0; eof < 2; eof++) {
        struct priv p = state();
        struct ao a = {.priv = &p, .gain = 1};
        p.avp_playing = p.avp_rate_applied = true;
        p.avp_eof = eof;
        p.avp_start_deadline = -1;
        p.es_pts = MP_TIME_S_TO_NS(4200);
        p.item.observedTime = CMTimeMake(4190, 1);
        now = MP_TIME_S_TO_NS(5000);
        avp_update_transport(&a);
        now += MP_TIME_S_TO_NS(eof ? 2 : 10);
        avp_update_transport(&a);
        assert(!a.fallback_requests);
        now++;
        avp_update_transport(&a);
        assert(a.fallback_requests == 1);
    }
    struct priv p = state();
    struct ao a = {.priv = &p, .gain = 1};
    p.avp_playing = p.avp_rate_applied = true;
    p.avp_start_deadline = -1;
    p.es_pts = MP_TIME_S_TO_NS(1);
    p.item.observedTime = CMTimeMake(1, 1);
    now += MP_TIME_S_TO_NS(100);
    avp_update_transport(&a);
    assert(!a.fallback_requests); // Source underrun is not a decoder stall.
}

static void test_tail(void) {
    struct priv p = state();
    struct ao a = {.priv = &p, .gain = 1};
    p.avp_playing = p.avp_bounded_length = p.avp_eof = p.avp_eof_response = true;
    p.avp_start_deadline = -1;
    p.avp_last_position = MP_TIME_S_TO_NS(1);
    p.es_pts = MP_TIME_S_TO_NS(1) + MP_TIME_MS_TO_NS(98);
    p.es_len = 1000;
    p.es_served_until = 1000;
    int64_t position = MP_TIME_S_TO_NS(1);
    now = MP_TIME_S_TO_NS(1);
    assert(!avp_stream_tail_drained(&a, position, 0, true));
    now += AVP_EOF_SETTLE_NS - 1;
    assert(!avp_stream_tail_drained(&a, position, 0, true));
    now++;
    assert(avp_stream_tail_drained(&a, position, 0, true));
    assert(!avp_stream_tail_drained(&a, position, 1, true));
    assert(!p.avp_eof_parked_since);
    assert(!avp_stream_tail_drained(&a, position, 0, false));
    p.avp_eof = false;
    assert(!avp_stream_tail_drained(&a, position, 0, true));
    p.avp_eof = true;
    p.es_served_until--;
    assert(!avp_stream_tail_drained(&a, position, 0, true));
    p.es_served_until++;
    p.stash_len = 1;
    assert(!avp_stream_tail_drained(&a, position, 0, true));
    p.stash_len = 0;
    p.avp_playing = false;
    assert(!avp_stream_tail_drained(&a, position, 0, true));
    p.avp_playing = true;
    p.es_pts += MP_TIME_S_TO_NS(1);
    assert(!avp_stream_tail_drained(&a, position, 0, true));
    p.es_pts -= MP_TIME_S_TO_NS(1);
    p.item.status = AVPlayerItemStatusFailed;
    assert(!avp_stream_tail_drained(&a, position, 0, true));
    p.item.status = AVPlayerItemStatusReadyToPlay;
    assert(!avp_stream_tail_drained(&a, position, 0, true));
    now += AVP_EOF_SETTLE_NS;
    assert(!avp_stream_tail_drained(&a, position + 1, 0, true)); // Movement rearms settlement.
}

static void test_volume(void) {
    struct priv p = state(), q = state();
    struct ao a = {.priv = &p, .gain = 0.5}, b = {.priv = &q, .gain = 1};
    p.avp_volume = 0.5;
    avp_apply_volume(&a);
    avp_apply_volume(&b);
    assert(p.player.volume == 0.25 && q.player.volume == 1);
    atomic_store(&a.gain, 3);
    avp_apply_volume(&a);
    assert(p.player.volume == 1 && p.avp_gain_warned);
    float invalid[] = {NAN, INFINITY, -1, 0};
    for (unsigned i = 0; i < sizeof(invalid) / sizeof(*invalid); i++) {
        atomic_store(&a.gain, invalid[i]);
        avp_apply_volume(&a);
        assert(p.player.muted && p.player.volume == 0 && !q.player.muted);
    }
    atomic_store(&a.gain, 1);
    p.avp_muted = true;
    avp_apply_volume(&a);
    assert(p.player.muted && !q.player.muted);
}

static void test_speed(void) {
    struct priv p = state();
    struct buffer_state buffer = clock_state();
    struct ao a = {.priv = &p, .gain = 1, .buffer_state = &buffer, .device_clock = true};
    now = MP_TIME_S_TO_NS(1);
    // Before the stream starts, a speed waits for the first rate.
    avp_set_speed(&a, 1.5);
    assert(p.speed == 1.5 && a.speed_changes == 1 && buffer.output_speed == 1.5 && p.player.rate == 0);
    p.avp_playing = true;
    p.es_pts = MP_TIME_S_TO_NS(10);
    avp_update_transport(&a);
    assert(p.avp_rate_applied && p.player.rate == 1.5f && !p.player.hostTimedRates);
    // While the item primes, its clock has not started. A rate at a host time
    // would start it before the sound is loaded.
    avp_set_speed(&a, 1.25);
    assert(p.avp_start_deadline >= 0 && p.player.rate == 1.25f && !p.player.hostTimedRates && a.speed_changes == 2);
    // Once the clock runs, the same item goes on at the new speed. A rate at
    // a host time would sometimes stop its sound and clock for five seconds.
    p.item.observedTime = CMTimeMake(1, 2);
    avp_update_transport(&a);
    assert(p.avp_start_deadline < 0);
    avp_set_speed(&a, 1.5);
    assert(p.player.rate == 1.5f && !p.player.hostTimedRates && a.speed_changes == 3 && !p.item.seeks && !a.fallback_requests);
    // Below speed 1 only an item that plays slow forward keeps going.
    p.item.canPlaySlowForward = YES;
    avp_set_speed(&a, 0.75);
    avp_update_transport(&a);
    assert(p.player.rate == 0.75f && !a.fallback_requests);
    p.item.canPlaySlowForward = NO;
    avp_update_transport(&a);
    assert(a.fallback_requests == 1 && a.stopped_clocks == 1 && p.player.rate == 0);
    // Once PCM is requested, a speed no longer starts the player.
    avp_set_speed(&a, 1.5);
    assert(p.player.rate == 0 && buffer.output_speed == 1.5);
}

// The player goes on at the new rate from the call on, and the call returns
// later. What the engine reckons is right from the call on.
static void test_speed_change_instant(void) {
    struct priv p = state();
    struct buffer_state buffer = clock_state();
    struct ao a = {.priv = &p, .gain = 1, .buffer_state = &buffer, .device_clock = true};
    now = MP_TIME_S_TO_NS(1);
    p.avp_playing = p.avp_rate_applied = true;
    p.avp_start_deadline = -1;
    buffer.device_delay_ns = MP_TIME_S_TO_NS(2);
    buffer.device_clock_time_ns = now;
    buffer.device_clock_rate = 1;
    rate_call_ns = MP_TIME_MS_TO_NS(80);
    avp_set_speed(&a, 0.5);
    rate_call_ns = 0;
    assert(!p.player.hostTimedRates && now == MP_TIME_S_TO_NS(1) + MP_TIME_MS_TO_NS(80));
    // Two seconds after the change, one of the two queued has played.
    assert(device_clock_delay(&buffer, MP_TIME_S_TO_NS(3)) == MP_TIME_S_TO_NS(1));
}

int main(void) {
    @autoreleasepool {
        test_iec();
        test_ranges();
        test_clock();
        test_startup();
        test_startup_window();
        test_stalls();
        test_tail();
        test_volume();
        test_speed();
        test_speed_change_instant();
    }
    puts("Native audio: 10 production-policy checks passed with ASan/UBSan");
    return 0;
}
