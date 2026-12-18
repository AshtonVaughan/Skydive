import Accelerate
import AVFoundation
import Foundation
import MachShared
import Speech
import Synchronization

/// A partial or final speech transcript carrying the onset timestamp of the
/// spoken utterance so downstream confirmation guards can reject pre-existing speech.
public struct SpeechTranscript: Sendable, Equatable {
    public let text: String
    public let isFinal: Bool
    public let utteranceStartedAt: Date
    public let utteranceStartedUptimeNs: UInt64
    public let receivedAt: Date

    public init(
        text: String,
        isFinal: Bool,
        utteranceStartedAt: Date = Date(),
        utteranceStartedUptimeNs: UInt64 = MachClock.nowNanos(),
        receivedAt: Date = Date()
    ) {
        self.text = text
        self.isFinal = isFinal
        self.utteranceStartedAt = utteranceStartedAt
        self.utteranceStartedUptimeNs = utteranceStartedUptimeNs
        self.receivedAt = receivedAt
    }
}

/// Command-aware semantic endpointing policy that eliminates dead trailing silence
/// for short unambiguous commands while waiting longer on incomplete clauses.
public enum AdaptiveEndpointPolicy: Sendable {
    public static let fastCommandSilenceMs = 280
    public static let standardSilenceMs = 480
    public static let incompleteClauseSilenceMs = 1150

    private static let trailingIncompleteWords: Set<String> = [
        "and", "then", "to", "with", "for", "on", "in", "the", "a", "an",
        "that", "but", "or", "because", "into", "from"
    ]

    private static let singleWordCommands: Set<String> = [
        "stop", "cancel", "abort", "halt", "pause", "wait", "resume", "continue",
        "undo", "yes", "yeah", "yep", "allow", "approve", "confirm", "no", "nope"
    ]

    private static let twoWordCommands: Set<String> = [
        "scroll up", "scroll down", "scroll left", "scroll right",
        "go back", "go ahead", "hold on", "never mind",
        "stop skydive", "stop slipstream"
    ]

    /// Returns the trailing silence duration (in milliseconds) required before
    /// committing `transcript` as a final utterance.
    public static func recommendedSilenceMs(for transcript: String) -> Int {
        let tokens = tokenize(transcript)
        guard let last = tokens.last else { return incompleteClauseSilenceMs }
        if trailingIncompleteWords.contains(last) {
            return incompleteClauseSilenceMs
        }
        if tokens.count == 1, singleWordCommands.contains(tokens[0]) {
            return fastCommandSilenceMs
        }
        if tokens.count == 2, twoWordCommands.contains(tokens[0] + " " + tokens[1]) {
            return fastCommandSilenceMs
        }
        if let first = tokens.first, (first == "click" || first == "open"),
           (2...4).contains(tokens.count) {
            return fastCommandSilenceMs
        }
        return standardSilenceMs
    }

    /// Returns the transcript stabilization settle window (in milliseconds) paired
    /// with a given endpoint silence duration.
    public static func recommendedSettleMs(for silenceMs: Int) -> Double {
        if silenceMs <= fastCommandSilenceMs { return 180.0 }
        if silenceMs <= standardSilenceMs { return 240.0 }
        return 350.0
    }

    private static func tokenize(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" })
            .map(String.init)
    }
}

/// One local recognizer at a time. Live input is full duplex: on macOS 26+ it
/// prefers on-device streaming `SpeechAnalyzer` + `SpeechTranscriber` (working
/// even when macOS Keyboard → Dictation is off, with no 60-second limit), and
/// falls back cleanly to `SFSpeechRecognizer` for audio-file tests or before
/// on-device assets are installed. Utterances endpoint adaptively (280 ms for
/// short unambiguous commands, 480 ms for complete utterances, 1150 ms for
/// trailing incomplete clauses). File input needs no microphone permission.
public final class SpeechEngine: Sendable {
    private let locale: Locale
    private let onAbort: @Sendable () -> Void
    private let onInterrupt: @Sendable (Double) -> Void
    private let onAudioLevel: (@Sendable (Float) -> Void)?
    private let adaptiveEndpointing: Atomic<Bool>
    private let current = Mutex<SpeechSession?>(nil)
    private static let nativeDownloadInFlight = Atomic(false)

