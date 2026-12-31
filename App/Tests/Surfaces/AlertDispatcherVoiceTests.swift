// Lane: surfaces
// SPDX-License-Identifier: GPL-3.0-or-later
//
// The notification never waits for the voice, and a voice that hangs or fails makes the notification sound instead.

import RadaresCore
import XCTest
@testable import RadaresAnunciados

@MainActor
final class AlertDispatcherVoiceTests: XCTestCase {
    private final class FakeVoice: WarningVoice {
        enum Behaviour {
            case speaks
            case fails
            case hangs
        }

        var behaviour: Behaviour
        var sentences = 0
        var ended = 0

        init(_ behaviour: Behaviour) { self.behaviour = behaviour }

        func speak(_ phrase: Phrase, as kind: SpeechAnnouncer.Utterance, onLateFailure: @escaping @MainActor () -> Void) async -> SpeechOutcome {
            sentences += 1
            switch behaviour {
            case .speaks: return .spoken(route: "test")
            case .fails: return .failed(setActiveError: "test")
            case .hangs:
                // Like a system call: cancelling it changes nothing.
                await withCheckedContinuation { hung.append($0) }
                return .spoken(route: "test")
            }
        }

        private var hung: [CheckedContinuation<Void, Never>] = []

        func release() {
            hung.forEach { $0.resume() }
            hung = []
        }

        func beginDrive() async {}
        func endDrive() async { ended += 1 }
    }

    private final class FakeNotifications: WarningNotifications {
        struct Post: Equatable {
            var id: String
            var silent: Bool
            var voiceFailed: Bool
        }

        /// Every post asked for, and what is on the screen: an id lands there when its post finishes.
        var posts: [Post] = []
        var delivered: Set<String> = []
        /// The post after a failed voice stays on its way until `release`.
        var holdsFallback = false
        private var held: CheckedContinuation<Void, Never>?

        func post(_ phrase: Phrase, id: String, silent: Bool, voiceEnabled: Bool, voiceFailed: Bool) async -> (any Error)? {
            posts.append(Post(id: id, silent: silent, voiceFailed: voiceFailed))
            if voiceFailed, holdsFallback { await withCheckedContinuation { held = $0 } }
            delivered.insert(id)
            return nil
        }

        func release() {
            held?.resume()
            held = nil
        }

        func removeRadarNotifications(except keep: String?, radarID: String?) async {
            delivered = delivered.filter { id in id == keep || !(radarID.map { id.hasPrefix("\($0)#") } ?? true) }
        }
    }

    private func event(_ kind: AlertEvent.Kind, id: String = "a2") -> AlertEvent {
        let radar = Radar(
            id: id, kind: .fixed, role: .point, start: Coordinate(latitude: 41.3, longitude: -1.9), name: "A-2 km 202,3",
            source: "dgt", attribution: ""
        )
        return AlertEvent(
            kind: kind, radar: radar, distance: 812, crossTrackMetres: 3,
            phrase: Phrase(spoken: "Radar fijo a 800 metros.", title: "Radar fijo a 800 m", body: "A-2 km 202,3"),
            content: DriveContent(phase: .alert, kindSymbol: "camera.fill", title: "Radar fijo", subtitle: "A-2 km 202,3", distanceMetres: 812, limit: 90, opposite: false, updatedAt: Date())
        )
    }

    private var savedVoice = true

    override func setUp() async throws {
        savedVoice = AlertDispatcher.shared.voiceEnabled
        AlertDispatcher.shared.voiceEnabled = true
    }

    override func tearDown() async throws {
        AlertDispatcher.shared.voiceEnabled = savedVoice
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("never happened: \(what)")
    }

    func testAHungVoiceHoldsBackNeitherTheNotificationNorTheNextWarning() async {
        let (voice, notifications) = (FakeVoice(.hangs), FakeNotifications())
        defer { voice.release() }
        let dispatcher = AlertDispatcher(speech: voice, notifier: notifications, voiceDeadline: .milliseconds(300))
        let start = Date()
        await dispatcher.handle(event(.warn(.full)))
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.25, "handle does not wait for the voice")
        XCTAssertEqual(notifications.posts.map(\.voiceFailed), [false])

        await eventually("the notification sounds instead") { notifications.posts.count == 2 }
        XCTAssertEqual(notifications.posts.last, .init(id: notifications.posts[0].id, silent: false, voiceFailed: true), "the same row, loud")

