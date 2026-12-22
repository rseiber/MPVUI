#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

#define MP_TIME_MS_TO_NS(x) ((int64_t)(x) * 1000000LL)
#define MPMAX(a, b) ((a) > (b) ? (a) : (b))
#define MPMIN(a, b) ((a) < (b) ? (a) : (b))
#define MPCLAMP(x, low, high) MPMIN(MPMAX(x, low), high)
#define MP_VERBOSE(...) ((void)0)
#define MP_FATAL(...) ((void)0)

// The whole path of a mute is production code: the player's decision
// (player/audio.c), the software gain (audio/out/ao.c) and the iPhone branch
// of the Apple PCM output (ao_avfoundation.m). Only the platform clock, the
// renderer, the timer and the source are simulated. The renderer keeps every
// buffer queued in it and its own mute flag; no test hears the sound.
#undef TARGET_OS_IPHONE
#define TARGET_OS_IPHONE 1
#undef TARGET_OS_OSX
#define TARGET_OS_OSX 0
#define CONTROL_OK 1
#define CONTROL_FALSE 0
#define CONTROL_UNKNOWN -1
enum aocontrol {
    AOCONTROL_GET_VOLUME,
    AOCONTROL_SET_VOLUME,
    AOCONTROL_GET_MUTE,
    AOCONTROL_SET_MUTE,
    AOCONTROL_UPDATE_STREAM_TITLE,
    AOCONTROL_GET_SPATIAL_STATUS,
    AOCONTROL_SET_SPEED,
};
enum { AF_FORMAT_U8 = 1, AF_FORMAT_S16, AF_FORMAT_S32, AF_FORMAT_FLOAT, AF_FORMAT_DOUBLE, AF_FORMAT_S_EAC3 };
static int af_fmt_from_planar(int format) { return format; }
static bool af_fmt_is_planar(int format) { return format == 0; }
static bool af_fmt_is_spdif(int format) { return format == AF_FORMAT_S_EAC3; }
#define MPV_FORMAT_NODE_MAP 7
struct mpv_node {
    int format;
};
static void node_init(struct mpv_node *node, int format, struct mpv_node *parent) {
    (void)parent;
    node->format = format;
}
static void node_map_add_string(struct mpv_node *node, const char *key, const char *value) { (void)node, (void)key, (void)value; }
static void node_map_add_flag(struct mpv_node *node, const char *key, bool value) { (void)node, (void)key, (void)value; }

static char avfoundation_queue_key;
static int64_t now;
static int64_t mp_time_ns(void) { return now; }

@interface TestPort : NSObject
@property(getter=isSpatialAudioEnabled) BOOL spatialAudioEnabled;
@end
@implementation TestPort
@end
@interface TestRoute : NSObject
@property(readonly) NSArray<TestPort *> *outputs;
@end
@implementation TestRoute
- (NSArray<TestPort *> *)outputs {
    return @[];
}
@end
@interface TestSession : NSObject
@property double outputLatency;
@property(readonly) TestRoute *currentRoute;
+ (instancetype)sharedInstance;
@end
@implementation TestSession
+ (instancetype)sharedInstance {
    static TestSession *session;
    if (!session)
        session = [TestSession new];
    return session;
}
- (TestRoute *)currentRoute {
    return [[TestRoute new] autorelease];
}
@end
#define AVAudioSession TestSession
#define AVAudioSessionPortDescription TestPort

@interface TestSynchronizer : NSObject
@property CMTime observedTime;
@property CMTimebaseRef timebase;
@property(nonatomic) float rate;
- (CMTime)currentTime;
@end
@implementation TestSynchronizer
- (CMTime)currentTime {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    return self.observedTime;
}
- (void)setRate:(float)rate time:(CMTime)time atHostTime:(CMTime)hostTime {
    (void)time;
    (void)hostTime;
    self.rate = rate;
}
@end

// What the renderer holds: each queued buffer's span on the renderer's clock
// and the peak of its samples.
struct span {
    int64_t start, end;
    float peak;
};
static struct span spans[16384];
static int span_count;

