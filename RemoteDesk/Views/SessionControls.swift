import SwiftUI
import rootshellVNC

/// A glass button group pinned to the bottom-trailing corner: a keyboard toggle, and a menu button
/// that morphs the whole group into a panel of session actions. Special keys live in `ModifierBar`.
struct SessionControls: View {
    let title: String
    /// "Local" or "Tailscale".
    var route: String?
    var isLinux = false
    let session: (any RemoteSession)?
    @Binding var inputMode: InputMode
    @Binding var showKeyboard: Bool
    @Binding var showStats: Bool
    /// Owned by the parent so it can collapse the panel when a tap lands outside it.
    @Binding var expanded: Bool
    var onDictate: () -> Void
    var onUpload: () -> Void
    var onDownloads: () -> Void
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
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title).font(.headline).lineLimit(1)
                        if let route {
                            Label(route, systemImage: route == "Tailscale" ? "point.3.filled.connected.trianglepath.dotted" : "wifi")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(.quaternary, in: Capsule())
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                    if showStats, let s = session?.stats {
                        Text(String(format: "%.0f fps · %.1f Mb/s %@", s.framesPerSecond, s.megabitsPerSecond, s.pixelFormat))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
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
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 8)

            ScrollView {
                VStack(spacing: 0) {
                    row(inputMode == .trackpad ? "Trackpad" : "Touch", inputMode.icon,
                        detail: "Input") {
                        inputMode = inputMode == .trackpad ? .touch : .trackpad
                    }
                    row("Dictate", "mic") { close(then: onDictate) }
                    row(isLinux ? "Activities" : "Spotlight", "magnifyingglass", detail: isLinux ? "Super" : "⌘Space") {
                        session?.spotlight()
                        setExpanded(false)
                    }
                    divider
                    row("Upload Files…", "square.and.arrow.up") { close(then: onUpload) }
                        .disabled(session?.fileTransfers.canUpload != true)
                    row("Downloads", "square.and.arrow.down",
                        detail: activeTransfers > 0 ? "\(activeTransfers) active" : nil) { close(then: onDownloads) }
                    divider
                    if let session {
                        if PiPController.isSupported {
                            row(session.pip.isActive ? "Exit Picture in Picture" : "Picture in Picture",
                                session.pip.isActive ? "pip.exit" : "pip.enter") {
                                session.pip.toggle()
                                setExpanded(false)
                            }
                            .disabled(!session.pip.isPossible && !session.pip.isActive)
                        }
                        row(session.audioMuted ? "Unmute" : "Mute",
                            session.audioMuted ? "speaker.slash" : "speaker.wave.2") { session.audioMuted.toggle() }
                        row("Refresh", "arrow.clockwise") { session.refreshVideo() }
                    }
                    row("Stats", "speedometer", checked: showStats) { showStats.toggle() }
                    divider

                    HStack(spacing: 12) {
                        Image(systemName: "cursorarrow").font(.caption).frame(width: 24)
                        Slider(value: $cursorScale, in: 0.5...3, step: 0.25)
                        Image(systemName: "cursorarrow").font(.title3)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Cursor Size")

                    divider
                    row("Disconnect", "power", role: .destructive, action: onDisconnect)
                }
                .padding(.bottom, 6)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: 300)
        .frame(maxHeight: 560)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var activeTransfers: Int {
        session?.fileTransfers.transfers.filter(\.isActive).count ?? 0
    }

    private var divider: some View {
        Divider().padding(.leading, 52).padding(.vertical, 4)
    }

    private func close(then action: @escaping () -> Void) {
        setExpanded(false)
        action()
    }

    /// A menu-style row: icon, title, optional trailing detail or checkmark.
    private func row(_ title: String, _ systemImage: String, detail: String? = nil, checked: Bool = false,
                     role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.body.weight(.medium))
                    .frame(width: 24)
                Text(title)
                Spacer(minLength: 8)
                if let detail {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
                if checked {
                    Image(systemName: "checkmark").font(.subheadline.weight(.semibold))
                }
            }
            .foregroundStyle(role == .destructive ? Color.red : .primary)
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(MenuRowStyle())
    }
}

/// A faint full-width highlight while pressed, like a system menu row.
private struct MenuRowStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? 1 : 0.4)
            .background(configuration.isPressed ? Color.primary.opacity(0.1) : .clear)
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
