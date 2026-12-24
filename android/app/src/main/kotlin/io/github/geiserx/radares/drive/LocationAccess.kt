// SPDX-License-Identifier: GPL-3.0-or-later
//
// Whether the phone can give a position at all: what the map's card says when there is no blue dot.

package io.github.geiserx.radares.drive

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.location.LocationManager
import androidx.core.content.ContextCompat
import androidx.core.location.LocationManagerCompat

enum class LocationAccess {
    NO_PERMISSION, SERVICES_OFF, READY;

    companion object {
        fun of(context: Context): LocationAccess = when {
            !permitted(context) -> NO_PERMISSION
            !LocationManagerCompat.isLocationEnabled(context.getSystemService(LocationManager::class.java)) -> SERVICES_OFF
            else -> READY
        }

        /** Precise or approximate: either puts the phone on the map. */
        fun permitted(context: Context): Boolean =
            listOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)
                .any { ContextCompat.checkSelfPermission(context, it) == PackageManager.PERMISSION_GRANTED }
    }
}
