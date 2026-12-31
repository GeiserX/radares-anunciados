// SPDX-License-Identifier: GPL-3.0-or-later
// The road sidecar: the polyline codec and the checks on roads.json. Same cases as RoadGeometryTests.swift.

package io.github.geiserx.radares.core

import io.github.geiserx.radares.core.geo.Geo
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.roads.Polyline
import io.github.geiserx.radares.core.roads.RoadsError
import io.github.geiserx.radares.core.roads.RoadsValidation
import io.github.geiserx.radares.core.roads.RoadsValidator
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertSame
import org.junit.jupiter.api.Test
import java.io.File

class RoadsTest {
    private val reference = "_p~iF~ps|U_ulLnnqC_mqNvxq`@"

    @Test
    fun theReferenceVectorDecodes() {
        assertEquals(listOf(Coordinate(38.5, -120.2), Coordinate(40.7, -120.95), Coordinate(43.252, -126.453)), Polyline.decode(reference))
    }

    @Test
    fun aMalformedPolylineIsRefused() {
        assertNull(Polyline.decode("_p~iF~ps|U_ulLnnqC_mqNvxq"), "cut inside a value")
        assertNull(Polyline.decode("_p~iF~ps|U_ulLnnqC_mqN"), "a latitude without its longitude")
        assertNull(Polyline.decode("_p~iF ~ps|U"), "a byte outside the alphabet")
        assertNull(Polyline.decode("~~~~~~~~~~"), "a value that never ends")
        assertNull(Polyline.decode("_p~iF~ps|U"), "one vertex is not a line")
        assertNull(Polyline.decode("_p~iF~ps|U??"), "twice the same vertex is not a line")
        assertNull(Polyline.decode(""))
        assertNotNull(Polyline.decode("_p~iF~ps|U_ulLnnqC"))
    }

    @Test
    fun theMidpointIsHalfwayByLengthNotByVertices() {
        val start = Coordinate(41.0, -1.0)
        // 300 m in three short pieces, then 700 m straight: half of 1,000 m is 200 m into the last one.
        val line = listOf(0.0, 100.0, 200.0, 300.0, 1000.0).map { Geo.destination(start, 0.0, it) }
        assertEquals(500.0, Geo.distance(start, Polyline.midpoint(line)), 1.0)
        assertEquals(50.0, Geo.distance(start, Polyline.midpoint(line.take(2))), 0.5)
    }

    private val good = "_p~iF~ps|U_ulLnnqC"

    private fun file(entries: Int, version: Int = 1, extra: String = ""): ByteArray =
        """{"version":$version,"precision":5,"attribution":"x","features":{$extra${
            (0 until entries).joinToString(",") { """"r$it":{"approaches":[{"polyline":"$good","bearing":0}]}""" }
        }}}""".toByteArray()

    private fun valid(data: ByteArray) = (RoadsValidator.validate(data) as RoadsValidation.Valid).roads
    private fun error(data: ByteArray) = (RoadsValidator.validate(data) as RoadsValidation.Invalid).error

    @Test
    fun aGoodFileGivesTheLinesAndTheApproaches() {
        val stretch = """"s":{"line":"$reference","gates":{"start":[{"polyline":"$good","bearing":null}],"end":[]},"new":1},"""
        val roads = valid(file(499, extra = stretch))
        assertEquals(500, roads.count)
        assertEquals(3, roads.line("s")!!.vertices.size)
        assertSame(roads.line("s"), roads.line("s"), "decoded once: the map compares the lines it drew")
        assertEquals(2, roads.gates("s")!!.start.single().vertices.size)
        assertEquals(0, roads.gates("s")!!.end.size)
        assertNull(roads.approaches("s"))
        assertEquals(2, roads.approaches("r0")!!.single().vertices.size)
        assertNull(roads.line("r0"))
        assertNull(roads.line("unknown"))
    }

    @Test
    fun aFileThatIsNotTheRealOneIsRefused() {
        assertEquals(RoadsError.WrongVersion(2), error(file(500, version = 2)))
        assertEquals(RoadsError.TooFewEntries(499), error(file(499)))
        assertEquals(RoadsError.TooFewEntries(499), error(file(499, extra = """"empty":{"approaches":[]},""")), "an empty entry does not count")
        assertEquals(501, valid(file(500, extra = """"empty":{"approaches":[]},"one":{"line":"$good"},""")).count, "nor refuse the file")
        assertEquals(RoadsError.BrokenPolyline("l"), error(file(500, extra = """"l":{"line":"$good","gates":{"start":[{"polyline":"_p~iF"}]}},""")))
        assertEquals(RoadsError.BrokenPolyline("l"), error(file(500, extra = """"l":{"line":"_p~iF"},""")))
        assert(error("<html>".toByteArray()) is RoadsError.NotJSON)
        assertEquals(RoadsError.TooLarge(4_000_001), error(ByteArray(4_000_001)))
        assert(error(ByteArray(4_000_000)) is RoadsError.NotJSON) { "exactly the limit is a size it reads" }
        assertEquals(RoadsError.TooFewEntries(8), error(File(Fixtures.dir, "roads-sample.json").readBytes()))
    }
}
