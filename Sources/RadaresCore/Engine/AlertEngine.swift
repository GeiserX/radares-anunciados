// Lane: core
// SPDX-License-Identifier: GPL-3.0-or-later
//
// ingest(_:) -> [AlertEvent]: candidates, course, warn distance, approach, pass state, stretches, pacing (design 2).
// Pure given the store: no I/O. The fix timestamps are the clock while driving (so a route vector replays
// hours in milliseconds); `now` is only read where no fix is involved (endDrive, the passed card's 4 s).
// Owned by the location lane's drive loop, which persists `ledger` on warn, passed, stretch entry and exit and drive
// end; the ledger carries the stretch the car is inside, so an engine rebuilt after a relaunch resumes it.

import Foundation

public final class AlertEngine {
    private var store: RadarStore
    /// The road sidecar (design 5.5); nil, or a radar without an entry, runs the straight-line rules unchanged.
    private var roads: RoadGeometry?
    private let now: @Sendable () -> Date
    private let locale: Locale

    private var passes: PassTracker
    private var stretches: StretchTracker
    private var previousFix: Fix?
    /// The fixes of the baseline window (`courseWindow`), oldest first: the baseline of a derived course.
    private var recentFixes: [Fix] = []
    /// Derives the speed of a fix the platform gave none for.
    private var speedEstimator = SpeedEstimator()
    /// Last valid speeds, oldest first, at most Thresholds.speedMedianFixes.
    private var speeds: [Double] = []
    /// Distances to each point candidate on earlier fixes since it entered the band (first kept, tail bounded).
    private var histories: [String: [Double]] = [:]
    /// Fired points not yet passed: the minimum seen and the run of increases after it.
    private var passing: [String: PassWatch] = [:]
    /// Fired announced streets with `streetLines`: consecutive fixes outside the lateral tolerance of every street part.
    private var streetOffRuns: [String: Int] = [:]
    /// Per point with approaches: the last matched fix along its road; dropped on a fix that does not match.
    private var roadHistories: [String: RoadHistory] = [:]
    /// Per point with approaches: consecutive accurate fixes farther than Thresholds.roadOffLateralM from all of them.
    private var offRoadRuns: [String: Int] = [:]
    /// Per point with approaches that matched its road since it entered the band: fixes since that last match. While
    /// under Thresholds.roadOffFixes, an unmatched fix is a GPS excursion, not a car on another road, so the
    /// straight-line rule does not speak for it (a 30 m jump toward a hairpin's other leg).
    private var sinceRoadMatch: [String: Int] = [:]
    /// The ledger came from another process, whose feed may not have had the street polylines of this one: its keys are
    /// checked on the first fix (`moveToStreets`).
    private var ledgerChecked = false
    private var lastSpokenAt: Date?
    private var lastPassed: (radar: Radar, at: Date)?
    private var current: DriveSnapshot

    /// Why the last stretch was left, for the log row the location lane writes.
    public private(set) var lastStretchExitReason: StretchExitReason?

    /// How a point fires on this fix: as today, held silent (off its road), hidden (opposite flow, high
    /// confidence), or the one upgrade of a held or paced fire.
    private enum Fire {
        case normal
        case held
        case hidden
        case upgrade
    }

    private struct PassWatch {
        var minDistance: Double
        var lastDistance: Double
        var increases = 0
        var opposite: Bool
    }

    public init(store: RadarStore, roads: RoadGeometry? = nil, ledger: PassLedger, now: @escaping @Sendable () -> Date = Date.init, locale: Locale = .autoupdatingCurrent) {
        self.store = store
        self.roads = roads
        self.now = now
        self.locale = locale
        passes = PassTracker(ledger: ledger)
        // The stretch the previous process was inside, while its pass is still open (design 2.5, relaunch).
        let resumed = ledger.stretch.flatMap { state in ledger.entry(for: state.radar.id)?.passedAt == nil ? state : nil }
        stretches = StretchTracker(resuming: resumed)
        current = .empty(at: now(), locale: locale)
        if let state = stretches.inside {
            // The card is the stretch's from the start, not "Sin radares cerca" until the first fix after the relaunch.
            current.stretch = state
            current.next = state.radar
            current.distanceMetres = state.remainingMetres
            current.content = stretchContent(median: nil, at: now())
        }
    }

