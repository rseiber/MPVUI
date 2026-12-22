#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>

#define MPMAX(a, b) ((a) > (b) ? (a) : (b))
#define MP_ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define MP_NOPTS_VALUE (-0x1p+63)
#define MP_WARN(...) abort()
#define MP_TRACE(...) ((void)0)
#define MP_STATS(...) ((void)0)
#define mp_assert assert

// The player's wait for the next picture of a title without sound, across a
// change of speed. The production option callback, frame timer and wait are
// run; the clock, the frames and the picture output's timebase are stand-ins.
enum { VO_TRUE = 1, VO_NOTIMPL = -3, VO_CAP_UNTIMED = 1 };
enum { VS_NONE = 1 };
enum { VOCTRL_SET_PLAYBACK_SPEED = 1 };
enum { MPSEEK_EXACT = 1 };
enum playback_status { STATUS_SYNCING, STATUS_READY, STATUS_PLAYING, STATUS_DRAINING, STATUS_EOF };

struct mp_image {
    double pts;
};
struct demuxer {
    bool seekable, ts_resets_possible;
};
struct vo_options {
    int video_sync;
};
struct vo_driver {
    int caps;
};
struct vo {
    const struct vo_options *opts;
    const struct vo_driver *driver;
};
struct vo_chain {
    bool is_sparse;
};
struct ao_chain {
    bool delaying_audio_start;
};
struct MPOpts {
    double playback_speed, playback_pitch;
    bool pitch_correction, untimed;
    int autosync;
};
struct MPContext {
    struct MPOpts *opts;
    struct demuxer *demuxer;
    struct vo *video_out;
    struct vo_chain *vo_chain;
    struct ao_chain *ao_chain;
    void *ao;
    bool playback_initialized, paused, display_sync_active;
    double audio_speed, video_speed, speed_factor_a;
    enum playback_status video_status, audio_status;
    double video_pts, time_frame, delay, last_frame_duration;
    int64_t last_time;
    struct mp_image *next_frames[2];
    int num_next_frames;
};

static int64_t now;
static int64_t mp_time_ns(void) { return now; }

// The picture output: media time runs at the rate it was last told.
static struct {
    double media, rate;
    int64_t since;
    bool stopped, host;
} timebase;
static double media_time(void) { return timebase.media + (timebase.stopped ? 0 : (now - timebase.since) * 1e-9 * timebase.rate); }
static void anchor(double media, double rate) {
    timebase.media = media;
    timebase.rate = rate;
    timebase.since = now;
}

static int refills;
static void issue_refresh_seek(struct MPContext *mpctx, int precision) {
    (void)mpctx;
    assert(precision == MPSEEK_EXACT);
    refills++;
}
static void mp_wakeup_core(struct MPContext *mpctx) { (void)mpctx; }
static bool audio_output_takes_speed_change(struct MPContext *mpctx) { return mpctx->ao_chain; }
static void update_playback_speed(struct MPContext *mpctx) { mpctx->audio_speed = mpctx->video_speed = mpctx->opts->playback_speed; }
static void adjust_sync(struct MPContext *mpctx, double pts, double frame_time) { (void)mpctx, (void)pts, (void)frame_time; }
static bool ao_untimed(void *ao) {
    (void)ao;
    abort();
}
static double ao_get_delay(void *ao) {
    (void)ao;
    abort();
}
static int vo_control(struct vo *vo, int request, void *data);
#include "wait.h"
static int vo_control(struct vo *vo, int request, void *data) {
    (void)vo;
    assert(request == VOCTRL_SET_PLAYBACK_SPEED);
    if (timebase.host)
        return VO_NOTIMPL;
    anchor(media_time(), ((struct voctrl_playback_speed *)data)->speed);
    return VO_TRUE;
}

static void set_speed(struct MPContext *mpctx, double speed) {
    mpctx->opts->playback_speed = speed;
    speed_option_changed(mpctx, mpctx->opts, &mpctx->opts->playback_speed);
}

