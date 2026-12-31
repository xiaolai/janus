import CoreGraphics
import Darwin
import Foundation
import JanusHostCore
import JanusPolicy
import JanusProtocol

public enum InputMouseButton: String, Sendable {
    case left
    case right
}

public enum InputModifier: String, CaseIterable, Sendable {
    case command
    case shift
    case option
    case control
}

public protocol InputEnvironmentGating: Sendable {
    func isAllowed() -> Bool
}

public protocol InputPermissionChecking: Sendable {
    func preflight() -> CapabilityPreflight
}

public protocol InputEventPosting: Sendable {
    func postClick(x: Double, y: Double, button: InputMouseButton, deadline: DispatchTime) throws -> Int
    func postKey(keyCode: UInt16, modifiers: [InputModifier], deadline: DispatchTime) throws -> Int
    func postTextChunks(_ chunks: [[UniChar]], deadline: DispatchTime) throws -> Int
}

/// Host-side synthetic input fence: allowed ONLY when explicitly started with `--enable-synthetic-input`
/// OR running inside a hypervisor VM (`kern.hv_vmm_present == 1`).
public struct InputEnvironmentGate: InputEnvironmentGating {
    public let flagEnabled: Bool
    private let vmDetector: @Sendable () -> Bool

    public init(
        flagEnabled: Bool = false,
        vmDetector: @escaping @Sendable () -> Bool = InputEnvironmentGate.isRunningInHypervisorVM
    ) {
        self.flagEnabled = flagEnabled
        self.vmDetector = vmDetector
    }

    public func isAllowed() -> Bool {
        flagEnabled || vmDetector()
    }

    public static func isRunningInHypervisorVM() -> Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let rc = sysctlbyname("kern.hv_vmm_present", &value, &size, nil, 0)
        return rc == 0 && value == 1
    }
}

/// Promptless PostEvent TCC check via `CGPreflightPostEventAccess`.
public struct SystemInputPermissionChecker: InputPermissionChecking {
    public init() {}

    public func preflight() -> CapabilityPreflight {
        if CGPreflightPostEventAccess() {
            return CapabilityPreflight(state: .granted, service: "PostEvent")
        }
        return CapabilityPreflight(state: .required, service: "PostEvent", detailCode: "post_event_access_required")
    }
}

/// Live `CGEvent` poster (never invoked in headless unit tests).
public struct SystemInputEventPoster: InputEventPosting {
    public init() {}

    public func postClick(x: Double, y: Double, button: InputMouseButton, deadline: DispatchTime) throws -> Int {
        try checkDeadline(deadline)
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw CapabilityError(code: .internalError, service: "PostEvent", detailCode: "event_source_failed")
        }
        let point = CGPoint(x: x, y: y)
        let cgButton: CGMouseButton = (button == .right) ? .right : .left
        let downType: CGEventType = (button == .right) ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = (button == .right) ? .rightMouseUp : .leftMouseUp
        guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: cgButton),
              let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: cgButton) else {
            throw CapabilityError(code: .internalError, service: "PostEvent", detailCode: "mouse_event_failed")
        }
        try checkDeadline(deadline)
        down.post(tap: .cghidEventTap)
        try checkDeadline(deadline)
        up.post(tap: .cghidEventTap)
        return 2
    }

    public func postKey(keyCode: UInt16, modifiers: [InputModifier], deadline: DispatchTime) throws -> Int {
        try checkDeadline(deadline)
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw CapabilityError(code: .internalError, service: "PostEvent", detailCode: "event_source_failed")
        }
        let flags = cgFlags(for: modifiers)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: false) else {
            throw CapabilityError(code: .internalError, service: "PostEvent", detailCode: "key_event_failed")
        }
        down.flags = flags
        up.flags = flags
        try checkDeadline(deadline)
        down.post(tap: .cghidEventTap)
        try checkDeadline(deadline)
        up.post(tap: .cghidEventTap)
        return 2
    }

    public func postTextChunks(_ chunks: [[UniChar]], deadline: DispatchTime) throws -> Int {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw CapabilityError(code: .internalError, service: "PostEvent", detailCode: "event_source_failed")
        }
        var sent = 0
        for chunk in chunks {
            try checkDeadline(deadline)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                throw CapabilityError(code: .internalError, service: "PostEvent", detailCode: "text_event_failed")
            }
            var mutableChunk = chunk
            mutableChunk.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: base)
                up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: base)
            }
            try checkDeadline(deadline)
            down.post(tap: .cghidEventTap)
            try checkDeadline(deadline)
            up.post(tap: .cghidEventTap)
            sent += 2
        }
        return sent
    }

    private func cgFlags(for modifiers: [InputModifier]) -> CGEventFlags {
        var flags: CGEventFlags = []
        for mod in modifiers {
            switch mod {
            case .command: flags.insert(.maskCommand)
            case .shift: flags.insert(.maskShift)
            case .option: flags.insert(.maskAlternate)
            case .control: flags.insert(.maskControl)
            }
        }
        return flags
    }

    private func checkDeadline(_ deadline: DispatchTime) throws {
        if DispatchTime.now() >= deadline {
            throw CapabilityError(
                code: .deadlineExceeded,
                service: "PostEvent",
                detailCode: "input_deadline_exceeded",
                isHangFailure: true
            )
        }
    }
}

