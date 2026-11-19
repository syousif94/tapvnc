import AVFoundation
import AudioToolbox
import Foundation

/// Plays the Mac's system audio: RTP PT 101, one raw AAC-ELD-SBR access unit per packet, 48 kHz stereo.
final class AudioPlayer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private let outputFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    private let queue = DispatchQueue(label: "remotedesk.audio", qos: .userInitiated)
    private var started = false
    private var queuedBuffers = 0
    var muted = false

    /// ES_Descriptor magic cookie wrapping AudioSpecificConfig f8e65132e000 (AAC-ELD, SBR, 48 kHz, stereo, 480).
    private static let magicCookie = Data(hex:
        "03808080260000000480808018401400180000013880000000000580808006f8e65132e000068080800102")!

    init() {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatMPEG4AAC_ELD_SBR, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 480, mBytesPerFrame: 0,
            mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        guard let fmt = AVAudioFormat(streamDescription: &asbd) else { return }
        fmt.magicCookie = Self.magicCookie
        inputFormat = fmt
        converter = AVAudioConverter(from: fmt, to: outputFormat)
        converter?.magicCookie = Self.magicCookie
    }

    func start() {
        queue.async {
            guard !self.started, self.converter != nil else { return }
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setActive(true)
                self.engine.attach(self.player)
                self.engine.connect(self.player, to: self.engine.mainMixerNode, format: self.outputFormat)
                try self.engine.start()
                self.player.play()
                self.started = true
            } catch {
                NSLog("RemoteDesk: audio start failed: \(error)")
            }
        }
    }

    func stop() {
        queue.async {
            guard self.started else { return }
            self.player.stop()
            self.engine.stop()
            self.started = false
        }
    }

    /// Decodes and schedules one access unit. Silence units are 4 zero bytes; they decode fine.
    func enqueue(_ au: Data) {
        queue.async { self.decode(au) }
    }

    private func decode(_ au: Data) {
        guard started, !muted, let converter, let inputFormat, !au.isEmpty, au.count < 2048 else { return }
        // Keep latency bounded: drop when ~200 ms are already queued.
        guard queuedBuffers < 10 else { return }

        let compressed = AVAudioCompressedBuffer(format: inputFormat, packetCapacity: 1, maximumPacketSize: 2048)
        au.withUnsafeBytes { compressed.data.copyMemory(from: $0.baseAddress!, byteCount: au.count) }
        compressed.byteLength = UInt32(au.count)
        compressed.packetCount = 1
        compressed.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(au.count))

        guard let pcm = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 2048) else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: pcm, error: &error) { _, outStatus in
            if supplied { outStatus.pointee = .noDataNow; return nil }
            supplied = true
            outStatus.pointee = .haveData
            return compressed
        }
        guard status != .error, pcm.frameLength > 0 else { return }
        queuedBuffers += 1
        player.scheduleBuffer(pcm) { [weak self] in
            self?.queue.async { self?.queuedBuffers -= 1 }
        }
    }
}
