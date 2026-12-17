package dev.extend.tablet

import android.view.MotionEvent
import java.io.ByteArrayInputStream
import java.io.DataInputStream
import java.io.EOFException
import java.io.File
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class ProtocolTest {

    private data class Vector(val name: String, val bytes: ByteArray, val description: String)

    /** Gradle runs unit tests with the module directory (android/app) as the working directory. */
    private fun loadVectors(): List<Vector> {
        val file = File("../../protocol/vectors.tsv")
        assertTrue("missing ${file.absolutePath}", file.isFile)
        return file.readLines().filter { it.isNotEmpty() }.map { line ->
            val fields = line.split("\t")
            assertEquals("bad vector line: $line", 3, fields.size)
            Vector(fields[0], hexToBytes(fields[1]), fields[2])
        }
    }

    @Test
    fun everyVectorDecodesAndReencodesIdentically() {
        val vectors = loadVectors()
        assertTrue(vectors.size >= 7)
        // The repository gate compares this file with the Swift and reference outputs.
        val results = StringBuilder()
        for (vector in vectors) {
            val message = Message.decode(vector.bytes)
            assertEquals(vector.name, vector.description, message.describe())
            assertArrayEquals(vector.name, vector.bytes, message.encode())
            results.append(vector.name).append('\t')
                .append(message.encode().toHex()).append('\t')
                .append(message.describe()).append('\n')
        }
        File("build").mkdirs()
        File("build/vector-results.tsv").writeText(results.toString())
    }

    @Test
    fun vectorsCoverEveryMessageType() {
        assertEquals((1..7).toSet(), loadVectors().map { it.bytes[0].toInt() }.toSet())
    }

    @Test
    fun readsBackToBackMessagesThenCleanEndOfStream() {
        val messages = listOf(
            Message.Hello(1, 2560, 1600, 320, 60000),
            Message.KeyframeRequest,
            Message.Touch(TouchAction.MOVE, 7, listOf(Pointer(1, 2, 3))),
            Message.Pong(-1),
        )
        val stream = messages.fold(ByteArray(0)) { acc, message -> acc + message.encode() }
        val input = DataInputStream(ByteArrayInputStream(stream))
        for (expected in messages) {
            assertEquals(expected.describe(), Message.read(input)?.describe())
        }
        assertNull(Message.read(input))
    }

    @Test
    fun endOfStreamInsideAMessageIsAnError() {
        val encoded = Message.Ping(5).encode()
        for (cut in 1 until encoded.size) {
            val input = DataInputStream(ByteArrayInputStream(encoded.copyOf(cut)))
            assertThrows("cut at $cut", EOFException::class.java) { Message.read(input) }
        }
    }

    @Test
    fun rejectsUnknownTypesAndOversizedPayloads() {
        assertThrows(ProtocolException::class.java) { Message.decode(0x63, ByteArray(0)) }
        val oversized = byteArrayOf(3, 0x7f, 0xff.toByte(), 0xff.toByte(), 0xff.toByte())
        assertThrows(ProtocolException::class.java) { Message.read(DataInputStream(ByteArrayInputStream(oversized))) }
        // A length with the top bit set would be negative as a signed int.
        val negative = byteArrayOf(3, 0xff.toByte(), 0xff.toByte(), 0xff.toByte(), 0xff.toByte())
        assertThrows(ProtocolException::class.java) { Message.read(DataInputStream(ByteArrayInputStream(negative))) }
    }

    @Test
    fun rejectsTruncatedAndOverlongPayloads() {
        assertThrows(ProtocolException::class.java) { Message.decode(1, ByteArray(17)) }
        assertThrows(ProtocolException::class.java) { Message.decode(1, ByteArray(19)) }
        assertThrows(ProtocolException::class.java) { Message.decode(5, ByteArray(1)) }
        // TOUCH declaring two pointers but carrying one.
        assertThrows(ProtocolException::class.java) {
            Message.decode(4, byteArrayOf(1, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0))
        }
        assertThrows(ProtocolException::class.java) { Message.decode(4, byteArrayOf(9, 0, 0, 0, 0, 0)) }
        assertThrows(ProtocolException::class.java) { Message.decode(6, ByteArray(7)) }
    }

    @Test
    fun ignoresUnknownFrameFlagBits() {
        val payload = byteArrayOf(0, 0, 0, 0, 0, 0, 0, 1, 0xfe.toByte(), 0xaa.toByte())
        val frame = Message.decode(3, payload) as Message.Frame
        assertEquals(false, frame.keyframe)
        assertEquals(1L, frame.ptsMicros)
        assertArrayEquals(byteArrayOf(0xaa.toByte()), frame.data)
    }

    @Test
    fun hexRoundTrips() {
        val bytes = byteArrayOf(0x00, 0x0f, 0xa0.toByte(), 0xff.toByte())
        assertEquals("000fa0ff", bytes.toHex())
        assertArrayEquals(bytes, hexToBytes("000FA0ff"))
        assertThrows(IllegalArgumentException::class.java) { hexToBytes("abc") }
        assertThrows(IllegalArgumentException::class.java) { hexToBytes("zz") }
    }
}