@interface TestRenderer : NSObject
@property(copy) dispatch_block_t callback;
@property(getter=isMuted) BOOL muted;
@property float volume;
@property AVAudioSpatializationFormats allowedAudioSpatializationFormats;
// The renderer's mute as its first buffer arrived.
@property BOOL mutedAtFirstBuffer;
- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)queue usingBlock:(dispatch_block_t)callback;
- (void)stopRequestingMediaData;
- (void)enqueueSampleBuffer:(CMSampleBufferRef)sample;
- (void)flush;
@end
@implementation TestRenderer
- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)queue usingBlock:(dispatch_block_t)callback {
    (void)queue;
    assert(dispatch_get_specific(&avfoundation_queue_key));
    self.callback = callback;
}
- (void)stopRequestingMediaData {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    self.callback = nil;
}
- (void)enqueueSampleBuffer:(CMSampleBufferRef)sample {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    assert(span_count < (int)(sizeof(spans) / sizeof(*spans)));
    if (!span_count)
        self.mutedAtFirstBuffer = self.muted;
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    size_t length = 0;
    char *bytes = NULL;
    assert(CMBlockBufferGetDataPointer(block, 0, NULL, &length, &bytes) == kCMBlockBufferNoErr);
    float peak = 0;
    for (size_t i = 0; i < length / sizeof(float); i++)
        peak = MPMAX(peak, fabsf(((float *)bytes)[i]));
    CMTime start = CMSampleBufferGetPresentationTimeStamp(sample);
    CMTime end = CMTimeAdd(start, CMSampleBufferGetDuration(sample));
    spans[span_count++] = (struct span){
        .start = (int64_t)(CMTimeGetSeconds(start) * 1e9 + 0.5),
        .end = (int64_t)(CMTimeGetSeconds(end) * 1e9 + 0.5),
        .peak = peak,
    };
}
- (void)flush {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    span_count = 0;
}
- (void)dealloc {
    [_callback release];
    [super dealloc];
}
@end

struct TestTimer {
    dispatch_block_t handler;
    int64_t due;
    bool resumed, canceled;
};
static int live_timers;
static struct TestTimer *timer_state(dispatch_source_t source) { return (void *)source; }
static dispatch_source_t test_timer_create(dispatch_source_type_t type, uintptr_t handle, unsigned long mask, dispatch_queue_t queue) {
    (void)handle;
    (void)mask;
    (void)queue;
    assert(type == DISPATCH_SOURCE_TYPE_TIMER);
    struct TestTimer *timer = calloc(1, sizeof(*timer));
    live_timers++;
    return (dispatch_source_t)timer;
}
static void test_timer_handler(dispatch_source_t source, dispatch_block_t handler) { timer_state(source)->handler = [handler copy]; }
static void test_timer_schedule(dispatch_source_t source, dispatch_time_t start, uint64_t interval, uint64_t leeway) {
    (void)leeway;
    assert(interval == DISPATCH_TIME_FOREVER);
    timer_state(source)->due = start == DISPATCH_TIME_FOREVER ? -1 : now + (int64_t)start;
}
static dispatch_time_t test_timer_time(dispatch_time_t start, int64_t delta) {
    assert(start == DISPATCH_TIME_NOW && delta > 0);
    return delta;
}
static void test_timer_resume(dispatch_source_t source) { timer_state(source)->resumed = true; }
static void test_timer_cancel(dispatch_source_t source) {
    struct TestTimer *timer = timer_state(source);
    timer->canceled = true;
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
    TestRenderer *renderer;
    TestSynchronizer *synchronizer;
    dispatch_queue_t queue;
    CMAudioFormatDescriptionRef format_description;
    int64_t end_time_av, pcm_lookahead_ns, pcm_credit_ns, pcm_credit_time_ns;
    dispatch_source_t feed_timer;
    bool feed_enabled;
    double opt_max_lookahead;
    double speed;
    bool spdif, avp_muted;
    float avp_volume;
    AVPlayerItem *item;
};
struct mp_chmap {
    int num;
};
struct ao {
    struct priv *priv;
    const char *name;
    int samplerate, sstride, format;
    struct mp_chmap channels;
    double def_buffer;
    _Atomic float gain;
    int64_t tone_samples;
    int mute_commands;
    bool refuse_mute;
};

#include "gain.h"