    /// The pass ledger plus the stretch the car is inside: what the owner persists.
    public var ledger: PassLedger {
        var l = passes.ledger
        l.stretch = stretches.inside
        return l
    }

    public var snapshot: DriveSnapshot {
        var s = current
        if s.content.phase == .passed, let passed = lastPassed, now().timeIntervalSince(passed.at) >= Thresholds.passedCardSeconds {
            s.content = stretches.inside != nil ? stretchContent(median: s.speedMps, at: now()) : .watching(at: now(), locale: locale)
        }
        return s
    }

    /// A fresh feed or sidecar mid-drive: the radars change, what already fired, the stretch the car is inside and the
    /// approach histories stay, so nothing is said twice. A fired radar the new feed no longer has is
    /// closed here, because no later fix can see it pass: its `.passed` event is returned, with no sentence and no
    /// "Radar superado" card, so the surfaces take its notification down. So is one the new feed made part of an
    /// announced street (`moveToStreets`), and a street the new feed has only the circles of (`moveToCircles`).
    public func replace(store: RadarStore, roads: RoadGeometry?) -> [AlertEvent] {
        let old = self.store
        self.store = store
        self.roads = roads
        // A match remembers which polyline it was on; a new sidecar may order them differently.
        roadHistories = [:]
        let t = recentFixes.last?.timestamp ?? now()
        var events = moveToStreets(from: recentFixes.last, now: t)
        for id in passes.firedIds where store.radar(forPassKey: id, on: t) == nil && stretches.inside?.radar.id != id {
            passes.markPassed(id, now: t)
            passing.removeValue(forKey: id)
            streetOffRuns.removeValue(forKey: id)
            // A hidden fire posted nothing, as in a pass.
            guard !passes.isHidden(id), let radar = old.radar(forPassKey: id, on: t) else { continue }
            events.append(AlertEvent(kind: .passed, radar: radar, content: .watching(at: t, locale: locale)))
        }
        moveToCircles(from: old, now: t)
        return events
    }

    /// The reverse of `moveToStreets`: a refresh kept circles of a warned street but not its polylines, so they go by
    /// their own ids again. The street's cooldown moves to them, closed, so they do not repeat its warning.
    private func moveToCircles(from old: RadarStore, now t: Date) {
        for entry in passes.ledger.entries {
            let circles = old.all.filter { $0.id != entry.id && $0.passId == entry.id && store.radar(id: $0.id)?.streetLines.isEmpty == true }
            guard !circles.isEmpty else { continue }
            passes.split(entry.id, to: circles.map(\.id), keepingKey: store.radar(forPassKey: entry.id, on: t) != nil, now: t)
        }
    }

    /// Radars warned about one by one that are circles of an announced street now, because the feed has its polylines:
    /// their passes move to the street, so it does not warn again. Each open one is closed with a silent `.passed` under
    /// its own id, which is the one its notification was posted with. The street's pass stays open only with the car on
    /// the street: from a road that only leads there it would count as left, with a false "Radar superado".
    private func moveToStreets(from fix: Fix?, now t: Date) -> [AlertEvent] {
        ledgerChecked = true
        var events: [AlertEvent] = []
        for entry in passes.ledger.entries {
            guard let radar = store.radar(id: entry.id), radar.passId != entry.id else { continue }
            let onStreet = fix.map {
                RoadApproach.minLateral(radar.streetLines, at: $0.coordinate) <= RoadApproach.lateralLimit(accuracy: $0.horizontalAccuracy)
            } ?? false
            passes.move(entry.id, to: radar.passId, closed: !onStreet, now: t)
            passing.removeValue(forKey: entry.id)
            guard entry.passedAt == nil, entry.hidden != true else { continue }
            events.append(AlertEvent(kind: .passed, radar: radar.with(streetLines: []), content: .watching(at: t, locale: locale)))
        }
        return events
    }

    // MARK: Ingest

