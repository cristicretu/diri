package dev.dirijor.android.data

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import dev.dirijor.android.model.json
import dev.dirijor.android.model.objects
import dev.dirijor.android.model.str
import org.json.JSONArray
import org.json.JSONObject
import java.net.URI
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class Mac(val base: String, val token: String) {
    val name: String = URI(base).host.orEmpty().let { host ->
        if (host.isEmpty() || host[0].isDigit() || ':' in host) "Your Mac" else host.substringBefore('.')
    }
    override fun toString() = "Mac($base)"
}

/** Paired Macs, sealed with a key that never leaves this phone's Keystore. */
class Vault(context: Context) {
    private val prefs = context.getSharedPreferences("macs", Context.MODE_PRIVATE)

    fun load(): List<Mac> {
        val sealed = prefs.getString(KEY, null) ?: return emptyList()
        return runCatching {
            val bytes = Base64.decode(sealed, Base64.NO_WRAP)
            val cipher = Cipher.getInstance(MODE).apply { init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, bytes, 0, IV)) }
            JSONArray(String(cipher.doFinal(bytes, IV, bytes.size - IV))).objects().map { Mac(it.str("base"), it.str("token")) }
        }.getOrElse { emptyList() } // the Keystore was reset: pairing again is the only way back
    }

    fun save(macs: List<Mac>) {
        if (macs.isEmpty()) { prefs.edit().clear().apply(); return }
        val plain = JSONArray().also { a -> macs.forEach { a.put(json("base" to it.base, "token" to it.token)) } }
        val cipher = Cipher.getInstance(MODE).apply { init(Cipher.ENCRYPT_MODE, key()) }
        prefs.edit().putString(KEY, Base64.encodeToString(cipher.iv + cipher.doFinal(plain.toString().toByteArray()), Base64.NO_WRAP)).apply()
    }

    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(
                KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .build(),
            )
            generateKey()
        }
    }

    private companion object { const val ALIAS = "macs"; const val KEY = "sealed"; const val MODE = "AES/GCM/NoPadding"; const val IV = 12 }
}

/** Drafts, unsent messages and the choices of the last new session. */
class Notebook(context: Context) {
    private val prefs = context.getSharedPreferences("app", Context.MODE_PRIVATE)
    operator fun get(key: String): String = prefs.getString(key, null).orEmpty()
    operator fun set(key: String, value: String) { prefs.edit().apply { if (value.isEmpty()) remove(key) else putString(key, value) }.apply() }
    fun json(key: String): JSONObject = runCatching { JSONObject(get(key)) }.getOrElse { JSONObject() }
    fun forget(prefix: String) { prefs.edit().apply { prefs.all.keys.filter { it.startsWith(prefix) }.forEach(::remove) }.apply() }
}
