package dev.extend.tablet

import android.annotation.SuppressLint
import android.app.Activity
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.TextView
import kotlin.math.roundToLong

/**
 * The whole tablet app: a full-screen surface that shows what the Mac sends
 * and reports touches back.
 *
 * The server only runs while the surface exists, and it advertises the
 * surface's exact size, so the Mac creates a display that fits pixel for pixel.
 */
class MainActivity : Activity(), SurfaceHolder.Callback, StreamServer.Listener {

    private lateinit var surfaceView: SurfaceView
    private lateinit var status: TextView

    private var server: StreamServer? = null
    private var serverWidth = 0
    private var serverHeight = 0

    private val decoderLock = Any()
    private var decoder: VideoDecoder? = null

    @SuppressLint("ClickableViewAccessibility")  // touches are forwarded to the Mac, not handled here
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            // Draw under any camera cutout so the display uses the whole panel.
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode =
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
                    } else {
                        WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                    }
            }
        }

        surfaceView = SurfaceView(this)
        surfaceView.holder.addCallback(this)
        surfaceView.setOnTouchListener { view, event -> forwardTouch(view, event) }

        status = TextView(this).apply {
            setText(R.string.status_waiting)
            setTextColor(Color.rgb(0xC8, 0xD3, 0xDF))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
            gravity = Gravity.CENTER
            setBackgroundColor(Color.rgb(0x10, 0x16, 0x1E))
        }

        val root = FrameLayout(this)
        root.setBackgroundColor(Color.BLACK)
        val fill = ViewGroup.LayoutParams.MATCH_PARENT
        root.addView(surfaceView, FrameLayout.LayoutParams(fill, fill))
        root.addView(status, FrameLayout.LayoutParams(fill, fill))
        setContentView(root)
        hideSystemBars()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) hideSystemBars()
    }

    override fun onDestroy() {
        stopServer()
        super.onDestroy()
    }

    // region Surface

    override fun surfaceCreated(holder: SurfaceHolder) = Unit

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        if (server != null && width == serverWidth && height == serverHeight) return
        // First layout, or the surface changed size: advertise the new size.
        stopServer()
        serverWidth = width
        serverHeight = height
        val metrics = resources.displayMetrics
        @Suppress("DEPRECATION")  // Activity.getDisplay() needs API 30; this works from API 26.
        val refreshRate = windowManager.defaultDisplay.refreshRate
        // Ask for the largest picture the decoder accepts; it is scaled to
        // fill the screen. The density shrinks with it so that things on the
        // display keep their physical size.
        val video = VideoSize.fit(width, height, VideoSize::decoderSupports)
        val dpi = (metrics.densityDpi.toDouble() * video.width / width).roundToLong().coerceAtLeast(1)
        if (video.width != width) Log.i(TAG, "screen is ${width}x$height, decoder limit gives ${video.width}x${video.height}")
        val hello = Message.Hello(
            version = Message.PROTOCOL_VERSION,
            width = video.width.toLong(),
            height = video.height.toLong(),
            dpi = dpi,
            refreshMilliHz = (refreshRate * 1000).roundToLong().coerceAtLeast(0),
        )
        server = StreamServer(hello, this).also { it.start() }
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        // The decoder must stop drawing before the surface goes away.
        stopServer()
    }

    private fun stopServer() {
        server?.stop()
        server = null
        releaseDecoder()
        showStatus(R.string.status_waiting)
    }

    // endregion

    // region StreamServer.Listener (called on the reader thread)

    override fun onConnected() {
        val surface = surfaceView.holder.surface
        synchronized(decoderLock) {
            decoder?.release()
            decoder = if (surface != null && surface.isValid) {
                VideoDecoder(
                    surface = surface,
                    onFirstFrame = { runOnUiThread { status.visibility = View.GONE } },
                    onNeedKeyframe = { server?.send(Message.KeyframeRequest) },
                )
            } else {
                null
            }
        }
        showStatus(R.string.status_starting)
    }

    override fun onMessage(message: Message) {
        val current = synchronized(decoderLock) { decoder } ?: return
        try {
            when (message) {
                is Message.Config -> current.onConfig(message)
                is Message.Frame -> current.onFrame(message)
                else -> Unit
            }
        } catch (error: Exception) {
            // For example, no decoder on this tablet supports the resolution.
            // Say so and stay connected rather than crash or retry in a loop.
            Log.e(TAG, "could not decode ${message.name}", error)
            showStatus(R.string.status_cannot_decode)
        }
    }

    override fun onDisconnected() {
        releaseDecoder()
        showStatus(R.string.status_waiting)
    }

    // endregion

    private fun releaseDecoder() {
        val old = synchronized(decoderLock) { decoder.also { decoder = null } }
        old?.release()
    }

    private fun showStatus(textId: Int) {
        runOnUiThread {
            status.setText(textId)
            status.visibility = View.VISIBLE
        }
    }

    private fun forwardTouch(view: View, event: MotionEvent): Boolean {
        val count = event.pointerCount
        val snapshot = TouchEncoding.snapshot(
            actionMasked = event.actionMasked,
            actionIndex = event.actionIndex,
            ids = IntArray(count) { event.getPointerId(it) },
            xs = FloatArray(count) { event.getX(it) },
            ys = FloatArray(count) { event.getY(it) },
            width = view.width,
            height = view.height,
            eventTimeMillis = event.eventTime,
        ) ?: return false
        server?.send(snapshot)
        return true
    }

    private fun hideSystemBars() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.setDecorFitsSystemWindows(false)
            window.insetsController?.let { controller ->
                controller.hide(WindowInsets.Type.systemBars())
                controller.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = (
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                    or View.SYSTEM_UI_FLAG_FULLSCREEN
                    or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                    or View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                    or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                    or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                )
        }
    }

    private companion object {
        const val TAG = "Mac2Tab"
    }
}
