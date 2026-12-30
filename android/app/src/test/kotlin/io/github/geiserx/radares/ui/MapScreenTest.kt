// SPDX-License-Identifier: GPL-3.0-or-later
//
// The Mapa tab on a new install, wired to the app's real foreground location: a position that arrives after the map
// has opened takes it there.

package io.github.geiserx.radares.ui

import android.Manifest
import android.content.ContextWrapper
import android.location.LocationManager
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.test.core.app.ApplicationProvider
import io.github.geiserx.radares.AppGraph
import io.github.geiserx.radares.RadaresApp
import io.github.geiserx.radares.TestRadaresApp
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Fix
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.File
import java.time.Instant

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [26, 34], application = TestRadaresApp::class, qualifiers = "es")
class MapScreenTest {
    @get:Rule val compose = createComposeRule()

    private val graph = RadaresApp.graph(ApplicationProvider.getApplicationContext())

    @Test
    fun aCachedLocationThenALiveOneMoveTheOpenMap() {
        lateinit var session: MapSession
        compose.setContent {
            session = rememberMapSession(graph)
            MapScreen(graph, session)
        }
        compose.runOnIdle { assertEquals("all of Spain", 40.2, session.map.mapCenter.latitude, 0.03) }

        val zaragoza = Coordinate(41.65, -0.88)
        compose.runOnUiThread { graph.location.receive(Fix(zaragoza, Instant.now().minusSeconds(3600), null, null, 20.0)) }
        compose.runOnIdle {
            assertEquals(zaragoza.latitude, session.map.mapCenter.latitude, 0.001)
            assertEquals(zaragoza.longitude, session.map.mapCenter.longitude, 0.001)
            assertFalse(session.showsDot)
        }

        val here = Coordinate(41.70, -0.80)
        compose.runOnUiThread { graph.location.receive(Fix(here, Instant.now(), null, null, 20.0)) }
        compose.runOnIdle {
            assertEquals(here.latitude, session.map.mapCenter.latitude, 0.001)
            assertTrue(session.showsDot)
        }
    }

    /** The build copies both snapshots into the app: a missing one shows only as a map without lines. */
    @Test
    fun theAppCarriesItsRoads() = assertNotNull(graph.roads.loadIfNeeded())

    @Test
    fun theLastKnownCardExpiresAnAnnouncementAtMadridMidnight() {
        val app: RadaresApp = ApplicationProvider.getApplicationContext()
        shadowOf(app).grantPermissions(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)
        shadowOf(app.getSystemService(LocationManager::class.java)).setLocationEnabled(true)
        val graph = AppGraph(object : ContextWrapper(app) {
            override fun getFilesDir() = File(app.filesDir, "midnight")
        })
        graph.driveOn.value = true // Keep the last known place without requesting live updates.
        graph.location.remember(Coordinate(41.0, -1.0))
        graph.files.replace(
            """{"type":"FeatureCollection","features":[{"type":"Feature","id":"today",
                "geometry":{"type":"Point","coordinates":[-1.0,41.01]},
                "properties":{"kind":"mobile_announced","valid_to":"2026-12-24"}}]}""".toByteArray(),
        )
        assertEquals(1, graph.feed.loadIfNeeded()!!.all.size)
        var now = Instant.parse("2026-12-24T22:59:00Z")
        compose.setContent { MapScreen(graph, rememberMapSession(graph)) { now } }
        compose.mainClock.advanceTimeBy(LOCATING_TIMEOUT_MILLIS + 1_000)
        compose.onNodeWithText("Última ubicación conocida").assertExists()
        compose.onNodeWithText("1,1 km").assertExists()
        now = now.plusSeconds(60)
        compose.mainClock.advanceTimeBy(60_000)
        compose.onNodeWithText("Sin radares en 5 km").assertExists()
    }

    @Test
    fun aLongWaitWithoutAnyPositionSaysSo() {
        val app: RadaresApp = ApplicationProvider.getApplicationContext()
        shadowOf(app).grantPermissions(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)
        shadowOf(app.getSystemService(LocationManager::class.java)).setLocationEnabled(true)
        compose.setContent { MapScreen(graph, rememberMapSession(graph)) }
        compose.mainClock.advanceTimeBy(LOCATING_TIMEOUT_MILLIS - 1_000)
        compose.onNodeWithText("Buscando ubicación…").assertExists()
        compose.mainClock.advanceTimeBy(2_000)
        compose.onNodeWithText("Sin señal GPS aún", substring = true).assertExists()
        compose.runOnUiThread { graph.location.receive(Fix(Coordinate(41.65, -0.88), Instant.now(), null, null, 20.0)) }
        compose.onNodeWithText("Sin señal GPS aún", substring = true).assertDoesNotExist()
    }

    /** As after onboarding: the map comes on screen while the activity already runs in front. */
    @Test
    fun aMapShownInARunningActivityStartsTheLocationAtOnce() {
        val app: RadaresApp = ApplicationProvider.getApplicationContext()
        shadowOf(app).grantPermissions(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)
        shadowOf(app.getSystemService(LocationManager::class.java)).setLocationEnabled(true)
        var onboarded by mutableStateOf(false)
        compose.setContent { if (onboarded) MapScreen(graph, rememberMapSession(graph)) }
        // Starting drops a fix that has just gone stale; nothing else here does.
        compose.runOnUiThread { graph.location.receive(Fix(Coordinate(41.65, -0.88), Instant.now().minusMillis(119_500), null, null, 20.0)) }
        Thread.sleep(700)
        compose.runOnIdle { assertNotNull(graph.location.fix.value) }
        onboarded = true
        compose.runOnIdle { assertNull(graph.location.fix.value) }
    }
}
