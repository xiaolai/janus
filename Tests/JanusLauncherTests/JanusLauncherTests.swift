import Darwin
import Foundation
import JanusLauncherCore
import JanusProtocol
import XCTest

final class JanusLauncherTests: XCTestCase {
    func testAllowlistPermissionsAndSymlinkRefused() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let trueSHA = try LauncherEngine.sha256HexOfFile(at: "/usr/bin/true")
        let allowlist = LauncherAllowlist(entries: [
            LauncherAllowlistEntry(id: "true-bin", executablePath: "/usr/bin/true", expectedSHA256: trueSHA),
        ])
        let data = try JSONEncoder().encode(allowlist)

        let okFile = dir.appendingPathComponent("ok.json")
        try data.write(to: okFile)
        XCTAssertEqual(chmod(okFile.path, 0o600), 0)
        XCTAssertNoThrow(try LauncherAllowlistLoader.load(from: okFile.path))

        let badPerm = dir.appendingPathComponent("bad.json")
        try data.write(to: badPerm)
        XCTAssertEqual(chmod(badPerm.path, 0o644), 0)
        XCTAssertThrowsError(try LauncherAllowlistLoader.load(from: badPerm.path)) { err in
            XCTAssertEqual(err as? LauncherAllowlistLoadError, .invalidPermissions(mode: 0o644))
        }

