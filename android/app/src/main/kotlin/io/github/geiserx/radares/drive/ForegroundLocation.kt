// SPDX-License-Identifier: GPL-3.0-or-later
//
// The position while the app is on screen and no drive runs: the last location the phone knows, one current fix, then
// updates every two seconds while the map is shown. Nothing here runs with the app in the background. Three things
// read it: the map (the blue dot and the nearest radar), the parked fence (armed from the first good fix, so the first
// drive after install already has a fence to leave), and the drive start for a driver who opens the app already moving.
// The last position is kept on the phone, so the map opens there and not in Madrid.

package io.github.geiserx.radares.drive

import android.annotation.SuppressLint
import android.content.Context
import android.content.SharedPreferences
import android.location.Location
import android.os.Handler
import android.os.Looper
import androidx.core.content.edit
import com.google.android.gms.location.CurrentLocationRequest
import com.google.android.gms.location.LocationCallback
import com.google.android.gms.location.LocationRequest
import com.google.android.gms.location.LocationResult
import com.google.android.gms.location.LocationServices
import com.google.android.gms.location.Priority
import io.github.geiserx.radares.core.Thresholds
import io.github.geiserx.radares.core.engine.SpeedEstimator
import io.github.geiserx.radares.core.geo.Geo
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Fix
import io.github.geiserx.radares.core.secondsSince
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.time.Instant

/** Where the foreground fixes come from: Play Services in the app, a fake in tests. Fixes arrive on the main thread. */
interface PositionSource {
    /** The cached location, then one fresh fix. */
    fun once(onFix: (Fix) -> Unit)

    /** Updates every few seconds until `stop`. */
    fun subscribe(onFix: (Fix) -> Unit)
    fun stop()
}

class FusedPositionSource(context: Context, private val onFailure: (String) -> Unit) : PositionSource {
    private val client by lazy { LocationServices.getFusedLocationProviderClient(context) }
    private var callback: LocationCallback? = null

    @SuppressLint("MissingPermission")
    override fun once(onFix: (Fix) -> Unit) = guarded("current location") {
        val deliver = { location: Location? -> if (location != null) onFix(FusedLocationSource.toFix(location, stationary = false)) }
        client.lastLocation.addOnSuccessListener { deliver(it) }
        client.getCurrentLocation(currentRequest(), null)
            .addOnSuccessListener { deliver(it) }
            .addOnFailureListener { onFailure("current location: ${it.message}") }
    }

    @SuppressLint("MissingPermission")
    override fun subscribe(onFix: (Fix) -> Unit) = guarded("foreground updates") {
        stop()
        val cb = object : LocationCallback() {
            override fun onLocationResult(result: LocationResult) =
                result.locations.forEach { onFix(FusedLocationSource.toFix(it, stationary = false)) }
        }
        callback = cb
        client.requestLocationUpdates(updatesRequest(), cb, Looper.getMainLooper())
            .addOnFailureListener { onFailure("foreground updates: ${it.message}") }
    }

    override fun stop() {
        callback?.let { client.removeLocationUpdates(it) }
        callback = null
    }

    /** The permission can be revoked between the check and the call. */
    private inline fun guarded(what: String, block: () -> Unit) = try {
        block()
    } catch (e: SecurityException) {
        onFailure("$what: SecurityException: ${e.message}")
    }

    companion object {
        /** Wi-Fi and cell towers answer indoors, where GPS may never do; the updates refine it. */
        internal fun currentRequest(): CurrentLocationRequest = CurrentLocationRequest.Builder()
            .setPriority(Priority.PRIORITY_BALANCED_POWER_ACCURACY)
            .setMaxUpdateAgeMillis(60_000L)
            .build()

        /** GPS accuracy when there is some, but a rough first fix is delivered and not held back. */
        internal fun updatesRequest(): LocationRequest = LocationRequest.Builder(Priority.PRIORITY_HIGH_ACCURACY, 2000L)
            .setMinUpdateIntervalMillis(1000L)
            .setWaitForAccurateLocation(false)
            .build()
    }
}

