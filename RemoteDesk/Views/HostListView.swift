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
                        ContentUnavailableView("No computers yet", systemImage: "desktopcomputer",
                            description: Text("Add one, or pick from Nearby below."))
                    }
                    ForEach(store.hosts) { host in
                        HostRow(host: host,
                                isNearby: ConnectionRouter.service(for: host, in: discovery) != nil)
                            .contentShape(Rectangle())
                            .onTapGesture { connecting = host }
                            .swipeActions(edge: .leading) {
                                Button("Edit") { editing = host }.tint(.blue)
                            }
                    }
                    .onDelete(perform: store.delete)
                }

                Section {
                    ForEach(unsavedNearby) { item in
                        Button {
                            Task {
                                let ip = await discovery.resolveIPv4(item) ?? ""
                                var h = Host(name: item.id, address: ip)
                                h.bonjourName = item.id
                                editing = h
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
                    .environment(discovery)
            }
            .onAppear { discovery.start() }
        }
    }

    /// Nearby computers that aren't saved yet.
    private var unsavedNearby: [BonjourDiscovery.Found] {
        discovery.found.filter { item in
            !store.hosts.contains { ConnectionRouter.service(for: $0, in: discovery)?.id == item.id }
        }
    }
}

private struct HostRow: View {
    let host: Host
    var isNearby: Bool

    var body: some View {
        HStack(spacing: 14) {
            Thumbnail(host: host)
            VStack(alignment: .leading, spacing: 3) {
                Text(host.name.isEmpty ? host.address : host.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if isNearby { chip("Nearby", "wifi") }
                    if host.tailscaleEndpoint != nil { chip("Tailscale", "point.3.filled.connected.trianglepath.dotted") }
                    if let d = host.lastConnected {
                        Text(d, style: .relative).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
    }

    private var subtitle: String {
        let address = host.address.isEmpty ? host.tailscaleAddress : host.address
        return host.username.isEmpty ? address : "\(host.username)@\(address)"
    }

    private func chip(_ title: String, _ icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(.quaternary, in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}

/// The last screen seen on the host, or its type icon before the first connection.
private struct Thumbnail: View {
    let host: Host

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        ZStack {
            if let image = Thumbnails.shared.image(for: host.id) {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Color(.secondarySystemFill)
                Image(systemName: host.kind.icon)
                    .font(.title2)
                    .foregroundStyle(.tint)
            }
        }
        .frame(width: 112, height: 70)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.separator, lineWidth: 0.5))
        .overlay(alignment: .bottomTrailing) {
            if Thumbnails.shared.image(for: host.id) != nil {
                Image(systemName: host.kind.icon)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(4)
                    .background(.black.opacity(0.55), in: Circle())
                    .padding(4)
            }
        }
        .accessibilityHidden(true)
    }
}
