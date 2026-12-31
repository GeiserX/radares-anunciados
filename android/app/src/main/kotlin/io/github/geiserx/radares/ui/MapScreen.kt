// SPDX-License-Identifier: GPL-3.0-or-later
//
// Mapa: OpenStreetMap raster tiles through osmdroid, the published radars in the visible part of the map coloured by
// kind like the iOS map (tap one for its source), the driver's position, and a card: what the drive warns about, else
// the nearest radar, else why there is none. The map follows the position until the driver moves it; "Centrar" follows
// again. The card is for a glance while the app happens to be open; the warnings never depend on it.
//
// OSM tile policy (https://operations.osmfoundation.org/policies/tiles/): a user agent that names the app and its
// repository, the visible attribution, osmdroid's own cache of tiles already viewed, and nothing else: no
// CacheManager, no prefetch, no offline download.

package io.github.geiserx.radares.ui

import android.content.Context
import android.content.Intent
import android.graphics.Canvas
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Point
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.LayerDrawable
import android.os.SystemClock
import android.provider.Settings
import android.view.MotionEvent
import android.view.ViewGroup
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import io.github.geiserx.radares.AppGraph
import io.github.geiserx.radares.BuildConfig
import io.github.geiserx.radares.R
import io.github.geiserx.radares.core.Thresholds
import io.github.geiserx.radares.core.engine.DriveContent
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Fix
import io.github.geiserx.radares.core.model.Kind
import io.github.geiserx.radares.core.phrasing.Phrasing
import io.github.geiserx.radares.drive.LocationAccess
import io.github.geiserx.radares.drive.WakeUps
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.withContext
import org.osmdroid.config.Configuration
import org.osmdroid.events.MapListener
import org.osmdroid.events.ScrollEvent
import org.osmdroid.events.ZoomEvent
import org.osmdroid.tileprovider.tilesource.TileSourcePolicy
import org.osmdroid.tileprovider.tilesource.XYTileSource
import org.osmdroid.util.GeoPoint
import org.osmdroid.views.CustomZoomButtonsController
import org.osmdroid.views.MapView
import org.osmdroid.views.Projection
import org.osmdroid.views.overlay.CopyrightOverlay
import org.osmdroid.views.overlay.FolderOverlay
import org.osmdroid.views.overlay.Marker
import org.osmdroid.views.overlay.Overlay
import org.osmdroid.views.overlay.Polyline
import org.osmdroid.views.overlay.TilesOverlay
import java.io.File
import java.time.Instant
import java.util.Locale

/** The app's user agent for tile requests, as the OSM tile policy asks. */
fun tileUserAgent(): String = "RadaresAnunciados/${BuildConfig.VERSION_NAME} (https://github.com/GeiserX/radares-anunciados)"

/** The standard OSM tiles with the ODbL attribution and the policy flags (no bulk, no prefetch). */
fun osmTiles(attribution: String) = XYTileSource(
    "Mapnik", 0, 19, 256, ".png", arrayOf("https://tile.openstreetmap.org/"), attribution,
    TileSourcePolicy(
        2,
        TileSourcePolicy.FLAG_NO_BULK or TileSourcePolicy.FLAG_NO_PREVENTIVE or
            TileSourcePolicy.FLAG_USER_AGENT_MEANINGFUL or TileSourcePolicy.FLAG_USER_AGENT_NORMALIZED,
    ),
)

/** The whole of Spain, where the map opens on a phone that has never had a position. */
private val SPAIN = Coordinate(40.2, -3.7)
private const val SPAIN_ZOOM = 6.0

/** Close enough to tell one road from the next. */
private const val STREET_ZOOM = 14.0

/** Returning after this long in the background re-enables following even when Android kept the process alive. */
internal const val RECENTRE_AFTER_MILLIS = 600_000L

/** Tells a rotation (same process) from an app opened again after Android ended it. */
private val PROCESS = System.nanoTime().toDouble()

/** Where the map looks; it survives a rotation. `at` is null until the map has shown a real place. */
class MapCamera(var at: Coordinate? = null, var zoom: Double = SPAIN_ZOOM, following: Boolean = true) {
    /** The map keeps the position in the middle until the driver moves it. */
    var following by mutableStateOf(following)

