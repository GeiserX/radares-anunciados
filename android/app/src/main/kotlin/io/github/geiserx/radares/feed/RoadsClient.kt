// SPDX-License-Identifier: GPL-3.0-or-later
//
// One conditional GET of the road sidecar: the FeedClient with its own URL and ETag. The file changes only when roads
// or radars change, so most refreshes end in a 304.

package io.github.geiserx.radares.feed

import io.github.geiserx.radares.core.Thresholds
import java.net.URL

class RoadsClient(url: URL = URL(ROADS_URL)) : FeedSource by FeedClient(url, maxBytes = Thresholds.roadsMaxBytes) {
    companion object {
        const val ROADS_URL = "https://geiserx.github.io/radares-anunciados-ha/roads.json"
    }
}