    public func ingest(_ fix: Fix) -> [AlertEvent] {
        let t = fix.timestamp
        var events = ledgerChecked ? [] : moveToStreets(from: fix, now: t)

        let window = Self.courseWindow(interval: previousFix.map { t.timeIntervalSince($0.timestamp) })
        recentFixes.removeAll { t.timeIntervalSince($0.timestamp) > window }
        let course = courseInUse(fix)
        recentFixes.append(fix)
        previousFix = fix

        if let s = speedEstimator.speed(for: fix) {
            speeds.append(s)
            if speeds.count > Thresholds.speedMedianFixes { speeds.removeFirst(speeds.count - Thresholds.speedMedianFixes) }
        }
        let median = WarnPolicy.medianSpeed(speeds)
        let warn = WarnPolicy.warnDistance(speed: median ?? 0)

        var candidates = store.candidates(near: fix.coordinate, within: warn + Thresholds.candidateBandM, on: t)
        // A stretch whose road bows away from its chord is a candidate near its road too (design 2.5).
        if let roads {
            let have = Set(candidates.map(\.id))
            for id in roads.lineCandidates(near: fix.coordinate, within: warn + Thresholds.candidateBandM) where !have.contains(id) {
                if let radar = store.radar(id: id), radar.isLine, radar.isAlertable(on: t) { candidates.append(radar) }
            }
        }

        // The 2 km half of the cooldown: how far the car has been from every fired radar.
        for entry in passes.ledger.entries where entry.farthestMetres < Thresholds.cooldownM {
            if let radar = store.radar(forPassKey: entry.id, on: t) {
                let d = !radar.streetLines.isEmpty
                    ? RadarStore.distance(from: fix.coordinate, to: radar)
                    : RadarStore.gateDistance(from: fix.coordinate, to: radar)
                passes.observe(entry.id, distance: d)
            }
        }

        // Stretches first: an entry is one event, an exit another, never both on one fix.
        // A section shown for the opposite flow may still be entered on the way back (`fullOnly`).
        let shownOpposite = Set(candidates.filter { $0.isLine && !passes.canFire($0.id, now: t) && passes.firedOpposite($0.id) }.map(\.id))
        let lines = candidates.filter { $0.isLine && (passes.canFire($0.id, now: t) || shownOpposite.contains($0.id)) }
        if let change = stretches.ingest(fix, courseDegrees: course, warnDistance: warn, speedMps: median, candidates: lines, fullOnly: shownOpposite, roads: roads, now: t) {
            switch change {
            case .entered(let radar, _, let approach, let level, let remaining):
                if level == .full {
                    // A stretch entry is spoken whatever the pacing clock says: it is the one sentence of a corridor
                    // that can run for 30 km, and the synthesizer queues it behind a point's sentence (design 2.6).
                    passes.fire(radar.id, level: .full, now: t)
                    lastSpokenAt = t
                    let content = stretchContent(median: median, at: t)
                    let draft = AlertEvent(kind: .stretchEntered, radar: radar, distance: approach.distanceMetres, late: approach.late, crossTrackMetres: approach.crossTrackMetres, phrase: nil, content: content)
                    let phrase = remaining.map { Phrasing.makeJoined(draft, remainingMetres: $0, locale: locale) } ?? Phrasing.make(draft, locale: locale)
                    events.append(withPhrase(draft, phrase: phrase))
                } else {
                    passes.fire(radar.id, level: .visual, opposite: true, now: t)
                    passing[radar.id] = PassWatch(minDistance: approach.distanceMetres, lastDistance: approach.distanceMetres, opposite: true)
                    let content = radarContent(radar, phase: .alert, distance: approach.distanceMetres, median: median, opposite: true, at: t)
                    events.append(AlertEvent(kind: .warn(.visual), radar: radar, distance: approach.distanceMetres, late: approach.late, crossTrackMetres: approach.crossTrackMetres, phrase: nil, content: content))
                }
            case .exited(let radar, let reason):
                passes.markPassed(radar.id, now: t)
                lastStretchExitReason = reason
                let draft = AlertEvent(kind: .stretchExited(reason), radar: radar, distance: nil, late: false, crossTrackMetres: nil, phrase: nil, content: .watching(at: t, locale: locale))
                events.append(withPhrase(draft, phrase: reason == .farGate ? Phrasing.make(draft, locale: locale) : nil))
            }
        }

        // Points (design 2.3): record the distance history, evaluate, arm or fire. A point with road approaches is
        // measured along its road while the fix matches one; otherwise by the straight-line rule, held silent when the
        // car is clearly off that road.
        var fires: [(Radar, Approach, Fire)] = []
        var seen = Set<String>()
        var seenStreetKeys = Set<String>()
        var roadMatches: [String: RoadMatch] = [:]
        for radar in candidates where !radar.isLine {
            if !radar.streetLines.isEmpty {
                let key = radar.passId
                guard seenStreetKeys.insert(key).inserted else { continue }
                let canonical = store.radar(forPassKey: key, on: t) ?? radar
                guard let course else { continue }
                if let match = RoadApproach.match(
                    canonical.streetLines,
                    at: fix.coordinate,
                    course: course,
                    accuracy: fix.horizontalAccuracy,
                    forward: true,
                    backward: true
                ) {
                    // The car is on the announced street already: no radar at a known distance ahead, only the
                    // distance to the road, which orders the fires and is never spoken.
                    let approach = Approach(
                        ahead: true,
                        closing: true,
                        inRange: true,
                        directionMatch: true,
                        late: false,
                        distanceMetres: match.projection.lateralMetres,
                        crossTrackMetres: match.projection.lateralMetres
                    )
                    if passes.canFire(key, now: t) {
                        fires.append((canonical, approach, .normal))
                    } else if passes.canUpgradePaced(key) {
                        fires.append((canonical, approach, .upgrade))
                    }
                }
                continue
            }
            seen.insert(radar.id)
            let previous = histories[radar.id] ?? []
            let distance = Geo.distance(fix.coordinate, radar.start)
            var h = previous
            h.append(distance)
            if h.count > 8 { h.remove(at: 1) }
            histories[radar.id] = h

            let approaches = roads?.approaches(for: radar.id)
            if let approaches {
                let off = RoadApproach.minLateral(approaches, at: fix.coordinate) > Thresholds.roadOffLateralM
                    && fix.horizontalAccuracy <= Thresholds.roadOffMaxAccuracyM
                offRoadRuns[radar.id] = off ? (offRoadRuns[radar.id] ?? 0) + 1 : 0
                let match = course.flatMap {
                    RoadApproach.evaluate(approaches: approaches, fix: fix, courseDegrees: $0, speedMps: median, previous: roadHistories[radar.id], warnDistance: warn)
                }
                roadHistories[radar.id] = match?.history
                if let match {
                    roadMatches[radar.id] = match
                    sinceRoadMatch[radar.id] = 0
                } else if let n = sinceRoadMatch[radar.id] {
                    sinceRoadMatch[radar.id] = n + 1
                }
            }

            guard let course else { continue }
            func straightLine() -> Approach {
                ApproachEvaluator.evaluate(gate: radar.start, bearing: radar.bearing, bidirectional: radar.bidirectional, fix: fix, courseDegrees: course, previousDistances: previous, warnDistance: warn)
            }
            /// Clearly off the radar's road, or matched to it a fix or two ago: the straight line does not speak now.
            var roadSaysWait: Bool {
                guard approaches != nil else { return false }
                return (offRoadRuns[radar.id] ?? 0) >= Thresholds.roadOffFixes || (sinceRoadMatch[radar.id].map { $0 < Thresholds.roadOffFixes } ?? false)
            }
            if passes.canFire(radar.id, now: t) {
                if let match = roadMatches[radar.id] {
                    let approach = match.approach
                    if approach.level != nil {
                        fires.append((radar, approach, .normal))
                    } else if approach.ahead {
                        passes.arm(radar.id)
                    } else {
                        passes.disarm(radar.id)
                    }
                    continue
                }
                let approach = straightLine()
                switch approach.level {
                case .full?:
                    let offRoad = approaches != nil && (offRoadRuns[radar.id] ?? 0) >= Thresholds.roadOffFixes
                    if offRoad {
                        fires.append((radar, approach, .held))
                    } else if approaches != nil, let n = sinceRoadMatch[radar.id], n < Thresholds.roadOffFixes {
                        // Matched to its road a fix or two ago: the road decides again on the next matched fix.
                        continue
                    } else {
                        fires.append((radar, approach, .normal))
                    }
                case .visual?:
                    fires.append((radar, approach, radar.directionConfidence == .high ? .hidden : .normal))
                case nil:
                    if approach.ahead { passes.arm(radar.id) } else { passes.disarm(radar.id) }
                }
            } else if passes.canUpgrade(radar.id), let match = roadMatches[radar.id], match.approach.level == .full {
                fires.append((radar, match.approach, .upgrade))
            } else if passes.firedOpposite(radar.id) || passes.canUpgradePaced(radar.id) {
                // Only a full approach counts here. Shown for the other flow before: this is the monitored one, a new
                // warning. Demoted by the pacing gap: the same warning, spoken once the gap is over.
                let approach: Approach
                if let match = roadMatches[radar.id] {
                    approach = match.approach
                } else if !roadSaysWait {
                    approach = straightLine()
                } else {
                    continue
                }
                if approach.level == .full { fires.append((radar, approach, passes.firedOpposite(radar.id) ? .normal : .upgrade)) }
            }
        }
        histories = histories.filter { seen.contains($0.key) }
        roadHistories = roadHistories.filter { seen.contains($0.key) }
        offRoadRuns = offRoadRuns.filter { seen.contains($0.key) }
        sinceRoadMatch = sinceRoadMatch.filter { seen.contains($0.key) }

        // Pacing and the combined sentence (design 2.6): one voice per fix and per 8 s; the rest are shown. Held and
        // hidden fires are never spoken; an upgrade the pacing would demote waits for a later fix.
        fires.sort { $0.1.distanceMetres < $1.1.distanceMetres }
        var spoken: (String, Approach)? = nil
        var second: Double? = nil
        var fired: [(Radar, Approach, Level, Fire)] = []
        for (radar, approach, kind) in fires {
            let key = radar.passId
            let isStreetLine = !radar.streetLines.isEmpty
            var level = kind == .held || kind == .hidden ? .visual : (approach.level ?? .visual)
            var paced = false, namedInTheSentence = false
            if level == .full {
                if !isStreetLine && approach.distanceMetres < Thresholds.noVoiceBelowM {
                    level = .visual
                } else if let last = lastSpokenAt, t.timeIntervalSince(last) < Thresholds.pacingSeconds {
                    level = .visual
                    paced = true
                } else if spoken != nil {
                    level = .visual
                    // "y otro a 600" names a distance ahead, which a street has not: it waits for its own sentence.
                    if second == nil && !isStreetLine {
                        second = approach.distanceMetres
                        namedInTheSentence = true
                    } else {
                        paced = true
                    }
                } else {
                    spoken = (key, approach)
                }
            }
            switch kind {
            case .upgrade:
                guard level == .full else {
                    if namedInTheSentence { passes.clearPaced(key) }
                    continue
                }
                passes.upgrade(key)
            case .held:
                passes.fire(key, level: .visual, held: true, now: t)
            case .hidden:
                passes.fire(key, level: .visual, hidden: true, opposite: true, now: t)
            case .normal:
                passes.fire(key, level: level, opposite: !approach.directionMatch, paced: paced, now: t)
            }
            if isStreetLine {
                streetOffRuns[key] = 0
            } else {
                passing[key] = PassWatch(minDistance: approach.distanceMetres, lastDistance: approach.distanceMetres, opposite: !approach.directionMatch)
            }
            fired.append((radar, approach, level, kind))
        }
        if spoken != nil { lastSpokenAt = t }
        for (radar, approach, level, kind) in fired {
            let key = radar.passId
            let opposite = !approach.directionMatch
            var content = radarContent(radar, phase: .alert, distance: approach.distanceMetres, median: median, opposite: opposite, at: t)
            content.held = kind == .held
            content.hidden = kind == .hidden
            let draft = AlertEvent(kind: .warn(level), radar: radar, distance: approach.distanceMetres, late: approach.late, crossTrackMetres: approach.crossTrackMetres, phrase: nil, content: content)
            let isSpoken = level == .full && spoken?.0 == key
            events.append(withPhrase(draft, phrase: isSpoken ? Phrasing.make(draft, locale: locale, alsoAt: second) : nil))
        }

        // Passed (design 2.3): three increases of at least closingMinM after the minimum, the distance at least
        // max(passedMinRiseM, accuracy) above it, or under 30 m. GPS wander while stopped before the radar is no pass.
        // While the fix matches the radar's road, only the along-road position decides: passed within passedBelowM of
        // the radar's end of the approach, never by a rising straight-line distance (a hairpin rises and falls).
        // For announced streets with `streetLines`, clear after Thresholds.passedFixes consecutive fixes outside the
        // lateral match tolerance of all street parts. An announcement that ends with the car still on its street (Madrid
        // midnight) closes with no card: nobody drove past a radar.
        // A hidden fire passes silently.
        let firedThisFix = Set(fired.map { $0.0.passId })
        for id in passes.firedIds {
            guard let radar = store.radar(forPassKey: id, on: t), !radar.isLine else { continue }
            if !radar.streetLines.isEmpty {
                guard radar.isAlertable(on: t) else {
                    passes.markPassed(id, now: t)
                    streetOffRuns.removeValue(forKey: id)
                    events.append(AlertEvent(kind: .passed, radar: radar, content: .watching(at: t, locale: locale)))
                    continue
                }
                if firedThisFix.contains(id) {
                    streetOffRuns[id] = 0
                    continue
                }
                let lateral = RoadApproach.minLateral(radar.streetLines, at: fix.coordinate)
                let limit = RoadApproach.lateralLimit(accuracy: fix.horizontalAccuracy)
                if lateral > limit {
                    let run = (streetOffRuns[id] ?? 0) + 1
                    streetOffRuns[id] = run
                    if run >= Thresholds.passedFixes {
                        passes.markPassed(id, now: t)
                        streetOffRuns.removeValue(forKey: id)
                        lastPassed = (radar, t)
                        let content = radarContent(radar, phase: .passed, distance: lateral, median: median, opposite: false, at: t)
                        events.append(AlertEvent(kind: .passed, radar: radar, distance: lateral, late: false, crossTrackMetres: nil, phrase: nil, content: content))
                    }
                } else {
                    streetOffRuns[id] = 0
                }
                continue
            }
            let distance = Geo.distance(fix.coordinate, radar.start)
            guard var watch = passing[id] else {
                passing[id] = PassWatch(minDistance: distance, lastDistance: distance, opposite: false)
                continue
            }
            if firedThisFix.contains(id) { continue }
            var passed = false
            if let match = roadMatches[id] {
                passed = match.alongMetres >= match.lengthMetres - Thresholds.passedBelowM
                if !passed {
                    // Restart the straight-line watch from here, for when the fix stops matching.
                    watch = PassWatch(minDistance: distance, lastDistance: distance, opposite: watch.opposite)
                    passing[id] = watch
                    continue
                }
            } else {
                passed = distance < Thresholds.passedBelowM
                if !passed {
                    if distance < watch.minDistance {
                        watch.minDistance = distance
                        watch.increases = 0
                    } else if distance - watch.lastDistance >= Thresholds.closingMinM {
                        watch.increases += 1
                        let rise = distance - watch.minDistance
                        passed = watch.increases >= Thresholds.passedFixes && rise >= max(Thresholds.passedMinRiseM, fix.horizontalAccuracy)
                    } else {
                        watch.increases = 0
                    }
                }
            }
            watch.lastDistance = distance
            passing[id] = watch
            if passed {
                let hidden = passes.isHidden(id)
                passes.markPassed(id, now: t)
                passing.removeValue(forKey: id)
                guard !hidden else { continue }
                lastPassed = (radar, t)
                let content = radarContent(radar, phase: .passed, distance: distance, median: median, opposite: false, at: t)
                events.append(AlertEvent(kind: .passed, radar: radar, distance: distance, late: false, crossTrackMetres: nil, phrase: nil, content: content))
            }
        }
        let firedNow = Set(passes.firedIds)
        passing = passing.filter { firedNow.contains($0.key) }
        streetOffRuns = streetOffRuns.filter { firedNow.contains($0.key) }

        current = buildSnapshot(fix: fix, course: course, median: median, candidates: candidates, roadMatches: roadMatches, at: t)
        return events
    }