        let link = dir.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: okFile.path)
        XCTAssertThrowsError(try LauncherAllowlistLoader.load(from: link.path)) { err in
            XCTAssertEqual(err as? LauncherAllowlistLoadError, .symlinkForbidden)
        }

        // Bad SHA / traversal / bad env key rejected
        let badEntries = LauncherAllowlist(entries: [
            LauncherAllowlistEntry(id: "bad-sha", executablePath: "/usr/bin/true", expectedSHA256: "ZZZZ"),
        ])
        XCTAssertThrowsError(try LauncherAllowlistLoader.validate(badEntries))

        let badEnv = LauncherAllowlist(entries: [
            LauncherAllowlistEntry(id: "bad-env", executablePath: "/usr/bin/true", expectedSHA256: trueSHA, allowedEnvKeys: ["1BAD"]),
        ])
        XCTAssertThrowsError(try LauncherAllowlistLoader.validate(badEnv))

        let dyldEnv = LauncherAllowlist(entries: [
            LauncherAllowlistEntry(id: "dyld-env", executablePath: "/usr/bin/true", expectedSHA256: trueSHA, allowedEnvKeys: ["DYLD_INSERT_LIBRARIES"]),
        ])
        XCTAssertThrowsError(try LauncherAllowlistLoader.validate(dyldEnv))

        let dyldLowerEnv = LauncherAllowlist(entries: [
            LauncherAllowlistEntry(id: "dyld-lower", executablePath: "/usr/bin/true", expectedSHA256: trueSHA, allowedEnvKeys: ["dyld_library_path"]),
        ])
        XCTAssertThrowsError(try LauncherAllowlistLoader.validate(dyldLowerEnv))

        let doubleSlashExec = LauncherAllowlist(entries: [
            LauncherAllowlistEntry(id: "double-slash", executablePath: "//usr/bin/true", expectedSHA256: trueSHA),
        ])
        XCTAssertThrowsError(try LauncherAllowlistLoader.validate(doubleSlashExec))

        let dotExec = LauncherAllowlist(entries: [
            LauncherAllowlistEntry(id: "dot-seg", executablePath: "/usr/./bin/true", expectedSHA256: trueSHA),
        ])
        XCTAssertThrowsError(try LauncherAllowlistLoader.validate(dotExec))
    }

    func testSHAMismatchAndLaunchdModeParentCheck() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let allowlistFile = dir.appendingPathComponent("launcher.json")
        let wrongSHA = String(repeating: "0", count: 64)
        let cfg = LauncherAllowlist(entries: [
            LauncherAllowlistEntry(id: "true-bin", executablePath: "/usr/bin/true", expectedSHA256: wrongSHA),
        ])
        try JSONEncoder().encode(cfg).write(to: allowlistFile)
        XCTAssertEqual(chmod(allowlistFile.path, 0o600), 0)

        let engine = LauncherEngine(ppidProvider: { 4242 })
        let mismatch = engine.run(allowlistPath: allowlistFile.path, entryID: "true-bin")
        XCTAssertFalse(mismatch.ok)
        XCTAssertEqual(mismatch.errorCode, LauncherErrorCode.policyDenied.rawValue)
        XCTAssertEqual(mismatch.detailCode, "binary_sha_mismatch")
        XCTAssertEqual(mismatch.version, JanusVersion.current)

        let badParent = engine.run(allowlistPath: allowlistFile.path, entryID: "true-bin", launchdMode: true)
        XCTAssertFalse(badParent.ok)
        XCTAssertEqual(badParent.errorCode, LauncherErrorCode.invalidParentAttribution.rawValue)
        XCTAssertEqual(badParent.detailCode, "parent_not_launchd")
    }

    func testRealSpawnTrueAndSleepTimeoutReaper() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let trueSHA = try LauncherEngine.sha256HexOfFile(at: "/usr/bin/true")
        let sleepSHA = try LauncherEngine.sha256HexOfFile(at: "/bin/sleep")

        let cfg = LauncherAllowlist(entries: [
            LauncherAllowlistEntry(id: "true-bin", executablePath: "/usr/bin/true", expectedSHA256: trueSHA),
            LauncherAllowlistEntry(
                id: "sleep-bin",
                executablePath: "/bin/sleep",
                expectedSHA256: sleepSHA,
                allowedArgPrefixes: ["5"]
            ),
        ])
        let allowlistFile = dir.appendingPathComponent("real.json")
        try JSONEncoder().encode(cfg).write(to: allowlistFile)
        XCTAssertEqual(chmod(allowlistFile.path, 0o600), 0)

        let engine = LauncherEngine(ppidProvider: { 1 })

        let okRes = engine.run(allowlistPath: allowlistFile.path, entryID: "true-bin", launchdMode: true)
        XCTAssertTrue(okRes.ok)
        XCTAssertEqual(okRes.exitCode, 0)
        XCTAssertFalse(okRes.timedOut)
        XCTAssertEqual(okRes.binarySHA256, trueSHA)
        XCTAssertEqual(okRes.version, JanusVersion.current)

        // Disallowed argument rejected before spawn
        let badArg = engine.run(allowlistPath: allowlistFile.path, entryID: "sleep-bin", args: ["99"])
        XCTAssertFalse(badArg.ok)
        XCTAssertEqual(badArg.errorCode, LauncherErrorCode.policyDenied.rawValue)
        XCTAssertEqual(badArg.detailCode, "arg_prefix_denied")

        // Real /bin/sleep 5 killed cleanly on timeout
        let t0 = DispatchTime.now().uptimeNanoseconds
        let timeoutRes = engine.run(
            allowlistPath: allowlistFile.path,
            entryID: "sleep-bin",
            args: ["5"],
            timeoutMs: 150,
            graceMs: 100
        )
        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000)
        XCTAssertFalse(timeoutRes.ok)
        XCTAssertTrue(timeoutRes.timedOut)
        XCTAssertEqual(timeoutRes.detailCode, "process_timed_out")
        XCTAssertLessThan(elapsedMs, 2_500, "sleep 5 should have been reaped well before 5s")
    }

    func testGroupWritableExecutableAndParentDirRefused() throws {
        let dir = try makeTempDir()
        defer {
            chmod(dir.path, 0o700)
            try? FileManager.default.removeItem(at: dir)
        }

        let binDir = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(
            at: binDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(binDir.path, 0o700)

        let binURL = binDir.appendingPathComponent("true-copy")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: binURL)
        XCTAssertEqual(chmod(binURL.path, 0o755), 0)
        let copySHA = try LauncherEngine.sha256HexOfFile(at: binURL.path)

        let cfg = LauncherAllowlist(entries: [
            LauncherAllowlistEntry(id: "copy-bin", executablePath: binURL.path, expectedSHA256: copySHA),
        ])
        let allowlistFile = dir.appendingPathComponent("perm.json")
        try JSONEncoder().encode(cfg).write(to: allowlistFile)
        XCTAssertEqual(chmod(allowlistFile.path, 0o600), 0)

        let engine = LauncherEngine()

        // 1. Group-writable executable refused fail-closed
        XCTAssertEqual(chmod(binURL.path, 0o775), 0)
        let badBin = engine.run(allowlistPath: allowlistFile.path, entryID: "copy-bin")
        XCTAssertFalse(badBin.ok)
        XCTAssertEqual(badBin.errorCode, LauncherErrorCode.policyDenied.rawValue)
        XCTAssertEqual(badBin.detailCode, "unsafe_executable_permissions")

        // 2. Safe executable inside group-writable parent directory refused fail-closed
        XCTAssertEqual(chmod(binURL.path, 0o755), 0)
        XCTAssertEqual(chmod(binDir.path, 0o775), 0)
        let badParent = engine.run(allowlistPath: allowlistFile.path, entryID: "copy-bin")
        XCTAssertFalse(badParent.ok)
        XCTAssertEqual(badParent.errorCode, LauncherErrorCode.policyDenied.rawValue)
        XCTAssertEqual(badParent.detailCode, "unsafe_parent_directory")

        // 3. Restoring 0700 parent + 0755 executable succeeds cleanly
        XCTAssertEqual(chmod(binDir.path, 0o700), 0)
        let okRes = engine.run(allowlistPath: allowlistFile.path, entryID: "copy-bin")
        XCTAssertTrue(okRes.ok)
        XCTAssertEqual(okRes.exitCode, 0)

        // 4. Grandparent (ancestor) group-writable directory refused fail-closed!
        let parentWrapper = dir.appendingPathComponent("wrap")
        let nestedBinDir = parentWrapper.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: nestedBinDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(parentWrapper.path, 0o700)
        chmod(nestedBinDir.path, 0o700)
        let nestedBin = nestedBinDir.appendingPathComponent("true-copy")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: nestedBin)
        XCTAssertEqual(chmod(nestedBin.path, 0o755), 0)
        let nestedCfg = LauncherAllowlist(entries: [
            LauncherAllowlistEntry(id: "nested-bin", executablePath: nestedBin.path, expectedSHA256: copySHA),
        ])
        let nestedAllow = dir.appendingPathComponent("nested.json")
        try JSONEncoder().encode(nestedCfg).write(to: nestedAllow)
        XCTAssertEqual(chmod(nestedAllow.path, 0o600), 0)

        // Safe nested ancestors succeed, writable grandparent fails closed.
        XCTAssertTrue(engine.checkAllowlist(at: nestedAllow.path).ok)
        XCTAssertEqual(chmod(parentWrapper.path, 0o775), 0)
        let badAncestor = engine.run(allowlistPath: nestedAllow.path, entryID: "nested-bin")
        XCTAssertFalse(badAncestor.ok)
        XCTAssertEqual(badAncestor.detailCode, "unsafe_parent_directory")
        XCTAssertFalse(engine.checkAllowlist(at: nestedAllow.path).ok)
        XCTAssertEqual(chmod(parentWrapper.path, 0o700), 0)
    }

    func testCheckListAndLongRunningTimeoutZeroGating() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let trueSHA = try LauncherEngine.sha256HexOfFile(at: "/usr/bin/true")
        let cfg = LauncherAllowlist(entries: [
            LauncherAllowlistEntry(id: "true-ok", executablePath: "/usr/bin/true", expectedSHA256: trueSHA),
            LauncherAllowlistEntry(id: "true-bad", executablePath: "/usr/bin/true", expectedSHA256: String(repeating: "0", count: 64)),
        ])
        let allowlistFile = dir.appendingPathComponent("check.json")
        try JSONEncoder().encode(cfg).write(to: allowlistFile)
        XCTAssertEqual(chmod(allowlistFile.path, 0o600), 0)

        let engine = LauncherEngine(ppidProvider: { 1 })

        let listRes = engine.listAllowlist(at: allowlistFile.path)
        XCTAssertTrue(listRes.ok)
        XCTAssertEqual(listRes.entries.map(\.id), ["true-bad", "true-ok"])

        let checkRes = engine.checkAllowlist(at: allowlistFile.path)
        XCTAssertFalse(checkRes.ok)
        XCTAssertEqual(checkRes.errorCode, LauncherErrorCode.policyDenied.rawValue)
        XCTAssertEqual(checkRes.entries.first { $0.id == "true-ok" }?.ok, true)
        XCTAssertEqual(checkRes.entries.first { $0.id == "true-bad" }?.detailCode, "binary_sha_mismatch")

        // timeoutMs == 0 rejected without launchdMode, accepted WITH launchdMode.
        let nonLaunchd = engine.run(allowlistPath: allowlistFile.path, entryID: "true-ok", timeoutMs: 0, launchdMode: false)
        XCTAssertFalse(nonLaunchd.ok)
        XCTAssertEqual(nonLaunchd.errorCode, LauncherErrorCode.invalidRequest.rawValue)
        XCTAssertEqual(nonLaunchd.detailCode, "invalid_timeout_ms")

        let launchdLong = engine.run(allowlistPath: allowlistFile.path, entryID: "true-ok", timeoutMs: 0, launchdMode: true)
        XCTAssertTrue(launchdLong.ok)
        XCTAssertEqual(launchdLong.exitCode, 0)
        XCTAssertFalse(launchdLong.timedOut)
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("jl-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(url.path, 0o700)
        return url
    }
}
