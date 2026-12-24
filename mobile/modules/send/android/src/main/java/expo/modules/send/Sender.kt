package expo.modules.send

import android.content.Context
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/** Files picked or shared on this phone. They stay open, because Android takes access back once the app closes. */
class Selection(private val open: List<ParcelFileDescriptor>, val files: List<Item>) {
  val bytes get() = files.sumOf { it.size }
  val names get() = files.map { it.path }
  fun stream(index: Int) = FileInputStream(open[index].fileDescriptor)
  fun close() = open.forEach { it.close() }

  companion object {
    /** Blocks while it copies files that only exist online. */
    fun of(context: Context, uris: List<Uri>): Selection {
      val open = mutableListOf<ParcelFileDescriptor>()
      val files = mutableListOf<Item>()
      val used = mutableSetOf<String>()
      try {
        // Other schemes could point at this app's own private files.
        for (uri in uris.filter { it.scheme == "content" }) {
          val name = name(context, uri)
          var file = context.contentResolver.openFileDescriptor(uri, "r") ?: throw IOException("Could not open $name")
          if (file.statSize < 0) file = file.use { copy(context, it) }
          open += file
          val unique = generateSequence(1) { it + 1 }.map { numbered(name, it) }.first { used.add(it.lowercase()) }
          files += Item(unique, file.statSize)
        }
      } catch (e: Exception) {
        open.forEach { it.close() }
        throw e
      }
      return Selection(open, files)
    }

    private fun name(context: Context, uri: Uri): String {
      val name = context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
        ?.use { if (it.moveToFirst()) it.getString(0) else null }
      return (name ?: uri.lastPathSegment ?: "file").substringAfterLast('/').ifBlank { "file" }
    }

    /** "photo.jpg" becomes "photo 2.jpg". */
    fun numbered(name: String, n: Int): String {
      val dot = name.lastIndexOf('.').takeIf { it > 0 } ?: name.length
      return if (n == 1) name else "${name.take(dot)} $n${name.drop(dot)}"
    }

    /** The size has to be known up front. The copy is deleted right away and disappears once it is closed. */
    private fun copy(context: Context, from: ParcelFileDescriptor): ParcelFileDescriptor {
      val file = File.createTempFile("send", null, context.cacheDir)
      try {
        FileInputStream(from.fileDescriptor).use { input -> file.outputStream().use { input.copyTo(it) } }
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
      } finally { file.delete() }
    }
  }
}

/** Sends one selection to one device. Picks up where it left off if the connection drops. */
class Sender(private val selection: Selection, private val address: String) {
  val id = UUID.randomUUID().toString()
  @Volatile private var link: Link? = null
  @Volatile private var cancelled = false

  /** Blocks until the other device has saved everything. */
  fun run(onProgress: (Long) -> Unit, onWaiting: () -> Unit) {
    var reached = false
    var failures = 0
    var progress = System.currentTimeMillis()
    while (true) try {
      return attempt {
        reached = true
        failures = 0
        progress = System.currentTimeMillis()
        onProgress(it)
      }
    } catch (e: IOException) {
      if (cancelled) throw Cancelled()
      failures++
      if (!reached && failures == 2) throw Refused("Could not reach MySend on the other device. Check that it's online and running.")
      if (System.currentTimeMillis() - progress > PATIENCE) throw Refused("The connection was lost")
      onWaiting()
      Thread.sleep(minOf(5000L, failures * 1000L))
    }
  }

  /** Call from a background thread. */
  fun cancel() {
    cancelled = true
    link?.close()
    // The receiver would otherwise wait for this transfer to resume.
    try { Hub.connect(address, 4000).finish(Link.message("cancel").put("id", id)) } catch (_: IOException) {}
  }

  private fun attempt(onProgress: (Long) -> Unit) {
    if (cancelled) throw Cancelled()
    val link = Hub.connect(address, 10_000)
    this.link = link
    try {
      if (cancelled) throw Cancelled()
      val files = selection.files
      val list = JSONArray(files.map { JSONObject().put("path", it.path).put("size", it.size) })
      link.send(Link.message("send").put("id", id).put("name", Hub.name).put("kind", "android").put("files", list))
      val ready = answer(link)
      val first = ready.optInt("file", -1)
      val offset = ready.optLong("offset", -1)
      if (ready.getString("type") != "ready" || first !in 0..files.size || offset < 0) throw Refused("The other device sent something unexpected")

      var done = files.take(first).sumOf { it.size } + offset
      onProgress(done)
      val bytes = ByteArray(262_144)
      for (index in first until files.size) {
        val start = if (index == first) offset else 0
        // Not closed here, because the file has to stay open in case this is tried again.
        val input = selection.stream(index)
        var left = files[index].size - start
        try { input.channel.position(start) } catch (e: IOException) { throw unreadable(files[index]) }
        while (left > 0) {
          val count = try { input.read(bytes, 0, minOf(bytes.size.toLong(), left).toInt()) } catch (e: IOException) { throw unreadable(files[index]) }
          if (count <= 0) throw unreadable(files[index])
          // The receiver only writes now if it wants to stop.
          if (link.hasMessage) answer(link)
          link.write(bytes, count)
          left -= count
          done += count
          onProgress(done)
        }
      }
      // The last bytes can still be on their way, or being saved.
      link.timeout(90_000)
      if (answer(link).getString("type") != "done") throw Refused("The other device sent something unexpected")
    } finally { link.close() }
  }

  /** Ends the transfer on both sides. */
  private fun unreadable(item: Item): Refused {
    cancel()
    return Refused("Could not read ${item.path}")
  }

  private fun answer(link: Link): JSONObject {
    val message = link.receive()
    when (message.optString("type")) {
      "denied" -> throw Refused("The other device doesn't allow this phone yet")
      "cancel" -> throw Refused("Cancelled on the other device")
      "error" -> throw Refused(message.optString("message").ifEmpty { "The other device could not save the files" })
    }
    return message
  }

  private companion object { const val PATIENCE = 120_000L }
}
