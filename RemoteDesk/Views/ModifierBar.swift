import SwiftUI

/// Glass key bar shown above the on-screen keyboard: special keys, sticky modifiers, arrows and
/// paste-to-remote.
struct ModifierBar: View {
    @Binding var modifiers: Modifiers
    var tapKey: (UInt32) -> Void
    var onSpotlight: () -> Void
    var onPaste: () -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                key("esc") { tapKey(Keysym.escape) }
                key("tab") { tapKey(Keysym.tab) }
                key("⌘␣", action: onSpotlight)
                    .accessibilityLabel("Spotlight")
                separator
                toggle("⌃", .control)
                toggle("⌥", .option)
                toggle("⇧", .shift)
                toggle("⌘", .command)
                separator
                key(systemImage: "arrow.left")  { tapKey(Keysym.left) }
                key(systemImage: "arrow.up")    { tapKey(Keysym.up) }
                key(systemImage: "arrow.down")  { tapKey(Keysym.down) }
                key(systemImage: "arrow.right") { tapKey(Keysym.right) }
                separator
                key(systemImage: "doc.on.clipboard", action: onPaste)
                    .accessibilityLabel("Paste to Mac")
            }
            .padding(.horizontal, 10)
        }
        .frame(height: 48)
        .clipShape(Capsule())
        .glassSurface(in: Capsule())
    }

    private var separator: some View {
        Divider().frame(height: 20).padding(.horizontal, 4)
    }

    private func key(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.callout.weight(.medium).monospaced()).frame(minWidth: 44, minHeight: 36)
        }
        .buttonStyle(KeyBarButtonStyle(isOn: false))
    }

    private func key(systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage).font(.body.weight(.medium)).frame(minWidth: 38, minHeight: 36)
        }
        .buttonStyle(KeyBarButtonStyle(isOn: false))
    }

    /// Sticky modifier: applies to the next typed text or key-bar key, then releases.
    private func toggle(_ glyph: String, _ m: Modifiers) -> some View {
        let on = modifiers.contains(m)
        return Button {
            if on { modifiers.remove(m) } else { modifiers.insert(m) }
        } label: {
            Text(glyph).font(.title3).frame(minWidth: 40, minHeight: 36)
        }
        .buttonStyle(KeyBarButtonStyle(isOn: on))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Borderless toolbar key: a tinted pill when latched, a faint highlight while pressed.
private struct KeyBarButtonStyle: ButtonStyle {
    var isOn: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isOn ? Color.accentColor : .primary)
            .background {
                Capsule().fill(isOn ? Color.accentColor.opacity(0.2)
                               : configuration.isPressed ? Color.primary.opacity(0.12) : .clear)
            }
            .contentShape(Capsule())
    }
}
