import CoreGraphics
import Foundation

/// Centralized layout, spacing, sizing, and opacity tokens for `JanusHostApp`.
/// Keeps all SwiftUI views free of magic numeric literals (`apple-ui-ux` Rule 10).
enum JanusHostTokens {
    // MARK: - Window & Sheet Dimensions
    static let windowDefaultWidth: CGFloat = 860
    static let windowDefaultHeight: CGFloat = 820
    static let windowMinWidth: CGFloat = 700
    static let windowMinHeight: CGFloat = 560

    static let sidebarMinWidth: CGFloat = 180
    static let sidebarIdealWidth: CGFloat = 200
    static let sidebarMaxWidth: CGFloat = 240

    static let settingsCompactWidth: CGFloat = 560
    static let settingsCompactHeight: CGFloat = 420

    static let sheetMinWidth: CGFloat = 480
    static let sheetIdealWidth: CGFloat = 540
    static let sheetMinHeight: CGFloat = 560
    static let sheetIdealHeight: CGFloat = 640

    static let totpSheetMinWidth: CGFloat = 460
    static let totpSheetIdealWidth: CGFloat = 500
    static let totpSheetMinHeight: CGFloat = 640
    static let totpSheetIdealHeight: CGFloat = 690

    static let stepUpVerifySheetMinWidth: CGFloat = 380
    static let stepUpVerifySheetIdealWidth: CGFloat = 420
    static let stepUpVerifySheetMinHeight: CGFloat = 250
    static let stepUpVerifySheetIdealHeight: CGFloat = 280

    static let qrCodeDisplaySize: CGFloat = 164
    static let qrCodeRenderScale: CGFloat = 8
    static let qrQuietZonePadding: CGFloat = 12

    // MARK: - Spacing & Padding
    static let spacingXS: CGFloat = 4
    static let spacingSM: CGFloat = 6
    static let spacingMD: CGFloat = 8
    static let spacingLG: CGFloat = 12
    static let spacingXL: CGFloat = 16
    static let spacingXXL: CGFloat = 20

    // MARK: - Capsule Status Badges
    static let badgePaddingHorizontal: CGFloat = 8
    static let badgePaddingVertical: CGFloat = 3
    static let badgeBackgroundOpacity: Double = 0.14
    static let badgeReduceTransparencyOpacity: Double = 0.22
    static let badgeStrokeOpacity: Double = 0.45

    // MARK: - Motion & Refresh
    static let refreshIntervalSeconds: TimeInterval = 2.0
    static let elevationActivePollSeconds: Int = 2
    static let elevationIdlePollSeconds: Int = 5
    static let motionDurationFast: Double = 0.18
}
