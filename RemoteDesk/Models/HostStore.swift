import Foundation
import Observation

@MainActor
@Observable
final class HostStore {
    private(set) var hosts: [Host] = []
    private let url = URL.documentsDirectory.appending(path: "hosts.json")

    init() { load() }

    func upsert(_ host: Host) {
        if let i = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[i] = host
        } else {
            hosts.append(host)
        }
        if !host.rememberPassword { Keychain.deletePassword(for: host.id) }
        save()
    }

    func delete(at offsets: IndexSet) {
        for i in offsets {
            Keychain.deletePassword(for: hosts[i].id)
            Thumbnails.shared.delete(hosts[i].id)
        }
        hosts.remove(atOffsets: offsets)
        save()
    }

    func update(_ id: Host.ID, _ change: (inout Host) -> Void) {
        guard let i = hosts.firstIndex(where: { $0.id == id }) else { return }
        change(&hosts[i])
        save()
    }

    func markConnected(_ id: Host.ID) {
        guard let i = hosts.firstIndex(where: { $0.id == id }) else { return }
        hosts[i].lastConnected = .now
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: url) else { return }
        hosts = (try? JSONDecoder().decode([Host].self, from: data)) ?? []
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(hosts) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