class ForegroundLocation(
    private val source: PositionSource,
    private val prefs: SharedPreferences,
    private val permitted: () -> Boolean,
    private val driveOn: () -> Boolean,
    /** Where the parked fence is registered; null without one, or while its registration is pending or failed. */
    private val fenceAt: () -> Coordinate?,
    private val armFence: (Coordinate) -> Unit,
    private val startDrive: () -> Unit,
    private val clock: () -> Instant = Instant::now,
) {
    private val current = MutableStateFlow<Fix?>(null)

    /** The newest fresh fix; null while locating. */
    val fix: StateFlow<Fix?> = current.asStateFlow()

    private val known = MutableStateFlow(load())
    private var knownAt: Instant? = loadAt()
    private var savedAt: Instant? = knownAt

    /** The last position ever known, for where the map opens; null on a new install until the phone gives one. */
    val lastKnown: StateFlow<Coordinate?> = known.asStateFlow()

    private var speeds = SpeedEstimator()
    private var fastFixes = 0
    private var fenceRetryAt: Instant? = null
    private var fenceRetrySeconds = FENCE_RETRY_SECONDS

    private val main = Handler(Looper.getMainLooper())

    /** Fixes can stop while the map stays open (a garage, a tunnel): the last one must not pass for "here" for ever. */
    private val expiry = object : Runnable {
        override fun run() {
            dropStale()
            main.postDelayed(this, EXPIRY_CHECK_MILLIS)
        }
    }

    /** The map came to the front (or the permission arrived while it was there). */
    fun start() {
        if (!permitted()) return
        dropStale()
        source.once(::receive)
        source.subscribe(::receive)
        main.removeCallbacks(expiry)
        main.postDelayed(expiry, EXPIRY_CHECK_MILLIS)
    }

    fun stop() {
        source.stop()
        main.removeCallbacks(expiry)
        flushKnownAt()
        speeds = SpeedEstimator()
        fastFixes = 0
    }

    private fun flushKnownAt() {
        val latest = validKnownAt() ?: return
        if (savedAt == latest) return
        savedAt = latest
        prefs.edit { putLong(KEY_AT, latest.toEpochMilli()) }
    }

    /** One position without updates: the app came to the front, whatever tab it shows. */
    fun refresh() {
        if (!permitted()) return
        dropStale()
        source.once(::receive)
    }

    private fun dropStale() {
        current.value?.let { if (clock().secondsSince(it.timestamp) > FRESH_SECONDS) current.value = null }
    }

    internal fun receive(fix: Fix) {
        validKnownAt()?.let { if (fix.timestamp.isBefore(it)) return }
        if (clock().secondsSince(fix.timestamp) > FRESH_SECONDS) {
            // The phone's cached location of an earlier hour: good enough to open the map on, not to call "here".
            if (current.value == null) rememberPlace(fix)
            return
        }
        val prev = current.value
        if (prev != null) {
            if (!prev.timestamp.isBefore(fix.timestamp)) return
            // Do not let a rough balanced/cell fix pull the dot away from a fresh, tighter GPS fix inside its error circle.
            if (clock().secondsSince(prev.timestamp) <= FRESH_SECONDS &&
                fix.horizontalAccuracy > GOOD_ACCURACY_M &&
                prev.horizontalAccuracy < fix.horizontalAccuracy &&
                Geo.distance(prev.coordinate, fix.coordinate) <= fix.horizontalAccuracy
            ) return
        }
        current.value = fix
        rememberPlace(fix)

        val speed = speeds.speed(fix)
        if (driveOn()) {
            fastFixes = 0
            return
        }
        if (fix.horizontalAccuracy > GOOD_ACCURACY_M) return
        fastFixes = if ((speed ?: 0.0) >= Thresholds.driveSpeedMps) fastFixes + 1 else 0
        if (fastFixes >= Thresholds.driveFixes) {
            fastFixes = 0
            startDrive()
            return
        }
        // Moving: the fence would be armed where the car no longer is a second later.
        if ((speed ?: 0.0) >= Thresholds.resumeSpeedMps) return
        keepFenceAt(fix.coordinate)
    }

    /** Arms the parked fence here unless one is registered near; a registration that failed is tried again, less and less often. */
    private fun keepFenceAt(here: Coordinate) {
        val now = clock()
        val armed = fenceAt()
        if (armed != null) {
            fenceRetrySeconds = FENCE_RETRY_SECONDS
            if (Geo.distance(armed, here) < Thresholds.fenceRadiusM / 2) return
        } else if (fenceRetryAt?.isAfter(now) == true) {
            return
        }
        fenceRetryAt = now.plusSeconds(fenceRetrySeconds)
        fenceRetrySeconds = minOf(fenceRetrySeconds * 2, FENCE_RETRY_MAX_SECONDS)
        armFence(here)
    }

    /** Ignores a stored timestamp ahead of the phone clock (e.g. after the clock was corrected backwards). */
    private fun validKnownAt(): Instant? = knownAt?.takeIf { !it.isAfter(clock()) }

    /** A vague fix (approximate location gives no other) replaces the known place only when it is clearly somewhere else. */
    private fun rememberPlace(fix: Fix) {
        // Never let an older cached fix overwrite a newer remembered position.
        validKnownAt()?.let { if (fix.timestamp.isBefore(it)) return }
        val place = known.value
        if (fix.horizontalAccuracy > GOOD_ACCURACY_M && place != null &&
            Geo.distance(place, fix.coordinate) <= fix.horizontalAccuracy
        ) return
        remember(fix.coordinate, fix.timestamp)
    }

    fun remember(at: Coordinate, timestamp: Instant = clock()) {
        val currentAt = validKnownAt()
        if (currentAt != null && timestamp.isBefore(currentAt)) return
        val newerTime = currentAt == null || timestamp.isAfter(currentAt)
        val moved = known.value == null || Geo.distance(known.value!!, at) >= REMEMBER_STEP_M
        if (!moved && !newerTime) return
        if (moved) known.value = at
        if (newerTime) knownAt = timestamp
        val persistAt = newerTime && (
            moved ||
                savedAt == null ||
                savedAt!!.isAfter(clock()) ||
                timestamp.secondsSince(savedAt!!) >= REMEMBER_AT_STEP_SECONDS
            )
        if (!moved && !persistAt) return
        if (persistAt) savedAt = timestamp
        prefs.edit {
            if (moved) {
                putLong(KEY_LAT, at.latitude.toRawBits())
                putLong(KEY_LON, at.longitude.toRawBits())
            }
            if (persistAt) putLong(KEY_AT, timestamp.toEpochMilli())
        }
    }

    private fun load(): Coordinate? {
        if (!prefs.contains(KEY_LAT) || !prefs.contains(KEY_LON)) return null
        return Coordinate(Double.fromBits(prefs.getLong(KEY_LAT, 0)), Double.fromBits(prefs.getLong(KEY_LON, 0)))
    }

    private fun loadAt(): Instant? =
        if (prefs.contains(KEY_AT)) Instant.ofEpochMilli(prefs.getLong(KEY_AT, 0)) else null

    companion object {
        const val KEY_LAT = "location.lastLat"
        const val KEY_LON = "location.lastLon"
        const val KEY_AT = "location.lastAt"

        /** An older fix is a memory, not a position. */
        const val FRESH_SECONDS = 120.0
        const val GOOD_ACCURACY_M = 100.0
        private const val REMEMBER_STEP_M = 50.0
        private const val REMEMBER_AT_STEP_SECONDS = 60.0
        private const val EXPIRY_CHECK_MILLIS = 5_000L

        /** The wait after a fence registration, doubled each time it is found failed. */
        const val FENCE_RETRY_SECONDS = 30L
        const val FENCE_RETRY_MAX_SECONDS = 600L
    }
}
