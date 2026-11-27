import SwiftUI

struct HostEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State var host: Host
    var onSave: (Host) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Mac") {
                    TextField("Name", text: $host.name)
                    TextField("IP address or hostname", text: $host.address)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Port", value: $host.port, format: .number.grouping(.never))
                        .keyboardType(.numberPad)
                }
                Section {
                    TextField(host.kind == .vnc ? "macOS username (optional)" : "macOS username", text: $host.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("Remember Password", isOn: $host.rememberPassword)
                } header: {
                    Text("Sign In")
                } footer: {
                    Text((host.kind == .vnc
                          ? "For a Mac, the short or full name of an account on it. Leave empty to sign in with a VNC password instead."
                          : "The short or full name of an account on that Mac.")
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
                Section {
                    Picker("Type", selection: $host.kind) {
                        ForEach(SessionKind.allCases) { Text($0.label).tag($0) }
                    }
                } footer: {
                    Text(host.kind == .highPerformance
                         ? "HEVC video and audio over UDP. Needs a Mac with Screen Sharing on, and a fast, low-latency network."
                         : "Standard VNC over TCP. Works with any VNC server, including Screen Sharing on any Mac. Shows the Mac's own display; no audio.")
                }
            }
            .navigationTitle(host.name.isEmpty ? "New Mac" : host.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { onSave(host); dismiss() }
                        .disabled(host.address.trimmingCharacters(in: .whitespaces).isEmpty ||
                                  (host.kind == .highPerformance && host.username.isEmpty))
                }
            }
        }
    }
}