#define FRAME (1.0 / 24)
#define LEAD_NS 128000000

struct title {
    struct MPOpts opts;
    struct demuxer demuxer;
    struct vo vo;
    struct vo_chain vo_chain;
    struct MPContext mpctx;
    struct mp_image images[2];
    double next_pts, last_pts;
    int shown;
    // The largest distance between a frame's time and where the timebase will
    // stand when the frame is due.
    double worst;
};

static void open_title(struct title *title, double speed, double length) {
    static const struct vo_options vo_opts;
    static const struct vo_driver driver;
    now = 5000000000;
    refills = 0;
    memset(&timebase, 0, sizeof(timebase));
    *title = (struct title){
        .opts = {.playback_speed = speed, .pitch_correction = true},
        .demuxer = {.seekable = true},
        .vo = {.opts = &vo_opts, .driver = &driver},
        .last_pts = length - FRAME,
    };
    title->mpctx = (struct MPContext){
        .opts = &title->opts,
        .demuxer = &title->demuxer,
        .video_out = &title->vo,
        .vo_chain = &title->vo_chain,
        .playback_initialized = true,
        .audio_speed = speed,
        .video_speed = speed,
        .speed_factor_a = 1,
        .audio_status = STATUS_EOF,
        .video_pts = MP_NOPTS_VALUE,
        .last_time = now,
    };
}

// One pass of the player, as write_video() makes it.
static void pass(struct title *title) {
    struct MPContext *mpctx = &title->mpctx;
    if (mpctx->paused || mpctx->video_status == STATUS_EOF)
        return;
    while (mpctx->num_next_frames < 2 && title->next_pts <= title->last_pts + 1e-6) {
        struct mp_image *image = &title->images[lrint(title->next_pts / FRAME) % 2];
        image->pts = title->next_pts;
        title->next_pts += FRAME;
        mpctx->next_frames[mpctx->num_next_frames++] = image;
        if (mpctx->num_next_frames == 1)
            handle_new_frame(mpctx);
    }
    if (!mpctx->num_next_frames) {
        if (mpctx->video_status == STATUS_PLAYING) {
            mpctx->video_status = STATUS_DRAINING;
            get_relative_time(mpctx);
            mpctx->time_frame += mpctx->last_frame_duration;
        }
        mpctx->time_frame -= get_relative_time(mpctx);
        if (mpctx->time_frame <= 0)
            mpctx->video_status = STATUS_EOF;
        return;
    }
    mpctx->time_frame -= get_relative_time(mpctx);
    update_avsync_before_frame(mpctx);
    int64_t due = now + (int64_t)(mpctx->time_frame * 1e9);
    if (due - LEAD_NS > now)
        return;

    double pts = mpctx->next_frames[0]->pts;
    if (mpctx->video_status < STATUS_PLAYING) {
        mpctx->video_status = STATUS_PLAYING;
        anchor(pts, mpctx->video_speed);
    }
    title->worst = fmax(title->worst, fabs(media_time() + (due - now) * 1e-9 * timebase.rate - pts));
    title->shown++;
    mpctx->video_pts = pts;
    mpctx->last_frame_duration = FRAME / mpctx->video_speed;
    mpctx->next_frames[0] = mpctx->next_frames[1];
    if (--mpctx->num_next_frames)
        handle_new_frame(mpctx);
}

static void play(struct title *title, int milliseconds) {
    for (int i = 0; i < milliseconds; i++) {
        pass(title);
        now += 1000000;
    }
}

// As set_pause_state() and the picture output do it.
static void set_pause(struct title *title, bool paused) {
    anchor(media_time(), timebase.rate);
    timebase.stopped = title->mpctx.paused = paused;
    double elapsed = get_relative_time(&title->mpctx);
    if (paused)
        title->mpctx.time_frame -= elapsed;
}

