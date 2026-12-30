// SPDX-License-Identifier: GPL-3.0-or-later
//
// The Fuentes tab shows one row per source: a source whose radars carry several attribution strings is still one
// row with the total count, each string once.

package io.github.geiserx.radares.ui

import io.github.geiserx.radares.core.feed.FeedDecoder
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Kind
import io.github.geiserx.radares.core.model.Radar
import io.github.geiserx.radares.core.model.Role
import org.junit.Assert.assertEquals
import org.junit.Test
import java.time.Instant
import java.time.LocalDate

class SourceRowsTest {
    private fun radar(id: Int, source: String, attribution: String) = Radar(
        id = "$source-$id", kind = Kind.FIXED, role = Role.POINT, start = Coordinate(41.0, -1.0),
        name = "r$id", source = source, attribution = attribution,
    )

    @Test
    fun oneRowPerSourceWithEachAttributionOnce() {
        val dgt = "Dirección General de Tráfico (CC BY 4.0)"
        val dgtRoad = "$dgt; carretera: © OpenStreetMap contributors (ODbL 1.0)"
        val osm = "© OpenStreetMap contributors (ODbL 1.0)"
        val radars = List(3) { radar(it, "dgt", dgtRoad) } + List(2) { radar(10 + it, "dgt", dgt) } +
            List(4) { radar(20 + it, "osm", osm) }

        val rows = sourceRows(radars, Instant.parse("2026-12-30T10:00:00Z"))

        assertEquals(listOf("dgt", "osm"), rows.map { it.source })
        assertEquals(5, rows[0].count)
        assertEquals(listOf(dgtRoad, dgt), rows[0].attributions)
        assertEquals(4, rows[1].count)
        assertEquals(listOf(osm), rows[1].attributions)
        assertEquals("radars that do not expire", listOf(null, null), rows.map { it.announced })
    }

    /** Midnight in Madrid of each day, as the decoder gives them. */
    private fun announced(id: Int, from: String, to: String) = radar(id, "murcia", "Murcia").copy(
        kind = Kind.MOBILE_ANNOUNCED,
        validFrom = LocalDate.parse(from).atStartOfDay(FeedDecoder.madrid).toInstant(),
        validTo = LocalDate.parse(to).atStartOfDay(FeedDecoder.madrid).toInstant(),
    )

    @Test
    fun anOpenEndedAnnouncementIsActiveAndNeverPastItsStartDate() {
        val radar = announced(1, "2026-12-14", "2026-12-20").copy(validTo = null)
        val row = sourceRows(listOf(radar), Instant.parse("2026-12-30T10:00:00Z")).single()
        assertEquals(Announced(active = 1, past = 0, lastDay = null), row.announced)
    }

    @Test
    fun announcedRadarsCountTheOnesThatWarnToday() {
        val radars = listOf(
            announced(1, "2026-12-14", "2026-12-20"), announced(2, "2026-12-21", "2026-12-27"),
            announced(3, "2026-12-21", "2026-12-27"), announced(4, "2026-12-27", "2026-12-29"),
        )
        fun on(at: String) = sourceRows(radars, Instant.parse(at)).single().also { assertEquals(4, it.count) }.announced
        val last = LocalDate.parse("2026-12-29")
        assertEquals(Announced(active = 0, past = 4, lastDay = last), on("2026-12-30T10:00:00Z"))
        assertEquals(Announced(active = 3, past = 1, lastDay = last), on("2026-12-27T10:00:00Z"))
        assertEquals("the 28th in Madrid, the 27th in UTC", Announced(active = 1, past = 3, lastDay = last), on("2026-12-27T23:30:00Z"))
        assertEquals("not started is not past", Announced(active = 0, past = 0, lastDay = last), on("2026-12-01T10:00:00Z"))
    }
}
