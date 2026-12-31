package com.example.whisper_shield

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.telephony.SmsManager
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val DIALER_CHANNEL = "whisper_shield/dialer"
        private const val SMS_CHANNEL = "whisper_shield/sms"
        private const val QUICK_TILE_CHANNEL = "whisper_shield/quick_tile"
        private const val SMS_PERMISSION_REQUEST_CODE = 9123
        private const val TAG = "WhisperShieldSMS"

        /**
         * Intent extra set by `SosTileService` when the Quick Settings tile is
         * tapped. Consumed by Flutter to start the normal SOS flow.
         */
        const val EXTRA_TRIGGER_SOS = "trigger_sos"
    }

    /** Pending Flutter results waiting for the SEND_SMS permission dialog. */
    private val pendingSmsPermissionResults = mutableListOf<MethodChannel.Result>()

    /** MethodChannel used to hand Quick Settings tile taps over to Flutter. */
    private var quickTileChannel: MethodChannel? = null

    /** True while a tile tap is waiting to be consumed by Flutter. */
    @Volatile
    private var pendingSosTrigger = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Cold start launched from the Quick Settings tile.
        handleTileIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        // `singleTop` launch mode routes a second tile tap here instead of
        // recreating the activity.
        super.onNewIntent(intent)
        setIntent(intent)
        handleTileIntent(intent)
    }

    /**
     * Records a Quick Settings tile tap so Flutter can start the single central
     * SOS flow. The extra is cleared immediately so the same intent can never
     * trigger SOS twice (e.g. on configuration change or activity recreation).
     */
    private fun handleTileIntent(intent: Intent?) {
        if (intent == null) return
        if (!intent.getBooleanExtra(EXTRA_TRIGGER_SOS, false)) return

        pendingSosTrigger = true
        intent.removeExtra(EXTRA_TRIGGER_SOS)
        // Notify a running Flutter engine immediately (idempotent: Flutter also
        // consumes the flag on start/resume, and the flag is cleared on read).
        quickTileChannel?.invokeMethod("sosTriggered", null)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            DIALER_CHANNEL
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "openDialer" -> {
                    val number = call.argument<String>("number") ?: "112"
                    try {
                        val intent = Intent(Intent.ACTION_DIAL).apply {
                            data = Uri.parse("tel:$number")
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (e: ActivityNotFoundException) {
                        result.success(false)
                    } catch (e: Exception) {
                        result.error("DIAL_ERROR", e.message, null)
                    }
                }
                "openSms" -> {
                    val recipients = call.argument<String>("recipients") ?: ""
                    val body = call.argument<String>("body") ?: ""
                    try {
                        val intent = Intent(Intent.ACTION_SENDTO).apply {
                            data = Uri.parse("smsto:$recipients")
                            putExtra("sms_body", body)
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (e: ActivityNotFoundException) {
                        result.success(false)
                    } catch (e: Exception) {
                        result.error("SMS_ERROR", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        // Background SMS fallback channel (used when the backend is unreachable).
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            SMS_CHANNEL
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "hasPermission" -> result.success(hasSmsPermission())
                "requestPermission" -> requestSmsPermission(result)
                "isNetworkAvailable" -> result.success(isNetworkAvailable())
                "sendSms" -> {
                    val recipients = call.argument<List<String>>("recipients")
                        ?: emptyList()
                    val body = call.argument<String>("body") ?: ""
                    // MethodChannel callbacks already run on the main (UI)
                    // thread, so SmsManager is invoked on the main thread and
                    // the result is only returned after the send call completes
                    // (the Dart side awaits it).
                    result.success(sendSms(recipients, body))
                }
                else -> result.notImplemented()
            }
        }

        // Quick Settings tile channel: Flutter pulls a pending tile tap (and the
        // native side pushes one via `sosTriggered` when it arrives live).
        quickTileChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            QUICK_TILE_CHANNEL
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "consumeSosTrigger" -> {
                        val pending = pendingSosTrigger
                        pendingSosTrigger = false
                        result.success(pending)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    private fun hasSmsPermission(): Boolean =
        ContextCompat.checkSelfPermission(this, Manifest.permission.SEND_SMS) ==
            PackageManager.PERMISSION_GRANTED

    private fun requestSmsPermission(result: MethodChannel.Result) {
        if (hasSmsPermission()) {
            result.success(true)
            return
        }
        pendingSmsPermissionResults.add(result)
        // Only trigger the system dialog once; queued results all resolve together.
        if (pendingSmsPermissionResults.size == 1) {
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.SEND_SMS),
                SMS_PERMISSION_REQUEST_CODE
            )
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == SMS_PERMISSION_REQUEST_CODE) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            val results = pendingSmsPermissionResults.toList()
            pendingSmsPermissionResults.clear()
            results.forEach { it.success(granted) }
        }
    }

    private fun isNetworkAvailable(): Boolean {
        val connectivityManager =
            getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val network = connectivityManager.activeNetwork ?: return false
            val capabilities =
                connectivityManager.getNetworkCapabilities(network) ?: return false
            return capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        }
        @Suppress("DEPRECATION")
        return connectivityManager.activeNetworkInfo?.isConnected == true
    }

    /**
     * Sends [body] to every number in [recipients] from the phone directly.
     * Long messages are split with divideMessage/sendMultipartTextMessage so
     * the Maps link is never cut. A failure for one recipient does not stop
     * the others. Returns a map with the success count and failed numbers.
     *
     * One divideMessage + one send call per recipient, so the same message is
     * never sent twice in parts. Runs synchronously on the main thread.
     */
    private fun sendSms(recipients: List<String>, body: String): Map<String, Any> {
        Log.d(TAG, "sendSms called (${nowIso()}): recipients=$recipients bodyLen=${body.length}")

        if (!hasSmsPermission()) {
            Log.e(TAG, "sendSms aborted (${nowIso()}): SEND_SMS not granted")
            return mapOf("success" to 0, "failed" to recipients)
        }

        val smsManager: SmsManager? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            getSystemService(SmsManager::class.java)
        } else {
            @Suppress("DEPRECATION")
            SmsManager.getDefault()
        }
        if (smsManager == null) {
            Log.e(TAG, "sendSms aborted (${nowIso()}): SmsManager unavailable")
            return mapOf("success" to 0, "failed" to recipients)
        }

        var success = 0
        val failed = mutableListOf<String>()
        for (recipient in recipients) {
            try {
                // Split once per recipient; send as a single multipart SMS.
                val parts = smsManager.divideMessage(body)
                Log.d(
                    TAG,
                    "sending to $recipient (${nowIso()}): parts=${parts.size}"
                )
                if (parts.size > 1) {
                    smsManager.sendMultipartTextMessage(recipient, null, parts, null, null)
                } else {
                    smsManager.sendTextMessage(recipient, null, body, null, null)
                }
                success++
            } catch (e: Exception) {
                Log.e(TAG, "Failed to send SMS to $recipient: ${e.message}")
                failed.add(recipient)
            }
        }
        Log.d(TAG, "sendSms done (${nowIso()}): success=$success failed=$failed")
        return mapOf("success" to success, "failed" to failed)
    }

    private fun nowIso(): String =
        java.text.SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS", java.util.Locale.US)
            .format(java.util.Date())
}
