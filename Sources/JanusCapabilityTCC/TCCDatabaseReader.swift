import CoreServices
import Darwin
import Foundation
import JanusHostCore
import JanusProtocol
import Security
import SQLite3

public struct TCCDatabaseSource: Sendable, Equatable {
    public let scope: String // "user" | "system"
    public let path: String

    public init(scope: String, path: String) {
        self.scope = scope
        self.path = path
    }

    public static var defaults: [TCCDatabaseSource] {
        [
            TCCDatabaseSource(scope: "user", path: FullDiskAccessProbe.defaultUserTCCPath),
            TCCDatabaseSource(scope: "system", path: FullDiskAccessProbe.defaultSystemTCCPath),
        ]
    }
}

public enum TCCCodeCheckOutcome: Sendable, Equatable {
    case valid
    case invalid(reason: String)
    case skipped
}

public enum TCCDatabaseError: Error, Sendable, Equatable {
    case openFailed(scope: String, code: Int32)
    case queryFailed(scope: String, code: Int32)
}

/// Strictly read-only (`SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX` + `PRAGMA query_only = ON`)
/// reader and classifier for macOS user and system `TCC.db` files.
/// Never modifies or creates any database file.
public struct TCCDatabaseReader: Sendable {
    public static let maxRequirementStringChars = 512

    public let sources: [TCCDatabaseSource]
    private let bundleLocator: @Sendable (String) -> String?
    private let pathExists: @Sendable (String) -> Bool
    private let requirementValidator: @Sendable (String, Data) -> TCCCodeCheckOutcome

    public init(
        sources: [TCCDatabaseSource] = TCCDatabaseSource.defaults,
        bundleLocator: (@Sendable (String) -> String?)? = nil,
        pathExists: (@Sendable (String) -> Bool)? = nil,
        requirementValidator: (@Sendable (String, Data) -> TCCCodeCheckOutcome)? = nil
    ) {
        self.sources = sources
        self.bundleLocator = bundleLocator ?? Self.defaultLocateBundle(bundleID:)
        self.pathExists = pathExists ?? Self.defaultPathExists(_:)
        self.requirementValidator = requirementValidator ?? Self.defaultValidateRequirement(path:csreqData:)
    }

    /// Opens `path` strictly read-only (`SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX`).
    /// Never uses `SQLITE_OPEN_CREATE` or `SQLITE_OPEN_READWRITE`.
    public static func openReadOnlyHandle(at path: String) -> (OpaquePointer?, Int32) {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        let rc = sqlite3_open_v2(path, &db, flags, nil)
        if rc == SQLITE_OK, let handle = db {
            _ = sqlite3_exec(handle, "PRAGMA query_only = ON;", nil, nil, nil)
            return (handle, SQLITE_OK)
        }
        if let handle = db {
            sqlite3_close(handle)
        }
        return (nil, rc)
    }

    public func inspect(fdaGranted: Bool = true, orphansOnly: Bool = false) -> TCCInspectResult {
        var databasesRead: [String] = []
        var skippedDatabases: [String] = []
        var allEntries: [TCCEntry] = []

        for source in sources {
            let (maybeDB, openRC) = Self.openReadOnlyHandle(at: source.path)
            guard openRC == SQLITE_OK, let db = maybeDB else {
                let tag: String
                if openRC == SQLITE_CANTOPEN {
                    tag = FileManager.default.fileExists(atPath: source.path)
                        ? "\(source.scope):permission_denied"
                        : "\(source.scope):not_found"
                } else {
                    tag = "\(source.scope):open_error_\(openRC)"
                }
                skippedDatabases.append(tag)
                continue
            }
            defer { sqlite3_close(db) }

            let columns = fetchAccessColumns(db: db)
            guard columns.contains("service"),
                  columns.contains("client"),
                  columns.contains("client_type"),
                  columns.contains("auth_value") else {
                skippedDatabases.append("\(source.scope):schema_unsupported")
                continue
            }

            let hasAuthReason = columns.contains("auth_reason")
            let hasCSReq = columns.contains("csreq")
            let hasLastModified = columns.contains("last_modified")

            var selectCols = ["service", "client", "client_type", "auth_value"]
            selectCols.append(hasAuthReason ? "auth_reason" : "NULL")
            selectCols.append(hasCSReq ? "csreq" : "NULL")
            selectCols.append(hasLastModified ? "last_modified" : "NULL")
            let sql = "SELECT \(selectCols.joined(separator: ", ")) FROM access ORDER BY service, client;"

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let statement = stmt else {
                skippedDatabases.append("\(source.scope):query_error")
                continue
            }
            defer { sqlite3_finalize(statement) }

            var sourceEntries: [TCCEntry] = []
            var stepRC = sqlite3_step(statement)
            while stepRC == SQLITE_ROW {
                if let servicePtr = sqlite3_column_text(statement, 0),
                   let clientPtr = sqlite3_column_text(statement, 1) {
                    let service = String(cString: servicePtr)
                    let client = String(cString: clientPtr)
                    let clientType = Int(sqlite3_column_int(statement, 2))
                    let authValue = Int(sqlite3_column_int(statement, 3))

                    let authReason: Int? = (hasAuthReason && sqlite3_column_type(statement, 4) != SQLITE_NULL)
                        ? Int(sqlite3_column_int(statement, 4))
                        : nil

                    let csreqData: Data?
                    if hasCSReq,
                       sqlite3_column_type(statement, 5) == SQLITE_BLOB,
                       let blobPtr = sqlite3_column_blob(statement, 5) {
                        let count = Int(sqlite3_column_bytes(statement, 5))
                        csreqData = count > 0 ? Data(bytes: blobPtr, count: count) : nil
                    } else {
                        csreqData = nil
                    }

                    let lastModified: Int64? = (hasLastModified && sqlite3_column_type(statement, 6) != SQLITE_NULL)
                        ? sqlite3_column_int64(statement, 6)
                        : nil

                    let entry = classifyRow(
                        scope: source.scope,
                        service: service,
                        client: client,
                        clientType: clientType,
                        authValue: authValue,
                        authReason: authReason,
                        csreqData: csreqData,
                        lastModified: lastModified
                    )
                    sourceEntries.append(entry)
                }
                stepRC = sqlite3_step(statement)
            }
            guard stepRC == SQLITE_DONE else {
                skippedDatabases.append("\(source.scope):query_error_\(stepRC)")
                continue
            }
            databasesRead.append(source.scope)
            allEntries.append(contentsOf: sourceEntries)
        }

        var counts: [String: Int] = [
            "active": 0,
            "orphan": 0,
            "signature_drift": 0,
            "adhoc_ephemeral": 0,
        ]
        for entry in allEntries {
            counts[entry.classification, default: 0] += 1
        }

        let returned = orphansOnly
            ? allEntries.filter { $0.classification != "active" }
            : allEntries

        return TCCInspectResult(
            fdaGranted: fdaGranted,
            databasesRead: databasesRead,
            skippedDatabases: skippedDatabases,
            totalEntries: allEntries.count,
            entries: returned,
            counts: counts,
            readOnly: true
        )
    }

