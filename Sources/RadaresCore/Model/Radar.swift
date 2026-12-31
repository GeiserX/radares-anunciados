// Lane: frozen (orchestrator)
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// The feed's `kind` property, verbatim. `reported` is an unconfirmed OSM note: map only, never warned.
public enum Kind: String, Codable, Sendable, Hashable, CaseIterable {
    case fixed
    case section
    case stretch
    case mobileAnnounced = "mobile_announced"
    /// A place where a mobile radar is set up often, derived from published fines (Barcelona, Madrid); no dates.
    case mobileRecurring = "mobile_recurring"
    case trailer
    case reported
}

/// What the app does with a radar, derived by the decoder (design 2.1):
/// `stretch` from `dgt_invive` is a mobile corridor, any other `stretch` an average-speed section, everything else a point.
public enum Role: String, Codable, Sendable, Hashable {
    case point
    case mobileCorridor
    case averageSpeedSection
}

/// How far the feed trusts a radar's travel bearing (`direction_confidence`, design 2.4). `high` means two
/// independent signals agree (the publisher's km direction and the one-way carriageway the radar sits on): only
/// then may the opposite flow be hidden. `low` demotes the opposite flow to a silent notification, as an OSM bearing does.
public enum DirectionConfidence: String, Codable, Sendable, Hashable {
    case high
    case low
}

/// One alertable thing from the feed, normalised. Value type, Codable so route vectors and the pass ledger can carry it.
public struct Radar: Sendable, Codable, Identifiable, Hashable {
    /// `feature.id`, unique and stable per source.
    public let id: String
    public let kind: Kind
    public let role: Role
    /// The Point, or the first vertex of the LineString.
    public let start: Coordinate
    /// The last vertex of a LineString; nil for a point.
    public let end: Coordinate?
    /// Sum of the segment lengths of the LineString; nil for a point.
    public let chordMetres: Double?
    /// `|km_to - km_from| * 1000` when both are present.
    public let roadMetres: Double?
    public let name: String
    public let road: String?
    public let kmFrom: Double?
    public let kmTo: Double?
    /// Speed limit in km/h; nil when the feed has none (most entries today).
    public let maxspeed: Int?
    /// Degrees 0..<360, heading of the monitored traffic: the feed's travel bearing, else the OSM `direction`; nil when
    /// unknown. Demotes the opposite flow; hides it only with `directionConfidence == .high`.
    public let bearing: Double?
    /// `direction == "both"`.
    public let bidirectional: Bool
    /// Set when `bearing` came from the feed's `bearing` with `direction_semantics` "travel"; nil for an OSM bearing
    /// or no bearing. Optional, so a ledger or snapshot written by 0.1.3 (no such key) still decodes.
    public let directionConfidence: DirectionConfidence?
    /// A place name such as "ZARAGOZA": spoken and shown, never used to gate.
    public let directionText: String?
    /// `mobile_announced` only: the calendar day range (Europe/Madrid) the announcement covers.
    public let validFrom: Date?
    public let validTo: Date?
    public let active: Bool
    public let source: String
    public let attribution: String
    public let url: URL?
    public let province: String?
    /// Stable ID shared by all circles of one announced street, when published by the feed.
    public let street: String?
    /// Decoded road polylines for an announced street; empty when the feed supplies none.
    public let streetLines: [Polyline]

    public init(
        id: String,
        kind: Kind,
        role: Role,
        start: Coordinate,
        end: Coordinate? = nil,
        chordMetres: Double? = nil,
        roadMetres: Double? = nil,
        name: String,
        road: String? = nil,
        kmFrom: Double? = nil,
        kmTo: Double? = nil,
        maxspeed: Int? = nil,
        bearing: Double? = nil,
        bidirectional: Bool = false,
        directionConfidence: DirectionConfidence? = nil,
        directionText: String? = nil,
        validFrom: Date? = nil,
        validTo: Date? = nil,
        active: Bool = true,
        source: String,
        attribution: String,
        url: URL? = nil,
        province: String? = nil,
        street: String? = nil,
        streetLines: [Polyline] = []
    ) {
        self.id = id
        self.kind = kind
        self.role = role
        self.start = start
        self.end = end
        self.chordMetres = chordMetres
        self.roadMetres = roadMetres
        self.name = name
        self.road = road
        self.kmFrom = kmFrom
        self.kmTo = kmTo
        self.maxspeed = maxspeed
        self.bearing = bearing
        self.bidirectional = bidirectional
        self.directionConfidence = directionConfidence
        self.directionText = directionText
        self.validFrom = validFrom
        self.validTo = validTo
        self.active = active
        self.source = source
        self.attribution = attribution
        self.url = url
        self.province = province
        self.street = street
        self.streetLines = streetLines
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, role, start, end, chordMetres, roadMetres, name, road, kmFrom, kmTo, maxspeed
        case bearing, bidirectional, directionConfidence, directionText, validFrom, validTo, active
        case source, attribution, url, province, street, streetLines
    }