    public func endDrive() -> [AlertEvent] {
        let t = now()
        var events: [AlertEvent] = []
        if case .exited(let radar, let reason)? = stretches.endDrive() {
            passes.markPassed(radar.id, now: t)
            lastStretchExitReason = reason
            events.append(AlertEvent(kind: .stretchExited(reason), radar: radar, distance: nil, late: false, crossTrackMetres: nil, phrase: nil, content: .watching(at: t, locale: locale)))
        }
        passes.prune(now: t)
        histories = [:]
        passing = [:]
        streetOffRuns = [:]
        roadHistories = [:]
        offRoadRuns = [:]
        sinceRoadMatch = [:]
        speeds = []
        speedEstimator = SpeedEstimator()
        previousFix = nil
        recentFixes = []
        lastSpokenAt = nil
        lastPassed = nil
        current = .empty(at: t, locale: locale)
        events.append(AlertEvent(kind: .driveEnded, radar: nil, distance: nil, late: false, crossTrackMetres: nil, phrase: nil, content: .watching(at: t, locale: locale)))
        return events
    }

    // MARK: Course (design 2.3)

    /// How far back the baseline of a derived course may be: courseFallbackWindowSeconds at one fix a second, and
    /// courseFallbackIntervals fix intervals when they come further apart, up to courseFallbackMaxWindowSeconds.
    static func courseWindow(interval: TimeInterval?) -> TimeInterval {
        let scaled = (interval ?? 0) * Thresholds.courseFallbackIntervals
        return max(Thresholds.courseFallbackWindowSeconds, min(Thresholds.courseFallbackMaxWindowSeconds, scaled))
    }

