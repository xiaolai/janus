import Darwin
import Foundation
import JanusProtocol
import JanusTransport

/// Thin MCP `2025-11-25` stdio JSON-RPC 2.0 adapter (`janus-mcp`).
/// Links ONLY `JanusProtocol` and `JanusTransport` (zero GUI/TCC frameworks).
private enum JanusMCPServer {
    static let protocolVersion = "2025-11-25"
    static let serverName = "janus-mcp"
    static let serverVersion = "0.1.0"

    struct Config {
        let socketPath: String
        let timeoutMs: Int

        static func parse(arguments: [String]) -> Config {
            var socketPath = JanusSocketPath.defaultPath
            var timeoutMs = JanusProtocolConstants.defaultDeadlineMs
            var i = 1
            while i < arguments.count {
                switch arguments[i] {
                case "--socket":
                    if i + 1 < arguments.count {
                        socketPath = arguments[i + 1]
                        i += 1
                    }
                case "--timeout-ms":
                    if i + 1 < arguments.count, let parsed = Int(arguments[i + 1]) {
                        timeoutMs = max(1, min(parsed, JanusProtocolConstants.maxDeadlineMs))
                        i += 1
                    }
                default:
                    break
                }
                i += 1
            }
            return Config(socketPath: socketPath, timeoutMs: timeoutMs)
        }
    }

    static func main() {
        let config = Config.parse(arguments: CommandLine.arguments)
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let data = trimmed.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                writeRPCError(id: NSNull(), code: -32700, message: "Parse error")
                continue
            }

            let id = obj["id"]
            guard let method = obj["method"] as? String else {
                if let id {
                    writeRPCError(id: id, code: -32600, message: "Invalid Request")
                }
                continue
            }
            let params = (obj["params"] as? [String: Any]) ?? [:]

            // Notifications (no `id`) receive no response.
            if id == nil {
                continue
            }
            let requestID = id!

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
                writeRPCResult(id: requestID, result: ["tools": buildToolsList(config: config)])

            case "tools/call":
                handleToolCall(id: requestID, params: params, config: config)

            default:
                writeRPCError(id: requestID, code: -32601, message: "Method not found: \(method)")
            }
        }
    }

    private static func buildToolsList(config: Config) -> [[String: Any]] {
        var tools: [[String: Any]] = [
            toolDefinition(
                name: JanusOperation.health,
                description: "Inspect Janus host health, open circuit breakers, and readiness report.",
                properties: [:],
                required: []
            ),
            toolDefinition(
                name: JanusOperation.capabilitiesList,
                description: "List statically compiled capabilities exposed by the Janus host.",
                properties: [:],
                required: []
            ),
        ]

        let capDescriptors: [CapabilityDescriptor]
        let req = JanusRequest(operation: JanusOperation.capabilitiesList, deadlineMs: config.timeoutMs)
        if let resp = try? UnixSocketClient.send(request: req, socketPath: config.socketPath, timeoutMs: config.timeoutMs),
           resp.response.ok,
           case .capabilities(let list) = resp.response.payload {
            capDescriptors = list
        } else {
            // Expose canonical descriptors when host is offline; calls fail closed with HOST_UNAVAILABLE.
            capDescriptors = [
                CapabilityDescriptor(name: JanusOperation.testWindowTitle, requiredService: "Accessibility", readOnly: true, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
                CapabilityDescriptor(name: JanusOperation.axTree, requiredService: "Accessibility", readOnly: true, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
                CapabilityDescriptor(name: JanusOperation.capture, requiredService: "ScreenCapture", readOnly: true, maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs),
            ]
        }

        for desc in capDescriptors {
            var props: [String: Any] = [
                "target": ["type": "string", "description": "Allowlisted target ID."],
                "timeoutMs": ["type": "integer", "description": "Bounded request deadline in ms (1..5000)."],
            ]
            if desc.name == JanusOperation.axTree {
                props["maxDepth"] = ["type": "integer", "description": "Maximum tree depth (1..8)."]
                props["maxNodes"] = ["type": "integer", "description": "Maximum nodes returned (1..128)."]
            }
            if desc.name == JanusOperation.testWindowTitle || desc.name == JanusOperation.axTree || desc.name == JanusOperation.capture {
                props["expectedGeneration"] = ["type": "string", "description": "Optional launch generation fence token."]
            }
            tools.append(toolDefinition(
                name: desc.name,
                description: "Read-only Janus capability '\(desc.name)' (requires \(desc.requiredService ?? "none")).",
                properties: props,
                required: ["target"]
            ))
        }
        return tools
    }

    private static func toolDefinition(
        name: String,
        description: String,
        properties: [String: Any],
        required: [String]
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
        ]
    }

    private static func handleToolCall(id: Any, params: [String: Any], config: Config) {
        guard let toolName = params["name"] as? String, !toolName.isEmpty else {
            writeRPCError(id: id, code: -32602, message: "Missing tool name")
            return
        }
        let args = (params["arguments"] as? [String: Any]) ?? [:]
        var reqParams: [String: String] = [:]
        if let target = args["target"] as? String {
            reqParams["target"] = target
        }
        if let maxDepth = args["maxDepth"] as? Int {
            reqParams["maxDepth"] = String(maxDepth)
        } else if let maxDepthNum = args["maxDepth"] as? NSNumber {
            reqParams["maxDepth"] = maxDepthNum.stringValue
        }
        if let maxNodes = args["maxNodes"] as? Int {
            reqParams["maxNodes"] = String(maxNodes)
        } else if let maxNodesNum = args["maxNodes"] as? NSNumber {
            reqParams["maxNodes"] = maxNodesNum.stringValue
        }
        if let gen = args["expectedGeneration"] as? String {
            reqParams["expectedGeneration"] = gen
        }

        let requestedTimeout: Int
        if let t = args["timeoutMs"] as? Int {
            requestedTimeout = max(1, min(t, JanusProtocolConstants.maxDeadlineMs))
        } else {
            requestedTimeout = config.timeoutMs
        }

        let req = JanusRequest(
            operation: toolName,
            deadlineMs: requestedTimeout,
            params: reqParams.isEmpty ? nil : reqParams
        )

        let janusResponse: JanusResponse
        do {
            let clientResp = try UnixSocketClient.send(
                request: req,
                socketPath: config.socketPath,
                timeoutMs: requestedTimeout,
                expectFDIfCapture: toolName == JanusOperation.capture
            )
            if let fd = clientResp.receivedFD, fd >= 0 {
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

        writeRPCResult(id: id, result: [
            "isError": !janusResponse.ok,
            "structuredContent": structuredObject,
            "content": [
                [
                    "type": "text",
                    "text": responseText,
                ],
            ],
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
