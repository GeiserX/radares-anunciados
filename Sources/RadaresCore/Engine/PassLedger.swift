// Lane: core
// SPDX-License-Identifier: GPL-3.0-or-later
//
// passes.json: what fired when and how far the car has been since, so a relaunch cannot repeat the voice (design 2.6),
// and the stretch the car is inside, so a relaunch mid-stretch still says "Fin de tramo" (design 2.5).

import Foundation

public struct PassLedger: Codable, Sendable, Hashable {
    public struct Entry: Codable, Sendable, Hashable {
        public var id: String
        public var firedAt: Date
        /// The level it fired at; a radar demoted to visual stays visual for the pass.
        public var level: Level
        /// Farthest the car has been from the radar since firing, metres.
        public var farthestMetres: Double
        public var passedAt: Date?
        /// A straight-line warning held silent because the car was off the radar's road (design 2.3): may be upgraded
        /// to `.full` once if the car joins the road. Optional, so a ledger written by 0.1.3 decodes; nil means false.
        public var held: Bool?
        /// Fired hidden: the opposite flow of a high-confidence bearing (design 2.4). Nothing was shown, and the pass is
        /// silent. Optional for the same reason.
        public var hidden: Bool?
        /// Fired for the opposite flow (hidden or shown): it never spends the pass of the monitored flow, so the return
        /// trip still gets its full warning. Optional for the same reason.
        public var opposite: Bool?
        /// Demoted to `.visual` only by the pacing gap, and not named in another radar's sentence: may be upgraded to
        /// `.full` once the gap is over. Optional for the same reason.
        public var paced: Bool?

        public init(
            id: String, firedAt: Date, level: Level = .full, farthestMetres: Double = 0, passedAt: Date? = nil,
            held: Bool? = nil, hidden: Bool? = nil, opposite: Bool? = nil, paced: Bool? = nil
        ) {
            self.id = id
            self.firedAt = firedAt
            self.level = level
            self.farthestMetres = farthestMetres
            self.passedAt = passedAt
            self.held = held
            self.hidden = hidden
            self.opposite = opposite
            self.paced = paced
        }

        /// Both cooldown conditions hold: the minutes have gone by and the car has been far enough away.
        public func cooldownOver(now: Date) -> Bool {
            now.timeIntervalSince(firedAt) >= Thresholds.cooldownMinutes * 60 && farthestMetres >= Thresholds.cooldownM
        }
    }

    public var entries: [Entry]
    /// The stretch the car was inside when the ledger was written; nil outside one. Written on entry, cleared on exit.
    public var stretch: DriveSnapshot.StretchState?

    public init(entries: [Entry] = [], stretch: DriveSnapshot.StretchState? = nil) {
        self.entries = entries
        self.stretch = stretch
    }

    public func entry(for id: String) -> Entry? {
        entries.first { $0.id == id }
    }

    public mutating func upsert(_ entry: Entry) {
        if let i = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[i] = entry
        } else {
            entries.append(entry)
        }
    }

    public mutating func remove(id: String) {
        entries.removeAll { $0.id == id }
    }

    /// Drops entries older than Thresholds.ledgerPruneHours and keeps at most Thresholds.ledgerMaxEntries (the newest).
    public mutating func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-Thresholds.ledgerPruneHours * 3600)
        entries.removeAll { $0.firedAt < cutoff }
        if entries.count > Thresholds.ledgerMaxEntries {
            entries.sort { $0.firedAt > $1.firedAt }
            entries.removeLast(entries.count - Thresholds.ledgerMaxEntries)
        }
    }
}
