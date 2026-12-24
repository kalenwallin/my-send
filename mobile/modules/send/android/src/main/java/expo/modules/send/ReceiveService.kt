package expo.modules.send

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat

/**
 * Keeps the app running so files can arrive at any time. Android requires a notification for this, and only the user can
 * hide it, by turning off its channel. Progress has a channel of its own, so it still shows then.
 */
class ReceiveService : Service() {
  override fun onBind(intent: Intent?) = null

  override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
    Hub.start(this)
    channels(this)
    val type = if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE else 0
    ServiceCompat.startForeground(this, STATUS, ready(this), type)
    // Left behind if the app was killed during a transfer.
    if (Hub.active == null) manager(this).cancel(PROGRESS)
    running = true
    return START_STICKY
  }

  override fun onDestroy() { running = false }

  companion object {
    private const val STATUS = 1
    private const val PROGRESS = 3
    private const val READY = "status"
    private var running = false
    private var shown = 0L

    private fun manager(context: Context) = context.getSystemService(NotificationManager::class.java)

    fun start(context: Context) {
      if (running) return
      // Android can refuse this in the background. The service then starts the next time the app opens.
      try { context.startForegroundService(Intent(context, ReceiveService::class.java)) } catch (e: IllegalStateException) { Log.w(TAG, "Could not start", e) }
    }

    fun stop(context: Context) { context.stopService(Intent(context, ReceiveService::class.java)) }

    /** Shows the progress of the current transfer, and removes it at the end. */
    fun update(context: Context) {
      val transfer = Hub.active ?: return manager(context).cancel(PROGRESS)
      val now = System.currentTimeMillis()
      // Android drops notifications that change too often.
      if (!running || now - shown < 1000) return
      shown = now
      manager(context).notify(PROGRESS, progress(context, transfer))
    }

    /** Whether the user turned off the notification that shows while nothing is happening. */
    fun hidden(context: Context) =
      manager(context).getNotificationChannel(READY)?.importance == NotificationManager.IMPORTANCE_NONE

    /** Opens the setting that hides it. */
    fun hider(context: Context) = Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
      .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName).putExtra(Settings.EXTRA_CHANNEL_ID, READY)

    private fun builder(context: Context, channel: String) =
      NotificationCompat.Builder(context, channel).setSmallIcon(R.drawable.send_plane).setColor(CORAL)
        .setOngoing(true).setOnlyAlertOnce(true).setShowWhen(false).setContentIntent(app(context))

    private fun ready(context: Context) = builder(context, READY).setContentTitle("Ready to receive files").build()

    private fun progress(context: Context, transfer: Transfer): Notification {
      val verb = if (transfer.incoming) "Receiving" else "Sending"
      val percent = if (transfer.bytes == 0L) 0 else (transfer.sent * 100 / transfer.bytes).toInt()
      return builder(context, "progress").setContentTitle("$verb ${transfer.title}")
        .setContentText((if (transfer.incoming) "From " else "To ") + transfer.device).setProgress(100, percent, transfer.state == "waiting").build()
    }

    fun arrived(context: Context, transfer: Transfer) {
      channels(context)
      val open = PendingIntent.getActivity(context, transfer.id.hashCode(), Hub.opener(context, transfer), PendingIntent.FLAG_IMMUTABLE)
      manager(context).notify(transfer.id, 2, NotificationCompat.Builder(context, "received").setSmallIcon(R.drawable.send_plane)
        .setColor(CORAL).setContentTitle(transfer.title).setContentText("From ${transfer.device}. Tap to open.").setContentIntent(open).setAutoCancel(true).build())
    }

    private fun app(context: Context) = PendingIntent.getActivity(
      context, 0, context.packageManager.getLaunchIntentForPackage(context.packageName), PendingIntent.FLAG_IMMUTABLE)

    private fun channels(context: Context) = manager(context).createNotificationChannels(listOf(
      NotificationChannel(READY, "Ready to receive", NotificationManager.IMPORTANCE_LOW).apply { setShowBadge(false) },
      NotificationChannel("progress", "Transfer progress", NotificationManager.IMPORTANCE_LOW).apply { setShowBadge(false) },
      NotificationChannel("received", "Received files", NotificationManager.IMPORTANCE_HIGH)))

    private const val CORAL = 0xFFFF6B4F.toInt()
  }
}

/** Starts receiving after the phone restarts or the app is updated. */
class StartReceiver : BroadcastReceiver() {
  override fun onReceive(context: Context, intent: Intent) {
    Hub.start(context)
    if (Hub.hasDevices) ReceiveService.start(context)
  }
}
