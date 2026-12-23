#!/usr/bin/env python3
"""Sanitize production audio policy and PCM feeding with deterministic platform inputs."""

import hashlib
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "Build"))
from native_inputs import inputs_for, load
from validation import publish_evidence


def function(source, signature):
    start = source.index(signature)
    return source[start : source.index("\n}", start) + 2]


def region(source, first, last):
    """From the start of the function `first` to the end of the function `last`."""
    start = source.index(first)
    return source[start : source.index("\n}", source.index(last, start)) + 2]


def main():
    lock = inputs_for(load(ROOT), "apple")
    source = next(item for item in lock["sources"] if item["id"] == "mpv")
    for patch in source["patches"]:
        path = ROOT / patch["path"]
        if hashlib.sha256(path.read_bytes()).hexdigest() != patch["sha256"]:
            raise SystemExit(f"Native patch checksum drift: {path}")

    developer = Path(os.environ["DEVELOPER_DIR"]) if "DEVELOPER_DIR" in os.environ else None
    if developer is None:
        for app in Path("/Applications").glob("Xcode*.app"):
            version = plistlib.loads((app / "Contents/version.plist").read_bytes())
            if version.get("ProductBuildVersion") == lock["toolchain"]["xcode"]["build"]:
                developer = app / "Contents/Developer"
                break
    if developer is None:
        raise SystemExit("Install the pinned Xcode or set DEVELOPER_DIR")
    cache = ROOT / ".build/mpvbuild/git" / (hashlib.sha256(source["url"].encode()).hexdigest() + ".git")
    if not cache.exists():
        raise SystemExit("Run just build first to cache the locked native source")

    with tempfile.TemporaryDirectory(prefix="mpv-native-audio-") as directory:
        work = Path(directory)
        sources = (
            "audio/out/ao_avfoundation.m",
            "audio/out/ao.c",
            "audio/out/buffer.c",
            "player/audio.c",
            "player/command.c",
            "player/playloop.c",
            "player/video.c",
            "video/out/vo.h",
        )
        for name in sources:
            (work / name).parent.mkdir(parents=True, exist_ok=True)
            (work / name).write_bytes(
                subprocess.check_output(["git", "--git-dir", str(cache), "show", f"{source['commit']}:{name}"])
            )
        path = work / "audio/out/ao_avfoundation.m"
        env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
        for patch in source["patches"]:
            subprocess.run(
                [
                    "git",
                    "apply",
                    "--allow-empty",
                    *(f"--include={name}" for name in sources),
                    "--include=audio/out/ao_avfoundation_iec.h",
                    str(ROOT / patch["path"]),
                ],
                cwd=work,
                env=env,
                check=True,
            )
        implementation = path.read_text()
        constants = implementation[
            implementation.index("#define IEC61937_HEADER_SIZE") : implementation.index("static char avfoundation_queue_key;")
        ]
        signatures = [
            "static int64_t CMTimeGetNanoseconds(",
            "static void spdif_reload(",
            "static int64_t avp_current_time_ns(",
            "static void avp_serve_requests(",
            "static void avp_apply_volume(",
            "static void avp_update_transport(",
            "static void avp_set_speed(",
            "static bool avp_stream_tail_drained(",
            "static bool avp_publish_clock(",
        ]
        # The engine's own clock of the output, and the reads that set it.
        buffer = (work / "audio/out/buffer.c").read_text()
        clock_signatures = [
            "struct buffer_state {",
            "static int64_t device_clock_delay(",
            "static void device_clock_rebase(",
            "void ao_output_speed_changed(",
        ]
        read_signatures = ["static int ao_read_data_locked(", "int ao_read_data("]
        (work / "clock.h").write_text(";\n\n".join(function(buffer, signature) for signature in clock_signatures))
        (work / "read.h").write_text("\n\n".join(function(buffer, signature) for signature in read_signatures))
        # What moves that clock: the output's publications, a start, a pause
        # and a reset.
        device_signatures = [
            "#define DEVICE_CLOCK_AHEAD_NS",
            "bool ao_is_playing(",
            "void ao_start(",
            "void ao_set_paused(",
            "void ao_reset(",
        ]
        (work / "device.h").write_text("\n\n".join(function(buffer, signature) for signature in device_signatures))
        (work / "policy.h").write_text(constants + "\n\n".join(function(implementation, signature) for signature in signatures))
        pcm_signatures = [
            "static int64_t CMTimeGetNanoseconds(",
            "static CMTime CMTimeFromNanoseconds(",
            "static void pcm_request_media_data(",
            "static void pcm_cancel_pending_feed(",
            "static void pcm_pause_feeding(",
            "static void pcm_set_feeding(",
            "static bool pcm_init_feeding(",
            "static void pcm_uninit_feeding(",
            "static void pcm_add_credit(",
            "static int pcm_request_samples(",
            "static void feed(struct ao *ao)\n{",
            "static void pcm_start(",
            "static void pcm_stop(",
            "static void pcm_set_pause(",
            "static void pcm_set_speed(",
        ]
        (work / "pcm.h").write_text(
            constants
            + "\nstatic void feed(struct ao *ao);\n"
            + "\n\n".join(function(implementation, signature) for signature in pcm_signatures)
        )
        # A mute end to end: the player's decision, the software gain where the
        # output reads samples, and the Apple PCM output's feed and control.
        mute_signatures = [signature for signature in pcm_signatures if signature != "static void pcm_set_pause("]
        (work / "mute.h").write_text(
            constants
            + "\nstatic void feed(struct ao *ao);\n"
            + "\n\n".join(function(implementation, signature) for signature in mute_signatures + ["static int control("])
        )
        output = (work / "audio/out/ao.c").read_text()
        (work / "gain.h").write_text(region(output, "void ao_set_gain(", "void ao_post_process_data("))
        player = (work / "player/audio.c").read_text()
        (work / "volume.h").write_text(
            function(player, "static bool ao_is_native(")
            + "\n\n"
            + function(player, "static bool ao_is_compressed(")
            + "\n\n"
            + region(player, "static double db_gain(", "void audio_update_volume(")
        )
        # A change of speed without sound: what the option does, and the
        # player's wait for the next picture.
        command = (work / "player/command.c").read_text()
        changed = command.index("    if (opt_ptr == &opts->playback_speed || opt_ptr == &opts->playback_pitch ||")
        video = (work / "player/video.c").read_text()
        (work / "wait.h").write_text(
            "\n\n".join(
                (
                    function((work / "video/out/vo.h").read_text(), "struct voctrl_playback_speed {") + ";",
                    function((work / "player/playloop.c").read_text(), "double get_relative_time("),
                    function(video, "bool video_output_takes_speed_change("),
                    function(video, "static void handle_new_frame("),
                    function(video, "static void update_avsync_before_frame("),
                    "static void speed_option_changed(struct MPContext *mpctx, struct MPOpts *opts, void *opt_ptr)\n{\n"
                    + command[changed : command.index("\n    }\n", changed) + 7]
                    + "}",
                )
            )
        )
        for name, file, flags in (
            ("policy", "policy.m", []),
            ("pcm-mobile", "pcm.m", ["-DTEST_MOBILE=1"]),
            ("pcm-desktop", "pcm.m", ["-DTEST_MOBILE=0"]),
            ("mute", "mute.m", []),
            ("wait", "wait.m", []),
        ):
            executable = work / name
            subprocess.run(
                [
                    str(developer / "Toolchains/XcodeDefault.xctoolchain/usr/bin/clang"),
                    "-isysroot",
                    str(developer / "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"),
                    "-std=c11",
                    "-O1",
                    "-g",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-fsanitize=address,undefined",
                    "-fno-omit-frame-pointer",
                    "-I",
                    str(work),
                    "-framework",
                    "Foundation",
                    "-framework",
                    "AVFoundation",
                    "-framework",
                    "CoreMedia",
                    *flags,
                    str(Path(__file__).with_name(file)),
                    "-o",
                    str(executable),
                ],
                check=True,
            )
            subprocess.run([str(executable)], env=dict(env, ASAN_OPTIONS="detect_leaks=0", UBSAN_OPTIONS="halt_on_error=1"), check=True)
        publish_evidence(
            summary={
                "tests": {"framework": "native", "count": 48, "outcome": "passed", "issues": 0},
                "nativeAudio": {
                    "sanitizers": ["address", "undefined"],
                    "implementationSHA256": hashlib.sha256(implementation.encode()).hexdigest(),
                    "checks": [
                        "IEC periods and malformed data",
                        "loader range overflow",
                        "native clock bounds",
                        "startup recovery",
                        "startup window of a high bit rate",
                        "decoder stalls and source underruns",
                        "EOF tail eligibility",
                        "volume isolation",
                        "compressed output speed and slow-forward fallback",
                        "compressed output clock from the instant of a speed change",
                        "compressed output clock across a change of speed: never back, never flat for a picture",
                        "compressed output clock across a second change while the player's clock still stands",
                        "compressed output clock across a drag of twenty changes: never back, close by; how long it stands is not judged",
                        "compressed output clock at a steady speed",
                        "compressed output clock to the end of the sound soon after a change of speed",
                        "compressed output clock while the sound stands or its clock goes far back",
                        "compressed output clock across a seek, a new start, pause and play",
                        "compressed output clock at a play soon after a change of speed in the pause",
                        "PCM route budget and timer allocation failure",
                        "PCM frozen and runaway renderer clocks",
                        "PCM sustained playback with device-clock drift",
                        "PCM partial reads, source starvation and EOF",
                        "PCM pause, resume, seek and timer teardown",
                        "PCM invalid time and fractional queue capacity",
                        "PCM output speed: renderer rate, preroll, read deadline, pause",
                        "PCM clock from the instant of a speed change, and what the first read after it says",
                        "PCM mute at the renderer: queued sound, a queue filled at 1.5x played at 0.5x, a new output, other outputs",
                        "wait for the next picture across a change of speed without sound: playing, paused, last picture, other outputs",
                    ],
                    "scope": "Production functions with simulated Apple clock/status inputs, including mobile and desktop PCM branches. The mute check reads a stand-in renderer's queue and mute flag. Does not measure audible output or Atmos.",
                },
            }
        )


if __name__ == "__main__":
    main()
