// Lane: app
// SPDX-License-Identifier: GPL-3.0-or-later
//
// The in-app map (design 4.4): the radars of the region on screen (points by kind, lines for stretches, unconfirmed
// reports in grey, one marker per announced street), the user's position, a floating pill only when something stops the
// warnings, and below the next or nearest radar, with the state of the drive when there is one. The map follows the user
// until they move it; the button follows again. The screen stays on during a drive.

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
        Map(position: $position) {
            UserAnnotation()
            ForEach(items) { item in
                let radar = item.radar
                if let style = item.lineStyle {
                    ForEach(Array(item.lines.enumerated()), id: \.offset) { _, line in
                        let coordinates = line.map(\.cl)
                        if let haloStyle = style.haloStrokeStyle, let haloOpacity = style.haloOpacity {
                            MapPolyline(coordinates: coordinates)
                                .stroke(.black.opacity(haloOpacity), style: haloStyle)
                        }
                        MapPolyline(coordinates: coordinates)
                            .stroke(radar.kind.color.opacity(style.opacity), style: style.strokeStyle)
                    }
                }
                if let endCap = item.endCapCoordinate {
                    Annotation("", coordinate: endCap.cl, anchor: .center) {
                        Circle()
                            .fill(radar.kind.color)
                            .overlay {
                                Circle().stroke(.black.opacity(0.67), lineWidth: 1)
                            }
                            .frame(width: 10, height: 10)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    .annotationTitles(.hidden)
                }
                Marker(
                    radar.kind == .reported ? String(localized: "Sin confirmar") : radar.name,
                    systemImage: radar.kind.symbol,
                    coordinate: item.markerCoordinate.cl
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
        .overlay(alignment: .top) { ProblemPill() }
        .overlay(alignment: .topTrailing) { recentreButton }
        .safeAreaInset(edge: .bottom) {
            // Before the first position and the first feed nobody knows what is near: no card rather than "none".
            if status.header != nil || nearest != nil || nearestInputs != nil {
                DriveCard(status: status, radar: nearest?.radar, metres: nearest?.metres)
                    .padding()
            }
        }
        .task {
            // Keep foreground position fresh while the map is visible so movement triggers a re-probe.
            AppModel.locationManager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            AppModel.locationManager.distanceFilter = 20
            AppModel.locationManager.startUpdatingLocation()
            defer { AppModel.locationManager.stopUpdatingLocation() }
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
        // Opening the app probes for a few seconds only. A driver who sat still that long and leaves with the map open
        // gets the next probe here, without waiting for a wake-up.
        if let last = AppModel.locationManager.location,
           MapRules.shouldProbe(state: model.driveState, speed: last.speed, age: -last.timestamp.timeIntervalSinceNow) {
            Task { await LocationCoordinator.shared.startForegroundDriveIfWanted() }
        }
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
        let (feed, now) = (CurrentFeed.shared.current, Date())
        nearestInputs = MapRules.Inputs(store: store, generation: feed.generation, now: now)
        nearestIdle = MapRules.nearestIdle(store: store, roads: feed.roads, near: me, within: Thresholds.mapRadiusM, on: now)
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

    /// Distance from `point` to `radar` for the idle nearest-radar card: minimum distance to its street road
    /// polylines, or to its snapped stretch road polyline, else `RadarStore.gateDistance`.
    static func idleDistance(from point: Coordinate, to radar: Radar, roadLine: (String) -> Polyline? = { _ in nil }) -> Double {
        if !radar.streetLines.isEmpty {
            return RoadApproach.minLateral(radar.streetLines, at: point)
        }
        if radar.isLine, let road = roadLine(radar.id) {
            return road.project(point).lateralMetres
        }
        return RadarStore.gateDistance(from: point, to: radar)
    }

    /// Nearest alertable radar within `radius` of `point`, using road polyline distances for streets and stretches.
    static func nearestIdle(
        store: RadarStore,
        roads: RoadGeometry? = nil,
        near point: Coordinate,
        within radius: Double = Thresholds.mapRadiusM,
        on day: Date
    ) -> Nearest? {
        var candidates = store.candidates(near: point, within: radius, on: day)
        if let roads {
            let have = Set(candidates.map(\.id))
            for id in roads.lineCandidates(near: point, within: radius) where !have.contains(id) {
                if let radar = store.radar(id: id), radar.isLine, radar.isAlertable(on: day) {
                    candidates.append(radar)
                }
            }
        }
        return candidates
            .map { Nearest(radar: $0, metres: idleDistance(from: point, to: $0) { roads?.line(for: $0) }) }
            // The road index compares boxes, so a road near a corner of the box can be farther than `radius`.
            .filter { $0.metres <= radius }
            .min { $0.metres < $1.metres }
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

    /// The pill on the map: only what stops the warnings. A row to review stays in Estado.
    static func showsProblem(overall: HealthItem.Status?, warningsOff: Bool) -> Bool {
        overall == .fail || warningsOff
    }

    /// The map is open, nothing runs and the phone has just moved faster than walking.
    static func shouldProbe(state: DriveState, speed: Double, age: TimeInterval) -> Bool {
        state == .idle && speed >= Thresholds.probeMovingSpeedMps && age < 10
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

    /// Visual styling of a drawn polyline on the map, distinguishing fixed average-speed sections from translucent
    /// dashed mobile corridors and announced streets.
    enum LineStyle: Equatable, Sendable {
        case averageSpeedSection
        case mobileCorridor
        case street

        var lineWidth: CGFloat {
            switch self {
            case .averageSpeedSection: 3.5
            case .mobileCorridor, .street: 2.5
            }
        }

        var opacity: Double {
            switch self {
            case .averageSpeedSection: 0.85
            case .mobileCorridor, .street: 0.45
            }
        }

        var dash: [CGFloat] {
            switch self {
            case .averageSpeedSection: []
            case .mobileCorridor: [8, 6]
            case .street: [4, 4]
            }
        }

        var strokeStyle: StrokeStyle {
            StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round, dash: dash)
        }

        /// Wider dark casing beneath an average-speed section stroke so the orange line stays legible on the map.
        var haloLineWidth: CGFloat? {
            switch self {
            case .averageSpeedSection: 5.5
            case .mobileCorridor, .street: nil
            }
        }

        var haloOpacity: Double? {
            switch self {
            case .averageSpeedSection: 0.67
            case .mobileCorridor, .street: nil
            }
        }

        var haloStrokeStyle: StrokeStyle? {
            haloLineWidth.map { StrokeStyle(lineWidth: $0, lineCap: .round, lineJoin: .round) }
        }
    }

    /// One radar to draw, and for a stretch or announced street its road polyline part(s) (empty when no road geometry
    /// exists; never a 2-point straight chord or synthetic link between disjoint branches).
    struct Item: Identifiable, Equatable {
        let radar: Radar
        let lines: [[Coordinate]]
        var id: String { radar.id }
        var isStreet: Bool { radar.end == nil && !lines.isEmpty }

        var lineStyle: LineStyle? {
            guard !lines.isEmpty else { return nil }
            if isStreet { return .street }
            switch radar.role {
            case .averageSpeedSection: return .averageSpeedSection
            case .mobileCorridor: return .mobileCorridor
            case .point: return nil
            }
        }

        /// Final road coordinate for an average-speed section with snapped road geometry, where an orange end-cap dot
        /// marks the end of the section.
        var endCapCoordinate: Coordinate? {
            guard lineStyle == .averageSpeedSection else { return nil }
            return lines.first?.last
        }

        /// Where the marker sits:
        /// - for an announced street with real `streetLines`, the arc-length midpoint of the longest road part;
        /// - for a mobile corridor with snapped road geometry, the midpoint of the polyline;
        /// - otherwise `radar.start`.
        var markerCoordinate: Coordinate {
            if isStreet, let longest = radar.streetLines.max(by: { $0.length < $1.length }) {
                return longest.coordinate(atAlong: longest.length / 2)
            }
            if radar.role == .mobileCorridor, let line = lines.first, let mid = MapRules.midpoint(of: line) {
                return mid
            }
            return radar.start
        }
    }

    /// Arc-length midpoint along a polyline, falling back to the middle vertex if all vertices coincide.
    static func midpoint(of line: [Coordinate]) -> Coordinate? {
        guard !line.isEmpty else { return nil }
        if let polyline = Polyline(vertices: line) {
            return polyline.coordinate(atAlong: polyline.length / 2)
        }
        return line[line.count / 2]
    }

    /// Announced streets among `radars`:
    /// - When `radar.street` is present, circles sharing that street ID collapse into one item: using the real
    ///   multipart `streetLines` when present, else falling back to the point-chain when there are multiple circles.
    /// - When `radar.street` is nil (legacy feed), circles with the same `(source, name, validFrom)` within
    ///   `announcedStreetLinkM` collapse into one point-chain item.
    /// Keyed by radar ID: the representative carries its polyline part(s), suppressed siblings carry `nil`.
    static func announcedStreets(_ radars: [Radar]) -> [String: [[Coordinate]]?] {
        let announced = radars.filter { $0.kind == .mobileAnnounced && $0.end == nil }
        var result: [String: [[Coordinate]]?] = [:]

        // 1. Grouped by explicit `street` ID.
        let byStreet = Dictionary(grouping: announced.filter { $0.street != nil }) { $0.street! }
        for group in byStreet.values {
            if let rep = group.first(where: { !$0.streetLines.isEmpty }) {
                for radar in group { result.updateValue(nil, forKey: radar.id) }
                result.updateValue(rep.streetLines.map(\.vertices), forKey: rep.id)
            } else if group.count > 1 {
                let centre = Coordinate(
                    latitude: group.map(\.start.latitude).reduce(0, +) / Double(group.count),
                    longitude: group.map(\.start.longitude).reduce(0, +) / Double(group.count)
                )
                let middle = group.min { Geo.distance($0.start, centre) < Geo.distance($1.start, centre) }!
                for radar in group { result.updateValue(nil, forKey: radar.id) }
                result.updateValue([inOrder(group.map(\.start), centre: centre)], forKey: middle.id)
            }
        }

        // 2. Legacy feed without `street` ID.
        struct Key: Hashable {
            let source: String, name: String, validFrom: Date?
        }
        var legacy: [Radar] = []
        for radar in announced where radar.street == nil {
            if !radar.streetLines.isEmpty {
                result.updateValue(radar.streetLines.map(\.vertices), forKey: radar.id)
            } else {
                legacy.append(radar)
            }
        }
        var points = Dictionary(grouping: legacy) {
            Key(source: $0.source, name: $0.name, validFrom: $0.validFrom)
        }
        points = points.filter { $0.value.count > 1 }
        for var rest in points.values {
            while let first = rest.first {
                rest.removeFirst()
                var street = [first]
                var next = 0
                while next < street.count {
                    let from = street[next].start
                    street += rest.filter { Geo.distance(from, $0.start) <= Thresholds.announcedStreetLinkM }
                    rest.removeAll { Geo.distance(from, $0.start) <= Thresholds.announcedStreetLinkM }
                    next += 1
                }
                guard street.count > 1 else { continue }
                let centre = Coordinate(
                    latitude: street.map(\.start.latitude).reduce(0, +) / Double(street.count),
                    longitude: street.map(\.start.longitude).reduce(0, +) / Double(street.count)
                )
                let middle = street.min { Geo.distance($0.start, centre) < Geo.distance($1.start, centre) }!
                for radar in street { result.updateValue(nil, forKey: radar.id) }
                result.updateValue([inOrder(street.map(\.start), centre: centre)], forKey: middle.id)
            }
        }
        return result
    }

    /// The points of a street from one end to the other: the farthest from the middle first, then always the nearest left.
    private static func inOrder(_ points: [Coordinate], centre: Coordinate) -> [Coordinate] {
        var rest = points
        var line: [Coordinate] = []
        var at = rest.indices.max { Geo.distance(rest[$0], centre) < Geo.distance(rest[$1], centre) }
        while let index = at {
            let point = rest.remove(at: index)
            line.append(point)
            at = rest.indices.min { Geo.distance(rest[$0], point) < Geo.distance(rest[$1], point) }
        }
        return line
    }

    /// Drawn at all: a radar that can warn on `day`, or an unconfirmed report (grey). An announced mobile radar whose
    /// days are over, or an inactive one, would only be a stale marker.
    static func isShown(_ radar: Radar, on day: Date) -> Bool {
        radar.isAlertable(on: day) || radar.kind == .reported
    }

    /// Radars inside a box of `radius` around `centre` (a box, not a circle: cheaper, and the screen is a box). A point
    /// is kept when it is inside the box. A stretch with a snapped road line from `roads.json` is kept when an end is
    /// inside or when its road passes within the box's half-diagonal of the centre: a corridor is often longer than the
    /// box, and a car in its middle must see it. Without a snapped road line, no straight crow-flies chord is drawn:
    /// only the marker at `start` is shown when inside the box.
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
        let shown = store.all.filter { isShown($0, on: day) }
        let streets = announcedStreets(shown)
        return shown.compactMap { radar in
            if let street = streets[radar.id] {
                guard let parts = street, parts.contains(where: { $0.contains(where: inBox) || crosses($0) }) else { return nil }
                return Item(radar: radar, lines: parts)
            }
            guard let end = radar.end else {
                return inBox(radar.start) ? Item(radar: radar, lines: []) : nil
            }
            guard let road = roadLine(radar.id).flatMap({ $0.count >= 2 ? $0 : nil }) else {
                return inBox(radar.start) ? Item(radar: radar, lines: []) : nil
            }
            guard inBox(radar.start) || inBox(end) || crosses(road) else {
                return nil
            }
            return Item(radar: radar, lines: [road])
        }
    }
}

/// Something stops the warnings: a small pill floating on the map, away from the bars; tapping it opens Estado.
struct ProblemPill: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if MapRules.showsProblem(overall: model.overall, warningsOff: model.warningsOff != nil) {
            Button {
                model.selectedTab = .estado
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    Group {
                        if let off = model.warningsOff {
                            Text(off.detail)
                        } else {
                            Text("Hay un problema: toca para verlo")
                        }
                    }
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                .shadow(color: .black.opacity(0.2), radius: 4, y: 1)
            }
            .buttonStyle(.plain)
            .padding(.top, 12)
            // Clear of the button and the compass on the right.
            .padding(.horizontal, 64)
        }
    }
}

/// The card under the map: the radar, under a line about the drive only when there is one or no warning will come.
struct DriveCard: View {
    let status: MapRules.Status
    let radar: Radar?
    let metres: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let header = status.header {
                Label {
                    Text(header.label)
                } icon: {
                    Image(systemName: header.symbol).foregroundStyle(header.color)
                }
                .font(.subheadline.weight(.semibold))
            }
            if let radar, let metres {
                NearestRow(radar: radar, metres: metres)
            } else if let note = status.emptyNote {
                Text(note).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

extension MapRules.Status {
    struct Header: Equatable {
        let label: LocalizedStringKey
        let symbol: String
        let color: Color
    }

    /// Nil while parked, and while the app finds out by itself whether the car moves: nothing the user has to read.
    var header: Header? {
        switch self {
        case .off: Header(label: "Sin avisos ahora", symbol: "bell.slash.fill", color: .red)
        case .idle, .probing: nil
        case .driving: Header(label: "En viaje · avisos activos", symbol: "car.fill", color: .green)
        case .paused: Header(label: "Viaje en pausa", symbol: "pause.circle.fill", color: .orange)
        }
    }

    /// What the card says with no radar to show; nil when its header is enough.
    var emptyNote: LocalizedStringKey? {
        switch self {
        case .idle, .probing: "Sin radares cerca"
        case .driving: "Sin radares por delante"
        case .off, .paused: nil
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
