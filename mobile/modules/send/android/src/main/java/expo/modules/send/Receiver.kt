package expo.modules.send

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteConstraintException
import android.net.Uri
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.util.Log
import android.webkit.MimeTypeMap
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlin.concurrent.thread
import org.json.JSONArray
import org.json.JSONObject

class Item(val path: String, val size: Long)

/** Waits for other devices and saves what they send. Each connection gets its own thread. */
class Receiver(private val context: Context, private val host: Host) {
  /** Called on background threads. */
  interface Host {
    fun isAllowed(address: String): Boolean
    fun hello(address: String, message: JSONObject): JSONObject
    fun started(id: String, from: String, names: List<String>, bytes: Long)
    fun progress(id: String, bytes: Long)
    /** The connection dropped. The sender may pick it up again. */
    fun waiting(id: String)
    fun done(id: String, files: List<Uri>)
    /** Without a reason, someone cancelled it. */
    fun failed(id: String, reason: String?)
    fun <T> awake(run: () -> T): T
  }

  /** A transfer that isn't finished. It outlives its connection, so it can resume. */
  private class Partial(val files: List<Item>, val folders: Map<String, String>) {
    val uris = mutableListOf<Uri>()
    var file = 0
    var offset = 0L
    @Volatile var link: Link? = null
    /** Counts connections, so a timeout can tell whether the sender came back. */
    @Volatile var visits = 0
  }

  private val main = Handler(Looper.getMainLooper())
  private val partials = ConcurrentHashMap<String, Partial>()
  /** Finished or cancelled transfers, in case the sender missed the answer and asks again. */
  private val ended = ConcurrentHashMap<String, String>()
  private var server: ServerSocket? = null
  private val listening get() = server?.isClosed == false
  /** Where to listen, also while that isn't working. */
  private var wanted: InetAddress? = null
  private val retry = Runnable { wanted?.let(::listen) }

  /** Other networks can't reach it, because it listens only on the Tailscale address. Runs on the main thread. */
  fun listen(address: InetAddress) {
    if (listening && server?.inetAddress == address) return
    stop()
    wanted = address
    val server = ServerSocket()
    try {
      server.reuseAddress = true
      server.bind(InetSocketAddress(address, PORT))
    } catch (e: IOException) {
      Log.w(TAG, "Could not listen", e)
      server.close()
      main.postDelayed(retry, 5000)
      return
    }
    this.server = server
    thread(name = "accept", isDaemon = true) {
      while (true) {
        val socket = try { server.accept() } catch (e: IOException) {
          if (server.isClosed) break
          // Android can close the socket underneath. The server doesn't notice, and accepting would fail forever.
          Log.w(TAG, "Stopped listening, starting again", e)
          server.close()
          // Otherwise a locked phone could fall asleep before it listens again.
          host.awake { Thread.sleep(1000); main.post(retry) }
          break
        }
        val link = try { Link(socket) } catch (e: IOException) {
          Log.i(TAG, "Missed a connection: $e")
          socket.close()
          continue
        }
        thread(name = "receive", isDaemon = true) { host.awake { serve(link) } }
      }
    }
  }

  fun stop() {
    wanted = null
    main.removeCallbacks(retry)
    server?.close()
    server = null
  }

  private fun serve(link: Link) {
    var id: String? = null
    try {
      val address = Hub.peer(link)
      val allowed = host.isAllowed(address)
      val message = link.receive(if (allowed) 32 shl 20 else 65536)
      when (message.optString("type")) {
        "hello" -> link.send(host.hello(address, message))
        "cancel" -> if (allowed) drop(message.getString("id"), null)
        "send" -> if (!allowed) link.finish(Link.message("denied")) else {
          id = message.getString("id")
          receive(id, message, link)
        }
      }
    } catch (e: IOException) {
      Log.i(TAG, "Disconnected: $e")
    } catch (e: Exception) {
      Log.w(TAG, "Could not receive", e)
      val reason = if (e is Refused) e.message!! else "This phone could not save the files"
      id?.let { drop(it, reason) }
      link.finish(Link.message("error").put("message", reason))
    } finally { link.close() }
  }

  /** Cancels from this side and tells the sender. */
  fun cancel(id: String) {
    val link = partials[id]?.link
    drop(id, null)
    link?.finish(Link.message("cancel"))
  }

  private fun drop(id: String, reason: String?) {
    ended.putIfAbsent(id, "cancel")
    val partial = partials.remove(id) ?: return
    synchronized(partial.uris) { partial.uris.toList() }.forEach { delete(it) }
    host.failed(id, reason)
  }

  private fun delete(uri: Uri) { try { context.contentResolver.delete(uri, null, null) } catch (e: Exception) { Log.w(TAG, "Could not delete $uri", e) } }

