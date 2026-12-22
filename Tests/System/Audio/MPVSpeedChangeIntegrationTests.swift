#if os(macOS) || os(iOS) || os(tvOS)
import Foundation
import Libmpv
@testable import MPVUI
import Testing

/// Changes the speed during playback on the real audio output and samples the
/// timeline every 20 ms. A refill from the playing position shows as a seek,
/// or as a timeline that stands still while the output starts again. The clips
/// have a key frame every 5 s, so an exact refill decodes from an earlier one.
@Suite(.tags(.system), .serialized, .enabled(
    if: ProcessInfo.processInfo.environment["MPVUI_RUN_NATIVE_AUDIO_TESTS"] == "1"
))
@MainActor
struct MPVSpeedChangeIntegrationTests {

    private typealias Session = NativeAudioSession

    private struct Sample {

        let elapsed: Double
        let position: Double
        let audio: Double
        let seeking: Bool
        let idle: Bool
    }

    /// The machine left too long between two samples to judge the clocks.
    private struct Starved: Error, CustomStringConvertible {

        let description: String
    }

    private struct Window {

        let samples: [Sample]
        /// How long the change took to return, in seconds.
        let call: Double
        /// What the PCM output said of the change.
        let notes: [String]
        let seeks: Int
        let restarts: Int
        let reconfigs: Int

        /// The samples of the window's earlier half, from the one after the
        /// change, and of its later half.
        var halves: (earlier: [Sample], later: [Sample]) {
            let middle = samples[samples.count - 1].elapsed / 2
            return (samples.dropFirst().filter { $0.elapsed <= middle }, samples.filter { $0.elapsed >= middle })
        }

        /// The longest time between two samples, without the change's own.
        var largestGap: Double {
            zip(samples, samples.dropFirst())
                .enumerated()
                .map { $1.1.elapsed - $1.0.elapsed - ($0 == 0 ? call : 0) }
                .max() ?? .infinity
        }

        static func rate(_ samples: some BidirectionalCollection<Sample>, _ value: KeyPath<Sample, Double>) -> Double {
            guard let first = samples.first, let last = samples.last else { return .nan }

            return (last[keyPath: value] - first[keyPath: value]) / (last.elapsed - first.elapsed)
        }

        /// Longest real time a clock stood still, in seconds. An unavailable
        /// value counts as standing still.
        func longestStill(_ value: KeyPath<Sample, Double>) -> Double {
            var longest = 0.0
            var since = samples[0].elapsed
            for (previous, sample) in zip(samples, samples.dropFirst()) {
                if abs(sample[keyPath: value] - previous[keyPath: value]) > 0.0005 {
                    since = sample.elapsed
                } else {
                    longest = max(longest, sample.elapsed - since)
                }
            }
            return longest
        }

        /// Media seconds per real second over the whole window.
        func rate(_ value: KeyPath<Sample, Double>) -> Double {
            Self.rate(samples, value)
        }
    }

    // Test arguments are read off the main actor.
    private nonisolated static let fixtures = ["video-h264-speed.mkv", "video-h264-speed-eac3.mkv"]

    /// Sound and picture are in step while their sampled clocks are this
    /// close, as `avsync` would be.
    private static let inStep = 0.1

    /// Where the sound is against the picture over a window: the median of
    /// `audio-pts` less `time-pos`, with the set delay added, as `avsync`
    /// reads it. `avsync` itself reads 0 unless both are playing, so it reads
    /// 0 while the sound drains after a seek near the end.
    private static func offset(_ samples: [Sample], delay: Double) -> Double {
        let offsets = samples.filter { $0.audio.isFinite && $0.position.isFinite }.map { $0.audio - $0.position + delay }.sorted()
        return offsets.isEmpty ? .nan : offsets[offsets.count / 2]
    }

    @Test(arguments: fixtures, [1.5, 1.25, 0.75, 0.5])
    func `speed change keeps picture and sound going`(fixture: String, speed: Double) async throws {
        try await judged {
            let audio = try Session(options: ["vid": "auto", "mute": "yes"])
            defer { audio.close() }
            try await audio.load(TestPaths.testMedia(fixture))
            let compressed = fixture.contains("eac3")
            try await audio.wait("playback reaches the middle of a key frame interval") {
                audio.number("time-pos") >= 2.5 && (!compressed || audio.nativeClockStarts > 0)
            }
            let format = audio.string("audio-out-params/format")
            #expect(audio.string("current-ao") == "avfoundation")
            #expect(format.contains("spdif") == compressed)

            let changed = try await sample(audio, for: 4) { try audio.set("speed", String(speed)) }
            try check(changed, from: 1, to: speed, compressed: compressed, label: "\(fixture) 1 to \(speed)")
            let back = try await sample(audio, for: 2) { try audio.set("speed", "1") }
            try check(back, from: speed, to: 1, compressed: compressed, label: "\(fixture) \(speed) to 1")

            #expect(audio.string("audio-out-params/format") == format, "The output keeps its format")
            #expect(abs(audio.number("avsync")) < 0.1)
        }
    }

