#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>
#include <pthread.h>

#define MP_TIME_MS_TO_NS(x) ((int64_t)(x) * 1000000LL)
#define MP_TIME_S_TO_NS(x) ((int64_t)(x) * 1000000000LL)
#define MPMAX(a, b) ((a) > (b) ? (a) : (b))
#define MPMIN(a, b) ((a) < (b) ? (a) : (b))
#define MPCLAMP(x, low, high) MPMIN(MPMAX(x, low), high)
static char last_log[256];
#define MP_VERBOSE(object, ...) ((void)snprintf(last_log, sizeof(last_log), __VA_ARGS__))
#define MP_FATAL(...) ((void)0)
#define mp_assert assert
#define mp_mutex_lock pthread_mutex_lock
#define mp_mutex_trylock pthread_mutex_trylock
#define mp_mutex_unlock pthread_mutex_unlock
#define mp_cond_broadcast pthread_cond_broadcast
typedef pthread_mutex_t mp_mutex;
typedef pthread_cond_t mp_cond;
typedef pthread_t mp_thread;
struct mp_pcm_state {
    double delay;
};

// Exercise the production mobile and desktop branches on the host. Only the
// platform clock, renderer readiness, timer delivery, and source are simulated.
#undef TARGET_OS_IPHONE
#define TARGET_OS_IPHONE TEST_MOBILE
#undef TARGET_OS_OSX
#define TARGET_OS_OSX (!TEST_MOBILE)
static char avfoundation_queue_key;
static int64_t now;
static int64_t mp_time_ns(void) { return now; }

@interface TestPCMSession : NSObject
@property double outputLatency;
+ (instancetype)sharedInstance;
@end
@implementation TestPCMSession
+ (instancetype)sharedInstance {
    static TestPCMSession *session;
    if (!session)
        session = [TestPCMSession new];
    return session;
}
@end
#define AVAudioSession TestPCMSession

@interface TestPCMSynchronizer : NSObject
@property CMTime observedTime;
@property CMTimebaseRef timebase;
@property(nonatomic) float rate;
@property int hostTimedRates;
- (CMTime)currentTime;
@end
// How long the synchronizer takes to accept a rate.
static int64_t rate_call_ns;
@implementation TestPCMSynchronizer
- (CMTime)currentTime {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    return self.observedTime;
}
- (void)setRate:(float)rate {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    _rate = rate;
}
- (void)setRate:(float)rate time:(CMTime)time atHostTime:(CMTime)hostTime {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    // The time is the synchronizer's own at the host time given.
    CMTime expected = CMSyncConvertTime(hostTime, CMClockGetHostTimeClock(), self.timebase);
    assert(CMTIME_IS_NUMERIC(hostTime) && CMTIME_COMPARE_INLINE(time, ==, expected));
    _rate = rate;
    self.hostTimedRates++;
    now += rate_call_ns;
}
@end

@interface TestPCMRenderer : NSObject
@property(copy) dispatch_block_t callback;
@property int requests;
@property int flushes;
@property int64_t samples;
@property CMTime lastEnd;
- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)queue usingBlock:(dispatch_block_t)callback;
- (void)stopRequestingMediaData;
- (void)enqueueSampleBuffer:(CMSampleBufferRef)sample;
- (void)flush;
@end
@implementation TestPCMRenderer
- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)queue usingBlock:(dispatch_block_t)callback {
    (void)queue;
    assert(dispatch_get_specific(&avfoundation_queue_key));
    self.requests++;
    self.callback = callback;
}
- (void)stopRequestingMediaData {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    self.callback = nil;
}
- (void)enqueueSampleBuffer:(CMSampleBufferRef)sample {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
    if (CMTIME_IS_NUMERIC(self.lastEnd))
        assert(CMTimeCompare(pts, self.lastEnd) >= 0);
    self.lastEnd = CMTimeAdd(pts, CMSampleBufferGetDuration(sample));
    self.samples += CMSampleBufferGetNumSamples(sample);
}
- (void)flush {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    self.lastEnd = kCMTimeInvalid;
    self.flushes++;
}
- (void)dealloc {
    [_callback release];
    [super dealloc];
}
@end