  private fun receive(id: String, message: JSONObject, link: Link) {
    try { UUID.fromString(id) } catch (e: IllegalArgumentException) { throw Refused("This phone could not read the list of files") }
    when (ended[id]) {
      "done" -> {
        link.send(Link.message("ready").put("file", message.getJSONArray("files").length()).put("offset", 0))
        return link.finish(Link.message("done"))
      }
      "cancel" -> return link.finish(Link.message("cancel"))
    }
    // The previous connection may not have noticed that it is dead.
    partials[id]?.link?.close()
    val partial = partials[id] ?: start(id, message)
    synchronized(partial) {
      partial.link = link
      val visit = ++partial.visits
      try {
        link.send(Link.message("ready").put("file", partial.file).put("offset", partial.offset))
        save(id, partial, link)
      } catch (e: IOException) {
        if (partials[id] !== partial) return
        host.waiting(id)
        main.postDelayed({ if (partial.visits == visit) thread { drop(id, "The connection was lost") } }, 180_000)
        throw e
      }
      // Files stay hidden from other apps until the whole transfer is here.
      partial.uris.forEachIndexed { i, uri -> show(uri, partial.files[i].path.substringAfterLast('/')) }
      ended[id] = "done"
      partials.remove(id)
      host.done(id, partial.uris)
    }
    link.finish(Link.message("done"))
  }

  /** Android adds a number if the name is taken, but fails if its index still lists a file that was deleted. */
  private fun show(uri: Uri, name: String) {
    for (n in 1..100) try {
      val values = ContentValues().apply {
        put(MediaStore.MediaColumns.IS_PENDING, 0)
        if (n > 1) put(MediaStore.MediaColumns.DISPLAY_NAME, Selection.numbered(name, n))
      }
      context.contentResolver.update(uri, values, null, null)
      return
    } catch (e: SQLiteConstraintException) { Log.i(TAG, "$name is still listed") }
    throw Refused("This phone could not save the files")
  }

  private fun start(id: String, message: JSONObject): Partial {
    val files = items(message.getJSONArray("files")) ?: throw Refused("This phone could not read the list of files")
    val bytes = files.sumOf { it.size }
    if (bytes >= Environment.getExternalStorageDirectory().usableSpace) throw Refused("There isn't enough space on ${Hub.name}")
    val names = files.map { it.path.substringBefore('/') }.distinct()
    // A folder that was sent before gets a number, so the two don't mix.
    val root = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), FOLDER)
    val folders = files.filter { '/' in it.path }.map { it.path.substringBefore('/') }.distinct().associateWith { name ->
      generateSequence(1) { it + 1 }.map { if (it == 1) name else "$name $it" }.first { !File(root, it).exists() }
    }
    val partial = Partial(files, folders)
    partials[id] = partial
    host.started(id, message.optString("name").ifEmpty { "another device" }, names, bytes)
    return partial
  }

  private fun save(id: String, partial: Partial, link: Link) {
    val bytes = ByteArray(262_144)
    var done = partial.files.take(partial.file).sumOf { it.size } + partial.offset
    while (partial.file < partial.files.size) {
      val item = partial.files[partial.file]
      if (partial.uris.size == partial.file) create(partial, item)
      context.contentResolver.openFileDescriptor(partial.uris[partial.file], "rw")!!.use { file ->
        FileOutputStream(file.fileDescriptor).use { output ->
          output.channel.position(partial.offset)
          while (partial.offset < item.size) {
            val count = link.read(bytes, minOf(bytes.size.toLong(), item.size - partial.offset).toInt())
            if (partials[id] !== partial) throw IOException("Cancelled")
            try { output.write(bytes, 0, count) } catch (e: IOException) { throw Refused("This phone could not save the files") }
            partial.offset += count
            done += count
            host.progress(id, done)
          }
        }
      }
      partial.file++
      partial.offset = 0
    }
  }

  private fun create(partial: Partial, item: Item) {
    val name = item.path.substringAfterLast('/')
    val top = item.path.substringBefore('/')
    val folder = if ('/' in item.path) "/" + (partial.folders.getValue(top) + item.path.removePrefix(top)).substringBeforeLast('/') else ""
    val type = MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())
    val values = ContentValues().apply {
      put(MediaStore.MediaColumns.DISPLAY_NAME, name)
      put(MediaStore.MediaColumns.MIME_TYPE, type ?: "application/octet-stream")
      put(MediaStore.MediaColumns.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/$FOLDER$folder")
      put(MediaStore.MediaColumns.IS_PENDING, 1)
    }
    val uri = context.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
      ?: throw Refused("This phone could not save the files")
    synchronized(partial.uris) { partial.uris.add(uri) }
  }

  companion object {
    const val FOLDER = "MySend"

    /** Null if a path would leave the folder that files are saved to. */
    fun items(json: JSONArray): List<Item>? {
      val items = (0 until json.length()).map { json.getJSONObject(it).run { Item(getString("path"), getLong("size")) } }
      return items.takeIf { it.isNotEmpty() && it.all { item -> item.size >= 0 && isSafe(item.path) } }
    }

    fun isSafe(path: String) = '\u0000' !in path &&
      path.split('/').all { it.isNotEmpty() && it != "." && it != ".." && it.toByteArray().size < 256 }
  }
}
