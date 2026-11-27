import CoreImage
import CoreVideo
import Observation
import UIKit

/// The last screen seen on each host, shown in the host list. Kept as small JPEGs in Caches.
@MainActor
@Observable
final class Thumbnails {
    static let shared = Thumbnails()

    /// Bumped per host on every save so rows reload.
    private(set) var versions: [UUID: Int] = [:]
    @ObservationIgnored private var cache: [UUID: UIImage] = [:]
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private let context = CIContext()

    private init() {
        folder = URL.cachesDirectory.appending(path: "Thumbnails", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func image(for id: UUID) -> UIImage? {
        _ = versions[id]
        if let img = cache[id] { return img }
        let img = UIImage(contentsOfFile: url(id).path)
        cache[id] = img
        return img
    }

    func save(_ buffer: CVPixelBuffer, for id: UUID) {
        let image = CIImage(cvPixelBuffer: buffer)
        let scale = min(1, 640 / max(1, image.extent.width))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return }
        store(UIImage(cgImage: cg), for: id)
    }

    func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: url(id))
        cache[id] = nil
        versions[id, default: 0] += 1
    }

    private func store(_ image: UIImage, for id: UUID) {
        cache[id] = image
        versions[id, default: 0] += 1
        guard let data = image.jpegData(compressionQuality: 0.7) else { return }
        let target = url(id)
        Task.detached(priority: .utility) { try? data.write(to: target, options: .atomic) }
    }

    private func url(_ id: UUID) -> URL { folder.appending(path: "\(id.uuidString).jpg") }
}
