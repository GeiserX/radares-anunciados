// SPDX-License-Identifier: GPL-3.0-or-later
// Port of Sources/RadaresCore/Roads/Polyline.swift: Google's encoded polyline, precision 5 in roads.json.

package io.github.geiserx.radares.core.roads

import io.github.geiserx.radares.core.Thresholds
import io.github.geiserx.radares.core.geo.Geo
import io.github.geiserx.radares.core.model.Coordinate
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.pow

// Persist only the vertices, as Swift does. Rebuild bearings and distances on decode.
private object PolylineSerializer : KSerializer<Polyline> {
    private val coordinates = ListSerializer(Coordinate.serializer())
    override val descriptor = coordinates.descriptor
    override fun serialize(encoder: Encoder, value: Polyline) = coordinates.serialize(encoder, value.vertices)
    override fun deserialize(decoder: Decoder) = Polyline(coordinates.deserialize(decoder))
}

// Project in one flat frame per road. Only the fix needs converting on each lookup.
@Serializable(with = PolylineSerializer::class)
class Polyline(raw: List<Coordinate>) {
    val vertices = raw.filterIndexed { i, point -> i == 0 || point != raw[i - 1] }
    init { require(vertices.size >= 2) }

    private val lat0 = (vertices.minOf { it.latitude } + vertices.maxOf { it.latitude }) / 2
    private val lon0 = (vertices.minOf { it.longitude } + vertices.maxOf { it.longitude }) / 2
    private val ky = Geo.earthRadiusM * Math.PI / 180
    private val kx = ky * cos(Math.toRadians(lat0))
    private val xs = DoubleArray(vertices.size) { (vertices[it].longitude - lon0) * kx }
    private val ys = DoubleArray(vertices.size) { (vertices[it].latitude - lat0) * ky }
    val cumulative = DoubleArray(vertices.size)
    val segmentBearings = DoubleArray(vertices.size - 1) { i ->
        val dx = xs[i + 1] - xs[i]
        val dy = ys[i + 1] - ys[i]
        cumulative[i + 1] = cumulative[i] + hypot(dx, dy)
        Geo.normalize(Math.toDegrees(atan2(dx, dy)))
    }
    val length get() = cumulative.last()

    data class Projection(val lateralMetres: Double, val alongMetres: Double, val segmentIndex: Int, val segmentBearing: Double)

    private fun project(x: Double, y: Double, i: Int): Projection {
        val dx = xs[i + 1] - xs[i]
        val dy = ys[i + 1] - ys[i]
        val squared = dx * dx + dy * dy
        val t = if (squared == 0.0) 0.0 else (((x - xs[i]) * dx + (y - ys[i]) * dy) / squared).coerceIn(0.0, 1.0)
        val lateral = hypot(x - (xs[i] + t * dx), y - (ys[i] + t * dy))
        return Projection(lateral, cumulative[i] + t * (cumulative[i + 1] - cumulative[i]), i, segmentBearings[i])
    }

    fun projections(point: Coordinate): Sequence<Projection> {
        val x = (point.longitude - lon0) * kx
        val y = (point.latitude - lat0) * ky
        return segmentBearings.indices.asSequence().map { project(x, y, it) }
    }

    fun project(point: Coordinate, hint: Int? = null, window: Int = 8, maxLateral: Double = Double.POSITIVE_INFINITY): Projection {
        if (hint != null) {
            val range = maxOf(0, hint - window)..minOf(segmentBearings.lastIndex, hint + window)
            val x = (point.longitude - lon0) * kx
            val y = (point.latitude - lat0) * ky
            val best = range.asSequence().map { project(x, y, it) }.minByOrNull { it.lateralMetres }
            if (best != null && best.lateralMetres <= maxLateral) return best
        }
        return projections(point).minBy { it.lateralMetres }
    }

    fun distance(point: Coordinate) = project(point).lateralMetres