    /// Returns true when the current macOS runtime supports native on-device
    /// `SpeechAnalyzer` + `SpeechTranscriber`.
    public static var supportsNativeSpeechAnalyzer: Bool {
        if #available(macOS 26.0, *) {
            return SpeechTranscriber.isAvailable
        }
        return false
    }

    /// Reports on-device `SpeechAnalyzer` asset readiness for `locale`:
    /// `"installed"`, `"downloading"`, `"supported"`, or `"unsupported"`.
    public static func nativeSpeechStatus(locale: Locale = .current) async -> String {
        guard #available(macOS 26.0, *), SpeechTranscriber.isAvailable else {
            return "unsupported"
        }
        switch await probeNativeSpeech(locale: locale) {
        case .installed: return "installed"
        case .downloading: return "downloading"
        case .supported: return "supported"
        case .unsupported: return "unsupported"
        }
    }

    /// Requests download and installation of the on-device `SpeechTranscriber`
    /// asset for `locale`. Returns `true` when installed, `false` if unsupported.
    @discardableResult
    public static func installNativeSpeechModel(locale: Locale = .current) async throws -> Bool {
        guard #available(macOS 26.0, *), SpeechTranscriber.isAvailable else { return false }
        guard let resolvedLocale = await resolveNativeLocale(for: locale) else { return false }
        let transcriber = SpeechTranscriber(locale: resolvedLocale, preset: .progressiveTranscription)
        let currentStatus = await AssetInventory.status(forModules: [transcriber])
        if currentStatus == .installed { return true }
        if currentStatus == .unsupported { return false }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        return await AssetInventory.status(forModules: [transcriber]) == .installed
    }

    /// onInterrupt reports milliseconds from the first matching recognizer
    /// callback through synchronous abort, excluding acoustic and decoding delay.
    /// onAudioLevel receives a smoothed, normalized input level (0...1) for every
    /// 20 ms audio chunk, off the main thread, and 0 when listening ends.
    public init(locale: Locale = .current,
                onAbort: @escaping @Sendable () -> Void = {},
                onInterrupt: @escaping @Sendable (Double) -> Void = { _ in },
                onAudioLevel: (@Sendable (Float) -> Void)? = nil,
                adaptiveEndpointing: Bool = true) {
        self.locale = locale
        self.onAbort = onAbort
        self.onInterrupt = onInterrupt
        self.onAudioLevel = onAudioLevel
        self.adaptiveEndpointing = Atomic(adaptiveEndpointing)
    }

    deinit { stop() }

    public func setAdaptiveEndpointing(_ enabled: Bool) {
        adaptiveEndpointing.store(enabled, ordering: .releasing)
    }

    public var isAdaptiveEndpointingEnabled: Bool {
        adaptiveEndpointing.load(ordering: .acquiring)
    }

    /// Wall-clock onset timestamp of the currently open utterance, if any.
    public var currentUtteranceStartedAt: Date? {
        current.withLock { $0 }?.utteranceTiming.activeStartedAt
    }

    /// Monotonic onset timestamp (ns) of the currently open utterance, if any.
    public var currentUtteranceStartedUptimeNs: UInt64? {
        current.withLock { $0 }?.utteranceTiming.activeStartedUptimeNs
    }

    /// Wall-clock onset timestamp of the most recently finalized utterance.
    public var lastFinalUtteranceStartedAt: Date? {
        current.withLock { $0 }?.utteranceTiming.lastFinalStartedAt
    }

    /// Monotonic onset timestamp (ns) of the most recently finalized utterance.
    public var lastFinalUtteranceStartedUptimeNs: UInt64? {
        current.withLock { $0 }?.utteranceTiming.lastFinalStartedUptimeNs
    }

    fileprivate static let phrases = ["stop", "cancel", "abort", "halt", "stop skydive", "cancel that"]
    private static let exactInterruptions: Set<String> = [
        "stop", "cancel", "abort", "halt", "stop skydive", "cancel that"
    ]

    public static func isInterruption(_ text: String) -> Bool {
        let normalized = text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .joined(separator: " ")
        return exactInterruptions.contains(normalized)
    }

    /// Returns once the audio graph is running. Partial and final text callbacks
    /// run serially, separately from the queue that detects interruptions.
    public func start(onPartial: @escaping @Sendable (String) -> Void,
                      onFinal: @escaping @Sendable (String) -> Void,
                      onError: @escaping @Sendable (Error) -> Void) async throws {
        try await start(onPartial: onPartial, onFinal: onFinal, onError: onError, onAudioLevel: onAudioLevel)
    }

    /// Same as `start(onPartial:onFinal:onError:)`, with a per-session level
    /// callback that replaces the one given at init.
    public func start(onPartial: @escaping @Sendable (String) -> Void,
                      onFinal: @escaping @Sendable (String) -> Void,
                      onError: @escaping @Sendable (Error) -> Void,
                      onAudioLevel: (@Sendable (Float) -> Void)?) async throws {
        let session = SpeechSession(
            onAbort: onAbort, onInterrupt: onInterrupt, onLevel: onAudioLevel,
            onPartial: onPartial, onFinal: onFinal, onTranscript: nil, onError: onError,
            adaptiveEndpointing: { [weak self] in self?.adaptiveEndpointing.load(ordering: .acquiring) ?? true },
            onTerminate: { [weak self] ended in self?.clearIfCurrent(ended) }
        )
        try await begin(session, file: nil, chunkMs: 20)
    }

    /// Starts live recognition with rich `SpeechTranscript` events carrying
    /// utterance onset timestamps (`utteranceStartedAt` / `utteranceStartedUptimeNs`).
    public func start(onPartial: @escaping @Sendable (String) -> Void = { _ in },
                      onFinal: @escaping @Sendable (String) -> Void = { _ in },
                      onTranscript: @escaping @Sendable (SpeechTranscript) -> Void,
                      onError: @escaping @Sendable (Error) -> Void,
                      onAudioLevel: (@Sendable (Float) -> Void)? = nil) async throws {
        let session = SpeechSession(
            onAbort: onAbort, onInterrupt: onInterrupt, onLevel: onAudioLevel ?? self.onAudioLevel,
            onPartial: onPartial, onFinal: onFinal, onTranscript: onTranscript, onError: onError,
            adaptiveEndpointing: { [weak self] in self?.adaptiveEndpointing.load(ordering: .acquiring) ?? true },
            onTerminate: { [weak self] ended in self?.clearIfCurrent(ended) }
        )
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
            onAbort: onAbort, onInterrupt: onInterrupt, onLevel: nil, onPartial: onPartial,
            onFinal: { text in onFinal(text); completion.finish() },
            onTranscript: nil,
            onError: { completion.finish(throwing: $0) },
            adaptiveEndpointing: { [weak self] in self?.adaptiveEndpointing.load(ordering: .acquiring) ?? true },
            onTerminate: { [weak self] ended in self?.clearIfCurrent(ended) }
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

    private func clearIfCurrent(_ session: SpeechSession) {
        current.withLock { if $0 === session { $0 = nil } }
    }

    private func release(_ session: SpeechSession) {
        clearIfCurrent(session)
        session.stop()
    }

    private func begin(_ session: SpeechSession, file: AVAudioFile?, chunkMs: Int) async throws {
        try current.withLock {
            guard $0 == nil else { throw SpeechFailure.busy }
            $0 = session
        }
        do {
            try Task.checkCancellation()
            if let file {
                try await Self.authorizeSpeech(session: session)
                try Task.checkCancellation()
                try session.startLegacy(locale: locale, file: file, chunkMs: chunkMs)
                return
            }

            try await Self.authorizeMicrophone(session: session)
            try Task.checkCancellation()
            guard !session.cancelled.load(ordering: .acquiring) else { throw CancellationError() }

            if #available(macOS 26.0, *), SpeechTranscriber.isAvailable {
                switch await Self.probeNativeSpeech(locale: locale) {
                case .installed(let resolvedLocale):
                    do {
                        try await session.startNative(locale: resolvedLocale, chunkMs: chunkMs)
                        return
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch SpeechFailure.noInput {
                        throw SpeechFailure.noInput
                    } catch {
                        if Self.legacyOnDeviceAvailable(locale: locale) {
                            try await Self.authorizeSpeech(session: session)
                            try Task.checkCancellation()
                            try session.startLegacy(locale: locale, file: nil, chunkMs: chunkMs)
                            return
                        }
                        throw error
                    }
                case .supported(let resolvedLocale):
                    Self.triggerBackgroundNativeDownload(locale: resolvedLocale)
                    if Self.legacyOnDeviceAvailable(locale: locale) {
                        try await Self.authorizeSpeech(session: session)
                        try Task.checkCancellation()
                        try session.startLegacy(locale: locale, file: nil, chunkMs: chunkMs)
                        return
                    }
                    throw SpeechFailure.downloadingNativeModel
                case .downloading:
                    if Self.legacyOnDeviceAvailable(locale: locale) {
                        try await Self.authorizeSpeech(session: session)
                        try Task.checkCancellation()
                        try session.startLegacy(locale: locale, file: nil, chunkMs: chunkMs)
                        return
                    }
                    throw SpeechFailure.downloadingNativeModel
                case .unsupported:
                    break
                }
            }

            try await Self.authorizeSpeech(session: session)
            try Task.checkCancellation()
            try session.startLegacy(locale: locale, file: nil, chunkMs: chunkMs)
        } catch {
            release(session)
            throw error
        }
    }

    private enum NativeProbe: Sendable {
        case installed(Locale)
        case downloading(Locale)
        case supported(Locale)
        case unsupported
    }

    @available(macOS 26.0, *)
    private static func resolveNativeLocale(for locale: Locale) async -> Locale? {
        if let equivalent = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            return equivalent
        }
        if let language = locale.language.languageCode?.identifier {
            let supported = await SpeechTranscriber.supportedLocales
            if let match = supported.first(where: { $0.language.languageCode?.identifier == language }) {
                return match
            }
        }
        return nil
    }

    @available(macOS 26.0, *)
    private static func probeNativeSpeech(locale: Locale) async -> NativeProbe {
        guard let resolvedLocale = await resolveNativeLocale(for: locale) else {
            return .unsupported
        }
        let transcriber = SpeechTranscriber(locale: resolvedLocale, preset: .progressiveTranscription)
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed: return .installed(resolvedLocale)
        case .downloading: return .downloading(resolvedLocale)
        case .supported: return .supported(resolvedLocale)
        case .unsupported: return .unsupported
        @unknown default: return .unsupported
        }
    }

    @available(macOS 26.0, *)
    private static func triggerBackgroundNativeDownload(locale: Locale) {
        guard !nativeDownloadInFlight.exchange(true, ordering: .acquiringAndReleasing) else { return }
        Task.detached(priority: .utility) {
            defer { nativeDownloadInFlight.store(false, ordering: .releasing) }
            let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            guard let request = try? await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else {
                return
            }
            try? await request.downloadAndInstall()
        }
    }

    private static func legacyOnDeviceAvailable(locale: Locale) -> Bool {
        let auth = SFSpeechRecognizer.authorizationStatus()
        guard auth == .authorized || auth == .notDetermined else { return false }
        guard let usage = Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") as? String,
              !usage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard let recognizer = SFSpeechRecognizer(locale: locale) else { return false }
        return recognizer.isAvailable && recognizer.supportsOnDeviceRecognition
    }

    private static func requireUsageDescription(_ key: String) throws {
        // A SwiftPM host can lack a usage string. Requesting permission in
        // that process would terminate it before Swift could report an error.
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw SpeechFailure.metadata(key) }
    }

    private static func authorizeSpeech(session: SpeechSession) async throws {
        try requireUsageDescription("NSSpeechRecognitionUsageDescription")
        var speech = SFSpeechRecognizer.authorizationStatus()
        if speech == .notDetermined {
            speech = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
        }
        try Task.checkCancellation()
        guard !session.cancelled.load(ordering: .acquiring) else { throw CancellationError() }
        guard speech == .authorized else { throw SpeechFailure.permission("Speech Recognition") }
    }

    private static func authorizeMicrophone(session: SpeechSession) async throws {
        try requireUsageDescription("NSMicrophoneUsageDescription")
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

/// Type-erased bridge so `SpeechSession` can hold a macOS 26+ `SpeechAnalyzer`
/// pipeline while keeping the package's macOS 15 deployment target.
private protocol NativeAnalyzerHandle: AnyObject, Sendable {
    func yield(_ buffer: AVAudioPCMBuffer) throws
    func requestFinalization()
    func stop(cancel: Bool)
}

/// All mutable converter/task fields are confined to `SpeechSession.work`.
@available(macOS 26.0, *)
private final class NativeSpeechAnalyzerHandle: NativeAnalyzerHandle, @unchecked Sendable {
    private let analyzer: SpeechAnalyzer
    private let analyzerFormat: AVAudioFormat
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private var converter: AVAudioConverter?
    private var resultsTask: Task<Void, Never>?

    init(analyzer: SpeechAnalyzer,
         analyzerFormat: AVAudioFormat,
         continuation: AsyncStream<AnalyzerInput>.Continuation) {
        self.analyzer = analyzer
        self.analyzerFormat = analyzerFormat
        self.continuation = continuation
    }

    func setResultsTask(_ task: Task<Void, Never>) {
        resultsTask = task
    }

    func yield(_ inputBuffer: AVAudioPCMBuffer) throws {
        guard let converted = try convert(inputBuffer) else { return }
        continuation.yield(AnalyzerInput(buffer: converted))
    }

    func requestFinalization() {
        let analyzer = self.analyzer
        Task {
            try? await analyzer.finalize(through: nil)
        }
    }

    func stop(cancel: Bool) {
        converter = nil
        continuation.finish()
        let task = resultsTask
        resultsTask = nil
        let analyzer = self.analyzer
        if cancel {
            task?.cancel()
            Task {
                await analyzer.cancelAndFinishNow()
            }
        } else {
            Task {
                try? await analyzer.finalizeAndFinishThroughEndOfInput()
                task?.cancel()
            }
        }
    }

    private func convert(_ inputBuffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer? {
        let sourceFormat = inputBuffer.format
        if sourceFormat == analyzerFormat {
            return inputBuffer
        }
        let activeConverter: AVAudioConverter
        if let existing = converter,
           existing.inputFormat == sourceFormat,
           existing.outputFormat == analyzerFormat {
            activeConverter = existing
        } else {
            guard let created = AVAudioConverter(from: sourceFormat, to: analyzerFormat) else {
                throw SpeechFailure.noInput
            }
            converter = created
            activeConverter = created
        }
        let ratio = analyzerFormat.sampleRate / sourceFormat.sampleRate
        let estimatedFrames = max(1, AVAudioFrameCount((Double(inputBuffer.frameLength) * ratio).rounded(.up)) + 64)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: analyzerFormat, frameCapacity: estimatedFrames) else {
            return nil
        }
        var provided = false
        var conversionError: NSError?
        let status = activeConverter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return inputBuffer
        }
        if status == .error, let conversionError {
            throw conversionError
        }
        guard outputBuffer.frameLength > 0 else { return nil }
        return outputBuffer
    }
}

