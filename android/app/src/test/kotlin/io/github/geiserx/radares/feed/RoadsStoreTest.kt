// SPDX-License-Identifier: GPL-3.0-or-later

package io.github.geiserx.radares.feed

import io.github.geiserx.radares.Fixtures
import io.github.geiserx.radares.core.feed.FeedMeta
import io.github.geiserx.radares.core.feed.RadarStore
import io.github.geiserx.radares.core.model.Kind
import io.github.geiserx.radares.health.AppEvents
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertSame
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File
import java.io.IOException
import java.time.Instant

class RoadsStoreTest {
    @TempDir lateinit var dir: File

    private val snapshot by lazy { File(Fixtures.snapshotDir, "roads-snapshot.json").readBytes() }
    private val now = Instant.parse("2026-12-30T10:00:00Z")
    private val rows = mutableListOf<String>()
    private val events = object : AppEvents {
        override fun roadsChecked(etag: String?, notModified: Boolean) { rows += "checked $etag $notModified" }
        override fun roadsUpdated(count: Int, etag: String?) { rows += "updated $etag" }
        override fun roadsFailed(error: String) { rows += "failed" }
    }

    /** A valid file that is not the snapshot. */
    private val newer by lazy { snapshot.decodeToString().replaceFirst("\"version\":1", "\"version\": 1").toByteArray() }

    private var asked: String? = "unset"
    private var answer: () -> FeedFetch = { FeedFetch.NotModified }

    private fun store() = RoadsStore(dir, { etag -> asked = etag; answer() }, events, { snapshot.inputStream() }, { now })

    @Test
    fun theBundledRoadsCoverTheBundledStretches() {
        val store = store()
        assertNull(store.roads.value)
        val roads = store.loadIfNeeded()!!
        assertSame(roads, store.roads.value)
        assertArrayEquals(snapshot, store.file.readBytes())
        val stretches = RadarStore.load(File(Fixtures.snapshotDir, "feed-snapshot.geojson").readBytes()).all.filter { it.kind == Kind.STRETCH }
        val known = stretches.count { roads.line(it.id) != null }
        assertTrue(known > stretches.size * 3 / 4, "$known of ${stretches.size}")
    }

    @Test
    fun aDownloadIsKeptWithItsEtagAndSurvivesTheProcess() {
        val store = store()
        answer = { FeedFetch.Updated(newer, "\"v2\"", null) }
        store.refresh()
        assertNull(asked, "the snapshot has no ETag")
        assertArrayEquals(newer, store.file.readBytes())
        assertEquals(now, store.meta().fetchedAt)

        val restarted = store()
        assertNotNull(restarted.loadIfNeeded())
        assertArrayEquals(newer, restarted.file.readBytes(), "the snapshot does not replace a download")
        answer = { FeedFetch.NotModified }
        restarted.refresh()
        assertEquals("\"v2\"", asked)
        assertEquals(listOf("checked \"v2\" false", "updated \"v2\"", "checked \"v2\" true"), rows)
        assertEquals(emptyList<String>(), dir.list().orEmpty().filter { it.endsWith(".new") })
    }

    @Test
    fun aRefusedOrFailedDownloadKeepsTheOldRoads() {
        val store = store()
        answer = { FeedFetch.Updated(newer, "\"v2\"", null) }
        store.refresh()
        val roads = store.roads.value
        rows.clear()
        for (bad in listOf<() -> FeedFetch>(
            { FeedFetch.Updated(File(Fixtures.dir, "roads-sample.json").readBytes(), "\"few\"", null) },
            { FeedFetch.Updated("<html>".toByteArray(), "\"html\"", null) },
            { throw FeedHttpException(404) },
            { throw IOException("offline") },
        )) {
            answer = bad
            store.refresh()
            assertSame(roads, store.roads.value)
            assertArrayEquals(newer, store.file.readBytes())
            assertEquals("\"v2\"", store.meta().etag)
        }
        assertEquals(List(4) { "failed" }, rows)
    }

    @Test
    fun unreadableRoadMetadataKeepsTheRoadsAndTheSuccessfulFeedResult() {
        val store = store()
        val original = store.loadIfNeeded()!!
        val repo = FeedRepository(FeedStore(dir), { FeedFetch.NotModified }, events, { now }, store)
        val meta = File(dir, "roads.meta.json")
        answer = { FeedFetch.Updated(newer, "v2", null) }
        fun checkFailure() {
            rows.clear()
            assertEquals(RefreshResult.UNCHANGED, repo.refreshIfDue(io.github.geiserx.radares.core.feed.FeedRefreshPolicy.Trigger.MANUAL))
            assertEquals(listOf("failed"), rows)
            assertEquals("unset", asked)
            assertSame(original, store.roads.value)
            assertArrayEquals(snapshot, store.file.readBytes())
        }
        assertTrue(meta.mkdir()) // Reading a directory fails even when the tests run as root.
        checkFailure()
        assertTrue(meta.delete())
        meta.writeText("{")
        checkFailure()
        store.refresh()
        assertArrayEquals(newer, store.file.readBytes(), "the next refresh can recover")
    }

    @Test
    fun aBrokenFileGivesWayToTheSnapshotAndForgetsItsEtag() {
        File(dir, "roads.json").writeText("{\"version\":1")
        File(dir, "roads.meta.json").writeText(FeedMeta(etag = "\"v2\"").encode())
        val store = store()
        assertNotNull(store.loadIfNeeded())
        assertArrayEquals(snapshot, store.file.readBytes())
        store.refresh()
        assertNull(asked, "a 304 for the broken body would keep the snapshot for good")
    }

    @Test
    fun theRoadsAreAskedForOnlyAfterTheFeedAnsweredAndNeverChangeItsResult() {
        val files = FeedStore(dir)
        files.copySnapshotIfNeeded({ File(Fixtures.snapshotDir, "feed-snapshot.geojson").inputStream() }, { null })
        var calls = 0
        answer = { calls++; throw IOException("offline") }
        var feed: () -> FeedFetch = { throw IOException("offline") }
        val repo = FeedRepository(files, { feed() }, object : AppEvents {}, { now }, store())
        repo.refresh()
        assertEquals(0, calls)
        feed = { FeedFetch.NotModified }
        assertEquals(RefreshResult.UNCHANGED, repo.refreshIfDue(io.github.geiserx.radares.core.feed.FeedRefreshPolicy.Trigger.MANUAL))
        assertEquals(1, calls)
        assertEquals(0, repo.meta().consecutiveFailures)
        assertNull(repo.meta().lastError)
    }
}
