#if os(iOS)
import AVFoundation
import CoreMedia
import Foundation
import Libmpv
@testable import MPVUI
import ObjectiveC
import QuartzCore
import Testing

/// Changes the speed with the picture output of the phone: frames timed by
/// media time on a layer of their own. The layer's timebase is read every
/// millisecond. It must play the new speed at once, a frame made before the
/// change must not set the old speed back, and its time never steps back or
/// jumps ahead.
/// Every frame handed to the layer's renderer is recorded too: the picture
/// on screen is the newest one whose time the timebase has reached, and none
/// may stay longer than one and a half frames at the slower speed, the last
/// one included: new pictures must come until the readings end. A window with
/// readings over 30 ms apart is void and measured once more.
@Suite(.tags(.system), .serialized, .enabled(
    if: ProcessInfo.processInfo.environment["MPVUI_RUN_NATIVE_AUDIO_TESTS"] == "1"
))
@MainActor
struct MPVSpeedPictureIntegrationTests {

    /// The frames handed to a renderer while the test records; the suite
    /// runs one title at a time.
    final class Frames: @unchecked Sendable {

        static let shared = Frames()
        private let lock = NSLock()
        private var recording = false
        private var frames: [Frame] = []

        fileprivate func record(_ pts: Double) {
            let host = CACurrentMediaTime()
            lock.lock()
            if recording {
                frames.append(Frame(host: host, pts: pts))
            }
            lock.unlock()
        }

        fileprivate func start() {
            lock.lock()
            recording = true
            frames = []
            lock.unlock()
        }

        fileprivate func stop() -> [Frame] {
            lock.lock()
            defer { lock.unlock() }
            recording = false
            return frames
        }
    }

    fileprivate struct Frame {

        let host: Double
        let pts: Double
    }

    private struct Reading {

        let host: Double
        let time: Double
        let rate: Double
        /// The host time once it was taken: a busy machine may stop the
        /// thread in the middle of a reading.
        let taken: Double
    }

    /// The machine left too long between two readings to judge the window.
    private struct Starved: Error, CustomStringConvertible {

        let description: String
    }

    /// Reads a timebase every millisecond on a thread of its own.
    private final class Reader: @unchecked Sendable {

        private let lock = NSLock()
        private let timebase: CMTimebase
        private var readings: [Reading] = []
        private var running = true

        init(_ timebase: CMTimebase) {
            self.timebase = timebase
            Thread.detachNewThread { [self] in
                while true {
                    let reading = Reading(
                        host: CACurrentMediaTime(),
                        time: CMTimebaseGetTime(self.timebase).seconds,
                        rate: CMTimebaseGetRate(self.timebase),
                        taken: CACurrentMediaTime()
                    )
                    lock.lock()
                    readings.append(reading)
                    let going = running
                    lock.unlock()
                    if !going {
                        return
                    }
                    usleep(1000)
                }
            }
        }

        func stop() -> [Reading] {
            lock.lock()
            running = false
            let all = readings
            lock.unlock()
            return all
        }
    }

    /// A picture on screen, from the reading that first saw it to the one
    /// that saw the next, in seconds after the change.
    private struct Picture {

        let pts: Double
        let start: Double
        let end: Double
        /// The time between the reading that ended it and the one before.
        let gap: Double

        var length: Double {
            end - start
        }
    }

    private static var recording = false

    // Test arguments are read off the main actor.
    private nonisolated static let changes: [(String, Double, Double)] = [
        ("video-h264-speed.mkv", 1, 1.5),
        ("video-h264-speed.mkv", 1.5, 1),
        ("video-h264-speed.mkv", 1, 0.5),
        ("video-h264-speed.mkv", 1.5, 0.5),
        ("video-h264-speed-eac3.mkv", 1.5, 1),
        ("video-h264-speed-eac3.mkv", 1, 0.5),
        ("video-h264-speed-eac3.mkv", 1.5, 0.5),
    ]

    /// Where in a frame the change comes: a third and two thirds of a frame
    /// after one is due, and as one is due.
    private nonisolated static let phases = [0.0, 1.0 / 3, 2.0 / 3]