struct TestTimer {
    dispatch_block_t handler;
    int64_t delay;
    bool resumed, canceled;
};
static bool fail_timer_creation;
static int live_timers;
static struct TestTimer *timer_state(dispatch_source_t source) { return (void *)source; }
static dispatch_source_t test_timer_create(dispatch_source_type_t type, uintptr_t handle, unsigned long mask, dispatch_queue_t queue) {
    (void)handle;
    (void)mask;
    (void)queue;
    assert(type == DISPATCH_SOURCE_TYPE_TIMER);
    if (fail_timer_creation)
        return NULL;
    struct TestTimer *timer = calloc(1, sizeof(*timer));
    live_timers++;
    return (dispatch_source_t)timer;
}
static void test_timer_handler(dispatch_source_t source, dispatch_block_t handler) { timer_state(source)->handler = [handler copy]; }
static void test_timer_schedule(dispatch_source_t source, dispatch_time_t start, uint64_t interval, uint64_t leeway) {
    (void)leeway;
    assert(interval == DISPATCH_TIME_FOREVER);
    timer_state(source)->delay = start == DISPATCH_TIME_FOREVER ? -1 : (int64_t)start;
}
static dispatch_time_t test_timer_time(dispatch_time_t start, int64_t delta) {
    assert(start == DISPATCH_TIME_NOW && delta > 0);
    return delta;
}
static void test_timer_resume(dispatch_source_t source) { timer_state(source)->resumed = true; }
static void test_timer_cancel(dispatch_source_t source) {
    struct TestTimer *timer = timer_state(source);
    timer->canceled = true;
    // A pending callback must remain harmless once feeding is disabled.
    timer->handler();
}
static void test_timer_release(dispatch_source_t source) {
    struct TestTimer *timer = timer_state(source);
    assert(timer->resumed && timer->canceled);
    [timer->handler release];
    free(timer);
    live_timers--;
}

struct priv {
    TestPCMRenderer *renderer;
    TestPCMSynchronizer *synchronizer;
    dispatch_queue_t queue;
    CMAudioFormatDescriptionRef format_description;
    int64_t end_time_av, pcm_lookahead_ns, pcm_credit_ns, pcm_credit_time_ns;
    dispatch_source_t feed_timer;
    bool feed_enabled;
    double opt_max_lookahead;
    double speed;
};
struct test_driver {
    void *write;
};
struct ao {
    struct priv *priv;
    struct buffer_state *buffer_state;
    const struct test_driver *driver;
    void (*wakeup_cb)(void *);
    void *wakeup_ctx;
    bool device_clock;
    int samplerate, sstride;
    double def_buffer;
    int reads, stops, reloads;
    int available;
    bool eof;
    int64_t read_samples;
};
static void wake_core(void *context) { (void)context; }
// The source in place of the player's sound; the clock kept with it is the
// engine's.
static int read_buffer(struct ao *ao, void **data, int count, bool *eof, bool pad) {
    assert(!pad && count > 0);
    int actual = MPMIN(count, ao->available);
    memset(data[0], 0, actual * ao->sstride);
    ao->available -= actual;
    *eof = ao->eof && !ao->available;
    ao->reads++;
    ao->read_samples += actual;
    return actual;
}
#include "clock.h"
#include "read.h"
static void ao_stop_streaming(struct ao *ao) { ao->stops++; }
static void ao_request_reload(struct ao *ao) { ao->reloads++; }
static int speed_changes;
#define ao_output_speed_changed(ao, ...)                                                                                                   \
    (assert(dispatch_get_specific(&avfoundation_queue_key) == (ao)->priv), speed_changes++, ao_output_speed_changed(ao, __VA_ARGS__))

