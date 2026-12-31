import Darwin
import Foundation
import JanusPolicy
import JanusProtocol
import JanusTransport

/// Thin fail-closed JSON CLI adapter (`janus`).
/// Links ONLY `JanusProtocol`, `JanusPolicy`, and `JanusTransport` (zero GUI/TCC frameworks).
private enum JanusCLI {
    static let version = JanusVersion.current

    static func main() -> Never {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcommand = args.first else {
            emitJSONError(
                operation: "cli",
                error: JanusError(code: .invalidRequest, detailCode: "missing_subcommand")
            )
            exit(JanusErrorCode.invalidRequest.cliExitCode)
        }

        if subcommand == "-h" || subcommand == "--help" || subcommand == "help" {
            printTopLevelUsage()
            exit(0)
        }

        let rest = Array(args.dropFirst())
        switch subcommand {
        case "version":
            if hasHelpFlag(in: rest, valueFlags: []) {
                print("Usage: janus version [-h|--help]")
                fflush(stdout)
                exit(0)
            }
            emitRawJSON([
                "ok": true,
                "name": "janus",
                "version": version,
                "wireVersion": JanusProtocolConstants.wireVersion,
            ])
            exit(0)

        case "health":
            if hasHelpFlag(in: rest, valueFlags: commonRPCValueFlags) {
                print("Usage: janus health [--socket <path>] [--timeout-ms <ms>] [--attribution-token-env <ENV>] [-h|--help]")
                fflush(stdout)
                exit(0)
            }
            runRPC(operation: JanusOperation.health, args: rest, params: nil)

        case "capabilities":
            if hasHelpFlag(in: rest, valueFlags: commonRPCValueFlags) {
                print("Usage: janus capabilities [--socket <path>] [--timeout-ms <ms>] [--attribution-token-env <ENV>] [-h|--help]")
                fflush(stdout)
                exit(0)
            }
            runRPC(operation: JanusOperation.capabilitiesList, args: rest, params: nil)

        case "call":
            if rest.first == "-h" || rest.first == "--help" {
                printCallUsage()
                exit(0)
            }
            guard let op = rest.first, !op.hasPrefix("-") else {
                emitJSONError(
                    operation: "call",
                    error: JanusError(code: .invalidRequest, detailCode: "missing_operation")
                )
                exit(JanusErrorCode.invalidRequest.cliExitCode)
            }
            let callArgs = Array(rest.dropFirst())
            if hasHelpFlag(in: callArgs, valueFlags: callValueFlags) {
                printCallUsage()
                exit(0)
            }
            do {
                try StepUpCLI.rejectBareTOTPFlag(in: callArgs, valueFlags: callValueFlags)
                let outPath = try optionalFlagValue("--out", in: callArgs, operation: op)
                var params: [String: String] = [:]
                let flagToParam: [(String, String)] = [
                    ("--target", "target"),
                    ("--max-depth", "maxDepth"),
                    ("--max-nodes", "maxNodes"),
                    ("--expected-generation", "expectedGeneration"),
                    ("--query-id", "queryId"),
                    ("--path", "path"),
                    ("--root", "root"),
                    ("--content-base64", "contentBase64"),
                    ("--action", "action"),
                    ("--x", "x"),
                    ("--y", "y"),
                    ("--button", "button"),
                    ("--delta-x", "deltaX"),
                    ("--delta-y", "deltaY"),
                    ("--key-code", "keyCode"),
                    ("--key", "key"),
                    ("--modifiers", "modifiers"),
                    ("--text", "text"),
                    ("--service", "service"),
                    ("--bundle-id", "bundleId"),
                    ("--lease", "leaseId"),
                    ("--scope", "scope"),
                    ("--duration", "durationSeconds"),
                ]
                for (flag, paramKey) in flagToParam {
                    if let val = try optionalFlagValue(flag, in: callArgs, operation: op) {
                        if flag == "--lease", val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            throw JanusError(code: .invalidRequest, detailCode: "invalid_lease_id")
                        }
                        params[paramKey] = val
                    }
                }
                if let totpEnv = try optionalFlagValue("--totp-env", in: callArgs, operation: op) {
                    params["totp"] = try StepUpCLI.readTOTPEnvVar(named: totpEnv)
                }
                runRPC(
                    operation: op,
                    args: callArgs,
                    params: params.isEmpty ? nil : params,
                    expectFDIfCapture: op == JanusOperation.capture,
                    captureOutPath: outPath
                )
            } catch let validationErr as CLIValidationError {
                emitCLIValidationError(operation: op, error: validationErr)
                exit(validationErr.error.code.cliExitCode)
            } catch let janusErr as JanusError {
                emitJSONError(operation: op, error: janusErr)
                exit(janusErr.code.cliExitCode)
            } catch {
                emitJSONError(
                    operation: op,
                    error: JanusError(code: .internalError, detailCode: "cli_exception")
                )
                exit(JanusErrorCode.internalError.cliExitCode)
            }

        case "allowlist":
            runAllowlist(args: rest)

        case "tcc":
            runTCC(args: rest)

        case "elevate":
            runElevate(args: rest)

        case "doctor":
            if hasHelpFlag(in: rest, valueFlags: doctorValueFlags) {
                printDoctorUsage()
                exit(0)
            }
            runDoctor(args: rest)

        default:
            emitJSONError(
                operation: subcommand,
                error: JanusError(code: .invalidRequest, detailCode: "unknown_subcommand")
            )
            exit(JanusErrorCode.invalidRequest.cliExitCode)
        }
    }

    // MARK: - Subcommands

    private static func runRPC(
        operation: String,
        args: [String],
        params: [String: String]?,
        expectFDIfCapture: Bool = false,
        captureOutPath: String? = nil
    ) -> Never {
        let socketPath: String
        let timeoutMs: Int
        do {
            socketPath = try optionalFlagValue("--socket", in: args, operation: operation) ?? JanusSocketPath.defaultPath
            timeoutMs = try parseTimeout(in: args, operation: operation)
        } catch let janusErr as JanusError {
            emitJSONError(operation: operation, error: janusErr)
            exit(janusErr.code.cliExitCode)
        } catch {
            emitJSONError(operation: operation, error: JanusError(code: .internalError, detailCode: "cli_exception"))
            exit(JanusErrorCode.internalError.cliExitCode)
        }

        let attributionToken = resolveAttributionToken(in: args, operation: operation)
        let request = JanusRequest(
            operation: operation,
            deadlineMs: timeoutMs,
            params: params,
            attributionToken: attributionToken
        )
        do {
            let clientResp = try UnixSocketClient.send(
                request: request,
                socketPath: socketPath,
                timeoutMs: timeoutMs,
                expectFDIfCapture: expectFDIfCapture
            )

            if operation == JanusOperation.capture && clientResp.response.ok {
                if let outPath = captureOutPath {
                    guard let fd = clientResp.receivedFD, fd >= 0 else {
                        emitJSONError(
                            operation: operation,
                            error: JanusError(code: .internalError, detailCode: "missing_capture_fd")
                        )
                        exit(JanusErrorCode.internalError.cliExitCode)
                    }
                    let saved = try CaptureCLI.readAndSavePNG(fd: fd, outPath: outPath)
                    emitResponseWithExtras(clientResp.response, extras: [
                        "savedPath": saved.savedPath,
                        "bytes": saved.bytes,
                        "sha256": saved.sha256,
                    ])
                    exit(0)
                } else {
                    if let fd = clientResp.receivedFD, fd >= 0 {
                        close(fd)
                    }
                    emitResponseWithExtras(clientResp.response, extras: [
                        "warning": CaptureCLI.missingOutWarning,
                    ])
                    exit(0)
                }
            }

            if let fd = clientResp.receivedFD, fd >= 0 {
                close(fd)
            }
            emitResponse(clientResp.response)
            if clientResp.response.ok {
                exit(0)
            }
            exit(clientResp.response.error?.code.cliExitCode ?? 1)
        } catch let janusErr as JanusError {
            emitJSONError(operation: operation, error: janusErr)
            exit(janusErr.code.cliExitCode)
        } catch {
            emitJSONError(
                operation: operation,
                error: JanusError(code: .internalError, detailCode: "cli_exception")
            )
            exit(JanusErrorCode.internalError.cliExitCode)
        }
    }

    private static func runAllowlist(args: [String]) -> Never {
        guard let action = args.first else {
            emitJSONError(
                operation: "allowlist",
                error: JanusError(code: .invalidRequest, detailCode: "missing_allowlist_action")
            )
            exit(JanusErrorCode.invalidRequest.cliExitCode)
        }
        if action == "-h" || action == "--help" {
            printAllowlistUsage()
            exit(0)
        }
        let rest = Array(args.dropFirst())
        switch action {
        case "init":
            if hasHelpFlag(in: rest, valueFlags: ["--path"]) {
                print("Usage: janus allowlist init [--path <path>] [--force] [-h|--help]")
                fflush(stdout)
                exit(0)
            }
            do {
                let path = try optionalFlagValue("--path", in: rest, operation: "allowlist.init") ?? JanusSocketPath.defaultAllowlistPath
                let force = rest.contains("--force")
                let result = try AllowlistCLI.initStarter(path: path, force: force)
                emitRawJSON([
                    "ok": true,
                    "action": "init",
                    "path": result.path,
                    "policyVersion": result.config.policyVersion,
                    "targetCount": result.config.targets.count,
                    "mode": "0600",
                ])
                exit(0)
            } catch let janusErr as JanusError {
                emitJSONError(operation: "allowlist.init", error: janusErr)
                exit(janusErr.code.cliExitCode)
            } catch {
                emitJSONError(operation: "allowlist.init", error: JanusError(code: .internalError, detailCode: "cli_exception"))
                exit(JanusErrorCode.internalError.cliExitCode)
            }

        case "add":
            if hasHelpFlag(in: rest, valueFlags: ["--path", "--id", "--bundle", "--ops", "--workspace-root"]) {
                print("Usage: janus allowlist add --id <id> --bundle <bundle-id> [--ops <csv>] [--workspace-root <dir>] [--allow-synthetic-input] [--path <path>] [-h|--help]")
                fflush(stdout)
                exit(0)
            }
            do {
                let path = try optionalFlagValue("--path", in: rest, operation: "allowlist.add") ?? JanusSocketPath.defaultAllowlistPath
                guard let id = try optionalFlagValue("--id", in: rest, operation: "allowlist.add"), !id.isEmpty else {
                    throw JanusError(code: .invalidRequest, detailCode: "missing_target_id")
                }
                guard let bundle = try optionalFlagValue("--bundle", in: rest, operation: "allowlist.add"), !bundle.isEmpty else {
                    throw JanusError(code: .invalidRequest, detailCode: "missing_bundle_identifier")
                }
                let ops: [String]?
                if let rawOps = try optionalFlagValue("--ops", in: rest, operation: "allowlist.add") {
                    let parsed = rawOps.split(separator: ",", omittingEmptySubsequences: false).map {
                        $0.trimmingCharacters(in: .whitespaces)
                    }
                    guard !parsed.isEmpty, parsed.allSatisfy({ !$0.isEmpty }) else {
                        throw JanusError(code: .invalidRequest, detailCode: "invalid_ops")
                    }
                    ops = parsed
                } else {
                    ops = nil
                }
                let roots = try allFlagValues("--workspace-root", in: rest)
                let allowSyntheticInput = rest.contains("--allow-synthetic-input")
                let result = try AllowlistCLI.addTarget(
                    path: path,
                    id: id,
                    bundleIdentifier: bundle,
                    ops: ops,
                    workspaceRoots: roots.isEmpty ? nil : roots,
                    allowSyntheticInput: allowSyntheticInput
                )
                emitRawJSON([
                    "ok": true,
                    "action": "add",
                    "path": result.path,
                    "targetId": result.target.id,
                    "bundleIdentifier": result.target.bundleIdentifier,
                    "allowedOperations": result.target.allowedOperations,
                    "targetCount": result.config.targets.count,
                ])
                exit(0)
            } catch let janusErr as JanusError {
                emitJSONError(operation: "allowlist.add", error: janusErr)
                exit(janusErr.code.cliExitCode)
            } catch {
                emitJSONError(operation: "allowlist.add", error: JanusError(code: .internalError, detailCode: "cli_exception"))
                exit(JanusErrorCode.internalError.cliExitCode)
            }

        case "check":
            if hasHelpFlag(in: rest, valueFlags: ["--path"]) {
                print("Usage: janus allowlist check [--path <path>] [-h|--help]")
                fflush(stdout)
                exit(0)
            }
            do {
                let path = try optionalFlagValue("--path", in: rest, operation: "allowlist.check") ?? JanusSocketPath.defaultAllowlistPath
                let inspection = AllowlistCLI.inspect(path: path)
                var obj = inspection.toJSONObject()
                obj["ok"] = inspection.valid
                obj["action"] = "check"
                let hints = AllowlistCLI.remediationHints(for: inspection)
                if !hints.isEmpty {
                    obj["remediation"] = hints
                }
                emitRawJSON(obj)
                if inspection.valid {
                    exit(0)
                }
                exit(inspection.error?.code.cliExitCode ?? JanusErrorCode.invalidRequest.cliExitCode)
            } catch let janusErr as JanusError {
                emitJSONError(operation: "allowlist.check", error: janusErr)
                exit(janusErr.code.cliExitCode)
            } catch {
                emitJSONError(operation: "allowlist.check", error: JanusError(code: .internalError, detailCode: "cli_exception"))
                exit(JanusErrorCode.internalError.cliExitCode)
            }

        default:
            emitJSONError(
                operation: "allowlist",
                error: JanusError(code: .invalidRequest, detailCode: "unknown_allowlist_action")
            )
            exit(JanusErrorCode.invalidRequest.cliExitCode)
        }
    }

    private static func runTCC(args: [String]) -> Never {
        guard let action = args.first else {
            emitJSONError(
                operation: "tcc",
                error: JanusError(code: .invalidRequest, detailCode: "missing_tcc_action")
            )
            exit(JanusErrorCode.invalidRequest.cliExitCode)
        }
        if action == "-h" || action == "--help" {
            printTCCUsage()
            exit(0)
        }
        let rest = Array(args.dropFirst())
        switch action {
        case "inspect":
            let op = JanusOperation.tccInspect
            do {
                try StepUpCLI.rejectBareTOTPFlag(in: rest, valueFlags: commonRPCValueFlags)
                if hasHelpFlag(in: rest, valueFlags: commonRPCValueFlags) {
                    print("Usage: janus tcc inspect [--json] [--socket <path>] [--timeout-ms <ms>] [--attribution-token-env <ENV>] [-h|--help]")
                    fflush(stdout)
                    exit(0)
                }
                try StepUpCLI.validateKnownFlags(in: rest, valueFlags: commonRPCValueFlags, boolFlags: ["--json"])
                runRPC(operation: op, args: rest, params: nil)
            } catch let validationErr as CLIValidationError {
                emitCLIValidationError(operation: op, error: validationErr)
                exit(validationErr.error.code.cliExitCode)
            } catch {
                emitJSONError(operation: op, error: JanusError(code: .internalError, detailCode: "cli_exception"))
                exit(JanusErrorCode.internalError.cliExitCode)
            }

        case "orphans":
            let op = JanusOperation.tccOrphans
            do {
                try StepUpCLI.rejectBareTOTPFlag(in: rest, valueFlags: commonRPCValueFlags)
                if hasHelpFlag(in: rest, valueFlags: commonRPCValueFlags) {
                    print("Usage: janus tcc orphans [--json] [--socket <path>] [--timeout-ms <ms>] [--attribution-token-env <ENV>] [-h|--help]")
                    fflush(stdout)
                    exit(0)
                }
                try StepUpCLI.validateKnownFlags(in: rest, valueFlags: commonRPCValueFlags, boolFlags: ["--json"])
                runRPC(operation: op, args: rest, params: nil)
            } catch let validationErr as CLIValidationError {
                emitCLIValidationError(operation: op, error: validationErr)
                exit(validationErr.error.code.cliExitCode)
            } catch {
                emitJSONError(operation: op, error: JanusError(code: .internalError, detailCode: "cli_exception"))
                exit(JanusErrorCode.internalError.cliExitCode)
            }

        case "reset":
            let op = JanusOperation.tccReset
            do {
                try StepUpCLI.rejectBareTOTPFlag(in: rest, valueFlags: tccResetValueFlags)
                if hasHelpFlag(in: rest, valueFlags: tccResetValueFlags) {
                    print("Usage: janus tcc reset --service <svc> --bundle-id <id> [--lease <id> | --totp-env <VAR>] [--json] [--socket <path>] [--timeout-ms <ms>] [--attribution-token-env <ENV>] [-h|--help]")
                    fflush(stdout)
                    exit(0)
                }
                try StepUpCLI.validateKnownFlags(in: rest, valueFlags: tccResetValueFlags, boolFlags: ["--json"])
                guard let service = try optionalFlagValue("--service", in: rest, operation: op), !service.isEmpty else {
                    throw JanusError(code: .invalidRequest, detailCode: "missing_tcc_service")
                }
                guard let bundleId = try optionalFlagValue("--bundle-id", in: rest, operation: op), !bundleId.isEmpty else {
                    throw JanusError(code: .invalidRequest, detailCode: "missing_tcc_client")
                }
                let leaseId = try optionalFlagValue("--lease", in: rest, operation: op)
                let totpEnv = try optionalFlagValue("--totp-env", in: rest, operation: op)
                if leaseId != nil && totpEnv != nil {
                    throw CLIValidationError(
                        error: JanusError(code: .invalidRequest, detailCode: "conflicting_step_up_flags"),
                        message: "Specify either --lease <id> or --totp-env <VAR>, not both."
                    )
                }
                var params: [String: String] = [
                    "service": service,
                    "bundleId": bundleId,
                ]
                if let leaseId {
                    guard !leaseId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw JanusError(code: .invalidRequest, detailCode: "invalid_lease_id")
                    }
                    params["leaseId"] = leaseId
                } else if let totpEnv {
                    params["totp"] = try StepUpCLI.readTOTPEnvVar(named: totpEnv)
                }
                runRPC(operation: op, args: rest, params: params)
            } catch let validationErr as CLIValidationError {
                emitCLIValidationError(operation: op, error: validationErr)
                exit(validationErr.error.code.cliExitCode)
            } catch let janusErr as JanusError {
                emitJSONError(operation: op, error: janusErr)
                exit(janusErr.code.cliExitCode)
            } catch {
                emitJSONError(operation: op, error: JanusError(code: .internalError, detailCode: "cli_exception"))
                exit(JanusErrorCode.internalError.cliExitCode)
            }

        default:
            emitJSONError(
                operation: "tcc",
                error: JanusError(code: .invalidRequest, detailCode: "unknown_tcc_action")
            )
            exit(JanusErrorCode.invalidRequest.cliExitCode)
        }
    }

    private static func runElevate(args: [String]) -> Never {
        guard let action = args.first else {
            emitJSONError(
                operation: "elevate",
                error: JanusError(code: .invalidRequest, detailCode: "missing_elevate_action")
            )
            exit(JanusErrorCode.invalidRequest.cliExitCode)
        }
        if action == "-h" || action == "--help" {
            printElevateUsage()
            exit(0)
        }
        let rest = Array(args.dropFirst())
        switch action {
        case "grant":
            let op = JanusOperation.elevationGrant
            do {
                try StepUpCLI.rejectBareTOTPFlag(in: rest, valueFlags: elevateGrantValueFlags)
                if hasHelpFlag(in: rest, valueFlags: elevateGrantValueFlags) {
                    print("Usage: janus elevate grant [--scope tcc.reset] [--duration <60..900>] --totp-env <VAR> [--json] [--socket <path>] [--timeout-ms <ms>] [--attribution-token-env <ENV>] [-h|--help]")
                    fflush(stdout)
                    exit(0)
                }
                try StepUpCLI.validateKnownFlags(in: rest, valueFlags: elevateGrantValueFlags, boolFlags: ["--json"])
                guard let totpEnv = try optionalFlagValue("--totp-env", in: rest, operation: op) else {
                    throw CLIValidationError(
                        error: JanusError(code: .invalidRequest, detailCode: "missing_totp_env"),
                        message: "Missing required --totp-env <VAR> flag."
                    )
                }
                let totpCode = try StepUpCLI.readTOTPEnvVar(named: totpEnv)
                var params: [String: String] = ["totp": totpCode]
                if let scope = try optionalFlagValue("--scope", in: rest, operation: op) {
                    guard !scope.isEmpty else {
                        throw JanusError(code: .invalidRequest, detailCode: "invalid_elevation_scope")
                    }
                    params["scope"] = scope
                } else {
                    params["scope"] = JanusOperation.tccReset
                }
                if let rawDuration = try optionalFlagValue("--duration", in: rest, operation: op) {
                    let duration = try StepUpCLI.parseElevationDuration(rawDuration)
                    params["durationSeconds"] = String(duration)
                }
                runRPC(operation: op, args: rest, params: params)
            } catch let validationErr as CLIValidationError {
                emitCLIValidationError(operation: op, error: validationErr)
                exit(validationErr.error.code.cliExitCode)
            } catch let janusErr as JanusError {
                emitJSONError(operation: op, error: janusErr)
                exit(janusErr.code.cliExitCode)
            } catch {
                emitJSONError(operation: op, error: JanusError(code: .internalError, detailCode: "cli_exception"))
                exit(JanusErrorCode.internalError.cliExitCode)
            }

        case "status":
            let op = JanusOperation.elevationStatus
            do {
                try StepUpCLI.rejectBareTOTPFlag(in: rest, valueFlags: commonRPCValueFlags)
                if hasHelpFlag(in: rest, valueFlags: commonRPCValueFlags) {
                    print("Usage: janus elevate status [--json] [--socket <path>] [--timeout-ms <ms>] [--attribution-token-env <ENV>] [-h|--help]")
                    fflush(stdout)
                    exit(0)
                }
                try StepUpCLI.validateKnownFlags(in: rest, valueFlags: commonRPCValueFlags, boolFlags: ["--json"])
                runRPC(operation: op, args: rest, params: nil)
            } catch let validationErr as CLIValidationError {
                emitCLIValidationError(operation: op, error: validationErr)
                exit(validationErr.error.code.cliExitCode)
            } catch {
                emitJSONError(operation: op, error: JanusError(code: .internalError, detailCode: "cli_exception"))
                exit(JanusErrorCode.internalError.cliExitCode)
            }

        case "revoke":
            let op = JanusOperation.elevationRevoke
            do {
                try StepUpCLI.rejectBareTOTPFlag(in: rest, valueFlags: elevateRevokeValueFlags)
                if hasHelpFlag(in: rest, valueFlags: elevateRevokeValueFlags) {
                    print("Usage: janus elevate revoke [--lease <id>] [--json] [--socket <path>] [--timeout-ms <ms>] [--attribution-token-env <ENV>] [-h|--help]")
                    fflush(stdout)
                    exit(0)
                }
                try StepUpCLI.validateKnownFlags(in: rest, valueFlags: elevateRevokeValueFlags, boolFlags: ["--json"])
                var params: [String: String] = [:]
                if let leaseId = try optionalFlagValue("--lease", in: rest, operation: op) {
                    guard !leaseId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw JanusError(code: .invalidRequest, detailCode: "invalid_lease_id")
                    }
                    params["leaseId"] = leaseId
                }
                runRPC(operation: op, args: rest, params: params.isEmpty ? nil : params)
            } catch let validationErr as CLIValidationError {
                emitCLIValidationError(operation: op, error: validationErr)
                exit(validationErr.error.code.cliExitCode)
            } catch let janusErr as JanusError {
                emitJSONError(operation: op, error: janusErr)
                exit(janusErr.code.cliExitCode)
            } catch {
                emitJSONError(operation: op, error: JanusError(code: .internalError, detailCode: "cli_exception"))
                exit(JanusErrorCode.internalError.cliExitCode)
            }

        default:
            emitJSONError(
                operation: "elevate",
                error: JanusError(code: .invalidRequest, detailCode: "unknown_elevate_action")
            )
            exit(JanusErrorCode.invalidRequest.cliExitCode)
        }
    }

    private static func runDoctor(args: [String]) -> Never {
        let socketPath: String
        let allowlistPath: String
        let timeoutMs: Int
        do {
            socketPath = try optionalFlagValue("--socket", in: args, operation: "doctor") ?? JanusSocketPath.defaultPath
            allowlistPath = try optionalFlagValue("--allowlist", in: args, operation: "doctor") ?? JanusSocketPath.defaultAllowlistPath
            timeoutMs = try parseTimeout(in: args, operation: "doctor")
        } catch let janusErr as JanusError {
            emitJSONError(operation: "doctor", error: janusErr)
            exit(janusErr.code.cliExitCode)
        } catch {
            emitJSONError(operation: "doctor", error: JanusError(code: .internalError, detailCode: "cli_exception"))
            exit(JanusErrorCode.internalError.cliExitCode)
        }

        let attributionToken = resolveAttributionToken(in: args, operation: "doctor")
        let socketPresent = UnixSocketClient.isSocketPresent(at: socketPath)
        let allowlistInspection = AllowlistCLI.inspect(path: allowlistPath)

        var remediation: [String] = []
        if !socketPresent {
            remediation.append("Socket missing at \"\(socketPath)\". Launch JanusHost (open -a JanusHost) or start JanusHostApp.")
        }

        let request = JanusRequest(
            operation: JanusOperation.health,
            deadlineMs: timeoutMs,
            attributionToken: attributionToken
        )

        var hostReachable = false
        var hostHealthy = false
        var hostTargetIds: [String] = []
        var healthObj: Any?
        var hostError: JanusError?
        var totpEnrolled = false
        var activeElevationLeases = 0
        var fullDiskAccessState: String?
        var fdaHint: String?
        var elevationObj: [String: Any]?

        do {
            let clientResp = try UnixSocketClient.send(
                request: request,
                socketPath: socketPath,
                timeoutMs: timeoutMs
            )
            hostReachable = true
            hostHealthy = clientResp.response.ok
            if case .health(let report) = clientResp.response.payload {
                hostTargetIds = report.targetIds
                totpEnrolled = report.totpEnrolled
                activeElevationLeases = report.activeElevationLeases
                fullDiskAccessState = report.readiness?.permissions["FullDiskAccess"]
                if let fdaState = fullDiskAccessState {
                    if fdaState == "granted" {
                        fdaHint = "Optional Full Disk Access is granted for read-only TCC inspection ('janus tcc inspect' / 'janus tcc orphans')."
                    } else {
                        fdaHint = "Optional Full Disk Access is '\(fdaState)'; grant it in System Settings -> Privacy & Security -> Full Disk Access to enable read-only 'janus tcc inspect' and 'janus tcc orphans'."
                    }
                }
                if let perms = report.readiness?.permissions {
                    for (service, state) in perms.sorted(by: { $0.key < $1.key })
                    where state != "granted" && state != "per_target" {
                        if service == "FullDiskAccess" {
                            remediation.append("Optional permission 'FullDiskAccess' is '\(state)'. Grant it in System Settings -> Privacy & Security -> Full Disk Access if using read-only 'janus tcc inspect|orphans'.")
                        } else {
                            remediation.append("Permission '\(service)' is '\(state)'. Grant it in System Settings -> Privacy & Security (or JanusHost Settings).")
                        }
                    }
                }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let respData = try? encoder.encode(clientResp.response),
               let decodedObj = try? JSONSerialization.jsonObject(with: respData) {
                healthObj = decodedObj
            }
            if !hostHealthy {
                hostError = clientResp.response.error
            } else {
                let statusReq = JanusRequest(
                    operation: JanusOperation.elevationStatus,
                    deadlineMs: timeoutMs,
                    attributionToken: attributionToken
                )
                if let statusResp = try? UnixSocketClient.send(
                    request: statusReq,
                    socketPath: socketPath,
                    timeoutMs: timeoutMs
                ),
                   statusResp.response.ok,
                   case .elevationStatus(let status) = statusResp.response.payload {
                    totpEnrolled = status.totpEnrolled
                    activeElevationLeases = status.activeLeases.count
                    if let statusData = try? encoder.encode(status),
                       let statusJSON = try? JSONSerialization.jsonObject(with: statusData) as? [String: Any] {
                        elevationObj = statusJSON
                    }
                }
            }
        } catch let janusErr as JanusError {
            hostError = janusErr
            if socketPresent {
                remediation.append("Host at \"\(socketPath)\" did not respond (\(janusErr.detailCode ?? janusErr.code.rawValue)). Restart JanusHost (open -a JanusHost).")
            }
        } catch {
            hostError = JanusError(code: .internalError, detailCode: "cli_exception")
            if socketPresent {
                remediation.append("Failed to query host at \"\(socketPath)\". Restart JanusHost (open -a JanusHost).")
            }
        }

        remediation.append(contentsOf: AllowlistCLI.remediationHints(for: allowlistInspection))

        let overallOK = hostReachable && hostHealthy && allowlistInspection.valid
        var report: [String: Any] = [
            "ok": overallOK,
            "socketPath": socketPath,
            "socketPresent": socketPresent,
            "socketConnected": hostReachable,
            "targetIds": hostTargetIds,
            "totpEnrolled": totpEnrolled,
            "activeElevationLeases": activeElevationLeases,
            "allowlist": allowlistInspection.toJSONObject(),
            "remediation": remediation,
        ]
        if let fullDiskAccessState {
            report["fullDiskAccess"] = fullDiskAccessState
        }
        if let fdaHint {
            report["fdaHint"] = fdaHint
        }
        if let elevationObj {
            report["elevationStatus"] = elevationObj
        }
        if let healthObj {
            report["health"] = healthObj
        }
        if let hostError {
            report["error"] = [
                "code": hostError.code.rawValue,
                "retryable": hostError.retryable,
                "detailCode": hostError.detailCode ?? "unknown",
            ]
        }

        emitRawJSON(report)
        if overallOK {
            exit(0)
        }
        if let hostError {
            exit(hostError.code.cliExitCode)
        }
        exit(allowlistInspection.error?.code.cliExitCode ?? 1)
    }

    // MARK: - Usage Text

    private static func printTopLevelUsage() {
        print("""
        Usage: janus <subcommand> [options]

        Subcommands:
          version       Print CLI and wire protocol version JSON
          health        Query host health, readiness, and allowlisted targetIds
          capabilities  List statically compiled host capabilities
          call          Invoke a capability operation on an allowlisted target
          allowlist     Initialize, add targets to, or validate a 0600 allowlist
          tcc           Inspect TCC databases, list orphans, or reset a single bundle ID
          elevate       Manage TOTP step-up elevation leases (grant, status, revoke)
          doctor        Diagnose host socket, health, FDA/TOTP readiness, and allowlist

        Run 'janus <subcommand> --help' for subcommand options.
        """)
        fflush(stdout)
    }

    private static func printCallUsage() {
        print("""
        Usage: janus call <operation> [options]

        Operations:
          test_window.title, ax.tree, windows.list, capture, apple_events.query,
          workspace.read, workspace.write, workspace.list, workspace.stat, input.send,
          tcc.inspect, tcc.orphans, tcc.reset, elevation.grant, elevation.status, elevation.revoke

        Options:
          --target <id>                  Allowlisted target ID (discover via 'janus health')
          --out <path>                   Save captured PNG atomically (0600, capture only)
          --max-depth <n>                Max AX tree depth (1..8)
          --max-nodes <n>                Max AX tree nodes (1..128)
          --expected-generation <token>  Launch generation fence token
          --query-id <id>                apple_events.query ID
          --path <rel>                   Relative path inside workspace root
          --root <dir>                   Allowlisted workspace root selector
          --content-base64 <b64>         Base64 content for workspace.write
          --action <act>                 input.send action: click | scroll | key | text
          --x <num> --y <num>            Coordinates for input.send click
          --button <left|right>          Mouse button for input.send click
          --delta-x <n> --delta-y <n>    Scroll deltas (-1000..1000) for input.send scroll
          --key-code <n> | --key <name>  Virtual key code or named key for input.send key
          --modifiers <csv>              Modifiers (command,shift,option,control)
          --text <str>                   Text payload for input.send text
          --service <svc>                Allowlisted kTCCService* identifier (tcc.reset)
          --bundle-id <id>               Single-target bundle ID (tcc.reset)
          --lease <id>                   Elevation lease ID (tcc.reset, elevation.revoke)
          --scope <scope>                Elevation scope (elevation.grant, default tcc.reset)
          --duration <60..900>           Elevation duration in seconds (elevation.grant)
          --totp-env <VAR>               Read 6-digit TOTP code from env var (never --totp)
          --socket <path>                Override host AF_UNIX socket path
          --timeout-ms <ms>              Request deadline in ms (1..5000)
          --attribution-token-env <ENV>  Read optional attribution token from ENV
          -h, --help                     Show this help message
        """)
        fflush(stdout)
    }

    private static func printAllowlistUsage() {
        print("""
        Usage: janus allowlist <action> [options]

        Actions:
          init    Create a 0600 starter allowlist JSON file
          add     Add an allowlisted target entry and validate via AllowlistLoader
          check   Verify existence, 0600 mode, non-symlink, and schema validity

        Run 'janus allowlist <init|add|check> --help' for action options.
        """)
        fflush(stdout)
    }

    private static func printTCCUsage() {
        print("""
        Usage: janus tcc <action> [options]

        Actions:
          inspect   Read-only inspection of user/system TCC databases (requires FDA)
          orphans   List orphan, signature_drift, and adhoc_ephemeral TCC entries
          reset     Reset a single bundle ID for an allowlisted kTCCService*

        Run 'janus tcc <inspect|orphans|reset> --help' for action options.
        """)
        fflush(stdout)
    }

    private static func printElevateUsage() {
        print("""
        Usage: janus elevate <action> [options]

        Actions:
          grant     Grant a scoped elevation lease (60..900s) using --totp-env <VAR>
          status    Inspect TOTP enrollment, lockout state, and active leases
          revoke    Revoke a specific --lease <id> or all active elevation leases

        Run 'janus elevate <grant|status|revoke> --help' for action options.
        """)
        fflush(stdout)
    }

    private static func printDoctorUsage() {
        print("""
        Usage: janus doctor [options]

        Options:
          --socket <path>                Override host AF_UNIX socket path
          --allowlist <path>             Override allowlist JSON path
          --timeout-ms <ms>              Host health deadline in ms (1..5000)
          --attribution-token-env <ENV>  Read optional attribution token from ENV
          -h, --help                     Show this help message
        """)
        fflush(stdout)
    }

    // MARK: - Option Parsing Helpers

    private static let commonRPCValueFlags: Set<String> = [
        "--socket", "--timeout-ms", "--attribution-token-env",
    ]

    private static let tccResetValueFlags: Set<String> = commonRPCValueFlags.union([
        "--service", "--bundle-id", "--lease", "--totp-env",
    ])

    private static let elevateGrantValueFlags: Set<String> = commonRPCValueFlags.union([
        "--scope", "--duration", "--totp-env",
    ])

    private static let elevateRevokeValueFlags: Set<String> = commonRPCValueFlags.union([
        "--lease",
    ])

    private static let doctorValueFlags: Set<String> = [
        "--socket", "--allowlist", "--timeout-ms", "--attribution-token-env",
    ]

    private static let callValueFlags: Set<String> = [
        "--target", "--out", "--max-depth", "--max-nodes", "--expected-generation",
        "--query-id", "--path", "--root", "--content-base64", "--action",
        "--x", "--y", "--button", "--delta-x", "--delta-y", "--key-code",
        "--key", "--modifiers", "--text", "--service", "--bundle-id", "--lease",
        "--scope", "--duration", "--totp-env", "--socket", "--timeout-ms",
        "--attribution-token-env",
    ]

    private static func hasHelpFlag(in args: [String], valueFlags: Set<String>) -> Bool {
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "-h" || arg == "--help" {
                return true
            }
            if valueFlags.contains(arg) {
                i += 2
                continue
            }
            i += 1
        }
        return false
    }

    private static func optionalFlagValue(_ flag: String, in args: [String], operation: String) throws -> String? {
        guard let idx = args.firstIndex(of: flag) else {
            return nil
        }
        guard idx + 1 < args.count else {
            throw JanusError(code: .invalidRequest, detailCode: "missing_flag_value")
        }
        return args[idx + 1]
    }

    private static func allFlagValues(_ flag: String, in args: [String]) throws -> [String] {
        var values: [String] = []
        var i = 0
        while i < args.count {
            if args[i] == flag {
                guard i + 1 < args.count else {
                    throw JanusError(code: .invalidRequest, detailCode: "missing_flag_value")
                }
                values.append(args[i + 1])
                i += 2
                continue
            }
            i += 1
        }
        return values
    }

    private static func resolveAttributionToken(in args: [String], operation: String) -> String? {
        guard let idx = args.firstIndex(of: "--attribution-token-env") else {
            return nil
        }
        guard idx + 1 < args.count else {
            emitJSONError(
                operation: operation,
                error: JanusError(code: .invalidRequest, detailCode: "missing_attribution_token_env")
            )
            exit(JanusErrorCode.invalidRequest.cliExitCode)
        }
        let envVarName = args[idx + 1]
        guard !envVarName.isEmpty,
              let value = ProcessInfo.processInfo.environment[envVarName],
              !value.isEmpty else {
            emitJSONError(
                operation: operation,
                error: JanusError(code: .invalidRequest, detailCode: "missing_attribution_token_env")
            )
            exit(JanusErrorCode.invalidRequest.cliExitCode)
        }
        return value
    }

    private static func parseTimeout(in args: [String], operation: String) throws -> Int {
        guard let raw = try optionalFlagValue("--timeout-ms", in: args, operation: operation),
              let val = Int(raw) else {
            return JanusProtocolConstants.defaultDeadlineMs
        }
        return max(1, min(val, JanusProtocolConstants.maxDeadlineMs))
    }

    private static func emitResponse(_ response: JanusResponse) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(response), let line = String(data: data, encoding: .utf8) {
            print(line)
            fflush(stdout)
        }
    }

    private static func emitResponseWithExtras(_ response: JanusResponse, extras: [String: Any]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(response),
           var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for (k, v) in extras {
                obj[k] = v
            }
            emitRawJSON(obj)
        } else {
            emitResponse(response)
        }
    }

    private static func emitJSONError(operation: String, error: JanusError) {
        let resp = JanusResponse.failure(
            requestId: "cli",
            operation: operation,
            error: error
        )
        emitResponse(resp)
    }

    private static func emitCLIValidationError(operation: String, error validationErr: CLIValidationError) {
        let resp = JanusResponse.failure(
            requestId: "cli",
            operation: operation,
            error: validationErr.error
        )
        if let message = validationErr.message, !message.isEmpty {
            emitResponseWithExtras(resp, extras: ["message": message])
        } else {
            emitResponse(resp)
        }
    }

    private static func emitRawJSON(_ obj: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
           let line = String(data: data, encoding: .utf8) {
            print(line)
            fflush(stdout)
        }
    }
}

JanusCLI.main()
