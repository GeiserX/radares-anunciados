// Lane: location
// SPDX-License-Identifier: GPL-3.0-or-later
//
// The one owner of location state (design 3): idle, probing, driving, paused(since:). Holds the Always
// CLServiceSession, re-taken in `init` so that touching `shared` as the first statement of didFinishLaunching
// re-takes it within the first second of every launch; the wake-ups; the motion gate; the drive session.
// `bootstrap(launchedInBackground:)` runs from didFinishLaunching: the persisted drive sets the state at once, the
// rest runs in `bootstrapTask`; a persisted drive resumes its loop, a background launch while idle starts the stream
// first and then probes, and a scene coming to the front probes (under Always; briefly when the phone is still) or starts the drive (the degraded
// While-Using mode, `LocationRules.foregroundStart`). The public controls wait for the bootstrap.
//
// "Avisos" has one stored setting, `warningsEnabled`, on until the user turns it off. Whenever it is on and there is
// a location permission the coordinator arms itself (`reconcileWarnings`: launch, foreground, a permission change);
// `wantsAlways` only remembers that it did, so the next launch re-takes the session before asking anybody.
//
// The state moves before the first suspension of every transition, and is read again after each one: a wake-up or a tap
// that lands in between wins over the rest of the older transition.
//
// What the app and surfaces lanes call: `startDrive(reason:)` (the UI, "Probar aviso"), `stopDrive()`,
// `setWarningsEnabled(_:)` (onboarding, Estado) and `warningsSettingChanged()` (the "Avisos" switch),
// `startForegroundDriveIfWanted()` (every scene that comes to the front, the phone's and CarPlay's),
// `requestAuthorization()`, `noteSceneConnected()` (the launch reason when a scene is the first arrival),
// `healthSnapshot()` (the Estado inputs this lane owns) and `stateChanges` (the UI's view of the state).

import CoreLocation
import Foundation
import RadaresCore
import UIKit
import os

public enum DriveState: Sendable, Hashable {
    case idle
    case probing
    case driving
    case paused(since: Date)

    public var isDriveOn: Bool {
        switch self {
        case .driving, .paused: true
        case .idle, .probing: false
        }
    }
}

/// The Estado inputs this lane owns (design 6, rows Ubicación, Sesión Siempre, Valla, Cambio significativo, Movimiento).
public struct LocationHealth: Sendable, Hashable {
    public var authorization: HealthInputs.LocationAuthorization
    public var preciseLocation: Bool
    public var sessionDiagnostics: HealthInputs.SessionDiagnostics
    public var sessionTaken: Bool
    public var parkedFenceFlags: [String]
    public var parkedFenceIdentifierPresent: Bool
    public var parkedFenceAwaitingFix: Bool
    public var slcStarted: Bool
    public var lastSlcDelivery: Date?
    public var motionAuthorization: HealthInputs.MotionAuthorization
    public var state: DriveState
    public var launchReason: LaunchReason
    public var warningsEnabled: Bool
    public var warningsPausedToday: Bool
}

/// What the coordinator takes from the system, so a test can drive the state machine without Core Location.
struct LocationEnvironment: Sendable {
    /// The defaults suite; nil is the app's own.
    var suiteName: String?
    /// False in a test: no service session, no monitor, no significant change.
    var usesCoreLocation = true
    var stream: @Sendable (@escaping @Sendable (StreamUpdate) async -> Void) async -> Void = { await DriveSession.stream($0) }
    var activity: @Sendable (TimeInterval) async -> MotionSummary? = { await MotionGate().recentActivity(window: $0) }
    /// Nil reads the wake-ups' location manager.
    var authorization: (@Sendable () async -> HealthInputs.LocationAuthorization)?
    var lastKnownFix: (@Sendable () async -> Fix?)?
    var isForeground: @Sendable () async -> Bool = { await MainActor.run { UIApplication.shared.applicationState != .background } }
    var retryDelay: @Sendable (Int) -> Duration = { LocationRules.retryDelay(attempt: $0) }
    var refreshFeed: @Sendable () async -> Void = { await FeedRefresher.shared.refreshIfNeeded(trigger: .driveStart) }
}

