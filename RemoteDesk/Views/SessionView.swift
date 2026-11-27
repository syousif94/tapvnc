import SwiftUI
import rootshellVNC

/// One connection to a saved Mac. The engine, video, audio, input and HUD all come from rootshellVNC.
struct SessionView: View {
    let host: Host
    @Environment(\.dismiss) private var dismiss
    @Environment(HostStore.self) private var store

    @State private var session: VNCSession?
    @State private var clipboard: VNCClipboardSynchronizer?
    @State private var password = ""
    @State private var needsPassword = false
    @State private var wasConnected = false

    private var title: String { host.name.isEmpty ? host.address : host.name }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let session {
                content(session)
            }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .alert("Sign in to \(title)", isPresented: $needsPassword) {
            SecureField("Password", text: $password)
            Button("Cancel", role: .cancel) { if session == nil { dismiss() } }
            Button("Connect") { Task { await start() } }
        } message: {
            Text(host.username.isEmpty ? "VNC password" : "macOS account: \(host.username)")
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
        .onChange(of: session?.connectionState) { _, state in
            guard let state else { return }
            if state.isConnected { wasConnected = true }
            // The HUD's close button ends the session; leave once it's gone.
            if wasConnected, state == .disconnected { dismiss() }
        }
        .onDisappear { session?.disconnect() }
    }

    @ViewBuilder
    private func content(_ session: VNCSession) -> some View {
        switch session.connectionState {
        case .connected, .reconnecting:
            RemoteDesktopView(
                session: session,
                isFullScreen: true,
                clipboardSynchronizer: clipboard)
                .ignoresSafeArea()
        case .connecting:
            ConnectionStatusOverlay(session: session)
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't connect", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { needsPassword = true }
                Button("Close") { dismiss() }
            }
            .foregroundStyle(.white)
        case .idle, .disconnecting, .disconnected:
            ProgressView().tint(.white)
        }
    }

    private func start() async {
        session?.disconnect()
        let s = VNCSession(configuration: host.configuration)
        session = s
        clipboard = VNCClipboardSynchronizer(session: s)
        wasConnected = false
        let pw = password
        password = ""
        do {
            try await s.connect(credentials: host.credentials(password: pw))
        } catch {
            // The session reports the failure through `connectionState`.
        }
        if s.connectionState.isConnected {
            store.markConnected(host.id)
            if host.rememberPassword && !pw.isEmpty {
                Keychain.setPassword(pw, for: host.id)
            }
        }
    }
}
