import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// One VTDecompressionSession shared by every tile (Apple's encoder uses cross-tile references).
/// Requests '444f' (HEVC RExt 4:4:4, full range) output; falls back to the decoder's native format.
final class HEVCDecoder: @unchecked Sendable {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameterSets: [Data] = []
    private let lock = NSLock()
    // Set from the decode callback when VideoToolbox reports the session invalid (e.g. after the app was
    // backgrounded). Its own lock: teardown waits for callbacks while holding `lock`.
    private let invalidLock = NSLock()
    private var _sessionInvalid = false
    private let output: (CVPixelBuffer, Int) -> Void
    private let onError: (OSStatus, Int) -> Void

    private(set) var decodedFrames = 0
    private(set) var decodeErrors = 0
    private(set) var outputFormat: OSType = 0

    init(output: @escaping (CVPixelBuffer, Int) -> Void, onError: @escaping (OSStatus, Int) -> Void) {
        self.output = output
        self.onError = onError
    }

    var isReady: Bool {
        lock.lock(); defer { lock.unlock() }
        return session != nil && !sessionInvalid
    }

    private var sessionInvalid: Bool {
        get { invalidLock.lock(); defer { invalidLock.unlock() }; return _sessionInvalid }
        set { invalidLock.lock(); _sessionInvalid = newValue; invalidLock.unlock() }
    }

    /// (Re)builds the session when the in-band VPS/SPS/PPS change (session start, resize).
    func setParameterSets(vps: Data, sps: Data, pps: [Data]) throws {
        let sets = [vps, sps] + pps
        lock.lock(); defer { lock.unlock() }
        if sets == parameterSets, session != nil, !sessionInvalid { return }

        var fmt: CMVideoFormatDescription?
        let status = withParameterSetPointers(sets) { ptrs, sizes in
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                parameterSetPointers: ptrs, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt)
        }
        guard status == noErr, let fmt else { throw DecoderError.format(status) }

        teardownLocked()
        let preferred: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        let native: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        var s: VTDecompressionSession?
        var st = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fmt,
                                              decoderSpecification: nil, imageBufferAttributes: preferred as CFDictionary,
                                              outputCallback: nil, decompressionSessionOut: &s)
        if st != noErr || s == nil {
            st = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fmt,
                                              decoderSpecification: nil, imageBufferAttributes: native as CFDictionary,
                                              outputCallback: nil, decompressionSessionOut: &s)
        }
        guard st == noErr, let s else { throw DecoderError.session(st) }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = s
        sessionInvalid = false
        format = fmt
        parameterSets = sets
    }

    /// Decodes one access unit (its VCL NAL units) for `tile`.
    func decode(nalus: [Data], tile: Int) {
        lock.lock()
        if sessionInvalid {
            // Drop the dead session; the receiver sees !isReady and asks for fresh parameter sets + IDR.
            teardownLocked(); parameterSets = []
            lock.unlock()
            onError(kVTInvalidSessionErr, tile)
            return
        }
        guard let session, let format else { lock.unlock(); return }
        lock.unlock()

        var total = 0
        for n in nalus { total += 4 + n.count }
        guard total > 0 else { return }
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: total,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: total,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &blockBuffer) == noErr,
              let blockBuffer else { return }
        var offset = 0
        for n in nalus {
            var len = UInt32(n.count).bigEndian
            withUnsafeBytes(of: &len) { p in
                _ = CMBlockBufferReplaceDataBytes(with: p.baseAddress!, blockBuffer: blockBuffer,
                                                  offsetIntoDestination: offset, dataLength: 4)
            }
            offset += 4
            n.withUnsafeBytes { p in
                _ = CMBlockBufferReplaceDataBytes(with: p.baseAddress!, blockBuffer: blockBuffer,
                                                  offsetIntoDestination: offset, dataLength: n.count)
            }
            offset += n.count
        }

        var sample: CMSampleBuffer?
        var size = total
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return }

        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample,
                                                       flags: [._EnableAsynchronousDecompression],
                                                       infoFlagsOut: nil) { [weak self] status, _, imageBuffer, _, _ in
            guard let self else { return }
            if status == noErr, let imageBuffer {
                self.decodedFrames += 1
                self.outputFormat = CVPixelBufferGetPixelFormatType(imageBuffer)
                self.output(imageBuffer, tile)
            } else {
                // A missing reference breaks the picture until the next refresh; the owner must ask for one.
                self.decodeErrors += 1
                if status == kVTInvalidSessionErr { self.sessionInvalid = true }
                self.onError(status, tile)
            }
        }
        if status != noErr {
            decodeErrors += 1
            onError(status, tile)
            if status == kVTInvalidSessionErr {
                lock.lock(); teardownLocked(); parameterSets = []; lock.unlock()
            }
        }
    }

    func invalidate() {
        lock.lock(); defer { lock.unlock() }
        teardownLocked()
        parameterSets = []
    }

    private func teardownLocked() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        format = nil
    }

    enum DecoderError: Error, LocalizedError {
        case format(OSStatus), session(OSStatus)
        var errorDescription: String? {
            switch self {
            case .format(let s): "Couldn't read the HEVC stream format (\(s))."
            case .session(let s): "This device can't decode the Mac's HEVC 4:4:4 stream (\(s))."
            }
        }
    }

    private func withParameterSetPointers<R>(_ sets: [Data],
                                             _ body: (UnsafePointer<UnsafePointer<UInt8>>, UnsafePointer<Int>) -> R) -> R {
        let copies: [UnsafeMutablePointer<UInt8>] = sets.map { d in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: max(d.count, 1))
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { copies.forEach { $0.deallocate() } }
        let ptrs: [UnsafePointer<UInt8>] = copies.map { UnsafePointer($0) }
        let sizes = sets.map(\.count)
        return ptrs.withUnsafeBufferPointer { p in
            sizes.withUnsafeBufferPointer { s in body(p.baseAddress!, s.baseAddress!) }
        }
    }
}