/// All mutable recognition and graph state lives on work. The audio thread
/// only owns the producer side of AudioRing.
private final class SpeechSession: @unchecked Sendable {
    struct UtteranceTiming: Sendable {
        var activeStartedAt: Date?
        var activeStartedUptimeNs: UInt64?
        var lastFinalStartedAt: Date?
        var lastFinalStartedUptimeNs: UInt64?
    }

    let cancelled = Atomic(false)
    private let timingState = Mutex(UtteranceTiming())
    var utteranceTiming: UtteranceTiming { timingState.withLock { $0 } }

    private let work = DispatchQueue(label: "Mach.speech.recognition", qos: .userInteractive)
    private let delivery = DispatchQueue(label: "Mach.speech.transcripts", qos: .userInitiated)
    private let workKey = DispatchSpecificKey<Void>()
    private let onAbort: @Sendable () -> Void
    private let onInterrupt: @Sendable (Double) -> Void
    private let onLevel: (@Sendable (Float) -> Void)?
    private let onPartial: @Sendable (String) -> Void
    private let onFinal: @Sendable (String) -> Void
    private let onTranscript: (@Sendable (SpeechTranscript) -> Void)?
    private let onError: @Sendable (Error) -> Void
    private let adaptiveEndpointing: @Sendable () -> Bool
    private let onTerminate: (@Sendable (SpeechSession) -> Void)?
    /// Levels go to their own queue so a slow HUD never delays transcripts.
    private let levels = DispatchQueue(label: "Mach.speech.levels", qos: .userInteractive)

