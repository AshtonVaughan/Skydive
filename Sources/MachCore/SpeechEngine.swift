import Accelerate
import AVFoundation
import Foundation
import MachShared
import Speech
import Synchronization

/// One local recognizer at a time. Live input automatically starts a fresh
/// utterance after each final result. File input needs no microphone permission.
public final class SpeechEngine: Sendable {
    private let locale: Locale
    private let onAbort: @Sendable () -> Void
    private let onInterrupt: @Sendable (Double) -> Void
    private let current = Mutex<SpeechSession?>(nil)

    /// onInterrupt reports milliseconds from the first matching recognizer
    /// callback through synchronous abort, excluding acoustic and decoding delay.
    public init(locale: Locale = .current,
                onAbort: @escaping @Sendable () -> Void = {},
                onInterrupt: @escaping @Sendable (Double) -> Void = { _ in }) {
        self.locale = locale
        self.onAbort = onAbort
        self.onInterrupt = onInterrupt
    }

    deinit { stop() }

    fileprivate static let phrases = ["stop", "wait", "cancel", "halt", "abort", "hold on"]

    public static func isInterruption(_ text: String) -> Bool {
        var hold = false
        for word in text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            if hold && word == "on" { return true }
            if phrases.dropLast().contains(where: { $0 == word }) { return true }
            hold = word == "hold"
        }
        return false
    }

    /// Returns once the audio graph is running. Partial and final text callbacks
    /// run serially, separately from the queue that detects interruptions.
    public func start(onPartial: @escaping @Sendable (String) -> Void,
                      onFinal: @escaping @Sendable (String) -> Void,
                      onError: @escaping @Sendable (Error) -> Void) async throws {
        let session = SpeechSession(onAbort: onAbort, onInterrupt: onInterrupt,
                                    onPartial: onPartial, onFinal: onFinal, onError: onError)
        try await begin(session, file: nil, chunkMs: 20)
    }

    /// Feeds decoded PCM at the original cadence. Completion waits for the
    /// final callback, including recognition of the last short buffer at EOF.
    public func recognizeAudioFile(url: URL, chunkMs: Int = 20,
                                   onPartial: @escaping @Sendable (String) -> Void,
                                   onFinal: @escaping @Sendable (String) -> Void) async throws {
        guard url.isFileURL, (1...1000).contains(chunkMs), FileManager.default.isReadableFile(atPath: url.path)
        else { throw SpeechFailure.invalidFile }
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { throw SpeechFailure.invalidFile }
        let (done, completion) = AsyncThrowingStream<Void, Error>.makeStream()
        let session = SpeechSession(
            onAbort: onAbort, onInterrupt: onInterrupt, onPartial: onPartial,
            onFinal: { text in onFinal(text); completion.finish() },
            onError: { completion.finish(throwing: $0) }
        )
        try await begin(session, file: file, chunkMs: chunkMs)
        defer { release(session) }
        for try await _ in done {}
        try Task.checkCancellation()
    }

    public func stop() {
        let session = current.withLock { current in
            defer { current = nil }
            return current
        }
        session?.stop()
    }

    private func release(_ session: SpeechSession) {
        current.withLock { if $0 === session { $0 = nil } }
        session.stop()
    }

    private func begin(_ session: SpeechSession, file: AVAudioFile?, chunkMs: Int) async throws {
        try current.withLock {
            guard $0 == nil else { throw SpeechFailure.busy }
            $0 = session
        }
        do {
            try Task.checkCancellation()
            try await Self.authorize(microphone: file == nil, session: session)
            try Task.checkCancellation()
            try session.start(locale: locale, file: file, chunkMs: chunkMs)
        } catch {
            release(session)
            throw error
        }
    }

    private static func authorize(microphone: Bool, session: SpeechSession) async throws {
        // A SwiftPM host can lack a usage string. Requesting permission in
        // that process would terminate it before Swift could report an error.
        var keys = ["NSSpeechRecognitionUsageDescription"]
        if microphone { keys.append("NSMicrophoneUsageDescription") }
        for key in keys {
            guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw SpeechFailure.metadata(key) }
        }

        var speech = SFSpeechRecognizer.authorizationStatus()
        if speech == .notDetermined {
            speech = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
        }
        guard speech == .authorized else { throw SpeechFailure.permission("Speech Recognition") }
        guard microphone else { return }
        try Task.checkCancellation()
        guard !session.cancelled.load(ordering: .acquiring) else { throw CancellationError() }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return
        case .notDetermined:
            if await AVCaptureDevice.requestAccess(for: .audio) { return }
        default: break
        }
        throw SpeechFailure.permission("Microphone")
    }
}