// The source: a steady 440 Hz tone of peak 1.0, with the software gain
// applied as the engine's ao_read_data applies it (buffer.c).
static int ao_read_data(struct ao *ao, void **data, int count, int64_t deadline, bool *eof, bool pad, bool blocking) {
    (void)deadline;
    assert(!pad && blocking && count > 0);
    float *samples = data[0];
    for (int i = 0; i < count; i++, ao->tone_samples++) {
        float value = sinf(2 * M_PI * 440 * ao->tone_samples / ao->samplerate);
        for (int c = 0; c < ao->channels.num; c++)
            samples[i * ao->channels.num + c] = value;
    }
    ao_post_process_data(ao, data, count);
    *eof = false;
    return count;
}
static void ao_stop_streaming(struct ao *ao) {
    (void)ao;
    abort();
}
static void ao_request_reload(struct ao *ao) {
    (void)ao;
    abort();
}
static void ao_output_speed_changed(struct ao *ao, double speed, int64_t changed_ns) { (void)ao, (void)speed, (void)changed_ns; }
// The compressed output is policy.m's; this test never selects it.
static void avp_set_speed(struct ao *ao, double speed) {
    (void)ao, (void)speed;
    abort();
}
static void avp_apply_volume(struct ao *ao) {
    (void)ao;
    abort();
}

#define dispatch_source_create test_timer_create
#define dispatch_source_set_event_handler test_timer_handler
#define dispatch_source_set_timer test_timer_schedule
#define dispatch_source_cancel test_timer_cancel
#define dispatch_time test_timer_time
#undef dispatch_resume
#define dispatch_resume test_timer_resume
#undef dispatch_release
#define dispatch_release test_timer_release
#include "mute.h"
#undef dispatch_release
#undef dispatch_resume
#undef dispatch_time

static const char *ao_get_name(struct ao *ao) { return ao->name; }
static void ao_get_format(struct ao *ao, int *samplerate, int *format, struct mp_chmap *channels) {
    *samplerate = ao->samplerate;
    *format = ao->format;
    *channels = ao->channels;
}
// As the engine's ao_control: the driver's control. Another output's mute
// would be the system's mixer, so a mute sent there is counted.
int ao_control(struct ao *ao, enum aocontrol cmd, void *arg);
int ao_control(struct ao *ao, enum aocontrol cmd, void *arg) {
    if (cmd == AOCONTROL_SET_MUTE)
        ao->mute_commands++;
    if (!ao->priv || ao->refuse_mute || strcmp(ao->name, "avfoundation") != 0)
        return CONTROL_UNKNOWN;
    return control(ao, cmd, arg);
}

// The player's context: the volume, mute and gain options and the output.
enum { STREAM_VIDEO, STREAM_AUDIO, STREAM_SUB, STREAM_TYPE_COUNT };
struct replaygain_data {
    float track_gain, track_peak, album_gain, album_peak;
};
struct mp_codec_params {
    struct replaygain_data *replaygain_data;
};
struct sh_stream {
    struct mp_codec_params *codec;
};
struct track {
    struct sh_stream *stream;
};
struct MPOpts {
    float softvol_volume;
    int rgain_mode;
    float rgain_preamp;
    bool rgain_clip;
    float rgain_fallback;
    bool softvol_mute;
    float softvol_gain;
};
struct ao_chain {
    struct ao *ao;
};
struct MPContext {
    struct MPOpts *opts;
    struct track *current_track[1][STREAM_TYPE_COUNT];
    struct ao *ao;
    struct ao_chain *ao_chain;
};
static bool native_compressed_needs_pcm(struct MPContext *mpctx) {
    (void)mpctx;
    return false;
}
static void ao_request_pcm_fallback(struct ao *ao) {
    (void)ao;
    abort();
}

#include "volume.h"

static int failures;
static void expect(bool ok, const char *test, int line, const char *format, ...) __attribute__((format(printf, 4, 5)));
static void expect(bool ok, const char *test, int line, const char *format, ...) {
    if (ok)
        return;
    failures++;
    printf("MUTE FAILED (%s:%d): ", test, line);
    va_list arguments;
    va_start(arguments, format);
    vprintf(format, arguments);
    va_end(arguments);
    printf("\n");
}
#define EXPECT(condition, ...) expect(condition, __func__, __LINE__, __VA_ARGS__)

struct player {
    struct ao ao;
    struct priv priv;
    struct MPOpts opts;
    struct ao_chain chain;
    struct MPContext context;
    int64_t media;
};