    /// The platform course at road speed; the platform course when the platform marked the speed invalid but the car
    /// moved at road speed since the previous fix; else the heading from the most recent fix of the baseline window at
    /// least courseFallbackMinM behind and courseMinSpeedMps away in time; else nothing (nothing fires, the card
    /// shows the nearest radar as "cerca").
    private func courseInUse(_ fix: Fix) -> Double? {
        if let c = fix.course, (fix.speed ?? 0) >= Thresholds.courseMinSpeedMps {
            return c
        }
        if let c = fix.course, fix.speed == nil, let prev = previousFix {
            let seconds = max(1, fix.timestamp.timeIntervalSince(prev.timestamp))
            if Geo.distance(prev.coordinate, fix.coordinate) >= Thresholds.courseMinSpeedMps * seconds {
                return c
            }
        }
        if let baseline = recentFixes.last(where: {
            let seconds = fix.timestamp.timeIntervalSince($0.timestamp)
            let floor = max(Thresholds.courseFallbackMinM, seconds > Thresholds.courseFallbackWindowSeconds ? Thresholds.courseMinSpeedMps * seconds : 0)
            return Geo.distance($0.coordinate, fix.coordinate) >= floor
        }) {
            return Geo.bearing(from: baseline.coordinate, to: fix.coordinate)
        }
        return nil
    }

