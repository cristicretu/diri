package dev.dirijor.android.model

import org.json.JSONArray
import org.json.JSONObject

// The Mac adds fields over time and sends null for "none", so every read here
// forgives: a missing or odd value becomes the empty one.

fun JSONObject.str(key: String): String = if (isNull(key)) "" else optString(key)
fun JSONObject.flag(key: String): Boolean = optBoolean(key, false)
fun JSONObject.num(key: String): Long = if (isNull(key)) 0 else optDouble(key, 0.0).let { if (it.isNaN()) 0 else it.toLong() }
fun JSONObject.int(key: String): Int = num(key).toInt()

fun JSONArray?.objects(): List<JSONObject> = this?.let { a -> (0 until a.length()).mapNotNull { a.optJSONObject(it) } } ?: emptyList()
fun JSONArray?.strings(): List<String> =
    this?.let { a -> (0 until a.length()).filter { !a.isNull(it) }.map { a.optString(it) } } ?: emptyList()

fun json(vararg pairs: Pair<String, Any?>): JSONObject = JSONObject().apply {
    for ((key, value) in pairs) when (value) {
        null -> {}
        is List<*> -> put(key, JSONArray().also { a -> value.forEach { item -> a.put(item) } })
        else -> put(key, value)
    }
}