    companion object {
        val saver: Saver<MapCamera, Any> = saver()

        internal fun saver(elapsedRealtime: () -> Long = SystemClock::elapsedRealtime): Saver<MapCamera, Any> = listSaver(
            save = {
                listOf(
                    it.at?.latitude ?: Double.NaN,
                    it.at?.longitude ?: Double.NaN,
                    it.zoom,
                    if (it.following) 1.0 else 0.0,
                    PROCESS,
                    elapsedRealtime().toDouble(),
                )
            },
            restore = { saved ->
                // An app opened again (different process, legacy state, or config change after a long absence) starts at the position.
                if (saved.size < 6 || saved[4] != PROCESS) {
                    MapCamera()
                } else {
                    val savedAtMillis = saved[5].toLong()
                    if (elapsedRealtime() - savedAtMillis >= RECENTRE_AFTER_MILLIS) {
                        MapCamera()
                    } else {
                        val lat = saved[0]
                        val lon = saved[1]
                        MapCamera(if (lat.isNaN()) null else Coordinate(lat, lon), saved[2], saved[3] == 1.0)
                    }
                }
            },
        )
    }
}

/** The one map view and what is drawn on it. It outlives the Mapa tab, so a look at Estado does not reset it. */
class MapSession(context: Context, val camera: MapCamera, opensAt: Coordinate?) {
    val map: MapView
    val viewport = MutableStateFlow<MapBox?>(null)

    private val lines = FolderOverlay()

    /** The corridors' lines apart, to hide them all at once when zoomed out. */
    private val corridorLines = FolderOverlay()
    private val markers = FolderOverlay()
    private val puck = PuckOverlay(context.resources.displayMetrics.density) { release() }
    private val shown = HashMap<String, Drawn>()
    private val icons = HashMap<Kind, Drawable>()

    /** Before the first position the map shows an old place or all of Spain; the first one jumps, the rest glide. */
    private var centred = false

    /** The old place the map actually opened on or moved to; each one counts once. */
    private var known: Coordinate? = null

    /** Monotonic elapsedRealtime when the activity stopped; returning after a real absence re-enables following. */
    private var stoppedAtMillis: Long? = null

    /** `line` is every overlay of the line: its casing, itself, its end. */
    private class Drawn(val item: MapItem, val marker: Marker, val line: List<Overlay>)

    init {
        Configuration.getInstance().apply {
            userAgentValue = tileUserAgent()
            // App-private cache dirs: no storage permission, and Android may clear them.
            osmdroidBasePath = File(context.cacheDir, "osmdroid")
            osmdroidTileCache = File(context.cacheDir, "osmdroid/tiles")
        }
        if (camera.at == null && opensAt != null) {
            camera.at = opensAt
            camera.zoom = STREET_ZOOM
            known = opensAt
        }
        map = MapView(context).apply {
            // The view leaves the window with the tab and comes back with it; `close` is the real end.
            setDestroyMode(false)
            setTileSource(osmTiles(context.getString(R.string.map_attribution)))
            setMultiTouchControls(true)
            // The card covers the bottom, where the +/- buttons would sit; two fingers zoom.
            zoomController.setVisibility(CustomZoomButtonsController.Visibility.NEVER)
            // Dark map: the tiles' colours inverted, like the rest of the app.
            overlayManager.tilesOverlay.setColorFilter(TilesOverlay.INVERT_COLORS)
            overlays.add(corridorLines)
            overlays.add(lines)
            overlays.add(markers)
            overlays.add(puck)
            // At the top: the card must not cover the attribution.
            overlays.add(CopyrightOverlay(context).apply {
                setTextColor(android.graphics.Color.WHITE)
                setAlignBottom(false)
            })
            controller.setZoom(camera.zoom)
            controller.setCenter((camera.at ?: SPAIN).point())
            addMapListener(object : MapListener {
                override fun onScroll(event: ScrollEvent?): Boolean = false.also { moved() }
                override fun onZoom(event: ZoomEvent?): Boolean = false.also { moved() }
            })
            addOnFirstLayoutListener { _, _, _, _, _ -> moved() }
        }
        corridorLines.isEnabled = map.zoomLevelDouble >= CORRIDOR_LINE_ZOOM
    }

    private fun moved() {
        corridorLines.isEnabled = map.zoomLevelDouble >= CORRIDOR_LINE_ZOOM
        if (map.width == 0 || map.height == 0) return
        // All of Spain is not a place: kept as one, a rotation would open there instead of at the last known position.
        if (camera.at != null || !camera.following) camera.at = map.mapCenter.let { Coordinate(it.latitude, it.longitude) }
        camera.zoom = map.zoomLevelDouble
        viewport.value = map.boundingBox.let { MapBox(south = it.latSouth, north = it.latNorth, west = it.lonWest, east = it.lonEast) }
    }

