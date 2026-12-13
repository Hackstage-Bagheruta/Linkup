package org.linkup.app.ui

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.ImageFormat
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.media.ImageReader
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.provider.Settings
import android.view.Gravity
import android.view.Surface
import android.view.TextureView
import android.view.View
import android.widget.Button
import android.widget.FrameLayout
import android.widget.TextView
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.NotFoundException
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.HybridBinarizer
import org.linkup.app.ble.FieldPermissionModel
import org.linkup.app.ble.FieldReadinessReader
import org.linkup.app.ble.OnboardingDecision
import org.linkup.app.ui.theme.LinkUpTheme
import org.linkup.app.ble.OnboardingFeature
import org.linkup.app.ble.OnboardingPermissionInput
import org.linkup.app.ble.OnboardingPermissionPolicy

/**
 * Pure offline Camera2 + ZXing core QR scanner for linkup://pair and linkup://org URIs.
 * Zero AndroidX, zero Play Services, zero ML, works 100% in Airplane Mode.
 */
class QrScanActivity : Activity() {
    private lateinit var textureView: TextureView
    private lateinit var hintText: TextView

    private var bgThread: HandlerThread? = null
    private var bgHandler: Handler? = null
    private var cameraDevice: CameraDevice? = null
    private var captureSession: CameraCaptureSession? = null
    private var imageReader: ImageReader? = null

    @Volatile
    private var scanned = false

    /**
     * QR-PAIR-FIX: true from `openCamera()` until the device is closed. Granting the camera permission used to
     * open the camera twice (from `onRequestPermissionsResult` AND from the `onResume` that always follows),
     * the second open evicted the first and both sessions fought over the one preview surface: on the first
     * scan after granting, the preview could stay black and nothing was ever decoded.
     */
    @Volatile
    private var cameraOpenRequested = false

    /**
     * P1 `11a6cd45` (audit §1.2 + §4.2.3): the camera dialog is requested **once**, from an explicit entry
     * into this screen, never again from `onResume()`. Before the fix, dismissing the dialog re-fired it on
     * every resume, which is an infinite prompt loop the user cannot escape.
     */
    private var cameraRequestedThisSession = false
    private var frameSize: Pair<Int, Int> = QrScanFrameSize.FALLBACK
    private var continuousAfAvailable = false
    private lateinit var retryButton: Button
    private lateinit var settingsButton: Button
    private lateinit var prefsHolder: android.content.SharedPreferences

    private val qrReader = MultiFormatReader().apply {
        setHints(
            mapOf(
                DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE),
                DecodeHintType.CHARACTER_SET to "UTF-8",
            )
        )
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val root = FrameLayout(this).apply { setBackgroundColor(LinkUpTheme.background) }
        textureView = TextureView(this)
        root.addView(
            textureView,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )

