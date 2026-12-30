// SPDX-License-Identifier: GPL-3.0-or-later
//
// The road sidecar: filesDir/roads.json, its ETag and dates in roads.meta.json, and the decoded roads in memory. Asked
// for after the feed answered. It never touches the feed's health: without roads the map draws markers and no lines,
// and the warnings do not use it. No backup file: the bundled snapshot stands in for a missing or broken one.

package io.github.geiserx.radares.feed

import io.github.geiserx.radares.core.feed.FeedMeta
import io.github.geiserx.radares.core.roads.RoadGeometry
import io.github.geiserx.radares.core.roads.RoadsValidation
import io.github.geiserx.radares.core.roads.RoadsValidator
import io.github.geiserx.radares.health.AppEvents
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.time.Instant

class RoadsStore(
    private val dir: File,
    private val client: FeedSource,
    private val events: AppEvents,
    /** The bundled roads-snapshot.json. */
    private val snapshot: () -> InputStream,
    private val clock: () -> Instant = Instant::now,
) {
    val file = File(dir, "roads.json")
    private val metaFile = File(dir, "roads.meta.json")
    private val current = MutableStateFlow<RoadGeometry?>(null)
    private val lock = Any()

    /** The roads in memory; null until the first load. */
    val roads: StateFlow<RoadGeometry?> = current.asStateFlow()

    /** The file on disk, else the bundled snapshot, once per process. Never on the main thread: it decodes 800 KB. */
    fun loadIfNeeded(): RoadGeometry? = synchronized(lock) {
        current.value ?: (fromDisk() ?: fromSnapshot()).also { current.value = it }
    }

    private fun fromDisk(): RoadGeometry? {
        if (!file.isFile) return null
        return runCatching { read(file.readBytes()) }.onFailure { events.roadsFailed("decode: ${it.message}".take(300)) }.getOrNull()
    }

    private fun fromSnapshot(): RoadGeometry? = runCatching {
        val body = snapshot().use { it.readBytes() }
        read(body).also {
            // An ETag of another body would answer 304 and keep the snapshot for good.
            metaFile.delete()
            // A full disk costs the copy, not the roads in memory.
            try {
                replace(body)
            } catch (e: IOException) {
                events.roadsFailed("snapshot copy: ${e.message}".take(300))
            }
        }
    }.onFailure { events.roadsFailed("snapshot: ${it.message}".take(300)) }.getOrNull()

    private fun read(body: ByteArray): RoadGeometry = when (val v = RoadsValidator.validate(body)) {
        is RoadsValidation.Valid -> v.roads
        is RoadsValidation.Invalid -> throw IOException(v.error.toString())
    }

    /** One conditional GET, validated, replaced on disk, then in memory. Any failure keeps the old roads. */
    fun refresh() {
        loadIfNeeded()
        synchronized(lock) {
            var meta = FeedMeta()
            val now = clock()
            try {
                meta = meta()
                val etag = if (file.isFile) meta.etag else null
                when (val fetched = client.fetch(etag)) {
                    FeedFetch.NotModified -> {
                        writeMeta(meta.copy(checkedAt = now, lastError = null))
                        events.roadsChecked(etag, notModified = true)
                    }
                    is FeedFetch.Updated -> {
                        val roads = read(fetched.body)
                        replace(fetched.body)
                        current.value = roads
                        writeMeta(FeedMeta(etag = fetched.etag, lastModified = fetched.lastModified, fetchedAt = now, checkedAt = now, featureCount = roads.count))
                        events.roadsChecked(fetched.etag, notModified = false)
                        events.roadsUpdated(roads.count, fetched.etag)
                    }
                }
            } catch (e: Exception) {
                val message = "${e.javaClass.simpleName}: ${e.message}".take(300)
                events.roadsFailed(message)
                runCatching { writeMeta(meta.copy(checkedAt = now, lastError = message)) }
            }
        }
    }

    fun meta(): FeedMeta = if (metaFile.exists()) FeedMeta.decodeOrThrow(metaFile.readText()) else FeedMeta()

    private fun writeMeta(meta: FeedMeta) = swapIn(metaFile, meta.encode().toByteArray())

    private fun replace(body: ByteArray) = swapIn(file, body)

    /** Written beside, then renamed over the old file: a reader sees one of the two, never half of one. */
    private fun swapIn(target: File, body: ByteArray) {
        dir.mkdirs()
        val incoming = File(dir, "${target.name}.new")
        incoming.writeBytes(body)
        if (!incoming.renameTo(target)) throw IOException("could not move ${target.name} into place")
    }
}