    // MARK: Content

    private func withPhrase(_ e: AlertEvent, phrase: Phrase?) -> AlertEvent {
        AlertEvent(kind: e.kind, radar: e.radar, distance: e.distance, late: e.late, crossTrackMetres: e.crossTrackMetres, phrase: phrase, content: e.content)
    }

    static func symbol(for radar: Radar) -> String {
        switch radar.kind {
        case .fixed: "camera.fill"
        case .section: "ruler.fill"
        case .stretch: radar.role == .mobileCorridor ? "road.lanes" : "timer"
        case .mobileAnnounced: "camera.badge.clock.fill"
        case .mobileRecurring: "camera.badge.clock"
        case .trailer: "truck.box.fill"
        case .reported: "questionmark.circle"
        }
    }

    private func radarContent(_ radar: Radar, phase: DrivePhase, distance: Double?, median: Double?, opposite: Bool, at date: Date) -> DriveContent {
        let en = Phrasing.isEnglish(locale)
        var title = Phrasing.kindTitle(radar, locale: locale)
        if phase == .passed { title = en ? "Radar passed" : "Radar superado" }
        return DriveContent(
            phase: phase,
            kindSymbol: Self.symbol(for: radar),
            title: title,
            subtitle: Phrasing.subtitle(radar, locale: locale),
            distanceMetres: distance.map { Int($0.rounded()) },
            limit: radar.maxspeed,
            speedKmh: median.map { Int(($0 * 3.6).rounded()) },
            opposite: opposite,
            updatedAt: date
        )
    }

