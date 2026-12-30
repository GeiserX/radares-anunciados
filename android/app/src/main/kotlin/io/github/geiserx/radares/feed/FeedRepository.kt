// SPDX-License-Identifier: GPL-3.0-or-later
//
// The decoded feed every part of the app reads (drive, map, Fuentes, car screen), and the one refresh path
// (SPEC 1): conditional GET, validation by the core, atomic replace, swap in memory, log. A failure keeps the old
// file and counts a failure; stale data never disables alerts. One download at a time.

package io.github.geiserx.radares.feed

import io.github.geiserx.radares.core.feed.FeedMeta
import io.github.geiserx.radares.core.feed.FeedRefreshPolicy
import io.github.geiserx.radares.core.feed.FeedValidation
import io.github.geiserx.radares.core.feed.FeedValidator
import io.github.geiserx.radares.core.feed.RadarStore
import io.github.geiserx.radares.health.AppEvents
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.io.IOException
import java.time.Instant

/** What one refresh did. `RETRY` is a failure that may pass by itself (no network, a server error). */
enum class RefreshResult { NOT_DUE, UNCHANGED, UPDATED, FAILED, RETRY }

class FeedRepository(
    private val files: FeedStore,
    private val client: FeedSource,
    private val events: AppEvents,
    private val clock: () -> Instant = Instant::now,
    /** The road sidecar, asked for each time the feed answered. */
    private val roads: RoadsStore? = null,
) {
    private val current = MutableStateFlow<RadarStore?>(null)
    private val lock = Any()

    /** The radars in memory; null until the first load. */
    val store: StateFlow<RadarStore?> = current.asStateFlow()

    /** Loads feed.geojson once per process (the caller copied the snapshot first). */
    fun loadIfNeeded(): RadarStore? {
        current.value?.let { return it }
        synchronized(lock) {
            current.value?.let { return it }
            val loaded = files.load()
            if (loaded == null) events.feedFailed("no readable feed on disk")
            current.value = loaded
            return loaded
        }
    }

    fun meta(): FeedMeta = files.readMeta()

    /**
     * Runs the first-launch snapshot copy under the same lock as the load and the refresh: the app start and the
     * refresh worker both call it, and two copies at once would race on feed.geojson.new.
     */
    fun <T> exclusive(block: () -> T): T = synchronized(lock) { block() }

    fun refreshIfNeeded(trigger: FeedRefreshPolicy.Trigger): Boolean = refreshIfDue(trigger) != RefreshResult.NOT_DUE

    /** `countFailure` false: a retry of the same run, which must not count as another failure in Estado. */
    fun refreshIfDue(trigger: FeedRefreshPolicy.Trigger, countFailure: Boolean = true): RefreshResult {
        if (!FeedRefreshPolicy.shouldRefresh(files.readMeta(), clock(), trigger)) return RefreshResult.NOT_DUE
        return download(countFailure)
    }

    /** One conditional GET; returns true when a new body was installed. */
    fun refresh(): Boolean = download(countFailure = true) == RefreshResult.UPDATED

    private fun download(countFailure: Boolean): RefreshResult {
        val result = downloadFeed(countFailure)
        // Outside the feed's lock, and only after an answer: whatever happens to the roads, the feed's result stands.
        if (result == RefreshResult.UPDATED || result == RefreshResult.UNCHANGED) roads?.refresh()
        return result
    }

    private fun downloadFeed(countFailure: Boolean): RefreshResult = synchronized(lock) {
        var meta = files.readMeta()
        val now = clock()
        // Without a feed on disk an ETag would get a 304 and nothing to keep.
        val etag = if (files.hasFeed()) meta.etag else null
        val fetched = try {
            client.fetch(etag)
        } catch (e: Exception) {
            fail(meta, "${e.javaClass.simpleName}: ${e.message}", now, countFailure)
            return@synchronized if (isTransient(e)) RefreshResult.RETRY else RefreshResult.FAILED
        }
        try {
            when (fetched) {
                FeedFetch.NotModified -> {
                    files.writeMeta(meta.copy(checkedAt = now, lastError = null, consecutiveFailures = 0))
                    events.feedChecked(etag, notModified = true)
                    RefreshResult.UNCHANGED
                }
                is FeedFetch.Updated -> when (val v = FeedValidator.validate(fetched.body)) {
                    is FeedValidation.Valid -> {
                        files.replace(v.feed.data)
                        current.value = RadarStore(v.feed.radars)
                        meta = FeedMeta(
                            etag = fetched.etag, lastModified = fetched.lastModified, fetchedAt = now, checkedAt = now,
                            featureCount = v.feed.radars.size, countsByKind = v.feed.countsByKind,
                        )
                        files.writeMeta(meta)
                        events.feedChecked(fetched.etag, notModified = false)
                        events.feedUpdated(v.feed.radars.size, fetched.etag)
                        RefreshResult.UPDATED
                    }
                    is FeedValidation.Invalid -> fail(meta, v.error.toString(), now, countFailure)
                }
            }
        } catch (e: Exception) {
            fail(meta, "${e.javaClass.simpleName}: ${e.message}", now, countFailure)
        }
    }

    private fun fail(meta: FeedMeta, message: String, now: Instant, count: Boolean): RefreshResult {
        files.writeMeta(meta.copy(checkedAt = now, lastError = message.take(300), consecutiveFailures = meta.consecutiveFailures + if (count) 1 else 0))
        events.feedFailed(message.take(300))
        return RefreshResult.FAILED
    }

    /** No network, a timeout, or a server that says to come back; a 404 stays a 404. */
    private fun isTransient(e: Exception): Boolean =
        if (e is FeedHttpException) e.status >= 500 || e.status == 408 || e.status == 429 else e is IOException
}
