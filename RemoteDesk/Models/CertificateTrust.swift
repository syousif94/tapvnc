import CryptoKit
import Foundation
import Observation
import rootshellVNC

/// Trust-on-first-use for VeNCrypt servers with self-signed certificates (common on Linux).
/// Asks once per certificate; a changed certificate is asked about again, with a warning.
@MainActor
@Observable
final class CertificateTrust {
    struct Question: Identifiable {
        let id = UUID()
        let host: String
        let fingerprint: String
        let changed: Bool
    }

    private(set) var question: Question?
    @ObservationIgnored private var pending: CheckedContinuation<Bool, Never>?
    @ObservationIgnored var trusted: String?
    /// Saves the fingerprint the user accepted.
    @ObservationIgnored var onTrust: ((String) -> Void)?

    /// The handler rootshellVNC calls when the platform doesn't trust the certificate.
    nonisolated func handler() -> VNCConfiguration.CertificateValidationHandler {
        { [weak self] request in
            guard let self, let leaf = request.certificateChainDER.first else { return .reject }
            let fp = SHA256.hash(data: leaf).map { String(format: "%02X", $0) }.joined(separator: ":")
            let accepted = await self.ask(host: request.host, fingerprint: fp)
            return accepted ? .acceptAndStore : .reject
        }
    }

    func answer(_ accept: Bool) {
        if accept, let q = question { trusted = q.fingerprint; onTrust?(q.fingerprint) }
        question = nil
        pending?.resume(returning: accept)
        pending = nil
    }

    private func ask(host: String, fingerprint: String) async -> Bool {
        if fingerprint == trusted { return true }
        pending?.resume(returning: false)
        return await withCheckedContinuation { cont in
            pending = cont
            question = Question(host: host, fingerprint: fingerprint, changed: trusted != nil)
        }
    }
}
