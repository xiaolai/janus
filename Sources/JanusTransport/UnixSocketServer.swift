import Darwin
import Foundation
import JanusProtocol

public struct ServerReply: Sendable {
    public let response: JanusResponse
    public let attachFD: Int32?

    public init(response: JanusResponse, attachFD: Int32? = nil) {
        self.response = response
        self.attachFD = attachFD
    }
}

public enum UnixSocketServerError: Error, Sendable, Equatable {
    case invalidPath(SocketPathError)
    case directoryInsecure
    case symlinkForbidden
    case socketPathOccupied
    case hostAlreadyRunning
    case syscallFailed(name: String, errno: Int32)
}

/// Concurrent `AF_UNIX` stream server enforcing `0700` dir, `0600` socket, `lstat` symlink refusal,
/// peer authentication before parsing untrusted payload bytes, and isolated control vs worker lanes.
public final class UnixSocketServer: @unchecked Sendable {
    public typealias RequestHandler = @Sendable (
        _ request: JanusRequest,
        _ peer: PeerIdentity,
        _ reply: @escaping @Sendable (ServerReply) -> Void
    ) -> Void

    public let socketPath: String
    private let authenticator: PeerAuthenticator
    private let maxConcurrentConnections: Int
    private let controlHandler: RequestHandler
    private let workerHandler: RequestHandler
    private let allowTemporaryPathOverride: Bool

    private let stateLock = NSLock()
    private var lockFD: Int32 = -1
    private var lockFilePath: String = ""
    private var lockInode: ino_t = 0
    private var lockDevice: dev_t = 0
    private var listenFD: Int32 = -1
    private var wakeReadFD: Int32 = -1
    private var wakeWriteFD: Int32 = -1
    private var socketInode: ino_t = 0
    private var socketDevice: dev_t = 0
    private var isRunning = false

    private let acceptQueue = DispatchQueue(label: "com.lixiaolai.janus.transport.accept", qos: .userInitiated)
    private let controlQueue = DispatchQueue(
        label: "com.lixiaolai.janus.transport.control",
        qos: .userInteractive,
        attributes: .concurrent
    )
    private let connectionQueue = DispatchQueue(
        label: "com.lixiaolai.janus.transport.conn",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let rejectQueue = DispatchQueue(
        label: "com.lixiaolai.janus.transport.reject",
        qos: .utility,
        attributes: .concurrent
    )
    private let rejectSemaphore = DispatchSemaphore(value: 8)
    private let connectionSemaphore: DispatchSemaphore
    private let acceptGroup = DispatchGroup()

    public init(
        socketPath: String,
        authenticator: PeerAuthenticator,
        maxConcurrentConnections: Int = 64,
        controlHandler: @escaping RequestHandler,
        workerHandler: @escaping RequestHandler
    ) {
        self.socketPath = socketPath
        self.authenticator = authenticator
        self.maxConcurrentConnections = max(1, maxConcurrentConnections)
        self.connectionSemaphore = DispatchSemaphore(value: max(1, maxConcurrentConnections))
        self.controlHandler = controlHandler
        self.workerHandler = workerHandler
        self.allowTemporaryPathOverride = false
    }

    init(
        socketPath: String,
        authenticator: PeerAuthenticator,
        maxConcurrentConnections: Int = 64,
        allowTemporaryPathOverride: Bool,
        controlHandler: @escaping RequestHandler,
        workerHandler: @escaping RequestHandler
    ) {
        self.socketPath = socketPath
        self.authenticator = authenticator
        self.maxConcurrentConnections = max(1, maxConcurrentConnections)
        self.connectionSemaphore = DispatchSemaphore(value: max(1, maxConcurrentConnections))
        self.controlHandler = controlHandler
        self.workerHandler = workerHandler
        self.allowTemporaryPathOverride = allowTemporaryPathOverride
    }

    deinit {
        stop()
    }

    public func start() throws {
        let validatedPath: String
        do {
            validatedPath = try validateSocketPath(socketPath, allowTmp: allowTemporaryPathOverride)
        } catch let err as SocketPathError {
            throw UnixSocketServerError.invalidPath(err)
        }

        try stateLock.withLock {
            guard !isRunning else { return }
            try ensureSecureParentDirectory(for: validatedPath)

            // Acquire non-blocking exclusive flock on sibling lockfile BEFORE touching any existing socket.
            let candidateLockPath = "\(validatedPath).lock"
            let acquiredLock = try acquireSingletonLock(at: candidateLockPath)
            var keepLock = false
            defer {
                if !keepLock {
                    releaseSingletonLock(fd: acquiredLock.fd)
                }
            }

            try prepareUnoccupiedSocketPath(validatedPath)

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw UnixSocketServerError.syscallFailed(name: "socket", errno: errno)
            }
            var one: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

            var addr = try makeUnixAddress(path: validatedPath)
            let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let bindRC = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    bind(fd, sockPtr, addrLen)
                }
            }
            guard bindRC == 0 else {
                let err = errno
                close(fd)
                throw UnixSocketServerError.syscallFailed(name: "bind", errno: err)
            }

