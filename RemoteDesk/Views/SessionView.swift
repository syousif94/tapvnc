import SwiftUI
import UniformTypeIdentifiers
import rootshellVNC

enum InputMode: String, CaseIterable, Identifiable {
    case trackpad, touch
    var id: String { rawValue }
    var icon: String { self == .trackpad ? "rectangle.and.hand.point.up.left" : "hand.point.up.left" }
}

struct SessionView: View {
    let host: Host
    @Environment(\.dismiss) private var dismiss
    @Environment(HostStore.self) private var store
    @Environment(BonjourDiscovery.self) private var discovery

    @State private var session: (any RemoteSession)?
    @State private var password = ""
    @State private var needsPassword = false
    @State private var inputMode: InputMode = .trackpad
    @State private var showKeyboard = false
    @State private var modifiers: Modifiers = []
    @State private var showStats = false
    @State private var controlsExpanded = false
    @State private var dictation = Dictation()
    @State private var pickingUpload = false
    @State private var showDownloads = false
    @State private var router = ConnectionRouter()
    @State private var trust = CertificateTrust()
    /// Held in memory only, so the session can move between local and Tailscale on its own.
    @State private var activePassword: String?
    @State private var switchingRoute = false
    /// Full-screen size ignoring the software keyboard, so the picture keeps its scale and slides
    /// up (instead of shrinking) when the keyboard appears.
    @State private var layoutSize: CGSize = .zero

    private var title: String { host.name.isEmpty ? host.address : host.name }

    var body: some View {
        // The key bar gets its own row above the keyboard, so it shrinks the picture's space
        // instead of covering part of it.
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    // While the controls panel is open, a tap anywhere else closes it (and isn't
                    // forwarded to the remote machine).
                    if controlsExpanded {
                        Color.clear
                            .contentShape(Rectangle())
                            .ignoresSafeArea()
                            .onTapGesture {
                                withAnimation(.spring(duration: 0.35)) { controlsExpanded = false }
                            }
                    }
                }
                .overlay(alignment: .top) {
                    VStack(spacing: 8) {
                        if dictation.isActive {
                            DictationBar(dictation: dictation) { text in
                                if !text.isEmpty { session?.type(text, modifiers: []) }
                            }
                        }
                        if let session, session.fileTransfers.transfers.contains(where: \.isActive) {
                            TransfersPill(transfers: session.fileTransfers) { showDownloads = true }
                        }
                    }
                    .padding(.top, 12)
                    .padding(.horizontal, 12)
                    .animation(.spring(duration: 0.3), value: dictation.isActive)
                }
                .overlay(alignment: .bottomTrailing) {
                    SessionControls(
                        title: title,
                        route: session?.endpoint.route.rawValue,
                        isLinux: host.kind == .linux,
                        session: session,
                        inputMode: $inputMode,
                        showKeyboard: $showKeyboard,
                        showStats: $showStats,
                        expanded: $controlsExpanded,
                        dictation: dictation,
                        onMic: {
                            if dictation.phase == .listening {
                                let text = dictation.finish()
                                if !text.isEmpty { session?.type(text, modifiers: []) }
                            } else if dictation.isActive {
                                dictation.cancel()
                            } else {
                                dictation.start()
                            }
                        },
                        onUpload: { pickingUpload = true },
                        onDownloads: { showDownloads = true },
                        onDisconnect: { session?.disconnect(); dismiss() })
                        .padding(12)
                        // Hug the physical screen edge rather than the (wide, on Duo) side insets.
                        // The view must fill the container so its edges reach the safe area and
                        // `ignoresSafeArea` can extend it; a small view wouldn't be affected.
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .ignoresSafeArea(.container, edges: .horizontal)
                }