    @Test(arguments: fixtures)
    func `a change from above to below normal speed keeps picture and sound going`(fixture: String) async throws {
        try await judged {
            let audio = try Session(options: ["vid": "auto", "mute": "yes"])
            defer { audio.close() }
            try await audio.load(TestPaths.testMedia(fixture))
            let compressed = fixture.contains("eac3")
            try await audio.wait("playback starts") {
                audio.number("time-pos") >= 1 && (!compressed || audio.nativeClockStarts > 0)
            }
            try audio.set("speed", "1.5")
            try await Task.sleep(for: .milliseconds(1500))
            let format = audio.string("audio-out-params/format")

            let slower = try await sample(audio, for: 4) { try audio.set("speed", "0.5") }
            try check(slower, from: 1.5, to: 0.5, compressed: compressed, label: "\(fixture) 1.5 to 0.5")
            #expect(audio.string("audio-out-params/format") == format, "The output keeps its format")
            #expect(abs(audio.number("avsync")) < 0.1)
        }
    }

    @Test(arguments: fixtures)
    func `output speed holds across pause and seek`(fixture: String) async throws {
        try await judged {
            let audio = try Session(options: ["vid": "auto", "mute": "yes"])
            defer { audio.close() }
            try await audio.load(TestPaths.testMedia(fixture))
            try await audio.wait("playback starts") { audio.number("time-pos") >= 1 }
            try audio.set("speed", "1.5")
            try await Task.sleep(for: .milliseconds(500))

            try audio.set("pause", "yes")
            try await audio.wait("paused") { audio.string("core-idle") == "yes" }
            try await Task.sleep(for: .milliseconds(300))
            let resumed = try await sample(audio, for: 2) { try audio.set("pause", "no") }
            #expect(resumed.seeks == 0 && resumed.reconfigs == 0)
            #expect(abs(resumed.rate(\.position) / 1.5 - 1) < 0.08, "\(resumed.rate(\.position))")
            #expect(abs(resumed.rate(\.audio) / 1.5 - 1) < 0.08, "\(resumed.rate(\.audio))")

            audio.drainEvents()
            let starts = audio.nativeClockStarts
            try audio.command(["seek", "15", "absolute+exact"])
            try await audio.wait("seek lands") { abs(audio.number("time-pos") - 15) < 0.3 && audio.string("seeking") == "no" }
            // The compressed output primes a new item after a seek, at any speed;
            // its clock stands still until the item plays.
            if fixture.contains("eac3") {
                try await audio.wait("the compressed clock starts again") { audio.nativeClockStarts > starts }
            }
            try await Task.sleep(for: .milliseconds(300))
            let sought = try await sample(audio, for: 2) {}
            try check(sought, from: 1.5, to: 1.5, compressed: fixture.contains("eac3"), label: "\(fixture) after a seek at 1.5")
            let offset = Self.offset(sought.samples, delay: audio.number("audio-delay"))
            print(String(
                format: "SPEED %@ after a seek to 15 s at 1.5: sound against picture %.0f ms, avsync %.0f ms",
                fixture,
                offset * 1000,
                audio.number("avsync") * 1000
            ))
            // The compressed output is fed to the end of this clip by now and
            // drains; the sound is then off the picture, which is not fixed yet.
            if fixture.contains("eac3") {
                withKnownIssue("The compressed sound is off the picture after a seek near the end", isIntermittent: true) {
                    #expect(abs(offset) < Self.inStep, "\(fixture): sound against picture \(offset) s after the seek")
                }
            } else {
                #expect(abs(offset) < Self.inStep, "\(fixture): sound against picture \(offset) s after the seek")
            }
        }
    }