            guard chmod(validatedPath, 0o600) == 0 else {
                let err = errno
                close(fd)
                _ = unlink(validatedPath)
                throw UnixSocketServerError.syscallFailed(name: "chmod", errno: err)
            }

            guard listen(fd, 64) == 0 else {
                let err = errno
                close(fd)
                _ = unlink(validatedPath)
                throw UnixSocketServerError.syscallFailed(name: "listen", errno: err)
            }

            var st = stat()
            if lstat(validatedPath, &st) == 0 {
                socketInode = st.st_ino
                socketDevice = st.st_dev
            }

            var wakePipe: [Int32] = [-1, -1]
            guard pipe(&wakePipe) == 0 else {
                let err = errno
                close(fd)
                _ = unlink(validatedPath)
                throw UnixSocketServerError.syscallFailed(name: "pipe", errno: err)
            }
            _ = fcntl(wakePipe[0], F_SETFL, O_NONBLOCK)
            _ = fcntl(wakePipe[1], F_SETFL, O_NONBLOCK)

            self.lockFD = acquiredLock.fd
            self.lockFilePath = candidateLockPath
            self.lockInode = acquiredLock.inode
            self.lockDevice = acquiredLock.device
            self.listenFD = fd
            self.wakeReadFD = wakePipe[0]
            self.wakeWriteFD = wakePipe[1]
            self.isRunning = true
            keepLock = true

