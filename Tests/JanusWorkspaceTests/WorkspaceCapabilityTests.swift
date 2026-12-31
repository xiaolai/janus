import CryptoKit
import Darwin
import Foundation
import JanusCapabilityWorkspace
import JanusHostCore
import JanusPolicy
import JanusProtocol
import XCTest

final class WorkspaceCapabilityTests: XCTestCase {
    func testAtomicWriteAndReadRoundtrip() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let subDir = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let target = AllowlistTarget(
            id: "ws-1",
            bundleIdentifier: "com.example.Workspace",
            allowedOperations: [JanusOperation.workspaceRead, JanusOperation.workspaceWrite],
            workspaceRoots: [root.path]
        )

        let content = Data("hello workspace atomic write!\n".utf8)
        let expectedSHA = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()

        let writer = WorkspaceWriteCapabilityProvider()
        let writeReq = JanusRequest(
            operation: JanusOperation.workspaceWrite,
            params: [
                "target": target.id,
                "path": "sub/note.txt",
                "contentBase64": content.base64EncodedString(),
            ]
        )
        let writeRes = try writer.execute(request: writeReq, target: target, deadline: .now() + .seconds(2))
        if case .workspaceWrite(let wr) = writeRes.payload {
            XCTAssertEqual(wr.bytes, content.count)
            XCTAssertEqual(wr.sha256, expectedSHA)
            XCTAssertEqual(wr.relativePath, "sub/note.txt")
        } else {
            XCTFail("Expected workspaceWrite payload")
        }