    /// A seek far from the end of a long title, outside what the outputs read
    /// ahead: the sound is in step with the picture at once.
    @Test(arguments: ["video-h264-speed-long.mkv", "video-h264-speed-long-eac3.mkv"])
    func `a seek far from the end keeps sound and picture in step`(fixture: String) async throws {
        try await judged {
            let audio = try Session(options: ["vid": "auto", "mute": "yes"])
            defer { audio.close() }
            try await audio.load(TestPaths.testMedia(fixture))
            let compressed = fixture.contains("eac3")
            try await audio.wait("playback starts") {
                audio.number("time-pos") >= 1 && (!compressed || audio.nativeClockStarts > 0)
            }
            try audio.set("speed", "1.5")
            try await Task.sleep(for: .milliseconds(500))

            audio.drainEvents()
            let starts = audio.nativeClockStarts
            try audio.command(["seek", "60", "absolute+exact"])
            try await audio.wait("seek lands") { abs(audio.number("time-pos") - 60) < 0.3 && audio.string("seeking") == "no" }
            if compressed {
                try await audio.wait("the compressed clock starts again") { audio.nativeClockStarts > starts }
            }
            try await Task.sleep(for: .milliseconds(300))
            let sought = try await sample(audio, for: 2) {}
            try check(sought, from: 1.5, to: 1.5, compressed: compressed, label: "\(fixture) after a seek to 60 s at 1.5")
            let offset = Self.offset(sought.samples, delay: audio.number("audio-delay"))
            print(String(
                format: "SPEED %@ after a seek to 60 s at 1.5: sound against picture %.0f ms, avsync %.0f ms",
                fixture,
                offset * 1000,
                audio.number("avsync") * 1000
            ))
            #expect(abs(offset) < Self.inStep, "\(fixture): sound against picture \(offset) s after the seek")
        }
    }

    /// The check above, on clocks made up as they read while the sound
    /// drains: both run at 1.5, the picture's in whole frames, and `avsync`
    /// would read 0. Sound 300 ms ahead must fail it, and the set delay is
    /// taken into account.
    @Test
    func `the sampled offset catches sound 300 ms off the picture`() {
        let steady = (0 ..< 100).map { index in
            let elapsed = Double(index) * 0.02
            let audio = 15 + elapsed * 1.5
            return Sample(elapsed: elapsed, position: (audio * 24).rounded(.down) / 24, audio: audio, seeking: false, idle: false)
        }
        let shifted = { (by: Double) in
            steady.map { Sample(elapsed: $0.elapsed, position: $0.position, audio: $0.audio + by, seeking: false, idle: false) }
        }
        #expect(abs(Self.offset(steady, delay: 0)) < Self.inStep)
        #expect(!(abs(Self.offset(shifted(0.3), delay: 0)) < Self.inStep))
        #expect(!(abs(Self.offset(shifted(-0.3), delay: 0)) < Self.inStep))
        #expect(abs(Self.offset(shifted(0.3), delay: -0.3)) < Self.inStep)
        #expect(Self.offset([], delay: 0).isNaN)
    }

    /// With the phone locked the player turns the picture off and plays the
    /// sound on; the position is then the sound's. The remote's rate command
    /// offers 0.5 and 2. Below 1 a compressed item that cannot play slow
    /// forward goes back to PCM, which this logs: on the phone, that is the
    /// case where the position may skip.
    @Test(arguments: fixtures, [0.5, 2.0])
    func `a speed change with the picture off keeps the sound going`(fixture: String, speed: Double) async throws {
        try await judged {
            let audio = try Session(options: ["vid": "auto", "mute": "yes"])
            defer { audio.close() }
            try await audio.load(TestPaths.testMedia(fixture))
            let compressed = fixture.contains("eac3")
            try await audio.wait("playback reaches the middle of a key frame interval") {
                audio.number("time-pos") >= 2.5 && (!compressed || audio.nativeClockStarts > 0)
            }
            let format = audio.string("audio-out-params/format")
            try audio.set("vid", "no")
            try await audio.wait("the picture is off") { audio.string("current-tracks/video/id").isEmpty }
            try await Task.sleep(for: .milliseconds(1000))

            let changed = try await sample(audio, for: 4) { try audio.set("speed", String(speed)) }
            audio.drainEvents()
            let fallback = audio.logs.contains("cannot play below speed 1")
            print(
                "SPEED \(fixture) without the picture, 1 to \(speed): the output said it cannot play below speed 1: \(fallback ? "yes" : "no")"
            )
            try check(
                changed,
                from: 1,
                to: speed,
                compressed: compressed,
                soundOnly: true,
                label: "\(fixture) without the picture, 1 to \(speed)"
            )
            let back = try await sample(audio, for: 2) { try audio.set("speed", "1") }
            try check(
                back,
                from: speed,
                to: 1,
                compressed: compressed,
                soundOnly: true,
                label: "\(fixture) without the picture, \(speed) to 1"
            )
            #expect(audio.string("audio-out-params/format") == format, "The output keeps its format")
        }
    }

