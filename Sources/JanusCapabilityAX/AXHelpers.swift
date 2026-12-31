import ApplicationServices
import CoreGraphics
import Foundation
import JanusHostCore
import JanusProtocol

/// Accessibility utilities enforcing promptless preflight, bounded messaging timeouts,
/// tri-state toggle extraction, active-sheet detection, and unambiguous window selection.
public enum AXHelpers {
    public static let defaultMessagingTimeoutSeconds: Float = 0.5
    public static let minMessagingTimeoutSeconds: Float = 0.25
    public static let maxMessagingTimeoutSeconds: Float = 1.0
    public static let maxTreeDepth = 8
    public static let maxTreeNodes = 128

    /// Promptless Accessibility trust check (never opens a TCC prompt).
    public static func isAccessibilityTrusted() -> Bool {
        let opts = ["AXTrustedCheckOptionPrompt": false] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    /// Interactive Accessibility prompt — call ONLY from a human-clicked Settings UI button!
    @discardableResult
    public static func requestAccessibilityPrompt() -> Bool {
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    /// Clamps and sets `AXUIElementSetMessagingTimeout` (`0.25...1.0s`).
    public static func setMessagingTimeout(_ element: AXUIElement, seconds: Float = defaultMessagingTimeoutSeconds) {
        let clamped = max(minMessagingTimeoutSeconds, min(seconds, maxMessagingTimeoutSeconds))
        _ = AXUIElementSetMessagingTimeout(element, clamped)
    }

    public static func mapAXError(_ error: AXError, context: String) -> CapabilityError {
        if error == .cannotComplete {
            return CapabilityError(
                code: .targetDegraded,
                service: "Accessibility",
                detailCode: "ax_cannot_complete_\(context)",
                isHangFailure: true
            )
        }
        if error == .apiDisabled {
            return CapabilityError(
                code: .permissionRequired,
                service: "Accessibility",
                detailCode: "ax_api_disabled"
            )
        }
        if error == .invalidUIElement {
            return CapabilityError(
                code: .targetUnavailable,
                service: "Accessibility",
                detailCode: "ax_invalid_element"
            )
        }
        return CapabilityError(
            code: .targetUnavailable,
            service: "Accessibility",
            detailCode: "ax_error_\(error.rawValue)"
        )
    }

    public static func copyStringAttribute(_ element: AXUIElement, attribute: CFString) -> (value: String?, error: AXError) {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &ref)
        guard err == .success else { return (nil, err) }
        return (ref as? String, .success)
    }

    public static func copyTitle(of window: AXUIElement) throws -> String {
        let res = copyStringAttribute(window, attribute: kAXTitleAttribute as CFString)
        if res.error == .cannotComplete {
            throw mapAXError(.cannotComplete, context: "title")
        }
        return res.value ?? ""
    }

    /// Strictly resolves a single target window. Never guesses `wins.first` on ambiguous windows.
    public static func resolveSingleWindow(
        appElement: AXUIElement,
        titleAllowlist: [String]?
    ) throws -> (window: AXUIElement, title: String) {
        setMessagingTimeout(appElement)
        var winsRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &winsRef)
        guard err == .success else {
            throw mapAXError(err, context: "windows")
        }
        guard let windows = winsRef as? [AXUIElement], !windows.isEmpty else {
            throw CapabilityError(
                code: .targetUnavailable,
                service: "Accessibility",
                detailCode: "no_target_window"
            )
        }

        if let allowlist = titleAllowlist, !allowlist.isEmpty {
            let allowedSet = Set(allowlist)
            var matched: [(AXUIElement, String)] = []
            for win in windows {
                setMessagingTimeout(win)
                let title = try copyTitle(of: win)
                if allowedSet.contains(title) {
                    matched.append((win, title))
                }
            }
            if matched.isEmpty {
                throw CapabilityError(
                    code: .policyDenied,
                    service: "Accessibility",
                    detailCode: "window_title_not_allowlisted"
                )
            }
            if matched.count > 1 {
                throw CapabilityError(
                    code: .policyDenied,
                    service: "Accessibility",
                    detailCode: "ambiguous_window"
                )
            }
            return matched[0]
        }

        guard windows.count == 1 else {
            throw CapabilityError(
                code: .policyDenied,
                service: "Accessibility",
                detailCode: "ambiguous_window"
            )
        }
        let win = windows[0]
        setMessagingTimeout(win)
        let title = try copyTitle(of: win)
        return (win, title)
    }