    public static func decodeRequirementString(from csreqData: Data) -> String? {
        guard !csreqData.isEmpty else { return nil }
        var requirement: SecRequirement?
        let createStatus = SecRequirementCreateWithData(csreqData as CFData, [], &requirement)
        guard createStatus == errSecSuccess, let req = requirement else {
            return nil
        }
        var textRef: CFString?
        let copyStatus = SecRequirementCopyString(req, [], &textRef)
        guard copyStatus == errSecSuccess, let text = textRef as String? else {
            return nil
        }
        if text.count <= maxRequirementStringChars {
            return text
        }
        return String(text.prefix(maxRequirementStringChars))
    }

    public static func isAdhocRequirementString(_ reqString: String) -> Bool {
        let lower = reqString.lowercased()
        guard lower.contains("cdhash h\"") else {
            return false
        }
        if lower.contains("anchor apple")
            || lower.contains("certificate leaf")
            || lower.contains("subject.ou") {
            return false
        }
        return true
    }

    private func classifyRow(
        scope: String,
        service: String,
        client: String,
        clientType: Int,
        authValue: Int,
        authReason: Int?,
        csreqData: Data?,
        lastModified: Int64?
    ) -> TCCEntry {
        let reqString = csreqData.flatMap { Self.decodeRequirementString(from: $0) }
        let serviceInfo = TCCServiceAllowlist.lookup(service)
        let resetSupported = (serviceInfo != nil)
            && (clientType == 0)
            && TCCResetCommandBuilder.isValidBundleIdentifier(client)
        let paneURL = TCCServiceAllowlist.settingsPaneURL(for: service)

        let resolvedPath: String?
        if clientType == 0 {
            resolvedPath = bundleLocator(client)
        } else {
            resolvedPath = pathExists(client) ? client : nil
        }

        let classification: String
        let reason: String
        if resolvedPath == nil {
            classification = "orphan"
            reason = (clientType == 0) ? "bundle_missing" : "path_missing"
        } else if let reqString, Self.isAdhocRequirementString(reqString) {
            classification = "adhoc_ephemeral"
            if let csreqData, case .invalid = requirementValidator(resolvedPath!, csreqData) {
                reason = "adhoc_cdhash_mismatch"
            } else {
                reason = "adhoc_cdhash_only"
            }
        } else if let csreqData, let path = resolvedPath {
            switch requirementValidator(path, csreqData) {
            case .valid, .skipped:
                classification = "active"
                reason = "ok"
            case .invalid(let detail):
                classification = "signature_drift"
                reason = detail
            }
        } else {
            classification = "active"
            reason = "no_csreq"
        }

        return TCCEntry(
            scope: scope,
            service: service,
            client: client,
            clientType: clientType,
            authValue: authValue,
            authReason: authReason,
            lastModified: lastModified,
            classification: classification,
            reason: reason,
            resolvedPath: resolvedPath,
            requirement: reqString,
            resetSupported: resetSupported,
            settingsPaneURL: paneURL
        )
    }

    private func fetchAccessColumns(db: OpaquePointer) -> Set<String> {
        var cols = Set<String>()
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(access);", -1, &stmt, nil) == SQLITE_OK,
              let statement = stmt else {
            return cols
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if let namePtr = sqlite3_column_text(statement, 1) {
                cols.insert(String(cString: namePtr))
            }
        }
        return cols
    }

    private static func defaultPathExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    private static func defaultLocateBundle(bundleID: String) -> String? {
        guard !bundleID.isEmpty else { return nil }
        if let cfURLs = LSCopyApplicationURLsForBundleIdentifier(bundleID as CFString, nil)?.takeRetainedValue() as? [URL],
           let first = cfURLs.first {
            return first.path
        }
        return nil
    }

    private static func defaultValidateRequirement(path: String, csreqData: Data) -> TCCCodeCheckOutcome {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithData(csreqData as CFData, [], &requirement) == errSecSuccess,
              let req = requirement else {
            return .skipped
        }
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let code = staticCode else {
            return .invalid(reason: "code_object_unavailable")
        }
        let checkStatus = SecStaticCodeCheckValidity(code, [], req)
        if checkStatus == errSecSuccess {
            return .valid
        }
        return .invalid(reason: "requirement_mismatch")
    }
}