    @Test(arguments: fixtures)
    func `playback opened at speed plays at it from the start`(fixture: String) async throws {
        try await judged {
            let audio = try Session(options: ["vid": "auto", "mute": "yes", "speed": "1.5"])
            defer { audio.close() }
            try await audio.load(TestPaths.testMedia(fixture))
            let compressed = fixture.contains("eac3")
            // The compressed clock stands still while a new item primes.
            try await audio.wait("playback starts") {
                audio.number("time-pos") >= 1.5 && (!compressed || audio.nativeClockStarts > 0)
            }
            #expect(audio.string("audio-out-params/format").contains("spdif") == compressed)
            let window = try await sample(audio, for: 3) {}
            try check(window, from: 1.5, to: 1.5, compressed: compressed, label: "\(fixture) opened at 1.5")
            #expect(abs(audio.number("avsync")) < 0.1)
        }
    }

    /// Runs `body` again, twice at most, when one of its windows could not be
    /// judged. A window is never passed or failed on readings that far apart.
    private func judged(_ body: () async throws -> Void) async throws {
        for _ in 0 ..< 2 {
            do {
                return try await body()
            } catch let starved as Starved {
                print("SPEED void, measured again: \(starved)")
            }
        }
        try await body()
    }

    /// Samples position, audio position, seeking and core-idle every 20 ms,
    /// starting just before `change`, and counts the events in that time.
    private func sample(_ audio: Session, for seconds: Double, after change: () throws -> Void) async throws -> Window {
        audio.drainEvents()
        let seeks = audio.count(MPV_EVENT_SEEK)
        let restarts = audio.count(MPV_EVENT_PLAYBACK_RESTART)
        let reconfigs = audio.count(MPV_EVENT_AUDIO_RECONFIG)
        let logged = audio.logs.utf8.count
        let clock = ContinuousClock()
        let start = clock.now
        var samples: [Sample] = []

        func take() {
            samples.append(Sample(
                elapsed: start.duration(to: clock.now) / .seconds(1),
                position: audio.number("time-pos"),
                audio: audio.number("audio-pts"),
                seeking: audio.string("seeking") == "yes",
                idle: audio.string("core-idle") == "yes"
            ))
        }

        take()
        let changing = clock.now
        try change()
        let call = changing.duration(to: clock.now) / .seconds(1)
        while samples[samples.count - 1].elapsed < seconds {
            try await Task.sleep(for: .milliseconds(20))
            audio.drainEvents()
            take()
        }
        return Window(
            samples: samples,
            call: call,
            notes: audio.speedNotes(from: logged),
            seeks: audio.count(MPV_EVENT_SEEK) - seeks,
            restarts: audio.count(MPV_EVENT_PLAYBACK_RESTART) - restarts,
            reconfigs: audio.count(MPV_EVENT_AUDIO_RECONFIG) - reconfigs
        )
    }

