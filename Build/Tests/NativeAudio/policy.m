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
#define MP_VERBOSE(ao, ...) ((void)(ao), (void)(0 && printf(__VA_ARGS__)))
#define MP_ERR(...) ((void)0)
#define MP_TRACE(...) ((void)0)
#define mp_mutex_lock pthread_mutex_lock
#define mp_mutex_unlock pthread_mutex_unlock
#define mp_mutex_trylock pthread_mutex_trylock
#define mp_cond_broadcast pthread_cond_broadcast
#define mp_assert assert
#define TA_FREEP(pointer) ((void)(*(pointer) = NULL))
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
    int64_t speed_changed_ns, pulled_samples, es_dropped_ns;
};
struct ao;
struct ao_driver {
    bool write;
    void (*start)(struct ao *ao);
    void (*reset)(struct ao *ao);
    bool (*set_pause)(struct ao *ao, bool paused);
};
struct ao {
    struct priv *priv;
    _Atomic float gain;
    int fallback_requests, stopped_clocks, speed_changes;
    struct buffer_state *buffer_state;
    const struct ao_driver *driver;
    bool device_clock, stream_silence, untimed;
    int samplerate;
    void (*wakeup_cb)(void *context);
    void *wakeup_ctx;
};
static void avp_timer_idle(struct priv *p) { p->timer_idle = true; }
static void ao_request_pcm_fallback(struct ao *ao) { ao->fallback_requests++; }
// The engine's own clock of the output, and the calls that start, pause and
// reset it.
#include "clock.h"
static int read_buffer(struct ao *ao, void **data, int samples, bool *eof, bool pad_silence) {
    (void)ao;
    (void)data;
    (void)pad_silence;
    *eof = false;
    return samples;
}
static void get_dev_state(struct ao *ao, struct mp_pcm_state *state) {
    (void)ao;
    (void)state;
    assert(false);
}
static void ao_drain(struct ao *ao) {
    (void)ao;
    assert(false);
}
static void ao_wakeup(struct ao *ao) { (void)ao; }
static void mp_async_queue_reset(struct mp_async_queue *queue) { (void)queue; }
static void mp_async_queue_resume_reading(struct mp_async_queue *queue) { (void)queue; }
static void mp_filter_reset(struct mp_filter *filter) { (void)filter; }
#include "read.h"
#include "device.h"
static void stop_or_update_clock(struct ao *ao, int64_t delay, double rate, bool playing) {
    if (!playing) {
        assert(delay == 0 && (rate == 0 || ao->wakeup_cb));
        ao->stopped_clocks++;
    }
    if (ao->wakeup_cb)
        ao_update_streaming_clock(ao, delay, rate, playing);
}
#define ao_update_streaming_clock stop_or_update_clock
#define ao_output_speed_changed(ao, ...) ((ao)->speed_changes++, ao_output_speed_changed(ao, __VA_ARGS__))
// What the player's own clock says.
static CMTime player_place(void);
static double player_rate(void);
#define CMTimebaseGetTime(timebase) ((void)(timebase), player_place())
#define CMTimebaseGetEffectiveRate(timebase) ((void)(timebase), player_rate())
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

