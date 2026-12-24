package expo.modules.send

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.OpenableColumns
import android.provider.Settings
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import java.io.IOException
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.concurrent.ConcurrentHashMap
import kotlin.concurrent.thread
import org.json.JSONArray
import org.json.JSONObject

/** One transfer, in either direction. */
class Transfer(
  val id: String, val incoming: Boolean, val device: String, val names: List<String>, val count: Int, val bytes: Long,
  var state: String = "active", var sent: Long = 0, var error: String? = null, val files: List<String> = emptyList(),
  val time: Long = System.currentTimeMillis(),
) {
  val running get() = state == "active" || state == "waiting"
  val title get() = if (count < 2) names.firstOrNull() ?: "" else "${names[0]} and ${count - 1} more"

  fun json() = JSONObject().put("id", id).put("incoming", incoming).put("device", device).put("title", title)
    .put("names", JSONArray(names)).put("count", count).put("bytes", bytes).put("state", state).put("sent", sent)
    .put("error", error).put("files", JSONArray(files)).put("time", time)

  fun with(files: List<String>) = Transfer(id, incoming, device, names, count, bytes, state, sent, error, files, time)

  companion object {
    fun of(json: JSONObject) = Transfer(
      json.getString("id"), json.getBoolean("incoming"), json.getString("device"), strings(json.getJSONArray("names")),
      json.getInt("count"), json.getLong("bytes"), json.getString("state"), json.getLong("sent"),
      json.optString("error").ifEmpty { null }, strings(json.getJSONArray("files")), json.getLong("time"))
    private fun strings(json: JSONArray) = (0 until json.length()).map { json.getString(it) }
  }
}

/** Holds everything the app shows. Unless noted, everything here runs on the main thread. */
@SuppressLint("StaticFieldLeak") // Holds the application context.
object Hub : Receiver.Host {
  /** Called when anything in [state] changes. */
  var onChange: (() -> Unit)? = null

  lateinit var context: Context
    private set
  private val prefs by lazy { context.getSharedPreferences("hub", Context.MODE_PRIVATE) }
  private val main = Handler(Looper.getMainLooper())
  private val receiver by lazy { Receiver(context, this) }
  private var started = false
  @Volatile private var tailnet: Network? = null
  private var address: InetAddress? = null
  private var visible = false

  /** Devices this phone knows, by address. `via` is set for ones an allowed Mac vouched for. */
  private val devices = ConcurrentHashMap<String, JSONObject>()
  /** Devices that introduced themselves and wait for permission. */
  private val requests = LinkedHashMap<String, JSONObject>()
  private val online = mutableSetOf<String>()
  private val asking = mutableSetOf<String>()
  private var staged: Selection? = null
  private var preparing = false
  private var problem: String? = null
  private val transfers = mutableListOf<Transfer>()
  private val senders = mutableMapOf<String, Sender>()

