// SPDX-License-Identifier: GPL-3.0-or-later
//
// Play Services as it fails on real phones (a refused request, silence, no current location), and the phone's own
// LocationManager standing in until it answers.

package io.github.geiserx.radares.drive

import android.Manifest
import android.app.Application
import android.location.Location
import android.location.LocationManager
import android.os.Looper
import androidx.test.core.app.ApplicationProvider
import com.google.android.gms.location.FusedLocationProviderClient
import com.google.android.gms.location.LocationAvailability
import com.google.android.gms.location.LocationCallback
import com.google.android.gms.location.LocationResult
import com.google.android.gms.tasks.Task
import com.google.android.gms.tasks.TaskCompletionSource
import com.google.android.gms.tasks.Tasks
import io.github.geiserx.radares.core.model.Fix
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.lang.reflect.Proxy
import java.time.Duration
import java.time.Instant

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [26, 34])
class FusedPositionSourceTest {
    private val app: Application = ApplicationProvider.getApplicationContext()
    private val manager = app.getSystemService(LocationManager::class.java)
    private var elapsed = 5_000_000_000_000L
    private val now: Instant get() = Instant.parse("2026-12-30T10:00:00Z").plusNanos(elapsed)

    private val requests = mutableListOf<LocationCallback>()
    private val answers = mutableListOf<TaskCompletionSource<Void>>()
    private var removed = 0
    private var cached: Location? = null
    private var currentLocation: Task<Location?> = Tasks.forResult(null)