    fun coordinate(metres: Double): Coordinate {
        if (metres <= 0) return vertices.first()
        if (metres >= length) return vertices.last()
        val end = cumulative.indexOfFirst { it >= metres }
        val f = (metres - cumulative[end - 1]) / (cumulative[end] - cumulative[end - 1])
        val a = vertices[end - 1]
        val b = vertices[end]
        return Coordinate(a.latitude + f * (b.latitude - a.latitude), a.longitude + f * (b.longitude - a.longitude))
    }

    internal fun chunkBoxes(maxMetres: Double = Thresholds.roadChunkM): List<GeoBox> = buildList {
        var start = 0
        while (start < vertices.lastIndex) {
            var end = start + 1
            while (end < vertices.lastIndex && cumulative[end + 1] - cumulative[start] <= maxMetres) end++
            val points = vertices.subList(start, end + 1)
            add(GeoBox(points.minOf { it.latitude }, points.maxOf { it.latitude },
                points.minOf { it.longitude }, points.maxOf { it.longitude }))
            start = end
        }
    }

    override fun equals(other: Any?) = other is Polyline && vertices == other.vertices
    override fun hashCode() = vertices.hashCode()

    companion object {
        fun fromEncoded(encoded: String, precision: Int = 5): Polyline? = decode(encoded, precision)?.let(::Polyline)

        /// The vertices of an encoded line (1e-5 degrees at precision 5, latitude then longitude), identical consecutive ones
        /// dropped. Null for a malformed string or fewer than two distinct vertices.
        fun decode(encoded: String, precision: Int = 5): List<Coordinate>? {
            val factor = 10.0.pow(precision)
            val line = ArrayList<Coordinate>(encoded.length / 4)
            var lat = 0L
            var lon = 0L
            var latStep: Long? = null
            var result = 0L
            var shift = 0
            for (c in encoded) {
                if (c.code !in 63..126 || shift > 30) return null
                val chunk = c.code - 63
                result = result or ((chunk and 0x1f).toLong() shl shift)
                shift += 5
                if (chunk >= 0x20) continue
                val value = if (result and 1L != 0L) (result shr 1).inv() else result shr 1
                result = 0
                shift = 0
                val first = latStep
                if (first == null) {
                    latStep = value
                    continue
                }
                latStep = null
                lat += first
                lon += value
                val at = Coordinate(lat / factor, lon / factor)
                if (abs(at.latitude) > 90 || abs(at.longitude) > 180) return null
                if (line.lastOrNull() != at) line.add(at)
            }
            // Cut inside a value, or a latitude without its longitude.
            if (shift != 0 || latStep != null) return null
            return line.takeIf { it.size >= 2 }
        }

        /// The point halfway along the line by length, not by vertex count: a straight half has few vertices.
        fun midpoint(line: List<Coordinate>): Coordinate {
            val lengths = DoubleArray(line.size - 1) { Geo.distance(line[it], line[it + 1]) }
            var left = lengths.sum() / 2
            for ((i, length) in lengths.withIndex()) {
                if (left <= length && length > 0) {
                    val f = left / length
                    val a = line[i]
                    val b = line[i + 1]
                    return Coordinate(a.latitude + f * (b.latitude - a.latitude), a.longitude + f * (b.longitude - a.longitude))
                }
                left -= length
            }
            return line.last()
        }
    }
}

internal data class GeoBox(val south: Double, val north: Double, val west: Double, val east: Double)

internal class LineIndex(lines: Map<String, List<Polyline>>) {
    private val boxes = lines.toSortedMap().flatMap { (id, parts) ->
        parts.flatMap { line -> line.chunkBoxes().map { id to it } }
    }

    fun candidates(near: Coordinate, metres: Double): Set<String> {
        val lat = metres / 111_320
        val lon = lat / maxOf(0.01, cos(Math.toRadians(near.latitude)))
        return buildSet {
            for ((id, box) in boxes) {
                if (box.north < near.latitude - lat || box.south > near.latitude + lat ||
                    box.east < near.longitude - lon || box.west > near.longitude + lon) continue
                add(id)
            }
        }
    }
}