    // Default (non-adaptive) endpointing constants.
    private static let endSilenceMs = AdaptiveEndpointPolicy.incompleteClauseSilenceMs
    private static let settleMs = 350.0
    /// Fallback when the room never gets quiet enough: transcript unchanged this long.
    private static let stableFallbackMs = 2600.0
    /// Recognition requests are rolled over well before the ~1 minute limit.
    private static let segmentLimitMs = 50_000.0
    /// Consecutive recognizer failures tolerated before live listening gives up.
    private static let maxRestarts = 5

    private var stopped = false
    private var nativeHandle: (any NativeAnalyzerHandle)?
    private var pendingNativeFinal: String?
    private var lastVadFallbackText: String?
    private var lastVadFallbackNs: UInt64 = 0
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var audio: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var timer: DispatchSourceTimer?
    private var streamingFile = false
    private var segment = 0
    private var startedNs: UInt64 = 0
    private var changedNs: UInt64 = 0
    private var finishingNs: UInt64?
    private var utteranceStartedAt: Date?
    private var utteranceStartedUptimeNs: UInt64?
    private var silenceMs = 0
    private var voicedRun = 0
    private var noiseFloor: Float = 0.004
    private var level: Float = 0
    private var chunkMs = 20
    private var restarts = 0
    private var transcript = ""
    private var interrupted = false