/// All mutable recognition and graph state lives on work. The audio thread
/// only owns the producer side of AudioRing.
private final class SpeechSession: @unchecked Sendable {
    let cancelled = Atomic(false)
    private let work = DispatchQueue(label: "Mach.speech.recognition", qos: .userInteractive)
    private let delivery = DispatchQueue(label: "Mach.speech.transcripts", qos: .userInitiated)
    private let workKey = DispatchSpecificKey<Void>()
    private let onAbort: @Sendable () -> Void
    private let onInterrupt: @Sendable (Double) -> Void
    private let onPartial: @Sendable (String) -> Void
    private let onFinal: @Sendable (String) -> Void
    private let onError: @Sendable (Error) -> Void

    private var stopped = false
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var audio: AVAudioEngine?
    private var timer: DispatchSourceTimer?
    private var streamingFile = false
    private var segment = 0
    private var startedNs: UInt64 = 0
    private var changedNs: UInt64 = 0
    private var finishingNs: UInt64?
    private var silenceMs = 0
    private var transcript = ""
    private var interrupted = false

    init(onAbort: @escaping @Sendable () -> Void, onInterrupt: @escaping @Sendable (Double) -> Void,
         onPartial: @escaping @Sendable (String) -> Void, onFinal: @escaping @Sendable (String) -> Void,
         onError: @escaping @Sendable (Error) -> Void) {
        self.onAbort = onAbort
        self.onInterrupt = onInterrupt
        self.onPartial = onPartial
        self.onFinal = onFinal
        self.onError = onError
        work.setSpecific(key: workKey, value: ())
    }

    func start(locale: Locale, file: AVAudioFile?, chunkMs: Int) throws {
        try work.sync {
            guard !stopped else { throw CancellationError() }
            guard let recognizer = SFSpeechRecognizer(locale: locale),
                  recognizer.isAvailable, recognizer.supportsOnDeviceRecognition
            else { throw SpeechFailure.unavailable(locale.identifier) }
            let callbacks = OperationQueue()
            callbacks.maxConcurrentOperationCount = 1
            callbacks.qualityOfService = .userInteractive
            recognizer.queue = callbacks
            self.recognizer = recognizer
            streamingFile = file != nil
            let pump: DispatchSourceTimer
            if let file {
                let frames = try Self.frameCount(file.processingFormat.sampleRate, chunkMs)
                pump = DispatchSource.makeTimerSource(queue: work)
                pump.schedule(deadline: .now(), repeating: .milliseconds(chunkMs))
                pump.setEventHandler { [weak self] in self?.readFile(file, frames: frames) }
            } else {
                let engine = AVAudioEngine()
                let input = engine.inputNode
                let format = input.outputFormat(forBus: 0)
                guard format.channelCount > 0, format.commonFormat == .pcmFormatFloat32,
                      !format.isInterleaved else { throw SpeechFailure.noInput }
                let frames = try Self.frameCount(format.sampleRate, chunkMs)
                let ring = try AudioRing(rate: format.sampleRate, frames: Int(frames))
                // AVAudioNode.installTap clamps its interval to 100–400 ms.
                // A render sink taps the input directly, preserving 20 ms chunks.
                let sink = AVAudioSinkNode { _, count, buffers in
                    ring.write(buffers.pointee.mBuffers, count: Int(count))
                    return noErr
                }
                engine.attach(sink)
                engine.connect(input, to: sink, format: format)
                engine.prepare()
                try engine.start()
                audio = engine
                pump = DispatchSource.makeTimerSource(queue: work)
                pump.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
                pump.setEventHandler { [weak self] in self?.readMicrophone(ring) }
            }
            beginSegment()
            timer = pump
            pump.resume()
        }
    }

