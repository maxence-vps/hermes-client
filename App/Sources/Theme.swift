import SwiftUI

/// The app's colours, named by role. The app is dark only (`HermesApp` forces the dark scheme), so there is a
/// single value per role. Views use these names, never a raw hex value.
///
/// The palette is a deep forest green scale with a sage, a warm cream and an olive grey:
/// `#0F1F17`, `#1E3A2E`, `#3E5A3F`, `#6B7F67`, `#C7CBB8`, `#3D4337`.
///
/// Moss (`#3E5A3F`) has only about 2.2:1 contrast on the background, too little for text or a thin icon. It is
/// kept for fills, with cream on top (about 4.4:1). Text and icons use cream and sage.
enum Theme {
    /// The screen background, nearly black green.
    static let background = Color(hex: 0x0F1F17)
    /// Cards, bubbles, the composer and sheets, one step above the background.
    static let surface = Color(hex: 0x1E3A2E)
    /// Filled controls and selections: prominent buttons, the sent message bubble.
    static let fill = Color(hex: 0x3E5A3F)
    /// Hairlines, separators and neutral outlines.
    static let border = Color(hex: 0x3D4337)
    /// Body text and icons (about 10:1 on the background).
    static let textPrimary = Color(hex: 0xC7CBB8)
    /// Secondary text, icons and the accent of the app (about 3.9:1 on the background).
    static let textSecondary = Color(hex: 0x6B7F67)
    /// The tint of controls, links and the streaming indicator. Same value as `AccentColor` in the assets.
    static let accent = textSecondary
    /// Text or icon drawn over `fill`.
    static let onFill = textPrimary
}

extension Color {
    /// A colour from a `0xRRGGBB` value, in sRGB.
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}

extension View {
    /// The app's base look for a window: dark background, cream text, sage tint. Applied once at the root; the
    /// system's `.secondary` and `.tertiary` then derive from the cream.
    func themed() -> some View {
        self
            .tint(Theme.accent)
            .foregroundStyle(Theme.textPrimary)
            // Lists and forms draw the window background instead of the system's grouped grey.
            .scrollContentBackground(.hidden)
            .background(Theme.background.ignoresSafeArea())
    }

    /// The background of a sheet. A sheet is a separate presentation: it inherits the tint and the text colour,
    /// not the background.
    func themedSheet() -> some View {
        presentationBackground(Theme.background)
    }
}
