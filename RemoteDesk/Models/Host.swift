import Foundation
import rootshellVNC

/// Connection mode. Raw values are persisted, so `vnc` keeps its old spelling for saved hosts.
enum SessionKind: String, Codable, CaseIterable, Identifiable {
    case highPerformance        // Apple HP: HEVC video + audio over UDP
    case standard = "vnc"       // Adaptive RFB over TCP (any VNC server, VPNs, tunnels)
    case fullQuality            // Lossless RFB over TCP
    var id: String { rawValue }

    var label: String {
        switch self {
        case .highPerformance: "High Performance"
        case .standard: "Standard"
        case .fullQuality: "Full Quality"
        }
    }

    var videoQualityMode: VNCConfiguration.VideoQualityMode {
        switch self {
        case .highPerformance: .adaptive
        case .standard: .standard
        case .fullQuality: .fullQuality
        }
    }

    var footer: String {
        switch self {
        case .highPerformance:
            "Low-latency HEVC video and audio over UDP. Needs a Mac with Screen Sharing on and a fast network."
        case .standard:
            "Compressed RFB over TCP. Works with any VNC server and on VPNs or networks that block UDP."
        case .fullQuality:
            "Lossless framebuffer updates over TCP. Sharpest picture, highest bandwidth."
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
    /// Ask the Mac for a virtual display shaped like this device instead of mirroring its own screen.
    var matchDevice: Bool = true
    var audio: Bool = true
    var lastConnected: Date?
    /// Save the password in the Keychain after a successful sign-in. The password itself is never stored here.
    var rememberPassword: Bool = true

    init(name: String, address: String) {
        self.name = name
        self.address = address
    }

    var configuration: VNCConfiguration {
        VNCConfiguration(
            videoQualityMode: kind.videoQualityMode,
            displaySizingMode: matchDevice ? .matchClient : .remoteDisplay,
            enableRemoteAudio: audio)
    }

    func credentials(password: String) -> VNCCredentials {
        VNCCredentials(
            host: address.trimmingCharacters(in: .whitespaces),
            port: UInt16(clamping: port),
            password: password,
            username: username.isEmpty ? nil : username)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, address, port, username, kind, matchDevice, audio, lastConnected, rememberPassword
        case display   // legacy: a fixed resolution; "matchDevice" meant match this device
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
        if let match = try? c.decodeIfPresent(Bool.self, forKey: .matchDevice) {
            matchDevice = match
        } else if let legacy = try? c.decodeIfPresent(String.self, forKey: .display) {
            matchDevice = legacy == "matchDevice"
        }
        audio = try c.decodeIfPresent(Bool.self, forKey: .audio) ?? true
        lastConnected = try c.decodeIfPresent(Date.self, forKey: .lastConnected)
        rememberPassword = try c.decodeIfPresent(Bool.self, forKey: .rememberPassword) ?? true
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(address, forKey: .address)
        try c.encode(port, forKey: .port)
        try c.encode(username, forKey: .username)
        try c.encode(kind, forKey: .kind)
        try c.encode(matchDevice, forKey: .matchDevice)
        try c.encode(audio, forKey: .audio)
        try c.encodeIfPresent(lastConnected, forKey: .lastConnected)
        try c.encode(rememberPassword, forKey: .rememberPassword)
    }
}
