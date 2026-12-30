// SPDX-License-Identifier: GPL-3.0-or-later
// Port of the codec in Sources/RadaresCore/Roads/Polyline.swift: Google's encoded polyline, precision 5 in roads.json.
// The projection onto a line stays out until the Kotlin engine has the road rule.

package io.github.geiserx.radares.core.roads

import io.github.geiserx.radares.core.geo.Geo
import io.github.geiserx.radares.core.model.Coordinate
import kotlin.math.abs
import kotlin.math.pow

object Polyline {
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
