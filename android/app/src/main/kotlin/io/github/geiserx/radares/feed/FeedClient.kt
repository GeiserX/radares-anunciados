// SPDX-License-Identifier: GPL-3.0-or-later
//
// One conditional GET of the public feed (SPEC 1): If-None-Match, a 15 s timeout, cellular allowed. Nothing but the
// request itself leaves the phone: no identifier, no position.

package io.github.geiserx.radares.feed

import io.github.geiserx.radares.core.Thresholds
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL

sealed class FeedFetch {
    data object NotModified : FeedFetch()
    class Updated(val body: ByteArray, val etag: String?, val lastModified: String?) : FeedFetch()
}

/** The one GET the repository needs; a fake in tests. */
fun interface FeedSource {
    fun fetch(ifNoneMatch: String?): FeedFetch
}

class FeedHttpException(val status: Int) : IOException("HTTP $status")

class FeedClient(
    private val url: URL = URL(FEED_URL),
    private val timeoutMs: Int = (Thresholds.feedTimeoutSeconds * 1000).toInt(),
    private val maxBytes: Int? = null,
) : FeedSource {
    override fun fetch(ifNoneMatch: String?): FeedFetch {
        val connection = url.openConnection() as HttpURLConnection
        try {
            connection.requestMethod = "GET"
            connection.connectTimeout = timeoutMs
            connection.readTimeout = timeoutMs
            connection.useCaches = false
            connection.instanceFollowRedirects = true
            connection.setRequestProperty("Accept", "application/geo+json, application/json")
            if (!ifNoneMatch.isNullOrEmpty()) connection.setRequestProperty("If-None-Match", ifNoneMatch)
            return when (val status = connection.responseCode) {
                HttpURLConnection.HTTP_NOT_MODIFIED -> FeedFetch.NotModified
                HttpURLConnection.HTTP_OK -> FeedFetch.Updated(
                    connection.inputStream.use(::readBody),
                    connection.getHeaderField("ETag"),
                    connection.getHeaderField("Last-Modified"),
                )
                else -> throw FeedHttpException(status)
            }
        } finally {
            connection.disconnect()
        }
    }

    private fun readBody(input: InputStream): ByteArray {
        val limit = maxBytes ?: return input.readBytes()
        val body = ByteArrayOutputStream()
        val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
        while (true) {
            val remaining = limit - body.size()
            val count = input.read(buffer, 0, minOf(buffer.size, remaining + 1))
            if (count < 0) return body.toByteArray()
            if (count > remaining) throw IOException("Response exceeds $limit bytes")
            body.write(buffer, 0, count)
        }
    }

    companion object {
        const val FEED_URL = "https://geiserx.github.io/radares-anunciados-ha/feed.geojson"
    }
}
