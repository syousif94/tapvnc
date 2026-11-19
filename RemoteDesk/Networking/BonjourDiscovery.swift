import Foundation
import Network
import Observation
import os

/// Finds Macs advertising Screen Sharing (`_rfb._tcp`) on the local network.
@Observable
final class BonjourDiscovery {
    struct Found: Identifiable, Hashable {
        let id: String   // service name
        let endpoint: NWEndpoint
    }

    private(set) var found: [Found] = []
    private(set) var isBrowsing = false
    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_rfb._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let items = results.compactMap { r -> Found? in
                if case let .service(name, _, _, _) = r.endpoint {
                    return Found(id: name, endpoint: r.endpoint)
                }
                return nil
            }
            Task { @MainActor in self?.found = items.sorted { $0.id < $1.id } }
        }
        b.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                switch state {
                case .ready: self?.isBrowsing = true
                case .failed, .cancelled: self?.isBrowsing = false
                default: break
                }
            }
        }
        b.start(queue: .main)
        browser = b
    }

    /// Resolves a Bonjour service to the Mac's IPv4 address (the media path is IPv4-only).
    func resolveIPv4(_ item: Found) async -> String? {
        let params = NWParameters.tcp
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
        let conn = NWConnection(to: item.endpoint, using: params)
        return await withCheckedContinuation { cont in
            // Guards against resuming twice (state handler vs. timeout); must be Sendable to share across closures.
            let finished = OSAllocatedUnfairLock(initialState: false)
            @Sendable func finish(_ v: String?) {
                let alreadyFinished = finished.withLock { done in
                    defer { done = true }
                    return done
                }
                guard !alreadyFinished else { return }
                conn.cancel()
                cont.resume(returning: v)
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if case let .hostPort(host, _) = conn.currentPath?.remoteEndpoint {
                        var s = "\(host)"
                        if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }   // strip interface scope
                        finish(s)
                    } else { finish(nil) }
                case .failed, .cancelled: finish(nil)
                default: break
                }
            }
            conn.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { finish(nil) }
        }
    }

    func stop() {
        browser?.cancel()
        browser = nil
        isBrowsing = false
    }
}