class TouchEncodingTest {

    @Test
    fun normalizesAcrossTheSurfaceAndClamps() {
        assertEquals(0, TouchEncoding.normalize(0f, 2560))
        assertEquals(32768, TouchEncoding.normalize(1280f, 2560))
        assertEquals(65535, TouchEncoding.normalize(2560f, 2560))
        assertEquals(0, TouchEncoding.normalize(-40f, 2560))
        assertEquals(65535, TouchEncoding.normalize(9999f, 2560))
        assertEquals(0, TouchEncoding.normalize(10f, 0))
        assertEquals(0, TouchEncoding.normalize(Float.NaN, 2560))
    }

    private fun snapshot(action: Int, index: Int, vararg pointers: Triple<Int, Float, Float>) =
        TouchEncoding.snapshot(
            actionMasked = action,
            actionIndex = index,
            ids = IntArray(pointers.size) { pointers[it].first },
            xs = FloatArray(pointers.size) { pointers[it].second },
            ys = FloatArray(pointers.size) { pointers[it].third },
            width = 1000,
            height = 500,
            eventTimeMillis = 5000,
        )

    @Test
    fun downAndMoveListEveryPointer() {
        val down = snapshot(MotionEvent.ACTION_DOWN, 0, Triple(0, 500f, 250f))!!
        assertEquals("TOUCH action=down timeMillis=5000 pointers=[0:32768,32768]", down.describe())

        val second = snapshot(MotionEvent.ACTION_POINTER_DOWN, 1, Triple(0, 0f, 0f), Triple(3, 1000f, 500f))!!
        assertEquals("TOUCH action=down timeMillis=5000 pointers=[0:0,0 3:65535,65535]", second.describe())

        val move = snapshot(MotionEvent.ACTION_MOVE, 0, Triple(0, 250f, 125f), Triple(3, 750f, 375f))!!
        assertEquals(TouchAction.MOVE, move.action)
        assertEquals(2, move.pointers.size)
    }

    @Test
    fun liftingAPointerLeavesItOutOfTheSnapshot() {
        val lifted = snapshot(MotionEvent.ACTION_POINTER_UP, 0, Triple(0, 0f, 0f), Triple(3, 1000f, 500f))!!
        assertEquals("TOUCH action=up timeMillis=5000 pointers=[3:65535,65535]", lifted.describe())

        val last = snapshot(MotionEvent.ACTION_UP, 0, Triple(3, 1000f, 500f))!!
        assertEquals("TOUCH action=up timeMillis=5000 pointers=[]", last.describe())

        val cancel = snapshot(MotionEvent.ACTION_CANCEL, 0, Triple(0, 1f, 1f), Triple(1, 2f, 2f))!!
        assertEquals("TOUCH action=cancel timeMillis=5000 pointers=[]", cancel.describe())
    }

    @Test
    fun ignoresEventsThatAreNotTouches() {
        assertNull(snapshot(MotionEvent.ACTION_HOVER_MOVE, 0, Triple(0, 1f, 1f)))
        assertNull(snapshot(MotionEvent.ACTION_SCROLL, 0, Triple(0, 1f, 1f)))
    }

    @Test
    fun eventTimeIsTruncatedToThirtyTwoBitsAndPointerIdsAreClamped() {
        val touch = TouchEncoding.snapshot(
            MotionEvent.ACTION_DOWN, 0, intArrayOf(999), floatArrayOf(0f), floatArrayOf(0f),
            100, 100, 0x1_0000_0005L,
        )!!
        assertEquals(5L, touch.timeMillis)
        assertEquals(255, touch.pointers[0].id)
        // And it still encodes to a valid message.
        assertEquals(touch.describe(), Message.decode(touch.encode()).describe())
    }

    @Test
    fun videoSizeKeepsAScreenTheDecoderAccepts() {
        assertEquals(VideoSize.Size(1920, 1200), VideoSize.fit(1920, 1200) { _, _ -> true })
    }

    @Test
    fun videoSizeShrinksToTheDecoderLimitKeepingTheShape() {
        // A decoder limited to 14400 macroblocks (2560x1440), as on a MediaTek MT8781.
        val blocks = { w: Int, h: Int -> ((w + 15) / 16) * ((h + 15) / 16) }
        val size = VideoSize.fit(2560, 1600) { w, h -> blocks(w, h) <= 14400 }
        assertEquals(VideoSize.Size(2406, 1504), size)
        assertEquals(0, size.width % 2)
        assertEquals(0, size.height % 2)
    }

    @Test
    fun videoSizeGivesUpAtASmallSizeRatherThanLooping() {
        val size = VideoSize.fit(2561, 1601) { _, _ -> false }
        assertEquals(true, size.width in 64..800 && size.height in 64..500)
    }
}