        // Verify 0600 permissions and no leftover temp files
        let writtenPath = subDir.appendingPathComponent("note.txt").path
        var st = stat()
        XCTAssertEqual(lstat(writtenPath, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        let contents = try FileManager.default.contentsOfDirectory(atPath: subDir.path)
        XCTAssertEqual(contents, ["note.txt"])

        let reader = WorkspaceReadCapabilityProvider()
        let readReq = JanusRequest(
            operation: JanusOperation.workspaceRead,
            params: ["target": target.id, "path": "sub/note.txt"]
        )
        let readRes = try reader.execute(request: readReq, target: target, deadline: .now() + .seconds(2))
        if case .workspaceRead(let rr) = readRes.payload {
            XCTAssertEqual(rr.bytes, content.count)
            XCTAssertEqual(rr.sha256, expectedSHA)
            XCTAssertEqual(Data(base64Encoded: rr.contentBase64), content)
        } else {
            XCTFail("Expected workspaceRead payload")
        }
    }

    func testSymlinkEscapesRefused() throws {
        let root = try makeTempDir()
        let outside = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        let secretFile = outside.appendingPathComponent("secret.txt")
        try Data("TOP_SECRET".utf8).write(to: secretFile)

        // Leaf symlink pointing outside
        let leafLink = root.appendingPathComponent("escape.txt")
        try FileManager.default.createSymbolicLink(atPath: leafLink.path, withDestinationPath: secretFile.path)

        // Intermediate directory symlink pointing outside
        let dirLink = root.appendingPathComponent("escape-dir")
        try FileManager.default.createSymbolicLink(atPath: dirLink.path, withDestinationPath: outside.path)

        // Root symlink pointing to /etc
        let etcLink = root.appendingPathComponent("etc-link")
        try FileManager.default.createSymbolicLink(atPath: etcLink.path, withDestinationPath: "/etc")

        let target = AllowlistTarget(
            id: "ws-sym",
            bundleIdentifier: "com.example.Workspace",
            allowedOperations: [JanusOperation.workspaceRead, JanusOperation.workspaceWrite],
            workspaceRoots: [root.path, etcLink.path]
        )

        let reader = WorkspaceReadCapabilityProvider()
        let writer = WorkspaceWriteCapabilityProvider()
        let payloadB64 = Data("pwn".utf8).base64EncodedString()

        // Leaf symlink refused on read & write
        XCTAssertThrowsError(try reader.execute(
            request: JanusRequest(operation: JanusOperation.workspaceRead, params: ["target": target.id, "path": "escape.txt"]),
            target: target,
            deadline: .now() + .seconds(2)
        )) { err in
            XCTAssertEqual((err as? CapabilityError)?.error.code, .policyDenied)
            XCTAssertEqual((err as? CapabilityError)?.error.detailCode, "symlink_forbidden")
        }

        XCTAssertThrowsError(try writer.execute(
            request: JanusRequest(operation: JanusOperation.workspaceWrite, params: ["target": target.id, "path": "escape.txt", "contentBase64": payloadB64]),
            target: target,
            deadline: .now() + .seconds(2)
        )) { err in
            XCTAssertEqual((err as? CapabilityError)?.error.code, .policyDenied)
            XCTAssertEqual((err as? CapabilityError)?.error.detailCode, "symlink_forbidden")
        }

        // Intermediate symlink dir refused on read & write
        XCTAssertThrowsError(try reader.execute(
            request: JanusRequest(operation: JanusOperation.workspaceRead, params: ["target": target.id, "path": "escape-dir/secret.txt"]),
            target: target,
            deadline: .now() + .seconds(2)
        )) { err in
            XCTAssertEqual((err as? CapabilityError)?.error.code, .policyDenied)
            XCTAssertEqual((err as? CapabilityError)?.error.detailCode, "symlink_forbidden")
        }

        XCTAssertThrowsError(try writer.execute(
            request: JanusRequest(operation: JanusOperation.workspaceWrite, params: ["target": target.id, "path": "escape-dir/new.txt", "contentBase64": payloadB64]),
            target: target,
            deadline: .now() + .seconds(2)
        )) { err in
            XCTAssertEqual((err as? CapabilityError)?.error.code, .policyDenied)
            XCTAssertEqual((err as? CapabilityError)?.error.detailCode, "symlink_forbidden")
        }

        // Symlinked root resolving to /etc refused after realpath
        XCTAssertThrowsError(try reader.execute(
            request: JanusRequest(operation: JanusOperation.workspaceRead, params: ["target": target.id, "root": etcLink.path, "path": "hosts"]),
            target: target,
            deadline: .now() + .seconds(2)
        )) { err in
            XCTAssertEqual((err as? CapabilityError)?.error.code, .policyDenied)
            XCTAssertEqual((err as? CapabilityError)?.error.detailCode, "workspace_root_denied")
        }

        // Ensure outside secret was never modified
        XCTAssertEqual(try String(contentsOf: secretFile, encoding: .utf8), "TOP_SECRET")
    }

    func testTraversalNULDEniedRootsAndByteCaps() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let target = AllowlistTarget(
            id: "ws-cap",
            bundleIdentifier: "com.example.Workspace",
            allowedOperations: [JanusOperation.workspaceRead, JanusOperation.workspaceWrite],
            workspaceRoots: [root.path]
        )

        let reader = WorkspaceReadCapabilityProvider()
        let writer = WorkspaceWriteCapabilityProvider()

        for badPath in ["../outside", "sub/../../outside", "/etc/hosts", "bad\0name", "a/.ssh/id_rsa"] {
            XCTAssertThrowsError(try reader.execute(
                request: JanusRequest(operation: JanusOperation.workspaceRead, params: ["target": target.id, "path": badPath]),
                target: target,
                deadline: .now() + .seconds(2)
            ), "Expected rejection for \(badPath)")
        }

        // Denied system root rejected even before opening
        let badRootTarget = AllowlistTarget(
            id: "ws-sys",
            bundleIdentifier: "com.example.Workspace",
            allowedOperations: [JanusOperation.workspaceRead],
            workspaceRoots: ["/etc"]
        )
        XCTAssertThrowsError(try reader.execute(
            request: JanusRequest(operation: JanusOperation.workspaceRead, params: ["target": badRootTarget.id, "path": "hosts"]),
            target: badRootTarget,
            deadline: .now() + .seconds(2)
        )) { err in
            XCTAssertEqual((err as? CapabilityError)?.error.code, .policyDenied)
        }

        // Oversized write cap refused
        let oversized = Data(repeating: 0x41, count: WorkspaceConstants.maxWriteBytes + 1)
        XCTAssertThrowsError(try writer.execute(
            request: JanusRequest(
                operation: JanusOperation.workspaceWrite,
                params: ["target": target.id, "path": "big.bin", "contentBase64": oversized.base64EncodedString()]
            ),
            target: target,
            deadline: .now() + .seconds(2)
        )) { err in
            XCTAssertEqual((err as? CapabilityError)?.error.code, .invalidRequest)
            XCTAssertEqual((err as? CapabilityError)?.error.detailCode, "payload_too_large")
        }

        // Oversized read cap refused
        let bigFile = root.appendingPathComponent("big.bin")
        try oversized.write(to: bigFile)
        XCTAssertThrowsError(try reader.execute(
            request: JanusRequest(operation: JanusOperation.workspaceRead, params: ["target": target.id, "path": "big.bin"]),
            target: target,
            deadline: .now() + .seconds(2)
        )) { err in
            XCTAssertEqual((err as? CapabilityError)?.error.code, .invalidRequest)
            XCTAssertEqual((err as? CapabilityError)?.error.detailCode, "file_too_large")
        }

        // Non-regular file (FIFO & directory) refused
        let subDir = root.appendingPathComponent("dir")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        XCTAssertThrowsError(try reader.execute(
            request: JanusRequest(operation: JanusOperation.workspaceRead, params: ["target": target.id, "path": "dir"]),
            target: target,
            deadline: .now() + .seconds(2)
        )) { err in
            XCTAssertEqual((err as? CapabilityError)?.error.code, .invalidRequest)
            XCTAssertEqual((err as? CapabilityError)?.error.detailCode, "not_regular_file")
        }

        let fifoPath = root.appendingPathComponent("pipe.fifo").path
        XCTAssertEqual(mkfifo(fifoPath, 0o600), 0)
        XCTAssertThrowsError(try reader.execute(
            request: JanusRequest(operation: JanusOperation.workspaceRead, params: ["target": target.id, "path": "pipe.fifo"]),
            target: target,
            deadline: .now() + .seconds(2)
        )) { err in
            XCTAssertEqual((err as? CapabilityError)?.error.code, .invalidRequest)
            XCTAssertEqual((err as? CapabilityError)?.error.detailCode, "not_regular_file")
        }
    }

