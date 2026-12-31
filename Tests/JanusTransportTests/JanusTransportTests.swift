import Darwin
import Foundation
import JanusProtocol
@testable import JanusTransport
import XCTest

private struct MockPeerAuthenticator: PeerAuthenticator {
    let result: Result<PeerIdentity, JanusError>

    func authenticate(socketFD: Int32) throws -> PeerIdentity {
        try result.get()
    }
}

final class JanusTransportTests: XCTestCase {
    func testSocketRoundtripAndPermissions() throws {
        let dir = try makeShortSocketDir(permissions: 0o700)
        defer { try? FileManager.default.removeItem(at: dir) }
        let socketPath = dir.appendingPathComponent("j.sock").path

        let auth = MockPeerAuthenticator(result: .success(PeerIdentity(
            uid: getuid(),
            pid: getpid(),
            pidVersion: 1,
            bundleIdentifier: "com.example.cli",
            teamIdentifier: "TESTTEAM01",
            requirementMatched: true
        )))

        let server = UnixSocketServer(
            socketPath: socketPath,
            authenticator: auth,
            controlHandler: { req, _, reply in
                reply(ServerReply(response: .success(
                    requestId: req.requestId,
                    operation: req.operation,
                    policyVersion: "v1",
                    durationMs: 1,
                    payload: .health(HealthReport(
                        status: "ok",
                        hostVersion: "0.1.0",
                        policyVersion: "v1",
                        uptimeMs: 10,
                        openBreakers: []
                    ))
                )))
            },
            workerHandler: { req, _, reply in
                reply(ServerReply(response: .failure(
                    requestId: req.requestId,
                    operation: req.operation,
                    error: JanusError(code: .policyDenied, detailCode: "stub")
                )))
            }
        )
        try server.start()
        defer { server.stop() }

        var st = stat()
        XCTAssertEqual(lstat(socketPath, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFSOCK)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let resp = try UnixSocketClient.send(
            request: JanusRequest(requestId: "r1", operation: JanusOperation.health),
            socketPath: socketPath
        )
        XCTAssertTrue(resp.response.ok)
        XCTAssertEqual(resp.response.requestId, "r1")

        let workerResp = try UnixSocketClient.send(
            request: JanusRequest(requestId: "r2", operation: JanusOperation.testWindowTitle),
            socketPath: socketPath
        )
        XCTAssertFalse(workerResp.response.ok)
        XCTAssertEqual(workerResp.response.error?.code, .policyDenied)
    }

    func testSymlinkAndInsecureDirectoryRefused() throws {
        let auth = MockPeerAuthenticator(result: .success(PeerIdentity(
            uid: getuid(),
            pid: getpid(),
            pidVersion: 1,
            bundleIdentifier: "com.example.cli",
            teamIdentifier: nil,
            requirementMatched: true
        )))

        // 0755 dir refused
        let insecureDir = try makeShortSocketDir(permissions: 0o755)
        defer { try? FileManager.default.removeItem(at: insecureDir) }
        let insecureSock = insecureDir.appendingPathComponent("j.sock").path
        let server1 = UnixSocketServer(
            socketPath: insecureSock,
            authenticator: auth,
            controlHandler: { _, _, _ in },
            workerHandler: { _, _, _ in }
        )
        XCTAssertThrowsError(try server1.start()) { err in
            XCTAssertEqual(err as? UnixSocketServerError, .directoryInsecure)
        }

        // Symlink socket refused on both server and client
        let secureDir = try makeShortSocketDir(permissions: 0o700)
        defer { try? FileManager.default.removeItem(at: secureDir) }
        let targetFile = secureDir.appendingPathComponent("real")
        try Data().write(to: targetFile)
        let symPath = secureDir.appendingPathComponent("sym.sock").path
        try FileManager.default.createSymbolicLink(atPath: symPath, withDestinationPath: targetFile.path)

        let server2 = UnixSocketServer(
            socketPath: symPath,
            authenticator: auth,
            controlHandler: { _, _, _ in },
            workerHandler: { _, _, _ in }
        )
        XCTAssertThrowsError(try server2.start()) { err in
            XCTAssertEqual(err as? UnixSocketServerError, .symlinkForbidden)
        }
        XCTAssertThrowsError(try UnixSocketClient.send(
            request: JanusRequest(operation: JanusOperation.health),
            socketPath: symPath
        )) { err in
            XCTAssertEqual((err as? JanusError)?.code, .policyDenied)
        }
    }

    func testPeerRejectedStopsBeforeHandler() throws {
        let dir = try makeShortSocketDir(permissions: 0o700)
        defer { try? FileManager.default.removeItem(at: dir) }
        let socketPath = dir.appendingPathComponent("j.sock").path

        let handlerCalled = LockedFlag()
        let server = UnixSocketServer(
            socketPath: socketPath,
            authenticator: MockPeerAuthenticator(result: .failure(JanusError(code: .peerRejected, detailCode: "denied"))),
            controlHandler: { _, _, reply in
                handlerCalled.set()
                reply(ServerReply(response: .failure(requestId: "x", operation: "health", error: JanusError(code: .internalError))))
            },
            workerHandler: { _, _, _ in handlerCalled.set() }
        )
        try server.start()
        defer { server.stop() }

        let resp = try UnixSocketClient.send(
            request: JanusRequest(operation: JanusOperation.health),
            socketPath: socketPath
        )
        XCTAssertFalse(resp.response.ok)
        XCTAssertEqual(resp.response.error?.code, .peerRejected)
        XCTAssertFalse(handlerCalled.get())
    }

    func testSCMRightsFDTransferRoundtrip() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer {
            close(fds[0])
            close(fds[1])
        }

        let payload = Data("janus-scm-rights-binary-payload-12345".utf8)
        let sendFD = try SocketFDTransfer.createAnonymousFD(with: payload)
        defer { close(sendFD) }

        try SocketFDTransfer.sendFD(sendFD, over: fds[0], tag: 42)
        let received = try SocketFDTransfer.receiveFD(over: fds[1])
        XCTAssertEqual(received.tag, 42)
        let readBack = try SocketFDTransfer.readAllAndClose(fd: received.fd)
        XCTAssertEqual(readBack, payload)
    }

