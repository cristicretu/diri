package dev.dirijor.android.net

import dev.dirijor.android.model.str
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.channels.trySendBlocking
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.suspendCancellableCoroutine
import org.json.JSONObject
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.util.concurrent.Executors
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/** The Mac answered, and the answer was no. [message] is its own sentence. */
class Refused(val code: Int, val reason: String) : IOException(reason)

/** Something answered, but not the way Diri does. */
class NotDiri : IOException("Not a Diri answer")

fun enc(s: String): String = URLEncoder.encode(s, "UTF-8").replace("+", "%20")

/** One Mac's phone gateway. */
class Api(private val base: String, private val token: String) {

    suspend fun get(path: String, timeout: Int = 15_000): JSONObject = call("GET", path, null, timeout)
    suspend fun post(path: String, body: JSONObject = JSONObject(), timeout: Int = 15_000): JSONObject = call("POST", path, body, timeout)

    private fun open(method: String, path: String, timeout: Int): HttpURLConnection =
        (URL(base + path).openConnection() as HttpURLConnection).apply {
            requestMethod = method
            connectTimeout = minOf(timeout, 10_000)
            readTimeout = timeout
            instanceFollowRedirects = false // a redirect would carry the token elsewhere
            useCaches = false
            setRequestProperty("X-Diri-Token", token)
        }

    private suspend fun call(method: String, path: String, body: JSONObject?, timeout: Int): JSONObject =
        suspendCancellableCoroutine { done ->
            val conn = open(method, path, timeout)
            done.invokeOnCancellation { pool.execute { conn.disconnect() } }
            pool.execute {
                try {
                    if (body != null) {
                        val bytes = body.toString().toByteArray()
                        conn.doOutput = true
                        conn.setFixedLengthStreamingMode(bytes.size)
                        conn.setRequestProperty("Content-Type", "application/json")
                        conn.outputStream.use { it.write(bytes) }
                    }
                    val code = conn.responseCode
                    val text = (if (code < 400) conn.inputStream else conn.errorStream)?.use { it.limited(MAX_BODY) }.orEmpty()
                    if (code !in 200..299) throw Refused(code, sentence(text))
                    done.resume(if (text.isBlank()) JSONObject() else runCatching { JSONObject(text) }.getOrElse { throw NotDiri() })
                } catch (e: Throwable) {
                    if (done.isActive) done.resumeWithException(e as? IOException ?: IOException(e.javaClass.simpleName))
                }
            }
        }

    /** Ends when the Mac hangs up or goes quiet; collecting again reconnects. */
    fun events(path: String): Flow<ServerEvent> = callbackFlow {
        val conn = open("GET", path, QUIET)
        conn.setRequestProperty("Accept", "text/event-stream")
        pool.execute {
            try {
                val code = conn.responseCode
                if (code != 200) throw Refused(code, sentence(conn.errorStream?.use { it.limited(MAX_BODY) }.orEmpty()))
                val parser = SseParser()
                conn.inputStream.bufferedReader().useLines { lines ->
                    for (line in lines) {
                        val event = parser.line(line) ?: continue
                        if (trySendBlocking(event).isFailure) return@useLines
                    }
                }
                close(IOException("The stream ended"))
            } catch (e: Throwable) {
                close(e as? IOException ?: IOException(e.javaClass.simpleName))
            }
        }
        awaitClose { pool.execute { conn.disconnect() } }
    }

    private fun sentence(body: String): String =
        runCatching { JSONObject(body).str("error") }.getOrNull().orEmpty()

    private companion object {
        /** The Mac sends something at least every 15 seconds. */
        const val QUIET = 40_000
        const val MAX_BODY = 32 shl 20
        val pool = Executors.newCachedThreadPool { r -> Thread(r, "diri-net").apply { isDaemon = true } }

        fun InputStream.limited(max: Int): String {
            val out = java.io.ByteArrayOutputStream()
            val buffer = ByteArray(16 * 1024)
            while (true) {
                val n = read(buffer)
                if (n < 0) return out.toString("UTF-8")
                out.write(buffer, 0, n)
                if (out.size() > max) throw NotDiri()
            }
        }
    }
}