            if showKeyboard, let session, case .connected = session.state {
                ModifierBar(modifiers: $modifiers, tapKey: { tapKey($0) },
                            onSpotlight: { session.spotlight() }) {
                    if let s = UIPasteboard.general.string { session.sendClipboard(s) }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .ignoresSafeArea(.container, edges: .horizontal)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.3), value: showKeyboard)
        .background(Color.black.ignoresSafeArea())
        .background {
            Color.clear
                .ignoresSafeArea()
                .onGeometryChange(for: CGSize.self) { $0.size } action: { layoutSize = $0 }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .fileImporter(isPresented: $pickingUpload, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, let session else { return }
            session.upload(Self.stageForUpload(urls))
        }
        .sheet(isPresented: $showDownloads) {
            if let session { DownloadsView(transfers: session.fileTransfers) }
        }
        .onDisappear { dictation.cancel() }
        .alert("Sign in to \(title)", isPresented: $needsPassword) {
            SecureField("Password", text: $password)
            Button("Cancel", role: .cancel) { if session == nil { dismiss() } }
            Button("Connect") { Task { await start() } }
        } message: {
            if host.kind == .highPerformance || !host.username.isEmpty {
                Text("\(host.kind == .linux ? "Account" : "macOS account"): \(host.username.isEmpty ? "?" : host.username)")
            } else {
                Text("VNC password")
            }
        }
        .alert(trust.question?.changed == true ? "Certificate Changed" : "Trust This Computer?",
               isPresented: Binding(get: { trust.question != nil }, set: { if !$0 { trust.answer(false) } })) {
            Button("Cancel", role: .cancel) { trust.answer(false) }
            Button(trust.question?.changed == true ? "Trust New Certificate" : "Trust") { trust.answer(true) }
        } message: {
            if let q = trust.question {
                Text((q.changed
                      ? "The certificate for \(q.host) is different from the one you trusted before. Only continue if you expected this.\n\n"
                      : "\(q.host) uses a certificate this device can't verify.\n\n")
                     + "SHA-256: \(q.fingerprint)")
            }
        }
        // Network changed (Wi-Fi joined or lost): move to the better route if there is one.
        .onAppear {
            router.onNetworkChange = {
                Task {
                    try? await Task.sleep(for: .seconds(1.5))   // let Bonjour catch up
                    await reconsiderRoute()
                }
            }
        }
        // Stuck reconnecting: try the other route.
        .task(id: session?.isReconnecting == true) {
            guard session?.isReconnecting == true else { return }
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, session?.isReconnecting == true else { return }
            await reconsiderRoute()
        }
        .task {
            // Use the saved password if there is one; otherwise ask.
            if host.rememberPassword, let saved = Keychain.password(for: host.id) {
                password = saved
                await start()
            } else {
                needsPassword = true
            }
        }
        .onDisappear { session?.disconnect() }
    }

