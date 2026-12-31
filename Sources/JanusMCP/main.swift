import CoreFoundation
import Darwin
import Foundation
import JanusProtocol
import JanusTransport

/// Thin MCP `2025-11-25` stdio JSON-RPC 2.0 adapter (`janus-mcp`).
/// Links ONLY `JanusProtocol` and `JanusTransport` (zero GUI/TCC frameworks).
private enum JanusMCPServer {
    static let protocolVersion = "2025-11-25"
    static let serverName = "janus-mcp"
    static let serverVersion = JanusVersion.current
    static let maxLineBytes = JanusProtocolConstants.maxFrameBytes // 1 MiB
    static let maxCaptureImageBytes = 8 * 1024 * 1024 // 8 MiB
    static let maxToolsListProbeTimeoutMs = 1_500

    enum CLIAction {
        case help
        case invalidConfig(String)
        case run(Config)
    }

    struct Config {
        let socketPath: String
        let timeoutMs: Int
        let attributionToken: String?

        static func parse(arguments: [String]) -> CLIAction {
            var socketPath = JanusSocketPath.defaultPath
            var timeoutMs = JanusProtocolConstants.defaultDeadlineMs
            var attributionTokenEnv: String?
            var i = 1
            while i < arguments.count {
                switch arguments[i] {
                case "-h", "--help":
                    return .help
                case "--socket":
                    guard i + 1 < arguments.count else {
                        return .invalidConfig("missing value for --socket")
                    }
                    socketPath = arguments[i + 1]
                    i += 1
                case "--timeout-ms":
                    guard i + 1 < arguments.count, let parsed = Int(arguments[i + 1]) else {
                        return .invalidConfig("invalid value for --timeout-ms")
                    }
                    timeoutMs = max(1, min(parsed, JanusProtocolConstants.maxDeadlineMs))
                    i += 1
                case "--attribution-token-env":
                    guard i + 1 < arguments.count else {
                        return .invalidConfig("missing_attribution_token_env")
                    }
                    attributionTokenEnv = arguments[i + 1]
                    i += 1
                default:
                    break
                }
                i += 1
            }

            var resolvedToken: String?
            if let envVarName = attributionTokenEnv {
                guard !envVarName.isEmpty,
                      let value = ProcessInfo.processInfo.environment[envVarName],
                      !value.isEmpty else {
                    return .invalidConfig("missing_attribution_token_env")
                }
                resolvedToken = value
            }

            return .run(Config(
                socketPath: socketPath,
                timeoutMs: timeoutMs,
                attributionToken: resolvedToken
            ))
        }
    }

    private enum LineReadResult {
        case line(Data)
        case lineTooLong
        case eof
    }

    private final class BoundedStdinReader {
        private let maxBytes: Int
        private var buffer = Data()
        private var reachedEOF = false

        init(maxBytes: Int) {
            self.maxBytes = maxBytes
        }

        func nextLine() -> LineReadResult {
            var lineData = Data()
            var oversized = false
            var chunk = [UInt8](repeating: 0, count: 4096)

            while true {
                if let nlIndex = buffer.firstIndex(of: 0x0A) {
                    let segment = buffer[buffer.startIndex..<nlIndex]
                    buffer.removeSubrange(buffer.startIndex...nlIndex)
                    if oversized || lineData.count + segment.count > maxBytes {
                        return .lineTooLong
                    }
                    lineData.append(segment)
                    if lineData.last == 0x0D {
                        lineData.removeLast()
                    }
                    return .line(lineData)
                }

                if !buffer.isEmpty {
                    if oversized || lineData.count + buffer.count > maxBytes {
                        oversized = true
                        lineData.removeAll(keepingCapacity: false)
                    } else {
                        lineData.append(buffer)
                    }
                    buffer.removeAll(keepingCapacity: true)
                }

                if reachedEOF {
                    if oversized {
                        return .lineTooLong
                    }
                    if lineData.isEmpty {
                        return .eof
                    }
                    if lineData.last == 0x0D {
                        lineData.removeLast()
                    }
                    return .line(lineData)
                }

                let n = read(STDIN_FILENO, &chunk, chunk.count)
                if n > 0 {
                    buffer.append(contentsOf: chunk[0..<n])
                } else if n == 0 {
                    reachedEOF = true
                } else if errno == EINTR {
                    continue
                } else {
                    reachedEOF = true
                }
            }
        }
    }

