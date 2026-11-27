import SwiftUI

/// A glass button group pinned to the bottom-trailing corner: a keyboard toggle, and a menu button
/// that morphs the whole group into a panel of session actions. Special keys live in `ModifierBar`.
struct SessionControls: View {
    let title: String
    let session: (any RemoteSession)?
    @Binding var inputMode: InputMode
    @Binding var showKeyboard: Bool
    @Binding var showStats: Bool
    /// Owned by the parent so it can collapse the panel when a tap lands outside it.
    @Binding var expanded: Bool
    var onDisconnect: () -> Void

    @AppStorage("cursorScale") private var cursorScale: Double = 1
    @Namespace private var glassNamespace

    var body: some View {
        // The group and the panel share one glass ID, so the capsule morphs into the panel and back.
        GlassGroup(spacing: 12) {
            if expanded {
                panel
                    .glassSurface(in: RoundedRectangle(cornerRadius: 28, style: .continuous),
                                  id: "controls", namespace: glassNamespace)
                    .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .bottomTrailing)))
            } else {
                buttonGroup
                    .glassSurface(in: Capsule(), interactive: true, id: "controls", namespace: glassNamespace)
                    .transition(.opacity)
            }
        }
    }

    private func setExpanded(_ value: Bool) {
        withAnimation(.spring(duration: 0.35)) { expanded = value }
    }

    /// The keyboard toggle and the menu button, sharing one glass capsule. Icon frames are kept
    /// narrow so the gap between the icons matches the padding at the capsule's ends.
    private var buttonGroup: some View {
        HStack(spacing: 6) {
            Button {
                showKeyboard.toggle()
            } label: {
                Image(systemName: showKeyboard ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(showKeyboard ? Color.accentColor : .primary)
                    .frame(width: 34, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showKeyboard ? "Hide Keyboard" : "Show Keyboard")

            Button {
                setExpanded(true)
            } label: {
                // Vertical ellipsis; rotated so it also works before the `ellipsis.vertical` symbol existed.
                Image(systemName: "ellipsis")
                    .rotationEffect(.degrees(90))
                    .font(.title3.weight(.semibold))
                    .frame(width: 34, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show Controls")
        }
        .padding(.horizontal, 12)
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).lineLimit(1)
                    if showStats, let s = session?.stats {
                        Text(String(format: "%.0f fps · %.1f Mb/s %@", s.framesPerSecond, s.megabitsPerSecond, s.pixelFormat))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Button(role: .destructive, action: onDisconnect) {
                    Label("Disconnect", systemImage: "power")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.red)
                // Keep the button at its natural size; a long title truncates instead.
                .fixedSize()

                Button {
                    setExpanded(false)
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Hide Controls")
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 8)], spacing: 8) {
                action(inputMode.rawValue.capitalized, inputMode.icon, isOn: false) {
                    inputMode = inputMode == .trackpad ? .touch : .trackpad
                }
                if let session {
                    action("Refresh", "arrow.clockwise", isOn: false) { session.refreshVideo() }
                    action(session.audioMuted ? "Unmute" : "Mute",
                           session.audioMuted ? "speaker.slash" : "speaker.wave.2",
                           isOn: session.audioMuted) { session.audioMuted.toggle() }
                }
                if let session, PiPController.isSupported {
                    action("PiP", session.pip.isActive ? "pip.exit" : "pip.enter",
                           isOn: session.pip.isActive) {
                        session.pip.toggle()
                        setExpanded(false)
                    }
                    .disabled(!session.pip.isPossible && !session.pip.isActive)
                }
                action("Stats", "speedometer", isOn: showStats) { showStats.toggle() }
            }

            HStack(spacing: 10) {
                Image(systemName: "cursorarrow").font(.caption)
                Slider(value: $cursorScale, in: 0.5...3, step: 0.25)
                Image(systemName: "cursorarrow").font(.title3)
            }
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Cursor Size")
        }
        .padding(16)
        .frame(maxWidth: 340)
    }

    private func action(_ title: String, _ systemImage: String, isOn: Bool,
                        perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            VStack(spacing: 4) {
                Image(systemName: systemImage).font(.title3).frame(height: 24)
                Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, minHeight: 52)
        }
        .buttonStyle(.bordered)
        .tint(isOn ? .accentColor : .secondary)
    }
}

/// Wraps content in a `GlassEffectContainer` where Liquid Glass is available so shapes can morph.
private struct GlassGroup<Content: View>: View {
    var spacing: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}

extension View {
    /// Liquid Glass on iOS 26 and later; a translucent material on earlier systems. Pass `id` and
    /// `namespace` to let the surface morph with others in the same `GlassEffectContainer`.
    @ViewBuilder
    func glassSurface(in shape: some Shape, interactive: Bool = false,
                      id: String? = nil, namespace: Namespace.ID? = nil) -> some View {
        if #available(iOS 26, *) {
            if let id, let namespace {
                self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
                    .glassEffectID(id, in: namespace)
            } else {
                self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
            }
        } else {
            self.background(.ultraThinMaterial, in: shape)
        }
    }
}