    @ViewBuilder
    private var content: some View {
        ZStack {
            if let session {
                switch session.state {
                case .connected:
                    RemoteCanvas(session: session, inputMode: inputMode, layoutSize: layoutSize)
                        .overlay {
                            if session.isReconnecting {
                                ReconnectingOverlay()
                                    .transition(.opacity)
                            }
                        }
                        .animation(.easeInOut(duration: 0.25), value: session.isReconnecting)
                    KeyboardCapture(
                        showSoftwareKeyboard: showKeyboard,
                        onKey: { sym, down in session.key(sym, down: down) },
                        onText: { text in
                            session.type(text, modifiers: modifiers)
                            modifiers = []
                        },
                        onBackspace: { tapKey(Keysym.backspace) })
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                default:
                    if session.hasPicture {
                        // Already had a picture: keep the last frame up, frozen, under the status.
                        RemoteCanvas(session: session, inputMode: inputMode, layoutSize: layoutSize)
                            .allowsHitTesting(false)
                            .overlay { overPicture(session.state).transition(.opacity) }
                    } else {
                        // Centre status text across the whole screen, not just the safe area. Applied
                        // here rather than on the ZStack so `RemoteCanvas` still sees the real insets.
                        status(session.state)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .ignoresSafeArea(.container, edges: .horizontal)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func status(_ state: SessionState) -> some View {
        switch state {
        case .failed(let msg):
            ContentUnavailableView {
                Label("Couldn't connect", systemImage: "exclamationmark.triangle")
            } description: {
                Text(msg)
            } actions: {
                Button("Try Again") { needsPassword = true }
                Button("Close") { dismiss() }
            }
            .foregroundStyle(.white)
        case .disconnected:
            ProgressView("Disconnected").tint(.white).foregroundStyle(.white)
        default:
            ProgressView(statusText(state)).tint(.white).foregroundStyle(.white)
        }
    }

    /// Status shown over the frozen last picture.
    @ViewBuilder
    private func overPicture(_ state: SessionState) -> some View {
        switch state {
        case .failed(let msg):
            BlurBackdrop(radius: 380) {
                ContentUnavailableView {
                    Label("Couldn't connect", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(msg)
                } actions: {
                    Button("Try Again") { needsPassword = true }
                    Button("Close") { dismiss() }
                }
                .foregroundStyle(.white)
            }
        case .disconnected:
            BlurBackdrop(radius: 380) {
                ContentUnavailableView {
                    Label("Disconnected", systemImage: "wifi.slash")
                } actions: {
                    Button("Reconnect") { needsPassword = true }
                    Button("Close") { dismiss() }
                }
                .foregroundStyle(.white)
            }
        default:
            ReconnectingOverlay()
        }
    }

    /// Copies picked files out of their security scope so the upload can read them later.
    private static func stageForUpload(_ urls: [URL]) -> [URL] {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "Uploads/\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return urls.compactMap { url in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let copy = folder.appending(path: url.lastPathComponent)
            return (try? FileManager.default.copyItem(at: url, to: copy)) != nil ? copy : nil
        }
    }

    /// Key-bar keys honour the latched modifiers, then release them.
    private func tapKey(_ keysym: UInt32) {
        guard let session else { return }
        for m in modifiers.keysyms { session.key(m, down: true) }
        session.key(keysym, down: true)
        session.key(keysym, down: false)
        for m in modifiers.keysyms.reversed() { session.key(m, down: false) }
        modifiers = []
    }

    /// The saved host as it is now (a trusted certificate or address may have been saved meanwhile).
    private var currentHost: Host { store.hosts.first { $0.id == host.id } ?? host }

    private func start() async {
        let pw = password
        password = ""
        activePassword = pw
        let (best, all) = await router.best(for: currentHost, discovery: discovery)
        // Best route first, then the rest, so an unreachable local address falls back to Tailscale.
        let order = (best.map { [$0] } ?? []) + all.filter { $0 != best }
        for (i, endpoint) in order.enumerated() {
            let s = await connect(to: endpoint, password: pw)
            guard case .failed(let message) = s.state, i < order.count - 1,
                  !Self.isSignInFailure(message) else { break }
        }
        if order.isEmpty { session = nil; needsPassword = false; dismiss() }
    }

    @discardableResult
    private func connect(to endpoint: Endpoint, password pw: String) async -> any RemoteSession {
        let previous = session
        previous?.disconnect()
        trust.trusted = currentHost.trustedCertificate
        let id = host.id
        trust.onTrust = { [store] fp in store.update(id) { $0.trustedCertificate = fp } }
        let s = SessionFactory.make(for: currentHost, endpoint: endpoint, trust: trust, previous: previous)
        session = s
        await s.connect(password: pw)
        if case .connected = s.state {
            remember(endpoint)
            if host.rememberPassword && !pw.isEmpty {
                Keychain.setPassword(pw, for: host.id)
            }
        }
        return s
    }

    /// Re-picks the route; switches when the current one is struggling, or when local becomes
    /// available while on Tailscale. The last picture stays up while it moves.
    private func reconsiderRoute() async {
        guard !switchingRoute, let pw = activePassword, let current = session else { return }
        switchingRoute = true
        defer { switchingRoute = false }
        let healthy = !current.isReconnecting && { if case .connected = current.state { true } else { false } }()
        let (best, _) = await router.best(for: currentHost, discovery: discovery)
        guard let best, best.address != current.endpoint.address else { return }
        let upgrade = best.route == .local && current.endpoint.route == .tailscale
        guard !healthy || upgrade else { return }
        let s = await connect(to: best, password: pw)
        // A failed upgrade shouldn't cost a working connection: go back to where we were.
        if upgrade, case .failed = s.state {
            await connect(to: current.endpoint, password: pw)
        }
    }

    /// Saves what was learned: when it connected, and the Bonjour name for finding it next time.
    private func remember(_ endpoint: Endpoint) {
        let service = endpoint.route == .local ? ConnectionRouter.service(for: currentHost, in: discovery) : nil
        store.update(host.id) { h in
            h.lastConnected = .now
            if let service, h.bonjourName == nil { h.bonjourName = service.id }
        }
    }

    /// A wrong password won't be fixed by trying another route.
    private static func isSignInFailure(_ message: String) -> Bool {
        let m = message.lowercased()
        return ["auth", "password", "credential", "denied", "rejected", "certificate"].contains { m.contains($0) }
    }

    private func statusText(_ s: SessionState) -> String {
        switch s {
        case .connecting: "Connecting…"
        case .authenticating: "Signing in and starting the stream…"
        default: ""
        }
    }
}

/// Shown over the last picture while the connection recovers: a white spinner on a soft,
/// radially fading blur. Swallows touches so nothing is sent to a half-open connection.
private struct ReconnectingOverlay: View {
    var body: some View {
        BlurBackdrop {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
        }
        .accessibilityLabel("Reconnecting")
    }
}

/// A dark blur that's strongest in the middle and fades out toward the edges, with content centred on it.
private struct BlurBackdrop<Content: View>: View {
    var radius: CGFloat = 220
    @ViewBuilder var content: Content

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .mask {
                    RadialGradient(
                        colors: [.black, .black.opacity(0.85), .clear],
                        center: .center, startRadius: 0, endRadius: radius)
                }
            content
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
    }
}
