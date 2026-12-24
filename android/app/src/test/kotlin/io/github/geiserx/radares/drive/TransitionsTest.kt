// SPDX-License-Identifier: GPL-3.0-or-later
//
// Activity transitions: the whole batch counts, and a STILL transition never outlives the stop it reported.

package io.github.geiserx.radares.drive

import android.app.Application
import android.content.Context
import android.location.Location
import androidx.test.core.app.ApplicationProvider
import com.google.android.gms.location.ActivityTransition.ACTIVITY_TRANSITION_ENTER
import com.google.android.gms.location.ActivityTransition.ACTIVITY_TRANSITION_EXIT
import com.google.android.gms.location.ActivityTransitionEvent
import com.google.android.gms.location.DetectedActivity.IN_VEHICLE
import com.google.android.gms.location.DetectedActivity.ON_FOOT
import com.google.android.gms.location.DetectedActivity.STILL
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf

@RunWith(RobolectricTestRunner::class)
class TransitionsTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val app = shadowOf(context as Application)

    private fun event(activity: Int, second: Long, type: Int = ACTIVITY_TRANSITION_ENTER) =
        ActivityTransitionEvent(activity, type, second * 1_000_000_000)

    @Test
    fun aVehicleFollowedByAStillInTheSameBatchStillStartsTheDrive() {
        TransitionReceiver.handle(context, listOf(event(STILL, 20), event(IN_VEHICLE, 10)))
        assertEquals(DriveService::class.java.name, app.nextStartedService?.component?.className)
        assertNull(app.nextStartedService)
        assertTrue("the newest event is the one kept", DriveService.isStationary(context, 0))
    }

    @Test
    fun aVehicleAlreadyWalkedAwayFromStartsNoDrive() {
        TransitionReceiver.handle(context, listOf(event(ON_FOOT, 20), event(IN_VEHICLE, 10)))
        assertNull(app.nextStartedService)
        assertFalse(DriveService.recentInVehicle(context))
    }

    @Test
    fun aVehicleAfterTheWalkStartsTheDriveOnce() {
        TransitionReceiver.handle(context, listOf(event(IN_VEHICLE, 10), event(ON_FOOT, 20), event(IN_VEHICLE, 30), event(STILL, 40)))
        assertEquals(DriveService::class.java.name, app.nextStartedService?.component?.className)
        assertNull(app.nextStartedService)
    }

    @Test
    fun theEndOfAWalkIsNoWalk() {
        TransitionReceiver.handle(context, listOf(event(IN_VEHICLE, 10), event(ON_FOOT, 20, ACTIVITY_TRANSITION_EXIT)))
        assertEquals(DriveService::class.java.name, app.nextStartedService?.component?.className)
    }

    @Test
    fun aStillFromBeforeTheProbeSaysNothingAboutIt() {
        WakeUps.noteTransition(context, STILL, ACTIVITY_TRANSITION_ENTER, 1_000)
        assertTrue(DriveService.isStationary(context, 0))
        assertFalse(DriveService.isStationary(context, 2_000))
    }

    @Test
    fun aRedLightKeepsTheRecentVehicleAndAWalkForgetsIt() {
        WakeUps.noteTransition(context, IN_VEHICLE, ACTIVITY_TRANSITION_ENTER, 1_000)
        WakeUps.noteTransition(context, STILL, ACTIVITY_TRANSITION_ENTER, 2_000)
        assertTrue(DriveService.recentInVehicle(context, 10_000))
        assertFalse("too long ago", DriveService.recentInVehicle(context, 10_000_000))
        WakeUps.noteTransition(context, ON_FOOT, ACTIVITY_TRANSITION_ENTER, 3_000)
        assertFalse(DriveService.recentInVehicle(context, 10_000))
        WakeUps.noteTransition(context, IN_VEHICLE, ACTIVITY_TRANSITION_ENTER, 4_000)
        WakeUps.noteTransition(context, IN_VEHICLE, ACTIVITY_TRANSITION_EXIT, 5_000)
        assertFalse(DriveService.recentInVehicle(context, 10_000))
    }

    @Test
    fun aMovingLocationIsNeverStationary() {
        fun at(speed: Float?) = Location("gps").apply { if (speed != null) this.speed = speed }
        assertFalse(FusedLocationSource.toFix(at(15f), stationary = true).isStationary)
        assertTrue(FusedLocationSource.toFix(at(0.2f), stationary = true).isStationary)
        assertTrue(FusedLocationSource.toFix(at(null), stationary = true).isStationary)
        assertFalse(FusedLocationSource.toFix(at(0f), stationary = false).isStationary)
    }
}