// An Apple PCM output made as the engine makes one: the volume applied
// before it is fed (player/audio.c, after ao_init_best).
static void open_output(struct player *t, double latency, bool muted) {
    now = MP_TIME_MS_TO_NS(10000);
    span_count = 0;
    t->media = 0;
    t->priv = (struct priv){.opt_max_lookahead = PCM_DEFAULT_LOOKAHEAD, .speed = 1, .avp_volume = 1};
    t->ao = (struct ao){
        .priv = &t->priv,
        .name = "avfoundation",
        .samplerate = 48000,
        .sstride = 8,
        .format = AF_FORMAT_FLOAT,
        .channels = {2},
        .def_buffer = 0.2,
    };
    ao_set_gain(&t->ao, 1.0f);
    TestSession.sharedInstance.outputLatency = latency;
    struct priv *p = &t->priv;
    p->queue = dispatch_queue_create("mute-regression", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(p->queue, &avfoundation_queue_key, p, NULL);
    p->renderer = [TestRenderer new];
    p->synchronizer = [TestSynchronizer new];
    p->synchronizer.observedTime = kCMTimeZero;
    CMTimebaseRef timebase = NULL;
    assert(CMTimebaseCreateWithSourceClock(NULL, CMClockGetHostTimeClock(), &timebase) == noErr);
    p->synchronizer.timebase = timebase;
    AudioStreamBasicDescription asbd = {
        .mSampleRate = 48000,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 8,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 8,
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 32,
    };
    assert(CMAudioFormatDescriptionCreate(NULL, &asbd, 0, NULL, 0, NULL, NULL, &p->format_description) == noErr);
    assert(pcm_init_feeding(&t->ao));
    t->opts = (struct MPOpts){.softvol_volume = 100, .softvol_mute = muted};
    t->chain = (struct ao_chain){.ao = &t->ao};
    t->context = (struct MPContext){.opts = &t->opts, .ao = &t->ao, .ao_chain = &t->chain};
    audio_update_volume(&t->context);
}

static void close_output(struct player *t) {
    struct priv *p = &t->priv;
    dispatch_sync(p->queue, ^{
      pcm_stop(&t->ao);
    });
    pcm_uninit_feeding(&t->ao);
    [p->renderer release];
    CFRelease(p->synchronizer.timebase);
    [p->synchronizer release];
    CFRelease(p->format_description);
    dispatch_release(p->queue);
    assert(!live_timers);
}

static void pump(struct player *t) {
    struct priv *p = &t->priv;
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

// One millisecond of the host clock, and of the renderer's times its rate,
// with the feed timer run when it is due.
static void step(struct player *t) {
    struct priv *p = &t->priv;
    now += MP_TIME_MS_TO_NS(1);
    t->media += llrint(MP_TIME_MS_TO_NS(1) * (double)p->synchronizer.rate);
    p->synchronizer.observedTime = CMTimeMake(t->media, 1000000000);
    dispatch_sync(p->queue, ^{
      struct TestTimer *timer = timer_state(p->feed_timer);
      if (timer->due >= 0 && timer->due <= now)
          timer->handler();
    });
    pump(t);
}

static void play(struct player *t, int milliseconds) {
    for (int i = 0; i < milliseconds; i++)
        step(t);
}

static void start(struct player *t) {
    pcm_start(&t->ao);
    pump(t);
}

// The level heard now: nothing while the renderer is muted, else the peak of
// the queued buffer that holds the renderer's time (a microsecond of slack
// for the rounding of buffer ends).
static float heard(struct player *t) {
    if (t->priv.renderer.muted)
        return 0;
    for (int i = span_count - 1; i >= 0; i--) {
        if (spans[i].start <= t->media)
            return t->media < spans[i].end + 1000 ? spans[i].peak : 0;
    }
    return 0;
}

static int64_t lead(struct player *t) { return t->priv.end_time_av - t->media; }

// A full queue: at least two seconds ahead of the renderer's time.
static void fill(struct player *t) {
    play(t, 5000);
    EXPECT(t->priv.pcm_lookahead_ns >= MP_TIME_MS_TO_NS(2000) &&
               lead(t) >= t->priv.pcm_lookahead_ns - PCM_FULL_RETRY_NS - MP_TIME_MS_TO_NS(1),
           "queue not full: lead %lld ms, bound %lld ms", (long long)(lead(t) / 1000000), (long long)(t->priv.pcm_lookahead_ns / 1000000));
}

static void set_mute(struct player *t, bool muted) {
    t->opts.softvol_mute = muted;
    audio_update_volume(&t->context);
}

// Milliseconds from the command until the level heard crosses 1 % of the
// tone, stepping the clock 1 ms at a time; HEARD_LIMIT_MS if it never does.
// The limit is above the longest queue: 6 s of media at 0.5x.
#define HEARD_LIMIT_MS 15000
static int heard_after(struct player *t, bool muted) {
    for (int ms = 0; ms < HEARD_LIMIT_MS; ms++) {
        float level = heard(t);
        if (muted ? level < 0.01f : level > 0.01f)
            return ms;
        step(t);
    }
    return HEARD_LIMIT_MS;
}

// The speed as the core sets it: the output's control, on the core's thread.
static void set_speed(struct player *t, double speed) {
    EXPECT(control(&t->ao, AOCONTROL_SET_SPEED, &speed) == CONTROL_OK, "speed %.2f refused", speed);
}

static const double latencies[] = {0, 0.2};

static void test_mute(void) {
    for (int i = 0; i < 2; i++) {
        struct player t;
        open_output(&t, latencies[i], false);
        start(&t);
        fill(&t);
        EXPECT(heard(&t) > 0.99f, "the tone is not heard before the mute");
        int64_t queued = lead(&t);
        set_mute(&t, true);
        int ms = heard_after(&t, true);
        printf("MUTE mute: latency %.1f s, queued %lld ms, heard muted after %d ms\n", latencies[i], (long long)(queued / 1000000), ms);
        EXPECT(ms <= 1, "a mute was heard after %d ms at latency %.1f s", ms, latencies[i]);
        close_output(&t);
    }
}

static void test_unmute(void) {
    for (int i = 0; i < 2; i++) {
        for (int muted_start = 0; muted_start <= 1; muted_start++) {
            struct player t;
            open_output(&t, latencies[i], muted_start);
            start(&t);
            if (!muted_start) {
                fill(&t);
                set_mute(&t, true);
            }
            fill(&t);
            EXPECT(heard(&t) < 0.01f, "the tone is heard while muted");
            int64_t queued = lead(&t);
            set_mute(&t, false);
            int ms = heard_after(&t, false);
            printf("MUTE %s: latency %.1f s, queued %lld ms, heard after %d ms\n",
                   muted_start ? "first unmute after a muted start" : "unmute", latencies[i], (long long)(queued / 1000000), ms);
            EXPECT(ms <= 1, "an unmute was heard after %d ms", ms);
            close_output(&t);
        }
    }
}

// Slowing keeps the queue: what was filled at 1.5x plays three times as long
// at 0.5x (about 6 s, and longer where the route's latency raises the
// lookahead). The mute is the renderer's, so it is heard at once all the same.
static void test_mute_after_slowing(void) {
    static const double routes[] = {0, 0.2, 2.0};
    for (int i = 0; i < 3; i++) {
        struct player t;
        open_output(&t, routes[i], false);
        start(&t);
        set_speed(&t, 1.5);
        fill(&t);
        // The credit's 1 % drift allowance lets the queue grow towards its
        // bound at 1.5x, 1.5 times the lookahead; all but the 0.2 s route
        // play until it is reached.
        if (i != 1)
            play(&t, 150000);
        set_speed(&t, 0.5);
        play(&t, 10);
        EXPECT(heard(&t) > 0.99f, "the tone is not heard before the mute");
        int64_t queued = lead(&t);
        int64_t lookahead = t.priv.pcm_lookahead_ns;
        set_mute(&t, true);
        int ms = heard_after(&t, true);
        printf("MUTE mute after 1.5x then 0.5x: latency %.1f s, lookahead %lld ms, queued %lld ms of media (%lld ms at 0.5x), heard muted "
               "after %d ms\n",
               routes[i], (long long)(lookahead / 1000000), (long long)(queued / 1000000), (long long)(queued * 2 / 1000000), ms);
        int64_t bound = i != 1 ? lookahead * 3 / 2 - PCM_FULL_RETRY_NS - MP_TIME_MS_TO_NS(20) : lookahead;
        EXPECT(queued > bound, "the queue filled at 1.5x holds %lld ms of media, not over %lld ms", (long long)(queued / 1000000),
               (long long)(bound / 1000000));
        EXPECT(routes[i] < 1 || lookahead > MP_TIME_MS_TO_NS(2000), "the long route's lookahead is %lld ms",
               (long long)(lookahead / 1000000));
        EXPECT(ms <= 1, "a mute after slowing was heard after %d ms at latency %.1f s", ms, routes[i]);
        close_output(&t);
    }
}

static void test_queue_keeps_level(void) {
    struct player t;
    open_output(&t, 0, false);
    start(&t);
    fill(&t);
    set_mute(&t, true);
    int queued = span_count;
    while (span_count == queued)
        step(&t);
    // Queued while muted, at the tone's level: an unmute then plays it.
    EXPECT(spans[queued].peak > 0.99f, "sound queued while muted has peak %.3f", spans[queued].peak);
    EXPECT(atomic_load(&t.ao.gain) == 1.0f, "gain %.3f while muted", atomic_load(&t.ao.gain));
    // The volume stays the software gain's.
    t.opts.softvol_volume = 50;
    audio_update_volume(&t.context);
    EXPECT(fabsf(atomic_load(&t.ao.gain) - 0.125f) < 1e-6f, "gain %.3f at volume 50", atomic_load(&t.ao.gain));
    close_output(&t);
}

static void test_new_output_starts_muted(void) {
    struct player t;
    open_output(&t, 0.2, true);
    EXPECT(t.priv.renderer.muted, "a new output is not muted before it is fed");
    start(&t);
    EXPECT(span_count > 0 && t.priv.renderer.mutedAtFirstBuffer, "the first samples reached an unmuted renderer");
    EXPECT(span_count > 0 && spans[0].peak > 0.99f, "the first samples have peak %.3f", span_count ? spans[0].peak : 0);
    play(&t, 100);
    EXPECT(heard(&t) == 0, "a muted start is heard");
    close_output(&t);
}

static void test_other_outputs(void) {
    struct MPOpts opts = {.softvol_volume = 100, .softvol_mute = true};
    // Another output, the Apple compressed output (whose own mute policy.m
    // covers) and an Apple PCM output that refuses the mute.
    struct ao outputs[] = {
        {.name = "coreaudio", .format = AF_FORMAT_FLOAT, .samplerate = 48000, .channels = {2}},
        {.name = "avfoundation", .format = AF_FORMAT_S_EAC3, .samplerate = 48000, .channels = {2}},
        {.name = "avfoundation", .format = AF_FORMAT_FLOAT, .samplerate = 48000, .channels = {2}, .refuse_mute = true},
    };
    for (unsigned i = 0; i < sizeof(outputs) / sizeof(*outputs); i++) {
        struct ao *ao = &outputs[i];
        struct ao_chain chain = {.ao = ao};
        struct MPContext context = {.opts = &opts, .ao = ao, .ao_chain = &chain};
        opts.softvol_mute = true;
        ao_set_gain(ao, 1.0f);
        audio_update_volume(&context);
        EXPECT(atomic_load(&ao->gain) == 0, "%s (format %d) muted with gain %.3f", ao->name, ao->format, atomic_load(&ao->gain));
        EXPECT(ao->mute_commands <= (ao->refuse_mute ? 1 : 0), "%s (format %d) was sent its own mute", ao->name, ao->format);
        opts.softvol_mute = false;
        audio_update_volume(&context);
        EXPECT(atomic_load(&ao->gain) == 1, "%s unmuted with gain %.3f", ao->name, atomic_load(&ao->gain));
    }
    // Which outputs are the Apple ones, and which of those is compressed.
    EXPECT(!ao_is_native(&outputs[0]) && ao_is_native(&outputs[1]) && ao_is_compressed(&outputs[1]) && !ao_is_compressed(&outputs[2]),
           "outputs told apart wrongly");
}

int main(void) {
    @autoreleasepool {
        test_mute();
        test_unmute();
        test_mute_after_slowing();
        test_queue_keeps_level();
        test_new_output_starts_muted();
        test_other_outputs();
    }
    if (failures) {
        printf("Mute: %d checks failed\n", failures);
        return 1;
    }
    puts("Mute: 6 production checks passed (iOS/tvOS)");
    return 0;
}
