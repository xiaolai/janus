import Darwin
import Foundation
import JanusLauncherCore
import JanusProtocol

/// Standalone Class-2 companion CLI (`janus-launcher`).
/// Strictly separate from `JanusHost.app` (`JAN-W09`); links zero GUI/TCC frameworks.
private enum JanusLauncherCLI {
    static func main() -> Never {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcommand = args.first else {
            emitResult(LauncherResult.failure(code: .invalidRequest, detailCode: "missing_subcommand"))
            exit(2)
        }

        switch subcommand {
        case "-h", "--help":
            print("Usage: janus-launcher <version | list --allowlist <path> | check --allowlist <path> | run --allowlist <path> --entry <id> [--timeout-ms <ms>] [--launchd-mode] [-- <args...>]>")
            fflush(stdout)
            exit(0)

        case "version":
            emitRawJSON([
                "ok": true,
                "name": "janus-launcher",
                "version": JanusVersion.current,
            ])
            exit(0)

        case "list":
            let optionArgs = Array(args.dropFirst())
            guard let allowlistPath = optionValue("--allowlist", in: optionArgs) else {
                emitResult(LauncherListResult(
                    ok: false,
                    errorCode: LauncherErrorCode.invalidRequest.rawValue,
                    detailCode: "missing_required_flags"
                ))
                exit(2)
            }
            let engine = LauncherEngine()
            let result = engine.listAllowlist(at: allowlistPath)
            emitResult(result)
            exit(result.ok ? 0 : 1)

        case "check":
            let optionArgs = Array(args.dropFirst())
            guard let allowlistPath = optionValue("--allowlist", in: optionArgs) else {
                emitResult(LauncherCheckResult(
                    ok: false,
                    errorCode: LauncherErrorCode.invalidRequest.rawValue,
                    detailCode: "missing_required_flags"
                ))
                exit(2)
            }
            let engine = LauncherEngine()
            let result = engine.checkAllowlist(at: allowlistPath)
            emitResult(result)
            if result.ok {
                exit(0)
            }
            exit(result.errorCode == LauncherErrorCode.policyDenied.rawValue ? 10 : 1)

        case "run":
            let rest = Array(args.dropFirst())
            let optionArgs: [String]
            let childArgs: [String]
            if let dashDash = rest.firstIndex(of: "--") {
                optionArgs = Array(rest[..<dashDash])
                childArgs = Array(rest[(dashDash + 1)...])
            } else {
                optionArgs = rest
                childArgs = []
            }

            guard let allowlistPath = optionValue("--allowlist", in: optionArgs),
                  let entryID = optionValue("--entry", in: optionArgs) else {
                emitResult(LauncherResult.failure(code: .invalidRequest, detailCode: "missing_required_flags"))
                exit(2)
            }
            let launchdMode = optionArgs.contains("--launchd-mode")
            let timeoutMs: Int
            if let rawTimeout = optionValue("--timeout-ms", in: optionArgs) {
                guard let parsed = Int(rawTimeout),
                      parsed >= 0,
                      parsed <= 60_000,
                      (parsed >= 1 || launchdMode) else {
                    emitResult(LauncherResult.failure(entryId: entryID, code: .invalidRequest, detailCode: "invalid_timeout_ms"))
                    exit(2)
                }
                timeoutMs = parsed
            } else {
                timeoutMs = 5_000
            }

            let engine = LauncherEngine()
            let result = engine.run(
                allowlistPath: allowlistPath,
                entryID: entryID,
                args: childArgs,
                timeoutMs: timeoutMs,
                launchdMode: launchdMode
            )
            emitResult(result)
            if result.ok {
                exit(0)
            }
            if result.timedOut {
                exit(15)
            }
            switch result.errorCode {
            case LauncherErrorCode.invalidRequest.rawValue: exit(2)
            case LauncherErrorCode.policyDenied.rawValue: exit(10)
            case LauncherErrorCode.invalidParentAttribution.rawValue: exit(77)
            default: exit(1)
            }

        default:
            emitResult(LauncherResult.failure(code: .invalidRequest, detailCode: "unknown_subcommand"))
            exit(2)
        }
    }

    private static func optionValue(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else {
            return nil
        }
        return args[idx + 1]
    }

    private static func emitResult<T: Encodable>(_ result: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(result), let line = String(data: data, encoding: .utf8) {
            print(line)
            fflush(stdout)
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

JanusLauncherCLI.main()
