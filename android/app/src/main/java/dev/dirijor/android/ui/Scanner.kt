package dev.dirijor.android.ui

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.graphics.ImageFormat
import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.params.OutputConfiguration
import android.hardware.camera2.params.SessionConfiguration
import android.media.Image
import android.media.ImageReader
import android.os.Handler
import android.os.HandlerThread
import android.view.Surface
import android.view.TextureView
import androidx.annotation.RequiresPermission
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import java.util.concurrent.Executor
import kotlin.math.abs
import kotlin.math.max

/** The camera, looking for a QR code. On only while it is on screen. */
@SuppressLint("MissingPermission") // asked for before this is shown
@Composable
fun Scanner(modifier: Modifier, onFailed: () -> Unit, onCode: (String) -> Unit) {
    val context = LocalContext.current
    val found by rememberUpdatedState(onCode)
    val failed by rememberUpdatedState(onFailed)
    val eye = remember { Eye(context, { failed() }) { found(it) } }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(eye) {
        val watch = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_START) eye.open() else if (event == Lifecycle.Event.ON_STOP) eye.close()
        }
        lifecycle.addObserver(watch)
        onDispose { lifecycle.removeObserver(watch); eye.close() }
    }
    AndroidView({ eye.view }, modifier)
}

private class Eye(private val context: Context, private val onFailed: () -> Unit, private val onCode: (String) -> Unit) : TextureView.SurfaceTextureListener {
    val view = TextureView(context).also { it.surfaceTextureListener = this }
    private val manager = context.getSystemService(CameraManager::class.java)
    private val main = Handler(context.mainLooper)
    private var thread: HandlerThread? = null
    private var camera: CameraDevice? = null
    private var reader: ImageReader? = null
    private var wanted = false
    private var width = 1280
    private var height = 720
    private var sensor = 90

    @RequiresPermission(Manifest.permission.CAMERA)
    fun open() { wanted = true; start() }

    fun close() {
        wanted = false
        camera?.close(); camera = null
        reader?.close(); reader = null
        thread?.quitSafely(); thread = null
    }

    @SuppressLint("MissingPermission")
    private fun start() {
        val texture = view.surfaceTexture ?: return
        if (!wanted || thread != null) return
        val worker = HandlerThread("diri-camera").apply { start() }
        thread = worker
        val handler = Handler(worker.looper)
        try {
            val ids = manager.cameraIdList
            val id = ids.firstOrNull { manager.getCameraCharacteristics(it)[CameraCharacteristics.LENS_FACING] == CameraCharacteristics.LENS_FACING_BACK } ?: ids.first()
            val facts = manager.getCameraCharacteristics(id)
            sensor = facts[CameraCharacteristics.SENSOR_ORIENTATION] ?: 90
            // Enough to read a code across a desk, small enough to read several times a second.
            facts[CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP]?.getOutputSizes(ImageFormat.YUV_420_888)
                ?.minByOrNull { abs(it.width * it.height - 1280 * 720) }?.let { width = it.width; height = it.height }
            texture.setDefaultBufferSize(width, height)
            frame()
            val images = ImageReader.newInstance(width, height, ImageFormat.YUV_420_888, 2).also { reader = it }
            images.setOnImageAvailableListener({ r -> runCatching { r.acquireLatestImage()?.use(::read) } }, handler)
            manager.openCamera(id, object : CameraDevice.StateCallback() {
                override fun onOpened(device: CameraDevice) { if (thread === worker) { camera = device; look(device, Surface(texture), images.surface, handler) } else device.close() }
                override fun onDisconnected(device: CameraDevice) = device.close()
                override fun onError(device: CameraDevice, error: Int) { device.close(); main.post(onFailed) }
            }, main)
        } catch (_: Exception) { // no camera, or another app holds it
            close()
            main.post(onFailed)
        }
    }

    private fun look(device: CameraDevice, preview: Surface, codes: Surface, handler: Handler) = try {
        val request = device.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW).apply {
            addTarget(preview); addTarget(codes)
            set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE)
        }
        device.createCaptureSession(SessionConfiguration(
            SessionConfiguration.SESSION_REGULAR, listOf(OutputConfiguration(preview), OutputConfiguration(codes)), Executor { handler.post(it) },
            object : CameraCaptureSession.StateCallback() {
                override fun onConfigured(session: CameraCaptureSession) { runCatching { session.setRepeatingRequest(request.build(), null, handler) } }
                override fun onConfigureFailed(session: CameraCaptureSession) { main.post(onFailed) }
            },
        ))
    } catch (_: Exception) { main.post(onFailed); Unit }

    private val qr = QRCodeReader()
    private var bytes = ByteArray(0)

    private fun read(image: Image) {
        val plane = image.planes[0]
        val size = plane.buffer.remaining()
        if (bytes.size < size) bytes = ByteArray(size)
        plane.buffer.get(bytes, 0, size)
        val source = PlanarYUVLuminanceSource(bytes, plane.rowStride, minOf(image.height, size / plane.rowStride), 0, 0, image.width, minOf(image.height, size / plane.rowStride), false)
        val text = try { qr.decode(BinaryBitmap(HybridBinarizer(source)), HINTS).text } catch (_: ReaderException) { return } finally { qr.reset() }
        main.post { if (wanted) onCode(text) }
    }

    /** Fills the view without stretching, whichever way the phone is held. */
    private fun frame() {
        val vw = view.width.toFloat()
        val vh = view.height.toFloat()
        if (vw == 0f || vh == 0f) return
        val turned = when (view.display?.rotation) { Surface.ROTATION_90 -> 90; Surface.ROTATION_180 -> 180; Surface.ROTATION_270 -> 270; else -> 0 }
        val upright = if (sensor % 180 == 90) height.toFloat() to width.toFloat() else width.toFloat() to height.toFloat()
        val shown = if (turned % 180 == 90) upright.second to upright.first else upright
        val fill = max(vw / shown.first, vh / shown.second)
        view.setTransform(Matrix().apply {
            setScale(upright.first / vw, upright.second / vh, vw / 2, vh / 2)
            postRotate(-turned.toFloat(), vw / 2, vh / 2)
            postScale(fill, fill, vw / 2, vh / 2)
        })
    }

    override fun onSurfaceTextureAvailable(s: SurfaceTexture, w: Int, h: Int) = start()
    override fun onSurfaceTextureSizeChanged(s: SurfaceTexture, w: Int, h: Int) = frame()
    override fun onSurfaceTextureDestroyed(s: SurfaceTexture): Boolean { val again = wanted; close(); wanted = again; return true }
    override fun onSurfaceTextureUpdated(s: SurfaceTexture) {}

    private companion object {
        val HINTS = mapOf(DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE))
    }
}