    /// The card inside a stretch: the remaining figure (the surfaces label it "aprox.") and, in a section, the average.
    private func stretchContent(median: Double?, at date: Date) -> DriveContent {
        guard let state = stretches.inside else { return .watching(at: date, locale: locale) }
        var c = radarContent(state.radar, phase: .insideStretch, distance: nil, median: median, opposite: false, at: date)
        c.stretchRemainingMetres = state.remainingMetres.map { Int($0.rounded()) }
        c.avgKmh = state.avgKmh.map { Int($0.rounded()) }
        return c
    }

    /// The card, in this order: a full-fired point not yet passed (inside a stretch too, so the milestones and
    /// "Radar superado" of a point in a corridor reach the driver), the 4 s passed card, an armed point ahead, the
    /// stretch the car is inside, the nearest candidate as "cerca", nothing.
    /// The card's distance to a point: along its road while this fix matches one of its approaches (the figure the
    /// voice used), else the straight line, as without a sidecar.
    private func cardDistance(to radar: Radar, from fix: Fix, roadMatches: [String: RoadMatch]) -> Double {
        if !radar.streetLines.isEmpty {
            return RoadApproach.minLateral(radar.streetLines, at: fix.coordinate)
        }
        if let m = roadMatches[radar.id] { return max(0, m.distanceMetres) }
        return Geo.distance(fix.coordinate, radar.start)
    }