#define dispatch_source_create test_timer_create
#define dispatch_source_set_event_handler test_timer_handler
#define dispatch_source_set_timer test_timer_schedule
#define dispatch_source_cancel test_timer_cancel
#define dispatch_time test_timer_time
#undef dispatch_resume
#define dispatch_resume test_timer_resume
#undef dispatch_release
#define dispatch_release test_timer_release
#include "pcm.h"
#undef dispatch_release
#undef dispatch_resume
#undef dispatch_time

static void setup(struct ao *ao, struct priv *p, double lookahead, double latency, int samplerate) {
    now = MP_TIME_MS_TO_NS(10000);
    *p = (struct priv){.opt_max_lookahead = lookahead, .speed = 1};
    static const struct test_driver driver;
    static struct buffer_state buffer;
    buffer =
        (struct buffer_state){.lock = PTHREAD_MUTEX_INITIALIZER, .wakeup = PTHREAD_COND_INITIALIZER, .playing = true, .output_speed = 1};
    *ao = (struct ao){.priv = p,
                      .buffer_state = &buffer,
                      .driver = &driver,
                      .wakeup_cb = wake_core,
                      .samplerate = samplerate,
                      .sstride = 8,
                      .def_buffer = 0.2,
                      .available = INT_MAX};
    TestPCMSession.sharedInstance.outputLatency = latency;
    p->queue = dispatch_queue_create("pcm-regression", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(p->queue, &avfoundation_queue_key, p, NULL);
    p->renderer = [TestPCMRenderer new];
    p->synchronizer = [TestPCMSynchronizer new];
    p->synchronizer.observedTime = kCMTimeZero;
    CMTimebaseRef timebase = NULL;
    assert(CMTimebaseCreateWithSourceClock(NULL, CMClockGetHostTimeClock(), &timebase) == noErr);
    p->synchronizer.timebase = timebase;
    AudioStreamBasicDescription asbd = {
        .mSampleRate = samplerate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 8,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 8,
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 32,
    };
    assert(CMAudioFormatDescriptionCreate(NULL, &asbd, 0, NULL, 0, NULL, NULL, &p->format_description) == noErr);
    assert(pcm_init_feeding(ao));
}

static void teardown(struct ao *ao) {
    struct priv *p = ao->priv;
    dispatch_sync(p->queue, ^{
      pcm_stop(ao);
    });
    int requests = p->renderer.requests;
    pcm_uninit_feeding(ao);
    assert(!p->feed_timer && !p->feed_enabled && p->renderer.requests == requests);
    [p->renderer release];
    CFRelease(p->synchronizer.timebase);
    [p->synchronizer release];
    CFRelease(p->format_description);
    dispatch_release(p->queue);
    assert(!live_timers);
}

// Deliver callbacks as aggressively as an always-ready renderer can request.
static void pump(struct ao *ao) {
    struct priv *p = ao->priv;
    dispatch_sync(p->queue, ^{
      int calls = 0;
      while (p->renderer.callback) {
          assert(++calls < 1000);
          dispatch_block_t callback = [p->renderer.callback copy];
          callback();
          [callback release];
      }
    });
}

static void tick(struct ao *ao, int64_t elapsed, CMTime mediaTime) {
    struct priv *p = ao->priv;
    now += elapsed;
    p->synchronizer.observedTime = mediaTime;
    dispatch_sync(p->queue, ^{
      struct TestTimer *timer = timer_state(p->feed_timer);
      assert(timer->delay >= 0 && !timer->canceled);
      timer->handler();
    });
    pump(ao);
}

static void test_route_budget(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, PCM_DEFAULT_LOOKAHEAD, 2, 44100);
    assert(p.pcm_lookahead_ns == (TEST_MOBILE ? MP_TIME_MS_TO_NS(4000) : 0));
    teardown(&a);
    setup(&a, &p, 2, 0, 48000);
    assert(p.pcm_lookahead_ns == MP_TIME_MS_TO_NS(2000));
    teardown(&a);
    setup(&a, &p, 2, NAN, 48000);
    assert(p.pcm_lookahead_ns == MP_TIME_MS_TO_NS(2000));
    teardown(&a);
    setup(&a, &p, 0, 2, 48000);
    assert(!p.pcm_lookahead_ns);
    teardown(&a);
    setup(&a, &p, 2, 2, 48000);
    pcm_uninit_feeding(&a);
    fail_timer_creation = true;
    assert(!pcm_init_feeding(&a) && !p.feed_timer);
    fail_timer_creation = false;
    assert(pcm_init_feeding(&a));
    teardown(&a);
}

