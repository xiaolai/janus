import CoreGraphics
import Foundation
import JanusHostCore
import JanusPolicy

/// Non-crashing macOS session state probe safe for both Aqua GUI and headless SSH contexts.
public struct SystemSessionProbe: SessionStateProviding {
    public init() {}

    public func currentSessionState() -> SessionState {
        guard let rawDict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return .guiAbsent
        }
        if let locked = rawDict["CGSSessionScreenIsLocked"] as? Bool, locked {
            return .lockedAqua
        }
        if let onConsole = rawDict[kCGSessionOnConsoleKey as String] as? Bool {
            if !onConsole {
                return .guiAbsent
            }
            if let loginDone = rawDict[kCGSessionLoginDoneKey as String] as? Bool, !loginDone {
                return .guiAbsent
            }
            return .unlockedAqua
        }
        if let loginDone = rawDict[kCGSessionLoginDoneKey as String] as? Bool {
            return loginDone ? .unlockedAqua : .guiAbsent
        }
        return .guiAbsent
    }
}
