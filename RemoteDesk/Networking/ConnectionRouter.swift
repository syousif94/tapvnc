import Foundation
import Network
import os

/// Picks the best way to reach a host: its local address (found fresh over Bonjour when possible)
/// first, then Tailscale. Reports network changes so a session can switch routes.
@MainActor
final class ConnectionRouter {
    private let monitor = NWPathMonitor()
    private var lastPathSignature: String?
    /// Called when the device's network changes (Wi-Fi joined or lost, VPN up or down).
    var onNetworkChange: (() -> Void)?

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = path.status == .satisfied
                ? path.availableInterfaces.map { "\($0.type)" }.sorted().joined(separator: ",")
                : "offline"
            Task { @MainActor in
                guard let self else { return }
                defer { self.lastPathSignature = signature }
                guard let last = self.lastPathSignature, last != signature else { return }
                self.onNetworkChange?()
            }
        }
        monitor.start(queue: .main)
    }

    deinit { monitor.cancel() }

    /// Every way to reach the host, best first.
    func candidates(for host: Host, discovery: BonjourDiscovery) async -> [Endpoint] {
        var out: [Endpoint] = []
        if let service = Self.service(for: host, in: discovery),
           let ip = await discovery.resolveIPv4(service) {
            out.append(Endpoint(address: ip, route: .local))
        }
        if let local = host.savedLocalEndpoint, !out.contains(where: { $0.address == local.address }) {
            out.append(local)
        }
        if let ts = host.tailscaleEndpoint, !out.contains(where: { $0.address == ts.address }) {
            out.append(ts)
        }
        return out
    }

    /// The first candidate that accepts a TCP connection: local gets a short window, Tailscale a
    /// longer one. Falls back to the first candidate so the session can report the real error.
    func best(for host: Host, discovery: BonjourDiscovery) async -> (best: Endpoint?, all: [Endpoint]) {
        let all = await candidates(for: host, discovery: discovery)
        for e in all where await Self.reachable(e.address, port: host.port,
                                                timeout: e.route == .local ? 1.5 : 4) {
            return (e, all)
        }
        return (all.first, all)
    }

    /// The Bonjour service for a host: the one it was added from, or one with the same name.
    static func service(for host: Host, in discovery: BonjourDiscovery) -> BonjourDiscovery.Found? {
        if let name = host.bonjourName, let s = discovery.found.first(where: { $0.id == name }) { return s }
        let wanted = host.name.lowercased()
        guard !wanted.isEmpty else { return nil }
        return discovery.found.first { $0.id.lowercased() == wanted }
    }

    /// A quick TCP connect to see whether the address answers.
    nonisolated static func reachable(_ address: String, port: Int, timeout: TimeInterval) async -> Bool {
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return false }
        let conn = NWConnection(host: NWEndpoint.Host(address), port: p, using: .tcp)
        return await withCheckedContinuation { cont in
            let finished = OSAllocatedUnfairLock(initialState: false)
            @Sendable func finish(_ v: Bool) {
                let already = finished.withLock { done in defer { done = true }; return done }
                guard !already else { return }
                conn.cancel()
                cont.resume(returning: v)
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .cancelled: finish(false)
                case .waiting: finish(false)
                default: break
                }
            }
            conn.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
    }
}
