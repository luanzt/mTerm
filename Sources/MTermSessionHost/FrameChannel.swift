import Darwin
import Foundation

/// A message as received: the control frame plus its optional data frame
/// and descriptor. The receiver owns `descriptor`.
struct IncomingMessage {
    var control: ControlMessage
    var data: [UInt8]?
    var descriptor: Int32?
}

/// Non-blocking framed connection over a Unix stream socket. All methods
/// and callbacks run on `queue`.
final class FrameChannel {
    let fd: Int32
    private let queue: DispatchQueue
    var onMessage: ((IncomingMessage) -> Void)?
    /// Called once when the connection closes, for any reason.
    var onClose: (() -> Void)?
    private(set) var isClosed = false
    /// True when the connection ended because the peer closed it (EOF,
    /// reset, broken pipe); false when this side closed it, including for a
    /// framing or decoding violation, while the peer may still be running.
    private(set) var closedByPeer = false

    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private let closer: DescriptorCloser
    private var inbound: [UInt8] = []
    private var inboundOffset = 0
    private var receivedDescriptors: [Int32] = []
    private var partial: IncomingMessage?
    private var outbound: [OutboundChunk] = []
    private var closeWhenDrained = false
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var readBuffer: [UInt8] = []
    private static let readChunk = 64 * 1024

    private struct OutboundChunk {
        var bytes: [UInt8]
        var offset = 0
        var descriptor: Int32?
    }

    /// Takes ownership of `fd`, a connected stream socket.
    init(fd: Int32, queue: DispatchQueue) {
        self.fd = fd
        self.queue = queue
        self.closer = DescriptorCloser(fd: fd)
        UnixSocket.setNonBlocking(fd)
    }

    func start() {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        let closer = closer
        source.setCancelHandler { closer.sourceCancelled() }
        closer.openSources += 1
        readSource = source
        source.activate()
    }

    /// Queues a message. Takes ownership of `descriptor` (closed once sent,
    /// when the channel closes, or when the message is refused). Throws
    /// without sending anything when a frame would exceed
    /// `SessionHostProtocol.maxFrameLength`: the peer would drop the whole
    /// connection on it.
    func send(_ message: ControlMessage, data: [UInt8]? = nil, descriptor: Int32? = nil) throws {
        guard !isClosed else {
            if let descriptor { Darwin.close(descriptor) }
            return
        }
        var control = message
        control.hasData = data == nil ? nil : true
        control.hasDescriptor = descriptor == nil ? nil : true
        guard let json = try? encoder.encode(control) else {
            if let descriptor { Darwin.close(descriptor) }
            return
        }
        let longest = max(json.count, data?.count ?? 0)
        guard longest <= SessionHostProtocol.maxFrameLength else {
            if let descriptor { Darwin.close(descriptor) }
            throw SessionHostError(.protocolViolation,
                                   "frame of \(longest) bytes exceeds \(SessionHostProtocol.maxFrameLength)")
        }
        var bytes = FrameCodec.frame(kind: .control, payload: [UInt8](json))
        if let data {
            bytes += FrameCodec.header(kind: .data, length: data.count)
            bytes += data
        }
        outbound.append(OutboundChunk(bytes: bytes))
        if let descriptor {
            outbound.append(OutboundChunk(bytes: FrameCodec.header(kind: .descriptor, length: 0),
                                          descriptor: descriptor))
        }
        flush()
    }

    /// Closes once everything queued has been written.
    func closeAfterFlush() {
        guard !isClosed else { return }
        if outbound.isEmpty {
            close()
        } else {
            closeWhenDrained = true
        }
    }

    func close() {
        close(byPeer: false)
    }

    private func close(byPeer: Bool) {
        guard !isClosed else { return }
        isClosed = true
        closedByPeer = byPeer
        for chunk in outbound {
            if let descriptor = chunk.descriptor { Darwin.close(descriptor) }
        }
        outbound.removeAll()
        for descriptor in receivedDescriptors { Darwin.close(descriptor) }
        receivedDescriptors.removeAll()
        if let descriptor = partial?.descriptor { Darwin.close(descriptor) }
        partial = nil
        if let writeSource {
            writeSource.cancel()
            self.writeSource = nil
        }
        if let readSource {
            readSource.cancel()
            self.readSource = nil
        }
        closer.requestClose()
        let callback = onClose
        onClose = nil
        onMessage = nil
        callback?()
    }