    func testClientMissingSocketAndDeadline() throws {
        let dir = try makeShortSocketDir(permissions: 0o700)
        defer { try? FileManager.default.removeItem(at: dir) }

        let missing = dir.appendingPathComponent("missing.sock").path
        XCTAssertThrowsError(try UnixSocketClient.send(
            request: JanusRequest(operation: JanusOperation.health),
            socketPath: missing
        )) { err in
            XCTAssertEqual((err as? JanusError)?.code, .hostUnavailable)
        }

        // Server accepts worker request but delays reply past client deadline
        let sockPath = dir.appendingPathComponent("slow.sock").path
        let auth = MockPeerAuthenticator(result: .success(PeerIdentity(
            uid: getuid(),
            pid: getpid(),
            pidVersion: 1,
            bundleIdentifier: "com.example.cli",
            teamIdentifier: nil,
            requirementMatched: true
        )))
        let release = DispatchSemaphore(value: 0)
        let server = UnixSocketServer(
            socketPath: sockPath,
            authenticator: auth,
            controlHandler: { _, _, _ in },
            workerHandler: { req, _, reply in
                DispatchQueue.global().async {
                    _ = release.wait(timeout: .now() + .seconds(2))
                    reply(ServerReply(response: .failure(
                        requestId: req.requestId,
                        operation: req.operation,
                        error: JanusError(code: .deadlineExceeded)
                    )))
                }
            }
        )
        try server.start()
        defer {
            release.signal()
            server.stop()
        }

        XCTAssertThrowsError(try UnixSocketClient.send(
            request: JanusRequest(operation: JanusOperation.testWindowTitle, deadlineMs: 120),
            socketPath: sockPath,
            timeoutMs: 120
        )) { err in
            XCTAssertEqual((err as? JanusError)?.code, .deadlineExceeded)
        }
    }

    func testDeveloperIDRequirementPinsOIDsTeamAndAllowedBundles() throws {
        let bundles: Set<String> = [
            "com.lixiaolai.janus.cli",
            "com.lixiaolai.janus.mcp",
        ]
        let reqString = try SelfTeamRequirementBuilder.buildRequirementString(
            teamID: "TESTTEAM01",
            bundleIDs: bundles
        )
        XCTAssertTrue(reqString.contains("anchor apple generic"))
        XCTAssertTrue(reqString.contains("certificate 1[field.1.2.840.113635.100.6.2.6]"))
        XCTAssertTrue(reqString.contains("certificate leaf[field.1.2.840.113635.100.6.1.13]"))
        XCTAssertTrue(reqString.contains("certificate leaf[subject.OU] = \"TESTTEAM01\""))
        XCTAssertTrue(reqString.contains("identifier \"com.lixiaolai.janus.cli\""))
        XCTAssertTrue(reqString.contains("identifier \"com.lixiaolai.janus.mcp\""))

        // Verify the generated string compiles cleanly with Security.framework.
        XCTAssertNoThrow(try SelfTeamRequirementBuilder.buildRequirement(
            teamID: "TESTTEAM01",
            bundleIDs: bundles
        ))

        // Non-nil empty allowlist must fail closed.
        XCTAssertThrowsError(try SelfTeamRequirementBuilder.buildRequirementString(
            teamID: "TESTTEAM01",
            bundleIDs: []
        )) { err in
            XCTAssertEqual((err as? JanusError)?.code, .peerRejected)
            XCTAssertEqual((err as? JanusError)?.detailCode, "empty_bundle_allowlist")
        }
    }

