import AVFoundation
import Observation
import Speech

/// Speech-to-text from the device microphone, typed on the Mac when you tap Send.
@MainActor
@Observable
final class Dictation {
    enum Phase: Equatable { case idle, starting, listening, failed(String) }

    private(set) var phase: Phase = .idle
    /// What's been heard so far; updates live.
    private(set) var transcript = ""

    var isActive: Bool { phase != .idle }

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private let recognizer = SFSpeechRecognizer(locale: .current) ?? SFSpeechRecognizer()

    func start() {
        guard phase != .listening, phase != .starting else { return }
        transcript = ""
        phase = .starting
        Task {
            guard await Self.authorize() else {
                phase = .failed("Allow Microphone and Speech Recognition for TapVNC in Settings.")
                return
            }
            do { try begin() } catch {
                stopAudio()
                phase = .failed(error.localizedDescription)
            }
        }
    }

    /// Stops listening and returns what was heard.
    func finish() -> String {
        request?.endAudio()
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        cancel()
        return text
    }

    func cancel() {
        task?.cancel()
        task = nil
        request = nil
        stopAudio()
        transcript = ""
        phase = .idle
    }

    private func begin() throws {
        guard let recognizer, recognizer.isAvailable else {
            throw NSError(domain: "Dictation", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Speech recognition isn't available right now."])
        }
        // Recording needs play-and-record; keep mixing so the Mac's audio keeps playing.
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playAndRecord, mode: .default,
                              options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        try audio.setActive(true)

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        self.request = request

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        engine.prepare()
        try engine.start()

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let failed = error != nil && result == nil
            Task { @MainActor in
                guard let self, self.request === request else { return }
                if let text { self.transcript = text }
                if failed, self.transcript.isEmpty { self.phase = .failed("Couldn't hear anything. Try again.") }
            }
        }
        phase = .listening
    }

    private func stopAudio() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        // Back to the playback session PiP and the Mac's audio use.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
    }

    private static func authorize() async -> Bool {
        let speech = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
        guard speech else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }
}
