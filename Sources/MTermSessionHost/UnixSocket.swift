import Darwin
import Foundation

/// Thin wrappers over the BSD socket calls the helper and client need.
/// Every descriptor is close-on-exec so forked shells never inherit it, and
/// sockets use `SO_NOSIGPIPE` instead of a process-wide SIGPIPE disposition.
enum UnixSocket {
    /// `sun_path` holds 104 bytes including the terminating NUL.
    static let maxPathLength = 103

    static func posixError(_ what: String, _ code: Int32 = errno) -> SessionHostError {
        SessionHostError(.io, "\(what): \(String(cString: strerror(code)))")
    }

    static func makeStreamSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posixError("socket") }
        setCloseOnExec(fd)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    static func setCloseOnExec(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFD)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
        }
    }

    static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        let bytes = Array(path.utf8)
        guard bytes.count <= maxPathLength else {
            throw SessionHostError(.io, "socket path too long: \(path)")
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func bind(_ fd: Int32, path: String) throws {
        let result = try withAddress(path) { Darwin.bind(fd, $0, $1) }
        guard result == 0 else { throw posixError("bind \(path)") }
    }

    static func connect(_ fd: Int32, path: String) throws {
        let result = try withAddress(path) { Darwin.connect(fd, $0, $1) }
        guard result == 0 else {
            let code = errno
            if code == ENOENT || code == ECONNREFUSED {
                throw SessionHostError(.notRunning, "no helper listening at \(path)")
            }
            throw posixError("connect \(path)", code)
        }
    }

    static func peerUID(_ fd: Int32) -> uid_t? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
    }

    /// The pid of the process that connected the peer socket.
    static func peerPID(_ fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else { return nil }
        return pid
    }

    // MARK: Descriptor passing

    // Darwin aligns control messages to 4 bytes; cmsghdr is 12 bytes.
    private static let cmsgHeaderLength = 12
    private static func align(_ length: Int) -> Int { (length + 3) & ~3 }

    /// Sends `bytes`, attaching `descriptor` as `SCM_RIGHTS` when given.
    /// Returns the byte count or -1 with `errno` set. The descriptor travels
    /// whenever the result is positive.
    static func send(_ fd: Int32, _ bytes: UnsafeRawBufferPointer, passing descriptor: Int32?) -> Int {
        guard let descriptor else {
            return Darwin.send(fd, bytes.baseAddress, bytes.count, 0)
        }
        var iov = iovec(iov_base: UnsafeMutableRawPointer(mutating: bytes.baseAddress), iov_len: bytes.count)
        let controlLength = cmsgHeaderLength + align(MemoryLayout<Int32>.size)
        var control = [UInt8](repeating: 0, count: controlLength)
        return control.withUnsafeMutableBytes { raw -> Int in
            raw.storeBytes(of: UInt32(cmsgHeaderLength + MemoryLayout<Int32>.size), toByteOffset: 0, as: UInt32.self)
            raw.storeBytes(of: SOL_SOCKET, toByteOffset: 4, as: Int32.self)
            raw.storeBytes(of: SCM_RIGHTS, toByteOffset: 8, as: Int32.self)
            raw.storeBytes(of: descriptor, toByteOffset: cmsgHeaderLength, as: Int32.self)
            return withUnsafeMutablePointer(to: &iov) { iovPointer in
                var message = msghdr(
                    msg_name: nil, msg_namelen: 0,
                    msg_iov: iovPointer, msg_iovlen: 1,
                    msg_control: raw.baseAddress, msg_controllen: socklen_t(controlLength),
                    msg_flags: 0)
                return sendmsg(fd, &message, 0)
            }
        }
    }

    /// Receives into `buffer`, appending any passed descriptors (made
    /// close-on-exec) to `descriptors`. Returns the byte count, 0 on EOF or
    /// -1 with `errno` set. Truncated ancillary data reports `EMSGSIZE`.
    static func receive(_ fd: Int32, into buffer: UnsafeMutableRawBufferPointer,
                        descriptors: inout [Int32]) -> Int {
        var iov = iovec(iov_base: buffer.baseAddress, iov_len: buffer.count)
        var control = [UInt8](repeating: 0, count: 256)
        let count: Int = control.withUnsafeMutableBytes { raw in
            withUnsafeMutablePointer(to: &iov) { iovPointer in
                var message = msghdr(
                    msg_name: nil, msg_namelen: 0,
                    msg_iov: iovPointer, msg_iovlen: 1,
                    msg_control: raw.baseAddress, msg_controllen: socklen_t(raw.count),
                    msg_flags: 0)
                let result = recvmsg(fd, &message, 0)
                guard result >= 0 else { return result }
                var offset = 0
                let total = Int(message.msg_controllen)
                while offset + cmsgHeaderLength <= total {
                    let length = Int(raw.load(fromByteOffset: offset, as: UInt32.self))
                    let level = raw.load(fromByteOffset: offset + 4, as: Int32.self)
                    let type = raw.load(fromByteOffset: offset + 8, as: Int32.self)
                    guard length >= cmsgHeaderLength, offset + length <= total else { break }
                    if level == SOL_SOCKET && type == SCM_RIGHTS {
                        let fdCount = (length - cmsgHeaderLength) / MemoryLayout<Int32>.size
                        for index in 0..<fdCount {
                            let received = raw.load(
                                fromByteOffset: offset + cmsgHeaderLength + index * MemoryLayout<Int32>.size,
                                as: Int32.self)
                            setCloseOnExec(received)
                            descriptors.append(received)
                        }
                    }
                    offset += align(length)
                }
                if message.msg_flags & MSG_CTRUNC != 0 {
                    errno = EMSGSIZE
                    return -1
                }
                return result
            }
        }
        return count
    }
}
