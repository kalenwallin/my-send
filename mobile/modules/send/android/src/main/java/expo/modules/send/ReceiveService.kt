package expo.modules.send

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat

/** Keeps the app running so files can arrive at any time. Android requires a notification for this. */
class ReceiveService : Service() {
  override fun onBind(intent: Intent?) = null

  override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
    Hub.start(this)
    channels(this)
    val type = if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE else 0
    ServiceCompat.startForeground(this, STATUS, status(this), type)
    running = true
    return START_STICKY
  }

  override fun onDestroy() { running = false }

  companion object {
    private const val STATUS = 1
    private var running = false
    private var shown = 0L

    private fun manager(context: Context) = context.getSystemService(NotificationManager::class.java)

    fun start(context: Context) {
      if (running) return
      // Android can refuse this in the background. The service then starts the next time the app opens.
      try { context.startForegroundService(Intent(context, ReceiveService::class.java)) } catch (e: IllegalStateException) { Log.w(TAG, "Could not start", e) }
    }

    fun stop(context: Context) { context.stopService(Intent(context, ReceiveService::class.java)) }

    /** Shows the progress of the current transfer. */
    fun update(context: Context) {
      val now = System.currentTimeMillis()
      // Android drops notifications that change too often, so the last one must not come right after another.
      if (!running || Hub.active != null && now - shown < 1000) return
      shown = now
      manager(context).notify(STATUS, status(context))
    }

    private fun status(context: Context): android.app.Notification {
      val transfer = Hub.active
      val builder = NotificationCompat.Builder(context, "status").setSmallIcon(R.drawable.send_plane).setColor(CORAL)
        .setOngoing(true).setOnlyAlertOnce(true).setShowWhen(false).setContentIntent(app(context))
      if (transfer == null) return builder.setContentTitle("Ready to receive files").build()
      val verb = if (transfer.incoming) "Receiving" else "Sending"
      val percent = if (transfer.bytes == 0L) 0 else (transfer.sent * 100 / transfer.bytes).toInt()
      return builder.setContentTitle("$verb ${transfer.title}")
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
      NotificationChannel("status", "Status", NotificationManager.IMPORTANCE_LOW).apply { setShowBadge(false) },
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
