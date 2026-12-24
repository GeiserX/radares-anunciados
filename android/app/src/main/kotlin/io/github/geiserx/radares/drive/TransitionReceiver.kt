// SPDX-License-Identifier: GPL-3.0-or-later
//
// Activity Recognition transitions (not exported; Play Services delivers through the explicit PendingIntent).
// IN_VEHICLE enter starts the drive service at once; ON_FOOT enter ends a drive; STILL enter marks the fixes
// stationary; IN_VEHICLE exit is only recorded (a red light is not the end of a drive).

package io.github.geiserx.radares.drive

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.SystemClock
import com.google.android.gms.location.ActivityTransition
import com.google.android.gms.location.ActivityTransitionEvent
import com.google.android.gms.location.ActivityTransitionResult
import com.google.android.gms.location.DetectedActivity

class TransitionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val result = ActivityTransitionResult.extractResult(intent) ?: return
        handle(context, result.transitionEvents)
    }

    companion object {
        /**
         * Every event of the batch, oldest first: Play Services holds events back and delivers several at once. A vehicle
         * the phone already walked away from starts nothing: the service starts after this returns, so it would never
         * hear of the walk. A STILL after the vehicle is a red light, and the drive starts.
         */
        fun handle(context: Context, events: List<ActivityTransitionEvent>) {
            val bootMillis = System.currentTimeMillis() - SystemClock.elapsedRealtimeNanos() / 1_000_000
            val ordered = events.sortedBy { it.elapsedRealTimeNanos }
            val lastWalk = ordered.indexOfLast {
                it.activityType == DetectedActivity.ON_FOOT && it.transitionType == ActivityTransition.ACTIVITY_TRANSITION_ENTER
            }
            for ((i, event) in ordered.withIndex()) {
                WakeUps.noteTransition(context, event.activityType, event.transitionType, bootMillis + event.elapsedRealTimeNanos / 1_000_000)
                if (event.transitionType != ActivityTransition.ACTIVITY_TRANSITION_ENTER) continue
                when (event.activityType) {
                    DetectedActivity.IN_VEHICLE -> if (i > lastWalk) DriveService.start(context, Wake.InVehicle)
                    DetectedActivity.ON_FOOT -> DriveService.notify(context, Wake.OnFoot)
                    DetectedActivity.STILL -> DriveService.notify(context, Wake.Still)
                }
            }
        }
    }
}
