// SPDX-License-Identifier: GPL-3.0-or-later
//
// Fuentes (SPEC 11): every source in the feed with its attributions verbatim, its link and its count (for announced
// radars, how many warn today); the licences; the Google Play services dependency; the legal line.

package io.github.geiserx.radares.ui

import android.content.Intent
import androidx.core.net.toUri
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import io.github.geiserx.radares.AppGraph
import io.github.geiserx.radares.R
import io.github.geiserx.radares.core.feed.FeedDecoder
import io.github.geiserx.radares.core.feed.SourceNames
import io.github.geiserx.radares.core.feed.isAlertable
import io.github.geiserx.radares.core.model.Kind
import io.github.geiserx.radares.core.model.Radar
import io.github.geiserx.radares.core.phrasing.Phrasing
import java.time.Instant
import java.time.LocalDate
import java.time.format.DateTimeFormatter

/**
 * The announced radars of a source, which last a few days each: the ones that warn today, the ones that are over, and the
 * last day any of them covers. The file keeps the old ones, so their total says nothing about today.
 */
data class Announced(val active: Int, val past: Int, val lastDay: LocalDate?)

/** One row per source with its total count and each distinct attribution once, the most radars first. `announced` is null without any. */
data class SourceRow(val source: String, val attributions: List<String>, val url: String?, val count: Int, val announced: Announced? = null)

fun sourceRows(radars: List<Radar>, now: Instant): List<SourceRow> =
    radars.groupBy { it.source }
        .map { (source, list) ->
            val attributions = list.groupingBy { it.attribution }.eachCount().entries
                .sortedWith(compareByDescending<Map.Entry<String, Int>> { it.value }.thenBy { it.key })
                .map { it.key }
            SourceRow(source, attributions, list.firstNotNullOfOrNull { it.url }, list.size, announced(list, now))
        }
        .sortedWith(compareByDescending<SourceRow> { it.count }.thenBy { it.source })

private fun announced(radars: List<Radar>, now: Instant): Announced? {
    val announced = radars.filter { it.kind == Kind.MOBILE_ANNOUNCED }
    if (announced.isEmpty()) return null
    val today = FeedDecoder.madridDay(now)
    val lastDays = announced.mapNotNull { radar -> (radar.validTo ?: radar.validFrom)?.let(FeedDecoder::madridDay) }
    return Announced(announced.count { it.isAlertable(now) }, lastDays.count { it < today }, lastDays.maxOrNull())
}

/** "3 activos hoy · 155 históricos", or "0 activos hoy · último hasta 27 dic". */
@Composable
internal fun announcedText(announced: Announced): String {
    val locale = LocalConfiguration.current.locales[0]
    val active = pluralStringResource(R.plurals.sources_active, announced.active, announced.active)
    val rest = when {
        announced.active == 0 -> announced.lastDay?.let {
            val pattern = if (Phrasing.isEnglish(locale)) "MMM d" else "d MMM"
            stringResource(R.string.sources_last_day, DateTimeFormatter.ofPattern(pattern, locale).format(it))
        }
        announced.past > 0 -> pluralStringResource(R.plurals.sources_past, announced.past, announced.past)
        else -> null
    }
    return listOfNotNull(active, rest).joinToString(" · ")
}

@Composable
fun FuentesScreen(graph: AppGraph) {
    val store by graph.feed.store.collectAsState()
    // A new day in Madrid ends some announcements and starts others.
    val day by remember { madridDays() }.collectAsStateWithLifecycle(null)
    val rows = remember(store, day) { sourceRows(store?.all.orEmpty(), Instant.now()) }
    LazyColumn(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        item { Header(stringResource(R.string.sources_header)) }
        items(rows, key = { it.source }) { row ->
            Column(Modifier.padding(vertical = 4.dp)) {
                Row(Modifier.fillMaxWidth()) {
                    Text(SourceNames.displayName(row.source), style = MaterialTheme.typography.titleMedium, modifier = Modifier.weight(1f))
                    if (row.announced == null) {
                        Text(pluralStringResource(R.plurals.sources_count, row.count, row.count), color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
                // On its own line: next to a long name it would leave no room for either.
                row.announced?.let { Text(announcedText(it), color = MaterialTheme.colorScheme.onSurfaceVariant) }
                row.attributions.forEach { Text(it, style = MaterialTheme.typography.bodyMedium) }
                row.url?.let { Link(it.toUri().host ?: it, it) }
            }
            HorizontalDivider()
        }
        item { Text(stringResource(R.string.sources_footer), style = MaterialTheme.typography.bodySmall) }
        item { Header(stringResource(R.string.sources_licences)) }
        item {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(stringResource(R.string.sources_odbl))
                Text(stringResource(R.string.sources_osm))
                Text(stringResource(R.string.sources_dgt))
                Text(stringResource(R.string.sources_app))
                Link("github.com/GeiserX/radares-anunciados", "https://github.com/GeiserX/radares-anunciados")
                Link(stringResource(R.string.sources_feed_repo), "https://github.com/GeiserX/radares-anunciados-ha")
                Text(stringResource(R.string.sources_play), style = MaterialTheme.typography.bodySmall)
                Text(stringResource(R.string.sources_legal), style = MaterialTheme.typography.bodySmall)
            }
        }
    }
}

@Composable
private fun Header(text: String) =
    Text(text, style = MaterialTheme.typography.titleLarge, modifier = Modifier.padding(top = 16.dp, bottom = 4.dp))

@Composable
private fun Link(label: String, url: String) {
    val context = LocalContext.current
    Text(
        label,
        color = MaterialTheme.colorScheme.secondary,
        modifier = Modifier.clickable { context.startActivity(Intent(Intent.ACTION_VIEW, url.toUri())) },
    )
}
