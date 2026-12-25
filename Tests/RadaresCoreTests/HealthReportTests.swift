// Lane: core
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Each Estado rule with a positive and a negative input (design 6).

import XCTest
@testable import RadaresCore

final class HealthReportTests: XCTestCase {
    /// Inputs that make every row ok, so each test flips one thing.
    func healthy() -> HealthInputs {
        var d = HealthInputs.SessionDiagnostics()
        d.serviceSessionRequired = false
        return HealthInputs(
            now: t0,
            locationAuthorization: .always,
            preciseLocation: true,
            sessionDiagnostics: d,
            sessionTaken: true,
            backgroundLaunches: 3,
            drives: 4,
            lastEventWasWillTerminate: false,
            parkedFenceFlags: [],
            parkedFenceIdentifierPresent: true,
            slcStarted: true,
            lastSlcDelivery: t0.addingTimeInterval(-3600),
            lastDriveEnded: t0.addingTimeInterval(-7200),
            feedFetchedAt: t0.addingTimeInterval(-3600),
            feedFeatureCount: 4500,
            feedConsecutiveFailures: 0,
            backgroundRefresh: .available,
            pendingRefreshRequests: 1,
            lastBgTaskRan: t0.addingTimeInterval(-86_400),
            lowPowerMode: false,
            notificationAuthorization: .authorized,
            timeSensitiveSetting: .enabled,
            carPlaySetting: .enabled,
            carPlayConnected: true,
            carPlayNotificationsSupported: true,
            motionAuthorization: .authorized,
            lastSpeechSetActiveError: nil,
            spanishVoiceAvailable: true,
            protectionVerified: true,
            lastDriveMaxGapSeconds: 2,
            lastDriveHadLateAlert: false
        )
    }

    func row(_ title: String, _ inputs: HealthInputs, locale: Locale = Fixtures.es) -> HealthItem {
        healthReport(inputs, locale: locale).first { $0.title == HealthTitles.localized(title, locale: locale) }!
    }

    /// English phone: every title and detail is English; the Spanish titles stay the row ids.
    func testEnglishLocaleTranslatesEveryRow() {
        var i = healthy()
        i.locationAuthorization = .whenInUse
        let en = healthReport(i, locale: Fixtures.en)
        XCTAssertEqual(en.map(\.title), ["Location", "Always session", "Background launches", "Parked fence", "Significant change", "Data", "Background refresh", "Notifications", "CarPlay", "Motion", "Voice", "Files", "Last drive"])
        XCTAssertEqual(en[0].detail, "While Using only: open the app before you drive, or grant Always")
        XCTAssertEqual(en[5].detail, "4500 radars, 1 h ago")
        let spanishWords = ["hace", "Siempre", "Sin ", "Valla", "viajes", "Voz", "Datos", "Última"]
        for row in en {
            XCTAssertFalse(spanishWords.contains { row.detail.contains($0) }, "\(row.title): \(row.detail)")
        }
        XCTAssertEqual(healthReport(i)[0].title, HealthTitles.location, "Spanish by default")
        XCTAssertEqual(HealthTitles.localized(HealthTitles.lastDrive, locale: Fixtures.en), "Last drive")
        XCTAssertEqual(HealthTitles.localized(HealthTitles.lastDrive, locale: Fixtures.es), HealthTitles.lastDrive)
    }

    func testAHealthyPhoneIsAllGreenWithThirteenRows() {
        let report = healthReport(healthy())
        XCTAssertEqual(report.count, 13)
        XCTAssertEqual(report.filter { $0.status != .ok }.map(\.title), [])
        XCTAssertEqual(report.map(\.title), [
            HealthTitles.location, HealthTitles.session, HealthTitles.launches, HealthTitles.fence, HealthTitles.slc,
            HealthTitles.feed, HealthTitles.refresh, HealthTitles.notifications, HealthTitles.carPlay, HealthTitles.motion,
            HealthTitles.voice, HealthTitles.files, HealthTitles.lastDrive,
        ])
    }

