package dev.dirijor.android.data

import android.app.Application
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import dev.dirijor.android.net.Api
import dev.dirijor.android.net.NotDiri
import dev.dirijor.android.net.PairingLink
import dev.dirijor.android.net.Refused
import kotlinx.coroutines.withTimeoutOrNull
import java.io.IOException

class AppModel(app: Application) : AndroidViewModel(app) {
    private val vault = Vault(app)
    val notebook = Notebook(app)

    /** The one in use comes first. */
    var macs by mutableStateOf(vault.load())
        private set
    var link by mutableStateOf(macs.firstOrNull()?.let(::linkTo))
        private set

    /** Pairing links carry an address, not a name, so two Macs are told apart by it. */
    fun label(mac: Mac) = if (macs.count { it.name == mac.name } > 1) "${mac.name} (${mac.base.substringAfter("://").substringBeforeLast(':')})" else mac.name

    private fun linkTo(mac: Mac) = MacLink(mac, getApplication(), notebook, viewModelScope)

    /** Null when it worked, else what to tell the person. Never the Mac's own words: they could hold the link. */
    suspend fun connect(text: String): String? {
        val pairing = PairingLink.parse(text) ?: return "That isn’t a pairing code from Diri. Use the one in Phone access on your Mac."
        try {
            val answer = withTimeoutOrNull(20_000) { Api(pairing.base, pairing.token).get("/api/sessions") } ?: return MacLink.UNREACHED
            if (answer.optJSONArray("sessions") == null) throw NotDiri()
        } catch (e: Refused) {
            return when (e.code) {
                401 -> MacLink.CODE_OLD
                403 -> MacLink.OTHER_ACCOUNT
                else -> MacLink.MISMATCH
            }
        } catch (e: NotDiri) {
            return MacLink.MISMATCH
        } catch (e: IOException) {
            return MacLink.UNREACHED
        }
        use(Mac(pairing.base, pairing.token))
        return null
    }

    fun use(mac: Mac) {
        macs = listOf(mac) + macs.filter { it.base != mac.base }
        vault.save(macs)
        link = linkTo(mac)
    }

    fun forget(mac: Mac) {
        macs = macs.filter { it.base != mac.base }
        vault.save(macs)
        notebook.forget("draft:${mac.base}:")
        notebook["outbox:${mac.base}"] = ""
        if (link?.mac?.base == mac.base) link = macs.firstOrNull()?.let(::linkTo)
    }
}