    /// Neither clock may go back, jump ahead or stand still. `time-pos` is the
    /// core's frame clock: only a seek or a refill moves it back. `audio-pts`
    /// is the output's clock. The compressed output passes on the player's own
    /// clock, which steps back once, soon after a change to a faster speed.
    /// Without the picture `time-pos` is the sound's clock as well. A window
    /// sampled too thinly throws and is not judged.
    private func check(
        _ window: Window,
        from: Double,
        to speed: Double,
        compressed: Bool,
        soundOnly: Bool = false,
        label: String
    ) throws {
        let still = window.longestStill(\.position)
        let audioStill = window.longestStill(\.audio)
        let rate = window.rate(\.position)
        let audioRate = window.rate(\.audio)
        let pairs = Array(zip(window.samples, window.samples.dropFirst()))
        let back = pairs.map { $1.position - $0.position }.min() ?? 0
        let audioBack = pairs.map { $1.audio - $0.audio }.min() ?? 0
        print(String(
            format: "SPEED %@: longest still %.0f ms, audio still %.0f ms, rate %.3f, audio rate %.3f, largest step back %.0f ms, audio step back %.0f ms, seeking %d, idle %d, seeks %d, restarts %d, reconfigs %d",
            label,
            still * 1000,
            audioStill * 1000,
            rate,
            audioRate,
            max(-back, 0) * 1000,
            max(-audioBack, 0) * 1000,
            window.samples.filter(\.seeking).count,
            window.samples.filter(\.idle).count,
            window.seeks,
            window.restarts,
            window.reconfigs
        ))
        print(String(
            format: "SPEED %@: the change returned after %.0f ms, largest gap between samples %.0f ms%@",
            label,
            window.call * 1000,
            window.largestGap * 1000,
            window.notes.map { "; " + $0 }.joined()
        ))
        guard window.largestGap <= 0.06 else {
            throw Starved(description: String(format: "%@: %.0f ms between two samples", label, window.largestGap * 1000))
        }

        #expect(!window.samples.contains { $0.seeking }, "\(label): seeking")
        #expect(!window.samples.contains { $0.idle }, "\(label): core idle")
        #expect(window.seeks == 0 && window.restarts == 0, "\(label): refill")
        #expect(window.reconfigs == 0, "\(label): audio output rebuilt")
        // The clips have 24 pictures a second. One picture lasts longer below
        // speed 1, so the limit is its length and what the sampling adds.
        let limit = soundOnly ? 0.1 : 1 / (24 * min(speed, 1)) + 0.06
        #expect(still < limit, "\(label): stood still \(still) s, allowed \(limit) s")
        #expect(audioStill < 0.1, "\(label): sound clock stood still \(audioStill) s")
        #expect(abs(rate / speed - 1) < 0.05, "\(label): position rate \(rate)")
        if compressed {
            checkCompressedRate(window, from: from, to: speed, label: label)
        } else {
            #expect(abs(audioRate / speed - 1) < 0.05, "\(label): audio rate \(audioRate)")
        }

        // Neither clock jumps ahead between two samples. The frame clock never
        // steps back, the sound clock by under 5 ms; on a rise the compressed
        // one once, within 250 ms of the change, by up to 70 ms. Without the
        // picture the frame clock is the sound's and is judged as it.
        var steps: [String] = []
        var playerSteps: [String] = []
        for (previous, sample) in pairs {
            let allowed = (sample.elapsed - previous.elapsed) * max(speed, from, 1) + 0.15
            func judge(_ clock: String, _ before: Double, _ after: Double, sound: Bool) {
                let step = after - before
                let text = String(format: "%@ %.3f to %.3f at %.2f s", clock, before, after, sample.elapsed)
                if sound && step > -0.07 && step <= -0.005 && compressed && speed > from && sample.elapsed <= 0.25 {
                    playerSteps.append(text)
                } else if !(step > (sound ? -0.005 : -0.001) && step < allowed) {
                    steps.append(text)
                }
            }
            judge("time-pos", previous.position, sample.position, sound: soundOnly)
            judge("audio-pts", previous.audio, sample.audio, sound: true)
        }
        #expect(steps.isEmpty, "\(label): \(steps.prefix(5))")
        #expect(
            playerSteps.count <= (soundOnly ? 2 : 1),
            "\(label): the player's clock stepped back more than once: \(playerSteps)"
        )
    }

    /// The compressed output passes on the player's own clock. It plays the
    /// new speed, but at the change it may move once, so the later half of the
    /// window is judged by its rate and the earlier half by how far the clock
    /// got from the new speed.
    private func checkCompressedRate(_ window: Window, from: Double, to speed: Double, label: String) {
        let (earlier, later) = window.halves
        guard let first = earlier.first, let last = earlier.last else {
            Issue.record("\(label): no samples in the earlier half")
            return
        }

        let moved = last.audio - first.audio - speed * (last.elapsed - first.elapsed)
        let rate = Window.rate(later, \.audio)
        print(String(
            format: "SPEED %@: the sound clock moved %.0f ms in the earlier half, rate %.3f in the later one",
            label,
            moved * 1000,
            rate
        ))
        #expect(abs(rate / speed - 1) < 0.05, "\(label): audio rate \(rate)")
        if speed < from {
            #expect(abs(moved) < 0.12, "\(label): the sound clock moved \(moved) s")
            withKnownIssue("The compressed sound clock runs ahead once after a change to a slower speed", isIntermittent: true) {
                #expect(abs(moved) < 0.07, "\(label): the sound clock moved \(moved) s")
            }
        } else {
            #expect(abs(moved) < 0.07, "\(label): the sound clock moved \(moved) s")
        }
    }
}

#endif