    /// Off, paused and never armed each say so first, whatever the other rows read; an armed phone has no such row.
    func testWarningsThatWillNotComeAreTheFirstRow() {
        XCTAssertNil(warningsOffRow(healthReport(healthy(), locale: Fixtures.es), locale: Fixtures.es))

        var off = healthy()
        off.warningsEnabled = false
        XCTAssertEqual(healthReport(off).first?.title, HealthTitles.warnings)
        XCTAssertEqual(row(HealthTitles.warnings, off).status, .fail)
        XCTAssertEqual(row(HealthTitles.warnings, off).action, .enableWarnings)
        XCTAssertEqual(warningsOffRow(healthReport(off, locale: Fixtures.en), locale: Fixtures.en)?.detail, "Warnings are off: the app warns about nothing")

        var paused = healthy()
        paused.warningsPausedToday = true
        XCTAssertEqual(row(HealthTitles.warnings, paused).status, .warn)
        XCTAssertEqual(row(HealthTitles.warnings, paused).action, .resumeWarnings)

        var unarmed = healthy()
        unarmed.sessionTaken = false
        unarmed.slcStarted = false
        XCTAssertEqual(row(HealthTitles.warnings, unarmed).status, .fail, "granted and switched on, yet nothing is armed")
        unarmed.locationAuthorization = .denied
        XCTAssertNil(warningsOffRow(healthReport(unarmed, locale: Fixtures.es), locale: Fixtures.es), "the location row says why")
    }

    func testAnEmptyReportIsNotGreen() {
        XCTAssertNil(overallStatus([]))
        XCTAssertEqual(overallStatus(healthReport(healthy())), .ok)
        var i = healthy()
        i.motionAuthorization = .denied
        XCTAssertEqual(overallStatus(healthReport(i)), .warn)
        i.slcStarted = false
        XCTAssertEqual(overallStatus(healthReport(i)), .fail)
    }

    func testLocation() {
        var i = healthy()
        XCTAssertEqual(row(HealthTitles.location, i).status, .ok)
        i.locationAuthorization = .whenInUse
        XCTAssertEqual(row(HealthTitles.location, i).status, .warn)
        XCTAssertEqual(row(HealthTitles.location, i).action, .openSettings)
        i.locationAuthorization = .denied
        XCTAssertEqual(row(HealthTitles.location, i).status, .fail)
        i.locationAuthorization = .always
        i.preciseLocation = false
        XCTAssertEqual(row(HealthTitles.location, i).status, .fail)
    }

    func testSession() {
        var i = healthy()
        XCTAssertEqual(row(HealthTitles.session, i).status, .ok)
        i.sessionTaken = false
        XCTAssertEqual(row(HealthTitles.session, i).status, .warn)
        i.sessionTaken = true
        i.sessionDiagnostics.alwaysAuthorizationDenied = true
        let r = row(HealthTitles.session, i)
        XCTAssertEqual(r.status, .fail)
        XCTAssertTrue(r.detail.contains("Siempre"))
        var j = healthy()
        j.sessionDiagnostics.fullAccuracyDenied = true
        XCTAssertEqual(row(HealthTitles.session, j).status, .fail)
        var k = healthy()
        k.sessionDiagnostics.authorizationRequestInProgress = true
        XCTAssertEqual(row(HealthTitles.session, k).status, .ok, "a request in progress is not a failure")
    }

    func testBackgroundLaunches() {
        var i = healthy()
        XCTAssertEqual(row(HealthTitles.launches, i).status, .ok)
        i.backgroundLaunches = 0
        let warn = row(HealthTitles.launches, i)
        XCTAssertEqual(warn.status, .warn)
        XCTAssertNil(warn.action, "nothing to configure: the wake-ups are the only self-start")
        i.drives = 0
        XCTAssertEqual(row(HealthTitles.launches, i).status, .ok, "no drives, nothing to expect")
        i.lastEventWasWillTerminate = true
        let r = row(HealthTitles.launches, i)
        XCTAssertEqual(r.status, .fail)
        XCTAssertTrue(r.detail.contains("selector"))
    }

