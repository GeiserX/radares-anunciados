// Lane: app
// SPDX-License-Identifier: GPL-3.0-or-later
//
// The in-app map (design 4.4): the radars of the region on screen (points by kind, lines for stretches, unconfirmed
// reports in grey), the user's position, the Estado strip above, and below whether the app is watching now and the
// next or nearest radar. The map follows the user until they move it; the button follows again. The screen stays on
// during a drive.

import CoreLocation
import MapKit
import RadaresCore
import SwiftUI

struct MapView: View {
    @Environment(AppModel.self) private var model
    @State private var position: MapCameraPosition = Self.around(AppModel.lastKnown ?? Self.madrid)
    /// The region on screen, as MapKit last reported it.
    @State private var visible: MapRules.Query?
    @State private var cameraDistance: Double?
    @State private var me = AppModel.lastKnown
    @State private var following = true
    /// What is drawn, and the query it answers: computed when the query moves, not on every tick.
    @State private var items: [MapRules.Item] = []
    @State private var drawn: (query: MapRules.Query, inputs: MapRules.Inputs)?
    /// The nearest radar to the user, and what it was computed from.
    @State private var nearestIdle: MapRules.Nearest?
    @State private var nearestInputs: MapRules.Inputs?

    var body: some View {
        VStack(spacing: 0) {
            EstadoStrip()
            Map(position: $position) {
                UserAnnotation()
                ForEach(items) { item in
                    let radar = item.radar
                    if let line = item.line {
                        MapPolyline(coordinates: line.map(\.cl))
                            .stroke(radar.kind.color, lineWidth: 4)
                    }
                    Marker(
                        radar.kind == .reported ? String(localized: "Sin confirmar") : radar.name,
                        systemImage: radar.kind.symbol,
                        coordinate: radar.start.cl
                    )
                        .tint(radar.kind.color)
                }
            }
            .mapControls {
                MapCompass()
                MapScaleView()
            }
            .onMapCameraChange(frequency: .onEnd) { context in
                cameraDistance = context.camera.distance
                visible = MapRules.Query(
                    centre: Coordinate(context.region.center),
                    latitudeSpan: context.region.span.latitudeDelta, longitudeSpan: context.region.span.longitudeDelta
                )
                refreshItems()
            }
            .onChange(of: position.positionedByUser) { _, byUser in
                // A drag or a pinch: the map is the user's until the button is pressed.
                if byUser { following = false }
            }
            .overlay(alignment: .topTrailing) { recentreButton }
            .safeAreaInset(edge: .bottom) {
                DriveCard(status: status, radar: nearest?.radar, metres: nearest?.metres)
                    .padding()
            }
        }
        .task {
            // While driving the card follows the engine; the snapshot is a cheap actor read.
            while !Task.isCancelled {
                await model.refreshDriveSnapshot()
                tick()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        // The timer is the app's, not the view's: every way out of the screen or of the drive gives it back.
        .onChange(of: keepsAwake, initial: true) { _, awake in UIApplication.shared.isIdleTimerDisabled = awake }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .navigationTitle("Mapa")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
    }

    private var recentreButton: some View {
        Button {
            following = true
            me = currentPosition
            if let me { centre(on: me) }
        } label: {
            Image(systemName: following ? "location.fill" : "location")
                .font(.title3)
                .frame(width: 44, height: 44)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        }
        .padding(8)
        .accessibilityLabel(Text("Centrar en mi posición"))
    }

    private static let madrid = Coordinate(latitude: 40.4168, longitude: -3.7038)

    /// The map opens on the radius the radars are shown for, not on street level.
    private static func around(_ point: Coordinate) -> MapCameraPosition {
        .region(MKCoordinateRegion(
            center: point.cl,
            latitudinalMeters: Thresholds.mapRadiusM * 2,
            longitudinalMeters: Thresholds.mapRadiusM * 2
        ))
    }

    /// The engine's last fix during a drive, else the last position Core Location has.
    private var currentPosition: Coordinate? {
        model.driveSnapshot?.lastFix?.coordinate ?? AppModel.lastKnown
    }

    private var status: MapRules.Status {
        MapRules.status(state: model.driveState, warningsOff: model.warningsOff != nil)
    }

    private var keepsAwake: Bool { MapRules.keepsScreenAwake(model.driveState, now: Date()) }

    /// One poll: the camera moves only when the position did, and the lists are asked for only when they can differ.
    private func tick() {
        // The five minutes of a pause run out without any state change to redraw the view.
        UIApplication.shared.isIdleTimerDisabled = keepsAwake
        let previous = me
        let now = currentPosition
        if let now, MapRules.hasMoved(from: previous, to: now) {
            me = now
            if following {
                // The first position after opening on Madrid gets the opening radius; later ones keep the zoom.
                if previous == nil { position = Self.around(now) } else { centre(on: now) }
            }
            refreshNearest()
        } else if nearestIdle == nil || nearestInputs != inputs {
            // Parked: a new feed or a new day changes the answer without any movement.
            refreshNearest()
        }
        refreshItems()
    }

    private func centre(on point: Coordinate) {
        withAnimation(.easeInOut(duration: 1)) {
            position = cameraDistance.map { .camera(MapCamera(centerCoordinate: point.cl, distance: $0)) } ?? Self.around(point)
        }
    }

    /// What the lists depend on besides the position; nil before the first feed.
    private var inputs: MapRules.Inputs? {
        model.store.map { MapRules.Inputs(store: $0, generation: CurrentFeed.shared.current.generation, now: Date()) }
    }

    /// What the map draws (`MapRules.nearby`), with the road from the sidecar under each stretch.
    private func refreshItems() {
        guard let store = model.store else { return }
        // One read, so the roads drawn are the ones of the generation noted.
        let (feed, now) = (CurrentFeed.shared.current, Date())
        let inputs = MapRules.Inputs(store: store, generation: feed.generation, now: now)
        let query = visible ?? MapRules.Query(centre: me ?? Self.madrid, radius: Thresholds.mapRadiusM)
        if let drawn, drawn.inputs == inputs, drawn.query.covers(query) { return }
        items = MapRules.nearby(store: store, centre: query.centre, radius: query.drawnRadius, on: now) { feed.roads?.line(for: $0)?.vertices }
        drawn = (query, inputs)
    }

    /// The nearest radar to the user that can warn today, within the map radius.
    private func refreshNearest() {
        guard let me, let store = model.store else { return }
        nearestInputs = inputs
        nearestIdle = store.candidates(near: me, within: Thresholds.mapRadiusM, on: Date())
            .map { MapRules.Nearest(radar: $0, metres: RadarStore.gateDistance(from: me, to: $0)) }
            .min { $0.metres < $1.metres }
    }

    private var nearest: MapRules.Nearest? { MapRules.nearest(snapshot: model.driveSnapshot, idle: nearestIdle) }
}

/// The map's pure rules, testable without SwiftUI (design 4.4).
enum MapRules {
    /// What the drawn items and the nearest radar depend on besides the position: the radars, the road sidecar (it
    /// moves the feed's generation without a new store) and the day in Spain, which starts and ends announced radars.
    struct Inputs: Equatable {
        private let store: ObjectIdentifier
        private let generation: Int
        private let day: Date

        init(store: RadarStore, generation: Int, now: Date) {
            self.store = ObjectIdentifier(store)
            self.generation = generation
            day = FeedDecoder.madridCalendar.startOfDay(for: now)
        }
    }

    struct Nearest: Equatable {
        var radar: Radar
        var metres: Double
    }

    /// The card's radar: during a drive the engine's next one and its distance (design 4.4). The engine looks no further
    /// than its warn distance, so with nothing there, and without a drive, the nearest one within the map radius.
    static func nearest(snapshot: DriveSnapshot?, idle: Nearest?) -> Nearest? {
        guard let next = snapshot?.next, let metres = snapshot?.distanceMetres else { return idle }
        return Nearest(radar: next, metres: metres)
    }

    /// A region of the map, as a centre and the radius of the box around it.
    struct Query: Equatable {
        var centre: Coordinate
        var radius: Double

        /// Drawn beyond the screen by this factor, so a small move needs no new scan.
        static let margin = 1.5
        /// Zoomed out past this only the middle is drawn: thousands of markers help nobody and stall the map.
        static let maxRadius: Double = 30_000

        init(centre: Coordinate, radius: Double) {
            self.centre = centre
            self.radius = min(Self.maxRadius, max(Thresholds.mapRadiusM, radius))
        }

        init(centre: Coordinate, latitudeSpan: Double, longitudeSpan: Double) {
            let height = latitudeSpan * 111_320
            let width = longitudeSpan * 111_320 * cos(centre.latitude * .pi / 180)
            self.init(centre: centre, radius: max(height, width) / 2)
        }

        var drawnRadius: Double { radius * Self.margin }

        /// What was drawn for this query still fills `other`, and is not far more than it needs.
        func covers(_ other: Query) -> Bool {
            Geo.distance(centre, other.centre) + other.radius <= drawnRadius && radius <= other.radius * 2
        }
    }

    /// Whether warnings are running right now, for the card: a parked map must not look like a drive.
    enum Status: Equatable {
        case off
        case idle
        case probing
        case driving
        case paused
    }

    static func status(state: DriveState, warningsOff: Bool) -> Status {
        switch state {
        case .driving: .driving
        case .paused: .paused
        case .probing: .probing
        case .idle: warningsOff ? .off : .idle
        }
    }

    /// The screen stays on while the car drives and through a short stop; a parked car lets it sleep.
    static let awakeWhilePausedSeconds: TimeInterval = 300

    static func keepsScreenAwake(_ state: DriveState, now: Date) -> Bool {
        switch state {
        case .driving: true
        case .paused(let since): now.timeIntervalSince(since) < awakeWhilePausedSeconds
        case .idle, .probing: false
        }
    }

    /// Under this the position only wandered.
    static let movedMetres: Double = 10

    static func hasMoved(from old: Coordinate?, to new: Coordinate) -> Bool {
        old.map { Geo.distance($0, new) >= movedMetres } ?? true
    }

    /// One radar to draw, and for a stretch the coordinates of its line (the road when there is one, else the chord).
    struct Item: Identifiable, Equatable {
        let radar: Radar
        let line: [Coordinate]?
        var id: String { radar.id }
    }

    /// Drawn at all: a radar that can warn on `day`, or an unconfirmed report (grey). An announced mobile radar whose
    /// days are over, or an inactive one, would only be a stale marker.
    static func isShown(_ radar: Radar, on day: Date) -> Bool {
        radar.isAlertable(on: day) || radar.kind == .reported
    }

    /// Radars inside a box of `radius` around `centre` (a box, not a circle: cheaper, and the screen is a box). A point
    /// is kept when it is inside the box. A line is kept when an end is inside, or when its line passes within the box's
    /// half-diagonal of the centre: a corridor is often longer than the box, and a car in its middle must see it.
    /// `roadLine(id)` gives the road under a stretch when one is known; the map then draws it instead of the chord.
    static func nearby(
        store: RadarStore,
        centre: Coordinate,
        radius: Double = Thresholds.mapRadiusM,
        on day: Date,
        roadLine: (String) -> [Coordinate]? = { _ in nil }
    ) -> [Item] {
        let dLat = radius / 111_320
        let dLon = dLat / max(cos(centre.latitude * .pi / 180), 0.01)
        let halfDiagonal = radius * 2.0.squareRoot()
        func inBox(_ point: Coordinate) -> Bool {
            abs(point.latitude - centre.latitude) <= dLat && abs(point.longitude - centre.longitude) <= dLon
        }
        // The half-diagonal reach in degrees, for a cheap bounding-box test before any distance is computed.
        let reachLat = dLat * 2.0.squareRoot(), reachLon = dLon * 2.0.squareRoot()
        func mayReach(_ points: [Coordinate]) -> Bool {
            guard let first = points.first else { return false }
            var minLat = first.latitude, maxLat = first.latitude, minLon = first.longitude, maxLon = first.longitude
            for p in points.dropFirst() {
                minLat = min(minLat, p.latitude); maxLat = max(maxLat, p.latitude)
                minLon = min(minLon, p.longitude); maxLon = max(maxLon, p.longitude)
            }
            return maxLat >= centre.latitude - reachLat && minLat <= centre.latitude + reachLat
                && maxLon >= centre.longitude - reachLon && minLon <= centre.longitude + reachLon
        }
        func crosses(_ line: [Coordinate]) -> Bool {
            guard mayReach(line) else { return false }
            return zip(line, line.dropFirst()).contains { a, b in
                Geo.distanceToChord(point: centre, from: a, to: b) <= halfDiagonal
            }
        }
        return store.all.compactMap { radar in
            guard isShown(radar, on: day) else { return nil }
            guard let end = radar.end else {
                return inBox(radar.start) ? Item(radar: radar, line: nil) : nil
            }
            let road = roadLine(radar.id).flatMap { $0.count >= 2 ? $0 : nil }
            let line = road ?? [radar.start, end]
            guard inBox(radar.start) || inBox(end) || crosses([radar.start, end]) || (road.map(crosses) ?? false) else {
                return nil
            }
            return Item(radar: radar, line: line)
        }
    }
}

/// The worst Estado row, one line above the map; tapping it opens Estado.
struct EstadoStrip: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button {
            model.selectedTab = .estado
        } label: {
            HStack {
                Image(systemName: model.overall?.symbol ?? "hourglass")
                if let off = model.warningsOff {
                    Text(off.detail)
                } else {
                    switch model.overall {
                    case .ok: Text("Todo listo para avisar")
                    case .warn: Text("Avisa, con puntos por revisar")
                    case .fail: Text("Hay un problema: toca para verlo")
                    case nil: Text("Comprobando el estado…")
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(model.overall?.color ?? .gray)
        }
    }
}

/// The card under the map: whether warnings are running, then the radar.
struct DriveCard: View {
    let status: MapRules.Status
    let radar: Radar?
    let metres: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(status.label)
            } icon: {
                Image(systemName: status.symbol).foregroundStyle(status.color)
            }
            .font(.subheadline.weight(.semibold))
            if let radar, let metres {
                NearestRow(radar: radar, metres: metres)
            } else if status == .driving {
                Text("Sin radares por delante").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

extension MapRules.Status {
    var label: LocalizedStringKey {
        switch self {
        case .off: "Sin avisos ahora"
        case .idle: "Sin viaje: vista previa"
        case .probing: "Comprobando si conduces"
        case .driving: "En viaje: avisos activos"
        case .paused: "Viaje en pausa"
        }
    }

    var symbol: String {
        switch self {
        case .off: "bell.slash.fill"
        case .idle: "eye"
        case .probing: "location.magnifyingglass"
        case .driving: "car.fill"
        case .paused: "pause.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .off: .red
        case .idle: .secondary
        case .probing: .blue
        case .driving: .green
        case .paused: .orange
        }
    }
}

struct NearestRow: View {
    let radar: Radar
    let metres: Double

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: radar.kind.symbol)
                .font(.title2)
                .foregroundStyle(radar.kind.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(radar.kind.label).font(.headline)
                Text(radar.road ?? radar.name).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(Measurement(value: metres, unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .road)))
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                if let limit = radar.maxspeed {
                    Text("Límite \(limit)").font(.caption)
                }
            }
        }
    }
}