            acceptGroup.enter()
            let capturedListen = fd
            let capturedWake = wakePipe[0]
            acceptQueue.async { [weak self] in
                defer { self?.acceptGroup.leave() }
                self?.acceptLoop(listenFD: capturedListen, wakeReadFD: capturedWake)
            }
        }
    }

    public func stop() {
        let fds: (
            lock: Int32,
            lockPath: String,
            lockInode: ino_t,
            lockDev: dev_t,
            listen: Int32,
            wakeRead: Int32,
            wakeWrite: Int32,
            inode: ino_t,
            dev: dev_t,
            wasRunning: Bool
        ) = stateLock.withLock {
            let tuple = (lockFD, lockFilePath, lockInode, lockDevice, listenFD, wakeReadFD, wakeWriteFD, socketInode, socketDevice, isRunning)
            lockFD = -1
            lockFilePath = ""
            lockInode = 0
            lockDevice = 0
            listenFD = -1
            wakeReadFD = -1
            wakeWriteFD = -1
            isRunning = false
            return tuple
        }
        guard fds.wasRunning else { return }

        if fds.wakeWrite >= 0 {
            var byte: UInt8 = 1
            _ = write(fds.wakeWrite, &byte, 1)
            close(fds.wakeWrite)
        }
        acceptGroup.wait()

        if fds.wakeRead >= 0 {
            close(fds.wakeRead)
        }
        if fds.listen >= 0 {
            close(fds.listen)
        }
        var st = stat()
        if lstat(socketPath, &st) == 0
            && (st.st_mode & S_IFMT) == S_IFSOCK
            && st.st_ino == fds.inode
            && st.st_dev == fds.dev {
            _ = unlink(socketPath)
        }
        if fds.lock >= 0 {
            releaseSingletonLock(fd: fds.lock)
        }
    }

    public enum AcceptRetryAction: Sendable, Equatable {
        case retryImmediately
        case backoffThenRetry
        case stop
    }

    /// Distinguishes transient `accept()` failures from fatal listening-socket errors
    /// so `ECONNABORTED` or FD/buffer exhaustion never silently kills the accept loop.
    public static func acceptRetryAction(for code: Int32) -> AcceptRetryAction {
        switch code {
        case EINTR, EAGAIN, EWOULDBLOCK, ECONNABORTED:
            return .retryImmediately
        case EMFILE, ENFILE, ENOBUFS, ENOMEM:
            return .backoffThenRetry
        default:
            return .stop
        }
    }

    private func acceptLoop(listenFD: Int32, wakeReadFD: Int32) {
        while true {
            var pollFDs = [
                pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0),
            ]
            let ready = poll(&pollFDs, nfds_t(pollFDs.count), -1)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if (pollFDs[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                break
            }
            guard (pollFDs[0].revents & Int16(POLLIN)) != 0 else {
                continue
            }

            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 {
                switch Self.acceptRetryAction(for: errno) {
                case .retryImmediately:
                    continue
                case .backoffThenRetry:
                    usleep(50_000)
                    continue
                case .stop:
                    break
                }
                break
            }

            var one: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            applySocketTimeout(fd: clientFD, seconds: 2)

            guard connectionSemaphore.wait(timeout: .now()) == .success else {
                if rejectSemaphore.wait(timeout: .now()) == .success {
                    let busy = JanusResponse.failure(
                        requestId: "unknown",
                        operation: "unknown",
                        error: JanusError(code: .targetBusy, detailCode: "server_connection_limit")
                    )
                    applySocketTimeout(fd: clientFD, seconds: 1)
                    rejectQueue.async { [rejectSemaphore] in
                        defer {
                            close(clientFD)
                            rejectSemaphore.signal()
                        }
                        try? writeFrame(fd: clientFD, response: busy)
                    }
                } else {
                    close(clientFD)
                }
                continue
            }

            connectionQueue.async { [weak self] in
                guard let self else {
                    close(clientFD)
                    return
                }
                self.handleConnection(clientFD: clientFD)
            }
        }
    }

    private func handleConnection(clientFD: Int32) {
        let closer = ClientConnectionGuard(fd: clientFD, semaphore: connectionSemaphore)

        // 1. Authenticate BEFORE reading untrusted JSON payloads.
        let peer: PeerIdentity
        do {
            peer = try authenticator.authenticate(socketFD: clientFD)
            guard peer.requirementMatched else {
                throw JanusError(code: .peerRejected, detailCode: "requirement_not_matched")
            }
        } catch let janusErr as JanusError {
            let resp = JanusResponse.failure(requestId: "unknown", operation: "unknown", error: janusErr)
            try? writeFrame(fd: clientFD, response: resp)
            closer.finish()
            return
        } catch {
            let resp = JanusResponse.failure(
                requestId: "unknown",
                operation: "unknown",
                error: JanusError(code: .peerRejected, detailCode: "auth_exception")
            )
            try? writeFrame(fd: clientFD, response: resp)
            closer.finish()
            return
        }

        // 2. Read one length-prefixed JSON frame (strict 1 MiB cap).
        let request: JanusRequest
        do {
            let payload = try readFramePayload(fd: clientFD)
            request = try FrameCodec.decodeJSON(JanusRequest.self, from: payload)
        } catch let frameErr as FrameCodecError {
            let detail: String
            switch frameErr {
            case .emptyFrame: detail = "empty_frame"
            case .frameTooLarge: detail = "frame_too_large"
            case .truncatedHeader, .truncatedPayload: detail = "truncated_frame"
            case .invalidUTF8: detail = "invalid_utf8"
            case .invalidJSON: detail = "invalid_json"
            }
            let resp = JanusResponse.failure(
                requestId: "unknown",
                operation: "unknown",
                error: JanusError(code: .invalidRequest, detailCode: detail)
            )
            try? writeFrame(fd: clientFD, response: resp)
            closer.finish()
            return
        } catch {
            let resp = JanusResponse.failure(
                requestId: "unknown",
                operation: "unknown",
                error: JanusError(code: .invalidRequest, detailCode: "read_failed")
            )
            try? writeFrame(fd: clientFD, response: resp)
            closer.finish()
            return
        }

        // 3. Route control verbs strictly onto the dedicated control lane.
        let replyOnce: @Sendable (ServerReply) -> Void = { [closer] serverReply in
            guard closer.claimReply() else {
                if let fd = serverReply.attachFD, fd >= 0 {
                    close(fd)
                }
                return
            }
            defer {
                if let fd = serverReply.attachFD, fd >= 0 {
                    close(fd)
                }
                closer.finish()
            }
            do {
                try writeFrame(fd: clientFD, response: serverReply.response)
                if let attachFD = serverReply.attachFD, attachFD >= 0 {
                    try SocketFDTransfer.sendFD(attachFD, over: clientFD)
                }
            } catch {
                // Client disconnected or write failed; connection closes cleanly in defer.
            }
        }

        if JanusOperation.controlOperations.contains(request.operation) {
            controlQueue.async { [controlHandler] in
                controlHandler(request, peer, replyOnce)
            }
        } else {
            workerHandler(request, peer, replyOnce)
        }
    }

    private func ensureSecureParentDirectory(for socketPath: String) throws {
        let dirPath = (socketPath as NSString).deletingLastPathComponent
        guard !dirPath.isEmpty, dirPath.hasPrefix("/") else {
            throw UnixSocketServerError.directoryInsecure
        }
        let fm = FileManager.default
        var st = stat()
        if lstat(dirPath, &st) != 0 {
            if errno == ENOENT {
                try fm.createDirectory(
                    atPath: dirPath,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                guard lstat(dirPath, &st) == 0 else {
                    throw UnixSocketServerError.syscallFailed(name: "lstat", errno: errno)
                }
            } else {
                throw UnixSocketServerError.syscallFailed(name: "lstat", errno: errno)
            }
        }
        guard (st.st_mode & S_IFMT) != S_IFLNK else {
            throw UnixSocketServerError.symlinkForbidden
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw UnixSocketServerError.directoryInsecure
        }
        guard st.st_uid == getuid(), (st.st_mode & 0o077) == 0 else {
            throw UnixSocketServerError.directoryInsecure
        }
    }

    private func acquireSingletonLock(at path: String) throws -> (fd: Int32, inode: ino_t, device: dev_t) {
        // Never unlink lockfiles; verify fstat(fd) matches lstat(path) after flock to prevent inode races.
        for _ in 0..<3 {
            let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else {
                let err = errno
                if err == ELOOP {
                    throw UnixSocketServerError.symlinkForbidden
                }
                throw UnixSocketServerError.syscallFailed(name: "open_lock", errno: err)
            }
            var st = stat()
            guard fstat(fd, &st) == 0 else {
                let err = errno
                close(fd)
                throw UnixSocketServerError.syscallFailed(name: "fstat_lock", errno: err)
            }
            guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid() else {
                close(fd)
                throw UnixSocketServerError.directoryInsecure
            }
            _ = fchmod(fd, 0o600)
            if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                let err = errno
                close(fd)
                if err == EWOULDBLOCK || err == EAGAIN {
                    throw UnixSocketServerError.hostAlreadyRunning
                }
                throw UnixSocketServerError.syscallFailed(name: "flock", errno: err)
            }
            var lst = stat()
            if lstat(path, &lst) == 0
                && (lst.st_mode & S_IFMT) == S_IFREG
                && lst.st_ino == st.st_ino
                && lst.st_dev == st.st_dev {
                return (fd: fd, inode: st.st_ino, device: st.st_dev)
            }
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        throw UnixSocketServerError.hostAlreadyRunning
    }

    private func releaseSingletonLock(fd: Int32) {
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    private func prepareUnoccupiedSocketPath(_ path: String) throws {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            if errno == ENOENT { return }
            throw UnixSocketServerError.syscallFailed(name: "lstat", errno: errno)
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw UnixSocketServerError.symlinkForbidden
        }
        guard (st.st_mode & S_IFMT) == S_IFSOCK, st.st_uid == getuid() else {
            throw UnixSocketServerError.socketPathOccupied
        }
        guard unlink(path) == 0 else {
            throw UnixSocketServerError.syscallFailed(name: "unlink", errno: errno)
        }
    }
}

