package expo.modules.send

import java.io.BufferedInputStream
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import org.json.JSONObject

const val TAG = "MySend"

/** Every device listens on this port, on its Tailscale address only. */
const val PORT = 3031

/** Ends a transfer for good. A plain [IOException] means the connection dropped, so trying again may help. */
class Refused(message: String) : Exception(message)

/** Either side chose to stop. */
class Cancelled : Exception("Cancelled")

/** A connection to another device. Messages are one line of JSON, and file contents follow as raw bytes. */
class Link(private val socket: Socket) {
  private val input = BufferedInputStream(socket.getInputStream(), 65536)
  private val output = socket.getOutputStream()

  init { socket.soTimeout = 30_000 }

  val peer: String get() = (socket.remoteSocketAddress as InetSocketAddress).address.hostAddress!!

  /** Whether a message is waiting to be read. */
  val hasMessage get() = input.available() > 0

  fun timeout(ms: Int) { socket.soTimeout = ms }
  fun close() = try { socket.close() } catch (_: IOException) {}

  fun send(message: JSONObject) { output.write((message.toString() + "\n").toByteArray()) }
  fun write(bytes: ByteArray, count: Int) = output.write(bytes, 0, count)

  fun read(bytes: ByteArray, limit: Int): Int {
    val count = input.read(bytes, 0, limit)
    if (count < 0) throw IOException("The connection was lost")
    return count
  }

  fun receive(limit: Int = 65536): JSONObject {
    val line = java.io.ByteArrayOutputStream()
    while (true) {
      val byte = input.read()
      if (byte < 0) throw IOException("The connection was lost")
      if (byte == '\n'.code) break
      line.write(byte)
      if (line.size() > limit) throw Refused("The other device sent something unexpected")
    }
    return try { JSONObject(line.toString("UTF-8")) } catch (e: org.json.JSONException) {
      throw Refused("The other device sent something unexpected. Check that both run the same version of MySend.")
    }
  }

  /** Says why a transfer ends. Reads what is still arriving, because closing early would discard the message. */
  fun finish(message: JSONObject) {
    try {
      send(message)
      socket.shutdownOutput()
      socket.soTimeout = 2000
      val end = System.currentTimeMillis() + 3000
      val bytes = ByteArray(65536)
      while (System.currentTimeMillis() < end && input.read(bytes) >= 0) Unit
    } catch (_: IOException) {}
    close()
  }

  companion object {
    fun message(type: String) = JSONObject().put("type", type)
  }
}