    internal val showsDot get() = puck.fix != null

    /** Null when the position is too old to be "here": the dot goes and the map stays where it is. */
    fun showPosition(fix: Fix?) {
        puck.fix = fix
        if (fix != null && camera.following) centreOn(fix.coordinate) else map.postInvalidate()
    }

    /** Where the phone was last: the map goes there while there is no position, without a dot. */
    fun showKnownPosition(at: Coordinate?) {
        if (at == null || at == known) return
        known = at
        if (puck.fix == null && camera.following) jumpTo(at, streetZoom())
    }

    /** The finger wins: a glide still running would pull the map back under it. */
    private fun release() {
        camera.following = false
        map.controller.stopAnimation(false)
    }

    fun recentre() {
        camera.following = true
        val live = puck.fix
        if (live != null) centreOn(live.coordinate) else known?.let { jumpTo(it, streetZoom()) }
    }

    internal fun onBackground(nowMillis: Long = SystemClock.elapsedRealtime()) {
        stoppedAtMillis = nowMillis
    }

    internal fun onForeground(nowMillis: Long = SystemClock.elapsedRealtime()) {
        val since = stoppedAtMillis ?: return
        stoppedAtMillis = null
        if (nowMillis - since >= RECENTRE_AFTER_MILLIS) {
            camera.following = true
            centred = false
            (puck.fix?.coordinate ?: known)?.let { jumpTo(it, streetZoom()) }
        }
    }

    private fun centreOn(at: Coordinate) {
        val zoom = streetZoom()
        if (centred && zoom == camera.zoom) map.controller.animateTo(at.point()) else jumpTo(at, zoom)
        centred = true
        map.invalidate()
    }

    private fun streetZoom() = if (camera.zoom < STREET_ZOOM - 4) STREET_ZOOM else camera.zoom

    private fun jumpTo(at: Coordinate, zoom: Double) {
        map.controller.setZoom(zoom)
        // Before the first layout the map reports no movement, so the camera is told here.
        camera.at = at
        camera.zoom = zoom
        map.controller.setCenter(at.point())
        map.invalidate()
    }

    /** Only what changed is added or removed, so an open bubble stays open while the map moves. */
    fun showRadars(items: List<MapItem>, locale: Locale) {
        val wanted = items.associateBy { it.radar.id }
        shown.entries.removeAll { (id, drawn) ->
            // Equal data after a feed refresh keeps its marker; changed data draws a new one.
            (wanted[id] != drawn.item).also { gone ->
                if (gone) {
                    if (drawn.marker.isInfoWindowShown) drawn.marker.closeInfoWindow()
                    markers.remove(drawn.marker)
                    drawn.line.forEach(linesOf(drawn.item)::remove)
                }
            }
        }
        for ((id, item) in wanted) shown.getOrPut(id) { draw(item, locale) }
        map.invalidate()
    }

    private fun draw(item: MapItem, locale: Locale): Drawn {
        val radar = item.radar
        val marker = Marker(map).apply {
            position = item.at.point()
            title = Phrasing.kindTitle(radar, locale)
            snippet = Phrasing.body(radar, locale)
            subDescription = map.context.getString(R.string.marker_source, radar.attribution.ifEmpty { radar.source })
            icon = icons.getOrPut(radar.kind) { markerIcon(map.context, radar.kind) }
            setAnchor(Marker.ANCHOR_CENTER, Marker.ANCHOR_CENTER)
            setOnMarkerClickListener { tapped, _ ->
                // Reading a bubble: the map stays where it is.
                release()
                if (tapped.isInfoWindowShown) tapped.closeInfoWindow() else tapped.showInfoWindow()
                true
            }
        }
        val line = drawLine(item)
        markers.add(marker)
        line.forEach(linesOf(item)::add)
        return Drawn(item, marker, line)
    }

    private fun linesOf(item: MapItem) = if (item.isCorridor) corridorLines else lines

    private fun drawLine(item: MapItem): List<Overlay> {
        val style = lineStyle(item) ?: return emptyList()
        return item.lines.flatMap { drawPart(it, style) }
    }