    init(onAbort: @escaping @Sendable () -> Void, onInterrupt: @escaping @Sendable (Double) -> Void,
         onLevel: (@Sendable (Float) -> Void)?,
         onPartial: @escaping @Sendable (String) -> Void, onFinal: @escaping @Sendable (String) -> Void,
         onTranscript: (@Sendable (SpeechTranscript) -> Void)?,
         onError: @escaping @Sendable (Error) -> Void,
         adaptiveEndpointing: @escaping @Sendable () -> Bool,
         onTerminate: (@Sendable (SpeechSession) -> Void)? = nil) {
        self.onAbort = onAbort
        self.onInterrupt = onInterrupt
        self.onLevel = onLevel
        self.onPartial = onPartial
        self.onFinal = onFinal
        self.onTranscript = onTranscript
        self.onError = onError
        self.adaptiveEndpointing = adaptiveEndpointing
        self.onTerminate = onTerminate
        work.setSpecific(key: workKey, value: ())
    }

    private func ensureUtteranceOnset(nowDate: Date = Date(), uptimeNs: UInt64 = MachClock.nowNanos()) -> (Date, UInt64) {
        if let existingDate = utteranceStartedAt, let existingNs = utteranceStartedUptimeNs {
            return (existingDate, existingNs)
        }
        utteranceStartedAt = nowDate
        utteranceStartedUptimeNs = uptimeNs
        timingState.withLock {
            $0.activeStartedAt = nowDate
            $0.activeStartedUptimeNs = uptimeNs
        }
        return (nowDate, uptimeNs)
    }

    private func clearActiveUtteranceOnset() {
        utteranceStartedAt = nil
        utteranceStartedUptimeNs = nil
        timingState.withLock {
            $0.activeStartedAt = nil
            $0.activeStartedUptimeNs = nil
        }
    }

    private func endpointThresholds(for text: String) -> (silenceMs: Int, settleMs: Double) {
        guard adaptiveEndpointing() else {
            return (Self.endSilenceMs, Self.settleMs)
        }
        let silence = AdaptiveEndpointPolicy.recommendedSilenceMs(for: text)
        let settle = AdaptiveEndpointPolicy.recommendedSettleMs(for: silence)
        return (silence, settle)
    }

    @available(macOS 26.0, *)
    func startNative(locale: Locale, chunkMs: Int) async throws {
        guard !cancelled.load(ordering: .acquiring) else { throw CancellationError() }
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw SpeechFailure.unavailable(locale.identifier)
        }
        try Task.checkCancellation()
        guard !cancelled.load(ordering: .acquiring) else { throw CancellationError() }

