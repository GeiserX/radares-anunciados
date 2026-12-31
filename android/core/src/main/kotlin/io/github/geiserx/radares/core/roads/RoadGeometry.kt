// SPDX-License-Identifier: GPL-3.0-or-later
// Port of Sources/RadaresCore/Roads/RoadGeometry.swift: roads.json (version 1) in memory, by feature id. A stretch has
// the road line from the feed's first vertex to its last; a point radar has its approaches, each in the direction of
// travel and ending at the radar. Decode lines and gates at load for indexing, and cache point approaches on demand.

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
    private val lines: Map<String, Polyline>,
    private val approaches: Map<String, List<String>>,
    private val precision: Int,
    private val gates: Map<String, Gates> = emptyMap(),
) {
    data class Gates(val start: List<Polyline>, val end: List<Polyline>)

    companion object {
        /** Decode a local sample of any size. Downloads must pass RoadsValidator's coverage check. */
        fun decode(data: ByteArray): RoadGeometry = when (val result = RoadsValidator.validate(data, minimumEntries = 0)) {
            is RoadsValidation.Valid -> result.roads
            is RoadsValidation.Invalid -> throw IllegalArgumentException(result.error.toString())
        }
    }

    private val index = LineIndex(lines.mapValues { listOf(it.value) })
    private val cache = mutableMapOf<String, List<Polyline>>()
    val count: Int get() = lines.size + approaches.size

    fun line(id: String): Polyline? = lines[id]
    fun gates(id: String): Gates? = gates[id]
    fun lineCandidates(near: Coordinate, metres: Double) = index.candidates(near, metres)

    @Synchronized
    fun approaches(id: String): List<Polyline>? {
        val encoded = approaches[id] ?: return null
        cache[id]?.let { return it }
        if (cache.size >= 512) cache.clear()
        return encoded.mapNotNull { Polyline.fromEncoded(it, precision) }.also { cache[id] = it }
    }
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

    fun validate(data: ByteArray): RoadsValidation = validate(data, Thresholds.roadsMinEntries)

    internal fun validate(data: ByteArray, minimumEntries: Int): RoadsValidation {
        if (data.size > Thresholds.roadsMaxBytes) return RoadsValidation.Invalid(RoadsError.TooLarge(data.size))
        val file = try {
            json.decodeFromString(RoadsFile.serializer(), data.decodeToString())
        } catch (e: IllegalArgumentException) {
            return RoadsValidation.Invalid(RoadsError.NotJSON((e.message ?: "").take(200)))
        }
        if (file.version != 1) return RoadsValidation.Invalid(RoadsError.WrongVersion(file.version))
        val precision = file.precision ?: 5
        val lines = HashMap<String, Polyline>()
        val gates = HashMap<String, RoadGeometry.Gates>()
        val approaches = HashMap<String, List<String>>()
        for ((id, entry) in file.features) {
            val toRadar = entry.approaches.orEmpty().map { it.polyline }
            if (toRadar.any { Polyline.decode(it, precision) == null }) return RoadsValidation.Invalid(RoadsError.BrokenPolyline(id))
            val decodedGates = entry.gates?.let { g ->
                RoadGeometry.Gates(
                    g.start.orEmpty().map { Polyline.fromEncoded(it.polyline, precision) ?: return RoadsValidation.Invalid(RoadsError.BrokenPolyline(id)) },
                    g.end.orEmpty().map { Polyline.fromEncoded(it.polyline, precision) ?: return RoadsValidation.Invalid(RoadsError.BrokenPolyline(id)) },
                )
            }
            if (entry.line != null) {
                lines[id] = Polyline.fromEncoded(entry.line, precision) ?: return RoadsValidation.Invalid(RoadsError.BrokenPolyline(id))
                if (decodedGates != null) gates[id] = decodedGates
            } else if (toRadar.isNotEmpty()) {
                approaches[id] = toRadar
            }
        }
        val roads = RoadGeometry(lines, approaches, precision, gates)
        if (roads.count < minimumEntries) return RoadsValidation.Invalid(RoadsError.TooFewEntries(roads.count))
        return RoadsValidation.Valid(roads)
    }
}
