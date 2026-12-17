package dev.extend.tablet

import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.os.Build
import android.media.MediaFormat
import kotlin.math.roundToInt

/**
 * Picks the video size to ask the Mac for.
 *
 * A tablet's screen can have more pixels than its H.264 decoder accepts (a
 * 2560x1600 panel with a decoder limited to 2560x1440, for example). The
 * decoder then rejects the stream outright, so the size advertised to the Mac
 * is the largest one of the screen's shape that the decoder takes. The picture
 * is scaled back up to fill the screen when it is drawn.
 */
object VideoSize {
    data class Size(val width: Int, val height: Int)

    /**
     * The largest size with the shape of [width] x [height] for which
     * [supported] is true, searching downward in small steps. Falls back to
     * the smallest candidate if nothing is accepted.
     */
    fun fit(width: Int, height: Int, supported: (Int, Int) -> Boolean): Size {
        var candidate = Size(even(width), even(height))
        var percent = 100
        while (true) {
            if (supported(candidate.width, candidate.height)) return candidate
            percent -= STEP_PERCENT
            if (percent < MIN_PERCENT) return candidate
            candidate = Size(even((width * percent / 100.0).roundToInt()), even((height * percent / 100.0).roundToInt()))
        }
    }

    /**
     * The name of a hardware H.264 decoder that accepts the size, or null if
     * there is none. Software decoders are skipped: they accept almost any
     * size but are far too slow for a live display.
     */
    fun hardwareDecoderFor(width: Int, height: Int): String? {
        return try {
            hardwareDecoders().firstOrNull { info ->
                info.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC)
                    .videoCapabilities?.isSizeSupported(width, height) == true
            }?.name
        } catch (_: RuntimeException) {
            null
        }
    }

    /** False only when the tablet has hardware decoders and none of them takes the size. */
    fun decoderSupports(width: Int, height: Int): Boolean {
        return try {
            hardwareDecoders().isEmpty() || hardwareDecoderFor(width, height) != null
        } catch (_: RuntimeException) {
            true
        }
    }

    private fun hardwareDecoders(): List<MediaCodecInfo> =
        MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter { info ->
            !info.isEncoder &&
                info.supportedTypes.any { it.equals(MediaFormat.MIMETYPE_VIDEO_AVC, ignoreCase = true) } &&
                isHardware(info)
        }

    private fun isHardware(info: MediaCodecInfo): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) return info.isHardwareAccelerated
        val name = info.name.lowercase()
        return !name.startsWith("omx.google.") && !name.startsWith("c2.android.")
    }

    private fun even(value: Int): Int = maxOf(MIN_SIDE, value - (value and 1))

    private const val STEP_PERCENT = 2
    private const val MIN_PERCENT = 30
    private const val MIN_SIDE = 64
}
