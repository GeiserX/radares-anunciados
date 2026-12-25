// Lane: app
// SPDX-License-Identifier: GPL-3.0-or-later
//
// SwiftUI App with the UIKit delegate adaptor: background launches (fence exit, significant change, BG task)
// go through AppDelegate before any scene exists (design 3.3).

import RadaresCore
import SwiftUI

@main
struct RadaresApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase

    /// Unit tests host the app process only to load symbols; mounting MapView and running foreground feed refreshes
    /// contends with tests for CPU and mutates `CurrentFeed.shared` concurrently.
    private static let isUnitTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    var body: some Scene {
        WindowGroup {
            if Self.isUnitTesting {
                EmptyView()
            } else {
                RootView()
                    .environment(AppModel.shared)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, !Self.isUnitTesting else { return }
            // Design 5.2: on every foreground, refresh if the feed is older than Thresholds.refreshForegroundHours;
            // the -StartDriveForTest argument.
            Task { await AppModel.shared.didBecomeActive() }
        }
    }
}
