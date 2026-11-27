import SwiftUI

struct HostEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State var host: Host
    var onSave: (Host) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $host.name)
                    TextField("Local IP address or hostname", text: $host.address)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Tailscale address (optional)", text: $host.tailscaleAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Port", value: $host.port, format: .number.grouping(.never))
                        .keyboardType(.numberPad)
                } header: {
                    Text(host.kind == .linux ? "Computer" : "Mac")
                } footer: {
                    Text("TapVNC uses the local address on the same network and Tailscale (a MagicDNS name or 100.x address) everywhere else, and switches between them as you move."
                         + (host.bonjourName.map { " Found nearby as “\($0)”." } ?? ""))
                }
                Section {
                    TextField(usernamePrompt, text: $host.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("Remember Password", isOn: $host.rememberPassword)
                } header: {
                    Text("Sign In")
                } footer: {
                    Text(signInFooter
                         + (host.rememberPassword
                            ? " You'll be asked for the password the first time you connect; it's then kept in this device's Keychain."
                            : " You'll be asked for the password each time you connect."))
                }
                if host.kind == .highPerformance {
                    Section {
                        Picker("Resolution", selection: $host.display) {
                            ForEach(DisplayMode.allCases) { Text($0.label).tag($0) }
                        }
                        Toggle("Play Mac Audio", isOn: $host.audio)
                    } header: {
                        Text("Virtual Display")
                    } footer: {
                        Text("The Mac creates a private Retina display at this size.")
                    }
                }
                if host.kind == .linux {
                    Section {
                        Toggle("⌘ Sends Control", isOn: $host.commandAsControl)
                    } header: {
                        Text("Keyboard")
                    } footer: {
                        Text("⌘C, ⌘V, ⌘Z and other shortcuts work like on a Mac. Turn off to send ⌘ as the Super key.")
                    }
                    if host.trustedCertificate != nil {
                        Section {
                            Button("Forget Trusted Certificate", role: .destructive) { host.trustedCertificate = nil }
                        }
                    }
                }
                Section {
                    Picker("Type", selection: $host.kind) {
                        ForEach(SessionKind.allCases) { Text($0.label).tag($0) }
                    }
                } footer: {
                    Text(typeFooter)
                }
            }
            .navigationTitle(host.name.isEmpty ? "New Mac" : host.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { onSave(host); dismiss() }
                        .disabled((host.address.trimmingCharacters(in: .whitespaces).isEmpty
                                   && host.tailscaleAddress.trimmingCharacters(in: .whitespaces).isEmpty) ||
                                  (host.kind == .highPerformance && host.username.isEmpty))
                }
            }
        }
    }

    private var usernamePrompt: String {
        switch host.kind {
        case .highPerformance: "macOS username"
        case .vnc: "macOS username (optional)"
        case .linux: "Username (optional)"
        }
    }

    private var signInFooter: String {
        switch host.kind {
        case .highPerformance: "The short or full name of an account on that Mac."
        case .vnc: "For a Mac, the short or full name of an account on it. Leave empty to sign in with a VNC password instead."
        case .linux: "Leave empty for a VNC password. Servers that use VeNCrypt (TigerVNC, GNOME Remote Desktop) can take a username and password."
        }
    }

    private var typeFooter: String {
        switch host.kind {
        case .highPerformance:
            "HEVC video and audio over UDP. Needs a Mac with Screen Sharing on, and a fast, low-latency network."
        case .vnc:
            "Standard VNC over TCP. Works with any VNC server, including Screen Sharing on any Mac. Shows the Mac's own display; no audio."
        case .linux:
            "Any VNC server on Linux: TigerVNC, x11vnc, wayvnc, GNOME or KDE remote desktop. Encrypted (VeNCrypt/TLS) when the server offers it."
        }
    }
}