private final class ClientConnectionGuard: @unchecked Sendable {
    private let fd: Int32
    private let semaphore: DispatchSemaphore
    private let lock = NSLock()
    private var replied = false
    private var closed = false

    init(fd: Int32, semaphore: DispatchSemaphore) {
        self.fd = fd
        self.semaphore = semaphore
    }

    func claimReply() -> Bool {
        lock.withLock {
            guard !replied else { return false }
            replied = true
            return true
        }
    }

    func finish() {
        let shouldClose = lock.withLock {
            guard !closed else { return false }
            closed = true
            return true
        }
        if shouldClose {
            close(fd)
            semaphore.signal()
        }
    }
}

// MARK: - Shared Low-Level Socket Helpers

func validateSocketPath(_ path: String, allowTmp: Bool) throws -> String {
    guard !path.isEmpty else { throw SocketPathError.empty }
    guard !path.utf8.contains(0) else { throw SocketPathError.containsNUL }
    guard path.hasPrefix("/") else { throw SocketPathError.notAbsolute }
    if path.split(separator: "/", omittingEmptySubsequences: false).contains("..") {
        throw SocketPathError.containsTraversal
    }
    if !allowTmp {
        return try JanusSocketPath.validate(path)
    }
    guard path.utf8.count < JanusSocketPath.maxSunPathBytes else {
        throw SocketPathError.exceedsSunPathLimit(actual: path.utf8.count, limit: JanusSocketPath.maxSunPathBytes)
    }
    return path
}