        let options = SpeechAnalyzer.Options(priority: .userInteractive, modelRetention: .lingering)
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: options)
        let context = AnalysisContext()
        context.contextualStrings[.general] = SpeechEngine.phrases
        try? await analyzer.setContext(context)
        try await analyzer.prepareToAnalyze(in: analyzerFormat)

        try Task.checkCancellation()
        guard !cancelled.load(ordering: .acquiring) else {
            await analyzer.cancelAndFinishNow()
            throw CancellationError()
        }

        let (inputSequence, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream(
            bufferingPolicy: .bufferingNewest(128)
        )
        let handle = NativeSpeechAnalyzerHandle(
            analyzer: analyzer,
            analyzerFormat: analyzerFormat,
            continuation: inputContinuation
        )

        let resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let session = self else { break }
                    let received = MachClock.nowNanos()
                    let text = String(result.text.characters)
                    let isFinal = result.isFinal
                    session.work.async { [weak session] in
                        guard let session, !session.stopped else { return }
                        session.receiveNative(text, final: isFinal, received: received)
                    }
                }
            } catch is CancellationError {
                // Expected during stop()
            } catch {
                guard let session = self else { return }
                session.work.async { [weak session] in
                    guard let session, !session.stopped else { return }
                    session.terminate(error)
                }
            }
        }
        handle.setResultsTask(resultsTask)

        do {
            try await analyzer.start(inputSequence: inputSequence)
        } catch {
            handle.stop(cancel: true)
            throw error
        }

        try work.sync {
            guard !stopped else {
                handle.stop(cancel: true)
                throw CancellationError()
            }
            self.chunkMs = chunkMs
            self.streamingFile = false
            self.startedNs = MachClock.nowNanos()
            self.changedNs = self.startedNs
            self.finishingNs = nil
            self.pendingNativeFinal = nil
            self.lastVadFallbackText = nil
            self.silenceMs = 0
            self.voicedRun = 0
            self.transcript = ""
            self.interrupted = false
            self.restarts = 0
            self.clearActiveUtteranceOnset()
            self.nativeHandle = handle
            do {
                let pump = try setupMicrophoneGraph()
                timer = pump
                pump.resume()
            } catch {
                self.nativeHandle = nil
                handle.stop(cancel: true)
                throw error
            }
        }
    }

    func startLegacy(locale: Locale, file: AVAudioFile?, chunkMs: Int) throws {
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
            self.chunkMs = chunkMs
            streamingFile = file != nil
            let pump: DispatchSourceTimer
            if let file {
                let frames = try Self.frameCount(file.processingFormat.sampleRate, chunkMs)
                pump = DispatchSource.makeTimerSource(queue: work)
                pump.schedule(deadline: .now(), repeating: .milliseconds(chunkMs))
                pump.setEventHandler { [weak self] in self?.readFile(file, frames: frames) }
            } else {
                pump = try setupMicrophoneGraph()
            }
            beginSegment()
            timer = pump
            pump.resume()
        }
    }

    private static func hasValidFormat(_ format: AVAudioFormat) -> Bool {
        format.sampleRate.isFinite && format.sampleRate > 0
            && format.channelCount > 0 && format.channelCount <= 64
    }

    private func teardownMicrophoneGraph() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        audio?.stop()
        audio = nil
    }

    private func setupMicrophoneGraph() throws -> DispatchSourceTimer {
        teardownMicrophoneGraph()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.inputFormat(forBus: 0)
        let outputFormat = input.outputFormat(forBus: 0)
        guard Self.hasValidFormat(inputFormat) else { throw SpeechFailure.noInput }

        let connectFormat: AVAudioFormat?
        let sampleRate: Double
        if Self.hasValidFormat(outputFormat),
           outputFormat.commonFormat == .pcmFormatFloat32,
           !outputFormat.isInterleaved {
            connectFormat = outputFormat
            sampleRate = outputFormat.sampleRate
        } else if Self.hasValidFormat(outputFormat),
                  inputFormat.commonFormat == .pcmFormatFloat32,
                  !inputFormat.isInterleaved {
            connectFormat = nil
            sampleRate = inputFormat.sampleRate
        } else {
            throw SpeechFailure.noInput
        }

        let frames = try Self.frameCount(sampleRate, chunkMs)
        let ring = try AudioRing(rate: sampleRate, frames: Int(frames))
        // AVAudioNode.installTap clamps its interval to 100–400 ms.
        // A render sink taps the input directly, preserving 20 ms chunks.
        let sink = AVAudioSinkNode { _, count, buffers in
            ring.write(buffers, count: Int(count))
            return noErr
        }
        engine.attach(sink)
        engine.connect(input, to: sink, format: connectFormat)
        engine.prepare()
        try engine.start()
        audio = engine
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.work.async { [weak self] in
                self?.handleAudioConfigurationChange()
            }
        }
        let pump = DispatchSource.makeTimerSource(queue: work)
        pump.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        pump.setEventHandler { [weak self] in self?.readMicrophone(ring) }
        return pump
    }

    private func handleAudioConfigurationChange() {
        guard !stopped, !streamingFile else { return }
        timer?.cancel()
        timer = nil
        do {
            let pump = try setupMicrophoneGraph()
            timer = pump
            pump.resume()
        } catch {
            terminate(error)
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
        voicedRun = 0
        transcript = ""
        interrupted = false
        clearActiveUtteranceOnset()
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
            if Self.isDictationDisabledError(error) || recognizer?.isAvailable == false {
                terminate(SpeechFailure.dictationDisabled)
                return
            }
            guard !streamingFile else { terminate(error); return }
            // Live listening survives routine silence timeouts and transient
            // recognizer hiccups, without falsely delivering partials as final.
            let ns = error as NSError
            let silent = ns.domain == "kAFAssistantErrorDomain" && ns.code == 1110
                && MachClock.elapsedMs(since: startedNs) > 1000
            if !silent { restarts += 1 }
            guard restarts <= Self.maxRestarts else { terminate(error); return }
            beginSegment()
        } else if final {
            let onset = ensureUtteranceOnset(uptimeNs: received)
            if streamingFile {
                guard !text.isEmpty else { terminate(SpeechFailure.noSpeech); return }
                terminate(nil)
                let event = SpeechTranscript(
                    text: text,
                    isFinal: true,
                    utteranceStartedAt: onset.0,
                    utteranceStartedUptimeNs: onset.1
                )
                // This also resolves the file caller's completion stream.
                delivery.async { [onFinal, onTranscript] in
                    onFinal(text)
                    onTranscript?(event)
                }
            } else {
                // The final after endAudio can be empty; fall back to the last partial.
                let words = text.isEmpty ? transcript : text
                beginSegment() // keep listening while the caller handles this command
                deliverFinal(words, startedAt: onset.0, startedUptimeNs: onset.1)
            }
        } else if !text.isEmpty, text != transcript {
            let onset = ensureUtteranceOnset(uptimeNs: received)
            changedNs = received
            transcript = text
            restarts = 0
            let event = SpeechTranscript(
                text: text,
                isFinal: false,
                utteranceStartedAt: onset.0,
                utteranceStartedUptimeNs: onset.1
            )
            delivery.async { [self] in
                if !cancelled.load(ordering: .acquiring) {
                    onPartial(text)
                    onTranscript?(event)
                }
            }
        }
    }

    private static func isDictationDisabledError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == "kAFAssistantErrorDomain", [1101, 1107, 203, 1700].contains(ns.code) {
            return true
        }
        if ns.localizedDescription.localizedCaseInsensitiveContains("dictation") {
            return true
        }
        if let reason = ns.localizedFailureReason, reason.localizedCaseInsensitiveContains("dictation") {
            return true
        }
        return false
    }

    private static func normalizeForDedup(_ text: String) -> String {
        text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .joined(separator: " ")
    }

    private func receiveNative(_ rawText: String, final: Bool, received: UInt64) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty && !interrupted && SpeechEngine.isInterruption(text) {
            interrupted = true
            onAbort()
            onInterrupt(MachClock.elapsedMs(since: received))
            guard !stopped else { return }
        }
        if final {
            let words = text.isEmpty ? (pendingNativeFinal ?? transcript) : text
            let onset = ensureUtteranceOnset(uptimeNs: received)
            finishingNs = nil
            pendingNativeFinal = nil
            transcript = ""
            silenceMs = 0
            voicedRun = 0
            interrupted = false
            changedNs = received
            clearActiveUtteranceOnset()
            guard !words.isEmpty else { return }
            if let previous = lastVadFallbackText,
               MachClock.elapsedMs(since: lastVadFallbackNs) < 3000,
               Self.normalizeForDedup(words) == Self.normalizeForDedup(previous) {
                lastVadFallbackText = nil
                return
            }
            lastVadFallbackText = nil
            deliverFinal(words, startedAt: onset.0, startedUptimeNs: onset.1)
        } else if !text.isEmpty, text != transcript {
            let onset = ensureUtteranceOnset(uptimeNs: received)
            changedNs = received
            transcript = text
            restarts = 0
            let event = SpeechTranscript(
                text: text,
                isFinal: false,
                utteranceStartedAt: onset.0,
                utteranceStartedUptimeNs: onset.1
            )
            delivery.async { [self] in
                if !cancelled.load(ordering: .acquiring) {
                    onPartial(text)
                    onTranscript?(event)
                }
            }
        }
    }

    private func deliverFinal(_ text: String, startedAt: Date, startedUptimeNs: UInt64) {
        guard !text.isEmpty else { return }
        restarts = 0
        timingState.withLock {
            $0.lastFinalStartedAt = startedAt
            $0.lastFinalStartedUptimeNs = startedUptimeNs
        }
        let event = SpeechTranscript(
            text: text,
            isFinal: true,
            utteranceStartedAt: startedAt,
            utteranceStartedUptimeNs: startedUptimeNs
        )
        delivery.async { [self] in
            if !cancelled.load(ordering: .acquiring) {
                onFinal(text)
                onTranscript?(event)
            }
        }
    }

    private func readMicrophone(_ ring: AudioRing) {
        if let nativeHandle {
            readMicrophoneNative(ring, handle: nativeHandle)
            return
        }
        guard readyForAudio() else { return }
        guard audio?.isRunning == true else { terminate(SpeechFailure.noInput); return }
        do {
            while let buffer = try ring.read() {
                request?.append(buffer)
                let rms = measure(buffer)
                // Adaptive voice activity: speech is well above the tracked
                // noise floor. Two voiced chunks in a row (40 ms) count as the
                // user resuming, which resets the silence timer, so a pause
                // between words never ends the utterance; a lone click does not.
                let voiced = rms > max(0.006, noiseFloor * 3)
                if voiced {
                    voicedRun += 1
                    if voicedRun == 2 && utteranceStartedAt == nil {
                        _ = ensureUtteranceOnset()
                    }
                    silenceMs = 0
                    noiseFloor += (rms - noiseFloor) * 0.0005
                } else {
                    voicedRun = 0
                    silenceMs += chunkMs
                    if transcript.isEmpty && silenceMs >= 300 && utteranceStartedAt != nil {
                        clearActiveUtteranceOnset()
                    }
                    noiseFloor += (rms - noiseFloor) * (rms < noiseFloor ? 0.2 : 0.02)
                }
                noiseFloor = min(max(noiseFloor, 0.0005), 0.018)
                let stableMs = MachClock.elapsedMs(since: changedNs)
                let thresholds = endpointThresholds(for: transcript)
                let endpoint = !transcript.isEmpty
                    && ((silenceMs >= thresholds.silenceMs && stableMs >= thresholds.settleMs)
                        || (stableMs >= Self.stableFallbackMs && silenceMs >= 200))
                if endpoint || MachClock.elapsedMs(since: startedNs) >= Self.segmentLimitMs {
                    if transcript.isEmpty {
                        rollSegment() // nothing heard: no need to wait for a final
                    } else {
                        finishSegment()
                    }
                    break
                }
            }
        } catch { terminate(error) }
    }

    private func readMicrophoneNative(_ ring: AudioRing, handle: any NativeAnalyzerHandle) {
        guard !stopped else { return }
        guard audio?.isRunning == true else { terminate(SpeechFailure.noInput); return }
        do {
            while let buffer = try ring.read() {
                let rms = measure(buffer)
                try handle.yield(buffer)
                let voiced = rms > max(0.006, noiseFloor * 3)
                if voiced {
                    voicedRun += 1
                    if voicedRun == 2 && utteranceStartedAt == nil {
                        _ = ensureUtteranceOnset()
                    }
                    silenceMs = 0
                    noiseFloor += (rms - noiseFloor) * 0.0005
                } else {
                    voicedRun = 0
                    silenceMs += chunkMs
                    if transcript.isEmpty && silenceMs >= 300 && utteranceStartedAt != nil {
                        clearActiveUtteranceOnset()
                    }
                    noiseFloor += (rms - noiseFloor) * (rms < noiseFloor ? 0.2 : 0.02)
                }
                noiseFloor = min(max(noiseFloor, 0.0005), 0.018)

                if let finishingNs {
                    if MachClock.elapsedMs(since: finishingNs) > 1500 {
                        let words = pendingNativeFinal ?? transcript
                        let onset = ensureUtteranceOnset()
                        self.finishingNs = nil
                        pendingNativeFinal = nil
                        if transcript == words { transcript = "" }
                        silenceMs = 0
                        voicedRun = 0
                        interrupted = false
                        clearActiveUtteranceOnset()
                        if !words.isEmpty {
                            lastVadFallbackText = words
                            lastVadFallbackNs = MachClock.nowNanos()
                            deliverFinal(words, startedAt: onset.0, startedUptimeNs: onset.1)
                        }
                    }
                    continue
                }

                let stableMs = MachClock.elapsedMs(since: changedNs)
                let thresholds = endpointThresholds(for: transcript)
                let endpoint = !transcript.isEmpty
                    && ((silenceMs >= thresholds.silenceMs && stableMs >= thresholds.settleMs)
                        || (stableMs >= Self.stableFallbackMs && silenceMs >= 200))
                if endpoint {
                    finishingNs = MachClock.nowNanos()
                    pendingNativeFinal = transcript
                    handle.requestFinalization()
                }
            }
        } catch { terminate(error) }
    }

    /// RMS of one chunk, plus a smoothed 0...1 level for the HUD orb.
    private func measure(_ buffer: AVAudioPCMBuffer) -> Float {
        var rms: Float = 0
        if let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            vDSP_rmsqv(channel, 1, &rms, vDSP_Length(buffer.frameLength))
        }
        if let onLevel {
            // Map −55…−10 dBFS onto 0…1; fast attack, gentle release.
            let db = 20 * log10(max(rms, 1e-7))
            let target = min(max((db + 55) / 45, 0), 1)
            level = target > level ? level + (target - level) * 0.6 : level + (target - level) * 0.25
            if level < 0.002 { level = 0 }
            let value = level
            levels.async { onLevel(value) }
        }
        return rms
    }

    /// Abandons the current request without waiting for its final, and starts a new one.
    private func rollSegment() {
        let old = task
        request?.endAudio()
        beginSegment()
        old?.cancel()
    }

    private func readFile(_ file: AVAudioFile, frames: AVAudioFrameCount) {
        guard readyForAudio() else { return }
        do {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames)
            else { throw SpeechFailure.invalidFile }
            try file.read(into: buffer, frameCount: frames)
            if buffer.frameLength > 0 {
                request?.append(buffer)
                _ = measure(buffer)
            }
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
            if streamingFile {
                terminate(SpeechFailure.timeout)
            } else {
                // The recognizer never finalized: keep the last partial and move on.
                let words = transcript
                let onset = ensureUtteranceOnset()
                rollSegment()
                deliverFinal(words, startedAt: onset.0, startedUptimeNs: onset.1)
            }
        }
        return false
    }

    func stop() {
        cancelled.store(true, ordering: .releasing)
        if DispatchQueue.getSpecific(key: workKey) != nil {
            terminate(CancellationError())
        } else {
            work.async { [self] in terminate(CancellationError()) }
        }
    }

    private func terminate(_ error: Error?) {
        guard !stopped else { return }
        stopped = true
        if error != nil { cancelled.store(true, ordering: .releasing) }
        timer?.cancel()
        timer = nil
        teardownMicrophoneGraph()
        let handle = nativeHandle
        nativeHandle = nil
        pendingNativeFinal = nil
        handle?.stop(cancel: error != nil)
        if finishingNs == nil { request?.endAudio() }
        if error != nil { task?.cancel() }
        task = nil
        request = nil
        recognizer = nil
        onTerminate?(self)
        if let onLevel, level > 0 {
            level = 0
            levels.async { onLevel(0) }
        }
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

    func write(_ bufferList: UnsafePointer<AudioBufferList>, count: Int) {
        guard count > 0, count <= capacity, bufferList.pointee.mNumberBuffers >= 1 else { return }
        let input = bufferList.pointee.mBuffers
        let cursor = produced.load(ordering: .relaxed)
        guard let raw = input.mData, count * MemoryLayout<Float>.stride <= input.mDataByteSize else { return }
        if cursor - consumed.load(ordering: .acquiring) + count > capacity {
            // Signal consumer to drop oldest backlog rather than killing the live session.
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
        var cursor = consumed.load(ordering: .relaxed)
        if overrun.exchange(false, ordering: .acquiringAndReleasing) {
            // Drop oldest unread chunks cleanly on the consumer side and keep listening.
            let latest = produced.load(ordering: .acquiring)
            let aligned = max(cursor, (latest / frames) * frames)
            let keepOne = aligned >= frames && aligned - frames >= cursor ? aligned - frames : aligned
            consumed.store(keepOne, ordering: .releasing)
            cursor = keepOne
        }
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

private enum SpeechFailure: LocalizedError, Equatable {
    case metadata(String), permission(String), unavailable(String)
    case dictationDisabled, downloadingNativeModel, busy, invalidFile, noInput, noSpeech, timeout, overrun

    var errorDescription: String? {
        switch self {
        case .metadata(let key): return "The executable needs a nonempty \(key) in its Info.plist."
        case .permission(let service): return "Enable \(service) in System Settings → Privacy & Security."
        case .unavailable(let locale): return "On-device recognition unavailable for \(locale). Check Dictation language assets."
        case .dictationDisabled: return "Dictation is disabled in macOS System Settings → Keyboard → Dictation."
        case .downloadingNativeModel: return "Downloading on-device speech model (or enable Dictation in System Settings → Keyboard)."
        case .busy: return "Stop the current speech session before starting another."
        case .invalidFile: return "Expected a nonempty local audio file and a chunk size between 1 and 1000 ms."
        case .noInput: return "No usable microphone input. Check the selected input device."
        case .noSpeech: return "No speech was recognized."
        case .timeout: return "Timed out waiting for the final on-device transcript."
        case .overrun: return "Audio input overran the recognition queue. Stopped listening."
        }
    }
}
