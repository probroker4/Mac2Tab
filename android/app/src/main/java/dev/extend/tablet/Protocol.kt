package dev.extend.tablet

import android.view.MotionEvent
import java.io.DataInputStream
import java.io.IOException
import java.nio.ByteBuffer
import kotlin.math.roundToInt

// Wire protocol between the Mac and the tablet. See protocol/PROTOCOL.md.
// Every message is `[type: u8][length: u32][payload]`, big-endian.
//
// Unsigned 32-bit fields are held in Long. Unsigned 64-bit fields are held in
// Long as raw bits and printed unsigned.

class ProtocolException(message: String) : IOException(message)

enum class TouchAction(val code: Int, val label: String) {
    DOWN(0, "down"),
    MOVE(1, "move"),
    UP(2, "up"),
    CANCEL(3, "cancel");

    companion object {
        fun fromCode(code: Int): TouchAction =
            entries.firstOrNull { it.code == code }
                ?: throw ProtocolException("invalid value: touch action $code")
    }
}

/** A pointer position normalized to 0..65535 across the tablet surface. */
data class Pointer(val id: Int, val x: Int, val y: Int)

sealed class Message {
    abstract val type: Int
    abstract val name: String
    protected abstract fun payload(): ByteArray

    /** Canonical text form, shared with the Swift side through protocol/vectors.tsv. */
    abstract fun describe(): String

    fun encode(): ByteArray {
        val payload = payload()
        return ByteBuffer.allocate(HEADER_SIZE + payload.size)
            .put(type.toByte())
            .putInt(payload.size)
            .put(payload)
            .array()
    }

    data class Hello(
        val version: Int,
        val width: Long,
        val height: Long,
        val dpi: Long,
        val refreshMilliHz: Long,
    ) : Message() {
        override val type = 1
        override val name = "HELLO"
        override fun payload(): ByteArray = ByteBuffer.allocate(18)
            .putShort(version.toShort())
            .putInt(width.toInt())
            .putInt(height.toInt())
            .putInt(dpi.toInt())
            .putInt(refreshMilliHz.toInt())
            .array()

        override fun describe() =
            "HELLO version=$version width=$width height=$height dpi=$dpi refreshMilliHz=$refreshMilliHz"
    }

    /** Decoder configuration: Annex-B SPS and PPS. */
    class Config(val width: Long, val height: Long, val data: ByteArray) : Message() {
        override val type = 2
        override val name = "CONFIG"
        override fun payload(): ByteArray = ByteBuffer.allocate(8 + data.size)
            .putInt(width.toInt())
            .putInt(height.toInt())
            .put(data)
            .array()

        override fun describe() = "CONFIG width=$width height=$height data=${data.toHex()}"
    }

    /** One Annex-B access unit. */
    class Frame(val ptsMicros: Long, val keyframe: Boolean, val data: ByteArray) : Message() {
        override val type = 3
        override val name = "FRAME"
        override fun payload(): ByteArray = ByteBuffer.allocate(9 + data.size)
            .putLong(ptsMicros)
            .put(if (keyframe) 1.toByte() else 0.toByte())
            .put(data)
            .array()

        override fun describe() =
            "FRAME ptsMicros=${java.lang.Long.toUnsignedString(ptsMicros)} keyframe=$keyframe data=${data.toHex()}"
    }

    /** The pointers that are down after the event described by [action]. */
    data class Touch(val action: TouchAction, val timeMillis: Long, val pointers: List<Pointer>) : Message() {
        override val type = 4
        override val name = "TOUCH"
        override fun payload(): ByteArray {
            require(pointers.size <= 255) { "a touch carries at most 255 pointers" }
            val buffer = ByteBuffer.allocate(6 + pointers.size * 5)
                .put(action.code.toByte())
                .putInt(timeMillis.toInt())
                .put(pointers.size.toByte())
            for (pointer in pointers) {
                buffer.put(pointer.id.toByte()).putShort(pointer.x.toShort()).putShort(pointer.y.toShort())
            }
            return buffer.array()
        }

        override fun describe(): String {
            val list = pointers.joinToString(" ") { "${it.id}:${it.x},${it.y}" }
            return "TOUCH action=${action.label} timeMillis=$timeMillis pointers=[$list]"
        }
    }

    object KeyframeRequest : Message() {
        override val type = 5
        override val name = "KEYFRAME_REQ"
        override fun payload() = ByteArray(0)
        override fun describe() = "KEYFRAME_REQ"
    }

    data class Ping(val nanos: Long) : Message() {
        override val type = 6
        override val name = "PING"
        override fun payload(): ByteArray = ByteBuffer.allocate(8).putLong(nanos).array()
        override fun describe() = "PING nanos=${java.lang.Long.toUnsignedString(nanos)}"
    }

    data class Pong(val nanos: Long) : Message() {
        override val type = 7
        override val name = "PONG"
        override fun payload(): ByteArray = ByteBuffer.allocate(8).putLong(nanos).array()
        override fun describe() = "PONG nanos=${java.lang.Long.toUnsignedString(nanos)}"
    }

