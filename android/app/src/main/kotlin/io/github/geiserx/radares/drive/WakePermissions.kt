// SPDX-License-Identifier: GPL-3.0-or-later
//
// The two permissions behind the wake-ups, by Android version. Android 10 made both of them runtime permissions of
// their own. Before it, the location permission already covers the background, and activity recognition is a
// permission of Google Play services, granted at install. Asking an older Android for the new names always answers
// "denied".

package io.github.geiserx.radares.drive

import android.Manifest
import android.os.Build

object WakePermissions {
    /** Declared in the manifest up to Android 9 only. */
    const val PLAY_ACTIVITY_RECOGNITION = "com.google.android.gms.permission.ACTIVITY_RECOGNITION"

    /** The driver grants each of the two on its own: a step in onboarding, a switch in the app's settings. */
    fun askedApart(sdk: Int = Build.VERSION.SDK_INT): Boolean = sdk >= Build.VERSION_CODES.Q

    /** What lets the app read the position from the background. */
    fun backgroundLocation(sdk: Int = Build.VERSION.SDK_INT): String =
        if (askedApart(sdk)) Manifest.permission.ACCESS_BACKGROUND_LOCATION else Manifest.permission.ACCESS_FINE_LOCATION

    /** What lets Google Play services report the transitions. */
    fun activityRecognition(sdk: Int = Build.VERSION.SDK_INT): String =
        if (askedApart(sdk)) Manifest.permission.ACTIVITY_RECOGNITION else PLAY_ACTIVITY_RECOGNITION
}