        hintText = TextView(this).apply {
            text = ReleaseWording.SCAN_QR_HINT
            setTextColor(LinkUpTheme.textPrimary)
            setBackgroundColor(LinkUpTheme.previewScrim)
            setPadding(24, 24, 24, 24)
            gravity = Gravity.CENTER
        }
        root.addView(
            hintText,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP,
            ),
        )

        val cancelBtn = Button(this).apply {
            text = "Cancel"
            setOnClickListener {
                setResult(RESULT_CANCELED)
                finish()
            }
        }
        root.addView(
            cancelBtn,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL,
            ).apply { bottomMargin = 48 },
        )
        retryButton = Button(this).apply {
            text = ReleaseWording.SCAN_QR_TRY_AGAIN
            visibility = View.GONE
            setOnClickListener {
                // Explicit user tap only: a denial never re-fires on its own.
                cameraRequestedThisSession = true
                markCameraAskedOnce()
                requestPermissions(arrayOf(Manifest.permission.CAMERA), REQ_CAMERA)
            }
        }
        root.addView(
            retryButton,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL,
            ).apply { bottomMargin = 150 },
        )

        settingsButton = Button(this).apply {
            text = ReleaseWording.SCAN_QR_OPEN_SETTINGS
            visibility = View.GONE
            setOnClickListener { openAppSettings() }
        }
        root.addView(
            settingsButton,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL,
            ).apply { bottomMargin = 150 },
        )

        prefsHolder = getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        setContentView(root)
    }

    override fun onResume() {
        super.onResume()
        startBackgroundThread()
        val decision = cameraDecision()
        applyCameraState(decision)
        if (decision != OnboardingDecision.ALLOWED) {
            // Nothing to open; the inline state (rationale / denied / Settings) explains what to do.
            if (OnboardingPermissionPolicy.shouldRequestNow(decision, cameraRequestedThisSession)) {
                cameraRequestedThisSession = true
                markCameraAskedOnce()
                requestPermissions(arrayOf(Manifest.permission.CAMERA), REQ_CAMERA)
            }
            return
        }
        if (textureView.isAvailable) {
            openCamera()
        } else {
            textureView.surfaceTextureListener = surfaceListener
        }
    }

    /**
     * The whole camera permission state, decided by the shared pure matrix
     * ([OnboardingPermissionPolicy]): allowed / prompt-once / limited (denied, can still ask) / settings-required
     * ("don't ask again"). Returning from App Settings re-enters [onResume] and starts the camera immediately.
     */
    private fun cameraDecision(): OnboardingDecision = OnboardingPermissionPolicy.decide(
        OnboardingPermissionInput(
            feature = OnboardingFeature.CAMERA,
            granted = checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED,
            askedBefore = hasAskedCameraOnce(),
            canAskAgain = shouldShowRequestPermissionRationale(Manifest.permission.CAMERA) || !hasAskedCameraOnce(),
        )
    )

    private fun applyCameraState(decision: OnboardingDecision) {
        when (decision) {
            OnboardingDecision.ALLOWED -> {
                hintText.text = ReleaseWording.SCAN_QR_HINT
                retryButton.visibility = View.GONE
                settingsButton.visibility = View.GONE
            }
            OnboardingDecision.PROMPT_ONCE -> {
                hintText.text = ReleaseWording.SCAN_QR_CAMERA_RATIONALE
                retryButton.visibility = View.GONE
                settingsButton.visibility = View.GONE
            }
            OnboardingDecision.LIMITED -> {
                hintText.text = ReleaseWording.SCAN_QR_CAMERA_DENIED
                retryButton.visibility = View.VISIBLE
                settingsButton.visibility = View.GONE
            }
            OnboardingDecision.SETTINGS_REQUIRED -> {
                hintText.text = ReleaseWording.SCAN_QR_CAMERA_DENIED_SETTINGS
                retryButton.visibility = View.GONE
                settingsButton.visibility = View.VISIBLE
            }
            OnboardingDecision.RESTRICTED -> {
                // Device restriction (Screen Time / work profile / no camera hardware): Settings cannot fix it,
                // so the screen explains and offers no action (task fix/perm-restricted-state).
                hintText.text = ReleaseWording.restrictedTitle(OnboardingFeature.CAMERA) + "\n\n" +
                    ReleaseWording.restrictedBody(OnboardingFeature.CAMERA)
                retryButton.visibility = View.GONE
                settingsButton.visibility = View.GONE
            }
        }
    }

    private fun hasAskedCameraOnce(): Boolean = prefsHolder.getBoolean(KEY_CAMERA_ASKED_ONCE, false)

    private fun markCameraAskedOnce() {
        prefsHolder.edit().putBoolean(KEY_CAMERA_ASKED_ONCE, true).apply()
        // FIELD-PERMISSION-AUDIT: the Field readiness panel must be able to tell "the user refused the
        // camera" from "we never asked" — the whole point of the three-state model.
        FieldReadinessReader.markAsked(this, FieldPermissionModel.Capability.CAMERA)
    }

    private fun openAppSettings() {
        runCatching {
            startActivity(
                Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.fromParts("package", packageName, null),
                )
            )
        }
    }

    override fun onPause() {
        closeCamera()
        stopBackgroundThread()
        super.onPause()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQ_CAMERA) return
        markCameraAskedOnce()
        // Re-evaluate through the matrix; a denial only updates the inline state (rationale + "Try again"
        // while the OS still offers the dialog, otherwise the App Settings shortcut). Never request again here.
        val decision = cameraDecision()
        applyCameraState(decision)
        // QR-PAIR-FIX: do NOT open the camera here. The permission dialog paused this activity (background thread
        // stopped, bgHandler == null) and onResume() runs right after this callback and opens it once.
    }

    private val surfaceListener = object : TextureView.SurfaceTextureListener {
        override fun onSurfaceTextureAvailable(surface: SurfaceTexture, width: Int, height: Int) {
            openCamera()
        }

        override fun onSurfaceTextureSizeChanged(surface: SurfaceTexture, width: Int, height: Int) = Unit
        override fun onSurfaceTextureDestroyed(surface: SurfaceTexture): Boolean = true
        override fun onSurfaceTextureUpdated(surface: SurfaceTexture) = Unit
    }

    @SuppressLint("MissingPermission")
    private fun openCamera() {
        if (cameraOpenRequested || bgHandler == null) return
        val manager = getSystemService(Context.CAMERA_SERVICE) as CameraManager
        val cameraId = manager.cameraIdList.firstOrNull { id ->
            manager.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING) ==
                CameraCharacteristics.LENS_FACING_BACK
        } ?: manager.cameraIdList.firstOrNull() ?: run {
            hintText.text = "No camera found on device"
            return
        }
        val characteristics = manager.getCameraCharacteristics(cameraId)

        // QR-PAIR-FIX: 640x480 left ~3-4 px per module for a v=2 pairing code held at arm's length (it is
        // ~53 modules), so ZXing only decoded it with the phones almost touching. Use a supported YUV size
        // near 1280x720 (still a guaranteed PREVIEW-size stream next to the preview surface).
        val yuvSizes = characteristics.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
            ?.getOutputSizes(ImageFormat.YUV_420_888)
            ?.map { it.width to it.height }
            .orEmpty()
        val (frameW, frameH) = QrScanFrameSize.choose(yuvSizes)
        frameSize = frameW to frameH
        continuousAfAvailable = characteristics.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES)
            ?.contains(CameraCharacteristics.CONTROL_AF_MODE_CONTINUOUS_PICTURE) == true
        cameraOpenRequested = true

        val reader = ImageReader.newInstance(frameW, frameH, ImageFormat.YUV_420_888, 2)
        reader.setOnImageAvailableListener({ r ->
            val img = r.acquireLatestImage() ?: return@setOnImageAvailableListener
            try {
                if (!scanned) {
                    val yPlane = img.planes[0]
                    val buf = yPlane.buffer
                    val data = ByteArray(buf.remaining())
                    buf.get(data)
                    val source = PlanarYUVLuminanceSource(
                        data,
                        yPlane.rowStride,
                        img.height,
                        0,
                        0,
                        img.width,
                        img.height,
                        false,
                    )
                    val bitmap = BinaryBitmap(HybridBinarizer(source))
                    val result = try {
                        qrReader.decodeWithState(bitmap)
                    } catch (_: NotFoundException) {
                        null
                    } finally {
                        qrReader.reset()
                    }
                    if (result != null && result.text.isNotBlank()) {
                        scanned = true
                        val uri = result.text
                        runOnUiThread {
                            setResult(RESULT_OK, Intent().putExtra(EXTRA_QR_URI, uri))
                            finish()
                        }
                    }
                }
            } finally {
                img.close()
            }
        }, bgHandler)
        imageReader = reader

        try {
            manager.openCamera(
                cameraId,
                object : CameraDevice.StateCallback() {
                    override fun onOpened(camera: CameraDevice) {
                        // QR-PAIR-FIX: closed (onPause) while the open was in flight: release it, never keep it.
                        if (!cameraOpenRequested) {
                            camera.close()
                            return
                        }
                        cameraDevice = camera
                        startPreview(camera, reader)
                    }

                    override fun onDisconnected(camera: CameraDevice) {
                        camera.close()
                        if (cameraDevice === camera) cameraDevice = null
                    }

                    override fun onError(camera: CameraDevice, error: Int) {
                        camera.close()
                        if (cameraDevice === camera) cameraDevice = null
                        runOnUiThread { hintText.text = ReleaseWording.SCAN_QR_CAMERA_FAILED }
                    }
                },
                bgHandler,
            )
        } catch (e: Exception) {
            cameraOpenRequested = false
            hintText.text = "Camera open failed: ${e.message}"
        }
    }

    @Suppress("DEPRECATION")
    private fun startPreview(camera: CameraDevice, reader: ImageReader) {
        val st = textureView.surfaceTexture ?: return
        val (frameW, frameH) = frameSize
        st.setDefaultBufferSize(frameW, frameH)
        val previewSurface = Surface(st)
        val reqBuilder = camera.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW).apply {
            addTarget(previewSurface)
            addTarget(reader.surface)
            // QR-PAIR-FIX: keep refocusing on a phone screen brought close (not every HAL defaults to it).
            if (continuousAfAvailable) {
                set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE)
            }
        }
        camera.createCaptureSession(
            listOf(previewSurface, reader.surface),
            object : CameraCaptureSession.StateCallback() {
                override fun onConfigured(session: CameraCaptureSession) {
                    captureSession = session
                    try {
                        session.setRepeatingRequest(reqBuilder.build(), null, bgHandler)
                    } catch (_: Exception) {
                    }
                }

                override fun onConfigureFailed(session: CameraCaptureSession) {
                    // QR-PAIR-FIX: was silent (black preview, nothing scanned, no hint).
                    runOnUiThread { hintText.text = ReleaseWording.SCAN_QR_CAMERA_FAILED }
                }
            },
            bgHandler,
        )
    }

    private fun closeCamera() {
        try {
            captureSession?.close()
            cameraDevice?.close()
            imageReader?.close()
        } catch (_: Exception) {
        }
        captureSession = null
        cameraDevice = null
        imageReader = null
        cameraOpenRequested = false
    }

    private fun startBackgroundThread() {
        bgThread = HandlerThread("LinkUpQrCam").apply { start() }
        bgHandler = Handler(bgThread!!.looper)
    }

    private fun stopBackgroundThread() {
        bgThread?.quitSafely()
        bgThread = null
        bgHandler = null
    }

    companion object {
        const val EXTRA_QR_URI = "extra_qr_uri"
        private const val REQ_CAMERA = 202
        private const val PREFS_NAME = "linkup_qr_scan_prefs"
        private const val KEY_CAMERA_ASKED_ONCE = "camera_asked_once"
    }
}

/**
 * QR-PAIR-FIX: camera frame size for decoding a pairing QR shown on another phone. Pure (no Android types) so
 * it is unit tested. Prefers the supported size closest to 1280x720 without exceeding 1920x1080 (larger
 * frames only slow ZXing down); falls back to 640x480 when the camera lists nothing usable.
 */
object QrScanFrameSize {
    val FALLBACK: Pair<Int, Int> = 640 to 480
    private const val TARGET_AREA = 1280L * 720L
    private const val MAX_AREA = 1920L * 1080L

    fun choose(supported: List<Pair<Int, Int>>): Pair<Int, Int> =
        supported
            .filter { (w, h) -> w > 0 && h > 0 && w.toLong() * h <= MAX_AREA }
            .minWithOrNull(
                compareBy<Pair<Int, Int>> { (w, h) -> kotlin.math.abs(w.toLong() * h - TARGET_AREA) }
                    .thenByDescending { (w, h) -> w.toLong() * h },
            )
            ?: FALLBACK
}