static void test_frozen_clock(void) {
    for (int rate = 44100; rate <= 48000; rate += 3900) {
        __block struct ao a;
        struct priv p;
        setup(&a, &p, 2, 2, rate);
        pcm_start(&a);
        pump(&a);
        int64_t expected = p.pcm_lookahead_ns * rate / 1000000000;
        assert(a.read_samples == expected && p.end_time_av == p.pcm_lookahead_ns);
        assert(timer_state(p.feed_timer)->delay == PCM_FULL_RETRY_NS);
        for (int i = 0; i < 100; i++)
            tick(&a, PCM_FULL_RETRY_NS, kCMTimeZero);
        assert(a.read_samples == expected && !a.stops && !a.reloads);
        teardown(&a);
    }
}

static void test_runaway_clock(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    pcm_start(&a);
    pump(&a);
    int64_t initial = a.read_samples;
    // The renderer clock races ahead by 100 s for every 50 ms of host time.
    for (int i = 1; i <= 200; i++) {
        tick(&a, PCM_FULL_RETRY_NS, CMTimeMake(i * 100, 1));
        assert(a.read_samples <= initial + (int64_t)i * 2424);
    }
    assert(a.read_samples == initial + 101 * a.samplerate / 10);
    teardown(&a);
}

static void test_steady_playback(void) {
    for (int clock_rate = 995; clock_rate <= 1005; clock_rate += 5) {
        __block struct ao a;
        struct priv p;
        setup(&a, &p, 2, 2, 44100);
        pcm_start(&a);
        pump(&a);
        int64_t initial = a.read_samples;
        // The independent audio clock can drift relative to the host clock.
        for (int i = 1; i <= 12000; i++) {
            CMTime media_time = CMTimeMake((int64_t)i * clock_rate, 20000);
            tick(&a, PCM_FULL_RETRY_NS, media_time);
            int64_t expected = initial + (int64_t)i * a.samplerate * clock_rate / 20000;
            assert(llabs(a.read_samples - expected) <= 1);
            assert(p.end_time_av <= p.pcm_lookahead_ns + CMTimeGetNanoseconds(media_time));
        }
        assert(!a.stops && !a.reloads);
        teardown(&a);
    }
}

static void test_short_reads_and_eof(void) {
    for (int bounded = 0; bounded <= 1; bounded++) {
        __block struct ao a;
        struct priv p;
        setup(&a, &p, bounded ? 2 : 0, 2, 48000);
        a.available = 1200;
        pcm_start(&a);
        pump(&a);
        assert(a.reads == 1 && a.read_samples == 1200 && !a.stops);
        assert(timer_state(p.feed_timer)->delay == PCM_RETRY_NS);
        tick(&a, PCM_RETRY_NS, kCMTimeZero);
        assert(a.reads == 2 && a.read_samples == 1200);
        a.available = 2400;
        a.eof = true;
        tick(&a, PCM_RETRY_NS, kCMTimeZero);
        assert(a.read_samples == 3600 && p.renderer.samples == 3600);
        assert(a.stops == 1 && !p.feed_enabled && timer_state(p.feed_timer)->delay == -1);
        // A callback queued before EOF cannot pull again.
        dispatch_sync(p.queue, ^{
          feed(&a);
        });
        assert(a.reads == 3);
        teardown(&a);
    }
}