// Whatever the change and wherever in a frame it comes, each frame made after
// it is due when the timebase reaches it.
static void test_change(void) {
    const double speeds[] = {0.5, 1, 1.25, 1.5, 2};
    double largest = 0;
    for (unsigned from = 0; from < MP_ARRAY_SIZE(speeds); from++) {
        for (unsigned to = 0; to < MP_ARRAY_SIZE(speeds); to++) {
            double worst = 0;
            for (int offset = 0; offset < 42; offset += 3) {
                struct title title;
                open_title(&title, speeds[from], 60);
                play(&title, 1000 + offset);
                assert(title.worst < 1e-6);
                set_speed(&title.mpctx, speeds[to]);
                int shown = title.shown;
                play(&title, 1000);
                assert(!refills && title.shown - shown >= (int)(23 * speeds[to]) - 6);
                worst = fmax(worst, title.worst);
            }
            if (from != to)
                printf("WAIT %.2f to %.2f: frames due up to %.0f ms off the timebase\n", speeds[from], speeds[to], worst * 1e3);
            largest = fmax(largest, worst);
        }
    }
    fflush(stdout);
    assert(largest < 1e-6);
}

static void test_changes_in_a_row_and_while_paused(void) {
    struct title title;
    open_title(&title, 1, 60);
    play(&title, 1010);
    set_speed(&title.mpctx, 1.5);
    play(&title, 20);
    set_speed(&title.mpctx, 0.5);
    play(&title, 1000);
    assert(title.worst < 1e-6);
    // The minute of the pause does not count.
    set_pause(&title, true);
    now += 60000000000;
    set_speed(&title.mpctx, 2);
    now += 60000000000;
    set_pause(&title, false);
    play(&title, 1000);
    assert(title.worst < 1e-6 && !refills);
    // Nor does the time a first frame waits for the sound to be ready.
    title.mpctx.video_status = STATUS_READY;
    title.mpctx.time_frame = FRAME / 2;
    now += 3000000000;
    set_speed(&title.mpctx, 1);
    assert(fabs(title.mpctx.time_frame - FRAME) < 1e-9);
}

// The last picture ends when the timebase has played its length, wherever the
// change comes. The time an image is shown for is no media time.
static void test_last_picture(void) {
    for (int before = 1; before <= 200; before++) {
        for (int slower = 0; slower <= 1; slower++) {
            struct title title;
            double to = slower ? 0.5 : 1.5;
            open_title(&title, 1, 3);
            play(&title, 3000 - before);
            set_speed(&title.mpctx, to);
            for (int i = 0; title.mpctx.video_status != STATUS_EOF; i++) {
                assert(i < 1000);
                play(&title, 1);
            }
            assert(title.worst < 1e-6 && fabs(media_time() - 3) < 0.004 * fmax(to, 1));
        }
    }
    struct title title;
    open_title(&title, 1, 3);
    title.vo_chain.is_sparse = true;
    title.mpctx.video_status = STATUS_DRAINING;
    title.mpctx.time_frame = 5;
    now += 1000000000;
    set_speed(&title.mpctx, 2);
    now += 1000000000;
    title.mpctx.time_frame -= get_relative_time(&title.mpctx);
    assert(fabs(title.mpctx.time_frame - 3) < 1e-9);
}

// An output that follows the player's own deadlines does not take the change:
// the title is filled again and its wait is left alone.
static void test_other_output(void) {
    struct title title;
    open_title(&title, 1, 60);
    timebase.host = true;
    play(&title, 1000);
    double wait = title.mpctx.time_frame;
    int64_t since = title.mpctx.last_time;
    set_speed(&title.mpctx, 0.5);
    assert(refills == 1 && title.mpctx.time_frame == wait && title.mpctx.last_time == since);
}

int main(void) {
    test_change();
    test_changes_in_a_row_and_while_paused();
    test_last_picture();
    test_other_output();
    puts("Picture wait: 4 production checks passed");
    return 0;
}
