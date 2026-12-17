package dev.extend.tablet

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.SystemClock
import android.util.Log
import android.view.Surface

/**
 * Decodes the incoming H.264 stream straight onto a [Surface].
 *
 * [onConfig] and [onFrame] are called from the network reader thread; decoded
 * frames are released to the surface from a separate output thread, as soon as
 * they are ready. Nothing is buffered for smoothness: on a second display,
 * latency matters more than perfectly even frame pacing.
 */
class VideoDecoder(
    private val surface: Surface,
    private val onFirstFrame: () -> Unit,
    private val onNeedKeyframe: () -> Unit,
) {
    private val lock = Any()
    private var codec: MediaCodec? = null
    private var outputThread: Thread? = null
    @Volatile private var running = false
    @Volatile private var firstFrameReported = false

    private var width = 0
    private var height = 0
    private var parameterSets: ByteArray? = null
    private var waitingForKeyframe = true
    @Volatile private var lastKeyframeRequestAt = 0L

    fun onConfig(config: Message.Config) = synchronized(lock) {
        val newWidth = config.width.toInt()
        val newHeight = config.height.toInt()
        if (codec == null || newWidth != width || newHeight != height) {
            stopCodec()
            width = newWidth
            height = newHeight
            startCodec()
        }
        parameterSets = config.data
    }

    fun onFrame(frame: Message.Frame) {
        var needKeyframe = false
        synchronized(lock) {
            val codec = codec
            val sets = parameterSets
            if (codec == null || sets == null) {
                needKeyframe = true
                return@synchronized
            }
            if (waitingForKeyframe && !frame.keyframe) return@synchronized

            // Every keyframe carries its SPS/PPS in-band, so the decoder can
            // start (or restart) from any of them.
            val data = if (frame.keyframe) sets + frame.data else frame.data
            try {
                val index = dequeueInput(codec)
                if (index < 0) {
                    // The decoder is not keeping up. Skip ahead to the next keyframe.
                    waitingForKeyframe = true
                    needKeyframe = true
                    return@synchronized
                }
                val buffer = codec.getInputBuffer(index)
                if (buffer == null || data.size > buffer.capacity()) {
                    codec.queueInputBuffer(index, 0, 0, 0, 0)
                    waitingForKeyframe = true
                    needKeyframe = true
                    return@synchronized
                }
                buffer.clear()
                buffer.put(data)
                val flags = if (frame.keyframe) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                codec.queueInputBuffer(index, 0, data.size, frame.ptsMicros, flags)
                waitingForKeyframe = false
            } catch (error: IllegalStateException) {
                // Covers MediaCodec.CodecException. Rebuild and resume from a keyframe.
                Log.w(TAG, "decoder failed, restarting", error)
                stopCodec()
                try {
                    startCodec()
                } catch (restartError: Exception) {
                    Log.e(TAG, "decoder could not be restarted", restartError)
                }
                needKeyframe = true
            }
        }
        if (needKeyframe) requestKeyframe()
    }

    /** Asks for a keyframe, but not more than a couple of times a second. */
    private fun requestKeyframe() {
        val now = SystemClock.elapsedRealtime()
        if (now - lastKeyframeRequestAt < KEYFRAME_REQUEST_INTERVAL_MILLIS) return
        lastKeyframeRequestAt = now
        onNeedKeyframe()
    }

    fun release() = synchronized(lock) {
        stopCodec()
        parameterSets = null
    }

    private fun dequeueInput(codec: MediaCodec): Int {
        // Wait briefly for a free input buffer; give up rather than stall the reader.
        repeat(INPUT_ATTEMPTS) {
            if (!running) return -1
            val index = codec.dequeueInputBuffer(INPUT_TIMEOUT_MICROS)
            if (index >= 0) return index
        }
        return -1
    }

    private fun startCodec() {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height)
        format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, maxOf(width * height, 1 shl 20))
        format.setInteger(MediaFormat.KEY_PRIORITY, 0)  // realtime
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
        }
        val hardware = VideoSize.hardwareDecoderFor(width, height)
        val created = if (hardware != null) MediaCodec.createByCodecName(hardware)
        else MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        try {
            created.configure(format, surface, null, 0)
            created.setVideoScalingMode(MediaCodec.VIDEO_SCALING_MODE_SCALE_TO_FIT)
            created.start()
        } catch (error: Exception) {
            created.release()
            throw error
        }
        codec = created
        waitingForKeyframe = true
        running = true
        outputThread = Thread({ drainOutput(created) }, "extend-decoder-output").also { it.start() }
    }

    private fun stopCodec() {
        running = false
        outputThread?.let { thread ->
            if (thread !== Thread.currentThread()) {
                try {
                    thread.join(1000)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                }
            }
        }
        outputThread = null
        codec?.let { old ->
            try {
                old.stop()
            } catch (_: IllegalStateException) {
            }
            old.release()
        }
        codec = null
        waitingForKeyframe = true
    }

    private fun drainOutput(codec: MediaCodec) {
        val info = MediaCodec.BufferInfo()
        while (running) {
            try {
                val index = codec.dequeueOutputBuffer(info, OUTPUT_TIMEOUT_MICROS)
                if (index >= 0) {
                    codec.releaseOutputBuffer(index, true)
                    if (!firstFrameReported) {
                        firstFrameReported = true
                        onFirstFrame()
                    }
                }
            } catch (error: IllegalStateException) {
                if (running) Log.w(TAG, "decoder output stopped", error)
                return
            }
        }
    }

    private companion object {
        const val TAG = "ExtendDecoder"
        const val INPUT_TIMEOUT_MICROS = 20_000L
        const val INPUT_ATTEMPTS = 10
        const val OUTPUT_TIMEOUT_MICROS = 10_000L
        const val KEYFRAME_REQUEST_INTERVAL_MILLIS = 400L
    }
}