static void test_pause_seek_and_teardown(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    pcm_start(&a);
    pump(&a);
    int64_t samples = a.read_samples, end = p.end_time_av;
    pcm_set_pause(&a, true);
    assert(!p.feed_enabled && !p.synchronizer.rate && timer_state(p.feed_timer)->delay == -1);
    now += MP_TIME_MS_TO_NS(60000);
    // Even if the platform clock jumps while paused, a late callback and a
    // subsequent resume cannot spend the paused minute as fresh feed credit.
    p.synchronizer.observedTime = CMTimeMake(end, 1000000000);
    dispatch_sync(p.queue, ^{
      feed(&a);
    });
    assert(a.read_samples == samples);
    pcm_set_pause(&a, false);
    pump(&a);
    assert(a.read_samples == samples && p.end_time_av == end && p.renderer.flushes == 0);
    // A seek flushes the old epoch, then gives the new one a bounded preroll.
    dispatch_sync(p.queue, ^{
      pcm_stop(&a);
    });
    p.synchronizer.observedTime = CMTimeMake(60, 1);
    pcm_start(&a);
    pump(&a);
    assert(a.read_samples == 2 * samples && p.renderer.flushes == 1);
    assert(p.end_time_av == MP_TIME_MS_TO_NS(60000) + p.pcm_lookahead_ns);
    teardown(&a);
}

static void test_invalid_clock_and_remaining_capacity(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    p.synchronizer.observedTime = kCMTimeInvalid;
    pcm_start(&a);
    pump(&a);
    assert(!a.reads && timer_state(p.feed_timer)->delay == PCM_RETRY_NS);
    tick(&a, PCM_RETRY_NS, kCMTimeZero);
    int64_t initial = a.read_samples;
    // Only 25 ms fits. A full 100 ms read would exceed the queue bound.
    tick(&a, MP_TIME_MS_TO_NS(100), CMTimeMake(1, 40));
    assert(a.read_samples == initial + 1200);
    teardown(&a);
}

static void set_speed(struct ao *ao, double speed) {
    struct priv *p = ao->priv;
    dispatch_sync(p->queue, ^{
      pcm_set_speed(ao, speed);
    });
}

static void test_output_speed(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    pcm_start(&a);
    pump(&a);
    int64_t lookahead = p.pcm_lookahead_ns, media = 0;
    assert(lookahead > 0 && p.synchronizer.rate == 1);
    speed_changes = 0;
    // The synchronizer's clock has moved on since it was last read.
    CMTimebaseSetRateAndAnchorTime(p.synchronizer.timebase, 1, CMTimeMake(40, 1000), CMClockGetTime(CMClockGetHostTimeClock()));
    set_speed(&a, 1.5);
    // The clock goes on from where it is, at the new rate from now.
    assert(p.synchronizer.rate == 1.5f && p.synchronizer.hostTimedRates == 1 && speed_changes == 1 && a.buffer_state->output_speed == 1.5);
    // The renderer clock now runs 75 ms per 50 ms of host time. The queued
    // lead never shrinks, so reads keep up and the renderer cannot starve; it
    // grows to the real-time preroll at this speed and no further. Each read
    // tells the core the host time its last sample plays.
    int64_t lowest = INT64_MAX;
    for (int i = 0; i < 6000; i++) {
        media += MP_TIME_MS_TO_NS(75);
        int reads = a.reads;
        tick(&a, PCM_FULL_RETRY_NS, CMTimeMake(media, 1000000000));
        int64_t lead = p.end_time_av - media;
        lowest = MPMIN(lowest, lead);
        assert(lead <= llrint(lookahead * 1.5) + 1000);
        if (a.reads > reads)
            assert(llabs(a.buffer_state->end_time_ns - (now + llrint((p.end_time_av - media) / 1.5))) <= 1);
    }
    assert(lowest >= lookahead - MP_TIME_MS_TO_NS(75));
    assert(p.end_time_av - media >= llrint(lookahead * 1.5) - MP_TIME_MS_TO_NS(76));
    // A pause keeps the speed for the resume, and a change while paused
    // waits for it.
    pcm_set_pause(&a, true);
    set_speed(&a, 1.25);
    assert(p.synchronizer.rate == 0 && speed_changes == 2 && a.buffer_state->output_speed == 1.25);
    pcm_set_pause(&a, false);
    pump(&a);
    assert(p.synchronizer.rate == 1.25f);
    // Back at speed 1, the larger lead plays out before reads resume.
    int64_t samples = a.read_samples;
    set_speed(&a, 1);
    assert(p.synchronizer.rate == 1 && speed_changes == 3);
    for (int i = 0; i < 10; i++) {
        media += MP_TIME_MS_TO_NS(50);
        tick(&a, PCM_FULL_RETRY_NS, CMTimeMake(media, 1000000000));
    }
    assert(a.read_samples == samples);
    for (int i = 0; i < 400; i++) {
        media += MP_TIME_MS_TO_NS(50);
        tick(&a, PCM_FULL_RETRY_NS, CMTimeMake(media, 1000000000));
    }
    assert(p.end_time_av - media <= lookahead + 1000);
    assert(p.end_time_av - media >= lookahead - MP_TIME_MS_TO_NS(50));
    teardown(&a);
}

