import Foundation

public struct TCCServiceInfo: Sendable, Equatable {
    public let service: String       // canonical kTCCService* identifier
    public let tccutilName: String   // exact short service token accepted by /usr/bin/tccutil
    public let settingsPaneURL: String
}

/// Strict allowlist of Apple `kTCCService*` identifiers permitted for single-target inspection/reset.
/// Explicitly excludes `All` and arbitrary/unknown service names.
public enum TCCServiceAllowlist {
    public static let entries: [TCCServiceInfo] = [
        TCCServiceInfo(
            service: "kTCCServiceAccessibility",
            tccutilName: "Accessibility",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ),
        TCCServiceInfo(
            service: "kTCCServiceScreenCapture",
            tccutilName: "ScreenCapture",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ),
        TCCServiceInfo(
            service: "kTCCServiceListenEvent",
            tccutilName: "ListenEvent",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        ),
        TCCServiceInfo(
            service: "kTCCServicePostEvent",
            tccutilName: "PostEvent",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ),
        TCCServiceInfo(
            service: "kTCCServiceAppleEvents",
            tccutilName: "AppleEvents",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
        ),
        TCCServiceInfo(
            service: "kTCCServiceSystemPolicyAllFiles",
            tccutilName: "SystemPolicyAllFiles",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
        ),
        TCCServiceInfo(
            service: "kTCCServiceCamera",
            tccutilName: "Camera",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
        ),
        TCCServiceInfo(
            service: "kTCCServiceMicrophone",
            tccutilName: "Microphone",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        ),
        TCCServiceInfo(
            service: "kTCCServiceAddressBook",
            tccutilName: "AddressBook",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts"
        ),
        TCCServiceInfo(
            service: "kTCCServiceCalendar",
            tccutilName: "Calendar",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars"
        ),
        TCCServiceInfo(
            service: "kTCCServiceReminders",
            tccutilName: "Reminders",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders"
        ),
        TCCServiceInfo(
            service: "kTCCServicePhotos",
            tccutilName: "Photos",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos"
        ),
        TCCServiceInfo(
            service: "kTCCServiceMediaLibrary",
            tccutilName: "MediaLibrary",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Media"
        ),
        TCCServiceInfo(
            service: "kTCCServiceSpeechRecognition",
            tccutilName: "SpeechRecognition",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition"
        ),
        TCCServiceInfo(
            service: "kTCCServiceSystemPolicyDesktopFolder",
            tccutilName: "SystemPolicyDesktopFolder",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
        ),
        TCCServiceInfo(
            service: "kTCCServiceSystemPolicyDocumentsFolder",
            tccutilName: "SystemPolicyDocumentsFolder",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
        ),
        TCCServiceInfo(
            service: "kTCCServiceSystemPolicyDownloadsFolder",
            tccutilName: "SystemPolicyDownloadsFolder",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
        ),
        TCCServiceInfo(
            service: "kTCCServiceSystemPolicyNetworkVolumes",
            tccutilName: "SystemPolicyNetworkVolumes",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
        ),
        TCCServiceInfo(
            service: "kTCCServiceSystemPolicyRemovableVolumes",
            tccutilName: "SystemPolicyRemovableVolumes",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
        ),
        TCCServiceInfo(
            service: "kTCCServiceSystemPolicyAppBundles",
            tccutilName: "SystemPolicyAppBundles",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
        ),
        TCCServiceInfo(
            service: "kTCCServiceSystemPolicyDeveloperFiles",
            tccutilName: "SystemPolicyDeveloperFiles",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
        ),
        TCCServiceInfo(
            service: "kTCCServiceDeveloperTool",
            tccutilName: "DeveloperTool",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_DevTools"
        ),
        TCCServiceInfo(
            service: "kTCCServiceBluetoothAlways",
            tccutilName: "BluetoothAlways",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth"
        ),
        TCCServiceInfo(
            service: "kTCCServiceLocation",
            tccutilName: "Location",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices"
        ),
        TCCServiceInfo(
            service: "kTCCServiceContactsFull",
            tccutilName: "ContactsFull",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts"
        ),
        TCCServiceInfo(
            service: "kTCCServiceContactsLimited",
            tccutilName: "ContactsLimited",
            settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts"
        ),
    ]

    public static let defaultSettingsPaneURL = "x-apple.systempreferences:com.apple.preference.security?Privacy"

    private static let byService: [String: TCCServiceInfo] = Dictionary(
        uniqueKeysWithValues: entries.map { ($0.service, $0) }
    )

    private static let byTCCUtilName: [String: TCCServiceInfo] = Dictionary(
        uniqueKeysWithValues: entries.map { ($0.tccutilName, $0) }
    )

    /// Looks up a strict Apple `kTCCService*` identifier (never matches `"All"` or wildcards).
    public static func lookup(_ rawService: String) -> TCCServiceInfo? {
        if let exact = byService[rawService] {
            return exact
        }
        return byTCCUtilName[rawService]
    }

    public static func settingsPaneURL(for rawService: String) -> String {
        lookup(rawService)?.settingsPaneURL ?? defaultSettingsPaneURL
    }
}