/// Bounded synthetic input capability provider (`JAN-C05`) with strict dual-fence gating.
public final class InputCapabilityProvider: CapabilityProvider {
    public static let maxCoordinate = 16_384.0
    public static let maxKeyCode = 127
    public static let maxTextScalars = 256
    public static let maxOpDeadlineMs = 2_000

    public let descriptor = CapabilityDescriptor(
        name: JanusOperation.inputSend,
        requiredService: "PostEvent",
        readOnly: false,
        maxDeadlineMs: InputCapabilityProvider.maxOpDeadlineMs
    )

    private let environmentGate: any InputEnvironmentGating
    private let permissionChecker: any InputPermissionChecking
    private let poster: any InputEventPosting

    public init(
        environmentGate: any InputEnvironmentGating = InputEnvironmentGate(flagEnabled: false),
        permissionChecker: any InputPermissionChecking = SystemInputPermissionChecker(),
        poster: any InputEventPosting = SystemInputEventPoster()
    ) {
        self.environmentGate = environmentGate
        self.permissionChecker = permissionChecker
        self.poster = poster
    }

    public func preflight() -> CapabilityPreflight {
        permissionChecker.preflight()
    }

    /// Splits a string into UTF-16 code-unit chunks of at most `maxCodeUnits` (clamped `>= 2`),
    /// never splitting a valid surrogate pair across chunk boundaries.
    public static func chunkUTF16SurrogateSafe(_ text: String, maxCodeUnits: Int = 20) -> [[UniChar]] {
        let limit = max(2, maxCodeUnits)
        let units = Array(text.utf16)
        guard !units.isEmpty else { return [] }

        var chunks: [[UniChar]] = []
        var idx = 0
        while idx < units.count {
            var end = min(idx + limit, units.count)
            if end < units.count,
               end > idx,
               isHighSurrogate(units[end - 1]),
               isLowSurrogate(units[end]) {
                end -= 1
            }
            if end == idx {
                end = min(idx + 1, units.count)
            }
            chunks.append(Array(units[idx..<end]))
            idx = end
        }
        return chunks
    }

    public func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        // Dual fence #1: explicit per-target allowlist opt-in.
        guard target.allowSyntheticInput == true else {
            throw CapabilityError(
                code: .policyDenied,
                service: "PostEvent",
                detailCode: "target_synthetic_input_disabled"
            )
        }
        // Dual fence #2: explicit host flag OR running inside a hypervisor VM.
        guard environmentGate.isAllowed() else {
            throw CapabilityError(
                code: .policyDenied,
                service: "PostEvent",
                detailCode: "synthetic_input_env_disabled"
            )
        }

        let pre = permissionChecker.preflight()
        switch pre.state {
        case .granted:
            break
        case .required, .expiring:
            throw CapabilityError(
                code: .permissionRequired,
                service: "PostEvent",
                detailCode: pre.detailCode ?? "post_event_access_required"
            )
        case .pickerStalled:
            throw CapabilityError(
                code: .pickerStalled,
                service: "PostEvent",
                detailCode: pre.detailCode ?? "post_event_picker_stalled"
            )
        case .unknown:
            throw CapabilityError(
                code: .permissionUnknown,
                service: "PostEvent",
                detailCode: pre.detailCode ?? "post_event_permission_unknown"
            )
        }