    private static func frameCount(_ rate: Double, _ ms: Int) throws -> AVAudioFrameCount {
        let count = (rate * Double(ms) / 1000).rounded()
        guard (1...384_000).contains(count) else { throw SpeechFailure.noInput }
        return AVAudioFrameCount(count)
    }

    private func beginSegment() {
        guard !stopped, let recognizer else { return }
        segment += 1
        startedNs = MachClock.nowNanos()
        changedNs = startedNs
        finishingNs = nil
        silenceMs = 0
        transcript = ""
        interrupted = false
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.contextualStrings = SpeechEngine.phrases
        self.request = request
        task = recognizer.recognitionTask(with: request) { [weak self, segment] result, error in
            let received = MachClock.nowNanos()
            let text = result?.bestTranscription.formattedString ?? ""
            let final = result?.isFinal ?? false
            self?.work.async { [weak self] in
                guard let self, !self.stopped, segment == self.segment else { return }
                self.receive(text, final: final, error: error, received: received)
            }
        }
    }

    private func receive(_ text: String, final: Bool, error: Error?, received: UInt64) {
        if !interrupted && SpeechEngine.isInterruption(text) {
            interrupted = true
            onAbort()
            onInterrupt(MachClock.elapsedMs(since: received))
            guard !stopped else { return }
        }
        if let error, !final {
            let ns = error as NSError
            if !streamingFile, ns.domain == "kAFAssistantErrorDomain", ns.code == 1110,
               MachClock.elapsedMs(since: startedNs) > 1000 {
                beginSegment() // no speech in this segment
            } else {
                terminate(error)
            }
        } else if final {
            if streamingFile {
                guard !text.isEmpty else { terminate(SpeechFailure.noSpeech); return }
                terminate(nil)
                // This also resolves the file caller's completion stream.
                delivery.async { [onFinal] in onFinal(text) }
            } else {
                beginSegment() // keep listening while the caller handles this command
                if !text.isEmpty {
                    delivery.async { [self] in
                        if !cancelled.load(ordering: .acquiring) { onFinal(text) }
                    }
                }
            }
        } else if !text.isEmpty, text != transcript {
            changedNs = received
            transcript = text
            delivery.async { [self] in
                if !cancelled.load(ordering: .acquiring) { onPartial(text) }
            }
        }
    }

    private func readMicrophone(_ ring: AudioRing) {
        guard readyForAudio() else { return }
        guard audio?.isRunning == true else { terminate(SpeechFailure.noInput); return }
        do {
            while let buffer = try ring.read() {
                request?.append(buffer)
                var rms: Float = 0
                vDSP_rmsqv(buffer.floatChannelData![0], 1, &rms, vDSP_Length(buffer.frameLength))
                silenceMs = rms < 0.008 ? silenceMs + 20 : 0
                // Bound silence detection in a noisy room by text stability.
                let stableMs = MachClock.elapsedMs(since: changedNs)
                if (!transcript.isEmpty && ((silenceMs >= 420 && stableMs >= 180) || stableMs >= 1300))
                    || MachClock.elapsedMs(since: startedNs) >= 45_000 {
                    finishSegment()
                    break
                }
            }
        } catch { terminate(error) }
    }

