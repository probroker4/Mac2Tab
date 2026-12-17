package dev.extend.tablet

import android.net.LocalServerSocket
import android.net.LocalSocket
import android.net.LocalSocketAddress
import android.util.Log
import java.io.BufferedInputStream
import java.io.DataInputStream
import java.io.IOException
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/**
 * Listens on a local (abstract-namespace) socket that the Mac reaches through
 * `adb forward` over the USB cable, and serves one Mac at a time.
 *
 * On connect it sends [hello], then delivers every incoming message to
 * [Listener.onMessage] on the reader thread. PING is answered here.
 */
class StreamServer(private val hello: Message.Hello, private val listener: Listener) {

    interface Listener {
        fun onConnected()
        fun onMessage(message: Message)
        fun onDisconnected()
    }

    @Volatile private var running = false
    @Volatile private var client: LocalSocket? = null
    private var server: LocalServerSocket? = null
    private var acceptThread: Thread? = null
    private val outgoing = LinkedBlockingQueue<ByteArray>()

    fun start() {
        if (running) return
        running = true
        acceptThread = Thread({ acceptLoop() }, "extend-accept").also { it.start() }
    }

    /** Queues a message for the Mac. Dropped silently when nothing is connected. */
    fun send(message: Message) {
        if (client != null) outgoing.offer(message.encode())
    }

    /** Stops serving and waits briefly for the worker threads to finish. */
    fun stop() {
        if (!running) return
        running = false
        closeQuietly(client)
        // accept() does not reliably wake when the server socket is closed, so
        // poke it with a throwaway connection first.
        try {
            LocalSocket().use { it.connect(LocalSocketAddress(SOCKET_NAME)) }
        } catch (_: IOException) {
        }
        try {
            server?.close()
        } catch (_: IOException) {
        }
        acceptThread?.let { thread ->
            if (thread !== Thread.currentThread()) {
                try {
                    thread.join(1500)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                }
            }
        }
        acceptThread = null
    }

    private fun acceptLoop() {
        val serverSocket = openServer() ?: return
        server = serverSocket
        while (running) {
            val socket = try {
                serverSocket.accept()
            } catch (error: IOException) {
                if (running) Log.w(TAG, "accept failed", error)
                break
            }
            if (!running) {
                closeQuietly(socket)
                break
            }
            serve(socket)
        }
        try {
            serverSocket.close()
        } catch (_: IOException) {
        }
    }

    /** The name can still be held for a moment by a previous instance; retry briefly. */
    private fun openServer(): LocalServerSocket? {
        var lastError: IOException? = null
        repeat(20) {
            if (!running) return null
            try {
                return LocalServerSocket(SOCKET_NAME)
            } catch (error: IOException) {
                lastError = error
                Thread.sleep(150)
            }
        }
        Log.e(TAG, "could not listen on $SOCKET_NAME", lastError)
        return null
    }

    /**
     * Only adb may connect: its daemon runs as the shell user (or root on
     * debuggable system builds). This keeps other apps on the tablet from
     * reading the Mac's screen or injecting touches through this socket.
     */
    private fun isFromAdb(socket: LocalSocket): Boolean = try {
        val uid = socket.peerCredentials.uid
        uid == SHELL_UID || uid == ROOT_UID
    } catch (error: IOException) {
        false
    }

    private fun serve(socket: LocalSocket) {
        if (!isFromAdb(socket)) {
            Log.w(TAG, "refused a connection that did not come from adb")
            closeQuietly(socket)
            return
        }
        // HELLO goes out before the socket is published to send(), so nothing
        // (a touch, say) can reach the wire ahead of it.
        try {
            socket.outputStream.let { out ->
                out.write(hello.encode())
                out.flush()
            }
        } catch (error: IOException) {
            closeQuietly(socket)
            return
        }
        outgoing.clear()
        client = socket
        val writer = Thread({ writeLoop(socket) }, "extend-writer").also { it.start() }
        listener.onConnected()
        try {
            val input = DataInputStream(BufferedInputStream(socket.inputStream, READ_BUFFER_BYTES))
            while (running) {
                val message = Message.read(input) ?: break
                if (message is Message.Ping) {
                    send(Message.Pong(message.nanos))
                } else {
                    listener.onMessage(message)
                }
            }
        } catch (error: IOException) {
            if (running) Log.i(TAG, "connection ended: ${error.message}")
        } finally {
            client = null
            closeQuietly(socket)
            writer.interrupt()
            try {
                writer.join(500)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
            listener.onDisconnected()
        }
    }

    private fun writeLoop(socket: LocalSocket) {
        try {
            val out = socket.outputStream
            while (running && client === socket) {
                val bytes = outgoing.poll(250, TimeUnit.MILLISECONDS) ?: continue
                out.write(bytes)
                out.flush()
            }
        } catch (_: IOException) {
            closeQuietly(socket)  // wakes the reader, which reports the disconnect
        } catch (_: InterruptedException) {
        }
    }

    private fun closeQuietly(socket: LocalSocket?) {
        if (socket == null) return
        try {
            socket.shutdownInput()
        } catch (_: IOException) {
        }
        try {
            socket.shutdownOutput()
        } catch (_: IOException) {
        }
        try {
            socket.close()
        } catch (_: IOException) {
        }
    }

    companion object {
        /** Must match `adb forward tcp:<port> localabstract:extend` on the Mac. */
        const val SOCKET_NAME = "extend"
        private const val TAG = "ExtendServer"
        private const val READ_BUFFER_BYTES = 256 * 1024
        private const val SHELL_UID = 2000
        private const val ROOT_UID = 0
    }
}