    private fun drawPart(part: List<Coordinate>, style: LineStyle): List<Overlay> {
        val density = map.resources.displayMetrics.density
        val points = part.map { it.point() }
        fun stroke(color: Int, widthDp: Float) = Polyline().apply {
            setPoints(points)
            outlinePaint.color = color
            outlinePaint.strokeWidth = widthDp * density
            outlinePaint.strokeCap = Paint.Cap.ROUND
            outlinePaint.strokeJoin = Paint.Join.ROUND
        }
        val line = stroke(style.color, style.widthDp).apply {
            outlinePaint.alpha = style.alpha
            style.dashDp?.let { dash -> outlinePaint.pathEffect = DashPathEffect(FloatArray(dash.size) { dash[it] * density }, 0f) }
        }
        if (!style.ends) return listOf(line)
        val end = Marker(map).apply {
            position = points.last()
            icon = endDot(style.color, density)
            setAnchor(Marker.ANCHOR_CENTER, Marker.ANCHOR_CENTER)
            setInfoWindow(null)
            // The section's own marker has the words.
            setOnMarkerClickListener { _, _ -> false }
        }
        return listOf(stroke(CASING, style.widthDp + 2), line, end)
    }

    fun close() = map.onDetach()
}

/** Under a section's line, so it stands out from the roads of the dark map. */
private const val CASING = 0xAA000000.toInt()

/** Where a section ends: a plain dot, 10 dp across. */
private fun endDot(color: Int, density: Float): Drawable = GradientDrawable().apply {
    shape = GradientDrawable.OVAL
    setColor(color)
    setStroke(density.toInt(), CASING)
    setSize((10 * density).toInt(), (10 * density).toInt())
}

private fun Coordinate.point() = GeoPoint(latitude, longitude)

/** The driver: the accuracy circle, a blue dot with a white border, and a tip towards the heading while moving. */
private class PuckOverlay(private val density: Float, private val onDrag: () -> Unit) : Overlay() {
    var fix: Fix? = null

    private val halo = paint(0x330A84FF)
    private val blue = paint(0xFF0A84FF.toInt())
    private val white = paint(android.graphics.Color.WHITE)
    private val tip = Path().apply {
        moveTo(0f, -19 * density)
        lineTo(7 * density, -8 * density)
        lineTo(-7 * density, -8 * density)
        close()
    }
    private val at = Point()

    private fun paint(color: Int) = Paint(Paint.ANTI_ALIAS_FLAG).also { it.color = color }

    override fun draw(canvas: Canvas, projection: Projection) {
        val fix = fix ?: return
        projection.toPixels(fix.coordinate.point(), at)
        val x = at.x.toFloat()
        val y = at.y.toFloat()
        canvas.drawCircle(x, y, projection.metersToPixels(fix.horizontalAccuracy.toFloat(), fix.coordinate.latitude, projection.zoomLevel), halo)
        val course = fix.course
        if (course != null && (fix.speed ?: 0.0) >= Thresholds.courseMinSpeedMps) {
            canvas.save()
            canvas.translate(x, y)
            canvas.rotate(course.toFloat())
            canvas.drawPath(tip, blue)
            canvas.restore()
        }
        canvas.drawCircle(x, y, 10 * density, white)
        canvas.drawCircle(x, y, 7 * density, blue)
    }

    /** Only a finger gets here, never the map's own movement. */
    override fun onScroll(e1: MotionEvent?, e2: MotionEvent?, dx: Float, dy: Float, map: MapView?): Boolean {
        onDrag()
        return false
    }
}

/** The map for as long as the tabs are on screen, whichever of them shows. */
@Composable
fun rememberMapSession(graph: AppGraph): MapSession {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val camera = rememberSaveable(saver = MapCamera.saver) { MapCamera() }
    val session = remember {
        MapSession(context, camera, opensAt = graph.location.lastKnown.value ?: WakeUps.parkedPosition(context))
    }
    DisposableEffect(session, lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_STOP -> session.onBackground()
                Lifecycle.Event.ON_START -> session.onForeground()
                else -> Unit
            }
        }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            session.close()
        }
    }
    return session
}

