package expo.modules.send

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.core.content.IntentCompat
import expo.modules.kotlin.functions.Queues
import expo.modules.kotlin.modules.Module
import expo.modules.kotlin.modules.ModuleDefinition

class SendModule : Module() {
  private val main = Handler(Looper.getMainLooper())
  /** The device the open file picker is for. */
  private var target: String? = null

  override fun definition() = ModuleDefinition {
    Name("Send")
    Events("change")

    OnCreate {
      main.post {
        Hub.onChange = { sendEvent("change", mapOf("state" to Hub.state())) }
        Hub.start(requireNotNull(appContext.reactContext))
        Hub.setVisible(true)
        if (Hub.hasDevices) ReceiveService.start(Hub.context)
        appContext.currentActivity?.intent?.let(::shared)
        Hub.changed()
      }
    }
    OnDestroy { main.post { Hub.onChange = null; Hub.setVisible(false) } }
    OnActivityEntersForeground { main.post { Hub.setVisible(true); Hub.changed() } }
    OnActivityEntersBackground { main.post { Hub.setVisible(false) } }
    OnNewIntent { intent -> main.post { shared(intent) } }

    OnActivityResult { _, result ->
      if (result.requestCode == PICK) {
        val to = target
        target = null
        if (result.resultCode == Activity.RESULT_OK) main.post { Hub.stage(uris(result.data), to) }
      }
    }

    AsyncFunction("state") { Hub.state() }.runOnQueue(Queues.MAIN)
    AsyncFunction("refresh") { Hub.changed() }.runOnQueue(Queues.MAIN)
    AsyncFunction("allow") { address: String -> Hub.allow(address) }.runOnQueue(Queues.MAIN)
    AsyncFunction("ignore") { address: String -> Hub.ignore(address) }.runOnQueue(Queues.MAIN)
    AsyncFunction("forget") { address: String -> Hub.forget(address) }.runOnQueue(Queues.MAIN)
    AsyncFunction("send") { address: String -> Hub.send(address) }.runOnQueue(Queues.MAIN)
    AsyncFunction("unstage") { Hub.unstage() }.runOnQueue(Queues.MAIN)
    AsyncFunction("cancel") { id: String -> Hub.cancel(id) }.runOnQueue(Queues.MAIN)
    AsyncFunction("open") { id: String, index: Int? -> Hub.open(id, index) }.runOnQueue(Queues.MAIN)
    AsyncFunction("names") { id: String -> Hub.names(id) }.runOnQueue(Queues.MAIN)
    AsyncFunction("clear") { Hub.clear() }.runOnQueue(Queues.MAIN)
    AsyncFunction("pick") { address: String ->
      target = address
      val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*")
        .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
      requireNotNull(appContext.currentActivity).startActivityForResult(intent, PICK)
    }.runOnQueue(Queues.MAIN)
    AsyncFunction("hideReady") {
      requireNotNull(appContext.currentActivity).let { it.startActivity(ReceiveService.hider(it)) }
    }.runOnQueue(Queues.MAIN)
    AsyncFunction("allowBackground") {
      val activity = requireNotNull(appContext.currentActivity)
      @SuppressLint("BatteryLife") // Files have to arrive while the phone is locked.
      val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:${activity.packageName}"))
      activity.startActivity(intent)
    }.runOnQueue(Queues.MAIN)
  }

  /** Files shared from another app. */
  private fun shared(intent: Intent) {
    if (intent.action != Intent.ACTION_SEND && intent.action != Intent.ACTION_SEND_MULTIPLE) return
    // Android hands over the same intent again when the app is reopened from Recents or reloads.
    if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0 || intent.getBooleanExtra(SEEN, false)) return
    intent.putExtra(SEEN, true)
    val uris = uris(intent)
    if (uris.isEmpty()) Hub.noFiles() else Hub.stage(uris)
  }

  private fun uris(intent: Intent?): List<Uri> {
    if (intent == null) return emptyList()
    val clip = intent.clipData
    val found = when {
      intent.action == Intent.ACTION_SEND -> listOfNotNull(IntentCompat.getParcelableExtra(intent, Intent.EXTRA_STREAM, Uri::class.java))
      intent.action == Intent.ACTION_SEND_MULTIPLE ->
        IntentCompat.getParcelableArrayListExtra(intent, Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
      clip != null -> (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
      else -> listOfNotNull(intent.data)
    }
    return found.distinct()
  }

  private companion object {
    const val PICK = 3031
    const val SEEN = "mysend.seen"
  }
}
