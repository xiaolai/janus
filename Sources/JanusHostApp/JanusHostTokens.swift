import CoreGraphics
import Foundation

/// Centralized layout, spacing, sizing, and opacity tokens for `JanusHostApp`.
/// Keeps all SwiftUI views free of magic numeric literals (`apple-ui-ux` Rule 10).
enum JanusHostTokens {
    // MARK: - Window & Sheet Dimensions
    static let windowDefaultWidth: CGFloat = 780
    static let windowDefaultHeight: CGFloat = 560
    static let windowMinWidth: CGFloat = 680
    static let windowMinHeight: CGFloat = 480

    static let sidebarMinWidth: CGFloat = 180
    static let sidebarIdealWidth: CGFloat = 200
    static let sidebarMaxWidth: CGFloat = 240

    static let settingsCompactWidth: CGFloat = 560
    static let settingsCompactHeight: CGFloat = 420

    static let sheetMinWidth: CGFloat = 480
    static let sheetIdealWidth: CGFloat = 540
    static let sheetMinHeight: CGFloat = 520
    static let sheetIdealHeight: CGFloat = 600

    // MARK: - Spacing & Padding
    static let spacingXS: CGFloat = 4
    static let spacingSM: CGFloat = 6
    static let spacingMD: CGFloat = 8
    static let spacingLG: CGFloat = 12
    static let spacingXL: CGFloat = 16
    static let spacingXXL: CGFloat = 20

    // MARK: - Corner Radii, Strokes & Pills
    static let badgeCornerRadius: CGFloat = 6
    static let badgePaddingHorizontal: CGFloat = 8
    static let badgePaddingVertical: CGFloat = 3
    static let bannerCornerRadius: CGFloat = 8
    static let bannerPadding: CGFloat = 10
    static let glassStrokeWidth: CGFloat = 1
    static let legacyStrokeWidth: CGFloat = 0.5

    // MARK: - Opacity, Motion & Refresh
    static let badgeBackgroundOpacity: Double = 0.14
    static let bannerBackgroundOpacity: Double = 0.10
    static let legacyStrokeOpacity: Double = 0.5
    static let refreshIntervalSeconds: TimeInterval = 2.0
    static let motionDurationFast: Double = 0.18
}