@Composable
fun MapScreen(graph: AppGraph, session: MapSession, clock: () -> Instant = Instant::now) {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val locale = LocalConfiguration.current.locales[0]
    val day by remember(clock) { madridDays(clock) }.collectAsStateWithLifecycle(null)
    val snapshot by graph.snapshot.collectAsState()
    val store by graph.feed.store.collectAsState()
    val roadGeometry by graph.roads.roads.collectAsState()
    val driveOn by graph.driveOn.collectAsState()
    val foreground by graph.location.fix.collectAsState()
    val lastKnown by graph.location.lastKnown.collectAsState()
    var access by remember { mutableStateOf(LocationAccess.of(context)) }
    var locatingTimedOut by remember { mutableStateOf(false) }
    val me = listOfNotNull(snapshot?.lastFix, foreground).maxByOrNull { it.timestamp }

    LifecycleResumeEffect(session) {
        session.map.onResume()
        onPauseOrDispose { session.map.onPause() }
    }

    // The drive service has its own fixes; the map asks for some only while it is in front and no drive runs. The
    // access is read again every two seconds: the quick settings switch location off without pausing the app.
    LaunchedEffect(lifecycle, driveOn) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            var started = false
            try {
                while (true) {
                    access = LocationAccess.of(context)
                    val wanted = access == LocationAccess.READY && !driveOn
                    if (wanted && !started) {
                        started = graph.location.start()
                    } else if (!wanted && started) {
                        graph.location.stop()
                        started = false
                    }
                    delay(2000)
                }
            } finally {
                graph.location.stop()
            }
        }
    }

    // Counted only while the map is in front: a phone back from the pocket has only just started to look.
    LaunchedEffect(lifecycle, me == null, access) {
        locatingTimedOut = false
        if (me != null || access != LocationAccess.READY) return@LaunchedEffect
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            locatingTimedOut = false
            delay(LOCATING_TIMEOUT_MILLIS)
            locatingTimedOut = true
        }
    }

    LaunchedEffect(session, me) { session.showPosition(me) }
    // The phone's cached location often arrives after the map has opened.
    LaunchedEffect(session, lastKnown) { session.showKnownPosition(lastKnown) }

    // At most four times a second, however fast the finger moves; the last position always counts (conflate).
    // A new day in Madrid draws again too: an announcement may start or end with nothing else changed.
    LaunchedEffect(session, locale, day) {
        combine(session.viewport, graph.feed.store, graph.roads.roads, ::Triple).conflate().collect { (box, radars, roads) ->
            if (box == null || radars == null) return@collect
            val visible = withContext(Dispatchers.Default) { visibleItems(radars, box, clock()) { roads?.line(it)?.vertices } }
            session.showRadars(visible, locale)
            delay(250)
        }
    }

    Box(Modifier.fillMaxSize()) {
        AndroidView(
            factory = { session.map.also { (it.parent as? ViewGroup)?.removeView(it) } },
            modifier = Modifier.fillMaxSize(),
        )
        Column(
            Modifier.align(Alignment.BottomCenter).padding(12.dp),
            horizontalAlignment = Alignment.End,
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            if (!session.camera.following && (me != null || lastKnown != null)) {
                ExtendedFloatingActionButton(onClick = session::recentre) { Text(stringResource(R.string.map_recenter)) }
            }
            MapCardView(
                remember(access, snapshot, me, store, locale, lastKnown, locatingTimedOut, day, roadGeometry) {
                    mapCard(access, snapshot, me?.coordinate, store, clock(), locale, lastKnown, locatingTimedOut, roadGeometry)
                },
                onAppSettings = { openAppSettings(context) },
                onLocationSettings = { context.startActivity(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS)) },
            )
        }
    }
}

/** The marker's colour and glyph per kind, the same as the iOS map: red camera, orange road, blue car, purple
 *  truck, grey question mark. Colours are iOS's dark-mode system colours. */
internal fun markerStyle(kind: Kind): Pair<Int, Int> = when (kind) {
    Kind.FIXED -> 0xFFFF453A.toInt() to R.drawable.ic_stat_radar
    Kind.SECTION, Kind.STRETCH -> 0xFFFF9F0A.toInt() to R.drawable.ic_marker_road
    Kind.MOBILE_ANNOUNCED, Kind.MOBILE_RECURRING -> 0xFF0A84FF.toInt() to R.drawable.ic_marker_car
    Kind.TRAILER -> 0xFFBF5AF2.toInt() to R.drawable.ic_marker_truck
    Kind.REPORTED -> 0xFF8E8E93.toInt() to R.drawable.ic_marker_question
}

