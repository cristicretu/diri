package dev.dirijor.android.ui

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.Settings
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import dev.dirijor.android.data.AppModel
import dev.dirijor.android.net.PairingLink
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

@Composable
fun ConnectScreen(app: AppModel, back: (() -> Unit)?, connected: () -> Unit) {
    val context = LocalContext.current
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()
    var problem by rememberSaveable { mutableStateOf("") }
    var blocked by rememberSaveable { mutableStateOf(false) }
    var scanning by rememberSaveable { mutableStateOf(false) }
    var trying by remember { mutableStateOf<Job?>(null) }

    fun connect(text: String) {
        scanning = false
        problem = ""
        blocked = false
        trying = scope.launch {
            val answer = app.connect(text)
            trying = null
            if (answer == null) connected() else problem = answer
        }
    }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { yes ->
        if (yes) { problem = ""; scanning = true } else {
            problem = "Diri can’t use the camera. Allow it in Settings, or paste the link from your Mac."
            // Android stops asking after the second no, and then only Settings helps.
            blocked = !(context as Activity).shouldShowRequestPermissionRationale(Manifest.permission.CAMERA)
        }
    }

    if (scanning) {
        BackHandler { scanning = false }
        Bars(dark = true)
        Box(Modifier.fillMaxSize().background(Color.Black)) {
            var wrong by remember { mutableStateOf(false) }
            Scanner(Modifier.fillMaxSize(), { scanning = false; problem = "The camera didn’t start. Close other apps that use it, or paste the link from your Mac." }) { text ->
                if (PairingLink.parse(text) != null) connect(text) else wrong = true
            }
            Column(Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing), Arrangement.SpaceBetween) {
                Box(Modifier.padding(8.dp).background(Color.Black.copy(.5f), androidx.compose.foundation.shape.CircleShape)) { IconTap(Icons.close, "Close camera", Color.White) { scanning = false } }
                Text(
                    if (wrong) "That isn’t a pairing code from Diri. Use the one in Phone access on your Mac." else "Point at the code on your Mac",
                    Modifier.align(Alignment.CenterHorizontally).padding(24.dp).background(Color.Black.copy(.6f), androidx.compose.foundation.shape.RoundedCornerShape(14.dp))
                        .padding(horizontal = 16.dp, vertical = 10.dp).semantics { liveRegion = LiveRegionMode.Polite },
                    style = Type.small, color = Color.White, textAlign = TextAlign.Center,
                )
            }
        }
        return
    }

    Column(Modifier.fillMaxSize().background(ink.surface1)) {
        if (back != null) TopBar({}, back)
        Box(Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing).verticalScroll(rememberScrollState()), Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 480.dp).padding(horizontal = 24.dp, vertical = if (back == null) 56.dp else 24.dp)) {
                Text(if (back == null) "Connect your Mac" else "Connect another Mac", Modifier.semantics { heading() }, style = Type.page)
                Spacer(Modifier.height(24.dp))
                Step("1", "On your Mac, open Diri’s settings and turn on Phone access.")
                Step("2", "Your phone reaches your Mac through Tailscale. Install it on both and sign in with the same account.")
                Press("Get Tailscale", Weight.Quiet, Modifier.padding(start = 12.dp), color = ink.link) {
                    runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://tailscale.com/download/android"))) }
                }
                Step("3", "Scan the code your Mac shows, or copy its link and paste it here.")
                Spacer(Modifier.height(20.dp))
                if (problem.isNotEmpty()) {
                    Text(problem, Modifier.padding(bottom = 16.dp).semantics { liveRegion = LiveRegionMode.Assertive }, style = Type.small, color = ink.failed)
                    if (blocked) Press("Open Settings", Weight.Plain, Modifier.fillMaxWidth().padding(bottom = 12.dp)) {
                        context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null)))
                    }
                }
                if (trying != null) {
                    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp), Arrangement.spacedBy(10.dp, Alignment.CenterHorizontally), Alignment.CenterVertically) {
                        Working(size = 16.dp)
                        Text("Connecting", style = Type.label)
                    }
                    Press("Cancel", Weight.Plain, Modifier.fillMaxWidth().padding(top = 12.dp)) { trying?.cancel(); trying = null }
                } else {
                    Press("Scan pairing code", Weight.Filled, Modifier.fillMaxWidth()) {
                        problem = ""
                        if (context.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) scanning = true else permission.launch(Manifest.permission.CAMERA)
                    }
                    Press("Paste link", Weight.Plain, Modifier.fillMaxWidth().padding(top = 12.dp)) {
                        scope.launch {
                            val text = clipboard.getClipEntry()?.clipData?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(context)?.toString().orEmpty()
                            if (text.isBlank()) problem = "There’s no pairing link to paste. On your Mac, choose Copy link under Phone access." else connect(text)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun Step(number: String, text: String) = Row(Modifier.padding(vertical = 8.dp), Arrangement.spacedBy(12.dp)) {
    Text(number, Modifier.widthIn(min = 14.dp), style = Type.body, color = ink.muted)
    Text(text, style = Type.body)
}
