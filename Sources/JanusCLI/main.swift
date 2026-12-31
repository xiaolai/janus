import Darwin
import Foundation
import JanusProtocol
import JanusTransport

/// Thin fail-closed JSON CLI adapter (`janus`).
/// Links ONLY `JanusProtocol` and `JanusTransport` (zero GUI/TCC frameworks).
private enum JanusCLI {
    static let version = "0.1.0"

    static func main() -> Never {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcommand = args.first else {
            emitJSONError(
                operation: "cli",
                error: JanusError(code: .invalidRequest, detailCode: "missing_subcommand")
            )
            exit(JanusErrorCode.invalidRequest.cliExitCode)
        }

        let rest = Array(args.dropFirst())
        switch subcommand {
        case "version":
            emitRawJSON([
                "ok": true,
                "name": "janus",
                "version": version,
                "wireVersion": JanusProtocolConstants.wireVersion,
            ])
            exit(0)

        case "health":
            runRPC(operation: JanusOperation.health, args: rest, params: nil)

        case "capabilities":
            runRPC(operation: JanusOperation.capabilitiesList, args: rest, params: nil)

        case "call":
            guard let op = rest.first, !op.hasPrefix("-") else {
                emitJSONError(
                    operation: "call",
                    error: JanusError(code: .invalidRequest, detailCode: "missing_operation")
                )
                exit(JanusErrorCode.invalidRequest.cliExitCode)
            }
            let callArgs = Array(rest.dropFirst())
            var params: [String: String] = [:]
            if let target = optionValue("--target", in: callArgs) {
                params["target"] = target
            }
            if let maxDepth = optionValue("--max-depth", in: callArgs) {
                params["maxDepth"] = maxDepth
            }
            if let maxNodes = optionValue("--max-nodes", in: callArgs) {
                params["maxNodes"] = maxNodes
            }
            if let gen = optionValue("--expected-generation", in: callArgs) {
                params["expectedGeneration"] = gen
            }
            runRPC(
                operation: op,
                args: callArgs,
                params: params.isEmpty ? nil : params,
                expectFDIfCapture: op == JanusOperation.capture
            )

        case "doctor":
            let socketPath = optionValue("--socket", in: rest) ?? JanusSocketPath.defaultPath
            let timeoutMs = parseTimeout(in: rest)
            let socketPresent = UnixSocketClient.isSocketPresent(at: socketPath)
            let request = JanusRequest(
                operation: JanusOperation.health,
                deadlineMs: timeoutMs
            )
            do {
                let clientResp = try UnixSocketClient.send(
                    request: request,
                    socketPath: socketPath,
                    timeoutMs: timeoutMs
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                if let respData = try? encoder.encode(clientResp.response),
                   let respObj = try? JSONSerialization.jsonObject(with: respData) {
                    emitRawJSON([
                        "ok": clientResp.response.ok,
                        "socketPath": socketPath,
                        "socketPresent": socketPresent,
                        "health": respObj,
                    ])
                } else {
                    emitResponse(clientResp.response)
                }
                if clientResp.response.ok {
                    exit(0)
                }
                exit(clientResp.response.error?.code.cliExitCode ?? 1)
            } catch let janusErr as JanusError {
                emitRawJSON([
                    "ok": false,
                    "socketPath": socketPath,
                    "socketPresent": socketPresent,
                    "error": [
                        "code": janusErr.code.rawValue,
                        "retryable": janusErr.retryable,
                        "detailCode": janusErr.detailCode ?? "unknown",
                    ],
                ])
                exit(janusErr.code.cliExitCode)
            } catch {
                emitJSONError(
                    operation: "doctor",
                    error: JanusError(code: .internalError, detailCode: "cli_exception")
                )
                exit(JanusErrorCode.internalError.cliExitCode)
            }

        default:
            emitJSONError(
                operation: subcommand,
                error: JanusError(code: .invalidRequest, detailCode: "unknown_subcommand")
            )
            exit(JanusErrorCode.invalidRequest.cliExitCode)
        }
    }

    private static func runRPC(
        operation: String,
        args: [String],
        params: [String: String]?,
        expectFDIfCapture: Bool = false
    ) -> Never {
        let socketPath = optionValue("--socket", in: args) ?? JanusSocketPath.defaultPath
        let timeoutMs = parseTimeout(in: args)
        let request = JanusRequest(
            operation: operation,
            deadlineMs: timeoutMs,
            params: params
        )
        do {
            let clientResp = try UnixSocketClient.send(
                request: request,
                socketPath: socketPath,
                timeoutMs: timeoutMs,
                expectFDIfCapture: expectFDIfCapture
            )
            if let fd = clientResp.receivedFD, fd >= 0 {
                // Close received FD immediately in CLI metadata mode (never dump raw PNG bytes into JSON stdout).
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

    private static func optionValue(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else {
            return nil
        }
        return args[idx + 1]
    }

    private static func parseTimeout(in args: [String]) -> Int {
        guard let raw = optionValue("--timeout-ms", in: args), let val = Int(raw) else {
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

    private static func emitJSONError(operation: String, error: JanusError) {
        let resp = JanusResponse.failure(
            requestId: "cli",
            operation: operation,
            error: error
        )
        emitResponse(resp)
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