/** A filled disc in the kind's colour with a white rim and the white glyph inside, 30 dp across. */
private fun markerIcon(context: Context, kind: Kind): Drawable {
    val (color, glyph) = markerStyle(kind)
    val density = context.resources.displayMetrics.density
    val size = (30 * density).toInt()
    val disc = GradientDrawable().apply {
        shape = GradientDrawable.OVAL
        setColor(color)
        setStroke((2 * density).toInt(), android.graphics.Color.WHITE)
        setSize(size, size)
    }
    // The layer's intrinsic size is the glyph's size plus its insets, so the 24 dp glyph is sized down to fit
    // inside 30 dp; left at 24 dp it would make the marker 38 dp.
    val inset = (7 * density).toInt()
    val glyphSize = size - 2 * inset
    return LayerDrawable(arrayOf(disc, ContextCompat.getDrawable(context, glyph)!!)).apply {
        setLayerSize(1, glyphSize, glyphSize)
        setLayerInset(1, inset, inset, inset, inset)
    }
}

/** The card in each of its states; the ones that a setting fixes carry the way to it. */
@Composable
fun MapCardView(card: MapCard, onAppSettings: () -> Unit, onLocationSettings: () -> Unit) {
    val radiusKm = (Thresholds.mapRadiusM / 1000).toInt()
    val openSettings = stringResource(R.string.onb_open_settings)
    when (card) {
        is MapCard.Drive -> RadarCard(card.content)
        is MapCard.Nearest -> RadarCard(
            card.content,
            label = stringResource(
                when {
                    card.lastKnown -> R.string.map_last_known
                    card.driving -> R.string.map_driving_nearest
                    else -> R.string.map_nearest
                },
            ),
        )
        is MapCard.NoneNearby -> MessageCard(
            stringResource(R.string.map_none_nearby, radiusKm),
            if (card.lastKnown) stringResource(R.string.map_last_known) else if (card.driving) stringResource(R.string.map_driving) else null,
        )
        MapCard.NoPermission -> MessageCard(stringResource(R.string.map_no_permission), stringResource(R.string.map_no_permission_body), openSettings, onAppSettings)
        MapCard.LocationOff -> MessageCard(stringResource(R.string.map_location_off), stringResource(R.string.map_location_off_body), openSettings, onLocationSettings)
        MapCard.Locating -> MessageCard(stringResource(R.string.map_locating))
        MapCard.NoSignal -> MessageCard(stringResource(R.string.map_no_signal), action = openSettings, onAction = onLocationSettings)
        MapCard.LoadingRadars -> MessageCard(stringResource(R.string.map_loading))
    }
}

@Composable
private fun MessageCard(title: String, body: String? = null, action: String? = null, onAction: () -> Unit = {}) = CardFrame {
    Text(title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
    if (body != null) Text(body, style = MaterialTheme.typography.bodyMedium)
    if (action != null) TextButton(onClick = onAction) { Text(action) }
}

@Composable
private fun CardFrame(content: @Composable () -> Unit) {
    Card(
        modifier = Modifier.fillMaxWidth(),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surface.copy(alpha = 0.92f)),
    ) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) { content() }
    }
}

/** Metres up close, kilometres with one decimal from 1 km. */
@Composable
private fun distanceText(metres: Int, locale: Locale): String =
    if (metres < 1000) stringResource(R.string.card_distance, metres)
    else stringResource(R.string.card_distance_km, Phrasing.formatKm(metres / 1000.0, locale))

@Composable
fun RadarCard(content: DriveContent, label: String? = null) {
    val locale = LocalConfiguration.current.locales[0]
    CardFrame {
        if (label != null) Text(label, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(content.title, Modifier.weight(1f, fill = false), style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
            content.distanceMetres?.let { Text(distanceText(it, locale), style = MaterialTheme.typography.titleLarge) }
        }
        if (content.subtitle.isNotEmpty()) Text(content.subtitle, style = MaterialTheme.typography.bodyLarge)
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            content.limit?.let { Text(stringResource(R.string.card_limit, it), color = Amber) }
            if (content.opposite) Text(stringResource(R.string.card_opposite), color = MaterialTheme.colorScheme.onSurfaceVariant)
            content.stretchRemainingMetres?.let {
                Text(stringResource(R.string.card_remaining, Phrasing.lengthText(it.toDouble(), locale)))
            }
            content.avgKmh?.let { Text(stringResource(R.string.card_average, it)) }
        }
    }
}
