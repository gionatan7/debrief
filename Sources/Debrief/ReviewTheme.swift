import SwiftUI

enum ReviewTheme: String, CaseIterable, Identifiable, Sendable {
    case cobalt2, system, dark, light
    var id: String { rawValue }
    var title: String {
        switch self {
        case .cobalt2: "Cobalt2"
        case .system: "System"
        case .dark: "Dark"
        case .light: "Light"
        }
    }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        default: .dark
        }
    }
    func palette(dark: Bool) -> ReviewPalette {
        ReviewPalette.catalog[self == .system ? (dark ? "dark" : "light") : rawValue]!
    }
}

struct ReviewPalette: Decodable, Equatable, Sendable {
    let dark: Bool
    let background: String
    let foreground: String
    let sidebar: String
    let panel: String
    let secondary: String
    let accent: String
    let selection: String
    let border: String

    static let catalog: [String: ReviewPalette] = {
        // The bundled catalog is shared with the code renderer.
        let url = Bundle.module.url(forResource: "themes", withExtension: "json", subdirectory: "Resources")!
        return try! JSONDecoder().decode([String: ReviewPalette].self, from: Data(contentsOf: url))
    }()
}

private struct ReviewPaletteKey: EnvironmentKey {
    static let defaultValue = ReviewTheme.cobalt2.palette(dark: true)
}

extension EnvironmentValues {
    var reviewPalette: ReviewPalette {
        get { self[ReviewPaletteKey.self] }
        set { self[ReviewPaletteKey.self] = newValue }
    }
}

extension Color {
    init(reviewHex: String) {
        var hex = reviewHex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        let value = UInt64(hex, radix: 16) ?? 0
        let rgb = hex.count == 8 ? value >> 8 : value
        self.init(.sRGB, red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255, opacity: hex.count == 8 ? Double(value & 255) / 255 : 1)
    }
}