func makeUnixAddress(path: String) throws -> sockaddr_un {
    let utf8 = Array(path.utf8)
    guard utf8.count < JanusSocketPath.maxSunPathBytes else {
        throw UnixSocketServerError.invalidPath(.exceedsSunPathLimit(actual: utf8.count, limit: JanusSocketPath.maxSunPathBytes))
    }
    var addr = sockaddr_un()
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        buf.initializeMemory(as: UInt8.self, repeating: 0)
        for (idx, byte) in utf8.enumerated() {
            buf[idx] = byte
        }
    }
    return addr
}

func applySocketTimeout(fd: Int32, seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

func readExact(fd: Int32, count: Int) throws -> Data {
    var data = Data(count: count)
    var total = 0
    try data.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress else { return }
        while total < count {
            let n = recv(fd, base.advanced(by: total), count - total, 0)
            if n == 0 {
                throw FrameCodecError.truncatedPayload(expected: count, actual: total)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw FrameCodecError.truncatedPayload(expected: count, actual: total)
            }
            total += n
        }
    }
    return data
}

func readFramePayload(fd: Int32) throws -> Data {
    let header = try readExact(fd: fd, count: FrameCodec.headerSize)
    let length = try FrameCodec.decodeHeader(header)
    return try readExact(fd: fd, count: length)
}

func writeAll(fd: Int32, data: Data) throws {
    try data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var written = 0
        while written < raw.count {
            let n = send(fd, base.advanced(by: written), raw.count - written, 0)
            if n < 0 {
                if errno == EINTR { continue }
                throw JanusError(code: .hostUnavailable, detailCode: "socket_write_failed")
            }
            written += n
        }
    }
}

func writeFrame(fd: Int32, response: JanusResponse) throws {
    let frame = try FrameCodec.encodeJSON(response)
    try writeAll(fd: fd, data: frame)
}