        await dispatcher.handle(event(.warn(.full), id: "b1"))
        await eventually("the voice is tried again") { voice.sentences == 2 }
        await dispatcher.handle(event(.driveEnded))
        await eventually("the drive end gets through") { voice.ended == 1 }
    }

    func testAFailedVoiceSoundsTheNotification() async {
        let (voice, notifications) = (FakeVoice(.fails), FakeNotifications())
        let dispatcher = AlertDispatcher(speech: voice, notifier: notifications)
        await dispatcher.handle(event(.warn(.full)))
        await eventually("the notification sounds instead") { notifications.posts.count == 2 }
        XCTAssertEqual(notifications.posts.map(\.voiceFailed), [false, true])
    }

    func testAVoiceThatSpeaksLeavesOneNotification() async {
        let (voice, notifications) = (FakeVoice(.speaks), FakeNotifications())
        let dispatcher = AlertDispatcher(speech: voice, notifier: notifications)
        await dispatcher.handle(event(.warn(.full)))
        await eventually("spoken") { voice.sentences == 1 }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(notifications.posts.count, 1)
    }

    func testALateFailureNeverBringsBackAPassedRadar() async {
        let (voice, notifications) = (FakeVoice(.hangs), FakeNotifications())
        defer { voice.release() }
        let dispatcher = AlertDispatcher(speech: voice, notifier: notifications, voiceDeadline: .milliseconds(200))
        await dispatcher.handle(event(.warn(.full)))
        await dispatcher.handle(event(.passed))
        // The voice runs its jobs in order: the drive end gets there only after the timed-out warning and its fallback.
        await dispatcher.handle(event(.driveEnded))
        await eventually("the timed-out voice step is over") { voice.ended == 1 }
        XCTAssertEqual(voice.sentences, 1, "the warning did reach the voice")
        XCTAssertEqual(notifications.posts.count, 1)
        XCTAssertEqual(notifications.delivered, [])
    }

    /// The fallback is already on its way to iOS when the radar is passed: the removal waits for it and wins.
    func testAPassDuringTheFallbackPostStillRemovesTheNotification() async {
        let (voice, notifications) = (FakeVoice(.fails), FakeNotifications())
        notifications.holdsFallback = true
        let dispatcher = AlertDispatcher(speech: voice, notifier: notifications)
        await dispatcher.handle(event(.warn(.full)))
        await eventually("the fallback is on its way") { notifications.posts.count == 2 }
        var handled = false
        let pass = Task {
            await dispatcher.handle(event(.passed))
            handled = true
        }
        // Room for the pass to run ahead of the post, which is what it must not do.
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(handled, "the removal waits for the post")
        notifications.release()
        await pass.value
        await dispatcher.handle(event(.driveEnded))
        await eventually("the voice queue is empty") { voice.ended == 1 }
        XCTAssertEqual(notifications.delivered, [])
    }

    /// A feed replaced mid-drive can make another circle stand for the announced street: its pass still removes the
    /// notification the first circle posted, and a late voice failure does not bring it back.
    func testAReplacedCircleOfAStreetRemovesTheNotificationOfTheFirst() async {
        func street(_ kind: AlertEvent.Kind, id: String) -> AlertEvent {
            let start = Coordinate(latitude: 37.98, longitude: -1.12)
            let end = Coordinate(latitude: 37.98, longitude: -1.11)
            let radar = Radar(
                id: id, kind: .mobileAnnounced, role: .point, start: start, name: "Calle Mayor", source: "murcia", attribution: "",
                street: "murcia-calle-mayor", streetLines: [Polyline(vertices: [start, end])!]
            )
            return AlertEvent(kind: kind, radar: radar, distance: 4, phrase: event(kind).phrase, content: event(kind).content)
        }
        let (voice, notifications) = (FakeVoice(.speaks), FakeNotifications())
        let dispatcher = AlertDispatcher(speech: voice, notifier: notifications)
        await dispatcher.handle(street(.warn(.full), id: "murcia-0"))
        XCTAssertEqual(notifications.delivered.count, 1)
        await dispatcher.handle(street(.passed, id: "murcia-1"))
        XCTAssertEqual(notifications.delivered, [])
    }
}
