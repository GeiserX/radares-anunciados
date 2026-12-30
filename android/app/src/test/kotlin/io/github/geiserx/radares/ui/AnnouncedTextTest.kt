// SPDX-License-Identifier: GPL-3.0-or-later
//
// What Fuentes says of a source whose radars last a few days, in both languages.

package io.github.geiserx.radares.ui

import androidx.compose.ui.test.junit4.createComposeRule
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.time.LocalDate

@RunWith(RobolectricTestRunner::class)
class AnnouncedTextTest {
    @get:Rule val compose = createComposeRule()

    private val lastDay = LocalDate.parse("2026-12-27")

    private fun texts(vararg announced: Announced): List<String> {
        val texts = mutableListOf<String>()
        compose.setContent { announced.forEach { texts += announcedText(it) } }
        compose.waitForIdle()
        return texts
    }

    private val cases = arrayOf(Announced(0, 158, lastDay), Announced(3, 155, lastDay), Announced(1, 1, lastDay), Announced(2, 0, lastDay), Announced(0, 0, null))

    @Test
    @Config(qualifiers = "es")
    fun spanish() = assertEquals(
        listOf("0 activos hoy · último hasta 27 dic", "3 activos hoy · 155 históricos", "1 activo hoy · 1 histórico", "2 activos hoy", "0 activos hoy"),
        texts(*cases),
    )

    @Test
    @Config(qualifiers = "en")
    fun english() = assertEquals(
        listOf("0 active today · last valid Dec 27", "3 active today · 155 past", "1 active today · 1 past", "2 active today", "0 active today"),
        texts(*cases),
    )
}
