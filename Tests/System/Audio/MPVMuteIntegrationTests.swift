#if os(macOS) || os(iOS) || os(tvOS)
import AVFoundation
import Foundation
import Libmpv
@testable import MPVUI
import Testing

/// Sets the player's mute on the real PCM output and reads the renderer's own
/// mute back. A mute in the samples is heard only after the two seconds of
/// sound queued in the renderer; the renderer's mute acts on what it plays.
@Suite(.tags(.system), .serialized, .enabled(
    if: ProcessInfo.processInfo.environment["MPVUI_RUN_NATIVE_AUDIO_TESTS"] == "1"
))
@MainActor
struct MPVMuteIntegrationTests {

    /// The size of one block the system renders, read from the session.
    private static var ioBuffer: String {
        #if os(iOS) || os(tvOS)
        let session = AVAudioSession.sharedInstance()
        return String(
            format: "ioBufferDuration %.4f s (%.0f frames at %.0f Hz), outputLatency %.4f s",
            session.ioBufferDuration,
            session.ioBufferDuration * session.sampleRate,
            session.sampleRate,
            session.outputLatency
        )
        #else
        return "ioBufferDuration not available on macOS"
        #endif
    }

    /// The output's own log line, "PCM lookahead bound: 2.000 s".
    private static func lookahead(_ logs: String) -> Double? {
        guard let line = logs.components(separatedBy: "\n").last(where: { $0.contains("PCM lookahead bound: ") }) else {
            return nil
        }

        return Double(line.components(separatedBy: "PCM lookahead bound: ")[1].components(separatedBy: " ")[0])
    }

    @Test
    func `the renderer's own mute follows the command within 25 ms`() async throws {
        // A phone bounds the queue by itself; a Mac only when asked to.
        let audio = try NativeAudioSession(options: ["ao-avfoundation-max-lookahead": "2"])
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("video-h264-speed.mkv"))
        try await audio.wait("three seconds of sound played") { audio.number("audio-pts") >= 3 }
        #expect(audio.string("current-ao") == "avfoundation")
        #expect(!audio.string("audio-out-params/format").contains("spdif"))
        let bound = try #require(Self.lookahead(audio.logs), "No PCM lookahead bound in the log")
        #expect(bound >= 2, "The PCM lookahead bound is \(bound) s")

        // From a known state: neither the player nor the renderer muted. The
        // session's volume of 0 keeps the sound silent throughout.
        try audio.set("mute", "no")
        try audio.set("ao-mute", "no")
        try #require(audio.string("ao-mute") == "no")

        let clock = ContinuousClock()
        var times: [Duration] = []
        for press in 0 ..< 20 {
            let wanted = press.isMultiple(of: 2) ? "yes" : "no"
            let start = clock.now
            try audio.set("mute", wanted)
            while audio.string("ao-mute") != wanted, start.duration(to: clock.now) < .seconds(1) {}
            times.append(start.duration(to: clock.now))
            #expect(audio.string("ao-mute") == wanted, "Press \(press + 1): the renderer's mute did not follow")
        }

        let milliseconds = times.map { String(format: "%.2f", $0 / .milliseconds(1)) }
        print("MUTE renderer follows the command (ms): \(milliseconds.joined(separator: " "))")
        print("MUTE \(Self.ioBuffer) lookahead bound \(bound) s")
        for (press, time) in times.enumerated() {
            #expect(time <= .milliseconds(25), "Press \(press + 1) took \(time)")
        }
    }
}
#endif
