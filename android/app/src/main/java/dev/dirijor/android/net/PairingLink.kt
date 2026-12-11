package dev.dirijor.android.net

import java.net.URI
import java.net.URLDecoder

/** The link behind the Mac's pairing code: http://host:7380/?token=… */
class PairingLink private constructor(val base: String, val token: String) {
    // Never the token: this ends up in logs and crash reports.
    override fun toString() = "PairingLink($base)"

    companion object {
        fun parse(text: String): PairingLink? {
            val uri = runCatching { URI(text.trim()) }.getOrNull() ?: return null
            val scheme = uri.scheme?.lowercase() ?: return null
            if (scheme != "http" && scheme != "https") return null
            val host = uri.host?.takeIf { it.isNotEmpty() } ?: return null
            if (uri.rawUserInfo != null || uri.rawFragment != null) return null
            val tokens = uri.rawQuery.orEmpty().split('&').mapNotNull { item ->
                item.split('=', limit = 2).takeIf { it.size == 2 && it[0] == "token" }?.get(1)
            }
            val token = tokens.singleOrNull()?.let { runCatching { URLDecoder.decode(it, "UTF-8") }.getOrNull() }
            // A header must not be split by what a code carries.
            if (token.isNullOrEmpty() || token.any { it.code <= 32 || it.code > 126 }) return null
            return PairingLink("$scheme://$host" + if (uri.port > 0) ":${uri.port}" else "", token)
        }
    }
}
