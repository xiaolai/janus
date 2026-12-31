import Darwin
import Foundation
import JanusVMGuestCore

private final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func requestStop() {
        lock.withLock { stopped = true }
    }

    var isStopped: Bool {
        lock.withLock { stopped }
    }
}

private func writeAllFD(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return true }
        var offset = 0
        while offset < data.count {
            let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}

private func serveJSONLinesLoop(
    readFD: Int32,
    writeFD: Int32,
    dispatcher: VMGuestDispatcher,
    stopFlag: StopFlag
) -> Bool {
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 65_536)
    let maxFrameBytes = VMGuestDispatcher.maxFrameBytes

    while !stopFlag.isStopped {
        if let nl = buffer.firstIndex(of: 0x0A) {
            var line = buffer.prefix(upTo: nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            if line.last == 0x0D { line = line.dropLast() }
            if line.isEmpty { continue }
            var (resp, stop) = dispatcher.dispatch(line: Data(line))
            resp.append(0x0A)
            if !writeAllFD(writeFD, resp) { return false }
            if stop { return true }
            continue
        }
        if buffer.count > maxFrameBytes {
            var err = VMGuestDispatcher.jsonRPCError(
                id: NSNull(),
                code: -32600,
                message: "Request exceeds \(maxFrameBytes) bytes.",
                errorCode: "PROTOCOL_ERROR"
            )
            err.append(0x0A)
            _ = writeAllFD(writeFD, err)
            return false
        }
        var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pfd, 1, 200)
        if ready == 0 { continue }
        if ready < 0 {
            if errno == EINTR { continue }
            return false
        }
        let n = Darwin.read(readFD, &chunk, chunk.count)
        if n > 0 {
            buffer.append(contentsOf: chunk.prefix(n))
        } else if n == 0 {
            if !buffer.isEmpty {
                var line = buffer
                if line.last == 0x0D { line = line.dropLast() }
                if !line.isEmpty {
                    var (resp, stop) = dispatcher.dispatch(line: line)
                    resp.append(0x0A)
                    _ = writeAllFD(writeFD, resp)
                    return stop
                }
            }
            return false
        } else if errno != EINTR {
            return false
        }
    }
    return true
}

private func installSignalHandlers(stopFlag: StopFlag) -> [any DispatchSourceSignal] {
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    signal(SIGPIPE, SIG_IGN)
    let queue = DispatchQueue(label: "com.lixiaolai.janus.vm-guest.signals")
    let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
    let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
    term.setEventHandler { stopFlag.requestStop() }
    intr.setEventHandler { stopFlag.requestStop() }
    term.resume()
    intr.resume()
    return [term, intr]
}

private func runServeUnixSocket(path: String, dispatcher: VMGuestDispatcher) -> Int32 {
    guard !path.isEmpty, !path.utf8.contains(0) else {
        fputs("Invalid --socket path.\n", stderr)
        return 2
    }
    let url = URL(fileURLWithPath: path)
    let dir = url.deletingLastPathComponent()
    do {
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var dirStat = stat()
        guard lstat(dir.path, &dirStat) == 0, (dirStat.st_mode & S_IFMT) != S_IFLNK else {
            fputs("Refusing symlinked socket parent directory.\n", stderr)
            return 2
        }
        _ = chmod(dir.path, 0o700)
    } catch {
        fputs("Failed creating socket directory.\n", stderr)
        return 1
    }

    var existing = stat()
    if lstat(path, &existing) == 0 {
        if (existing.st_mode & S_IFMT) != S_IFSOCK {
            fputs("Refusing to overwrite non-socket file.\n", stderr)
            return 2
        }
        unlink(path)
    }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
        fputs("Socket path exceeds sun_path limit.\n", stderr)
        return 2
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for (idx, b) in bytes.enumerated() { raw[idx] = b }
        raw[bytes.count] = 0
    }

    let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
    guard listenFD >= 0 else {
        fputs("Failed creating AF_UNIX socket.\n", stderr)
        return 1
    }
    defer {
        Darwin.close(listenFD)
        unlink(path)
    }

    let bound = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.bind(listenFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard bound == 0 else {
        fputs("Failed binding AF_UNIX socket.\n", stderr)
        return 1
    }
    _ = chmod(path, 0o600)
    guard listen(listenFD, 8) == 0 else {
        fputs("Failed listening on AF_UNIX socket.\n", stderr)
        return 1
    }

    let stopFlag = StopFlag()
    let signalSources = installSignalHandlers(stopFlag: stopFlag)
    defer { _ = signalSources }

    while !stopFlag.isStopped {
        var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pfd, 1, 200)
        if ready <= 0 { continue }
        let clientFD = accept(listenFD, nil, nil)
        if clientFD < 0 { continue }
        var one: Int32 = 1
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let requestedStop = serveJSONLinesLoop(
            readFD: clientFD,
            writeFD: clientFD,
            dispatcher: dispatcher,
            stopFlag: stopFlag
        )
        Darwin.close(clientFD)
        if requestedStop { break }
    }
    return 0
}