    static func main() {
        let config: Config
        switch Config.parse(arguments: CommandLine.arguments) {
        case .help:
            print("Usage: janus-mcp [--socket <path>] [--timeout-ms <ms>] [--attribution-token-env <ENV_VAR>]")
            fflush(stdout)
            return
        case .invalidConfig(let detail):
            let errPayload: [String: Any] = [
                "ok": false,
                "error": [
                    "code": JanusErrorCode.invalidRequest.rawValue,
                    "detailCode": detail,
                ],
            ]
            if let data = try? JSONSerialization.data(withJSONObject: errPayload, options: [.sortedKeys]),
               let line = String(data: data, encoding: .utf8) {
                fputs(line + "\n", stderr)
                fflush(stderr)
            }
            exit(JanusErrorCode.invalidRequest.cliExitCode)
        case .run(let parsed):
            config = parsed
        }

        let reader = BoundedStdinReader(maxBytes: maxLineBytes)
        while true {
            let readResult = reader.nextLine()
            let data: Data
            switch readResult {
            case .eof:
                return
            case .lineTooLong:
                writeRPCError(id: NSNull(), code: -32600, message: "Invalid Request: line exceeds 1 MiB")
                continue
            case .line(let rawLine):
                guard let line = String(data: rawLine, encoding: .utf8) else {
                    writeRPCError(id: NSNull(), code: -32700, message: "Parse error")
                    continue
                }
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                data = Data(trimmed.utf8)
            }

            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                writeRPCError(id: NSNull(), code: -32700, message: "Parse error")
                continue
            }

            let idInfo = validateRequestID(in: obj)
            guard let jsonrpc = obj["jsonrpc"] as? String, jsonrpc == "2.0" else {
                let errID = (idInfo.isPresent && idInfo.isValid) ? idInfo.value : NSNull()
                writeRPCError(id: errID, code: -32600, message: "Invalid Request")
                continue
            }
            if idInfo.isPresent && !idInfo.isValid {
                writeRPCError(id: NSNull(), code: -32600, message: "Invalid Request")
                continue
            }
            guard let method = obj["method"] as? String, !method.isEmpty else {
                let errID = idInfo.isPresent ? idInfo.value : NSNull()
                writeRPCError(id: errID, code: -32600, message: "Invalid Request")
                continue
            }

            // Notifications (no `id`) receive no response.
            if !idInfo.isPresent {
                continue
            }
            let requestID = idInfo.value

            let params: [String: Any]
            if let rawParams = obj["params"] {
                guard let dict = rawParams as? [String: Any] else {
                    writeRPCError(id: requestID, code: -32602, message: "Invalid params")
                    continue
                }
                params = dict
            } else {
                params = [:]
            }

            switch method {
            case "initialize":
                writeRPCResult(id: requestID, result: [
                    "protocolVersion": protocolVersion,
                    "capabilities": [
                        "tools": [:] as [String: Any],
                    ],
                    "serverInfo": [
                        "name": serverName,
                        "version": serverVersion,
                    ],
                ])

            case "ping":
                writeRPCResult(id: requestID, result: [:] as [String: Any])

            case "tools/list":
                let listResult = buildToolsList(config: config)
                writeRPCResult(id: requestID, result: [
                    "tools": listResult.tools,
                    "hostOnline": listResult.hostOnline,
                ])

            case "tools/call":
                handleToolCall(id: requestID, params: params, config: config)

            default:
                writeRPCError(id: requestID, code: -32601, message: "Method not found: \(method)")
            }
        }
    }

    private static func isBoolean(_ value: Any) -> Bool {
        CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
    }

    private static func validateRequestID(in obj: [String: Any]) -> (isPresent: Bool, isValid: Bool, value: Any) {
        guard let rawID = obj["id"] else {
            return (false, true, NSNull())
        }
        if rawID is String {
            return (true, true, rawID)
        }
        if let num = rawID as? NSNumber, !isBoolean(num) {
            return (true, true, num)
        }
        return (true, false, NSNull())
    }

    private static func parseStrictInt(_ value: Any) -> Int? {
        guard let num = value as? NSNumber, !isBoolean(num) else {
            return nil
        }
        if CFNumberIsFloatType(num as CFNumber) {
            return nil
        }
        return Int(exactly: num.int64Value)
    }

    private static func parseFiniteNumberString(_ value: Any) -> String? {
        guard let num = value as? NSNumber, !isBoolean(num) else {
            return nil
        }
        let doubleVal = num.doubleValue
        guard doubleVal.isFinite else {
            return nil
        }
        return String(doubleVal)
    }

    private static func allowedArgumentKeys(for toolName: String) -> Set<String> {
        switch toolName {
        case JanusOperation.health, JanusOperation.capabilitiesList:
            return []
        case JanusOperation.testWindowTitle, JanusOperation.capture, JanusOperation.windowsList:
            return ["target", "timeoutMs", "expectedGeneration"]
        case JanusOperation.axTree:
            return ["target", "timeoutMs", "expectedGeneration", "maxDepth", "maxNodes"]
        case JanusOperation.appleEventsQuery:
            return ["target", "timeoutMs", "queryId"]
        case JanusOperation.workspaceRead, JanusOperation.workspaceList, JanusOperation.workspaceStat:
            return ["target", "timeoutMs", "path", "root"]
        case JanusOperation.workspaceWrite:
            return ["target", "timeoutMs", "path", "root", "contentBase64"]
        case JanusOperation.inputSend:
            return [
                "target", "timeoutMs", "action",
                "x", "y", "button",
                "deltaX", "deltaY",
                "keyCode", "key", "modifiers", "text",
            ]
        case JanusOperation.tccInspect, JanusOperation.tccOrphans, JanusOperation.elevationStatus:
            return ["timeoutMs"]
        case JanusOperation.tccReset:
            return ["timeoutMs", "service", "bundleId", "leaseId", "totp"]
        case JanusOperation.elevationGrant:
            return ["timeoutMs", "scope", "durationSeconds", "totp"]
        case JanusOperation.elevationRevoke:
            return ["timeoutMs", "leaseId"]
        default:
            return []
        }
    }

    private static func buildToolsList(config: Config) -> (tools: [[String: Any]], hostOnline: Bool) {
        let probeTimeoutMs = min(config.timeoutMs, maxToolsListProbeTimeoutMs)
        let req = JanusRequest(
            operation: JanusOperation.capabilitiesList,
            deadlineMs: probeTimeoutMs,
            attributionToken: config.attributionToken
        )

        let capDescriptors: [CapabilityDescriptor]
        let hostOnline: Bool
        if let resp = try? UnixSocketClient.send(
            request: req,
            socketPath: config.socketPath,
            timeoutMs: probeTimeoutMs
        ),
           resp.response.ok,
           case .capabilities(let list) = resp.response.payload {
            capDescriptors = list
            hostOnline = true
        } else {
            hostOnline = false
            // Expose canonical descriptors when host is offline; calls fail closed with HOST_UNAVAILABLE.
            capDescriptors = [
                CapabilityDescriptor(name: JanusOperation.testWindowTitle, requiredService: "Accessibility", readOnly: true, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
                CapabilityDescriptor(name: JanusOperation.axTree, requiredService: "Accessibility", readOnly: true, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
                CapabilityDescriptor(name: JanusOperation.windowsList, requiredService: "ScreenCapture", readOnly: true, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
                CapabilityDescriptor(name: JanusOperation.capture, requiredService: "ScreenCapture", readOnly: true, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
                CapabilityDescriptor(name: JanusOperation.appleEventsQuery, requiredService: "Automation", readOnly: true, maxDeadlineMs: 4_000),
                CapabilityDescriptor(name: JanusOperation.workspaceRead, requiredService: nil, readOnly: true, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
                CapabilityDescriptor(name: JanusOperation.workspaceWrite, requiredService: nil, readOnly: false, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
                CapabilityDescriptor(name: JanusOperation.workspaceList, requiredService: nil, readOnly: true, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
                CapabilityDescriptor(name: JanusOperation.workspaceStat, requiredService: nil, readOnly: true, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
                CapabilityDescriptor(name: JanusOperation.inputSend, requiredService: "PostEvent", readOnly: false, maxDeadlineMs: 2_000),
                CapabilityDescriptor(name: JanusOperation.tccInspect, requiredService: "FullDiskAccess", readOnly: true, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
                CapabilityDescriptor(name: JanusOperation.tccOrphans, requiredService: "FullDiskAccess", readOnly: true, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
                CapabilityDescriptor(name: JanusOperation.tccReset, requiredService: nil, readOnly: false, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
                CapabilityDescriptor(name: JanusOperation.elevationGrant, requiredService: nil, readOnly: false, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
                CapabilityDescriptor(name: JanusOperation.elevationStatus, requiredService: nil, readOnly: true, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
                CapabilityDescriptor(name: JanusOperation.elevationRevoke, requiredService: nil, readOnly: false, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
            ]
        }

        var tools: [[String: Any]] = [
            toolDefinition(
                name: JanusOperation.health,
                description: "Inspect Janus host health, open circuit breakers, readiness report, and allowlisted targetIds.",
                properties: [:],
                required: [],
                hostOnline: hostOnline
            ),
            toolDefinition(
                name: JanusOperation.capabilitiesList,
                description: "List statically compiled capabilities exposed by the Janus host.",
                properties: [:],
                required: [],
                hostOnline: hostOnline
            ),
        ]

        for desc in capDescriptors {
            let isHostScoped = JanusOperation.hostScopedOperations.contains(desc.name)
            var props: [String: Any] = [
                "timeoutMs": [
                    "type": "integer",
                    "description": "Bounded request deadline in ms (1..\(desc.maxDeadlineMs)).",
                ],
            ]
            var required: [String] = []
            if !isHostScoped {
                props["target"] = [
                    "type": "string",
                    "description": "Allowlisted target ID (call 'health' to inspect available targetIds).",
                ]
                required.append("target")
            }
            switch desc.name {
            case JanusOperation.axTree:
                props["maxDepth"] = ["type": "integer", "description": "Maximum tree depth (1..8)."]
                props["maxNodes"] = ["type": "integer", "description": "Maximum nodes returned (1..128)."]
                props["expectedGeneration"] = ["type": "string", "description": "Optional launch generation fence token."]
            case JanusOperation.testWindowTitle, JanusOperation.capture, JanusOperation.windowsList:
                props["expectedGeneration"] = ["type": "string", "description": "Optional launch generation fence token."]
            case JanusOperation.appleEventsQuery:
                props["queryId"] = [
                    "type": "string",
                    "description": "Fixed read-only query ID (frontmost_window_count, document_count, running_state).",
                    "enum": ["frontmost_window_count", "document_count", "running_state"],
                ]
                required.append("queryId")
            case JanusOperation.workspaceRead:
                props["path"] = ["type": "string", "description": "Relative path inside an allowlisted workspace root."]
                props["root"] = ["type": "string", "description": "Optional allowlisted workspace root selector."]
                required.append("path")
            case JanusOperation.workspaceWrite:
                props["path"] = ["type": "string", "description": "Relative path inside an allowlisted workspace root."]
                props["root"] = ["type": "string", "description": "Optional allowlisted workspace root selector."]
                props["contentBase64"] = ["type": "string", "description": "Base64-encoded file contents (max 256 KiB decoded)."]
                required.append(contentsOf: ["path", "contentBase64"])
            case JanusOperation.workspaceList:
                props["path"] = ["type": "string", "description": "Optional relative directory path inside an allowlisted workspace root (defaults to root)."]
                props["root"] = ["type": "string", "description": "Optional allowlisted workspace root selector."]
            case JanusOperation.workspaceStat:
                props["path"] = ["type": "string", "description": "Relative path inside an allowlisted workspace root."]
                props["root"] = ["type": "string", "description": "Optional allowlisted workspace root selector."]
                required.append("path")
            case JanusOperation.inputSend:
                props["action"] = [
                    "type": "string",
                    "description": "Synthetic input action (click, scroll, key, text).",
                    "enum": ["click", "scroll", "key", "text"],
                ]
                props["x"] = ["type": "number", "description": "Finite X coordinate (0..16384) for click."]
                props["y"] = ["type": "number", "description": "Finite Y coordinate (0..16384) for click."]
                props["button"] = [
                    "type": "string",
                    "description": "Mouse button (left, right) for click.",
                    "enum": ["left", "right"],
                ]
                props["deltaX"] = ["type": "integer", "description": "Horizontal scroll delta (-1000..1000) for scroll."]
                props["deltaY"] = ["type": "integer", "description": "Vertical scroll delta (-1000..1000) for scroll."]
                props["keyCode"] = ["type": "integer", "description": "Virtual key code (0..127) for key."]
                props["key"] = [
                    "type": "string",
                    "description": "Named key for key action.",
                    "enum": ["return", "escape", "tab", "space", "delete", "up", "down", "left", "right"],
                ]
                props["modifiers"] = ["type": "string", "description": "Comma-separated modifiers (command,shift,option,control)."]
                props["text"] = ["type": "string", "description": "Text string (<= 256 scalars, no control chars)."]
                required.append("action")
            case JanusOperation.tccReset:
                props["service"] = ["type": "string", "description": "Allowlisted kTCCService* identifier (e.g. kTCCServiceAccessibility)."]
                props["bundleId"] = ["type": "string", "description": "Single-target bundle identifier (e.g. com.example.App) or path-only client."]
                props["leaseId"] = ["type": "string", "description": "Optional active elevation lease ID (obtained from elevation.grant)."]
                props["totp"] = ["type": "string", "description": "Optional 6-digit RFC 6238 TOTP step-up code (prefer leaseId when an elevation lease is active)."]
                required.append(contentsOf: ["service", "bundleId"])
            case JanusOperation.elevationGrant:
                props["scope"] = [
                    "type": "string",
                    "description": "Elevation scope (defaults to tcc.reset).",
                    "enum": ["tcc.reset"],
                ]
                props["durationSeconds"] = ["type": "integer", "description": "Lease duration in seconds (60..900, default 300)."]
                props["totp"] = ["type": "string", "description": "6-digit RFC 6238 TOTP step-up code."]
                required.append("totp")
            case JanusOperation.elevationRevoke:
                props["leaseId"] = ["type": "string", "description": "Optional elevation lease ID to revoke (omit to revoke all active leases)."]
            default:
                break
            }
            let modeLabel = desc.readOnly ? "Read-only" : "Scoped"
            let description: String
            if isHostScoped {
                description = "\(modeLabel) host-scoped Janus capability '\(desc.name)' (requires \(desc.requiredService ?? "none"))."
            } else {
                description = "\(modeLabel) Janus capability '\(desc.name)' (requires \(desc.requiredService ?? "none")). Discover targets via 'health' (targetIds)."
            }
            tools.append(toolDefinition(
                name: desc.name,
                description: description,
                properties: props,
                required: required,
                hostOnline: hostOnline
            ))
        }
        return (tools, hostOnline)
    }

    private static func toolDefinition(
        name: String,
        description: String,
        properties: [String: Any],
        required: [String],
        hostOnline: Bool
    ) -> [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": [
                "type": "object",
                "properties": properties,
                "required": required,
                "additionalProperties": false,
            ],
            "_meta": [
                "hostOnline": hostOnline,
            ],
        ]
    }

    private static func handleToolCall(id: Any, params: [String: Any], config: Config) {
        guard let toolName = params["name"] as? String, !toolName.isEmpty else {
            writeRPCError(id: id, code: -32602, message: "Missing tool name")
            return
        }
        guard JanusOperation.allKnown.contains(toolName) else {
            writeRPCError(id: id, code: -32602, message: "Unknown tool")
            return
        }

        let args: [String: Any]
        if let rawArgs = params["arguments"] {
            guard let dict = rawArgs as? [String: Any] else {
                writeRPCError(id: id, code: -32602, message: "Invalid arguments")
                return
            }
            args = dict
        } else {
            args = [:]
        }

        if toolName == JanusOperation.elevationRevoke {
            for key in ["leaseId", "lease"] {
                if let rawVal = args[key] {
                    guard !isBoolean(rawVal), let strVal = rawVal as? String,
                          !strVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        writeRPCError(id: id, code: -32602, message: "Invalid argument: invalid_lease_id")
                        return
                    }
                }
            }
        }

        let allowedKeys = allowedArgumentKeys(for: toolName)
        for key in args.keys where !allowedKeys.contains(key) {
            writeRPCError(id: id, code: -32602, message: "Unknown argument: \(key)")
            return
        }

        var reqParams: [String: String] = [:]
        if let rawTarget = args["target"] {
            guard !isBoolean(rawTarget), let target = rawTarget as? String else {
                writeRPCError(id: id, code: -32602, message: "Invalid argument: target")
                return
            }
            reqParams["target"] = target
        }
        for intKey in ["maxDepth", "maxNodes", "keyCode", "deltaX", "deltaY", "durationSeconds"] {
            if let rawVal = args[intKey] {
                guard let parsedInt = parseStrictInt(rawVal) else {
                    writeRPCError(id: id, code: -32602, message: "Invalid argument: \(intKey)")
                    return
                }
                reqParams[intKey] = String(parsedInt)
            }
        }
        for stringKey in ["expectedGeneration", "queryId", "path", "root", "contentBase64", "action", "button", "key", "modifiers", "text", "service", "bundleId", "leaseId", "scope"] {
            if let rawVal = args[stringKey] {
                guard !isBoolean(rawVal), let strVal = rawVal as? String else {
                    writeRPCError(id: id, code: -32602, message: "Invalid argument: \(stringKey)")
                    return
                }
                reqParams[stringKey] = strVal
            }
        }
        if let rawTOTP = args["totp"] {
            guard !isBoolean(rawTOTP), let totpStr = rawTOTP as? String else {
                writeRPCError(id: id, code: -32602, message: "Invalid argument: totp")
                return
            }
            let trimmedTOTP = totpStr.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTOTP.isEmpty else {
                writeRPCError(id: id, code: -32602, message: "Invalid argument: totp")
                return
            }
            reqParams["totp"] = trimmedTOTP
        }
        for numKey in ["x", "y"] {
            if let rawVal = args[numKey] {
                guard let numStr = parseFiniteNumberString(rawVal) else {
                    writeRPCError(id: id, code: -32602, message: "Invalid argument: \(numKey)")
                    return
                }
                reqParams[numKey] = numStr
            }
        }

        switch toolName {
        case JanusOperation.tccReset:
            guard let service = reqParams["service"], !service.isEmpty else {
                writeRPCError(id: id, code: -32602, message: "Missing required argument: service")
                return
            }
            guard let bundleId = reqParams["bundleId"], !bundleId.isEmpty else {
                writeRPCError(id: id, code: -32602, message: "Missing required argument: bundleId")
                return
            }
            if reqParams["leaseId"] != nil && reqParams["totp"] != nil {
                writeRPCError(id: id, code: -32602, message: "Specify either leaseId or totp, not both")
                return
            }
        case JanusOperation.elevationGrant:
            guard let totp = reqParams["totp"], !totp.isEmpty else {
                writeRPCError(id: id, code: -32602, message: "Missing required argument: totp")
                return
            }
        default:
            break
        }

        let requestedTimeout: Int
        if let rawTimeout = args["timeoutMs"] {
            guard let t = parseStrictInt(rawTimeout) else {
                writeRPCError(id: id, code: -32602, message: "Invalid argument: timeoutMs")
                return
            }
            requestedTimeout = max(1, min(t, JanusProtocolConstants.maxDeadlineMs))
        } else {
            requestedTimeout = config.timeoutMs
        }

        let req = JanusRequest(
            operation: toolName,
            deadlineMs: requestedTimeout,
            params: reqParams.isEmpty ? nil : reqParams,
            attributionToken: config.attributionToken
        )

        var janusResponse: JanusResponse
        var capturedImageData: Data?
        do {
            let clientResp = try UnixSocketClient.send(
                request: req,
                socketPath: config.socketPath,
                timeoutMs: requestedTimeout,
                expectFDIfCapture: toolName == JanusOperation.capture
            )
            if toolName == JanusOperation.capture && clientResp.response.ok {
                if let fd = clientResp.receivedFD, fd >= 0 {
                    let pngData = try SocketFDTransfer.readAllAndClose(fd: fd, maxBytes: maxCaptureImageBytes)
                    guard !pngData.isEmpty else {
                        throw JanusError(code: .internalError, detailCode: "empty_capture_payload")
                    }
                    capturedImageData = pngData
                } else {
                    throw JanusError(code: .internalError, detailCode: "missing_capture_fd")
                }
            } else if let fd = clientResp.receivedFD, fd >= 0 {
                close(fd)
            }
            janusResponse = clientResp.response
        } catch let janusErr as JanusError {
            janusResponse = JanusResponse.failure(
                requestId: req.requestId,
                operation: toolName,
                error: janusErr
            )
        } catch {
            janusResponse = JanusResponse.failure(
                requestId: req.requestId,
                operation: toolName,
                error: JanusError(code: .internalError, detailCode: "mcp_exception")
            )
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let responseData = (try? encoder.encode(janusResponse)) ?? Data("{}".utf8)
        let responseText = String(data: responseData, encoding: .utf8) ?? "{}"
        let structuredObject = (try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any] ?? [:]

        var contentBlocks: [[String: Any]] = []
        if janusResponse.ok, let pngData = capturedImageData {
            contentBlocks.append([
                "type": "image",
                "data": pngData.base64EncodedString(),
                "mimeType": "image/png",
            ])
        }
        contentBlocks.append([
            "type": "text",
            "text": responseText,
        ])

        writeRPCResult(id: id, result: [
            "isError": !janusResponse.ok,
            "structuredContent": structuredObject,
            "content": contentBlocks,
        ])
    }

    private static func writeRPCResult(id: Any, result: [String: Any]) {
        writeJSONLine([
            "jsonrpc": "2.0",
            "id": id,
            "result": result,
        ])
    }

    private static func writeRPCError(id: Any, code: Int, message: String) {
        writeJSONLine([
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": code,
                "message": message,
            ],
        ])
    }

    private static func writeJSONLine(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else {
            fputs("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"encode failed\"}}\n", stdout)
            fflush(stdout)
            return
        }
        print(line)
        fflush(stdout)
    }
}

JanusMCPServer.main()