// The engine's clock and the player's own, side by side, millisecond by
// millisecond. The output passes the player's clock on every 50 ms.
struct clocks {
    struct priv p;
    struct buffer_state buffer;
    struct ao ao;
    // The player's own clock: where it is in seconds, how fast it goes, up to
    // which instant that is reckoned.
    double position, rate;
    int64_t reckoned_ns;
    // After a change it stands until an instant, then goes on `leap` seconds
    // from there at the rate `next`. Until another instant it reads no rate.
    int64_t stands_until_ns, reads_none_until_ns;
    double leap, next;
    // Asked while it stands, it answers at once, or only when the stand ends
    // or after `latest_ms`: then with the place it had when asked, or with the
    // one it has by then.
    enum { AT_ONCE, LATE_AS_ASKED, LATE_AS_ANSWERED } answers;
    int latest_ms;
    int primes_ms;             // it stands that long after a play, without a rate
    double shown, moved, flat; // the engine's clock, in seconds
    double ahead;              // the furthest it was ahead of the player's
    int64_t publish_ns;
    bool stands; // it may stand
};
static struct clocks *running;
static void clocks_wake(void *context) { (void)context; }
static void clocks_reckon(struct clocks *c) {
    while (c->reckoned_ns < now) {
        int64_t to = now;
        if (c->stands_until_ns > c->reckoned_ns) {
            to = MPMIN(now, c->stands_until_ns);
            if (to == c->stands_until_ns) {
                c->position += c->leap;
                c->rate = c->next;
            }
        } else {
            c->position += c->rate * (to - c->reckoned_ns) / 1e9;
        }
        c->reckoned_ns = to;
    }
}
static CMTime player_place(void) {
    struct clocks *c = running;
    clocks_reckon(c);
    double place = c->position;
    if (c->answers != AT_ONCE && now < c->stands_until_ns) {
        now = MPMIN(c->stands_until_ns, now + MP_TIME_MS_TO_NS(c->latest_ms));
        clocks_reckon(c);
        if (c->answers == LATE_AS_ANSWERED)
            place = c->position;
    }
    return CMTimeMake(llrint(place * 1e9), 1000000000);
}
static double player_rate(void) {
    struct clocks *c = running;
    return now < c->reads_none_until_ns ? 0 : now < c->stands_until_ns ? c->next : c->rate;
}
static double clocks_shown(struct clocks *c) {
    double written = (double)c->p.pulled_samples / c->ao.samplerate;
    return written - device_clock_delay(&c->buffer, now) / 1e9;
}
static void clocks_read(struct clocks *c, int samples) {
    void *data[1] = {NULL};
    assert(ao_read_data(&c->ao, data, samples, 0, NULL, false, true) == samples);
    c->p.pulled_samples += samples;
    c->p.es_pts += samples * MP_TIME_S_TO_NS(1) / c->ao.samplerate;
}
static void clocks_place(struct clocks *c, double position, double rate) {
    c->position = position;
    c->rate = rate;
    c->reckoned_ns = now;
    c->stands_until_ns = c->reads_none_until_ns = 0;
}
// A new start of the output has a new item, whose clock begins at zero.
static void clocks_start(struct ao *ao) {
    struct clocks *c = running;
    assert(ao == &c->ao);
    c->p.pulled_samples = c->p.es_pts = 0;
    clocks_place(c, 0, 0);
    c->p.avp_playing = true;
    clocks_read(c, 5 * ao->samplerate);
    avp_publish_clock(ao);
}
static void clocks_reset(struct ao *ao) { stop_or_update_clock(ao, 0, 0, false); }
static bool clocks_pause(struct ao *ao, bool paused) {
    struct clocks *c = running;
    c->p.avp_playing = !paused;
    clocks_reckon(c);
    clocks_place(c, c->position, paused || c->primes_ms ? 0 : c->p.speed);
    if (!paused && c->primes_ms) {
        c->stands_until_ns = c->reads_none_until_ns = now + MP_TIME_MS_TO_NS(c->primes_ms);
        c->leap = 0;
        c->next = c->p.speed;
    }
    avp_publish_clock(ao);
    return true;
}
static const struct ao_driver clocks_driver = {.start = clocks_start, .reset = clocks_reset, .set_pause = clocks_pause};
static void clocks_init(struct clocks *c, double speed) {
    *c = (struct clocks){.p = state(), .buffer = clock_state(), .latest_ms = 80};
    c->ao = (struct ao){.priv = &c->p,
                        .gain = 1,
                        .buffer_state = &c->buffer,
                        .driver = &clocks_driver,
                        .device_clock = true,
                        .samplerate = 48000,
                        .wakeup_cb = clocks_wake};
    c->p.item.timebase = (CMTimebaseRef)kCFNull;
    c->buffer.streaming = true;
    running = c;
    now = MP_TIME_S_TO_NS(1000);
    clocks_start(&c->ao);
    clocks_read(c, 295 * c->ao.samplerate);
    c->p.avp_rate_applied = true;
    c->p.avp_start_deadline = -1;
    avp_set_speed(&c->ao, speed);
    clocks_place(c, 10, speed);
    avp_publish_clock(&c->ao);
    c->shown = clocks_shown(c);
    c->moved = now / 1e9;
}
// One picture of 24 a second, in the harness's steps of a millisecond.
static const double one_picture = 0.042;
static void clocks_look(struct clocks *c) {
    double shown = clocks_shown(c);
    if (shown < c->shown - 1e-8) {
        printf("the engine's clock went back %.1f ms\n", (c->shown - shown) * 1000);
        assert(!"the engine's clock went back");
    }
    if (shown > c->shown + 1e-8)
        c->moved = now / 1e9;
    c->flat = fmax(c->flat, now / 1e9 - c->moved);
    if (!c->stands && now / 1e9 - c->moved > one_picture) {
        printf("the engine's clock stood %.0f ms\n", now / 1e6 - c->moved * 1000);
        assert(!"the engine's clock stood");
    }
    c->shown = shown;
    clocks_reckon(c);
    c->ahead = fmax(c->ahead, shown - c->position);
}
static void clocks_run(struct clocks *c, int milliseconds) {
    for (int64_t end = now + MP_TIME_MS_TO_NS(milliseconds); now < end;) {
        now += MP_TIME_MS_TO_NS(1);
        if (now >= c->publish_ns) {
            avp_publish_clock(&c->ao);
            c->publish_ns = now + MP_TIME_MS_TO_NS(50);
        }
        clocks_look(c);
    }
    clocks_reckon(c);
}
static bool clocks_agree(struct clocks *c) { return fabs(c->shown - c->position) < 1e-6; }
static void clocks_change(struct clocks *c, double speed, int stands_ms, int reads_none_ms, int leap_ms) {
    clocks_reckon(c);
    avp_set_speed(&c->ao, speed);
    c->stands_until_ns = now + MP_TIME_MS_TO_NS(stands_ms);
    c->reads_none_until_ns = now + MP_TIME_MS_TO_NS(reads_none_ms);
    c->leap = leap_ms / 1000.0;
    c->next = speed;
}