    public static func isToggleControl(role: String, subrole: String) -> Bool {
        let r = role.lowercased()
        let sr = subrole.lowercased()
        return r == "axcheckbox" || r == "axswitch" || r == "axradiobutton" || r == "axtoggle"
            || sr == "axswitch" || sr == "axtoggle"
    }

    /// Tri-state toggle extraction (`"on"` | `"off"` | `"unknown"`). Never guesses on missing/mixed values.
    public static func extractToggleState(_ element: AXUIElement, role: String, subrole: String) -> String? {
        guard isToggleControl(role: role, subrole: subrole) else { return nil }
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &ref) == .success,
              let value = ref else {
            return "unknown"
        }
        if CFGetTypeID(value) == CFBooleanGetTypeID() {
            return ((value as? Bool) ?? false) ? "on" : "off"
        }
        if let number = value as? NSNumber {
            switch number.intValue {
            case 1: return "on"
            case 0: return "off"
            default: return "unknown"
            }
        }
        if let str = value as? String {
            switch str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true", "on": return "on"
            case "0", "false", "off": return "off"
            default: return "unknown"
            }
        }
        return "unknown"
    }

    public static func inspectActiveSheet(
        in window: AXUIElement,
        deadline: DispatchTime? = nil
    ) throws -> (hasSheet: Bool, title: String?, ownerPID: pid_t?) {
        var remaining = 64
        return try inspectActiveSheet(in: window, remainingNodes: &remaining, deadline: deadline)
    }

    public static func inspectActiveSheet(
        in window: AXUIElement,
        remainingNodes: inout Int,
        deadline: DispatchTime? = nil
    ) throws -> (hasSheet: Bool, title: String?, ownerPID: pid_t?) {
        func checkBudget() throws {
            if let deadline, DispatchTime.now() >= deadline {
                throw CapabilityError(
                    code: .deadlineExceeded,
                    service: "Accessibility",
                    detailCode: "ax_sheet_deadline",
                    isHangFailure: true
                )
            }
        }
        try checkBudget()
        setMessagingTimeout(window)
        let roleRes = copyStringAttribute(window, attribute: kAXRoleAttribute as CFString)
        if roleRes.error == .cannotComplete {
            throw mapAXError(.cannotComplete, context: "sheet_role")
        }
        let sheetCandidate: AXUIElement? = try {
            if roleRes.value == "AXSheet" { return window }
            try checkBudget()
            var sheetsRef: CFTypeRef?
            let sheetsErr = AXUIElementCopyAttributeValue(window, "AXSheets" as CFString, &sheetsRef)
            if sheetsErr == .cannotComplete {
                throw mapAXError(.cannotComplete, context: "sheets")
            }
            if sheetsErr == .success, let sheets = sheetsRef as? [AXUIElement], let first = sheets.first {
                return first
            }
            try checkBudget()
            var childrenRef: CFTypeRef?
            let chErr = AXUIElementCopyAttributeValue(window, kAXChildrenAttribute as CFString, &childrenRef)
            if chErr == .cannotComplete {
                throw mapAXError(.cannotComplete, context: "sheet_children")
            }
            if chErr == .success, let children = childrenRef as? [AXUIElement] {
                for child in children {
                    if remainingNodes <= 0 { break }
                    try checkBudget()
                    remainingNodes -= 1
                    setMessagingTimeout(child)
                    let childRole = copyStringAttribute(child, attribute: kAXRoleAttribute as CFString)
                    if childRole.error == .cannotComplete {
                        throw mapAXError(.cannotComplete, context: "sheet_child_role")
                    }
                    if childRole.value == "AXSheet" {
                        return child
                    }
                }
            }
            return nil
        }()
        guard let sheet = sheetCandidate else {
            return (false, nil, nil)
        }
        try checkBudget()
        setMessagingTimeout(sheet)
        var owner: pid_t = 0
        let pidErr = AXUIElementGetPid(sheet, &owner)
        if pidErr == .cannotComplete {
            throw mapAXError(.cannotComplete, context: "sheet_pid")
        }
        guard pidErr == .success else {
            return (false, nil, nil)
        }
        try checkBudget()
        let titleRes = copyStringAttribute(sheet, attribute: kAXTitleAttribute as CFString)
        if titleRes.error == .cannotComplete {
            throw mapAXError(.cannotComplete, context: "sheet_title")
        }
        return (true, titleRes.value, owner)
    }

    internal struct SheetProbeOps {
        let role: () -> (value: String?, error: AXError)
        let sheetsCount: () -> (hasFirst: Bool, error: AXError)
        let childRoles: () -> (roles: [(String?, AXError)], error: AXError)
        let sheetPID: () -> (pid: pid_t?, error: AXError)
        let sheetTitle: () -> (value: String?, error: AXError)
    }

    internal static func inspectActiveSheetCore(
        ops: SheetProbeOps,
        remainingNodes: inout Int,
        deadline: DispatchTime?,
        now: () -> DispatchTime = { DispatchTime.now() }
    ) throws -> (hasSheet: Bool, title: String?, ownerPID: pid_t?) {
        func checkBudget() throws {
            if let deadline, now() >= deadline {
                throw CapabilityError(
                    code: .deadlineExceeded,
                    service: "Accessibility",
                    detailCode: "ax_sheet_deadline",
                    isHangFailure: true
                )
            }
        }
        try checkBudget()
        let roleRes = ops.role()
        if roleRes.error == .cannotComplete {
            throw mapAXError(.cannotComplete, context: "sheet_role")
        }
        var foundSheet = roleRes.value == "AXSheet"
        if !foundSheet {
            try checkBudget()
            let sheetsRes = ops.sheetsCount()
            if sheetsRes.error == .cannotComplete {
                throw mapAXError(.cannotComplete, context: "sheets")
            }
            if sheetsRes.hasFirst {
                foundSheet = true
            }
        }
        if !foundSheet {
            try checkBudget()
            let chRes = ops.childRoles()
            if chRes.error == .cannotComplete {
                throw mapAXError(.cannotComplete, context: "sheet_children")
            }
            for childRole in chRes.roles {
                if remainingNodes <= 0 { break }
                try checkBudget()
                remainingNodes -= 1
                if childRole.1 == .cannotComplete {
                    throw mapAXError(.cannotComplete, context: "sheet_child_role")
                }
                if childRole.0 == "AXSheet" {
                    foundSheet = true
                    break
                }
            }
        }
        guard foundSheet else {
            return (false, nil, nil)
        }
        try checkBudget()
        let pidRes = ops.sheetPID()
        if pidRes.error == .cannotComplete {
            throw mapAXError(.cannotComplete, context: "sheet_pid")
        }
        guard pidRes.error == .success, let owner = pidRes.pid else {
            return (false, nil, nil)
        }
        try checkBudget()
        let titleRes = ops.sheetTitle()
        if titleRes.error == .cannotComplete {
            throw mapAXError(.cannotComplete, context: "sheet_title")
        }
        return (true, titleRes.value, owner)
    }

    public static func dumpAXNode(
        _ element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        remainingNodes: inout Int,
        deadline: DispatchTime,
        refPath: String = "0"
    ) throws -> AXTreeNode {
        if DispatchTime.now() >= deadline {
            throw CapabilityError(
                code: .deadlineExceeded,
                service: "Accessibility",
                detailCode: "ax_tree_deadline",
                isHangFailure: true
            )
        }
        guard remainingNodes > 0 else {
            throw CapabilityError(
                code: .targetDegraded,
                service: "Accessibility",
                detailCode: "ax_tree_node_budget_exhausted"
            )
        }
        remainingNodes -= 1
        setMessagingTimeout(element)

        let roleRes = copyStringAttribute(element, attribute: kAXRoleAttribute as CFString)
        if roleRes.error == .cannotComplete {
            throw mapAXError(.cannotComplete, context: "role")
        }
        let role = roleRes.value ?? ""
        let subrole = copyStringAttribute(element, attribute: kAXSubroleAttribute as CFString).value ?? ""
        let identifier = copyStringAttribute(element, attribute: kAXIdentifierAttribute as CFString).value ?? ""
        let title = copyStringAttribute(element, attribute: kAXTitleAttribute as CFString).value ?? ""
        let desc = copyStringAttribute(element, attribute: kAXDescriptionAttribute as CFString).value ?? ""

        var bounds = AXBounds(x: 0, y: 0, width: 0, height: 0)
        var posRef: CFTypeRef?
        var szRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
           AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &szRef) == .success,
           let p = posRef, CFGetTypeID(p) == AXValueGetTypeID(),
           let s = szRef, CFGetTypeID(s) == AXValueGetTypeID() {
            var pt = CGPoint.zero
            var sz = CGSize.zero
            AXValueGetValue(unsafeDowncast(p, to: AXValue.self), .cgPoint, &pt)
            AXValueGetValue(unsafeDowncast(s, to: AXValue.self), .cgSize, &sz)
            bounds = AXBounds(
                x: Int(pt.x.rounded()),
                y: Int(pt.y.rounded()),
                width: Int(sz.width.rounded()),
                height: Int(sz.height.rounded())
            )
        }

        var enabledRef: CFTypeRef?
        let isEnabled = (AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &enabledRef) == .success)
            ? ((enabledRef as? Bool) ?? true)
            : true
        var focusedRef: CFTypeRef?
        let hasFocus = (AXUIElementCopyAttributeValue(element, kAXFocusedAttribute as CFString, &focusedRef) == .success)
            ? ((focusedRef as? Bool) ?? false)
            : false
        let toggleState = extractToggleState(element, role: role, subrole: subrole)
        let sheetInfo = (role == "AXWindow")
            ? try inspectActiveSheet(in: element, remainingNodes: &remainingNodes, deadline: deadline)
            : (hasSheet: false, title: nil, ownerPID: nil)

        var children: [AXTreeNode] = []
        if depth < maxDepth && remainingNodes > 0 {
            var chRef: CFTypeRef?
            let chErr = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &chRef)
            if chErr == .cannotComplete {
                throw mapAXError(.cannotComplete, context: "children")
            }
            if chErr == .success, let list = chRef as? [AXUIElement] {
                for (idx, child) in list.enumerated() {
                    if remainingNodes <= 0 || DispatchTime.now() >= deadline { break }
                    if CFEqual(child, element) { continue }
                    children.append(try dumpAXNode(
                        child,
                        depth: depth + 1,
                        maxDepth: maxDepth,
                        remainingNodes: &remainingNodes,
                        deadline: deadline,
                        refPath: "\(refPath)/\(idx)"
                    ))
                }
            }
        }

        return AXTreeNode(
            ref: refPath,
            identifier: identifier,
            title: !title.isEmpty ? title : desc,
            role: role,
            subrole: subrole,
            bounds: bounds,
            isEnabled: isEnabled,
            hasKeyboardFocus: hasFocus,
            toggleState: toggleState,
            hasActiveSheet: sheetInfo.hasSheet,
            children: children
        )
    }
}