    func testParkedFence() {
        var i = healthy()
        XCTAssertEqual(row(HealthTitles.fence, i).status, .ok)
        i.parkedFenceIdentifierPresent = false
        XCTAssertEqual(row(HealthTitles.fence, i).status, .warn)
        i.parkedFenceIdentifierPresent = true
        i.parkedFenceFlags = ["conditionLimitExceeded"]
        XCTAssertEqual(row(HealthTitles.fence, i).status, .fail)
        i.parkedFenceFlags = ["accuracyLimited"]
        XCTAssertEqual(row(HealthTitles.fence, i).status, .ok, "other flags are logged, not red")
    }

    /// Everything granted on day 0, nothing has had the time to happen yet: no row asks for a review.
    func testAFreshInstallWithEverythingGrantedIsGreen() {
        var i = healthy()
        i.backgroundLaunches = 0
        i.drives = 0
        i.lastSlcDelivery = nil
        i.lastDriveEnded = nil
        i.lastBgTaskRan = nil
        i.lastDriveMaxGapSeconds = nil
        i.carPlaySetting = .notSupported
        i.carPlayConnected = false
        i.parkedFenceIdentifierPresent = false
        i.parkedFenceAwaitingFix = true
        XCTAssertEqual(healthReport(i).filter { $0.status != .ok }.map(\.title), [])
        XCTAssertEqual(overallStatus(healthReport(i)), .ok)
    }

    /// Before the first position there is nowhere to put the fence; after it, or with nothing armed, a missing one shows.
    func testAMissingFenceIsFineOnlyWhileAwaitingTheFirstPosition() {
        var i = healthy()
        i.parkedFenceIdentifierPresent = false
        i.parkedFenceAwaitingFix = true
        XCTAssertEqual(row(HealthTitles.fence, i).status, .ok)
        XCTAssertEqual(row(HealthTitles.fence, i, locale: Fixtures.en).detail, "Ready, awaiting the first position")
        i.slcStarted = false
        XCTAssertEqual(row(HealthTitles.fence, i).status, .warn)
        i.slcStarted = true
        i.locationAuthorization = .denied
        XCTAssertEqual(row(HealthTitles.fence, i).status, .warn)
        i = healthy()
        i.parkedFenceAwaitingFix = true
        i.parkedFenceFlags = ["conditionLimitExceeded"]
        XCTAssertEqual(row(HealthTitles.fence, i).status, .fail)
    }

    func testSignificantChange() {
        var i = healthy()
        XCTAssertEqual(row(HealthTitles.slc, i).status, .ok)
        i.slcStarted = false
        XCTAssertEqual(row(HealthTitles.slc, i).status, .fail)
        i.slcStarted = true
        i.lastSlcDelivery = t0.addingTimeInterval(-15 * 86_400)
        XCTAssertEqual(row(HealthTitles.slc, i).status, .fail, "15 days silent while drives happened")
        i.lastDriveEnded = t0.addingTimeInterval(-20 * 86_400)
        XCTAssertEqual(row(HealthTitles.slc, i).status, .ok, "no recent drive, no expectation")
        i.lastSlcDelivery = nil
        XCTAssertEqual(row(HealthTitles.slc, i).status, .ok)
    }

    func testFeed() {
        var i = healthy()
        XCTAssertEqual(row(HealthTitles.feed, i).status, .ok)
        i.feedFetchedAt = t0.addingTimeInterval(-3 * 86_400)
        XCTAssertEqual(row(HealthTitles.feed, i).status, .warn)
        i.feedFetchedAt = t0.addingTimeInterval(-8 * 86_400)
        XCTAssertEqual(row(HealthTitles.feed, i).status, .fail)
        XCTAssertEqual(row(HealthTitles.feed, i).action, .refreshFeed)
        i.feedCheckedAt = t0.addingTimeInterval(-3600)
        XCTAssertEqual(row(HealthTitles.feed, i).status, .ok, "8 days old and confirmed an hour ago by a 304")
        XCTAssertEqual(row(HealthTitles.feed, i).detail, "4500 radares, hace 1 h")
        i = healthy()
        i.feedFeatureCount = 1999
        XCTAssertEqual(row(HealthTitles.feed, i).status, .fail)
        i = healthy()
        i.feedConsecutiveFailures = 3
        XCTAssertEqual(row(HealthTitles.feed, i).status, .fail)
        i.feedConsecutiveFailures = 2
        XCTAssertEqual(row(HealthTitles.feed, i).status, .ok)
        i.feedFetchedAt = nil
        XCTAssertEqual(row(HealthTitles.feed, i).status, .fail)
    }