    func testCaseInsensitiveAPFSDenylist() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let target = AllowlistTarget(
            id: "ws-case",
            bundleIdentifier: "com.example.Workspace",
            allowedOperations: [JanusOperation.workspaceRead],
            workspaceRoots: [root.path]
        )
        let reader = WorkspaceReadCapabilityProvider()

        for sensitive in [".SSH/id_ed25519", ".GnuPG/secring.gpg", ".AWS/credentials", "library/keychains/login.keychain-db", "a/COM.APPLE.TCC/TCC.db"] {
            XCTAssertThrowsError(try reader.execute(
                request: JanusRequest(operation: JanusOperation.workspaceRead, params: ["target": target.id, "path": sensitive]),
                target: target,
                deadline: .now() + .seconds(2)
            ), "Expected POLICY_DENIED for \(sensitive)") { err in
                XCTAssertEqual((err as? CapabilityError)?.error.code, .policyDenied)
                XCTAssertEqual((err as? CapabilityError)?.error.detailCode, "sensitive_path_forbidden")
            }
        }

        for upperRoot in ["/private", "/var/db", "/private/var/root", "//System/Library", "/SYSTEM/Library", "/LIBRARY/Preferences", "/ETC/hosts", "/VAR", "/PRIVATE/VAR", "/tmp/.SSH", "/tmp/library/keychains"] {
            XCTAssertFalse(AllowlistLoader.isAllowedWorkspaceRoot(upperRoot), "Expected denied root: \(upperRoot)")
            let cfg = AllowlistConfig(
                policyVersion: "v2",
                targets: [AllowlistTarget(
                    id: "ws-upper",
                    bundleIdentifier: "com.example.Workspace",
                    allowedOperations: [JanusOperation.workspaceRead],
                    workspaceRoots: [upperRoot]
                )]
            )
            XCTAssertThrowsError(try AllowlistLoader.validate(cfg)) { err in
                XCTAssertEqual(err as? AllowlistLoadError, .invalidField(name: "target.workspaceRoots", value: "denied_root"))
            }
        }
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("jw-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(url.path, 0o700)
        return url
    }
}