  val name: String get() = Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME) ?: Build.MODEL
  /** Whether anything could arrive. Without a device, there is nothing to wait for. */
  val hasDevices get() = devices.isNotEmpty()
  val active get() = transfers.firstOrNull { it.running }

  fun start(from: Context) {
    if (started) return
    started = true
    context = from.applicationContext
    each(prefs.getString("devices", null)) { devices[it.getString("address")] = it }
    each(prefs.getString("transfers", null)) {
      // Anything that was running stopped with the app.
      transfers += Transfer.of(it).apply { if (running) { state = "failed"; error = "MySend was closed" } }
    }
    if (emulator) return listen(InetAddress.getByName("127.0.0.1"))
    val request = NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_VPN)
      .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN).build()
    context.getSystemService(ConnectivityManager::class.java).registerNetworkCallback(request, object : ConnectivityManager.NetworkCallback() {
      override fun onLinkPropertiesChanged(network: Network, link: LinkProperties) {
        val found = link.linkAddresses.firstNotNullOfOrNull { (it.address as? Inet4Address)?.takeIf(::isTailscale) }
        if (found != null) { tailnet = network; listen(found) } else if (network == tailnet) onLost(network)
      }
      override fun onLost(network: Network) {
        if (network != tailnet) return
        tailnet = null
        address = null
        online.clear()
        receiver.stop()
        changed()
      }
    }, main)
  }

  private fun each(json: String?, run: (JSONObject) -> Unit) {
    val list = JSONArray(json ?: "[]")
    for (i in 0 until list.length()) run(list.getJSONObject(i))
  }

  private fun listen(address: InetAddress) {
    this.address = address
    receiver.listen(address)
    look()
    changed()
  }

  fun changed() { onChange?.invoke() }

  // Connections, from any thread

  /** Tied to Tailscale's network, so nothing leaves the phone unencrypted if Tailscale stops. */
  fun connect(address: String, timeout: Int): Link {
    val socket = if (emulator) java.net.Socket() else (tailnet ?: throw IOException("Tailscale is off")).socketFactory.createSocket()
    try { socket.connect(InetSocketAddress(address, PORT), timeout) } catch (e: IOException) { socket.close(); throw e }
    return Link(socket)
  }

  /** An emulator sees its host as itself. */
  fun peer(link: Link) = if (emulator) "10.0.2.2" else link.peer

  // Devices

  fun setVisible(on: Boolean) {
    visible = on
    main.removeCallbacks(looking)
    if (on) looking.run()
  }

  private val looking = object : Runnable {
    override fun run() {
      look()
      main.postDelayed(this, 5000)
    }
  }

  /** Checks which devices answer. */
  private fun look() {
    if (address == null || !visible) return
    for (device in devices.keys) thread(isDaemon = true) {
      val answer = try {
        val link = connect(device, 4000)
        try {
          link.timeout(4000)
          link.send(Link.message("hello").put("name", name).put("kind", "android"))
          link.receive()
        } finally { link.close() }
      } catch (e: Exception) { null }
      main.post {
        if (answer == null) online.remove(device) else {
          online.add(device)
          if (answer.has("allowed") && !answer.getBoolean("allowed")) asking.add(device) else asking.remove(device)
          rename(device, answer)
        }
        changed()
      }
    }
  }

  private fun rename(address: String, message: JSONObject) {
    val device = devices[address] ?: return
    val name = message.optString("name").take(60).ifEmpty { return }
    if (device.getString("name") != name) { device.put("name", name); save() }
  }

  private fun save() = prefs.edit().putString("devices", JSONArray(devices.values.toList()).toString()).apply()

  fun allow(address: String) {
    val request = requests.remove(address) ?: return
    devices[address] = request
    online.add(address)
    save()
    ReceiveService.start(context)
    look()
    changed()
  }

  fun ignore(address: String) {
    requests.remove(address)
    changed()
  }

  fun forget(address: String) {
    devices.remove(address)
    devices.values.removeAll { it.optString("via") == address }
    save()
    if (devices.isEmpty()) ReceiveService.stop(context)
    changed()
  }

  override fun isAllowed(address: String) = devices.containsKey(address)

  override fun hello(address: String, message: JSONObject): JSONObject {
    val allowed = isAllowed(address)
    main.post { if (isAllowed(address)) known(address, message) else ask(address, message) }
    return Link.message("hello").put("name", name).put("kind", "android").put("allowed", allowed)
  }

  private fun ask(address: String, message: JSONObject) {
    if (requests.size >= 5 && address !in requests) return
    val isNew = address !in requests
    requests[address] = JSONObject().put("address", address).put("kind", message.optString("kind"))
      .put("name", message.optString("name").take(60).ifEmpty { address })
    if (isNew) changed()
  }

  private fun known(address: String, message: JSONObject) {
    online.add(address)
    rename(address, message)
    // A Mac can list the account's devices and a phone can't, so an allowed Mac vouches for the others.
    val list = message.optJSONArray("devices")
    if (list != null && !devices[address]!!.has("via")) {
      val vouched = (0 until list.length()).map { list.getJSONObject(it) }.associateBy { it.getString("address") }
      val before = devices.keys.toSet()
      devices.values.removeAll { it.optString("via") == address && it.getString("address") !in vouched }
      for ((other, device) in vouched) if (!devices.containsKey(other)) devices[other] = JSONObject().put("address", other)
        .put("name", device.getString("name").take(60)).put("kind", device.getString("kind")).put("via", address)
      if (devices.keys.toSet() != before) save()
    }
    changed()
  }

  // Sending

  /** Holds files until a device is chosen, or sends them right away. */
  fun stage(uris: List<Uri>, to: String? = null) {
    if (uris.isEmpty()) return
    preparing = true
    problem = null
    changed()
    thread {
      val result = try { Selection.of(context, uris).takeIf { it.files.isNotEmpty() } } catch (e: Exception) {
        Log.w(TAG, "Could not open the files", e)
        null
      }
      main.post {
        preparing = false
        unstage()
        staged = result
        if (result == null) problem = "MySend could not open those files" else if (to != null) send(to)
        changed()
      }
    }
  }

  fun unstage() {
    staged?.close()
    staged = null
    problem = null
    changed()
  }

  fun noFiles() {
    problem = "MySend only sends files, and nothing you shared was a file"
    changed()
  }

  fun send(address: String) {
    val selection = staged ?: return
    val device = devices[address] ?: return
    staged = null
    val sender = Sender(selection, address)
    senders[sender.id] = sender
    add(Transfer(sender.id, false, device.getString("name"), selection.names.take(1), selection.files.size, selection.bytes))
    thread(name = "send") {
      val (state, error) = awake {
        try {
          sender.run({ progress(sender.id, it) }, { waiting(sender.id) })
          "done" to null
        } catch (e: Cancelled) { "cancelled" to null } catch (e: Exception) {
          Log.w(TAG, "Could not send", e)
          "failed" to (if (e is Refused) e.message else "The files could not be sent")
        }
      }
      selection.close()
      main.post { end(sender.id, state, error) }
    }
  }

  fun cancel(id: String) {
    val sender = senders[id]
    thread { if (sender != null) sender.cancel() else receiver.cancel(id) }
  }

  // Transfers

  private fun add(transfer: Transfer) {
    transfers.add(0, transfer)
    while (transfers.size > 30) transfers.remove(transfers.lastOrNull { !it.running } ?: break)
    ReceiveService.start(context)
    changed()
  }

  override fun started(id: String, from: String, names: List<String>, bytes: Long) {
    main.post { add(Transfer(id, true, from.take(60), names.take(1), names.size, bytes)) }
  }

  private val shown = ConcurrentHashMap<String, Long>()

  override fun progress(id: String, bytes: Long) {
    val now = System.currentTimeMillis()
    if (now - (shown[id] ?: 0) < 150) return
    shown[id] = now
    main.post { change(id) { state = "active"; sent = bytes } }
  }

  override fun waiting(id: String) { main.post { change(id) { state = "waiting" } } }

  override fun done(id: String, files: List<Uri>) {
    main.post {
      val i = transfers.indexOfFirst { it.id == id }
      if (i >= 0) transfers[i] = transfers[i].with(files.take(50).map { it.toString() })
      end(id, "done", null)
      transfers.getOrNull(i)?.let { ReceiveService.arrived(context, it) }
    }
  }

  override fun failed(id: String, reason: String?) { main.post { end(id, if (reason == null) "cancelled" else "failed", reason) } }

  private fun change(id: String, edit: Transfer.() -> Unit) {
    transfers.find { it.id == id && it.running }?.edit()
    ReceiveService.update(context)
    changed()
  }

  private fun end(id: String, state: String, error: String?) {
    senders.remove(id)
    shown.remove(id)
    change(id) {
      this.state = state
      this.error = error
      if (state == "done") sent = bytes
    }
    keep()
  }

  private fun keep() = prefs.edit().putString("transfers", JSONArray(transfers.map { it.json() }).toString()).apply()

  fun clear() {
    transfers.removeAll { !it.running }
    keep()
    changed()
  }

  /** Names of the received files, in order. Null for ones that were deleted. */
  fun names(id: String): List<String?> = transfers.find { it.id == id }?.files.orEmpty().map { file ->
    try {
      context.contentResolver.query(Uri.parse(file), arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
        ?.use { if (it.moveToFirst()) it.getString(0) else null }
    } catch (e: Exception) { Log.w(TAG, "Could not look up $file", e); null }
  }

  /** Opens one received file, or Downloads if there is no index and there were several. */
  fun open(id: String, index: Int?): Boolean {
    val transfer = transfers.find { it.id == id } ?: return false
    val intent = if (index == null) opener(context, transfer) else viewer(context, Uri.parse(transfer.files.getOrNull(index) ?: return false))
    return try { context.startActivity(intent); true } catch (e: Exception) { Log.w(TAG, "Could not open", e); false }
  }

  fun opener(context: Context, transfer: Transfer): Intent {
    val uri = transfer.files.singleOrNull()?.let(Uri::parse)
      ?: return Intent(android.app.DownloadManager.ACTION_VIEW_DOWNLOADS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
    return viewer(context, uri)
  }

  private fun viewer(context: Context, uri: Uri) =
    Intent(Intent.ACTION_VIEW).setDataAndType(uri, context.contentResolver.getType(uri))
      .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)

  // Awake

  private val wake by lazy { context.getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "mysend:transfer") }
  @Suppress("DEPRECATION") // Its replacement only works while the screen is on.
  private val wifi by lazy { context.getSystemService(WifiManager::class.java).createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "mysend:transfer") }

  /** Keeps the phone and its Wi-Fi awake meanwhile. Both locks count how often they are taken. */
  @SuppressLint("WakelockTimeout") // Connections have timeouts of their own.
  override fun <T> awake(run: () -> T): T {
    wake.acquire()
    wifi.acquire()
    try { return run() } finally { wifi.release(); wake.release() }
  }

  /** Everything the app shows, as JSON. */
  fun state(): String {
    val list = devices.values.sortedWith(compareBy({ it.getString("address") !in online }, { it.getString("name").lowercase() })).map {
      val address = it.getString("address")
      JSONObject().put("address", address).put("name", it.getString("name")).put("kind", it.getString("kind"))
        .put("online", address in online).put("asking", address in asking)
    }
    return JSONObject().put("tailscale", address != null).put("devices", JSONArray(list))
      .put("requests", JSONArray(requests.values.toList())).put("preparing", preparing).put("problem", problem)
      .put("staged", staged?.let { JSONObject().put("title", Transfer("", false, "", it.names.take(1), it.files.size, 0).title).put("bytes", it.bytes) })
      .put("transfers", JSONArray(transfers.map { it.json() }))
      .put("notifications", NotificationManagerCompat.from(context).areNotificationsEnabled())
      .put("readyHidden", ReceiveService.hidden(context))
      .put("battery", context.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(context.packageName))
      .toString()
  }

  /** Tailscale gives every device an address in 100.64.0.0/10. */
  private fun isTailscale(address: Inet4Address) = address.address.let { it[0].toInt() == 100 && (it[1].toInt() and 0xC0) == 64 }

  /** Emulators reach the Mac without Tailscale. */
  private val emulator get() = Build.HARDWARE == "ranchu"
}
