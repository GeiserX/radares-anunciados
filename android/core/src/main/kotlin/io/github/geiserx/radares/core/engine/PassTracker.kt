// SPDX-License-Identifier: GPL-3.0-or-later
// Port of Sources/RadaresCore/Engine/PassTracker.swift.
// Per radar id: idle -> armed -> fired(level) -> passed -> cooldown -> idle, with the 10 min AND 2 km rule (design 2.6).
// `armed` is transient (this process only); everything from `fired` on lives in the ledger, which the owner persists.

package io.github.geiserx.radares.core.engine

import io.github.geiserx.radares.core.Thresholds
import io.github.geiserx.radares.core.secondsSince
import java.time.Instant

class PassTracker(ledger: PassLedger) {
    sealed class State {
        data object Idle : State()
        data object Armed : State()
        data class Fired(val level: Level) : State()
        data object Passed : State()
        data object Cooldown : State()
    }

    var ledger: PassLedger = ledger
        private set
    private val armed = mutableSetOf<String>()

    /// A feed can group circles into a street or split it back into circles. A held, paced or opposite
    /// warning is still owed. An unflagged visual may have been named in another warning's sentence.
    internal fun move(entry: PassLedger.Entry, ids: List<String>, close: Boolean, now: Instant) {
        armed.remove(entry.id)
        ledger = ledger.remove(entry.id)
        if (entry.held || entry.hidden || entry.paced || entry.opposite || entry.cooldownOver(now)) return

        val passedAt = entry.passedAt ?: if (close) now else null
        for (id in ids) {
            // When several circles merge, prefer an open pass, then the newest cooldown.
            val known = ledger.entry(id)
            if (known != null && !known.cooldownOver(now)) {
                if (known.passedAt == null || (passedAt != null && known.firedAt >= entry.firedAt)) continue
            }
            ledger = ledger.upsert(entry.copy(id = id, passedAt = passedAt, notificationIds = emptyList()))
        }
    }

    internal fun notificationIds(id: String) = ledger.entry(id)?.notificationIds ?: listOf(id)

    fun state(id: String, now: Instant): State {
        val entry = ledger.entry(id)
        if (entry != null) {
            if (entry.cooldownOver(now)) return State.Idle
            val passedAt = entry.passedAt ?: return State.Fired(entry.level)
            return if (now.secondsSince(passedAt) < Thresholds.passedCardSeconds) State.Passed else State.Cooldown
        }
        return if (id in armed) State.Armed else State.Idle
    }

    /// True when the radar may fire now: idle or armed, never fired, passed or cooling down.
    fun canFire(id: String, now: Instant): Boolean = when (state(id, now)) {
        State.Idle, State.Armed -> true
        else -> false
    }

    fun arm(id: String) {
        armed.add(id)
    }

    fun disarm(id: String) {
        armed.remove(id)
    }

    /// True when the last fire was for the opposite flow: a full warning for the monitored flow may still fire, in this
    /// pass or on the return trip inside the cooldown.
    fun firedOpposite(id: String): Boolean = ledger.entry(id)?.opposite == true

    /// `opposite`: for the other flow. `paced`: `VISUAL` only because another sentence was just spoken.
    fun fire(id: String, level: Level, now: Instant, opposite: Boolean = false, paced: Boolean = false, held: Boolean = false, hidden: Boolean = false) {
        armed.remove(id)
        ledger = ledger.upsert(PassLedger.Entry(id = id, firedAt = now, level = level, opposite = opposite, paced = paced, held = held, hidden = hidden))
    }

    fun isHidden(id: String) = ledger.entry(id)?.hidden == true

    fun canUpgrade(id: String): Boolean {
        val entry = ledger.entry(id) ?: return false
        return entry.level == Level.VISUAL && entry.held && entry.passedAt == null
    }

    /// True when a fire demoted by the pacing gap may still be spoken: paced, not passed. False after the one upgrade.
    fun canUpgradePaced(id: String): Boolean {
        val entry = ledger.entry(id) ?: return false
        return entry.level == Level.VISUAL && entry.paced && entry.passedAt == null
    }

    /// The one upgrade of a held or paced fire. The fire time (and so the cooldown) is unchanged.
    fun upgrade(id: String) {
        val entry = ledger.entry(id) ?: return
        if (canUpgrade(id) || canUpgradePaced(id)) ledger = ledger.upsert(entry.copy(level = Level.FULL, paced = false, held = false))
    }

    /// Another radar's sentence named this one ("y otro a 600"): it was heard, so the pacing upgrade is spent.
    fun clearPaced(id: String) {
        val entry = ledger.entry(id) ?: return
        if (entry.paced) ledger = ledger.upsert(entry.copy(paced = false))
    }

    fun markPassed(id: String, now: Instant) {
        val entry = ledger.entry(id) ?: return
        if (entry.passedAt != null) return
        ledger = ledger.upsert(entry.copy(passedAt = now))
    }

    /// Records how far the car is from a fired radar, for the 2 km half of the cooldown.
    fun observe(id: String, distance: Double) {
        val entry = ledger.entry(id) ?: return
        if (!(entry.farthestMetres < Thresholds.cooldownM && distance > entry.farthestMetres)) return
        ledger = ledger.upsert(entry.copy(farthestMetres = distance))
    }

    /// Entries whose cooldown is over are dropped, old ones pruned. Called at drive end, never per fix.
    fun prune(now: Instant) {
        ledger = ledger.copy(entries = ledger.entries.filter { !it.cooldownOver(now) }).prune(now)
    }

    /// Ids fired and not yet passed, for the pass detection.
    val firedIds: List<String> get() = ledger.entries.filter { it.passedAt == null }.map { it.id }
}