        let opDeadline = min(deadline, DispatchTime.now() + .milliseconds(Self.maxOpDeadlineMs))
        if DispatchTime.now() >= opDeadline {
            throw CapabilityError(
                code: .deadlineExceeded,
                service: "PostEvent",
                detailCode: "input_deadline_exceeded",
                isHangFailure: true
            )
        }

        guard let action = request.params?["action"] else {
            throw CapabilityError(code: .invalidRequest, service: "PostEvent", detailCode: "missing_action")
        }

        let eventsSent: Int
        switch action {
        case "click":
            guard let rawX = request.params?["x"],
                  let rawY = request.params?["y"],
                  let x = Double(rawX),
                  let y = Double(rawY),
                  x.isFinite, y.isFinite,
                  x >= 0, x <= Self.maxCoordinate,
                  y >= 0, y <= Self.maxCoordinate else {
                throw CapabilityError(code: .invalidRequest, service: "PostEvent", detailCode: "invalid_coordinates")
            }
            let button: InputMouseButton
            if let rawButton = request.params?["button"] {
                guard let parsed = InputMouseButton(rawValue: rawButton) else {
                    throw CapabilityError(code: .invalidRequest, service: "PostEvent", detailCode: "invalid_button")
                }
                button = parsed
            } else {
                button = .left
            }
            eventsSent = try poster.postClick(x: x, y: y, button: button, deadline: opDeadline)

        case "key":
            guard let rawCode = request.params?["keyCode"],
                  let keyCodeInt = Self.parseStrictInt(rawCode),
                  keyCodeInt >= 0, keyCodeInt <= Self.maxKeyCode else {
                throw CapabilityError(code: .invalidRequest, service: "PostEvent", detailCode: "invalid_key_code")
            }
            let modifiers = try Self.parseModifiers(request.params?["modifiers"])
            eventsSent = try poster.postKey(keyCode: UInt16(keyCodeInt), modifiers: modifiers, deadline: opDeadline)

        case "text":
            guard let text = request.params?["text"],
                  !text.isEmpty,
                  text.unicodeScalars.count <= Self.maxTextScalars,
                  !text.utf8.contains(0),
                  text.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw CapabilityError(code: .invalidRequest, service: "PostEvent", detailCode: "invalid_text")
            }
            let chunks = Self.chunkUTF16SurrogateSafe(text, maxCodeUnits: 20)
            eventsSent = try poster.postTextChunks(chunks, deadline: opDeadline)

        default:
            throw CapabilityError(code: .invalidRequest, service: "PostEvent", detailCode: "invalid_input_action")
        }

        if DispatchTime.now() >= opDeadline {
            throw CapabilityError(
                code: .deadlineExceeded,
                service: "PostEvent",
                detailCode: "input_deadline_exceeded",
                isHangFailure: true
            )
        }

        return CapabilityExecutionResult(payload: .inputSend(InputSendResult(
            targetId: target.id,
            action: action,
            eventsSent: eventsSent
        )))
    }

    private static func isHighSurrogate(_ unit: UniChar) -> Bool {
        unit >= 0xD800 && unit <= 0xDBFF
    }

    private static func isLowSurrogate(_ unit: UniChar) -> Bool {
        unit >= 0xDC00 && unit <= 0xDFFF
    }

    private static func parseStrictInt(_ raw: String) -> Int? {
        guard !raw.isEmpty, raw.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
            return nil
        }
        return Int(raw)
    }

    private static func parseModifiers(_ raw: String?) throws -> [InputModifier] {
        guard let raw, !raw.isEmpty else { return [] }
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        var result: [InputModifier] = []
        for part in parts {
            guard let mod = InputModifier(rawValue: part) else {
                throw CapabilityError(code: .invalidRequest, service: "PostEvent", detailCode: "invalid_modifier")
            }
            if !result.contains(mod) {
                result.append(mod)
            }
        }
        return result
    }
}
