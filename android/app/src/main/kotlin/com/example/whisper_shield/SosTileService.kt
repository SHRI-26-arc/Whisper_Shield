package com.example.whisper_shield

import android.app.PendingIntent
import android.content.Intent
import android.os.Build
import android.service.quicksettings.TileService

/**
 * Quick Settings tile that starts the Whisper Shield SOS flow.
 *
 * Tapping the tile launches [MainActivity] with `EXTRA_TRIGGER_SOS = true`.
 * MainActivity forwards that flag to Flutter, which then starts the single
 * central SOS flow — the same one used by the in-app button and the secret
 * phrase. This service never starts an SOS by itself, so there is no duplicate
 * SOS implementation.
 */
class SosTileService : TileService() {

    override fun onClick() {
        super.onClick()

        val launchIntent = Intent(this, MainActivity::class.java).apply {
            action = Intent.ACTION_MAIN
            addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP
            )
            putExtra(MainActivity.EXTRA_TRIGGER_SOS, true)
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            // Android 14+ (API 34) requires collapsing the shade with a
            // PendingIntent instead of a raw Intent.
            val pendingIntent = PendingIntent.getActivity(
                this,
                0,
                launchIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            startActivityAndCollapse(pendingIntent)
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(launchIntent)
        }
    }
}
