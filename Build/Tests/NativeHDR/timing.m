/* Production frame timing with a real CoreMedia timebase and synthetic frames. */
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#include <assert.h>
#include <math.h>
#include <stdbool.h>
#include <stdio.h>

#define MP_TIME_US_TO_NS(t) ((int64_t)((t) * 1000LL))
#define MP_TIME_MS_TO_NS(t) ((int64_t)((t) * 1000000LL))
#define MP_TIME_S_TO_NS(t) ((int64_t)((t) * 1000000000LL))
#define MPCLAMP(x, lo, hi) fmin(fmax(x, lo), hi)
#define MP_NOPTS_VALUE (-1e20)
#define MP_VERBOSE(...) ((void)0)
#define MP_WARN(...) assert(!"CoreMedia timebase operation failed")

#include "timing_core.h"

struct mp_image {
    double pts;
};
struct vo_frame {
    struct mp_image *current;
    bool repeat, redraw;
    int64_t pts;
    double playback_rate;
    bool display_synced;
    double ideal_frame_duration, duration;
};
struct priv {
    struct mp_image *next_image;
    double next_pts;
    CMTimebaseRef timebase;
    int64_t next_present_host_ns, next_media_pts_ns, last_media_pts_ns;
    bool next_media_pts_valid, last_media_pts_valid;
    double next_timebase_rate;
    bool next_timebase_rate_valid;
    bool timebase_anchor_valid, timebase_paused, playback_paused;
    double timebase_rate, timebase_applied_rate, servo_integral;
    int64_t old_speed_frames_until_ns;
    bool old_speed_frames_pending;
    int64_t last_rate_update_ns, last_servo_eval_ns, diag_drift_peak_ns;
    int diag_rate_update_count, diag_anchor_count;
    int64_t pool_frame_duration_ns;
};
struct vo {
    struct priv *priv;
};

static int64_t mp_time_ns(void) {
    return CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), NSEC_PER_SEC, kCMTimeRoundingMethod_Default).value;
}

// Image ownership is unrelated to timing. The test retains all synthetic frames.
static void mp_image_unrefp(struct mp_image **image) { *image = NULL; }
static struct mp_image *mp_image_new_ref(struct mp_image *image) { return image; }

#include "timing_functions.h"

static void present(struct vo *vo, double pts, double rate, bool redraw) {
    struct mp_image image = {.pts = pts};
    struct vo_frame frame = {
        .current = &image,
        .pts = mp_time_ns(),
        .playback_rate = rate,
        .redraw = redraw,
    };
    assert(draw_frame(vo, &frame));
    update_media_timebase_for_frame(vo);
    assert(vo->priv->timebase_rate == rate);
    assert(CMTimebaseGetRate(vo->priv->timebase) == (vo->priv->playback_paused ? 0 : rate));
    CMTime scheduled = CMSyncConvertTime(CMTimeMake(frame.pts, NSEC_PER_SEC), CMClockGetHostTimeClock(), vo->priv->timebase);
    assert(fabs(CMTimeGetSeconds(scheduled) - pts) < 0.02);
    mp_image_unrefp(&vo->priv->next_image);
}

// A frame the core queued before it told a change of speed: made at the old
// speed and due `due_ms` from now by the old schedule.
static void present_queued(struct vo *vo, double pts, double rate, int due_ms) {
    struct mp_image image = {.pts = pts};
    struct vo_frame frame = {
        .current = &image,
        .pts = mp_time_ns() + MP_TIME_MS_TO_NS(due_ms),
        .playback_rate = rate,
    };
    assert(draw_frame(vo, &frame));
    update_media_timebase_for_frame(vo);
    mp_image_unrefp(&vo->priv->next_image);
}

static double timebase_seconds(struct priv *p) { return CMTimeGetSeconds(CMTimebaseGetTime(p->timebase)); }

// The core tells a change of speed. The frames already handed over play it at
// once, and a frame queued before it does not set the old speed back.
static void told_speed(struct vo *vo) {
    struct priv *p = vo->priv;
    reset_media_timing(p);
    present(vo, 30, 1.5, false);
    double before = timebase_seconds(p);
    int anchors = p->diag_anchor_count;
    set_media_timebase_speed(vo, 0.5, 30.084);
    assert(p->timebase_rate == 0.5 && CMTimebaseGetRate(p->timebase) == 0.5);
    assert(fabs(timebase_seconds(p) - before) < 0.005);
    // Due 56 ms from now at 1.5; at 0.5 the timebase is then 56 ms short of it.
    present_queued(vo, 30.084, 1.5, 56);
    assert(p->timebase_rate == 0.5 && CMTimebaseGetRate(p->timebase) == 0.5 && p->diag_anchor_count == anchors);
    // The first frame made after the change is due when the timebase, at the
    // new speed, reaches it.
    present_queued(vo, 30.126, 0.5, (int)((30.126 - timebase_seconds(p)) / 0.5 * 1000));
    assert(p->timebase_rate == 0.5 && p->diag_anchor_count == anchors && !p->old_speed_frames_pending);

    // While paused the speed is stored, and the resume plays it even from a
    // frame queued before the change.
    p->playback_paused = true;
    double paused_at = timebase_seconds(p);
    present(vo, paused_at, 0.5, true);
    set_media_timebase_speed(vo, 1.25, paused_at);
    assert(p->timebase_rate == 1.25 && CMTimebaseGetRate(p->timebase) == 0);
    p->playback_paused = false;
    present_queued(vo, paused_at, 0.5, 0);
    assert(p->timebase_rate == 1.25 && CMTimebaseGetRate(p->timebase) == 1.25);

    // A seek drops the queued frames; the next ones carry the speed again.
    reset_media_timing(p);
    present(vo, 40, 2, false);
}

int main(void) {
    struct priv p = {0};
    struct vo vo = {.priv = &p};
    assert(CMTimebaseCreateWithSourceClock(NULL, CMClockGetHostTimeClock(), &p.timebase) == noErr);
    reset_media_timing(&p);

    // Every changed rate must apply on its first frame, including small changes
    // and rates outside the removed estimator's 0.05...8 range.
    double rates[] = {1.5, 0.5, 2, 1.005, 1, 0.01, 100};
    for (size_t i = 0; i < sizeof(rates) / sizeof(rates[0]); i++) {
        int anchors = p.diag_anchor_count;
        present(&vo, 2 + i * 0.037, rates[i], false);
        assert(p.diag_anchor_count == anchors + 1);
    }

    // A paused redraw stores the new nominal rate while keeping the clock stopped.
    p.playback_paused = true;
    present(&vo, 4, 0.75, true);
    p.playback_paused = false;
    present(&vo, 4.041, 0.75, false);

    // Seek resets must not delay the first frame's new rate or infer speed from
    // the timestamp discontinuity. The same applies to irregular frame cadence.
    reset_media_timing(&p);
    present(&vo, 20, 1.25, false);
    present(&vo, 3, 1.25, false);
    present(&vo, 3.2, 1.25, false);

    told_speed(&vo);

    CFRelease(p.timebase);
    puts("Presentation timing: first-frame speed changes, paused redraw, seek, irregular cadence and told speed passed");
    return 0;
}
