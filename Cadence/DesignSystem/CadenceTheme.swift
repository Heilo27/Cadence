import SwiftUI

/// The reading themes offered in the reader. Each maps to a page background, an
/// ink color, and the color of the spoken-word highlight so contrast stays
/// comfortable in every mode.
enum ReaderTheme: String, CaseIterable, Identifiable {
    case light, sepia, gray, dark, night

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .light: "Light"; case .sepia: "Sepia"; case .gray: "Quiet"
        case .dark: "Dark"; case .night: "Night"
        }
    }

    var background: Color {
        switch self {
        case .light: Color(red: 0.99, green: 0.99, blue: 0.98)
        case .sepia: Color(red: 0.96, green: 0.92, blue: 0.84)
        case .gray:  Color(red: 0.88, green: 0.88, blue: 0.87)
        case .dark:  Color(red: 0.12, green: 0.12, blue: 0.13)
        case .night: Color(red: 0.02, green: 0.02, blue: 0.04)
        }
    }

    var ink: Color {
        switch self {
        case .light: Color(red: 0.12, green: 0.12, blue: 0.13)
        case .sepia: Color(red: 0.26, green: 0.20, blue: 0.12)
        case .gray:  Color(red: 0.15, green: 0.15, blue: 0.16)
        case .dark:  Color(red: 0.88, green: 0.87, blue: 0.85)
        case .night: Color(red: 0.62, green: 0.60, blue: 0.66)
        }
    }

    /// Soft wash behind the word currently being spoken.
    var highlight: Color {
        switch self {
        case .light: Color(red: 1.0, green: 0.85, blue: 0.35).opacity(0.55)
        case .sepia: Color(red: 0.85, green: 0.62, blue: 0.28).opacity(0.5)
        case .gray:  Color(red: 0.45, green: 0.62, blue: 0.95).opacity(0.35)
        case .dark:  Color(red: 0.98, green: 0.78, blue: 0.30).opacity(0.32)
        case .night: Color(red: 0.55, green: 0.45, blue: 0.95).opacity(0.35)
        }
    }

    var isDark: Bool { self == .dark || self == .night }
}

/// Global brand tokens for chrome outside the reading page (library, controls).
enum CadenceTheme {
    static let accent = Color(red: 0.42, green: 0.35, blue: 0.86)   // ink-violet
    static let accentSoft = Color(red: 0.42, green: 0.35, blue: 0.86).opacity(0.14)

    /// Curated reading fonts the user can choose from.
    static let readingFonts: [String] = [
        "Georgia", "New York", "Palatino", "Iowan Old Style",
        "Charter", "Times New Roman", "Helvetica Neue", "Avenir Next"
    ]

    static let minFontSize: Double = 14
    static let maxFontSize: Double = 36
}