// Changes of speed as the player's own clock was seen to take them: it stands
// for a while, reads the new rate or none meanwhile, and goes on from before
// or after the place where it stood.
static const struct {
    double from, to;
    int stands_ms, reads_none_ms, leap_ms;
} changes[] = {
    {1.5, 1, 66, 0, 94}, {1.5, 1, 66, 109, 94}, {1, 0.5, 74, 0, 55},   {1.25, 1, 62, 86, 60}, {2, 1, 58, 0, 117},    {1, 0.5, 70, 90, 0},
    {1, 2, 58, 0, -98},  {1, 2, 58, 110, -98},  {1, 1.25, 52, 0, -10}, {1, 1.5, 56, 93, -33}, {0.5, 1, 62, 88, -29}, {2, 0.5, 60, 0, 0},
};
static const size_t change_count = sizeof(changes) / sizeof(changes[0]);
static void test_speed_clock(void) {
    for (size_t i = 0; i < change_count; i++) {
        for (int phase = 0; phase < 50; phase++) {
            for (int answers = AT_ONCE; answers <= LATE_AS_ANSWERED; answers++) {
                struct clocks c;
                clocks_init(&c, changes[i].from);
                c.answers = answers;
                clocks_run(&c, 300 + phase);
                assert(clocks_agree(&c));
                clocks_change(&c, changes[i].to, changes[i].stands_ms, changes[i].reads_none_ms, changes[i].leap_ms);
                // The sound's place is right again soon after the change.
                clocks_run(&c, 700);
                for (int more = 0; more < 10; more++, clocks_run(&c, 50))
                    assert(clocks_agree(&c));
            }
        }
    }
}
// A second change while the player's clock still stands after the first.
static void test_second_change(void) {
    for (size_t i = 0; i < change_count; i++) {
        for (size_t j = 0; j < change_count; j++) {
            for (int later = 5; later < 90; later += 12) {
                for (int answers = AT_ONCE; answers <= LATE_AS_ANSWERED; answers++) {
                    struct clocks c;
                    clocks_init(&c, changes[i].from);
                    c.answers = answers;
                    clocks_run(&c, 300 + later);
                    clocks_change(&c, changes[i].to, changes[i].stands_ms, changes[i].reads_none_ms, changes[i].leap_ms);
                    clocks_run(&c, later);
                    clocks_change(&c, changes[j].to, changes[j].stands_ms, changes[j].reads_none_ms, changes[j].leap_ms);
                    clocks_run(&c, 1400);
                    assert(clocks_agree(&c));
                }
            }
        }
    }
}
// Twenty changes 30 ms apart, upward and downward, the player's clock standing
// after each: at worst through all of them. The engine's clock may have to wait
// for it then, but does not go back, stays close by, and meets it again after
// the last.
static void test_drag(void) {
    for (int down = 0; down < 2; down++) {
        for (int stands_ms = 10; stands_ms <= 60; stands_ms += 10) {
            for (int answers = AT_ONCE; answers <= LATE_AS_ANSWERED; answers++) {
                struct clocks c;
                clocks_init(&c, down ? 2 : 0.5);
                c.answers = answers;
                clocks_run(&c, 300);
                c.stands = true;
                for (int i = 1; i <= 20; i++) {
                    clocks_change(&c, 0.5 + 0.075 * (down ? 20 - i : i), stands_ms, 0, 0);
                    clocks_run(&c, 30);
                }
                clocks_run(&c, 2600);
                assert(clocks_agree(&c));
                // An answer that comes late delays the publication that would
                // have made the clock wait.
                assert(c.ahead <= (answers == AT_ONCE ? 0.46 : 0.5));
            }
        }
    }
}
// At a steady speed the two clocks differ by a sliver at each publication.
// That neither slows the engine's clock nor sets it back.
static void test_steady_clock(void) {
    for (int half_speed = 1; half_speed <= 4; half_speed++) {
        struct clocks c;
        clocks_init(&c, half_speed / 2.0);
        for (int i = 0; i < 1200; i++) {
            double sliver = (i * 7 % 37 - 18) / 1e5;
            c.position += sliver;
            clocks_run(&c, 50);
            assert(fabs(c.shown - c.position) < 4e-4);
            c.position -= sliver;
        }
        assert(!c.ao.stopped_clocks);
    }
}
// Sound that really stands, by itself or after a change of speed: the engine's
// clock waits for it, close by.
static void test_standing_clock(void) {
    for (int kind = 0; kind < 12; kind++) {
        bool changed = kind & 1, reads_none = kind & 2;
        struct clocks c;
        clocks_init(&c, 1);
        c.answers = kind / 4;
        clocks_run(&c, 5000);
        c.stands = true;
        if (changed)
            clocks_change(&c, 1.5, 5000, 0, 0);
        c.stands_until_ns = now + MP_TIME_S_TO_NS(5);
        c.reads_none_until_ns = reads_none ? c.stands_until_ns : 0;
        c.leap = 0;
        c.next = changed ? 1.5 : 1;
        clocks_run(&c, 4400);
        double stood = c.shown, ahead = c.shown - c.position;
        double late = c.answers == AT_ONCE ? 0 : c.latest_ms / 1000.0;
        assert(ahead >= 0 && ahead <= (reads_none ? 0.051 + late + changed * 0.3 : 0.46));
        clocks_run(&c, 500);
        assert(c.shown == stood);
        clocks_run(&c, 1400);
        assert(clocks_agree(&c));
    }
    // A player's clock set far back does not take the engine's with it.
    struct clocks c;
    clocks_init(&c, 1);
    clocks_run(&c, 5000);
    c.position -= 1.8;
    c.stands = true;
    clocks_run(&c, 2700);
    assert(clocks_agree(&c));
}
// The end of the sound soon after a change: the clock runs up to it, never
// back, and stops there with the player's, not before.
static void test_ending_clock(void) {
    for (size_t i = 0; i < change_count; i++) {
        for (int left_ms = 20; left_ms <= 400; left_ms += 20) {
            for (int answers = AT_ONCE; answers <= LATE_AS_ANSWERED; answers++) {
                struct clocks c;
                clocks_init(&c, changes[i].from);
                c.answers = answers;
                clocks_run(&c, 1000);
                c.p.pulled_samples = llrint((c.position + left_ms / 1000.0) * c.ao.samplerate);
                c.p.es_pts = c.p.pulled_samples * MP_TIME_S_TO_NS(1) / c.ao.samplerate;
                c.p.avp_eof = true;
                double end = c.p.es_pts / 1e9;
                c.shown = clocks_shown(&c) - 1; // The queue was cut, not the clock.
                avp_publish_clock(&c.ao);
                clocks_run(&c, 1);
                clocks_change(&c, changes[i].to, changes[i].stands_ms, changes[i].reads_none_ms, MPMAX(changes[i].leap_ms, -10));
                c.stands = true;
                for (int ms = 0; ms < 3000 && c.buffer.playing; ms++)
                    clocks_run(&c, 1);
                assert(!c.buffer.playing && c.ao.stopped_clocks == 1 && c.position >= end - 0.001 && fabs(c.shown - end) < 1e-6);
            }
        }
    }
}
// What must move the clock still does, also right after a change of speed,
// while the engine's clock is ahead of the player's.
static void test_moved_clock(void) {
    for (int turn = 0; turn < 63; turn++) {
        int after_ms = turn / 3 * 10;
        struct clocks c;
        clocks_init(&c, 1);
        c.answers = turn % 3;
        clocks_run(&c, 5000);
        if (after_ms) {
            clocks_change(&c, 2, 58, 0, -98);
            clocks_run(&c, after_ms);
        }
        double speed = c.p.speed;
        // Pause: the clock stands where it is. Play: it goes on from there.
        double before = c.shown;
        ao_set_paused(&c.ao, true, false);
        c.stands = true;
        clocks_run(&c, 700);
        assert(c.shown == before);
        c.stands = false;
        ao_set_paused(&c.ao, false, false);
        clocks_run(&c, 1);
        assert(c.shown > before && c.shown < before + 0.01);
        clocks_run(&c, 1000);
        assert(clocks_agree(&c));
        // Sound that is read moves neither clock.
        before = c.shown;
        clocks_read(&c, c.ao.samplerate);
        assert(fabs(clocks_shown(&c) - before) < 1e-8);
        if (after_ms) {
            clocks_change(&c, speed = 1.5, 56, 93, -33);
            clocks_run(&c, after_ms);
        }
        // A seek, a loop and the next track begin at a new place at once.
        ao_reset(&c.ao);
        assert(device_clock_delay(&c.buffer, now) == 0);
        ao_start(&c.ao);
        assert(c.p.pulled_samples == 5 * c.ao.samplerate && clocks_shown(&c) == 0);
        c.shown = 0;
        c.stands = true;
        clocks_run(&c, 300);
        assert(c.shown == 0);
        c.stands = false;
        c.moved = now / 1e9;
        clocks_place(&c, 0.001, speed);
        avp_publish_clock(&c.ao);
        clocks_run(&c, 1000);
        assert(clocks_agree(&c) && fabs(c.shown - speed) < 0.01);
        // An output that ran dry starts again without what came before.
        clocks_place(&c, c.p.es_pts / 1e9, speed);
        avp_publish_clock(&c.ao);
        assert(!c.buffer.playing && c.ao.stopped_clocks);
    }
}

// A change of speed in a pause sets no rate. Play soon after it: the engine's
// clock waits until the player's runs.
static void test_change_in_pause(void) {
    for (int wait_ms = 0; wait_ms <= 240; wait_ms += 40) {
        struct clocks c;
        clocks_init(&c, 1);
        clocks_run(&c, 1000);
        c.stands = true;
        ao_set_paused(&c.ao, true, false);
        avp_set_speed(&c.ao, 1.5);
        clocks_run(&c, wait_ms);
        double before = c.shown;
        c.primes_ms = 200;
        ao_set_paused(&c.ao, false, false);
        clocks_run(&c, 200);
        assert(c.shown == before);
        clocks_run(&c, 300);
        assert(clocks_agree(&c) && c.shown > before + 0.4);
    }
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
        test_speed_clock();
        test_second_change();
        test_drag();
        test_steady_clock();
        test_standing_clock();
        test_ending_clock();
        test_moved_clock();
        test_change_in_pause();
    }
    puts("Native audio: 18 production-policy checks passed with ASan/UBSan");
    return 0;
}
