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
                    TextField("macOS username", text: $host.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("Remember Password", isOn: $host.rememberPassword)
                } header: {
                    Text("Sign In")
                } footer: {
                    Text("For a Mac, the short or full name of an account on it. Leave empty to sign in with a VNC password instead."
                         + (host.rememberPassword
                            ? " You'll be asked for the password the first time you connect; it's then kept in this device's Keychain."
                            : " You'll be asked for the password each time you connect."))
                }
                Section {
                    Picker("Mode", selection: $host.kind) {
                        ForEach(SessionKind.allCases) { Text($0.label).tag($0) }
                    }
                } footer: {
                    Text(host.kind.footer)
                }
                Section {
                    Toggle("Match This Device", isOn: $host.matchDevice)
                    Toggle("Play Mac Audio", isOn: $host.audio)
                } header: {
                    Text("Display")
                } footer: {
                    Text(host.matchDevice
                         ? "Supported Macs create a private display shaped like this screen."
                         : "Show the Mac's own display at its current size.")
                }
            }
            .navigationTitle(host.name.isEmpty ? "New Mac" : host.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { onSave(host); dismiss() }
                        .disabled(host.address.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}
