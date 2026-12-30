// SPDX-License-Identifier: GPL-3.0-or-later
//
// Where the fixes come from: the fused provider at 1 Hz in the app, a list of fixes in the tests.

package io.github.geiserx.radares.drive

import android.annotation.SuppressLint
import android.content.Context
import android.location.Location
import android.os.Looper
import android.os.SystemClock
import com.google.android.gms.location.FusedLocationProviderClient
import com.google.android.gms.location.LocationCallback
import com.google.android.gms.location.LocationRequest
import com.google.android.gms.location.LocationResult
import com.google.android.gms.location.LocationServices
import com.google.android.gms.location.Priority
import io.github.geiserx.radares.core.Thresholds
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Fix
import java.time.Instant

interface LocationSource {
    /** Starts delivering fixes on the main thread; returns null or the failure text. */
    fun start(onFix: (Fix) -> Unit): String?
    fun stop()
}

/**
 * Play Services may hand over one location twice (the cached one, then the same as the first update): counted twice it
 * would be two fast fixes towards a drive.
 */
internal class RepeatFilter {
    private var last = 0L

    fun isRepeat(location: Location): Boolean {
        val at = location.elapsedRealtimeNanos
        if (at <= 0) return false
        return (at == last).also { last = at }
    }
}

/** FusedLocationProviderClient, high accuracy, one fix per second (SPEC 8). */
class FusedLocationSource(
    context: Context,
    private val onFailure: (String) -> Unit,
    private val stationary: () -> Boolean,
) : LocationSource {
    private val client: FusedLocationProviderClient = LocationServices.getFusedLocationProviderClient(context)
    private var callback: LocationCallback? = null

    @SuppressLint("MissingPermission")
    override fun start(onFix: (Fix) -> Unit): String? {
        stop()
        val request = LocationRequest.Builder(Priority.PRIORITY_HIGH_ACCURACY, 1000L)
            .setMinUpdateIntervalMillis(1000L)
            .setWaitForAccurateLocation(false)
            .build()
        val repeats = RepeatFilter()
        val cb = object : LocationCallback() {
            override fun onLocationResult(result: LocationResult) {
                result.locations.filterNot(repeats::isRepeat).forEach { onFix(toFix(it, stationary())) }
            }
        }
        callback = cb
        return try {
            client.requestLocationUpdates(request, cb, Looper.getMainLooper())
                .addOnFailureListener { onFailure("${it.javaClass.simpleName}: ${it.message}") }
            null
        } catch (e: SecurityException) {
            callback = null
            "SecurityException: ${e.message}"
        }
    }

    override fun stop() {
        callback?.let { client.removeLocationUpdates(it) }
        callback = null
    }

    companion object {
        /**
         * A platform location as a core fix: speed and course null when the platform marks them missing. `stationary` is
         * the last STILL transition, which can outlive the stop by minutes: a location that moves is never stationary.
         *
         * The time is the phone's clock now, less the location's age on the clock that never jumps. `location.time` is the
         * satellites' clock for GPS and the phone's for the network, and some phones set it to zero or minutes off: a good
         * fix then looks too old to show.
         */
        fun toFix(
            location: Location,
            stationary: Boolean,
            clock: () -> Instant = Instant::now,
            elapsedRealtimeNanos: () -> Long = SystemClock::elapsedRealtimeNanos,
        ): Fix = Fix(
            coordinate = Coordinate(location.latitude, location.longitude),
            timestamp = if (location.elapsedRealtimeNanos > 0) {
                clock().minusNanos(maxOf(0L, elapsedRealtimeNanos() - location.elapsedRealtimeNanos))
            } else {
                Instant.ofEpochMilli(location.time)
            },
            speed = if (location.hasSpeed()) location.speed.toDouble() else null,
            course = if (location.hasBearing()) location.bearing.toDouble() else null,
            horizontalAccuracy = if (location.hasAccuracy()) location.accuracy.toDouble() else 0.0,
            isStationary = stationary && !(location.hasSpeed() && location.speed >= Thresholds.stationaryMaxSpeedMps),
        )
    }
}
