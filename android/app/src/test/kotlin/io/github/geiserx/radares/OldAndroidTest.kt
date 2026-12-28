// SPDX-License-Identifier: GPL-3.0-or-later
//
// Android 8.0 to 9, where the background location and the physical activity are not permissions of their own: the
// wake-ups register, the drive service starts, Estado reads the real state and onboarding asks only for what exists.
// The last tests hold Android 10 and later to its own permissions.

package io.github.geiserx.radares

import android.Manifest
import android.app.Service
import android.content.Intent
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ApplicationProvider
import androidx.work.testing.WorkManagerTestInitHelper
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.drive.BootReceiver
import io.github.geiserx.radares.drive.DriveService
import io.github.geiserx.radares.drive.Wake
import io.github.geiserx.radares.drive.WakePermissions
import io.github.geiserx.radares.drive.WakeUps
import io.github.geiserx.radares.health.HealthAction
import io.github.geiserx.radares.health.HealthCollector
import io.github.geiserx.radares.health.HealthIds
import io.github.geiserx.radares.health.HealthStatus
import io.github.geiserx.radares.health.healthReport
import io.github.geiserx.radares.ui.Onboarding
import io.github.geiserx.radares.ui.OnboardingStep
import io.github.geiserx.radares.ui.RadaresTheme
import io.github.geiserx.radares.ui.onboardingSteps
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

private const val DENIED = "permission denied"

/** The real application; Robolectric does not run the startup provider that starts WorkManager on a phone. */
class TestRadaresApp : RadaresApp() {
    override fun onCreate() {
        WorkManagerTestInitHelper.initializeTestWorkManager(this)
        super.onCreate()
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [26, 28], application = TestRadaresApp::class, qualifiers = "es")
class OldAndroidTest {
    @get:Rule val compose = createComposeRule()

    private val app: RadaresApp = ApplicationProvider.getApplicationContext()

    private fun grant(vararg permissions: String) = shadowOf(app).grantPermissions(*permissions)

    private fun grantLocation() = grant(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)

    private fun result(key: String) = WakeUps.prefs(app).getString(key, null)

    @Test
    fun theTransitionsRegisterWithThePlayServicesPermission() {
        shadowOf(app).denyPermissions(WakePermissions.PLAY_ACTIVITY_RECOGNITION)
        WakeUps.registerTransitions(app)
        assertEquals(DENIED, result(WakeUps.KEY_TRANSITIONS_RESULT))
        grant(WakePermissions.PLAY_ACTIVITY_RECOGNITION)
        WakeUps.prefs(app).edit().clear().commit()
        WakeUps.registerTransitions(app)
        assertNotEquals(DENIED, result(WakeUps.KEY_TRANSITIONS_RESULT))
    }

    @Test
    fun theParkedFenceNeedsOnlyTheLocationPermission() {
        val madrid = Coordinate(40.4, -3.7)
        WakeUps.armFence(app, madrid)
        assertEquals(DENIED, result(WakeUps.KEY_FENCE_RESULT))
        grantLocation()
        WakeUps.armFence(app, madrid)
        assertNotEquals(DENIED, result(WakeUps.KEY_FENCE_RESULT))
    }

    @Test
    fun aRebootRegistersBothWakeUpsAgain() {
        grantLocation()
        grant(WakePermissions.PLAY_ACTIVITY_RECOGNITION)
        WakeUps.armFence(app, Coordinate(40.4, -3.7))
        WakeUps.prefs(app).edit().remove(WakeUps.KEY_TRANSITIONS_RESULT).putString(WakeUps.KEY_FENCE_RESULT, "lost in the reboot").commit()
        BootReceiver().onReceive(app, Intent(Intent.ACTION_BOOT_COMPLETED))
        assertNotEquals(DENIED, result(WakeUps.KEY_TRANSITIONS_RESULT))
        assertFalse(result(WakeUps.KEY_FENCE_RESULT) in listOf(DENIED, "lost in the reboot"))
    }

    @Test
    fun theDriveServiceGoesToTheForeground() {
        grantLocation()
        // The application reads the feed on its own thread; without it the drive ends at once.
        app.graph.installSnapshotIfNeeded()
        app.graph.feed.loadIfNeeded()
        val service = Robolectric.buildService(DriveService::class.java, Intent().putExtra(DriveService.EXTRA_WAKE, Wake.InVehicle.wire)).create()
        assertEquals(Service.START_STICKY, service.get().onStartCommand(service.intent, 0, 1))
        assertNotNull(shadowOf(service.get()).lastForegroundNotification)
        assertFalse(shadowOf(service.get()).isStoppedBySelf)
        assertTrue(app.graph.driveOn.value)
        service.destroy()
    }

    @Test
    fun estadoIsGreenOnBothPermissionsOnceTheLocationIsGranted() {
        grantLocation()
        grant(WakePermissions.PLAY_ACTIVITY_RECOGNITION)
        val rows = healthReport(HealthCollector(app, app.graph).collect()).associateBy { it.id }
        listOf(HealthIds.PRECISE, HealthIds.ALWAYS, HealthIds.ACTIVITY).forEach {
            assertEquals(rows.getValue(it).toString(), HealthStatus.OK, rows.getValue(it).status)
        }
    }

    @Test
    fun withoutTheLocationEstadoNamesNoOptionThisAndroidLacks() {
        val row = healthReport(HealthCollector(app, app.graph).collect()).single { it.id == HealthIds.ALWAYS }
        assertEquals(HealthStatus.RED, row.status)
        assertEquals(HealthAction.OPEN_SETTINGS, row.action)
        assertFalse(row.detail, row.detail.contains("Permitir todo el tiempo"))
    }

    @Test
    fun onboardingAsksForTheLocationSaysItCoversTheClosedAppAndEnds() {
        assertEquals(listOf(OnboardingStep.WELCOME, OnboardingStep.LOCATION), onboardingSteps())
        grantLocation()
        var done = 0
        compose.setContent { RadaresTheme { Onboarding(onDone = { done++ }) } }
        compose.onNodeWithText("Continuar").performClick()
        compose.onNodeWithText("incluso cuando la app está cerrada", substring = true).assertExists()
        compose.onNodeWithText("Permitir").performClick()
        compose.waitForIdle()
        assertEquals(1, done)
    }

    @Test
    @Config(sdk = [29, 34])
    fun android10AndLaterStillNeedsItsOwnPermissions() {
        grantLocation()
        grant(WakePermissions.PLAY_ACTIVITY_RECOGNITION)
        WakeUps.registerTransitions(app)
        WakeUps.armFence(app, Coordinate(40.4, -3.7))
        assertEquals(DENIED, result(WakeUps.KEY_TRANSITIONS_RESULT))
        assertEquals(DENIED, result(WakeUps.KEY_FENCE_RESULT))
        val inputs = HealthCollector(app, app.graph).collect()
        assertFalse(inputs.backgroundLocation)
        assertFalse(inputs.activityRecognition)
        assertTrue(inputs.backgroundAskedApart)
        assertTrue(onboardingSteps().containsAll(listOf(OnboardingStep.BACKGROUND, OnboardingStep.ACTIVITY)))
        grant(Manifest.permission.ACTIVITY_RECOGNITION, Manifest.permission.ACCESS_BACKGROUND_LOCATION)
        WakeUps.prefs(app).edit().clear().commit()
        WakeUps.register(app)
        assertNotEquals(DENIED, result(WakeUps.KEY_TRANSITIONS_RESULT))
        WakeUps.armFence(app, Coordinate(40.4, -3.7))
        assertNotEquals(DENIED, result(WakeUps.KEY_FENCE_RESULT))
    }
}