    private func buildSnapshot(fix: Fix, course: Double?, median: Double?, candidates: [Radar], roadMatches: [String: RoadMatch], at t: Date) -> DriveSnapshot {
        var s = DriveSnapshot(content: .watching(at: t, locale: locale))
        s.speedMps = median
        s.courseDegrees = course
        s.lastFix = fix
        s.stretch = stretches.inside

        // A hidden fire changes nothing on the card.
        let visualIds = Set(passes.ledger.entries.filter { $0.passedAt == nil && $0.level == .visual && $0.hidden != true }.map(\.id))
        s.visualRows = visualIds.compactMap { id in
            guard let radar = store.radar(forPassKey: id, on: t) else { return nil }
            let d = radar.isLine ? RadarStore.gateDistance(from: fix.coordinate, to: radar) : cardDistance(to: radar, from: fix, roadMatches: roadMatches)
            return DriveSnapshot.VisualRow(radar: radar, distanceMetres: d, opposite: passing[id]?.opposite ?? false)
        }.sorted { $0.distanceMetres < $1.distanceMetres }

        // Points only: a line's entry stays "fired" until its exit, and the stretch card below shows it.
        let fullFired = passes.ledger.entries.filter { $0.passedAt == nil && $0.level == .full }.compactMap { store.radar(forPassKey: $0.id, on: t) }.filter { !$0.isLine }
        if let radar = fullFired.min(by: { cardDistance(to: $0, from: fix, roadMatches: roadMatches) < cardDistance(to: $1, from: fix, roadMatches: roadMatches) }) {
            let d = cardDistance(to: radar, from: fix, roadMatches: roadMatches)
            s.next = radar
            s.distanceMetres = d
            s.content = radarContent(radar, phase: .alert, distance: d, median: median, opposite: false, at: t)
            return s
        }
        if let passed = lastPassed, t.timeIntervalSince(passed.at) < Thresholds.passedCardSeconds {
            s.next = passed.radar
            s.content = radarContent(passed.radar, phase: .passed, distance: nil, median: median, opposite: false, at: t)
            return s
        }
        let armed = candidates.filter { !$0.isLine && passes.state(of: $0.passId, now: t) == .armed }
        // The card keeps the radar it already shows while that one stays armed: with several radars ahead at once
        // (a city), the nearest one flips every few fixes and the card would flicker.
        if let radar = armed.first(where: { $0.id == current.next?.id }) ?? armed.first {
            let d = cardDistance(to: radar, from: fix, roadMatches: roadMatches)
            s.next = radar
            s.distanceMetres = d
            s.content = radarContent(radar, phase: .approaching, distance: d, median: median, opposite: false, at: t)
            return s
        }
        if let state = stretches.inside {
            s.next = state.radar
            s.distanceMetres = state.remainingMetres
            s.content = stretchContent(median: median, at: t)
            return s
        }
        if let radar = candidates.first {
            let d = !radar.streetLines.isEmpty
                ? RadarStore.distance(from: fix.coordinate, to: radar)
                : RadarStore.gateDistance(from: fix.coordinate, to: radar)
            s.next = radar
            s.distanceMetres = d
            var c = radarContent(radar, phase: .watching, distance: d, median: median, opposite: false, at: t)
            c.subtitle = Phrasing.isEnglish(locale) ? "nearby" : "cerca"
            s.content = c
            return s
        }
        var c = DriveContent.watching(at: t, locale: locale)
        c.speedKmh = median.map { Int(($0 * 3.6).rounded()) }
        s.content = c
        return s
    }
}