    /// `street` and `streetLines` default to nil / empty when absent, so snapshots and ledgers written before they
    /// existed still decode.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(Kind.self, forKey: .kind)
        role = try c.decode(Role.self, forKey: .role)
        start = try c.decode(Coordinate.self, forKey: .start)
        end = try c.decodeIfPresent(Coordinate.self, forKey: .end)
        chordMetres = try c.decodeIfPresent(Double.self, forKey: .chordMetres)
        roadMetres = try c.decodeIfPresent(Double.self, forKey: .roadMetres)
        name = try c.decode(String.self, forKey: .name)
        road = try c.decodeIfPresent(String.self, forKey: .road)
        kmFrom = try c.decodeIfPresent(Double.self, forKey: .kmFrom)
        kmTo = try c.decodeIfPresent(Double.self, forKey: .kmTo)
        maxspeed = try c.decodeIfPresent(Int.self, forKey: .maxspeed)
        bearing = try c.decodeIfPresent(Double.self, forKey: .bearing)
        bidirectional = try c.decode(Bool.self, forKey: .bidirectional)
        directionConfidence = try c.decodeIfPresent(DirectionConfidence.self, forKey: .directionConfidence)
        directionText = try c.decodeIfPresent(String.self, forKey: .directionText)
        validFrom = try c.decodeIfPresent(Date.self, forKey: .validFrom)
        validTo = try c.decodeIfPresent(Date.self, forKey: .validTo)
        active = try c.decode(Bool.self, forKey: .active)
        source = try c.decode(String.self, forKey: .source)
        attribution = try c.decode(String.self, forKey: .attribution)
        url = try c.decodeIfPresent(URL.self, forKey: .url)
        province = try c.decodeIfPresent(String.self, forKey: .province)
        street = try c.decodeIfPresent(String.self, forKey: .street)
        streetLines = try c.decodeIfPresent([Polyline].self, forKey: .streetLines) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(role, forKey: .role)
        try c.encode(start, forKey: .start)
        try c.encodeIfPresent(end, forKey: .end)
        try c.encodeIfPresent(chordMetres, forKey: .chordMetres)
        try c.encodeIfPresent(roadMetres, forKey: .roadMetres)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(road, forKey: .road)
        try c.encodeIfPresent(kmFrom, forKey: .kmFrom)
        try c.encodeIfPresent(kmTo, forKey: .kmTo)
        try c.encodeIfPresent(maxspeed, forKey: .maxspeed)
        try c.encodeIfPresent(bearing, forKey: .bearing)
        try c.encode(bidirectional, forKey: .bidirectional)
        try c.encodeIfPresent(directionConfidence, forKey: .directionConfidence)
        try c.encodeIfPresent(directionText, forKey: .directionText)
        try c.encodeIfPresent(validFrom, forKey: .validFrom)
        try c.encodeIfPresent(validTo, forKey: .validTo)
        try c.encode(active, forKey: .active)
        try c.encode(source, forKey: .source)
        try c.encode(attribution, forKey: .attribution)
        try c.encodeIfPresent(url, forKey: .url)
        try c.encodeIfPresent(province, forKey: .province)
        try c.encodeIfPresent(street, forKey: .street)
        if !streetLines.isEmpty {
            try c.encode(streetLines, forKey: .streetLines)
        }
    }

    /// The key of a pass and of its notification: an announced street with road polylines is one thing to warn about,
    /// whichever of its circles stands for it; anything else is itself. The same key on Android.
    public var passId: String {
        if !streetLines.isEmpty, let street { return "street:\(street)" }
        return id
    }

    /// True for lines (stretches); the two gates are `start` and `end`.
    public var isLine: Bool { end != nil }

    /// Length used for speech and the remaining estimate: the road length when the feed has km markers, else the chord.
    public var lengthMetres: Double? { roadMetres ?? chordMetres }
}
