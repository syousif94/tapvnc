import SwiftUI

struct HostListView: View {
    @Environment(HostStore.self) private var store
    @Environment(BonjourDiscovery.self) private var discovery

    @State private var editing: Host?
    @State private var connecting: Host?

    var body: some View {
        NavigationStack {
            List {
                Section("Saved") {
                    if store.hosts.isEmpty {
                        ContentUnavailableView("No Macs yet", systemImage: "desktopcomputer",
                            description: Text("Add one, or pick from Nearby below."))
                    }
                    ForEach(store.hosts) { host in
                        HostRow(host: host)
                            .contentShape(Rectangle())
                            .onTapGesture { connecting = host }
                            .swipeActions(edge: .leading) {
                                Button("Edit") { editing = host }.tint(.blue)
                            }
                    }
                    .onDelete(perform: store.delete)
                }

                Section {
                    ForEach(discovery.found) { item in
                        Button {
                            Task {
                                let ip = await discovery.resolveIPv4(item) ?? ""
                                editing = Host(name: item.id, address: ip)
                            }
                        } label: {
                            Label(item.id, systemImage: "wifi")
                        }
                    }
                } header: {
                    HStack {
                        Text("Nearby")
                        if discovery.isBrowsing { ProgressView().controlSize(.mini) }
                    }
                }
            }
            .navigationTitle("TapVNC")
            .toolbar {
                Button {
                    editing = Host(name: "", address: "")
                } label: {
                    Image(systemName: "plus")
                }
            }
            .sheet(item: $editing) { host in
                HostEditorView(host: host) { store.upsert($0) }
            }
            .fullScreenCover(item: $connecting) { host in
                // Re-inject explicitly: on Mac (Designed for iPad) the full-screen
                // cover's hosting controller doesn't inherit the parent environment.
                SessionView(host: host)
                    .environment(store)
            }
            .onAppear { discovery.start() }
        }
    }
}

private struct HostRow: View {
    let host: Host
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: host.kind == .highPerformance ? "bolt.horizontal.fill" : "desktopcomputer")
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(host.name.isEmpty ? host.address : host.name).font(.headline)
                Text(host.username.isEmpty ? host.address : "\(host.username)@\(host.address)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let d = host.lastConnected {
                Text(d, style: .relative).font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
    }
}