    /// Records each frame the picture output hands to a renderer of this
    /// class, then hands it on.
    private static func record(_ renderer: AVSampleBufferVideoRenderer) throws {
        guard !recording else { return }

        let type = try #require(object_getClass(renderer))
        let enqueue = NSSelectorFromString("enqueueSampleBuffer:")
        let recorder = #selector(AVSampleBufferVideoRenderer.speedPictureEnqueue(_:))
        let original = try #require(class_getInstanceMethod(type, enqueue))
        let replacement = try #require(class_getInstanceMethod(AVSampleBufferVideoRenderer.self, recorder))
        class_addMethod(type, enqueue, method_getImplementation(original), method_getTypeEncoding(original))
        class_addMethod(type, recorder, method_getImplementation(replacement), method_getTypeEncoding(replacement))
        try method_exchangeImplementations(
            #require(class_getInstanceMethod(type, enqueue)),
            #require(class_getInstanceMethod(type, recorder))
        )
        recording = true
    }

    /// A session with the phone's picture output on `layer`, decoded and
    /// composed as the phone's player does.
    private static func session(_ layer: AVSampleBufferDisplayLayer, options: [String: String] = [:]) throws -> NativeAudioSession {
        layer.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        let address = Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque())
        return try NativeAudioSession(options: [
            "vo": "avfoundation",
            "wid": String(address),
            "avfoundation-presentation": "media",
            "video-timing-offset": "0",
            "avfoundation-pip-composite-osd": "yes",
            "hwdec": "auto-safe",
            "vid": "auto",
            "mute": "yes",
        ].merging(options) { _, new in new })
    }

    /// The pictures on screen, one after another. The last reading ends the
    /// last one, so a picture that nothing follows is as long as the rest of
    /// the readings.
    private static func pictures(_ frames: [Frame], _ readings: [Reading], change: Double) -> [Picture] {
        var seen: [(index: Int, pts: Double)] = []
        for (index, reading) in readings.enumerated() {
            let pts = frames.filter { $0.host <= reading.host && $0.pts <= reading.time + 0.0005 }.map(\.pts).max()
            if let pts, seen.last?.pts != pts {
                seen.append((index, pts))
            }
        }
        let ends = seen.dropFirst().map(\.index) + [readings.count - 1]
        return zip(seen, ends).map { picture, end in
            Picture(
                pts: picture.pts,
                start: readings[picture.index].host - change,
                end: readings[end].host - change,
                gap: readings[end].host - readings[max(end - 1, 0)].host
            )
        }
    }

    /// The pictures whose length counts: those on screen from just before
    /// the change until 400 ms after it, and the last one wherever it
    /// starts, so new pictures must come until the readings end.
    private static func judged(_ pictures: [Picture]) -> [Picture] {
        pictures.enumerated()
            .filter { $1.end > 0 && ($1.start < 0.4 || $0 == pictures.count - 1) }
            .map(\.element)
    }

    /// The judged pictures that stayed longer than `limit`. Each length is
    /// read to the reading that saw the next picture, so the gap before that
    /// reading is allowed on top.
    private static func held(_ pictures: [Picture], limit: Double) -> [Picture] {
        judged(pictures).filter { $0.length > limit + $0.gap }
    }

    @Test(arguments: 0 ..< 7, phases)
    func `the picture plays a new speed at once`(index: Int, phase: Double) async throws {
        try await measured {
            let (fixture, from, to) = Self.changes[index]
            let label = String(format: "%@ %.2f to %.2f, %.0f %% into a frame", fixture, from, to, phase * 100)
            let layer = AVSampleBufferDisplayLayer()
            try Self.record(layer.sampleBufferRenderer)
            let audio = try Self.session(layer)
            defer { audio.close() }
            try await audio.load(TestPaths.testMedia(fixture))
            let compressed = fixture.contains("eac3")
            try await audio.wait("playback starts") {
                audio.number("time-pos") >= 1 && (!compressed || audio.nativeClockStarts > 0)
            }
            #expect(audio.string("current-vo") == "avfoundation")
            if from != 1 {
                try audio.set("speed", String(from))
            }
            try await Task.sleep(for: .milliseconds(1500))
            let timebase = try #require(layer.controlTimebase)

            audio.drainEvents()
            let logged = audio.logs.utf8.count
            Frames.shared.start()
            let reader = Reader(timebase)
            defer { _ = reader.stop() }
            try await Task.sleep(for: .milliseconds(300))
            // The clips are 24 frames a second from time 0.
            let due = ((CMTimebaseGetTime(timebase).seconds * 24).rounded(.down) + 1 + phase) / 24
            let deadline = CACurrentMediaTime() + 0.2
            while CMTimebaseGetTime(timebase).seconds < due, CACurrentMediaTime() < deadline {
                usleep(200)
            }
            let at = CMTimebaseGetTime(timebase).seconds
            let change = CACurrentMediaTime()
            try audio.set("speed", String(to))
            let call = CACurrentMediaTime() - change
            let reached = (at * 24).truncatingRemainder(dividingBy: 1)
            print(String(format: "PICTURE %@: the change came %.0f %% into a frame, at %.3f s", label, reached * 100, at))
            try await Task.sleep(for: .milliseconds(1000))
            let readings = reader.stop()
            let frames = Frames.shared.stop()
            audio.drainEvents()
            printCall(call, notes: audio.speedNotes(from: logged), label: label)
            try check(readings, change: change, from: from, to: to, compressed: compressed, label: label)
            #expect(at >= due && at < due + 0.25 / 24, "\(label): the change came at \(at) s, not at \(due) s")
            checkPictures(frames, readings, change: change, from: from, to: to, label: label)
        }
    }

    /// Without sound the picture output alone takes the change, so nothing
    /// is filled again from the playing place. No sound clock sets the wait
    /// for the next picture right either.
    @Test(arguments: [1.5, 0.5])
    func `a title without sound changes speed without a refill`(speed: Double) async throws {
        try await measured {
            let layer = AVSampleBufferDisplayLayer()
            try Self.record(layer.sampleBufferRenderer)
            let audio = try Self.session(layer, options: ["aid": "no"])
            defer { audio.close() }
            try audio.command(["loadfile", TestPaths.testMedia("video-h264-speed.mkv").path])
            try await audio.wait("the picture output opens") { audio.string("current-vo") == "avfoundation" }
            try audio.set("pause", "no")
            try await audio.wait("playback reaches the middle of a key frame interval") { audio.number("time-pos") >= 2.5 }
            let timebase = try #require(layer.controlTimebase)
            audio.drainEvents()
            let seeks = audio.count(MPV_EVENT_SEEK)
            let restarts = audio.count(MPV_EVENT_PLAYBACK_RESTART)

            Frames.shared.start()
            let reader = Reader(timebase)
            defer { _ = reader.stop() }
            try await Task.sleep(for: .milliseconds(300))
            let change = CACurrentMediaTime()
            try audio.set("speed", String(speed))
            let call = CACurrentMediaTime() - change
            try await Task.sleep(for: .milliseconds(1000))
            audio.drainEvents()
            let readings = reader.stop()
            let frames = Frames.shared.stop()
            let label = "no sound, 1 to \(speed)"
            printCall(call, notes: [], label: label)
            try check(readings, change: change, from: 1, to: speed, label: label)
            checkPictures(frames, readings, change: change, from: 1, to: speed, label: label)
            #expect(audio.count(MPV_EVENT_SEEK) == seeks && audio.count(MPV_EVENT_PLAYBACK_RESTART) == restarts, "refill")
        }
    }

    /// The check itself, on made-up readings of a second and a bit: frames
    /// that go on pass it, and ones that end with the change or later leave
    /// a picture that nothing follows, which it must find.
    @Test(arguments: [nil, 0, 0.2, 0.7] as [Double?])
    func `a picture that nothing follows is found`(stop: Double?) {
        let readings = (-300 ... 1000).map {
            let host = 10 + Double($0) / 1000
            return Reading(host: host, time: host - 5, rate: 1, taken: host)
        }
        let frames = (0 ..< 240).map { Frame(host: 0, pts: Double($0) / 24) }.filter { $0.pts <= 5 + (stop ?? 5) }

        let held = Self.held(Self.pictures(frames, readings, change: 10), limit: 1.5 / 24)
        #expect(held.count == (stop == nil ? 0 : 1), "\(held)")
    }

    /// Runs `body` again, once, when its window could not be judged. A window
    /// is never passed or failed on readings that far apart.
    private func measured(_ body: () async throws -> Void) async throws {
        do {
            return try await body()
        } catch let starved as Starved {
            print("PICTURE void, measured again: \(starved)")
        }
        try await body()
    }

    /// Prints how long the change took to return, what the PCM output said of
    /// it, and how busy the machine was.
    private func printCall(_ call: Double, notes: [String], label: String) {
        var load = [0.0]
        getloadavg(&load, 1)
        print(String(
            format: "PICTURE %@: the change returned after %.1f ms, load %.1f%@",
            label,
            call * 1000,
            load[0],
            notes.map { "; " + $0 }.joined()
        ))
    }

    private func checkPictures(_ frames: [Frame], _ readings: [Reading], change: Double, from: Double, to: Double, label: String) {
        let pictures = Self.pictures(frames, readings, change: change)
        let limit = 1.5 / (24 * min(from, to))
        let long = Self.held(pictures, limit: limit).map {
            String(format: "%.0f+%.0f ms (frame %.3f)", $0.start * 1000, $0.length * 1000, $0.pts)
        }
        print(String(
            format: "PICTURE %@: %d frames handed over, %d pictures shown, longest picture %.0f ms around the change and at the end, allowed %.0f ms",
            label,
            frames.count,
            pictures.count,
            (Self.judged(pictures).map(\.length).max() ?? 0) * 1000,
            limit * 1000
        ))

        #expect(frames.count > 10 && pictures.count > 10, "\(label): \(frames.count) frames recorded, \(pictures.count) pictures shown")
        #expect(long.isEmpty, "\(label): pictures stayed longer than 1.5 frames: \(long)")
    }

    private func check(_ readings: [Reading], change: Double, from: Double, to: Double, compressed: Bool = false, label: String) throws {
        func near(_ rate: Double, _ speed: Double) -> Bool {
            abs(rate / speed - 1) <= 0.03
        }

        let before = readings.filter { $0.host < change }
        let after = readings.filter { $0.host >= change }
        let followed = after.firstIndex { near($0.rate, to) }
        let follow = followed.map { (after[$0].host - change) * 1000 }
        let back = followed.map { after[$0...].filter { near($0.rate, from) }.count } ?? 0
        let steps = zip(readings, readings.dropFirst()).map { $1.time - $0.time }
        let gaps = zip(readings, readings.dropFirst()).map { $1.host - $0.host }
        // What the time gained on the faster of the two speeds, trim included.
        let ahead = zip(readings, readings.dropFirst()).map { $1.time - $0.time - ($1.taken - $0.host) * max(from, to) * 1.03 }.max() ?? 0
        print(String(
            format: "PICTURE %@: the timebase plays the new speed after %@ ms, the old speed again in %d readings, largest step back %.1f ms, largest jump ahead %.1f ms, %d readings, largest gap %.1f ms",
            label,
            follow.map { String(format: "%.1f", $0) } ?? "never",
            back,
            max(-(steps.min() ?? 0), 0) * 1000,
            max(ahead, 0) * 1000,
            readings.count,
            (gaps.max() ?? 0) * 1000
        ))
        guard let gap = gaps.max(), gap <= 0.03 else {
            throw Starved(description: String(format: "%@: %.1f ms between two readings", label, (gaps.max() ?? .infinity) * 1000))
        }

        #expect(before.count > 100 && before.allSatisfy { near($0.rate, from) }, "\(label): the timebase did not play \(from) before")
        #expect((follow ?? .infinity) <= 40, "\(label): the timebase took \(follow ?? .infinity) ms")
        #expect(back == 0, "\(label): the old speed came back")
        #expect(steps.allSatisfy { $0 > -0.001 }, "\(label): the timebase stepped back")
        // The compressed sound clock runs ahead once after a change to a
        // slower speed, and the picture follows it.
        if compressed, to < from {
            #expect(ahead < 0.15, "\(label): the timebase jumped ahead by \(ahead) s")
            withKnownIssue("The picture follows the compressed sound clock ahead", isIntermittent: true) {
                #expect(ahead < 0.005, "\(label): the timebase jumped ahead by \(ahead) s")
            }
        } else {
            #expect(ahead < 0.005, "\(label): the timebase jumped ahead by \(ahead) s")
        }
    }
}

extension AVSampleBufferVideoRenderer {

    /// In place of the renderer's own enqueue once the test records frames;
    /// this name then holds the renderer's own.
    @objc
    dynamic func speedPictureEnqueue(_ buffer: CMSampleBuffer) {
        MPVSpeedPictureIntegrationTests.Frames.shared.record(CMSampleBufferGetPresentationTimeStamp(buffer).seconds)
        speedPictureEnqueue(buffer)
    }
}
#endif
