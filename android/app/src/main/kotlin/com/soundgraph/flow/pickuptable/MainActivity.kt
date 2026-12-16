package com.soundgraph.flow.pickuptable

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity

// class MainActivity : FlutterActivity()
class MainActivity : FlutterActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        requestBackgroundReadPermission()
    }

    // The store copies the background image into Pictures/PickupTable with
    // the Files app; reading another app's file needs this permission. Asked
    // once; staff allow it with a mouse (or it is granted over adb).
    private fun requestBackgroundReadPermission() {
        val permission = if (Build.VERSION.SDK_INT >= 33) {
            Manifest.permission.READ_MEDIA_IMAGES
        } else {
            Manifest.permission.READ_EXTERNAL_STORAGE
        }
        if (checkSelfPermission(permission) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(permission), REQUEST_READ_IMAGES)
        }
    }

    private companion object {
        const val REQUEST_READ_IMAGES = 1001
    }
}
