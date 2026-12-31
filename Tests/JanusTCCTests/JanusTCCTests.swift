import Foundation
import JanusCapabilityTCC
import JanusHostCore
import JanusPolicy
import JanusProtocol
import Security
import SQLite3
import XCTest

final class JanusTCCTests: XCTestCase {
    func testTCCDatabaseReaderClassifiesAndIsStrictlyReadOnly() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = dir.appendingPathComponent("TCC.db").path
        let existingTool = dir.appendingPathComponent("existing-tool")
        try Data("stub".utf8).write(to: existingTool)

        let adhocBlob = try makeRequirementBlob("cdhash H\"0102030405060708090a0b0c0d0e0f1011121314\"")
        let signedBlob = try makeRequirementBlob("identifier \"com.example.Signed\" and anchor apple generic")

        try createFixtureDB(at: dbPath, rows: [
            FixtureRow(
                service: "kTCCServiceAccessibility",
                client: "com.example.MissingApp",
                clientType: 0,
                authValue: 2,
                authReason: 2,
                csreq: nil,
                lastModified: 1_700_000_001
            ),
            FixtureRow(
                service: "kTCCServiceSystemPolicyAllFiles",
                client: dir.appendingPathComponent("deleted-tool").path,
                clientType: 1,
                authValue: 2,
                authReason: 2,
                csreq: nil,
                lastModified: 1_700_000_002
            ),
            FixtureRow(
                service: "kTCCServiceScreenCapture",
                client: "com.example.AdhocApp",
                clientType: 0,
                authValue: 2,
                authReason: 2,
                csreq: adhocBlob,
                lastModified: 1_700_000_003
            ),
            FixtureRow(
                service: "kTCCServiceAccessibility",
                client: "com.example.DriftApp",
                clientType: 0,
                authValue: 2,
                authReason: 2,
                csreq: signedBlob,
                lastModified: 1_700_000_004
            ),
            FixtureRow(
                service: "kTCCServiceListenEvent",
                client: existingTool.path,
                clientType: 1,
                authValue: 2,
                authReason: 2,
                csreq: nil,
                lastModified: 1_700_000_005
            ),
        ])

        // Verify handle opened by TCCDatabaseReader rejects writes with SQLITE_READONLY.
        let (handle, openRC) = TCCDatabaseReader.openReadOnlyHandle(at: dbPath)
        XCTAssertEqual(openRC, SQLITE_OK)
        guard let db = handle else {
            return XCTFail("Expected read-only SQLite handle")
        }
        defer { sqlite3_close(db) }
        let writeRC = sqlite3_exec(db, "DELETE FROM access;", nil, nil, nil)
        XCTAssertEqual(writeRC, SQLITE_READONLY)

        let reader = TCCDatabaseReader(
            sources: [TCCDatabaseSource(scope: "user", path: dbPath)],
            bundleLocator: { bundleID in
                switch bundleID {
                case "com.example.AdhocApp": return "/Applications/AdhocApp.app"
                case "com.example.DriftApp": return "/Applications/DriftApp.app"
                default: return nil
                }
            },
            pathExists: { FileManager.default.fileExists(atPath: $0) },
            requirementValidator: { path, _ in
                if path.contains("DriftApp") {
                    return .invalid(reason: "requirement_mismatch")
                }
                return .valid
            }
        )

        let all = reader.inspect(fdaGranted: true, orphansOnly: false)
        XCTAssertTrue(all.readOnly)
        XCTAssertTrue(all.fdaGranted)
        XCTAssertEqual(all.databasesRead, ["user"])
        XCTAssertEqual(all.totalEntries, 5)
        XCTAssertEqual(all.entries.count, 5)
        XCTAssertEqual(all.counts["orphan"], 2)
        XCTAssertEqual(all.counts["adhoc_ephemeral"], 1)
        XCTAssertEqual(all.counts["signature_drift"], 1)
        XCTAssertEqual(all.counts["active"], 1)

