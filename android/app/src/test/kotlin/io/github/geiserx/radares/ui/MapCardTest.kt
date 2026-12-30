// SPDX-License-Identifier: GPL-3.0-or-later
//
// The card's words in each state, and the button that leads to the setting that fixes it.

package io.github.geiserx.radares.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import io.github.geiserx.radares.core.engine.DriveContent
import io.github.geiserx.radares.core.engine.DrivePhase
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.time.Instant

@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "es")
class MapCardTest {
    @get:Rule val compose = createComposeRule()

    @Test
    fun everyStateSaysWhatItIs() {
        val nearest = DriveContent(DrivePhase.WATCHING, "", "Radar fijo", "A-2 km 202,3", distanceMetres = 1240, limit = 90, updatedAt = Instant.EPOCH)
        var card by mutableStateOf<MapCard>(MapCard.Locating)
        val opened = mutableListOf<String>()
        compose.setContent { RadaresTheme { MapCardView(card, { opened += "app" }, { opened += "location" }) } }
        fun shows(state: MapCard, vararg texts: String) {
            card = state
            compose.waitForIdle()
            texts.forEach { compose.onNodeWithText(it).assertExists() }
        }
        shows(MapCard.Locating, "Buscando ubicación…")
        shows(MapCard.Nearest(nearest, driving = false, lastKnown = true), "Última ubicación conocida", "Radar fijo", "1,2 km")
        compose.onNodeWithText("Radar más cercano").assertDoesNotExist()
        shows(MapCard.NoneNearby(driving = false, lastKnown = true), "Sin radares en 5 km", "Última ubicación conocida")
        shows(MapCard.LoadingRadars, "Cargando radares…")
        shows(MapCard.NoneNearby(driving = false), "Sin radares en 5 km")
        shows(MapCard.NoneNearby(driving = true), "Sin radares en 5 km", "En viaje: vigilando los radares publicados.")
        shows(MapCard.Nearest(nearest, driving = false), "Radar más cercano", "Radar fijo", "1,2 km", "Límite 90")
        shows(MapCard.NoPermission, "Sin permiso de ubicación")
        compose.onNodeWithText("Abrir ajustes").performClick()
        shows(MapCard.LocationOff, "Ubicación desactivada")
        compose.onNodeWithText("Abrir ajustes").performClick()
        shows(MapCard.NoSignal, "Sin señal GPS aún — comprueba la precisión de ubicación o sal al exterior")
        compose.onNodeWithText("Abrir ajustes").performClick()
        assertEquals(listOf("app", "location", "location"), opened)
    }
}