private func optionValue(_ name: String, in args: [String]) -> String? {
    guard let idx = args.firstIndex(of: name), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

private func runSingleShot(method: String, args: [String], dispatcher: VMGuestDispatcher) -> Int32 {
    var params: [String: Any] = [:]
    if let bid = optionValue("--bundle", in: args) ?? optionValue("--bundle-id", in: args) {
        params["bundleId"] = bid
    }
    if let depthStr = optionValue("--max-depth", in: args) {
        params["maxDepth"] = depthStr
    }
    if let nodesStr = optionValue("--max-nodes", in: args) {
        params["maxNodes"] = nodesStr
    }
    if let outPath = optionValue("--output", in: args) {
        params["output"] = outPath
    }
    if let expPID = optionValue("--expected-pid", in: args) {
        params["expectedPid"] = expPID
    }
    if let expBin = optionValue("--expected-binary-path", in: args) {
        params["expectedBinaryPath"] = expBin
    }
    if let expSHA = optionValue("--expected-sha256", in: args) {
        params["expectedSha256"] = expSHA
    }

    let req: [String: Any] = [
        "jsonrpc": "2.0",
        "id": 1,
        "method": method,
        "params": params,
    ]
    guard let reqData = try? JSONSerialization.data(withJSONObject: req, options: []) else {
        var err = VMGuestDispatcher.jsonRPCError(id: 1, code: -32603, message: "Failed encoding request.", errorCode: "PROTOCOL_ERROR")
        err.append(0x0A)
        _ = writeAllFD(STDOUT_FILENO, err)
        return 1
    }
    var (resp, _) = dispatcher.dispatch(line: reqData)
    resp.append(0x0A)
    _ = writeAllFD(STDOUT_FILENO, resp)

    if let parsed = (try? JSONSerialization.jsonObject(with: resp, options: [])) as? [String: Any],
       let result = parsed["result"] as? [String: Any],
       (result["ok"] as? Bool) == true {
        return 0
    }
    return 1
}

private func main() -> Int32 {
    let args = Array(CommandLine.arguments.dropFirst())
    let defaultBundle = optionValue("--bundle", in: args) ?? optionValue("--bundle-id", in: args)
    let dispatcher = VMGuestDispatcher(backend: LiveVMGuestBackend(), defaultBundle: defaultBundle)

    guard let first = args.first else {
        var err = VMGuestDispatcher.jsonRPCError(
            id: NSNull(),
            code: -32600,
            message: "Usage: janus-vm-guest (--serve [--stdio | --socket <path>] | health | identity | ax-tree | capture) [--bundle <id>]",
            errorCode: "INVALID_REQUEST"
        )
        err.append(0x0A)
        _ = writeAllFD(STDOUT_FILENO, err)
        return 2
    }

    if first == "--serve" || first == "serve" {
        if let sockPath = optionValue("--socket", in: args) {
            return runServeUnixSocket(path: sockPath, dispatcher: dispatcher)
        }
        let stopFlag = StopFlag()
        let signalSources = installSignalHandlers(stopFlag: stopFlag)
        defer { _ = signalSources }
        _ = serveJSONLinesLoop(
            readFD: STDIN_FILENO,
            writeFD: STDOUT_FILENO,
            dispatcher: dispatcher,
            stopFlag: stopFlag
        )
        return 0
    }

    switch first {
    case "health", "identity", "ax-tree", "capture":
        return runSingleShot(method: first, args: Array(args.dropFirst()), dispatcher: dispatcher)
    default:
        var err = VMGuestDispatcher.jsonRPCError(
            id: NSNull(),
            code: -32601,
            message: "Unknown command '\(first)'.",
            errorCode: "PROTOCOL_ERROR"
        )
        err.append(0x0A)
        _ = writeAllFD(STDOUT_FILENO, err)
        return 2
    }
}

exit(main())
