// SPDX-License-Identifier: GPL-3.0-or-later
//
// The map view's own rules: where it opens, that it follows the position until a finger moves it, and that a refresh
// touches only the markers that changed.

package io.github.geiserx.radares.ui

import android.content.Context
import android.os.Looper
import android.view.View
import androidx.compose.runtime.saveable.SaverScope
import androidx.test.core.app.ApplicationProvider
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Fix
import io.github.geiserx.radares.core.model.Kind
import io.github.geiserx.radares.core.model.Radar
import io.github.geiserx.radares.core.model.Role
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.osmdroid.util.GeoPoint
import org.osmdroid.views.overlay.FolderOverlay
import org.osmdroid.views.overlay.Marker
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import java.time.Duration
import java.time.Instant
import java.util.Locale

@RunWith(RobolectricTestRunner::class)
class MapSessionTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val es = Locale.forLanguageTag("es-ES")
    private val spain = Coordinate(40.2, -3.7)
    private val zaragoza = Coordinate(41.65, -0.88)

    private fun session(camera: MapCamera = MapCamera(), opensAt: Coordinate? = null) = MapSession(context, camera, opensAt).also(::layOut)

    private fun layOut(session: MapSession) = with(session) {
        val exact = { size: Int -> View.MeasureSpec.makeMeasureSpec(size, View.MeasureSpec.EXACTLY) }
        map.measure(exact(400), exact(800))
        map.layout(0, 0, 400, 800)
    }

    private fun fix(at: Coordinate) = Fix(at, Instant.EPOCH, 0.0, null, 10.0)

    /** Within a pixel: at the zoom that shows all of Spain one is 0.02 degrees. */
    private fun assertLooksAt(at: Coordinate, session: MapSession) {
        val pixel = if (session.map.zoomLevelDouble < 7) 0.03 else 0.001
        assertEquals(at.latitude, session.map.mapCenter.latitude, pixel)
        assertEquals(at.longitude, session.map.mapCenter.longitude, pixel)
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
    fun aLateCachedLocationTakesTheMapThereWithoutADot() {
        val session = session()
        session.showPosition(null)
        session.showKnownPosition(null)
        assertLooksAt(spain, session)
        session.showKnownPosition(zaragoza)
        assertLooksAt(zaragoza, session)
        assertEquals(14.0, session.map.zoomLevelDouble, 0.01)
        assertFalse("an old place is not \"here\"", session.showsDot)
        assertTrue(session.camera.following)
        val here = Coordinate(41.70, -0.80)
        session.showPosition(fix(here))
        assertTrue(session.showsDot)
        assertFalse("the first live position jumps", session.map.isAnimating)
        assertLooksAt(here, session)
        session.showKnownPosition(Coordinate(39.47, -0.38))
        assertLooksAt(here, session)
    }

    @Test
    fun aFingerBeatsALateCachedLocationAndALateFix() {
        val session = session()
        session.map.overlayManager.onScroll(null, null, 5f, 5f, session.map)
        session.showKnownPosition(zaragoza)
        assertLooksAt(spain, session)
        session.showPosition(fix(zaragoza))
        assertLooksAt(spain, session)
        assertTrue("the dot is drawn all the same", session.showsDot)
    }

    @Test
    fun aPositionBeforeTheFirstLayoutIsWhereTheMapOpens() {
        val here = Coordinate(41.70, -0.80)
        val shows = listOf<Pair<Coordinate, MapSession.() -> Unit>>(
            zaragoza to { showKnownPosition(zaragoza) },
            zaragoza to { showPosition(fix(zaragoza)) },
            here to { showKnownPosition(zaragoza); showPosition(fix(here)) },
            here to { showPosition(fix(zaragoza)); showPosition(fix(here)) },
        )
        for ((expected, show) in shows) {
            val session = MapSession(context, MapCamera(), null)
            session.show()
            layOut(session)
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(3))
            assertLooksAt(expected, session)
            assertEquals(14.0, session.map.zoomLevelDouble, 0.01)
            assertEquals(expected.latitude, session.camera.at!!.latitude, 0.001)
            assertTrue(session.camera.following)
        }
    }

    @Test
    fun aRotationBeforeAnyPositionStillOpensAtTheLastKnownOne() {
        val camera = MapCamera()
        session(camera)
        assertNull("all of Spain is not a place to come back to", camera.at)
        assertLooksAt(zaragoza, session(camera, opensAt = zaragoza))
    }

    @Test
    fun aRotationKeepsADraggedMapAndAnAppOpenedAgainDoesNot() {
        var clock = Instant.parse("2026-10-23T10:00:00Z")
        val saver = MapCamera.saver { clock }
        val dragged = MapCamera(spain, 7.0, following = false)
        @Suppress("UNCHECKED_CAST")
        val saved = with(saver) { SaverScope { true }.save(dragged) } as List<Double>
        val rotated = saver.restore(saved)!!
        assertEquals(spain, rotated.at)
        assertFalse(rotated.following)
        val differentProcess = saved.toMutableList().apply { this[4] = -1.0 }
        val reopened = saver.restore(differentProcess)!!
        assertNull(reopened.at)
        assertTrue(reopened.following)
        // Same process but recreated after a long absence (e.g. scheduled dark mode or rotation hours later).
        clock = clock.plusSeconds(601)
        val staleConfigChange = saver.restore(saved)!!
        assertNull(staleConfigChange.at)
        assertTrue(staleConfigChange.following)
        // Legacy 0.1.6 saved state has only four elements: never crash on upgrade.
        val legacy = MapCamera.saver.restore(saved.take(4))!!
        assertNull(legacy.at)
        assertTrue(legacy.following)
    }

    @Test
    fun aRotatedFollowingCameraStillMovesToANewerKnownPosition() {
        val oldPlace = Coordinate(37.98, -1.13)
        val camera = MapCamera(oldPlace, 14.0, following = true)
        val session = session(camera, opensAt = zaragoza)
        assertLooksAt(oldPlace, session)
        session.showKnownPosition(zaragoza)
        assertLooksAt(zaragoza, session)
    }

    @Test
    fun returningAfterALongAbsenceReEnablesFollowingEvenInTheSameProcess() {
        val t0 = Instant.parse("2026-10-23T10:00:00Z")
        val session = session()
        session.showPosition(fix(zaragoza))
        session.map.overlayManager.onScroll(null, null, 5f, 5f, session.map)
        assertFalse(session.camera.following)
        // Short app switch keeps the drag.
        session.onBackground(t0)
        session.onForeground(t0.plusSeconds(30))
        assertFalse(session.camera.following)
        // Long absence re-enables following and jumps to the next fix instead of animating across the map.
        session.onBackground(t0)
        session.onForeground(t0.plusSeconds(601))
        assertTrue(session.camera.following)
        val murcia = Coordinate(37.98, -1.13)
        session.showPosition(fix(murcia))
        assertFalse("first fix after a long absence jumps cleanly", session.map.isAnimating)
        assertLooksAt(murcia, session)
    }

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
