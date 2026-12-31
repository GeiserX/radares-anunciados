// Lane: core
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Per radar id: idle -> armed -> fired(level) -> passed -> cooldown -> idle, with the 10 min AND 2 km rule (design 2.6).
// `armed` is transient (this process only); everything from `fired` on lives in the ledger, which the owner persists.

import Foundation

public struct PassTracker: Sendable {
    public enum State: Sendable, Hashable {
        case idle
        case armed
        case fired(Level)
        case passed
        case cooldown
    }

    public private(set) var ledger: PassLedger
    private var armed: Set<String> = []

    public init(ledger: PassLedger) {
        self.ledger = ledger
    }

    public func state(of id: String, now: Date) -> State {
        if let entry = ledger.entry(for: id) {
            if entry.cooldownOver(now: now) { return .idle }
            guard let passedAt = entry.passedAt else { return .fired(entry.level) }
            return now.timeIntervalSince(passedAt) < Thresholds.passedCardSeconds ? .passed : .cooldown
        }
        return armed.contains(id) ? .armed : .idle
    }

    /// True when the radar may fire now: idle or armed, never fired, passed or cooling down.
    public func canFire(_ id: String, now: Date) -> Bool {
        switch state(of: id, now: now) {
        case .idle, .armed: true
        default: false
        }
    }

    /// True when the last fire was for the opposite flow: a full warning for the monitored flow may still fire, in this
    /// pass (the road turned out to run the other way) or on the return trip inside the cooldown.
    public func firedOpposite(_ id: String) -> Bool {
        ledger.entry(for: id)?.opposite == true
    }

    public mutating func arm(_ id: String) {
        armed.insert(id)
    }

    public mutating func disarm(_ id: String) {
        armed.remove(id)
    }

    /// `held`: a `.visual` fire for a car off the radar's road, upgradable once. `hidden`: the opposite flow of a
    /// high-confidence bearing, nothing shown. `opposite`: for the other flow, shown or hidden. `paced`: `.visual` only
    /// because another sentence was just spoken. All are written only when true, so the ledger stays 0.1.3's shape.
    public mutating func fire(
        _ id: String, level: Level, held: Bool = false, hidden: Bool = false, opposite: Bool = false, paced: Bool = false, now: Date
    ) {
        armed.remove(id)
        ledger.upsert(PassLedger.Entry(
            id: id, firedAt: now, level: level, held: held ? true : nil, hidden: hidden ? true : nil,
            opposite: opposite ? true : nil, paced: paced ? true : nil
        ))
    }

    /// True when a held `.visual` fire may still become `.full`: held, not passed. False after the one upgrade.
    public func canUpgrade(_ id: String) -> Bool {
        guard let entry = ledger.entry(for: id) else { return false }
        return entry.level == .visual && entry.held == true && entry.passedAt == nil
    }

    /// True when a fire demoted by the pacing gap may still be spoken: paced, not passed. False after the one upgrade.
    public func canUpgradePaced(_ id: String) -> Bool {
        guard let entry = ledger.entry(for: id) else { return false }
        return entry.level == .visual && entry.paced == true && entry.passedAt == nil
    }

    /// The one upgrade of a held or paced fire: `.full`, neither any more. The fire time (and so the cooldown) is unchanged.
    public mutating func upgrade(_ id: String) {
        guard var entry = ledger.entry(for: id), canUpgrade(id) || canUpgradePaced(id) else { return }
        entry.level = .full
        entry.held = nil
        entry.paced = nil
        ledger.upsert(entry)
    }

    /// Another radar's sentence named this one ("y otro a 600"): it was heard, so the pacing upgrade is spent.
    public mutating func clearPaced(_ id: String) {
        guard var entry = ledger.entry(for: id), entry.paced == true else { return }
        entry.paced = nil
        ledger.upsert(entry)
    }

    /// A radar that fired as `id` is part of an announced street now, whose passes go by `key`: its entry moves there, so
    /// the street does not repeat the warning. `closed` ends an open pass on the way. A fire the driver never heard and
    /// still had coming (held, paced, or for the opposite flow) is dropped instead: the street warns on its own.
    /// Of several circles of one street, the open pass stays, else the newest.
    public mutating func move(_ id: String, to key: String, closed: Bool, now: Date) {
        armed.remove(id)
        guard var entry = ledger.entry(for: id) else { return }
        ledger.remove(id: id)
        guard entry.held != true, entry.paced != true, entry.opposite != true, !entry.cooldownOver(now: now) else { return }
        entry.id = key
        if closed, entry.passedAt == nil { entry.passedAt = now }
        if let known = ledger.entry(for: key), !known.cooldownOver(now: now) {
            guard known.passedAt != nil, entry.passedAt == nil || entry.firedAt > known.firedAt else { return }
        }
        ledger.upsert(entry)
    }

    /// The reverse of `move`: circles of the street `key` go by their own ids again, each with a closed copy of its entry.
    /// As in `move`, a fire the driver never heard is not copied: a circle warns on its own. The street's entry goes
    /// unless the feed still has the street (`keepingKey`): nothing would measure how far the car is from it any more.
    public mutating func split(_ key: String, to ids: [String], keepingKey: Bool, now: Date) {
        guard var entry = ledger.entry(for: key) else { return }
        if !keepingKey { ledger.remove(id: key) }
        guard entry.held != true, entry.paced != true, entry.opposite != true, !entry.cooldownOver(now: now) else { return }
        entry.passedAt = entry.passedAt ?? now
        for id in ids where ledger.entry(for: id)?.cooldownOver(now: now) ?? true {
            armed.remove(id)
            entry.id = id
            ledger.upsert(entry)
        }
    }

    /// True when the radar fired hidden on this pass.
    public func isHidden(_ id: String) -> Bool {
        ledger.entry(for: id)?.hidden == true
    }

    public mutating func markPassed(_ id: String, now: Date) {
        guard var entry = ledger.entry(for: id), entry.passedAt == nil else { return }
        entry.passedAt = now
        ledger.upsert(entry)
    }

    /// Records how far the car is from a fired radar, for the 2 km half of the cooldown. Cheap: only entries still short of it.
    public mutating func observe(_ id: String, distance: Double) {
        guard var entry = ledger.entry(for: id), entry.farthestMetres < Thresholds.cooldownM, distance > entry.farthestMetres else { return }
        entry.farthestMetres = distance
        ledger.upsert(entry)
    }

    /// Entries whose cooldown is over are dropped, old ones pruned. Called at drive end, never per fix.
    public mutating func prune(now: Date) {
        ledger.entries.removeAll { $0.cooldownOver(now: now) }
        ledger.prune(now: now)
    }

    /// Ids fired and not yet passed, for the pass detection.
    public var firedIds: [String] {
        ledger.entries.filter { $0.passedAt == nil }.map(\.id)
    }
}