    func testBackgroundRefresh() {
        var i = healthy()
        XCTAssertEqual(row(HealthTitles.refresh, i).status, .ok)
        i.backgroundRefresh = .denied
        XCTAssertEqual(row(HealthTitles.refresh, i).status, .fail)
        i.backgroundRefresh = .restricted
        XCTAssertEqual(row(HealthTitles.refresh, i).status, .warn)
        i = healthy()
        i.lowPowerMode = true
        XCTAssertEqual(row(HealthTitles.refresh, i).status, .warn)
        i = healthy()
        i.lastBgTaskRan = t0.addingTimeInterval(-4 * 86_400)
        XCTAssertEqual(row(HealthTitles.refresh, i).status, .warn)
    }

    /// iOS picks the first run, so a pending request with recent data is not a fault; no request or old data is.
    func testBackgroundRefreshThatHasNeverRun() {
        var i = healthy()
        i.lastBgTaskRan = nil
        XCTAssertEqual(row(HealthTitles.refresh, i).status, .ok)
        XCTAssertEqual(row(HealthTitles.refresh, i).detail, "Programada, esperando la primera ejecución")
        XCTAssertEqual(row(HealthTitles.refresh, i, locale: Fixtures.en).detail, "Scheduled, awaiting the first run")
        i.pendingRefreshRequests = 0
        XCTAssertEqual(row(HealthTitles.refresh, i).status, .warn, "nothing scheduled")
        i.pendingRefreshRequests = 1
        i.feedFetchedAt = t0.addingTimeInterval(-4 * 86_400)
        XCTAssertEqual(row(HealthTitles.refresh, i).status, .warn, "the data is getting old and no run came")
        i.feedCheckedAt = t0.addingTimeInterval(-3600)
        XCTAssertEqual(row(HealthTitles.refresh, i).status, .ok, "confirmed an hour ago by a 304")
        i.feedFetchedAt = nil
        i.feedCheckedAt = nil
        XCTAssertEqual(row(HealthTitles.refresh, i).status, .warn)
        i = healthy()
        i.lastBgTaskRan = nil
        i.lowPowerMode = true
        XCTAssertEqual(row(HealthTitles.refresh, i).status, .warn)
        i.backgroundRefresh = .denied
        XCTAssertEqual(row(HealthTitles.refresh, i).status, .fail)
    }

    func testNotifications() {
        var i = healthy()
        XCTAssertEqual(row(HealthTitles.notifications, i).status, .ok)
        i.timeSensitiveSetting = .disabled
        XCTAssertEqual(row(HealthTitles.notifications, i).status, .warn)
        i.timeSensitiveSetting = .notSupported
        XCTAssertEqual(row(HealthTitles.notifications, i).status, .warn)
        XCTAssertFalse(row(HealthTitles.notifications, i).detail.contains("urgentes permitidas"), "iOS offers none to this build")
        XCTAssertTrue(row(HealthTitles.notifications, i, locale: Fixtures.en).detail.contains("not Time Sensitive"))
        i.notificationAuthorization = .denied
        XCTAssertEqual(row(HealthTitles.notifications, i).status, .fail)
        i.notificationAuthorization = .provisional
        XCTAssertEqual(row(HealthTitles.notifications, i).status, .fail, "provisional is quiet delivery, not what the driver needs")
    }

