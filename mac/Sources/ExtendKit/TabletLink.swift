import ExtendCore
import Foundation

/// The message channel to the tablet.
///
/// Reading is done by the caller on one thread. Writing happens on an internal
/// thread fed by a queue, so the encoder is never blocked by a slow cable.
///
/// Video is useless if it is late, so the queue is short: when it fills, every
/// queued frame is thrown away and a fresh keyframe is requested. (Later frames
/// depend on earlier ones, so dropping some means dropping all until the next
/// keyframe.)
public final class TabletLink: @unchecked Sendable {
    public struct Counters: Sendable {
        public var framesSent = 0
        public var framesDropped = 0
        public var bytesSent = 0
    }

    private struct Outgoing {
        var data: Data
        var isFrame: Bool
    }

    private let socket: SocketStream
    private let maxQueuedFrames: Int
    private let condition = NSCondition()
    private var queue: [Outgoing] = []
    private var queuedFrames = 0
    private var awaitingKeyframe = false
    private var closed = false
    private var writerStarted = false
    private var counters = Counters()
    private var parser = MessageParser()

    /// Called (from the encoder's thread) when frames were dropped and a keyframe is needed.
    public var onNeedKeyframe: (() -> Void)?

    public init(socket: SocketStream, maxQueuedFrames: Int = 6) {
        self.socket = socket
        self.maxQueuedFrames = maxQueuedFrames
        socket.setSendBufferSize(256 * 1024)
    }

    public func startWriter() {
        condition.lock()
        let shouldStart = !writerStarted && !closed
        writerStarted = true
        condition.unlock()
        guard shouldStart else { return }
        let thread = Thread { [weak self] in self?.writeLoop() }
        thread.name = "extend.link-writer"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Queues a small control message. These are never dropped.
    public func send(_ message: Message) {
        condition.lock()
        if !closed {
            queue.append(Outgoing(data: message.encode(), isFrame: false))
            condition.signal()
        }
        condition.unlock()
    }

    /// Queues a video frame, with its decoder configuration if it has one.
    public func sendFrame(config: Config?, frame: Frame) {
        var needKeyframe = false
        condition.lock()
        defer {
            condition.unlock()
            if needKeyframe { onNeedKeyframe?() }
        }
        guard !closed else { return }

        if awaitingKeyframe {
            guard frame.keyframe else {
                counters.framesDropped += 1
                return
            }
            awaitingKeyframe = false
        }
        if queuedFrames >= maxQueuedFrames {
            counters.framesDropped += queuedFrames
            queue.removeAll(where: \.isFrame)
            queuedFrames = 0
            if !frame.keyframe {
                counters.framesDropped += 1
                awaitingKeyframe = true
                needKeyframe = true
                return
            }
        }
        // Config and frame travel as one unit so they are sent or dropped together.
        var data = config.map { Message.config($0).encode() } ?? Data()
        data.append(Message.frame(frame).encode())
        queue.append(Outgoing(data: data, isFrame: true))
        queuedFrames += 1
        condition.signal()
    }

    /// Blocks for the next message from the tablet. Returns nil when the link ends.
    public func readMessage() throws -> Message? {
        while true {
            if let message = try parser.next() { return message }
            let chunk = try socket.read()
            if chunk.isEmpty { return nil }
            parser.append(chunk)
        }
    }

    public var snapshot: Counters {
        condition.lock()
        defer { condition.unlock() }
        return counters
    }

    public var isClosed: Bool {
        condition.lock()
        defer { condition.unlock() }
        return closed
    }

    public func close() {
        condition.lock()
        closed = true
        queue.removeAll()
        queuedFrames = 0
        condition.broadcast()
        condition.unlock()
        socket.close()
    }

    private func writeLoop() {
        while true {
            condition.lock()
            while queue.isEmpty && !closed { condition.wait() }
            if closed {
                condition.unlock()
                return
            }
            let next = queue.removeFirst()
            if next.isFrame { queuedFrames -= 1 }
            condition.unlock()

            do {
                try socket.writeAll(next.data)
            } catch {
                close()
                return
            }

            condition.lock()
            counters.bytesSent += next.data.count
            if next.isFrame { counters.framesSent += 1 }
            condition.unlock()
        }
    }
}