    // MARK: Reading

    private func readAvailable() {
        guard !isClosed else { return }
        if readBuffer.isEmpty {
            readBuffer = [UInt8](repeating: 0, count: Self.readChunk)
        }
        while !isClosed {
            let count = readBuffer.withUnsafeMutableBytes {
                UnixSocket.receive(fd, into: $0, descriptors: &receivedDescriptors)
            }
            if count > 0 {
                inbound.append(contentsOf: readBuffer[0..<count])
                if count < readBuffer.count { break }
                continue
            }
            if count == 0 {
                parseFrames()
                close(byPeer: true)
                return
            }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { break }
            close(byPeer: Self.isPeerGone(errno))
            return
        }
        parseFrames()
    }

    private func parseFrames() {
        while !isClosed {
            let frame: (FrameKind, ArraySlice<UInt8>)?
            do {
                frame = try FrameCodec.nextFrame(in: inbound, offset: &inboundOffset)
            } catch {
                close()
                return
            }
            guard let (kind, payload) = frame else { break }
            handle(kind: kind, payload: payload)
        }
        if inboundOffset > 0 && !isClosed {
            inbound.removeFirst(inboundOffset)
            inboundOffset = 0
        }
    }

    private func handle(kind: FrameKind, payload: ArraySlice<UInt8>) {
        switch kind {
        case .control:
            guard partial == nil,
                  let control = try? decoder.decode(ControlMessage.self, from: Data(payload)) else {
                close()
                return
            }
            partial = IncomingMessage(control: control)
        case .data:
            guard partial?.control.hasData == true, partial?.data == nil else {
                close()
                return
            }
            partial?.data = Array(payload)
        case .descriptor:
            guard partial?.control.hasDescriptor == true, partial?.descriptor == nil,
                  !receivedDescriptors.isEmpty else {
                close()
                return
            }
            partial?.descriptor = receivedDescriptors.removeFirst()
        }
        guard let message = partial,
              message.control.hasData != true || message.data != nil,
              message.control.hasDescriptor != true || message.descriptor != nil else { return }
        partial = nil
        if let onMessage {
            onMessage(message)
        } else if let descriptor = message.descriptor {
            Darwin.close(descriptor)
        }
    }

    // MARK: Writing

    private func flush() {
        while !isClosed, !outbound.isEmpty {
            let chunk = outbound[0]
            let sent = chunk.bytes.withUnsafeBytes { raw in
                UnixSocket.send(fd, UnsafeRawBufferPointer(rebasing: raw[chunk.offset...]),
                                passing: chunk.descriptor)
            }
            if sent > 0 {
                if let descriptor = chunk.descriptor {
                    Darwin.close(descriptor)
                    outbound[0].descriptor = nil
                }
                outbound[0].offset += sent
                if outbound[0].offset >= outbound[0].bytes.count {
                    outbound.removeFirst()
                }
                continue
            }
            if sent < 0 && errno == EINTR { continue }
            if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                armWriteSource()
                return
            }
            close(byPeer: Self.isPeerGone(errno))
            return
        }
        guard !isClosed else { return }
        if let writeSource {
            writeSource.cancel()
            self.writeSource = nil
        }
        if closeWhenDrained {
            close()
        }
    }

    private static func isPeerGone(_ code: Int32) -> Bool {
        code == ECONNRESET || code == EPIPE || code == ENOTCONN
    }

    private func armWriteSource() {
        guard writeSource == nil else { return }
        let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.flush() }
        let closer = closer
        source.setCancelHandler { closer.sourceCancelled() }
        closer.openSources += 1
        writeSource = source
        source.activate()
    }
}

/// Closes a descriptor only after every dispatch source watching it has
/// been cancelled, as libdispatch requires. Used on one serial queue.
final class DescriptorCloser {
    let fd: Int32
    var openSources = 0
    private var wantsClose = false

    init(fd: Int32) {
        self.fd = fd
    }

    func sourceCancelled() {
        openSources -= 1
        closeIfDone()
    }

    func requestClose() {
        wantsClose = true
        closeIfDone()
    }

    private func closeIfDone() {
        guard wantsClose, openSources == 0 else { return }
        wantsClose = false
        Darwin.close(fd)
    }
}