        let byClient = Dictionary(uniqueKeysWithValues: all.entries.map { ($0.client, $0) })
        XCTAssertEqual(byClient["com.example.MissingApp"]?.classification, "orphan")
        XCTAssertEqual(byClient["com.example.MissingApp"]?.resetSupported, true)
        XCTAssertEqual(byClient[dir.appendingPathComponent("deleted-tool").path]?.classification, "orphan")
        XCTAssertEqual(byClient[dir.appendingPathComponent("deleted-tool").path]?.resetSupported, false)
        XCTAssertEqual(byClient["com.example.AdhocApp"]?.classification, "adhoc_ephemeral")
        XCTAssertEqual(byClient["com.example.DriftApp"]?.classification, "signature_drift")
        XCTAssertEqual(byClient[existingTool.path]?.classification, "active")

        let orphans = reader.inspect(fdaGranted: true, orphansOnly: true)
        XCTAssertEqual(orphans.totalEntries, 5)
        XCTAssertEqual(orphans.entries.count, 4)
        XCTAssertFalse(orphans.entries.contains { $0.classification == "active" })
    }

    func testFullDiskAccessProbeBehavior() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let readable = dir.appendingPathComponent("TCC.db")
        try Data("x".utf8).write(to: readable)
        let probeOK = FullDiskAccessProbe(probePaths: [readable.path])
        XCTAssertTrue(probeOK.isGranted())
        XCTAssertEqual(probeOK.preflight().state, .granted)

        let missing = dir.appendingPathComponent("nope.db")
        let probeMissing = FullDiskAccessProbe(probePaths: [missing.path])
        XCTAssertFalse(probeMissing.isGranted())
        XCTAssertEqual(probeMissing.preflight().state, .unknown)

        let injectedDenied = FullDiskAccessProbe(checker: {
            CapabilityPreflight(state: .required, service: "FullDiskAccess", detailCode: "fda_required")
        })
        XCTAssertFalse(injectedDenied.isGranted())
        XCTAssertEqual(injectedDenied.preflight().state, .required)
    }

    func testResetCommandBuilderAllowlistZeroShellAndManualPathOnly() throws {
        // Valid canonical kTCCService* and short name
        let plan1 = try TCCResetCommandBuilder.planReset(service: "kTCCServiceAccessibility", client: "com.example.App")
        guard case .tccutil(let info1, let bid1, let argv1) = plan1 else {
            return XCTFail("Expected tccutil plan")
        }
        XCTAssertEqual(info1.service, "kTCCServiceAccessibility")
        XCTAssertEqual(bid1, "com.example.App")
        XCTAssertEqual(argv1, ["reset", "Accessibility", "com.example.App"])

        let plan2 = try TCCResetCommandBuilder.planReset(service: "ScreenCapture", client: "org.sample.Tool")
        guard case .tccutil(_, _, let argv2) = plan2 else {
            return XCTFail("Expected tccutil plan")
        }
        XCTAssertEqual(argv2, ["reset", "ScreenCapture", "org.sample.Tool"])

        // Disallowed services ("All", unknown, injection) fail closed
        for badService in ["All", "kTCCServiceAll", "UnknownService", "Accessibility;id", ""] {
            XCTAssertThrowsError(try TCCResetCommandBuilder.planReset(service: badService, client: "com.example.App")) { err in
                XCTAssertEqual((err as? CapabilityError)?.error.code, .policyDenied)
            }
        }

        // Invalid bundle IDs fail closed
        for badBundle in ["nodot", "com.example.*", "com.example.App;rm", "com..bad", ".leading", "trailing.", "has space.app"] {
            XCTAssertThrowsError(try TCCResetCommandBuilder.planReset(service: "kTCCServiceAccessibility", client: badBundle)) { err in
                XCTAssertEqual((err as? CapabilityError)?.error.code, .invalidRequest)
            }
        }

        // Path-only client returns manualRequired with System Settings privacy pane URL (never calls runner)
        final class RunnerRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var invoked = false
            func markInvoked() { lock.withLock { invoked = true } }
            func wasInvoked() -> Bool { lock.withLock { invoked } }
        }
        let recorder = RunnerRecorder()
        let provider = TCCResetCapabilityProvider(runner: { argv, _ in
            recorder.markInvoked()
            XCTAssertEqual(argv, ["reset", "Accessibility", "com.example.App"])
            return 0
        })
        let manualRes = try provider.execute(
            request: JanusRequest(operation: JanusOperation.tccReset, params: ["service": "kTCCServiceAccessibility", "bundleId": "/usr/local/bin/tool"]),
            target: AllowlistTarget(id: "__host__", bundleIdentifier: "com.lixiaolai.janus.host", allowedOperations: []),
            deadline: .now() + .seconds(2)
        )
        XCTAssertFalse(recorder.wasInvoked())
        if case .tccReset(let res) = manualRes.payload {
            XCTAssertFalse(res.reset)
            XCTAssertEqual(res.method, "manual_required")
            XCTAssertEqual(res.settingsPaneURL, "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        } else {
            return XCTFail("Expected tccReset payload")
        }

        // Valid bundle ID invokes runner with exact 3-element argv
        let execRes = try provider.execute(
            request: JanusRequest(operation: JanusOperation.tccReset, params: ["service": "kTCCServiceAccessibility", "bundleId": "com.example.App"]),
            target: AllowlistTarget(id: "__host__", bundleIdentifier: "com.lixiaolai.janus.host", allowedOperations: []),
            deadline: .now() + .seconds(2)
        )
        XCTAssertTrue(recorder.wasInvoked())
        if case .tccReset(let res) = execRes.payload {
            XCTAssertTrue(res.reset)
            XCTAssertEqual(res.method, "tccutil")
            XCTAssertEqual(res.exitCode, 0)
        } else {
            return XCTFail("Expected tccReset payload")
        }
    }

    func testTCCResetCommandBuilderRejectsExpiredDeadlineWithoutLaunching() {
        XCTAssertThrowsError(
            try TCCResetCommandBuilder.executeTCCUtil(
                argv: ["reset", "Accessibility", "com.example.App"],
                deadline: DispatchTime(uptimeNanoseconds: 0)
            )
        ) { err in
            guard let capErr = err as? CapabilityError else {
                return XCTFail("Expected CapabilityError, got \(err)")
            }
            XCTAssertEqual(capErr.error.code, .deadlineExceeded)
            XCTAssertEqual(capErr.error.detailCode, "tccutil_timeout")
        }
    }

    func testTCCServiceAllowlistAppBundlesSettingsPaneURL() {
        let expected = "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles"
        XCTAssertEqual(TCCServiceAllowlist.lookup("kTCCServiceSystemPolicyAppBundles")?.settingsPaneURL, expected)
        XCTAssertEqual(TCCServiceAllowlist.settingsPaneURL(for: "kTCCServiceSystemPolicyAppBundles"), expected)
    }

    func testTCCDatabaseReaderSkipsDatabaseOnMidScanStepError() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = dir.appendingPathComponent("corrupt-midscan.db").path
        let bigBlob = Data(repeating: 0x41, count: 200)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        if let handle = db {
            XCTAssertEqual(sqlite3_exec(handle, "PRAGMA page_size = 512;", nil, nil, nil), SQLITE_OK)
            let schema = """
            CREATE TABLE access (
                service TEXT NOT NULL,
                client TEXT NOT NULL,
                client_type INTEGER NOT NULL,
                auth_value INTEGER NOT NULL,
                auth_reason INTEGER,
                csreq BLOB,
                last_modified INTEGER
            );
            """
            XCTAssertEqual(sqlite3_exec(handle, schema, nil, nil, nil), SQLITE_OK)
            let insertSQL = "INSERT INTO access (service, client, client_type, auth_value, auth_reason, csreq, last_modified) VALUES (?, ?, ?, ?, ?, ?, ?);"
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(handle, insertSQL, -1, &stmt, nil), SQLITE_OK)
            if let statement = stmt {
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                for idx in 0..<40 {
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                    sqlite3_bind_text(statement, 1, "kTCCServiceAccessibility", -1, transient)
                    sqlite3_bind_text(statement, 2, "com.example.App\(idx)", -1, transient)
                    sqlite3_bind_int(statement, 3, 0)
                    sqlite3_bind_int(statement, 4, 2)
                    sqlite3_bind_int(statement, 5, 2)
                    bigBlob.withUnsafeBytes { raw in
                        _ = sqlite3_bind_blob(statement, 6, raw.baseAddress, Int32(raw.count), transient)
                    }
                    sqlite3_bind_int64(statement, 7, Int64(1_700_000_000 + idx))
                    XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
                }
                sqlite3_finalize(statement)
            }
            sqlite3_close(handle)
        }

        // Corrupt the final database page while keeping page 1 (schema) intact.
        var fileData = try Data(contentsOf: URL(fileURLWithPath: dbPath))
        XCTAssertGreaterThanOrEqual(fileData.count, 512 * 3)
        let corruptRange = (fileData.count - 512)..<fileData.count
        fileData.replaceSubrange(corruptRange, with: Data(repeating: 0xFF, count: 512))
        try fileData.write(to: URL(fileURLWithPath: dbPath))

        let reader = TCCDatabaseReader(
            sources: [TCCDatabaseSource(scope: "user", path: dbPath)],
            bundleLocator: { _ in nil },
            pathExists: { _ in false }
        )
        let result = reader.inspect(fdaGranted: true, orphansOnly: false)
        XCTAssertTrue(result.databasesRead.isEmpty)
        XCTAssertEqual(result.totalEntries, 0)
        XCTAssertTrue(result.entries.isEmpty)
        XCTAssertTrue(result.skippedDatabases.contains { $0.hasPrefix("user:query_error_") }, "Unexpected skippedDatabases: \(result.skippedDatabases)")
    }

    // MARK: - Helpers

    private struct FixtureRow {
        let service: String
        let client: String
        let clientType: Int32
        let authValue: Int32
        let authReason: Int32
        let csreq: Data?
        let lastModified: Int64
    }

    private func makeRequirementBlob(_ text: String) throws -> Data {
        var req: SecRequirement?
        let s1 = SecRequirementCreateWithString(text as CFString, [], &req)
        XCTAssertEqual(s1, errSecSuccess)
        guard let requirement = req else {
            throw NSError(domain: "JanusTCCTests", code: Int(s1))
        }
        var dataRef: CFData?
        let s2 = SecRequirementCopyData(requirement, [], &dataRef)
        XCTAssertEqual(s2, errSecSuccess)
        guard let data = dataRef as Data? else {
            throw NSError(domain: "JanusTCCTests", code: Int(s2))
        }
        return data
    }

    private func createFixtureDB(at path: String, rows: [FixtureRow]) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        guard let handle = db else { return }

        let schema = """
        CREATE TABLE access (
            service TEXT NOT NULL,
            client TEXT NOT NULL,
            client_type INTEGER NOT NULL,
            auth_value INTEGER NOT NULL,
            auth_reason INTEGER,
            csreq BLOB,
            last_modified INTEGER
        );
        """
        XCTAssertEqual(sqlite3_exec(handle, schema, nil, nil, nil), SQLITE_OK)

        let insertSQL = "INSERT INTO access (service, client, client_type, auth_value, auth_reason, csreq, last_modified) VALUES (?, ?, ?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle, insertSQL, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        guard let statement = stmt else { return }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for row in rows {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            sqlite3_bind_text(statement, 1, row.service, -1, transient)
            sqlite3_bind_text(statement, 2, row.client, -1, transient)
            sqlite3_bind_int(statement, 3, row.clientType)
            sqlite3_bind_int(statement, 4, row.authValue)
            sqlite3_bind_int(statement, 5, row.authReason)
            if let csreq = row.csreq {
                csreq.withUnsafeBytes { raw in
                    _ = sqlite3_bind_blob(statement, 6, raw.baseAddress, Int32(raw.count), transient)
                }
            } else {
                sqlite3_bind_null(statement, 6)
            }
            sqlite3_bind_int64(statement, 7, row.lastModified)
            XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("jtcc-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }
}
