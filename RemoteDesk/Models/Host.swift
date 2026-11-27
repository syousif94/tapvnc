import CoreGraphics
import Foundation
import rootshellVNC

enum SessionKind: String, Codable, CaseIterable, Identifiable {
    case highPerformance  // Apple HP: encrypted RFB 003.889 + HEVC 4:4:4 over SRTP/UDP
    case vnc              // Standard RFB 3.8 (any VNC server, including macOS Screen Sharing)
    var id: String { rawValue }
    var label: String {
        switch self {
        case .highPerformance: "High Performance"
        case .vnc: "Standard VNC"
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
    var address: String
    var port: Int = 5900
    var username: String = ""
    var kind: SessionKind = .highPerformance
    var display: DisplayMode = .matchDevice
    var hidpi: Bool = true
    var audio: Bool = true
    var lastConnected: Date?
    /// Save the password in the Keychain after a successful sign-in. The password itself is never stored here.
    var rememberPassword: Bool = true

    init(name: String, address: String) {
        self.name = name
        self.address = address
    }

    /// High Performance asks the Mac for a private virtual display; Standard VNC shows the Mac's own screen.
    var configuration: VNCConfiguration {
        VNCConfiguration(
            videoQualityMode: kind == .highPerformance ? .adaptive : .standard,
            displaySizingMode: kind == .highPerformance ? .matchClient : .remoteDisplay,
            enableRemoteAudio: kind == .highPerformance && audio)
    }

    /// Logical (point) size to request for the virtual display, or nil to keep the Mac's display.
    func remoteViewSize(for screen: CGSize) -> CGSize? {
        guard kind == .highPerformance else { return nil }
        let s = display.logicalSize(for: screen)
        return CGSize(width: s.width, height: s.height)
    }

    func credentials(password: String) -> VNCCredentials {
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
    }
}