    func testAcceptRetryActionClassifiesTransientAndFatalErrors() {
        XCTAssertEqual(UnixSocketServer.acceptRetryAction(for: EINTR), .retryImmediately)
        XCTAssertEqual(UnixSocketServer.acceptRetryAction(for: EAGAIN), .retryImmediately)
        XCTAssertEqual(UnixSocketServer.acceptRetryAction(for: EWOULDBLOCK), .retryImmediately)
        XCTAssertEqual(UnixSocketServer.acceptRetryAction(for: ECONNABORTED), .retryImmediately)

        XCTAssertEqual(UnixSocketServer.acceptRetryAction(for: EMFILE), .backoffThenRetry)
        XCTAssertEqual(UnixSocketServer.acceptRetryAction(for: ENFILE), .backoffThenRetry)
        XCTAssertEqual(UnixSocketServer.acceptRetryAction(for: ENOBUFS), .backoffThenRetry)
        XCTAssertEqual(UnixSocketServer.acceptRetryAction(for: ENOMEM), .backoffThenRetry)

        XCTAssertEqual(UnixSocketServer.acceptRetryAction(for: EBADF), .stop)
        XCTAssertEqual(UnixSocketServer.acceptRetryAction(for: EINVAL), .stop)
        XCTAssertEqual(UnixSocketServer.acceptRetryAction(for: ENOTSOCK), .stop)
    }

    func testSingletonFlockPreventsSecondInstanceWithoutDisruptingFirst() throws {
        let dir = try makeShortSocketDir(permissions: 0o700)
        defer { try? FileManager.default.removeItem(at: dir) }
        let socketPath = dir.appendingPathComponent("lock.sock").path
        let auth = MockPeerAuthenticator(result: .success(PeerIdentity(
            uid: getuid(),
            pid: getpid(),
            pidVersion: 1,
            bundleIdentifier: "com.example.cli",
            teamIdentifier: nil,
            requirementMatched: true
        )))

        let server1 = UnixSocketServer(
            socketPath: socketPath,
            authenticator: auth,
            controlHandler: { req, _, reply in
                reply(ServerReply(response: .success(
                    requestId: req.requestId,
                    operation: req.operation,
                    policyVersion: "v3",
                    durationMs: 1,
                    payload: .health(HealthReport(
                        status: "ok",
                        hostVersion: "0.2.1",
                        policyVersion: "v3",
                        uptimeMs: 1,
                        openBreakers: [],
                        targetIds: []
                    ))
                )))
            },
            workerHandler: { _, _, _ in }
        )
        try server1.start()

        let server2 = UnixSocketServer(
            socketPath: socketPath,
            authenticator: auth,
            controlHandler: { _, _, _ in },
            workerHandler: { _, _, _ in }
        )
        XCTAssertThrowsError(try server2.start()) { err in
            XCTAssertEqual(err as? UnixSocketServerError, .hostAlreadyRunning)
        }

        // First server's socket must remain live and intact.
        let resp = try UnixSocketClient.send(
            request: JanusRequest(requestId: "still-alive", operation: JanusOperation.health),
            socketPath: socketPath
        )
        XCTAssertTrue(resp.response.ok)

        // After server1 stops, socket is removed and lockfile stays in place (avoiding unlink/flock races),
        // yet server2 can acquire the lock and start cleanly.
        server1.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath))
        try server2.start()
        server2.stop()
    }

    private func makeShortSocketDir(permissions: mode_t) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("jt-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: permissions]
        )
        chmod(url.path, permissions)
        XCTAssertLessThan(url.appendingPathComponent("slow.sock").path.utf8.count, JanusSocketPath.maxSunPathBytes)
        return url
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    func get() -> Bool { lock.withLock { value } }
}