// The synchronizer goes on at the new rate from the host time given, and the
// call returns later. What the engine reckons is right from that host time.
static void test_speed_change_instant(void) {
    const double speeds[][2] = {{1, 0.5}, {1.5, 0.5}, {0.5, 1}, {1, 1.5}};
    for (int i = 0; i < 4; i++) {
        double from = speeds[i][0], to = speeds[i][1];
        __block struct ao a;
        struct priv p;
        setup(&a, &p, 2, 0, 48000);
        set_speed(&a, from);
        pcm_start(&a);
        pump(&a);
        int64_t queued = p.end_time_av, first = now;
        assert(llabs(a.buffer_state->end_time_ns - (first + llrint(queued / from))) <= 1);
        rate_call_ns = MP_TIME_MS_TO_NS(80);
        set_speed(&a, to);
        rate_call_ns = 0;
        assert(now == first + MP_TIME_MS_TO_NS(80));
        // Two seconds queued at speed 1 end four seconds after the change to
        // half speed.
        assert(llabs(a.buffer_state->end_time_ns - (first + llrint(queued / to))) <= 1);
        teardown(&a);
    }
}

// The change says how long the rate call took, and the first read after it
// how far the renderer's clock was from the engine's: here it ran 3 % slow.
static void test_first_read_after_speed_change(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 0, 48000);
    pcm_start(&a);
    pump(&a);
    rate_call_ns = MP_TIME_MS_TO_NS(80);
    set_speed(&a, 0.5);
    rate_call_ns = 0;
    assert(strstr(last_log, "rate call took 80.0 ms"));
    tick(&a, MP_TIME_MS_TO_NS(920), CMTimeMake(485, 1000));
    assert(strstr(last_log, "moved the sound clock by -15.0 ms"));
    // Only the first one, and none after a seek.
    *last_log = 0;
    tick(&a, MP_TIME_MS_TO_NS(1000), CMTimeMake(985, 1000));
    assert(!*last_log);
    teardown(&a);
}

int main(void) {
    @autoreleasepool {
        test_route_budget();
        test_frozen_clock();
        test_runaway_clock();
        test_steady_playback();
        test_short_reads_and_eof();
        test_pause_seek_and_teardown();
        test_invalid_clock_and_remaining_capacity();
        test_output_speed();
        test_speed_change_instant();
        test_first_read_after_speed_change();
    }
    printf("PCM feeder: 10 production checks passed (%s)\n", TEST_MOBILE ? "iOS/tvOS" : "macOS");
    return 0;
}
