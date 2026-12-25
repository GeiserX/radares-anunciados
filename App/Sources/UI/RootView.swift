// Lane: app
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Tabs: map (first), Estado with a badge while something is broken, settings.

import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.selectedTab) {
            NavigationStack { MapView() }
                .tabItem { Label("Mapa", systemImage: "map") }
                .tag(AppModel.Tab.mapa)
            NavigationStack { HealthView() }
                .tabItem { Label("Estado", systemImage: "checklist") }
                .badge(model.overall == .fail ? Text(verbatim: "!") : nil)
                .tag(AppModel.Tab.estado)
            NavigationStack { SettingsView() }
                .tabItem { Label("Ajustes", systemImage: "gearshape") }
                .tag(AppModel.Tab.ajustes)
        }
        .fullScreenCover(isPresented: $model.showOnboarding) {
            OnboardingFlow()
        }
    }
}
