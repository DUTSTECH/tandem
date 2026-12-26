package app.tandem

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Intent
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
import android.media.ImageReader
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.view.Gravity
import android.view.Surface
import android.view.TextureView
import android.widget.FrameLayout
import android.widget.TextView
import app.tandem.core.PairingCode
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.NotFoundException
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.HybridBinarizer

/** Reads the Mac's QR code inside this app, so no other app sees the pairing secret. */
class ScanActivity : Activity(), TextureView.SurfaceTextureListener {
    private val worker = HandlerThread("scan").apply { start() }
    private val handler by lazy { Handler(worker.looper) }
    private lateinit var preview: TextureView
    private var camera: CameraDevice? = null
    private var reader: ImageReader? = null
    private val qr = MultiFormatReader().apply { setHints(mapOf(DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE), DecodeHintType.TRY_HARDER to true)) }
    @Volatile private var found = false

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        preview = TextureView(this).also { it.surfaceTextureListener = this }
        val hint = TextView(this).apply {
            text = "Point at the code on your Mac"; textSize = 18f; gravity = Gravity.CENTER; setTextColor(0xffffffff.toInt())
            setBackgroundColor(0x99000000.toInt()); val p = (24 * resources.displayMetrics.density).toInt(); setPadding(p, p, p, p * 2)
        }
        setContentView(FrameLayout(this).apply {
            setBackgroundColor(0xff000000.toInt()); addView(preview)
            addView(hint, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM))
        })
    }

    @SuppressLint("MissingPermission")   // MainActivity asks before opening this screen
    override fun onSurfaceTextureAvailable(t: SurfaceTexture, w: Int, h: Int) {
        val cm = getSystemService(CameraManager::class.java)
        try {
            val id = cm.cameraIdList.firstOrNull { cm.getCameraCharacteristics(it)[CameraCharacteristics.LENS_FACING] == CameraCharacteristics.LENS_FACING_BACK } ?: cm.cameraIdList.first()
            t.setDefaultBufferSize(WIDTH, HEIGHT)
            // The camera image is sideways, so on screen it is HEIGHT wide and WIDTH tall. Fill the view without stretching.
            val scale = maxOf(w.toFloat() / HEIGHT, h.toFloat() / WIDTH)
            preview.setTransform(Matrix().apply { setScale(HEIGHT * scale / w, WIDTH * scale / h, w / 2f, h / 2f) })
            val r = ImageReader.newInstance(WIDTH, HEIGHT, ImageFormat.YUV_420_888, 2).also { reader = it }
            r.setOnImageAvailableListener(::read, handler)
            val screen = Surface(t)
            cm.openCamera(id, object : CameraDevice.StateCallback() {
                override fun onOpened(c: CameraDevice) {
                    camera = c
                    val request = c.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW).apply {
                        addTarget(screen); addTarget(r.surface)
                        set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE)
                    }.build()
                    c.createCaptureSession(SessionConfiguration(SessionConfiguration.SESSION_REGULAR, listOf(OutputConfiguration(screen), OutputConfiguration(r.surface)), handler::post,
                        object : CameraCaptureSession.StateCallback() {
                            override fun onConfigured(s: CameraCaptureSession) { try { s.setRepeatingRequest(request, null, handler) } catch (_: Exception) {} }
                            override fun onConfigureFailed(s: CameraCaptureSession) = fail()
                        }))
                }
                override fun onDisconnected(c: CameraDevice) = c.close()
                override fun onError(c: CameraDevice, e: Int) { c.close(); fail() }
            }, handler)
        } catch (_: Exception) { fail() }
    }

    private fun fail() { Link.say("The camera could not start"); finish() }

    private fun read(r: ImageReader) {
        val image = r.acquireLatestImage() ?: return
        val source = image.use {
            val p = it.planes[0]; val bytes = ByteArray(p.buffer.remaining()).also(p.buffer::get)
            if (p.pixelStride != 1 || bytes.size < p.rowStride * (it.height - 1) + it.width) return
            PlanarYUVLuminanceSource(bytes.copyOf(p.rowStride * it.height), p.rowStride, it.height, 0, 0, it.width, it.height, false)
        }
        if (found) return
        val text = try { qr.decodeWithState(BinaryBitmap(HybridBinarizer(source))).text } catch (_: NotFoundException) { return } finally { qr.reset() }
        if (PairingCode.parse(text) == null) return
        found = true
        setResult(RESULT_OK, Intent().putExtra("code", text)); finish()
    }

    override fun onDestroy() { camera?.close(); reader?.close(); worker.quitSafely(); super.onDestroy() }
    override fun onSurfaceTextureSizeChanged(t: SurfaceTexture, w: Int, h: Int) {}
    override fun onSurfaceTextureDestroyed(t: SurfaceTexture) = true
    override fun onSurfaceTextureUpdated(t: SurfaceTexture) {}

    private companion object { const val WIDTH = 1280; const val HEIGHT = 720 }
}