public actor LocationCoordinator {
    public static let shared = LocationCoordinator()

    /// UserDefaults: the "Avisos" switch, the one setting. Absent means on.
    public static let warningsEnabledKey = "warningsEnabled"
    /// UserDefaults: the app armed itself; the session is re-taken at every launch while set. Never read as the setting.
    public static let wantsAlwaysKey = "wantsAlways"
    /// UserDefaults: "Pausar hoy" (design 3.5): until this date no wake-up starts a probe and opening the app starts
    /// nothing either; "Probar aviso" still starts a drive, the user asked for that one.
    public static let pausedUntilKey = "pausedUntil"
    private static let fenceCenterKey = "fence.center"
    /// While paused and not stationary, the walking check runs at most this often.
    private static let pausedMotionCheckSeconds: Double = 30
    /// A significant change on a launch iOS did not mark waits this long for a scene before it names the launch.
    private static let launchReasonGraceSeconds: Double = 3

    public private(set) var state: DriveState = .idle
    public private(set) var wantsAlways: Bool
    public private(set) var sessionTaken = false
    public private(set) var sessionDiagnostics = HealthInputs.SessionDiagnostics()
    public private(set) var launchReason: LaunchReason = .unknown
    public private(set) var launchedInBackground = false
    public private(set) var lastWakeSource: WakeSource?
    /// The flags of the last live update that changed them (design 3.2).
    public private(set) var updateFlags: [String] = []

    /// Every state change, for the UI. The latest value is `state`.
    public nonisolated let stateChanges: AsyncStream<DriveState>
    private nonisolated let stateContinuation: AsyncStream<DriveState>.Continuation

    private let logger = Logger(subsystem: "io.github.geiserx.radares", category: "location")
    private let environment: LocationEnvironment
    private let defaults: UserDefaults
    private let motionGate = MotionGate()
    private let driveSession: DriveSession
    private var wakeUps: WakeUps?
    private var alwaysSession: CLServiceSession?
    private var diagnosticsTask: Task<Void, Never>?
    private var streamTask: Task<Void, Never>?
    /// Moves with every start and stop of the stream: an update or an ending of an older one is ignored.
    private var streamGeneration = 0
    private var streamStartedAt = Date()
    private var lastUpdateAt: Date?
    /// Moves with every state change: how a transition sees, after a suspension, that another one overtook it.
    private var stateEpoch = 0
    /// Fills in the speed the platform did not give, for the probe, the pause rules and the engine alike.
    private var speeds = SpeedEstimator()
    private var probe: Probe?
    private var launchState: LaunchState = .active
    private var launchedAt = Date()
    private var bootstrapped = false
    /// The rest of the launch path after the persisted state is set; the controls await it so a call that reached
    /// a freshly launched process cannot run between the state and the resumed stream.
    private var bootstrapTask: Task<Void, Never>?
    private var lastFix: Fix?
    private var slowSince: Date?
    private var lastPausedMotionCheck: Date?
    /// When the car of a paused drive came to rest: the start of the slow stretch, or the stationary fix.
    private var restingSince: Date?

    private struct Probe {
        var startedAt: Date
        /// Started or joined by a scene (the app opened, CarPlay): it waits longer.
        var foreground: Bool
        /// Started by opening the app on the phone, not by CarPlay or a wake-up: it ends soon when the phone is still.
        var opened: Bool
        var stillFixes = 0
        var wake: WakeSource?
        var wakeAt: Date?
        var deadline: Date
        /// The unshortened probe deadline, restored if a stationary cap no longer applies.
        var normalDeadline: Date
        var detector = DrivingDetector()
        var maxSpeed: Double?
        var moved = false
        var motion: Bool?
        var timeoutTask: Task<Void, Never>?
        var motionTask: Task<Void, Never>?
    }

    init(environment: LocationEnvironment = LocationEnvironment()) {
        (stateChanges, stateContinuation) = AsyncStream.makeStream(of: DriveState.self, bufferingPolicy: .bufferingNewest(1))
        self.environment = environment
        let defaults = environment.suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        self.defaults = defaults
        driveSession = DriveSession(suiteName: environment.suiteName)
        let enabled = LocationRules.warningsEnabled(stored: defaults.object(forKey: Self.warningsEnabledKey))
        wantsAlways = enabled && defaults.bool(forKey: Self.wantsAlwaysKey)
        if wantsAlways {
            // Design 3.2: the first statement of every launch. Nothing here waits for a scene, a view or the network.
            if environment.usesCoreLocation { alwaysSession = CLServiceSession(authorization: .always) }
            sessionTaken = true
            AppLog.shared.post(.sessionTaken)
            logger.info("Always session re-taken at launch")
        } else {
            logger.info("no Always session yet: warnings \(enabled ? "on, not armed before" : "off", privacy: .public)")
        }
    }

    // MARK: Launch (design 3.3, step 1)

    /// `launchedInBackground` is the app delegate's verdict from the location launch key (the one rule for a
    /// background wake; `applicationState` at launch is `.background` on every launch and decides nothing).
    /// Returns once the persisted state is set; the wake-ups and the resumed stream follow in `bootstrapTask`.
    public func bootstrap(launchedInBackground: Bool) {
        guard !bootstrapped else { return }
        bootstrapped = true
        launchedAt = Date()
        launchState = launchedInBackground ? .background : .inactive
        self.launchedInBackground = launchedInBackground
        if let alwaysSession {
            watchDiagnostics(alwaysSession)
        }
        // The persisted drive decides the state before anything can arrive: a wake-up that found `.idle` here
        // would start a probe over a drive that is still on.
        let saved = PersistedDrive.load(from: defaults)
        if let saved {
            lastFix = saved.lastFix
            setState(saved.pausedSince.map { .paused(since: $0) } ?? .driving)
        }
        bootstrapTask = Task { [weak self] in
            await self?.finishBootstrap(saved: saved, launchedInBackground: launchedInBackground)
        }
    }

    private func finishBootstrap(saved: PersistedDrive?, launchedInBackground: Bool) async {
        let wakeUps = await MainActor.run {
            WakeUps(
                onMonitorEvent: { [weak self] event in await self?.monitorEvent(event) },
                onSignificantChange: { [weak self] fix in await self?.significantChange(fix) },
                onInitialFix: { [weak self] fix in await self?.initialFix(fix) },
                onAuthorizationChange: { [weak self] status in await self?.authorizationChanged(status) }
            )
        }
        self.wakeUps = wakeUps
        if wantsAlways {
            await startWakeUps(expectCachedDelivery: !launchedInBackground)
        } else {
            await reconcileWarnings()
        }
        logger.info("bootstrap: launch state \(self.launchState.rawValue, privacy: .public), wantsAlways \(self.wantsAlways, privacy: .public)")

        // The state may have moved while the wake-ups were created: the UI stopping the drive, a wake-up.
        // Only a drive still on is resumed, from the persisted copy as it stands now.
        if let saved, state.isDriveOn {
            // A relaunch mid-drive: the loop continues, same drive, same ledger (design 3.1, 3.4).
            await driveSession.resume(PersistedDrive.load(from: defaults) ?? saved)
            startStream()
            logger.info("persisted drive resumed")
        } else if saved == nil, launchedInBackground, !pausedToday {
            // Launched in the background for a location event while idle: probe, stream first (design 3.1, 3.3).
            await beginProbe(wake: nil, at: launchedAt)
        } else {
            await replaceSpentFence()
        }
        // `-StartDriveForTest 1` (scripts/sim-drive.sh) is the app lane's: it starts the drive when the scene
        // becomes active.
    }

    /// A fence that already fired never fires again. Its event may be the reason of this launch and still on its way, so
    /// it is not armed over: a probe takes its place, and arms it where the phone is when it ends.
    private func replaceSpentFence() async {
        guard case .idle = state, wantsAlways, let wakeUps, await wakeUps.parkedFenceSpent, case .idle = state else { return }
        logger.notice("the parked fence was already spent at launch")
        if pausedToday {
            await rearmFenceHere()
        } else {
            await beginProbe(wake: .monitor, at: Date())
        }
    }

    /// The controls wait for the launch path, so a stop or a start cannot interleave with the resumed drive.
    private func awaitBootstrap() async {
        await bootstrapTask?.value
    }

    /// The app lane calls this when a scene connects, so a user launch gets its reason (design 3.3, step 5).
    public func noteSceneConnected() {
        noteLaunchReason(.scene)
    }

    // MARK: Public controls

    /// The UI or "Probar aviso" start a drive now; a probe in progress becomes the drive.
    public func startDrive(reason: DriveReason) async {
        await awaitBootstrap()
        switch reason {
        case .foreground, .test: noteLaunchReason(.scene)
        case .wakeup: break
        }
        switch state {
        case .driving:
            return
        case .paused(let since):
            await resumeDrive(since: since, at: Date())
            healStream()
        case .probing:
            let wakeAt = probe?.wakeAt
            endProbe(result: .driving)
            await becomeDriving(reason: reason, wakeAt: wakeAt)
        case .idle:
            await becomeDriving(reason: reason, wakeAt: nil)
        }
    }

    /// The UI: drive end, fence re-armed at the last fix, stream cancelled.
    public func stopDrive() async {
        await awaitBootstrap()
        switch state {
        case .idle:
            return
        case .probing:
            endProbe(result: .idle)
            await goIdle()
        case .driving, .paused:
            await finishDrive()
        }
    }

    /// The "Avisos" setting, as stored.
    public var warningsEnabled: Bool {
        LocationRules.warningsEnabled(stored: defaults.object(forKey: Self.warningsEnabledKey))
    }

    /// Stores the "Avisos" setting and applies it.
    public func setWarningsEnabled(_ on: Bool) async {
        defaults.set(on, forKey: Self.warningsEnabledKey)
        await warningsSettingChanged()
    }

    /// The "Avisos" switch (design 7) was stored: on takes the Always session (foreground) and arms the wake-ups; off
    /// invalidates the session, stops significant change, removes the fence and ends a drive in progress. Reads the
    /// setting instead of taking it, so two quick taps end in the last one whatever order their tasks run in.
    public func warningsSettingChanged() async {
        await awaitBootstrap()
        if warningsEnabled {
            await arm()
            await startForegroundDriveIfWanted()
        } else {
            await disarm()
        }
    }

    /// Arms the app when it may be and is not: a permission granted in Ajustes, an install that never finished the
    /// introduction, a launch whose start was cut short.
    private func reconcileWarnings() async {
        let authorization = await authorization()
        guard LocationRules.shouldArm(warningsEnabled: warningsEnabled, authorization: authorization) else { return }
        if wantsAlways, sessionTaken, await wakeUps?.slcStarted ?? true { return }
        guard warningsEnabled else { return }
        logger.notice("warnings are on and nothing was armed: arming")
        await arm()
    }

    private func arm() async {
        wantsAlways = true
        defaults.set(true, forKey: Self.wantsAlwaysKey)
        if !sessionTaken {
            if environment.usesCoreLocation {
                let session = CLServiceSession(authorization: .always)
                alwaysSession = session
                watchDiagnostics(session)
            }
            sessionTaken = true
            AppLog.shared.post(.sessionTaken)
            logger.info("Always session taken")
        }
        await startWakeUps(expectCachedDelivery: true)
        // Switched off while the wake-ups were starting: the switch wins.
        if !warningsEnabled { await disarm() }
    }

    private func disarm() async {
        wantsAlways = false
        defaults.set(false, forKey: Self.wantsAlwaysKey)
        if case .probing = state { endProbe(result: .idle) }
        let wasDriving = state.isDriveOn
        setState(.idle)
        stopStream()
        diagnosticsTask?.cancel()
        diagnosticsTask = nil
        alwaysSession?.invalidate()
        alwaysSession = nil
        sessionTaken = false
        sessionDiagnostics = HealthInputs.SessionDiagnostics()
        if wasDriving {
            AppLog.shared.post(await driveSession.end())
        } else {
            await driveSession.releaseBackgroundActivity()
        }
        guard !wantsAlways else { return }
        await wakeUps?.stop()
        logger.info("warnings off: session invalidated, wake-ups stopped")
        if warningsEnabled, wantsAlways { await startWakeUps(expectCachedDelivery: true) }
    }

    private func startWakeUps(expectCachedDelivery: Bool) async {
        guard environment.usesCoreLocation else { return }
        await wakeUps?.start(fenceCenter: loadFenceCenter(), expectCachedDelivery: expectCachedDelivery)
    }

    private func authorization() async -> HealthInputs.LocationAuthorization {
        if let read = environment.authorization { return await read() }
        guard let wakeUps else { return .notDetermined }
        return Self.map(await wakeUps.authorizationStatus)
    }

    /// "Pausar hoy" is on: wake-ups are ignored until the stored date (the end of the day it was switched on).
    public var pausedToday: Bool {
        guard let until = defaults.object(forKey: Self.pausedUntilKey) as? Date else { return false }
        return until > Date()
    }

    /// "Pausar hoy" (design 3.5, the one-line answer to a bus commuter's GPS bill): on ends whatever runs and
    /// ignores wake-ups until midnight; off lets the next wake-up probe again.
    public func setPausedToday(_ on: Bool) async {
        if on {
            let calendar = Calendar.autoupdatingCurrent
            let midnight = calendar.startOfDay(for: calendar.date(byAdding: .day, value: 1, to: Date()) ?? Date())
            defaults.set(midnight, forKey: Self.pausedUntilKey)
            await stopDrive()
            logger.info("paused until \(midnight, privacy: .public)")
        } else {
            defaults.removeObject(forKey: Self.pausedUntilKey)
            logger.info("pause lifted")
            // Also what arms a fence spent during the pause.
            await startForegroundDriveIfWanted()
        }
    }

    /// Onboarding screen 1: When In Use, then Always (design 7).
    public func requestAuthorization() async {
        await wakeUps?.requestAuthorization()
    }

    /// Onboarding screen 2: the Core Motion prompt, foreground only.
    public func requestMotionAccess() async -> HealthInputs.MotionAuthorization {
        await motionGate.requestAccess()
    }

    public func healthSnapshot() async -> LocationHealth {
        let wakeUps = wakeUps
        let authorization: HealthInputs.LocationAuthorization
        let precise: Bool
        let parkedFlags: [String]
        let parkedPresent: Bool
        let parkedAwaitingFix: Bool
        let slcStarted: Bool
        let lastSlc: Date?
        if let wakeUps {
            (authorization, precise, parkedFlags, parkedPresent, parkedAwaitingFix, slcStarted, lastSlc) = await MainActor.run {
                (
                    Self.map(wakeUps.authorizationStatus),
                    wakeUps.accuracyAuthorization == .fullAccuracy,
                    wakeUps.lastParkedFlags,
                    wakeUps.parkedConditionPresent,
                    wakeUps.fenceCenter == nil,
                    wakeUps.slcStarted,
                    wakeUps.lastSlcDelivery
                )
            }
        } else {
            authorization = .notDetermined
            precise = true
            parkedFlags = []
            parkedPresent = false
            parkedAwaitingFix = false
            slcStarted = false
            lastSlc = nil
        }
        return LocationHealth(
            authorization: authorization,
            preciseLocation: precise,
            sessionDiagnostics: sessionDiagnostics,
            sessionTaken: sessionTaken,
            parkedFenceFlags: parkedFlags,
            parkedFenceIdentifierPresent: parkedPresent,
            parkedFenceAwaitingFix: parkedAwaitingFix,
            slcStarted: slcStarted,
            lastSlcDelivery: lastSlc,
            motionAuthorization: MotionGate.authorization,
            state: state,
            launchReason: launchReason,
            warningsEnabled: warningsEnabled,
            warningsPausedToday: pausedToday
        )
    }

    public var snapshot: DriveSnapshot? {
        get async { await driveSession.snapshot }
    }

    /// A scene came to the front, the phone's or CarPlay's (`LocationRules.foregroundStart`): arm if needed, then probe
    /// under Always, or drive under While Using. The background activity session is taken here, the only place iOS
    /// honours it, also for a probe or a drive a wake-up had already started; and a stream that died is restarted.
    /// `carPlay`: the car's scene connected, which also happens with the phone locked and the app in the background. Under
    /// Always it probes there too, without that session, like a wake-up does; under While Using iOS allows no start.
    public func startForegroundDriveIfWanted(carPlay: Bool = false) async {
        await awaitBootstrap()
        await reconcileWarnings()
        let authorization = await authorization()
        let foreground = await environment.isForeground()
        guard foreground || (carPlay && authorization == .always) else { return }
        switch LocationRules.foregroundStart(
            authorization: authorization, warningsEnabled: warningsEnabled, pausedToday: pausedToday, state: state
        ) {
        case .drive:
            logger.info("foreground start: While Using only, the scene starts the drive")
            await startDrive(reason: .foreground)
        case .probe:
            logger.info("foreground start: probing")
            await beginProbe(wake: nil, at: Date(), foreground: true, opened: !carPlay, holdsActivity: foreground)
        case .none:
            guard state != .idle else { return }
            if probe != nil {
                probe?.foreground = true
                // The phone is in a car now: sitting still says nothing any more.
                if carPlay { probe?.opened = false }
                extendProbe(by: Thresholds.probeForegroundSeconds)
            }
            healStream()
            guard foreground else { return }
            await driveSession.holdBackgroundActivity()
            // It ended meanwhile: nothing would release the session.
            if case .idle = state { await driveSession.releaseBackgroundActivity() }
        }
    }

    // MARK: Wake-ups (design 3.1, idle)

    private func monitorEvent(_ event: WakeUps.MonitorEvent) async {
        noteLaunchReason(.monitorEvent)
        AppLog.shared.post(.monitorEvent(identifier: event.identifier, state: event.state, flags: event.flags))
        guard event.identifier == WakeUps.parkedIdentifier, event.state == "unsatisfied" else { return }
        await wake(source: .monitor, flags: event.flags, at: event.date)
    }

    private func significantChange(_ fix: Fix) async {
        noteSignificantChangeLaunch()
        noteFix(fix)
        await wake(source: .slc, flags: [], at: fix.timestamp)
    }

    /// The cached position significant change delivers right after it starts: the fence is armed there when it is
    /// missing, spent, or was left where the phone no longer is; nothing else moves (no wake-up row, no probe, no
    /// launch reason).
    func initialFix(_ fix: Fix) async {
        noteFix(fix)
        guard !state.isDriveOn, wantsAlways, let wakeUps else { return }
        let (present, spent, center) = await MainActor.run { (wakeUps.parkedConditionPresent, wakeUps.parkedFenceSpent, wakeUps.fenceCenter) }
        // Opening the app probes at once, so a first install is already probing here: it gets its fence all the same. One
        // that exists is moved only when idle; the end of the probe moves it anyway.
        // `noteFix` kept the newer one of this fix and the last: a cached position never moves the fence back.
        guard !state.isDriveOn, let here = LocationRules.initialFence(
            newest: lastFix ?? fix, present: present, spent: spent, center: center, idle: state == .idle, now: Date()
        ) else { return }
        await rearmFence(at: here)
        logger.info("parked fence armed at the initial position")
    }

    private func noteFix(_ fix: Fix) {
        if let lastFix, lastFix.timestamp >= fix.timestamp { return }
        lastFix = fix
    }

    func wake(source: WakeSource, flags: [String], at date: Date) async {
        lastWakeSource = source
        switch state {
        case .idle:
            guard wantsAlways else { return }
            if pausedToday {
                AppLog.shared.post(.wakeup(source: source, flags: flags + ["pausedToday"]))
                // The exit is used up all the same: without a new fence tomorrow's drive would have none.
                await rearmFenceHere()
                return
            }
            AppLog.shared.post(.wakeup(source: source, flags: flags))
            await beginProbe(wake: source, at: date)
        case .probing:
            if probe?.wake == nil {
                probe?.wake = source
                probe?.wakeAt = date
            }
            extendProbe(by: Thresholds.probeSeconds)
            healStream()
            AppLog.shared.post(.wakeup(source: source, flags: flags + ["whileProbing"]))
        case .driving, .paused:
            // The phone moved far enough to wake the app: a stream that has said nothing for a while is dead.
            healStream()
            AppLog.shared.post(.wakeup(source: source, flags: flags + ["whileDriving"]))
        }
    }

    /// A permission granted or widened in Ajustes arms the app without a visit to the switch.
    private func authorizationChanged(_ status: CLAuthorizationStatus) async {
        logger.info("authorization now \(status.rawValue, privacy: .public)")
        await awaitBootstrap()
        await reconcileWarnings()
    }

    // MARK: Probe (design 3.1, probing)

    /// `foreground`: a scene started it, so it waits longer. `holdsActivity`: the app is in front, so the background
    /// activity session can be taken; taken in the background iOS ignores it and the next real one would be skipped.
    /// `opened`: the user opened the app on the phone, so a phone that is clearly still ends it within seconds.
    private func beginProbe(
        wake: WakeSource?, at date: Date, foreground: Bool = false, opened: Bool = false, holdsActivity: Bool = false
    ) async {
        guard case .idle = state else { return }
        setState(.probing)
        let now = Date()
        let initialDeadline = now.addingTimeInterval(foreground ? Thresholds.probeForegroundSeconds : Thresholds.probeSeconds)
        var probe = Probe(
            startedAt: now, foreground: foreground, opened: opened, wake: wake, wakeAt: wake == nil && foreground ? nil : date,
            deadline: initialDeadline, normalDeadline: initialDeadline
        )
        // The stream first: it is what keeps a woken process alive. The gate runs beside it and only shortens.
        startStream()
        let activity = environment.activity
        probe.motionTask = Task { [weak self] in
            let result = await activity(Thresholds.motionWindowSeconds)?.automotive
            guard !Task.isCancelled else { return }
            await self?.motionResult(result)
        }
        probe.timeoutTask = probeTimeout()
        self.probe = probe
        logger.info("probe started, wake \(String(describing: wake), privacy: .public), foreground \(foreground, privacy: .public)")
        if holdsActivity {
            await driveSession.holdBackgroundActivity()
            if case .idle = state { await driveSession.releaseBackgroundActivity() }
        }
    }

    private func probeTimeout() -> Task<Void, Never> {
        Task { [weak self] in
            // The deadline moves while the car does, so it is read again after every sleep.
            while let deadline = await self?.probe?.deadline, deadline > Date() {
                // A cancelled sleep throws; swallowing it would run the timeout on a probe that already ended.
                do {
                    try await Task.sleep(for: .seconds(deadline.timeIntervalSinceNow))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            await self?.probeTimedOut()
        }
    }

    private func extendProbe(by seconds: Double) {
        guard let current = probe else { return }
        let extended = LocationRules.extendedDeadline(current.normalDeadline, startedAt: current.startedAt, by: seconds, now: Date())
        probe?.normalDeadline = extended
        probe?.deadline = max(current.deadline, extended)
    }

    /// A wake-up names the drive; a probe the user started and no wake-up joined is a foreground start.
    private func driveReason(of probe: Probe) -> DriveReason {
        if let wake = probe.wake { return .wakeup(wake) }
        return probe.foreground ? .foreground : .wakeup(lastWakeSource ?? .slc)
    }

    private func motionResult(_ automotive: Bool?) async {
        guard case .probing = state, probe != nil else { return }
        probe?.motion = automotive
        logger.info("motion gate: \(String(describing: automotive), privacy: .public)")
        guard automotive == true, let current = probe else { return }
        endProbe(result: .driving)
        await becomeDriving(reason: driveReason(of: current), wakeAt: current.wakeAt)
    }

    private func probeTimedOut() async {
        guard case .probing = state, let probe, probe.deadline <= Date() else { return }
        endProbe(result: .timeout)
        await goIdle()
    }

    private func probeFix(_ fix: Fix) async {
        guard var current = probe else { return }
        let now = Date()
        if let speed = fix.speed {
            current.maxSpeed = max(current.maxSpeed ?? 0, speed)
            if speed >= Thresholds.probeMovingSpeedMps { current.moved = true }
        }
        current.normalDeadline = LocationRules.probeDeadline(current.normalDeadline, startedAt: current.startedAt, speed: fix.speed, now: now)
        current.deadline = LocationRules.probeDeadline(current.deadline, startedAt: current.startedAt, speed: fix.speed, now: now)
        current.stillFixes = LocationRules.stillFixes(current.stillFixes, after: fix, startedAt: current.startedAt, now: now)
        let signal = current.detector.ingest(fix)
        probe = current
        if signal == .started {
            endProbe(result: .driving)
            await becomeDriving(reason: driveReason(of: current), wakeAt: current.wakeAt)
            await driveSession.ingest(fix, paused: false)
            return
        }
        if fix.isStationary, LocationRules.stationaryEndsProbe(foreground: current.foreground, moved: current.moved, startedAt: current.startedAt, now: now) {
            endProbe(result: .idle)
            await goIdle()
            return
        }
        if let end = LocationRules.stillDeadline(
            opened: current.opened, moved: current.moved, woken: current.wake != nil, stationary: fix.isStationary,
            speed: fix.speed, stillFixes: current.stillFixes, startedAt: current.startedAt, now: now
        ) {
            guard end < current.deadline else { return }
            if end <= now {
                endProbe(result: .idle)
                await goIdle()
            } else {
                // Earlier than what the timeout sleeps for: it starts again on the new deadline.
                current.timeoutTask?.cancel()
                probe?.deadline = end
                probe?.timeoutTask = probeTimeout()
            }
        } else if current.deadline < current.normalDeadline {
            // Movement resumed before the stationary cap expired: restore the normal probe deadline.
            current.timeoutTask?.cancel()
            probe?.deadline = current.normalDeadline
            probe?.timeoutTask = probeTimeout()
        }
    }

    /// Logs the probe row and clears the probe; the caller moves the state.
    private func endProbe(result: ProbeResult) {
        guard let current = probe else { return }
        current.timeoutTask?.cancel()
        current.motionTask?.cancel()
        probe = nil
        AppLog.shared.post(.probe(
            result: result,
            motion: current.motion,
            maxSpeedMps: current.maxSpeed,
            seconds: Date().timeIntervalSince(current.startedAt)
        ))
        logger.info("probe ended: \(result.rawValue, privacy: .public)")
    }

    // MARK: Driving and paused (design 3.1)

    private func becomeDriving(reason: DriveReason, wakeAt: Date?) async {
        // The state moves before the first suspension, so nothing that runs in between sees a stale probe.
        slowSince = nil
        setState(.driving)
        startStream()
        let whenInUseOnly = await authorization() == .whenInUse
        let foreground = await environment.isForeground()
        guard state.isDriveOn else { return }
        await driveSession.begin(reason: reason, wakeAt: wakeAt, backgroundActivity: whenInUseOnly || foreground)
        guard state.isDriveOn else {
            // Stopped while it was starting: that stop found no drive to end.
            _ = await driveSession.end()
            return
        }
        AppLog.shared.post(.driveStarted(reason: reason))
        // Design 5.2: at every drive start, refresh if the feed is older than a day; never on the alert path.
        let refreshFeed = environment.refreshFeed
        Task { await refreshFeed() }
    }

    private func drivingFix(_ fix: Fix) async {
        await driveSession.ingest(fix, paused: false)
        if fix.isStationary {
            await pause(at: fix)
            return
        }
        if let speed = fix.speed, speed < Thresholds.pauseSlowSpeedMps {
            let since = slowSince ?? fix.timestamp
            slowSince = since
            if fix.timestamp.timeIntervalSince(since) >= Thresholds.pauseSlowSeconds {
                await pause(at: fix)
            }
        } else {
            slowSince = nil
        }
    }

    private func pause(at fix: Fix) async {
        guard case .driving = state else { return }
        restingSince = slowSince ?? fix.timestamp
        slowSince = nil
        lastPausedMotionCheck = nil
        setState(.paused(since: fix.timestamp))
        await driveSession.setPaused(since: fix.timestamp)
        // A termination while suspended still gets a wake-up: the fence sits at the stationary position.
        await rearmFence(at: fix.coordinate)
        AppLog.shared.post(.drivePaused)
    }

    private func pausedFix(_ fix: Fix, since: Date) async {
        let pausedFor = fix.timestamp.timeIntervalSince(since)
        if pausedFor >= Thresholds.pauseEndMinutes * 60 {
            // Over the limit: the drive is over; re-probe, motion gate first, so a car that parked twelve minutes
            // and left again is driving on its first fixes.
            setState(.idle)
            let epoch = stateEpoch
            // The probe that follows needs the session: under While Using nothing else keeps the stream alive.
            let held = await driveSession.backgroundActivityHeld
            AppLog.shared.post(await driveSession.end(keepingBackgroundActivity: held))
            guard epoch == stateEpoch else { return }
            await beginProbe(wake: nil, at: fix.timestamp, foreground: held, holdsActivity: held)
            await probeFix(fix)
            return
        }
        if let speed = fix.speed, speed >= Thresholds.resumeSpeedMps {
            await resumeDrive(since: since, at: fix.timestamp)
            await driveSession.ingest(fix, paused: false)
            return
        }
        await driveSession.ingest(fix, paused: true)
        guard !fix.isStationary else { return }
        let now = Date()
        if let last = lastPausedMotionCheck, now.timeIntervalSince(last) < Self.pausedMotionCheckSeconds { return }
        lastPausedMotionCheck = now
        // Off the fix loop: a slow Core Motion query must not hold up the next update.
        let activity = environment.activity
        Task { [weak self] in
            let motion = await activity(Thresholds.motionWindowSeconds)
            await self?.walkingResult(motion, pausedSince: since)
        }
    }

    private func walkingResult(_ motion: MotionSummary?, pausedSince since: Date) async {
        let whenInUseOnly = await authorization() == .whenInUse
        // Read after the last suspension: a drive that resumed since the question is moving and stays.
        guard case .paused(let current) = state, current == since else { return }
        guard LocationRules.walkingEndsDrive(motion, restingSince: restingSince ?? since, whenInUseOnly: whenInUseOnly) else { return }
        logger.info("walking since the car came to rest: drive end")
        await finishDrive()
    }

    private func resumeDrive(since: Date, at date: Date) async {
        setState(.driving)
        slowSince = nil
        await driveSession.setPaused(since: nil)
        AppLog.shared.post(.driveResumed(pausedSeconds: date.timeIntervalSince(since)))
    }

    /// Idle first, so no late fix reaches a drive that is being closed; whatever starts while the end is written (a
    /// wake-up, a tap) is a new probe or drive and is left alone.
    private func finishDrive() async {
        setState(.idle)
        stopStream()
        let epoch = stateEpoch
        AppLog.shared.post(await driveSession.end())
        guard epoch == stateEpoch else { return }
        await rearmFenceHere()
    }

    /// The end of a probe that found no drive: the stream stops, the fence is armed where the phone is.
    private func goIdle() async {
        setState(.idle)
        stopStream()
        await driveSession.releaseBackgroundActivity()
        await rearmFenceHere()
    }

    // MARK: The stream

    /// One stream while probing or driving. `liveUpdates` can finish or throw (a permission change, a daemon restart);
    /// the loop starts it again after a growing wait for as long as the state needs it.
    private func startStream() {
        guard streamTask == nil else { return }
        streamGeneration += 1
        let generation = streamGeneration
        streamStartedAt = Date()
        lastUpdateAt = nil
        let source = environment.stream
        let delay = environment.retryDelay
        streamTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                let startedAt = Date()
                await source { [weak self] update in
                    await self?.handle(update, generation: generation)
                }
                guard !Task.isCancelled, await self?.streamEnded(generation) == true else { return }
                attempt = Date().timeIntervalSince(startedAt) > Thresholds.streamRetryMaxSeconds ? 1 : attempt + 1
                try? await Task.sleep(for: delay(attempt))
            }
        }
    }

    /// The stream left on its own. True: start it again. False: nobody needs it, and the slot is free.
    private func streamEnded(_ generation: Int) -> Bool {
        guard generation == streamGeneration else { return false }
        guard state != .idle else {
            streamTask = nil
            return false
        }
        logger.error("the stream ended while \(String(describing: self.state), privacy: .public): starting it again")
        return true
    }

    private func stopStream() {
        streamGeneration += 1
        streamTask?.cancel()
        streamTask = nil
    }

    /// Restarts a stream that is missing or silent for `streamStaleSeconds`; a live one is left alone.
    private func healStream() {
        guard state != .idle else { return }
        if streamTask != nil {
            guard LocationRules.streamIsStale(lastUpdateAt: lastUpdateAt, startedAt: streamStartedAt, now: Date()) else { return }
            logger.notice("the stream is silent: restarting it")
            stopStream()
        }
        startStream()
    }

    private func handle(_ update: StreamUpdate, generation: Int) async {
        guard generation == streamGeneration else { return }
        lastUpdateAt = Date()
        if update.flags != updateFlags {
            updateFlags = update.flags
            // No LogEvent row exists for live-update flags yet (frozen-file request in the lane PR); until it does
            // they ride on monitorEvent under their own identifier, which the fence rule never reads.
            AppLog.shared.post(.monitorEvent(identifier: "liveUpdates", state: "flags", flags: update.flags))
            logger.info("live update flags \(update.flags, privacy: .public)")
        }
        if launchedInBackground {
            noteLaunchReason(.liveUpdate)
        }
        guard let raw = update.fix else { return }
        let fix = speeds.resolve(raw)
        lastFix = fix
        switch state {
        case .idle:
            // The stream is being cancelled; a late update changes nothing.
            return
        case .probing:
            await probeFix(fix)
        case .driving:
            await drivingFix(fix)
        case .paused(let since):
            await pausedFix(fix, since: since)
        }
    }

    // MARK: Session diagnostics (design 3.2)

    private func watchDiagnostics(_ session: CLServiceSession) {
        diagnosticsTask?.cancel()
        diagnosticsTask = Task { [weak self] in
            do {
                for try await diagnostic in session.diagnostics {
                    var mapped = HealthInputs.SessionDiagnostics()
                    mapped.alwaysAuthorizationDenied = diagnostic.alwaysAuthorizationDenied
                    mapped.authorizationDenied = diagnostic.authorizationDenied
                    mapped.authorizationDeniedGlobally = diagnostic.authorizationDeniedGlobally
                    mapped.authorizationRestricted = diagnostic.authorizationRestricted
                    mapped.fullAccuracyDenied = diagnostic.fullAccuracyDenied
                    mapped.insufficientlyInUse = diagnostic.insufficientlyInUse
                    mapped.authorizationRequestInProgress = diagnostic.authorizationRequestInProgress
                    mapped.serviceSessionRequired = diagnostic.serviceSessionRequired
                    await self?.sessionDiagnostic(mapped)
                }
            } catch {
                Logger(subsystem: "io.github.geiserx.radares", category: "location")
                    .error("session diagnostics ended: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func sessionDiagnostic(_ diagnostics: HealthInputs.SessionDiagnostics) {
        sessionDiagnostics = diagnostics
        var flags: [String] = []
        if diagnostics.alwaysAuthorizationDenied { flags.append("alwaysAuthorizationDenied") }
        if diagnostics.authorizationDenied { flags.append("authorizationDenied") }
        if diagnostics.authorizationDeniedGlobally { flags.append("authorizationDeniedGlobally") }
        if diagnostics.authorizationRestricted { flags.append("authorizationRestricted") }
        if diagnostics.fullAccuracyDenied { flags.append("fullAccuracyDenied") }
        if diagnostics.insufficientlyInUse { flags.append("insufficientlyInUse") }
        if diagnostics.authorizationRequestInProgress { flags.append("authorizationRequestInProgress") }
        if diagnostics.serviceSessionRequired { flags.append("serviceSessionRequired") }
        // Same workaround as the live-update flags: a row of its own is a frozen-file request.
        AppLog.shared.post(.monitorEvent(identifier: "session", state: "diagnostics", flags: flags))
        logger.info("session diagnostics \(flags, privacy: .public)")
    }

    // MARK: Helpers

    private func setState(_ new: DriveState) {
        guard new != state else { return }
        logger.notice("state \(String(describing: self.state), privacy: .public) -> \(String(describing: new), privacy: .public)")
        state = new
        stateEpoch += 1
        stateContinuation.yield(new)
    }

    /// The first thing that arrives after launch names the launch (design 3.3, step 5). The app delegate logged
    /// `unknown` at launch; this appends the row with the reason, once per process.
    private func noteLaunchReason(_ reason: LaunchReason) {
        guard launchReason == .unknown else { return }
        launchReason = reason
        AppLog.shared.post(.launch(reason: reason, state: launchState))
        logger.info("launch reason \(reason.rawValue, privacy: .public)")
    }

    /// iOS does not say why it launched the app, and the first significant change can beat the scene of a launch the user
    /// made. The scene gets a moment to name it first, or Estado would count the launch as one iOS did on its own.
    private func noteSignificantChangeLaunch() {
        guard launchReason == .unknown else { return }
        guard !launchedInBackground else { return noteLaunchReason(.slc) }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.launchReasonGraceSeconds))
            await self?.noteLaunchReason(.slc)
        }
    }

    /// Arms the fence at the newest recent position. With none it stays as it is: armed somewhere old it would fire at
    /// once, and again after every probe; the next delivery, launch or foreground arms it (`initialFix`, `replaceSpentFence`).
    private func rearmFenceHere() async {
        var known: Fix?
        if let read = environment.lastKnownFix {
            known = await read()
        } else {
            known = await wakeUps?.lastKnownFix
        }
        guard let center = LocationRules.fencePosition([lastFix, known], now: Date()) else {
            logger.notice("no recent position to arm the fence at")
            return
        }
        guard wantsAlways else { return }
        // Off this task: the stream's own task is cancelled by the time a fix ends a probe.
        await Task { await self.rearmFence(at: center) }.value
    }

    private func rearmFence(at center: Coordinate) async {
        await wakeUps?.rearmFence(at: center)
        defaults.set([center.latitude, center.longitude], forKey: Self.fenceCenterKey)
    }

    private func loadFenceCenter() -> Coordinate? {
        guard let pair = defaults.array(forKey: Self.fenceCenterKey) as? [Double], pair.count == 2 else { return nil }
        return Coordinate(latitude: pair[0], longitude: pair[1])
    }

    private static func map(_ status: CLAuthorizationStatus) -> HealthInputs.LocationAuthorization {
        switch status {
        case .notDetermined: .notDetermined
        case .restricted: .restricted
        case .denied: .denied
        case .authorizedWhenInUse: .whenInUse
        case .authorizedAlways: .always
        @unknown default: .notDetermined
        }
    }
}