    private func readFile(_ file: AVAudioFile, frames: AVAudioFrameCount) {
        guard readyForAudio() else { return }
        do {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames)
            else { throw SpeechFailure.invalidFile }
            try file.read(into: buffer, frameCount: frames)
            if buffer.frameLength > 0 { request?.append(buffer) }
            if buffer.frameLength == 0 || file.framePosition >= file.length { finishSegment() }
        } catch { terminate(error) }
    }

    private func finishSegment() {
        finishingNs = MachClock.nowNanos()
        request?.endAudio()
    }

    private func readyForAudio() -> Bool {
        guard !stopped else { return false }
        guard let finishingNs else { return true }
        if MachClock.elapsedMs(since: finishingNs) > (streamingFile ? 10_000 : 2500) {
            terminate(SpeechFailure.timeout)
        }
        return false
    }

    func stop() {
        cancelled.store(true, ordering: .releasing)
        if DispatchQueue.getSpecific(key: workKey) != nil {
            terminate(CancellationError())
        } else {
            work.sync { terminate(CancellationError()) }
        }
    }

    private func terminate(_ error: Error?) {
        guard !stopped else { return }
        stopped = true
        if error != nil { cancelled.store(true, ordering: .releasing) }
        timer?.cancel()
        timer = nil
        audio?.stop()
        audio = nil
        if finishingNs == nil { request?.endAudio() }
        if error != nil { task?.cancel() }
        task = nil
        request = nil
        recognizer = nil
        if let error, streamingFile || !(error is CancellationError) {
            delivery.async { [onError] in onError(error) }
        }
    }
}

/// A bounded single-producer, single-consumer queue for mono float input.
/// Only the first channel is used. No locks, allocation or Speech calls on the
/// audio thread. An overrun fails the stream instead of clipping a stop word.
private final class AudioRing: @unchecked Sendable {
    private let samples: UnsafeMutablePointer<Float>
    private let capacity: Int
    private let frames: Int
    private let format: AVAudioFormat
    private let produced = Atomic<Int>(0)
    private let consumed = Atomic<Int>(0)
    private let overrun = Atomic<Bool>(false)

    init(rate: Double, frames: Int) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)
        else { throw SpeechFailure.noInput }
        self.format = format
        self.frames = frames
        capacity = frames * 150
        samples = .allocate(capacity: capacity)
        samples.initialize(repeating: 0, count: capacity)
    }

    deinit { samples.deallocate() }

    func write(_ input: AudioBuffer, count: Int) {
        let cursor = produced.load(ordering: .relaxed)
        guard let raw = input.mData, count * MemoryLayout<Float>.stride <= input.mDataByteSize,
              cursor - consumed.load(ordering: .acquiring) + count <= capacity else {
            overrun.store(true, ordering: .releasing)
            return
        }
        let offset = cursor % capacity
        let head = min(capacity - offset, count)
        let src = raw.assumingMemoryBound(to: Float.self)
        (samples + offset).update(from: src, count: head)
        if head < count { samples.update(from: src + head, count: count - head) }
        produced.store(cursor + count, ordering: .releasing)
    }

    func read() throws -> AVAudioPCMBuffer? {
        guard !overrun.load(ordering: .acquiring) else { throw SpeechFailure.overrun }
        let cursor = consumed.load(ordering: .relaxed)
        guard produced.load(ordering: .acquiring) - cursor >= frames else { return nil }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channel = buffer.floatChannelData?[0] else { throw SpeechFailure.noInput }
        // Capacity is an exact multiple of the consumer's block size.
        channel.update(from: samples + (cursor % capacity), count: frames)
        buffer.frameLength = AVAudioFrameCount(frames)
        consumed.store(cursor + frames, ordering: .releasing)
        return buffer
    }
}

private enum SpeechFailure: LocalizedError {
    case metadata(String), permission(String), unavailable(String)
    case busy, invalidFile, noInput, noSpeech, timeout, overrun

    var errorDescription: String? {
        switch self {
        case .metadata(let key): return "The executable needs a nonempty \(key) in its Info.plist."
        case .permission(let service): return "Enable \(service) in System Settings → Privacy & Security."
        case .unavailable(let locale): return "On-device recognition unavailable for \(locale). Check Dictation language assets."
        case .busy: return "Stop the current speech session before starting another."
        case .invalidFile: return "Expected a nonempty local audio file and a chunk size between 1 and 1000 ms."
        case .noInput: return "No usable microphone input. Check the selected input device."
        case .noSpeech: return "No speech was recognized."
        case .timeout: return "Timed out waiting for the final on-device transcript."
        case .overrun: return "Audio input overran the recognition queue. Stopped listening."
        }
    }
}
