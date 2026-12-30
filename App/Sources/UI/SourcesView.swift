// Lane: app
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Fuentes (design 8): every source's attributions verbatim with its link and count, the database licence, the
// OpenStreetMap and DGT credits, and the app's own licence.

import RadaresCore
import SwiftUI

struct SourcesView: View {
    @Environment(AppModel.self) private var model

    private var sources: [SourcesRules.Row] {
        guard let store = model.store else { return [] }
        return SourcesRules.rows(from: store.all, on: Date())
    }

    var body: some View {
        List {
            Section {
                ForEach(sources) { source in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(SourceNames.displayName(source.id)).font(.headline)
                            Spacer()
                            Text(source.activeCount.formatted()).monospacedDigit().foregroundStyle(.secondary)
                        }
                        if let status = source.statusLabel() {
                            Text(status).font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(source.attributions, id: \.self) { Text($0).font(.subheadline) }
                        if let url = source.url {
                            Link(url.host() ?? url.absoluteString, destination: url).font(.caption)
                        }
                    }
                }
            } header: {
                Text("Fuentes del archivo")
            } footer: {
                Text("Cada radar conserva la fuente y la atribución que publica el archivo.")
            }

            Section("Licencias") {
                Text("Base de datos: Open Database License (ODbL) 1.0.")
                Text("© OpenStreetMap contributors")
                Text("Datos: DGT (CC BY 4.0)")
                Text("App: GPL-3.0-or-later")
                Link("github.com/GeiserX/radares-anunciados", destination: URL(string: "https://github.com/GeiserX/radares-anunciados")!)
                Link("Archivo de radares: radares-anunciados-ha", destination: URL(string: "https://github.com/GeiserX/radares-anunciados-ha")!)
            }
        }
        .navigationTitle("Fuentes")
    }
}

/// Pure rules for the Fuentes screen, testable without SwiftUI.
enum SourcesRules {
    struct Row: Identifiable, Equatable, Sendable {
        let id: String
        let attributions: [String]
        let url: URL?
        let totalCount: Int
        let activeCount: Int
        let hasMobileAnnounced: Bool
        let lastValidTo: Date?

        /// Status subtitle for a source with announced mobile radars when none are active today,
        /// showing the last published date instead of letting historical counts look active.
        func statusLabel(locale: Locale = .autoupdatingCurrent) -> String? {
            guard hasMobileAnnounced, activeCount == 0 else { return nil }
            let en = Phrasing.isEnglish(locale)
            if let lastValidTo {
                let dateText = Self.shortDate(lastValidTo, locale: locale)
                return en ? "0 active today · last until \(dateText)" : "0 activos hoy · último hasta \(dateText)"
            }
            return en ? "0 active today" : "0 activos hoy"
        }

        private static func shortDate(_ date: Date, locale: Locale) -> String {
            let formatter = DateFormatter()
            formatter.calendar = FeedDecoder.madridCalendar
            formatter.timeZone = FeedDecoder.madrid
            formatter.locale = locale
            formatter.setLocalizedDateFormatFromTemplate("d MMM")
            return formatter.string(from: date)
        }
    }

    static func rows(from radars: [Radar], on day: Date) -> [Row] {
        // One row per source with its active count (for mobile_announced sources, only what is valid today);
        // each distinct attribution string once, the most used first.
        let groups = Dictionary(grouping: radars, by: \.source)
        return groups.map { source, items in
            let counts = Dictionary(grouping: items, by: \.attribution).mapValues(\.count)
            let attributions = counts.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
            let announced = items.filter { $0.kind == .mobileAnnounced }
            let hasMobileAnnounced = !announced.isEmpty
            let activeCount = hasMobileAnnounced
                ? items.filter { $0.kind == .reported || $0.isAlertable(on: day) }.count
                : items.count
            let lastValidTo = announced.compactMap(\.validTo).max()
            return Row(
                id: source,
                attributions: attributions,
                url: items.compactMap(\.url).first,
                totalCount: items.count,
                activeCount: activeCount,
                hasMobileAnnounced: hasMobileAnnounced,
                lastValidTo: lastValidTo
            )
        }
        .sorted { ($0.activeCount, $0.totalCount, $1.id) > ($1.activeCount, $1.totalCount, $0.id) }
    }
}
