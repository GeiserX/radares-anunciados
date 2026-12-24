// Lane: core
// SPDX-License-Identifier: GPL-3.0-or-later
//
// feed.meta.json (design 5.3). Feed age comes from here, never from file dates.

import Foundation

public struct FeedMeta: Sendable, Codable, Hashable {
    public var etag: String?
    public var lastModified: String?
    /// When a 200 body was last stored.
    public var fetchedAt: Date?
    /// When the server last answered that this body is the current one (200 or 304). A failed attempt never moves it.
    /// Written by `confirm(at:)` only, together with the marker that says so.
    public private(set) var checkedAt: Date?
    /// Set with every `checkedAt` a 200 or a 304 wrote. Versions up to 0.1.6 also moved `checkedAt` on a failed attempt,
    /// so a stored value without this marker confirms nothing.
    public private(set) var confirmationVersion: Int?
    public var featureCount: Int
    public var countsByKind: [Kind: Int]
    public var lastError: String?
    public var consecutiveFailures: Int
    /// The road sidecar (roads.json, design 5.1): its own ETag and dates. All optional, so an older meta decodes.
    public var roadsEtag: String?
    /// When a validated roads.json body was last stored.
    public var roadsFetchedAt: Date?
    /// When the server was last asked for roads.json (200 or 304).
    public var roadsCheckedAt: Date?
    public var roadsLastError: String?

    public init(
        etag: String? = nil,
        lastModified: String? = nil,
        fetchedAt: Date? = nil,
        featureCount: Int = 0,
        countsByKind: [Kind: Int] = [:],
        lastError: String? = nil,
        consecutiveFailures: Int = 0
    ) {
        self.etag = etag
        self.lastModified = lastModified
        self.fetchedAt = fetchedAt
        self.featureCount = featureCount
        self.countsByKind = countsByKind
        self.lastError = lastError
        self.consecutiveFailures = consecutiveFailures
    }

    static let currentConfirmationVersion = 1

    /// The server answered that the stored body is the current one (200 or 304).
    public mutating func confirm(at date: Date) {
        checkedAt = date
        confirmationVersion = Self.currentConfirmationVersion
    }

    /// When the stored radars were last known to be the published ones: stored then, or confirmed by a 304 later. Nil
    /// without a stored body, whatever was asked.
    public var currentAsOf: Date? {
        guard let fetchedAt else { return nil }
        guard confirmationVersion != nil, let checkedAt else { return fetchedAt }
        return max(fetchedAt, checkedAt)
    }
}