    /// CarPlay: green when iOS draws the banner on the car screen, amber only once the phone has met CarPlay and
    /// something stops the banner there, never red (the voice and the phone still warn).
    func testCarPlay() {
        var i = healthy()
        XCTAssertEqual(row(HealthTitles.carPlay, i).status, .ok)
        XCTAssertEqual(row(HealthTitles.carPlay, i).detail, "Permitido: el aviso sale también en la pantalla del coche")

        i.carPlaySetting = .disabled
        XCTAssertEqual(row(HealthTitles.carPlay, i).status, .warn)
        XCTAssertEqual(row(HealthTitles.carPlay, i).action, .openSettings)
        XCTAssertTrue(row(HealthTitles.carPlay, i, locale: Fixtures.en).detail.contains("Show in CarPlay"))

        // A permission granted before the app asked for `.carPlay` (0.1.0, 0.1.1) reads as not supported.
        i.carPlaySetting = .notSupported
        XCTAssertEqual(row(HealthTitles.carPlay, i).status, .warn)
        i.carPlayConnected = false
        XCTAssertEqual(row(HealthTitles.carPlay, i).status, .ok, "no CarPlay seen yet: green")
        XCTAssertEqual(row(HealthTitles.carPlay, i).detail, "El permiso de notificaciones no incluye CarPlay (aún no conectado a CarPlay)",
                       "the permission fact shows before the phone ever meets CarPlay")
        XCTAssertEqual(row(HealthTitles.carPlay, i).action, .openSettings)

        i = healthy()
        i.carPlayNotificationsSupported = false
        XCTAssertEqual(row(HealthTitles.carPlay, i).status, .warn, "iOS 18.0 to 18.3 on CarPlay")
        XCTAssertTrue(row(HealthTitles.carPlay, i).detail.contains("18.4"))

        i = healthy()
        i.notificationAuthorization = .denied
        XCTAssertEqual(row(HealthTitles.carPlay, i).status, .warn)
        XCTAssertEqual(row(HealthTitles.notifications, i).status, .fail, "the Notificaciones row stays the red one")

        for setting in [HealthInputs.NotificationSetting.enabled, .disabled, .notSupported] {
            i = healthy()
            i.carPlaySetting = setting
            XCTAssertNotEqual(row(HealthTitles.carPlay, i).status, .fail)
        }
    }

    func testMotion() {
        var i = healthy()
        XCTAssertEqual(row(HealthTitles.motion, i).status, .ok)
        i.motionAuthorization = .denied
        XCTAssertEqual(row(HealthTitles.motion, i).status, .warn)
        i.motionAuthorization = .notDetermined
        XCTAssertEqual(row(HealthTitles.motion, i).status, .warn)
        XCTAssertEqual(row(HealthTitles.motion, i).action, .openOnboarding)
    }

    func testVoice() {
        var i = healthy()
        XCTAssertEqual(row(HealthTitles.voice, i).status, .ok)
        i.lastSpeechSetActiveError = "cannotStartPlaying"
        let r = row(HealthTitles.voice, i)
        XCTAssertEqual(r.status, .fail)
        XCTAssertTrue(r.detail.contains("cannotStartPlaying"))
        i = healthy()
        i.spanishVoiceAvailable = false
        XCTAssertEqual(row(HealthTitles.voice, i).status, .fail)
    }

    func testFiles() {
        var i = healthy()
        XCTAssertEqual(row(HealthTitles.files, i).status, .ok)
        i.protectionVerified = nil
        XCTAssertEqual(row(HealthTitles.files, i).status, .warn)
        i.protectionVerified = false
        XCTAssertEqual(row(HealthTitles.files, i).status, .fail)
    }

    func testLastDrive() {
        var i = healthy()
        XCTAssertEqual(row(HealthTitles.lastDrive, i).status, .ok)
        i.lastDriveMaxGapSeconds = 11
        XCTAssertEqual(row(HealthTitles.lastDrive, i).status, .warn)
        i.lastDriveMaxGapSeconds = 10
        XCTAssertEqual(row(HealthTitles.lastDrive, i).status, .ok)
        i.lastDriveHadLateAlert = true
        XCTAssertEqual(row(HealthTitles.lastDrive, i).status, .warn)
        i.lastDriveMaxGapSeconds = nil
        XCTAssertEqual(row(HealthTitles.lastDrive, i).status, .ok, "no drive yet")
    }
}
