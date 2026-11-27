import CoreGraphics
import Foundation
import rootshellVNC

enum SessionKind: String, Codable, CaseIterable, Identifiable {
    case highPerformance  // Apple HP: encrypted RFB 003.889 + HEVC 4:4:4 over SRTP/UDP
    case vnc              // Standard RFB 3.8 (any VNC server, including macOS Screen Sharing)
    case linux            // Any VNC server on Linux (TigerVNC, x11vnc, GNOME/KDE, wayvnc…)
    var id: String { rawValue }
    var label: String {
        switch self {
        case .highPerformance: "High Performance"
        case .vnc: "Standard VNC"
        case .linux: "Linux"
        }
    }
    var isMac: Bool { self != .linux }
    var icon: String {
        switch self {
        case .highPerformance: "bolt.horizontal.fill"
        case .vnc: "desktopcomputer"
        case .linux: "terminal"
        }
    }
}

/// Logical (point) size of the virtual display the Mac creates for this session.
enum DisplayMode: String, Codable, CaseIterable, Identifiable {
    case matchDevice, p1080, p1440x900, p1280x800
    var id: String { rawValue }
    var label: String {
        switch self {
        case .matchDevice: "Match this device"
        case .p1080: "1920 × 1080"
        case .p1440x900: "1440 × 900"
        case .p1280x800: "1280 × 800"
        }
    }

    func logicalSize(for screen: CGSize) -> (width: Int, height: Int) {
        switch self {
        case .matchDevice:
            // Landscape, even dimensions.
            let w = Int(max(screen.width, screen.height)) & ~1
            let h = Int(min(screen.width, screen.height)) & ~1
            return (max(w, 640), max(h, 400))
        case .p1080: return (1920, 1080)
        case .p1440x900: return (1440, 900)
        case .p1280x800: return (1280, 800)
        }
    }
}

struct Host: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    /// Usually the local-network address. May be a Tailscale address when that's the only one.
    var address: String
    /// Tailscale MagicDNS name or 100.x address, used when the computer isn't on this network.
    var tailscaleAddress: String = ""
    /// The Bonjour service name seen on the local network, so a fresh local address can be found.
    var bonjourName: String?
    var port: Int = 5900
    var username: String = ""
    var kind: SessionKind = .highPerformance
    var display: DisplayMode = .matchDevice
    var hidpi: Bool = true
    var audio: Bool = true
    var lastConnected: Date?
    /// Save the password in the Keychain after a successful sign-in. The password itself is never stored here.
    var rememberPassword: Bool = true
    /// Linux: send ⌘ as Control so ⌘C, ⌘V and friends do what they do on a Mac.
    var commandAsControl: Bool = true
    /// SHA-256 of the TLS certificate the user trusted (VeNCrypt servers with self-signed certificates).
    var trustedCertificate: String?

    init(name: String, address: String) {
        self.name = name
        self.address = address
    }

    /// High Performance asks the Mac for a private virtual display; Standard VNC and Linux show the
    /// computer's own screen.
    var configuration: VNCConfiguration {
        VNCConfiguration(
            videoQualityMode: kind == .highPerformance ? .adaptive : .standard,
            displaySizingMode: kind == .highPerformance ? .matchClient : .remoteDisplay,
            enableRemoteAudio: kind == .highPerformance && audio,
            remoteSystem: kind == .linux ? .other : .automatic)
    }

    /// Logical (point) size to request for the virtual display, or nil to keep the Mac's display.
    func remoteViewSize(for screen: CGSize) -> CGSize? {
        guard kind == .highPerformance else { return nil }
        let s = display.logicalSize(for: screen)
        return CGSize(width: s.width, height: s.height)
    }

    func credentials(password: String, address: String) -> VNCCredentials {
        VNCCredentials(
            host: address.trimmingCharacters(in: .whitespaces),
            port: UInt16(clamping: port),
            password: password,
            username: username.isEmpty ? nil : username)
    }

    // Tolerant decoding so older saved hosts keep loading as fields are added.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        address = try c.decodeIfPresent(String.self, forKey: .address) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 5900
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        kind = (try? c.decodeIfPresent(SessionKind.self, forKey: .kind)) ?? .highPerformance
        display = (try? c.decodeIfPresent(DisplayMode.self, forKey: .display)) ?? .matchDevice
        hidpi = try c.decodeIfPresent(Bool.self, forKey: .hidpi) ?? true
        audio = try c.decodeIfPresent(Bool.self, forKey: .audio) ?? true
        lastConnected = try c.decodeIfPresent(Date.self, forKey: .lastConnected)
        rememberPassword = try c.decodeIfPresent(Bool.self, forKey: .rememberPassword) ?? true
        tailscaleAddress = try c.decodeIfPresent(String.self, forKey: .tailscaleAddress) ?? ""
        bonjourName = try c.decodeIfPresent(String.self, forKey: .bonjourName)
        commandAsControl = try c.decodeIfPresent(Bool.self, forKey: .commandAsControl) ?? true
        trustedCertificate = try c.decodeIfPresent(String.self, forKey: .trustedCertificate)
    }
}

/// Where a connection goes: the local network or Tailscale.
struct Endpoint: Equatable {
    enum Route: String { case local = "Local", tailscale = "Tailscale" }
    var address: String
    var route: Route
}

extension Host {
    /// 100.64.0.0/10 (Tailscale's CGNAT range), a MagicDNS name, or an fd7a:115c:a1e0::/48 address.
    static func isTailscale(_ address: String) -> Bool {
        let a = address.trimmingCharacters(in: .whitespaces).lowercased()
        if a.hasSuffix(".ts.net") || a.hasPrefix("fd7a:115c:a1e0:") { return true }
        let parts = a.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    /// The Tailscale address: the dedicated field, or the main address when that's a Tailscale one.
    var tailscaleEndpoint: Endpoint? {
        let t = tailscaleAddress.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { return Endpoint(address: t, route: .tailscale) }
        if Self.isTailscale(address) { return Endpoint(address: address, route: .tailscale) }
        return nil
    }

    /// The saved local address, when there is one.
    var savedLocalEndpoint: Endpoint? {
        let a = address.trimmingCharacters(in: .whitespaces)
        guard !a.isEmpty, !Self.isTailscale(a) else { return nil }
        return Endpoint(address: a, route: .local)
    }
}
