import SwiftUI

struct BrowserDisclosureButton: View {
    let isCollapsed: Bool
    let isEnabled: Bool
    let identifier: String
    var disabledHelp = "Nothing to expand or collapse"
    let action: () -> Void

    var body: some View {
        let title = isCollapsed ? "Expand all" : "Collapse all"
        Button(action: action) {
            Image(systemName: isCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
                .frame(width: 26, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(.secondary)
        .help(isEnabled ? title : disabledHelp)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
        .disabled(!isEnabled)
    }
}
