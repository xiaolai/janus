import Darwin
import Foundation
import JanusProtocol

public struct ClientResponse: Sendable {
    public let response: JanusResponse
    public let receivedFD: Int32?

    public init(response: JanusResponse, receivedFD: Int32? = nil) {
        self.response = response
        self.receivedFD = receivedFD
    }
}

/// Deadline-bounded, fail-closed `AF_UNIX` client shared by `janus` CLI and `janus-mcp`.
public enum UnixSocketClient {
    public static func isSocketPresent(at socketPath: String) -> Bool {
        guard (try? JanusSocketPath.validate(socketPath)) != nil else {
            return false
        }
        var st = stat()
        guard lstat(socketPath, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFSOCK
    }

    public static func send(
        request: JanusRequest,
        socketPath: String = JanusSocketPath.defaultPath,
        timeoutMs: Int? = nil,
        expectFDIfCapture: Bool = false
    ) throws -> ClientResponse {
        try send(
            request: request,
            socketPath: socketPath,
            timeoutMs: timeoutMs,
            expectFDIfCapture: expectFDIfCapture,
            allowTemporaryPathOverride: false
        )
    }

    static func send(
        request: JanusRequest,
        socketPath: String,
        timeoutMs: Int? = nil,
        expectFDIfCapture: Bool = false,
        allowTemporaryPathOverride: Bool
    ) throws -> ClientResponse {
        let validatedPath: String
        do {
            validatedPath = try validateSocketPath(socketPath, allowTmp: allowTemporaryPathOverride)
        } catch {
            throw JanusError(code: .invalidRequest, detailCode: "invalid_socket_path")
        }

        // Refuse missing paths, symlinks, or non-socket files before connecting.
        var st = stat()
        guard lstat(validatedPath, &st) == 0 else {
            throw JanusError(code: .hostUnavailable, detailCode: "socket_missing")
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw JanusError(code: .policyDenied, detailCode: "socket_symlink_forbidden")
        }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else {
            throw JanusError(code: .hostUnavailable, detailCode: "not_a_socket")
        }

        let effectiveTimeoutMs = max(1, min(timeoutMs ?? request.deadlineMs, JanusProtocolConstants.maxDeadlineMs + 500))
        let deadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(effectiveTimeoutMs) * 1_000_000

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw JanusError(code: .hostUnavailable, detailCode: "socket_create_failed")
        }
        defer { close(fd) }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let existingFlags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, existingFlags | O_NONBLOCK)

        var addr = try makeUnixAddress(path: validatedPath)
        let connectRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connectRC != 0 {
            if errno == EINPROGRESS {
                try waitPoll(fd: fd, events: Int16(POLLOUT), deadlineNs: deadlineNs)
                var soError: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0, soError == 0 else {
                    throw JanusError(code: .hostUnavailable, detailCode: "connect_failed")
                }
            } else {
                throw JanusError(code: .hostUnavailable, detailCode: "connect_refused")
            }
        }

        let frame = try FrameCodec.encodeJSON(request)
        try writeAllWithDeadline(fd: fd, data: frame, deadlineNs: deadlineNs)

        let header = try readExactWithDeadline(fd: fd, count: FrameCodec.headerSize, deadlineNs: deadlineNs)
        let length: Int
        do {
            length = try FrameCodec.decodeHeader(header)
        } catch {
            throw JanusError(code: .hostUnavailable, detailCode: "invalid_response_header")
        }
        let body = try readExactWithDeadline(fd: fd, count: length, deadlineNs: deadlineNs)
        let response: JanusResponse
        do {
            response = try FrameCodec.decodeJSON(JanusResponse.self, from: body)
        } catch {
            throw JanusError(code: .hostUnavailable, detailCode: "invalid_response_json")
        }

        var receivedFD: Int32?
        if expectFDIfCapture,
           response.ok,
           case .capture(let capture) = response.payload,
           capture.hasFD {
            try waitPoll(fd: fd, events: Int16(POLLIN), deadlineNs: deadlineNs)
            _ = fcntl(fd, F_SETFL, existingFlags)
            receivedFD = try SocketFDTransfer.receiveFD(over: fd).fd
        }
        return ClientResponse(response: response, receivedFD: receivedFD)
    }

    private static func remainingMs(until deadlineNs: UInt64) throws -> Int32 {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadlineNs else {
            throw JanusError(code: .deadlineExceeded, detailCode: "client_deadline")
        }
        let diffNs = deadlineNs - now
        return Int32(min(UInt64(Int32.max), max(1, (diffNs + 999_999) / 1_000_000)))
    }

    private static func waitPoll(fd: Int32, events: Int16, deadlineNs: UInt64) throws {
        while true {
            let timeout = try remainingMs(until: deadlineNs)
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let rc = poll(&pfd, 1, timeout)
            if rc > 0 {
                return
            }
            if rc == 0 {
                throw JanusError(code: .deadlineExceeded, detailCode: "client_poll_timeout")
            }
            if errno == EINTR { continue }
            throw JanusError(code: .hostUnavailable, detailCode: "client_poll_failed")
        }
    }

    private static func writeAllWithDeadline(fd: Int32, data: Data, deadlineNs: UInt64) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.send(fd, base.advanced(by: written), raw.count - written, 0)
                if n > 0 {
                    written += n
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    try waitPoll(fd: fd, events: Int16(POLLOUT), deadlineNs: deadlineNs)
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw JanusError(code: .hostUnavailable, detailCode: "client_write_failed")
                }
            }
        }
    }

    private static func readExactWithDeadline(fd: Int32, count: Int, deadlineNs: UInt64) throws -> Data {
        var data = Data(count: count)
        var total = 0
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while total < count {
                let n = recv(fd, base.advanced(by: total), count - total, 0)
                if n > 0 {
                    total += n
                } else if n == 0 {
                    throw JanusError(code: .hostUnavailable, detailCode: "host_eof")
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    try waitPoll(fd: fd, events: Int16(POLLIN), deadlineNs: deadlineNs)
                } else if errno == EINTR {
                    continue
                } else {
                    throw JanusError(code: .hostUnavailable, detailCode: "client_read_failed")
                }
            }
        }
        return data
    }
}
