import SwiftUI

/// Design tokens.
///
/// Semantic system values only — never a hardcoded hex that imitates a system colour. That
/// rule is a forward-compatibility requirement, not a style preference: system appearance is
/// retuned across macOS releases and semantic colours follow it (ADR-002, `NFR-PLT-11`).
public enum Token {}

// MARK: - Spacing

public extension Token {
    /// 4-pt grid. Use these rather than literals so density can be tuned in one place.
    enum Space {
        public static let xs: CGFloat = 4
        public static let sm: CGFloat = 8
        public static let md: CGFloat = 12
        public static let lg: CGFloat = 16
        public static let xl: CGFloat = 24
        public static let xxl: CGFloat = 32
    }

    enum Radius {
        public static let control: CGFloat = 6
        public static let card: CGFloat = 10
        public static let sheet: CGFloat = 14
    }
}

// MARK: - Typography

public extension Token {
    enum Type_ {
        /// Long-form reading in Learn segments. Serif measurably helps sustained reading.
        public static let reading = Font.custom("New York", size: 17, relativeTo: .body)
        public static let code = Font.system(.body, design: .monospaced)
        public static let title = Font.system(.title2, weight: .semibold)
        public static let sectionHeader = Font.system(.caption, weight: .semibold)
    }
}

// MARK: - Colour

public extension Token {
    enum Color_ {
        public static let label = Color.primary
        public static let secondaryLabel = Color.secondary
        public static let separator = Color(nsColor: .separatorColor)
        public static let background = Color(nsColor: .windowBackgroundColor)
        public static let controlBackground = Color(nsColor: .controlBackgroundColor)

        /// A chosen-but-not-focused row. The unemphasized variant on purpose: a diagnostic
        /// answer is a selection inside a form, not the window's focus.
        public static let selection = Color(nsColor: .unemphasizedSelectedContentBackgroundColor)

        /// Behind a caveat the user must read but which isn't an error. `systemYellow` is
        /// semantic and retunes with the OS, so this stays legal under ADR-002 in a way a
        /// hand-picked amber would not.
        public static let warningBackground = Color(nsColor: .systemYellow).opacity(0.12)

        /// Mastery uses a single-hue sequential ramp, never red/green alone — colour is
        /// never the sole carrier of information (`NFR-USA-06`).
        public static func mastery(_ score: Double) -> Color {
            let t = min(max(score / 100, 0), 1)
            return Color(hue: 0.58, saturation: 0.18 + 0.55 * t, brightness: 0.55 + 0.35 * t)
        }
    }
}

// MARK: - Motion

public extension Token {
    enum Motion {
        /// Motion exists to preserve identity across a layout change, to direct attention to
        /// a change the user didn't cause, or to confirm a destructive action was captured.
        /// Never decorative, never looping, never blocking input.
        public static let standard = Animation.smooth(duration: 0.22)
        public static let snappy = Animation.snappy(duration: 0.18)

        /// Honours Reduce Motion. Use in place of `.animation(_:value:)` throughout.
        public static func respecting(_ reduceMotion: Bool,
                                      _ animation: Animation = standard) -> Animation? {
            reduceMotion ? nil : animation
        }
    }
}
