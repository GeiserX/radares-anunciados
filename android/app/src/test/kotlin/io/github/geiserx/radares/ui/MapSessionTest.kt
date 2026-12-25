// SPDX-License-Identifier: GPL-3.0-or-later
//
// The map view's own rules: where it opens, that it follows the position until a finger moves it, and that a refresh
// touches only the markers that changed.

package io.github.geiserx.radares.ui

import android.content.Context
import android.view.View
import androidx.test.core.app.ApplicationProvider
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Fix
import io.github.geiserx.radares.core.model.Kind
import io.github.geiserx.radares.core.model.Radar
import io.github.geiserx.radares.core.model.Role
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.osmdroid.util.GeoPoint
import org.osmdroid.views.overlay.FolderOverlay
import org.osmdroid.views.overlay.Marker
import org.robolectric.RobolectricTestRunner
import java.time.Instant
import java.util.Locale

@RunWith(RobolectricTestRunner::class)
class MapSessionTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val es = Locale.forLanguageTag("es-ES")
    private val zaragoza = Coordinate(41.65, -0.88)

    private fun session(camera: MapCamera = MapCamera(), opensAt: Coordinate? = null) = MapSession(context, camera, opensAt).apply {
        val exact = { size: Int -> View.MeasureSpec.makeMeasureSpec(size, View.MeasureSpec.EXACTLY) }
        map.measure(exact(400), exact(800))
        map.layout(0, 0, 400, 800)
    }

    private fun fix(at: Coordinate) = Fix(at, Instant.EPOCH, 0.0, null, 10.0)

    private fun assertLooksAt(at: Coordinate, session: MapSession) {
        assertEquals(at.latitude, session.map.mapCenter.latitude, 0.001)
        assertEquals(at.longitude, session.map.mapCenter.longitude, 0.001)
    }

    private fun radar(id: String, kind: Kind = Kind.FIXED, end: Coordinate? = null) =
        Radar(id = id, kind = kind, role = Role.POINT, start = zaragoza, end = end, name = id, source = "dgt", attribution = "DGT")

    private fun item(id: String) = MapItem(radar(id))

    private fun markers(session: MapSession) =
        session.map.overlays.filterIsInstance<FolderOverlay>().flatMap { it.items }.filterIsInstance<Marker>()

    @Test
    fun aNewInstallShowsSpainAndTheFirstPositionTakesTheMapThere() {
        val session = session()
        assertEquals(6.0, session.map.zoomLevelDouble, 0.01)
        session.showPosition(fix(zaragoza))
        assertLooksAt(zaragoza, session)
        assertEquals(14.0, session.map.zoomLevelDouble, 0.01)
        assertNotNull("the visible box is known for the radars", session.viewport.value)
    }

    @Test
    fun theMapOpensAtTheLastKnownPosition() = assertLooksAt(zaragoza, session(opensAt = zaragoza))

    @Test
    fun aFingerStopsTheFollowingAndRecentreBringsItBack() {
        val session = session()
        session.showPosition(fix(zaragoza))
        assertTrue("the map's own movement does not count as a drag", session.camera.following)
        session.map.overlayManager.onScroll(null, null, 5f, 5f, session.map)
        assertFalse(session.camera.following)
        val away = Coordinate(41.70, -0.80)
        session.showPosition(fix(away))
        assertLooksAt(zaragoza, session)
        session.recentre()
        assertTrue(session.camera.following)
    }

    @Test
    fun aFingerStopsAGlideThatIsStillRunning() {
        val session = session()
        session.showPosition(fix(zaragoza))
        session.showPosition(fix(Coordinate(41.66, -0.87)))
        assertTrue("the second position glides", session.map.isAnimating)
        session.map.overlayManager.onScroll(null, null, 5f, 5f, session.map)
        assertFalse(session.map.isAnimating)
    }

    @Test
    fun anExpiredPositionLeavesTheMapWhereItIs() {
        val session = session()
        session.showPosition(fix(zaragoza))
        session.showPosition(null)
        assertLooksAt(zaragoza, session)
        session.map.controller.setCenter(GeoPoint(41.70, -0.80))
        session.recentre()
        assertFalse("there is no position to glide to", session.map.isAnimating)
    }

    @Test
    fun aRotationKeepsWhatTheMapShowed() {
        val camera = MapCamera(zaragoza, 11.0, following = false)
        val session = session(camera, opensAt = Coordinate(37.0, -4.0))
        assertLooksAt(zaragoza, session)
        assertEquals(11.0, session.map.zoomLevelDouble, 0.01)
    }

    @Test
    fun aRefreshKeepsTheMarkersThatStay() {
        val session = session()
        session.showRadars(listOf(item("a"), MapItem(radar("b", Kind.STRETCH, end = Coordinate(41.7, -0.9)), listOf(zaragoza, Coordinate(41.7, -0.9)))), es)
        val a = markers(session).first()
        assertEquals("two markers and one line", 3, session.map.overlays.filterIsInstance<FolderOverlay>().sumOf { it.items.size })
        session.showRadars(listOf(item("a"), item("c")), es)
        assertEquals(2, markers(session).size)
        assertSame(a, markers(session).first())
        assertEquals("the line went with its marker", 2, session.map.overlays.filterIsInstance<FolderOverlay>().sumOf { it.items.size })
    }
}