    companion object {
        const val PROTOCOL_VERSION = 1
        const val HEADER_SIZE = 5
        const val MAX_PAYLOAD = 16 * 1024 * 1024

        fun decode(type: Int, payload: ByteArray): Message {
            val buffer = ByteBuffer.wrap(payload)
            fun need(count: Int, what: String) {
                if (buffer.remaining() < count) throw ProtocolException("truncated $what")
            }
            fun u8() = buffer.get().toInt() and 0xFF
            fun u16() = buffer.short.toInt() and 0xFFFF
            fun u32() = buffer.int.toLong() and 0xFFFFFFFFL
            fun rest() = ByteArray(buffer.remaining()).also { buffer.get(it) }

            val message: Message = when (type) {
                1 -> {
                    need(18, "HELLO")
                    Hello(u16(), u32(), u32(), u32(), u32())
                }
                2 -> {
                    need(8, "CONFIG")
                    Config(u32(), u32(), rest())
                }
                3 -> {
                    need(9, "FRAME")
                    val pts = buffer.long
                    val flags = u8()
                    Frame(pts, flags and 1 == 1, rest())
                }
                4 -> {
                    need(6, "TOUCH")
                    val action = TouchAction.fromCode(u8())
                    val time = u32()
                    val count = u8()
                    need(count * 5, "TOUCH")
                    Touch(action, time, List(count) { Pointer(u8(), u16(), u16()) })
                }
                5 -> KeyframeRequest
                6 -> {
                    need(8, "PING")
                    Ping(buffer.long)
                }
                7 -> {
                    need(8, "PONG")
                    Pong(buffer.long)
                }
                else -> throw ProtocolException("unknown message type $type")
            }
            if (buffer.hasRemaining()) throw ProtocolException("unexpected trailing bytes in ${message.name}")
            return message
        }

        /** Decodes exactly one whole message. */
        fun decode(bytes: ByteArray): Message {
            val input = DataInputStream(bytes.inputStream())
            val message = read(input) ?: throw ProtocolException("truncated message")
            if (input.available() > 0) throw ProtocolException("unexpected trailing bytes in message")
            return message
        }

        /**
         * Reads the next message. Returns null on a clean end of stream (between
         * messages); throws if the stream ends partway through one.
         */
        fun read(input: DataInputStream): Message? {
            val type = input.read()
            if (type < 0) return null
            val length = input.readInt()
            if (length < 0 || length > MAX_PAYLOAD) {
                throw ProtocolException("payload of ${length.toLong() and 0xFFFFFFFFL} bytes exceeds the limit")
            }
            val payload = ByteArray(length)
            input.readFully(payload)
            return decode(type, payload)
        }
    }
}

private const val HEX_DIGITS = "0123456789abcdef"

fun ByteArray.toHex(): String {
    val out = StringBuilder(size * 2)
    for (byte in this) {
        val value = byte.toInt() and 0xFF
        out.append(HEX_DIGITS[value ushr 4]).append(HEX_DIGITS[value and 0x0F])
    }
    return out.toString()
}

fun hexToBytes(hex: String): ByteArray {
    require(hex.length % 2 == 0) { "hex string has an odd length" }
    return ByteArray(hex.length / 2) { index ->
        val high = Character.digit(hex[index * 2], 16)
        val low = Character.digit(hex[index * 2 + 1], 16)
        require(high >= 0 && low >= 0) { "not a hex string" }
        (high shl 4 or low).toByte()
    }
}

/** Turns Android touch events into protocol snapshots. Pure, so it can be unit tested. */
object TouchEncoding {
    /** Maps a pixel position within [size] pixels to 0..65535. */
    fun normalize(position: Float, size: Int): Int {
        if (size <= 0 || position.isNaN()) return 0
        return (position / size * 65535f).roundToInt().coerceIn(0, 65535)
    }

    /**
     * Builds the snapshot for one event, or null for events that are not touches
     * we forward. The snapshot lists the pointers still down *after* the event,
     * so the pointer that is lifting is left out.
     */
    fun snapshot(
        actionMasked: Int,
        actionIndex: Int,
        ids: IntArray,
        xs: FloatArray,
        ys: FloatArray,
        width: Int,
        height: Int,
        eventTimeMillis: Long,
    ): Message.Touch? {
        val action = when (actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> TouchAction.DOWN
            MotionEvent.ACTION_MOVE -> TouchAction.MOVE
            MotionEvent.ACTION_UP, MotionEvent.ACTION_POINTER_UP -> TouchAction.UP
            MotionEvent.ACTION_CANCEL -> TouchAction.CANCEL
            else -> return null
        }
        val pointers = when (actionMasked) {
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> emptyList()
            else -> ids.indices
                .filter { !(actionMasked == MotionEvent.ACTION_POINTER_UP && it == actionIndex) }
                .take(255)
                .map { Pointer(ids[it].coerceIn(0, 255), normalize(xs[it], width), normalize(ys[it], height)) }
        }
        return Message.Touch(action, eventTimeMillis and 0xFFFFFFFFL, pointers)
    }
}
