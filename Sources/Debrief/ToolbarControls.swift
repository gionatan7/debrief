import SwiftUI

enum ToolbarControlSize {
    case regular, compact

    var height: CGFloat { self == .regular ? 30 : 24 }
    var fontSize: CGFloat { self == .regular ? 13 : 12 }
}

struct ToolbarControlSurface: ViewModifier {
    @Environment(\.reviewPalette) private var palette

    func body(content: Content) -> some View {
        let outline = RoundedRectangle(cornerRadius: 7)
        content
            .background(Color(reviewHex: palette.panel), in: outline)
            .overlay { outline.strokeBorder(Color(reviewHex: palette.border), lineWidth: 1).allowsHitTesting(false) }
    }
}

struct ToolbarChevron: View {
    var body: some View {
        Image(systemName: "chevron.down")
            .font(.system(size: 9, weight: .semibold))
            .accessibilityHidden(true)
    }
}

struct ToolbarSelectorLabel: View {
    let title: String
    var icon: Image? = nil
    var size: ToolbarControlSize = .regular
    var width: CGFloat? = nil

    @Environment(\.reviewPalette) private var palette
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 6) {
            if let icon { icon.accessibilityHidden(true) }
            Text(title).lineLimit(1).truncationMode(.middle)
            if width != nil { Spacer(minLength: 0) }
            ToolbarChevron()
        }
        .font(.system(size: size.fontSize, weight: .medium))
        .foregroundStyle(Color(reviewHex: palette.foreground))
        .padding(.horizontal, 8)
        .frame(width: width, height: size.height, alignment: .leading)
        .background(Color(reviewHex: palette.foreground).opacity(isEnabled && hovered ? 0.08 : 0),
                    in: RoundedRectangle(cornerRadius: 6))
        .modifier(ToolbarControlSurface())
        .contentShape(Rectangle())
        .opacity(isEnabled ? 1 : 0.5)
        .onHover { hovered = $0 }
    }
}

struct ToolbarCommandStyle: ButtonStyle {
    var size: ToolbarControlSize = .compact
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, size: size, selected: selected)
    }

    private struct Face: View {
        let configuration: Configuration
        let size: ToolbarControlSize
        let selected: Bool
        @Environment(\.reviewPalette) private var palette
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.isFocused) private var isFocused
        @State private var hovered = false

        var body: some View {
            let foreground = Color(reviewHex: palette.foreground)
            let accent = Color(reviewHex: palette.accent)
            let shape = RoundedRectangle(cornerRadius: 5)
            let interactionOpacity = configuration.isPressed ? 0.15 : hovered ? 0.08 : 0
            configuration.label
                .font(.system(size: size.fontSize, weight: .medium))
                .foregroundStyle(selected ? accent : foreground)
                .frame(minWidth: size.height)
                .frame(height: size.height)
                .background(selected ? accent.opacity(0.2) : .clear, in: shape)
                .overlay { shape.fill(foreground.opacity(isEnabled ? interactionOpacity : 0)).allowsHitTesting(false) }
                .overlay { shape.strokeBorder(accent.opacity(isEnabled && isFocused ? 0.75 : 0), lineWidth: 1).allowsHitTesting(false) }
                .contentShape(Rectangle())
                .opacity(isEnabled ? 1 : 0.45)
                .onHover { hovered = $0 }
        }
    }
}

struct IconToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: { configuration.label }
            .buttonStyle(ToolbarCommandStyle(selected: configuration.isOn))
            .accessibilityAddTraits(.isToggle)
            .accessibilityValue(configuration.isOn ? "On" : "Off")
    }
}

struct ToolbarSegments<Selection: Hashable>: View {
    @Binding var selection: Selection
    let options: [Selection]
    let name: String
    var size: ToolbarControlSize = .compact
    let title: (Selection) -> String

    @Environment(\.reviewPalette) private var palette
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focusedOption: Selection?

    var body: some View {
        let accent = Color(reviewHex: palette.accent)
        let selectedText = selectedText
        HStack(spacing: 1) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button { selection = option } label: {
                    Text(title(option))
                        .font(.system(size: size.fontSize, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity).frame(height: size.height - 4)
                        .foregroundStyle(selected ? selectedText : Color(reviewHex: palette.foreground))
                        .background(selected ? accent : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focused($focusedOption, equals: option)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .modifier(ToolbarControlSurface())
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityElement(children: .contain).accessibilityLabel(name)
        .onMoveCommand { direction in
            guard let focusedOption, let index = options.firstIndex(of: focusedOption) else { return }
            let nextIndex = index + (direction == .left ? -1 : direction == .right ? 1 : 0)
            guard nextIndex != index, options.indices.contains(nextIndex) else { return }
            selection = options[nextIndex]
            self.focusedOption = options[nextIndex]
        }
    }

    private var selectedText: Color {
        let accent = NSColor(Color(reviewHex: palette.accent)).usingColorSpace(.sRGB)!
        let linear = [accent.redComponent, accent.greenComponent, accent.blueComponent].map { component in
            component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2] > 0.179 ? .black : .white
    }
}

struct DiffLayoutPicker: View {
    @Binding var unified: Bool

    var body: some View {
        ToolbarSegments(selection: $unified, options: [false, true], name: "Diff layout") { $0 ? "Unified" : "Split" }
            .frame(width: 132)
    }
}

@MainActor
enum GitRefIcon {
    static var branch: Image { branchImage.map(Image.init(nsImage:)) ?? Image(systemName: "arrow.triangle.branch") }
    static var commit: Image { commitImage.map(Image.init(nsImage:)) ?? Image(systemName: "circle.dotted") }

    private static let branchImage = template(named: "git-branch")
    private static let commitImage = template(named: "git-commit")

    private static func template(named name: String) -> NSImage? {
        guard let url = Bundle.module.url(forResource: name, withExtension: "svg", subdirectory: "Resources"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        image.size = NSSize(width: 14, height: 14)
        return image
    }
}
