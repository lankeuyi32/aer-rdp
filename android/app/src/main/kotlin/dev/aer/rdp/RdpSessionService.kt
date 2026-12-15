package dev.aer.rdp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

class RdpSessionService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START -> promoteToForeground(intent, startId)
            ACTION_DISCONNECT -> {
                if (foregroundService === this && keepAliveRequested) {
                    stop()
                    disconnectRequested = true
                    onDisconnectRequested?.invoke()
                } else {
                    stopSelfResult(startId)
                }
            }
            else -> stopSelfResult(startId)
        }
        return START_NOT_STICKY
    }

    private fun promoteToForeground(intent: Intent, startId: Int) {
        val title = intent.getStringExtra(EXTRA_TITLE) ?: "RDP session active"
        val subtitle = intent.getStringExtra(EXTRA_SUBTITLE)
        try {
            ServiceCompat.startForeground(
                this,
                NOTIFICATION_ID,
                buildNotification(title, subtitle),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
            )
        } catch (error: RuntimeException) {
            Log.w(TAG, "Could not promote the RDP session service", error)
            stopSelfResult(startId)
            return
        }
        foregroundService = this
        // A stop can arrive while Android is still starting the foreground service.
        if (!keepAliveRequested) stopSelfResult(startId)
    }

    private fun buildNotification(title: String, subtitle: String?): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "RDP sessions", NotificationManager.IMPORTANCE_LOW),
            )
        }

        val returnIntent = Intent(this, MainActivity::class.java)
            .setAction(Intent.ACTION_MAIN)
            .addCategory(Intent.CATEGORY_LAUNCHER)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        val returnToApp = PendingIntent.getActivity(this, 0, returnIntent, PendingIntent.FLAG_IMMUTABLE)
        val disconnectIntent = Intent(this, RdpSessionService::class.java).setAction(ACTION_DISCONNECT)
        val disconnect = PendingIntent.getService(this, 0, disconnectIntent, PendingIntent.FLAG_IMMUTABLE)

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_menu_view)
            .setContentTitle(title)
            .setContentText(subtitle)
            .setContentIntent(returnToApp)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "Disconnect", disconnect)
            .build()
    }

    override fun onDestroy() {
        if (foregroundService === this) {
            foregroundService = null
            stopForeground(STOP_FOREGROUND_REMOVE)
        }
        super.onDestroy()
    }

    companion object {
        private const val TAG = "RdpSessionService"
        private const val CHANNEL_ID = "rdp_session"
        private const val NOTIFICATION_ID = 1
        private const val ACTION_START = "dev.aer.rdp.session.START"
        private const val ACTION_DISCONNECT = "dev.aer.rdp.session.DISCONNECT"
        private const val EXTRA_TITLE = "title"
        private const val EXTRA_SUBTITLE = "subtitle"

        // Accessed on Android's main thread by the service and Flutter channel.
        private var keepAliveRequested = false
        private var foregroundService: RdpSessionService? = null
        private var disconnectRequested = false
        var onDisconnectRequested: (() -> Unit)? = null

        fun start(context: Context, title: String?, subtitle: String?) {
            val intent = Intent(context, RdpSessionService::class.java)
                .setAction(ACTION_START)
                .putExtra(EXTRA_TITLE, title)
                .putExtra(EXTRA_SUBTITLE, subtitle)
            ContextCompat.startForegroundService(context, intent)
            keepAliveRequested = true
            disconnectRequested = false
        }

        fun stop() {
            keepAliveRequested = false
            disconnectRequested = false
            foregroundService?.stopSelf()
        }

        fun takeDisconnectRequest(): Boolean {
            val requested = disconnectRequested
            disconnectRequested = false
            return requested
        }
    }
}