    private val client = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(FusedLocationProviderClient::class.java)) { _, method, args ->
        when (method.name) {
            "requestLocationUpdates" -> {
                requests += args.filterIsInstance<LocationCallback>().single()
                TaskCompletionSource<Void>().also { answers += it }.task
            }
            "removeLocationUpdates" -> { removed++; Tasks.forResult(null) }
            "getLastLocation" -> Tasks.forResult(cached)
            "getCurrentLocation" -> currentLocation
            else -> error(method.name)
        }
    } as FusedLocationProviderClient

    private val notes = mutableListOf<String>()
    private val fixes = mutableListOf<Fix>()
    private var failures = 0
    private val source = FusedPositionSource(app, { client }, { now }, { elapsed }) { notes += it }

    @Before
    fun aPhoneWithGps() {
        shadowOf(app).grantPermissions(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)
        shadowOf(manager).setProviderEnabled(LocationManager.GPS_PROVIDER, true)
        shadowOf(manager).setProviderEnabled(LocationManager.NETWORK_PROVIDER, true)
    }

    private fun idle(seconds: Long = 0) {
        elapsed += seconds * 1_000_000_000
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(seconds))
    }

    private fun location(latitude: Double, ageSeconds: Long = 0, provider: String = "fused") = Location(provider).apply {
        this.latitude = latitude
        longitude = -1.0
        accuracy = 10f
        elapsedRealtimeNanos = elapsed - ageSeconds * 1_000_000_000
    }

    private fun subscribe() = source.subscribe({ fixes += it }, { failures++ }).also { idle() }
    private fun fused(location: Location) = requests.last().onLocationResult(LocationResult.create(listOf(location)))
    private fun gpsListeners() = shadowOf(manager).getLocationRequests(LocationManager.GPS_PROVIDER).size

    @Test
    fun aWorkingPlayServicesNeedsNoStandIn() {
        subscribe()
        idle(5)
        fused(location(41.0))
        idle(60)
        assertEquals(0, gpsListeners())
        assertEquals(listOf(41.0), fixes.map { it.coordinate.latitude })
        assertEquals(emptyList<String>(), notes)
    }

    @Test
    fun tenSecondsOfSilenceStartTheStandInAndAFreshFusedFixEndsIt() {
        shadowOf(manager).setLastKnownLocation(LocationManager.GPS_PROVIDER, location(40.0, ageSeconds = 30, provider = "gps"))
        shadowOf(manager).setLastKnownLocation(LocationManager.NETWORK_PROVIDER, location(40.5, ageSeconds = 5, provider = "network"))
        subscribe()
        idle(9)
        assertEquals(0, gpsListeners())
        idle(1)
        assertEquals(1, gpsListeners())
        assertEquals("the newest of the two known ones", listOf(40.5), fixes.map { it.coordinate.latitude })
        shadowOf(manager).simulateLocation(location(41.0, provider = "gps"))
        idle()
        assertEquals(41.0, fixes.last().coordinate.latitude, 0.0)
        assertEquals("Play Services was never refused", 0, failures)

        fused(location(39.0, ageSeconds = 3600))
        assertEquals("an old cached location is no sign of life", 1, gpsListeners())
        fused(location(41.1))
        assertEquals(0, gpsListeners())
        assertEquals(41.1, fixes.last().coordinate.latitude, 0.0)
    }

    @Test
    fun aRecentCachedFixCanPlaceTheMapWithoutCancellingTheWatchdog() {
        subscribe()
        val cachedFix = location(41.0, ageSeconds = 5)
        fused(cachedFix)
        fused(Location(cachedFix))
        assertEquals(listOf(41.0), fixes.map { it.coordinate.latitude })
        idle(10)
        assertEquals(1, gpsListeners())
        fused(location(41.1, ageSeconds = 12))
        assertEquals("another pre-subscription fix keeps the fallback running", 1, gpsListeners())
        fused(location(41.2))
        assertEquals(0, gpsListeners())
    }

    @Test
    fun aRefusedRequestStartsTheStandInAtOnceAndANewRequestKeepsIt() {
        subscribe()
        answers.last().setException(IllegalStateException("17: API not available"))
        idle()
        assertEquals(1, failures)
        assertEquals(1, gpsListeners())
        assertTrue("$notes", notes.any { it.contains("API not available") })
        subscribe()
        assertEquals("the stand-in runs until Play Services delivers", 1, gpsListeners())
        fused(location(41.0))
        assertEquals(0, gpsListeners())
        answers.first().trySetException(IllegalStateException())
        idle(30)
        assertEquals("the first request's end says nothing about the second", 1, failures)
        assertEquals(0, gpsListeners())
    }

    @Test
    fun stoppingEndsBothAndTheWait() {
        subscribe()
        idle(10)
        assertEquals(1, gpsListeners())
        source.stop()
        assertEquals(0, gpsListeners())
        assertEquals(1, removed)
        subscribe()
        source.stop()
        idle(60)
        assertEquals("no stand-in starts after the stop", 0, gpsListeners())
        answers.last().setException(IllegalStateException())
        idle()
        assertEquals(0, failures)
    }

    @Test
    fun aPhoneWithoutThePermissionOrTheProviderDoesNotCrash() {
        shadowOf(app).denyPermissions(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)
        subscribe()
        idle(10)
        assertEquals(emptyList<Fix>(), fixes)
        source.stop()
        shadowOf(app).grantPermissions(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)
        shadowOf(manager).removeProvider(LocationManager.GPS_PROVIDER)
        subscribe()
        idle(10)
        assertEquals(1, shadowOf(manager).getLocationRequests(LocationManager.NETWORK_PROVIDER).size)
    }

    @Test
    fun theCachedLocationDeliveredTwiceCountsOnce() {
        val same = location(41.0)
        cached = same
        currentLocation = Tasks.forResult(Location(same))
        source.once { fixes += it }
        idle()
        subscribe()
        fused(Location(same))
        assertEquals(1, fixes.size)
        idle(10)
        assertEquals("a duplicate at the subscription boundary is no sign of life", 1, gpsListeners())
        fused(location(41.0))
        assertEquals(0, gpsListeners())
        assertEquals("a parked phone's next fix is a new one", 2, fixes.size)
    }

    @Test
    fun aTimeoutAndEachChangeOfAvailabilityAreLoggedOnce() {
        source.once { fixes += it }
        idle()
        assertEquals(listOf("current location: none before the timeout"), notes)
        notes.clear()
        subscribe()
        for (available in listOf(false, false, true, true, false)) {
            requests.last().onLocationAvailability(availability(available))
        }
        assertEquals(listOf("available: false", "available: true", "available: false"), notes)
    }

    /** Play Services has no public constructor for it: a first number (the status) under 1000 means available. */
    private fun availability(available: Boolean): LocationAvailability {
        val constructor = LocationAvailability::class.java.declaredConstructors.maxBy { it.parameterCount }.apply { isAccessible = true }
        var ints = 0
        val args: List<Any?> = constructor.parameterTypes.map { type ->
            when (type) {
                Int::class.javaPrimitiveType -> if (ints++ == 0 && !available) 1000 else 0
                Long::class.javaPrimitiveType -> 0L
                Boolean::class.javaPrimitiveType -> false
                else -> null
            }
        }
        val result = constructor.newInstance(*args.toTypedArray()) as LocationAvailability
        assertEquals("the stand-in says what it should", available, result.isLocationAvailable)
        return result
    }
}
