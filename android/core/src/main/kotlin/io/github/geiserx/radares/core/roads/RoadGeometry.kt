// SPDX-License-Identifier: GPL-3.0-or-later
// Port of Sources/RadaresCore/Roads/RoadGeometry.swift: roads.json (version 1) in memory, by feature id. A stretch has
// the road line from the feed's first vertex to its last; a point radar has its approaches, each in the direction of
// travel and ending at the radar. The lines are decoded at load (about 70,000 vertices, 2.5 MB): the map asks for all of
// them on every pan. The approaches stay encoded until asked for. Gates are checked, not kept: nothing here reads them.

package io.github.geiserx.radares.core.roads

import io.github.geiserx.radares.core.Thresholds
import io.github.geiserx.radares.core.model.Coordinate
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/// The shapes of roads.json. Unknown keys are ignored.
@Serializable
internal data class RoadsFile(val version: Int, val precision: Int? = null, val features: Map<String, Entry>) {
    @Serializable
    data class Approach(val polyline: String, val bearing: Double? = null)

    @Serializable
    data class Gates(val start: List<Approach>? = null, val end: List<Approach>? = null)

    @Serializable
    data class Entry(val approaches: List<Approach>? = null, val line: String? = null, val gates: Gates? = null)
}

class RoadGeometry internal constructor(
    private val lines: Map<String, List<Coordinate>>,
    private val approaches: Map<String, List<String>>,
    private val precision: Int,
) {
    /// The number of feature ids with geometry.
    val count: Int get() = lines.size + approaches.size

    /// The road under the stretch `id`; null when the file has none. The same list every time.
    fun line(id: String): List<Coordinate>? = lines[id]

    /// The roads that lead to the point radar `id`; null when the file has none.
    fun approaches(id: String): List<List<Coordinate>>? =
        approaches[id]?.mapNotNull { Polyline.decode(it, precision) }?.takeIf { it.isNotEmpty() }
}

sealed class RoadsError {
    data class TooLarge(val bytes: Int) : RoadsError()
    data class NotJSON(val detail: String) : RoadsError()
    data class WrongVersion(val version: Int) : RoadsError()
    data class TooFewEntries(val count: Int) : RoadsError()
    data class BrokenPolyline(val id: String) : RoadsError()
}

sealed class RoadsValidation {
    data class Valid(val roads: RoadGeometry) : RoadsValidation()
    data class Invalid(val error: RoadsError) : RoadsValidation()
}

/// At most Thresholds.roadsMaxBytes, parses, version 1, every polyline present (approaches, line, gates) decodes to at
/// least two distinct vertices, and at least Thresholds.roadsMinEntries usable entries (a line, or one approach). An
/// entry with neither is skipped and not counted: one empty entry must not refuse the whole file.
object RoadsValidator {
    private val json = Json { ignoreUnknownKeys = true }

    fun validate(data: ByteArray): RoadsValidation {
        if (data.size > Thresholds.roadsMaxBytes) return RoadsValidation.Invalid(RoadsError.TooLarge(data.size))
        val file = try {
            json.decodeFromString(RoadsFile.serializer(), data.decodeToString())
        } catch (e: IllegalArgumentException) {
            return RoadsValidation.Invalid(RoadsError.NotJSON((e.message ?: "").take(200)))
        }
        if (file.version != 1) return RoadsValidation.Invalid(RoadsError.WrongVersion(file.version))
        val precision = file.precision ?: 5
        val lines = HashMap<String, List<Coordinate>>()
        val approaches = HashMap<String, List<String>>()
        for ((id, entry) in file.features) {
            val toRadar = entry.approaches.orEmpty().map { it.polyline }
            val toGates = (entry.gates?.start.orEmpty() + entry.gates?.end.orEmpty()).map { it.polyline }
            if ((toRadar + toGates).any { Polyline.decode(it, precision) == null }) return RoadsValidation.Invalid(RoadsError.BrokenPolyline(id))
            if (entry.line != null) {
                lines[id] = Polyline.decode(entry.line, precision) ?: return RoadsValidation.Invalid(RoadsError.BrokenPolyline(id))
            } else if (toRadar.isNotEmpty()) {
                approaches[id] = toRadar
            }
        }
        val roads = RoadGeometry(lines, approaches, precision)
        if (roads.count < Thresholds.roadsMinEntries) return RoadsValidation.Invalid(RoadsError.TooFewEntries(roads.count))
        return RoadsValidation.Valid(roads)
    }
}
