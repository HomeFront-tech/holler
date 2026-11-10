import Foundation
import AVFoundation
import Speech
import CoreAudio
import Accelerate

struct HollerError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

final class SpeechSession {
    let analyzer: SpeechAnalyzer
    let transcriber: DictationTranscriber
    let format: AVAudioFormat
    var input: AsyncStream<AnalyzerInput>.Continuation?
    var results: Task<Void, Error>?
    let punctuation: Bool
    init(_ analyzer: SpeechAnalyzer, _ transcriber: DictationTranscriber, _ format: AVAudioFormat, punctuation: Bool) {
        self.analyzer = analyzer; self.transcriber = transcriber; self.format = format; self.punctuation = punctuation
    }
    static func make(words: [String], punctuation: Bool) async throws -> SpeechSession {
        var locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale.current)
        if locale == nil { locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) }
        guard let locale else { throw HollerError(message: "Apple dictation does not support the current locale or English.") }
        // `.punctuation` is Apple's own full stops, commas and sentence capitals; without it the text comes back as
        // one unbroken lower-case run.
        let transcriber = DictationTranscriber(locale: locale, contentHints: [.shortForm], transcriptionOptions: punctuation ? [.punctuation] : [],
            reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: [])
        // Transcription is always on-device. If Apple's dictation model isn't on this Mac yet, fetch it once
        // from Apple (the same download System Settings does); nothing you say ever leaves the Mac.
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            Log.event("installing Apple dictation assets")
            try await request.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw HollerError(message: "Apple dictation provided no compatible audio format.")
        }
        let context = AnalysisContext()
        context.contextualStrings[.general] = words
        try await analyzer.setContext(context)
        try await analyzer.prepareToAnalyze(in: format)
        return SpeechSession(analyzer, transcriber, format, punctuation: punctuation)
    }
    func begin(onResult: @escaping (String, Bool) -> Void, onFailure: @escaping () -> Void = {}) async throws {
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        input = continuation
        results = Task {
            do {
                for try await result in transcriber.results { onResult(String(result.text.characters), result.isFinal) }
            } catch {
                // If Apple's recognizer dies mid-dictation, say so now; otherwise a hands-free session would keep
                // the microphone open feeding a dead stream until you tap Fn.
                if !Task.isCancelled { onFailure() }
                throw error
            }
        }
        try await analyzer.start(inputSequence: stream)
    }
    func finish() async throws {
        input?.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        try await results?.value
    }
    func cancel() async {
        input?.finish(); await analyzer.cancelAndFinishNow(); results?.cancel()
    }
}

func audioConverter(from: AVAudioFormat, to: AVAudioFormat) -> AVAudioConverter? {
    guard let converter = AVAudioConverter(from: from, to: to) else { return nil }
    if from.channelCount > 1 { converter.channelMap = [0] }
    return converter
}
func converted(_ buffer: AVAudioPCMBuffer, using converter: AVAudioConverter, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate + 64)
    guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
    var given = false
    var error: NSError?
    converter.convert(to: output, error: &error) { _, status in
        if given { status.pointee = .noDataNow; return nil }
        given = true; status.pointee = .haveData; return buffer
    }
    return error == nil && output.frameLength > 0 ? output : nil
}

// The engine owns tap buffers only until its callback returns, so copy before dispatching.
private func copyAudio(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
    guard let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: source.frameLength) else { return nil }
    copy.frameLength = source.frameLength
    let src = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
    let dst = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
    for i in 0..<src.count {
        guard let from = src[i].mData, let to = dst[i].mData else { return nil }
        memcpy(to, from, Int(src[i].mDataByteSize))
    }
    return copy
}

final class Dictation {
    enum Failure: String {
        case noMicrophone = "no default microphone"
        case microphone = "microphone would not start"
        case speech = "speech setup failed"
        case stopped = "recognizer stopped mid-dictation"
        case stalled = "speech service not ready after 10 s of audio"
    }
    /// What a finished dictation hands back. `seconds` and `silent` describe the audio, never the words.
    struct Outcome {
        let text: String
        let seconds: Double
        let silent: Bool
    }
    var onText: (String) -> Void = { _ in }
    var onError: (Failure) -> Void = { _ in }
    var words: () -> [String] = { [] }
    var punctuation: () -> Bool = { true }
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var session: SpeechSession?
    private var warming: Task<SpeechSession, Error>?
    private var expiry: DispatchWorkItem?
    private var generation = 0
    private var pending: [AVAudioPCMBuffer] = []
    private var converter: AVAudioConverter?
    private var transcript = Transcript()
    private var active = false
    private var finishing = false
    private var finalizing = false
    private var completion: ((Outcome) -> Void)?
    // Measurements for the log and for telling "said nothing" from "dead microphone". No audio is kept.
    private var preparedAt = Date()
    private var readyAfter: TimeInterval?
    private var releasedAt: Date?
    private var seconds = 0.0
    private var chunk = 0.0
    private var peak: Float = 0

    func prepare() {
        generation += 1
        let gen = generation
        active = false; finishing = false; finalizing = false; transcript = Transcript(); pending = []; converter = nil
        preparedAt = Date(); readyAfter = nil; releasedAt = nil; seconds = 0; chunk = 0; peak = 0
        expiry?.cancel()
        // Test hook, never set in normal use: `defaults write com.github.homefront-tech.holler testAudioFile /path/to.aiff` makes
        // dictations read that file instead of the microphone, so the whole Fn -> text-in-the-box path can be tested
        // with nobody talking. `defaults delete com.github.homefront-tech.holler testAudioFile` switches it off.
        if let path = UserDefaults.standard.string(forKey: "testAudioFile"),
           let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) {
            Log.event("test audio file used instead of the microphone")
            while file.framePosition < file.length,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) {
                guard (try? file.read(into: buffer)) != nil, buffer.frameLength > 0 else { break }
                measure(buffer); pending.append(buffer)
            }
        } else {
            // A headless Mac may have no input; touching inputNode then can raise an ObjC exception.
            guard let device: UInt32 = audioValue(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, initial: UInt32(0)), device != 0 else {
                fail(.noMicrophone); return
            }
            let engine = AVAudioEngine()
            let node = engine.inputNode, format = node.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { fail(.noMicrophone); return }
            node.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
                guard let copy = copyAudio(buffer) else { return }
                DispatchQueue.main.async {
                    guard let self, self.generation == gen, !self.finishing else { return }
                    self.accept(copy)
                }
            }
            self.engine = engine
            // Unplugging or switching the microphone mid-dictation stops the engine. Leave evidence in the log.
            configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                if let self, self.generation == gen { Log.event("microphone changed mid-dictation") }
            }
            engine.prepare()
            do { try engine.start() } catch { fail(.microphone, detail: error); return }
        }
        let task = warming; warming = nil
        Task { @MainActor [self] in
            do {
                // A recognizer prepared after the last dictation is reused when it is still good; otherwise (it
                // failed, or the punctuation setting changed since) make a fresh one, which takes about 0.1 s.
                var ready = try? await task?.value
                if let stale = ready, stale.punctuation != punctuation() { await stale.cancel(); ready = nil }
                let session: SpeechSession
                if let ready { session = ready } else { session = try await SpeechSession.make(words: words(), punctuation: punctuation()) }
                guard generation == gen else { await session.cancel(); return }
                let context = AnalysisContext()
                context.contextualStrings[.general] = words()
                try await session.analyzer.setContext(context)
                guard generation == gen else { await session.cancel(); return }
                self.session = session
                try await session.begin(onResult: { [weak self] text, final in
                    DispatchQueue.main.async {
                        guard let self, self.generation == gen else { return }
                        self.transcript.receive(text, isFinal: final)
                        if self.active { self.onText(self.transcript.text) }
                    }
                }, onFailure: { [weak self] in
                    DispatchQueue.main.async {
                        guard let self, self.generation == gen, !self.finishing else { return }
                        self.fail(.stopped)
                    }
                })
                guard generation == gen else { await session.cancel(); return }
                readyAfter = Date().timeIntervalSince(preparedAt)
                flush()
                if finishing { finishSession(session, gen: gen) }
            } catch { if generation == gen { fail(.speech, detail: error) } }
        }
    }
    private func measure(_ buffer: AVAudioPCMBuffer) {
        let length = Double(buffer.frameLength) / buffer.format.sampleRate
        seconds += length
        if chunk == 0 { chunk = length }
        guard let samples = buffer.floatChannelData?[0] else { peak = 1; return } // not float: can't tell, assume sound
        var loudest: Float = 0
        vDSP_maxmgv(samples, 1, &loudest, vDSP_Length(buffer.frameLength))
        peak = max(peak, loudest)
    }
    private func accept(_ buffer: AVAudioPCMBuffer) {
        measure(buffer)
        if active, let session, session.input != nil { feed(buffer, to: session) }
        else {
            pending.append(buffer)
            // A stalled service must not accumulate unbounded raw microphone audio.
            if pending.reduce(0.0, { $0 + Double($1.frameLength) / $1.format.sampleRate }) > 10 { fail(.stalled) }
        }
    }
    private func feed(_ buffer: AVAudioPCMBuffer, to session: SpeechSession) {
        if converter == nil { converter = audioConverter(from: buffer.format, to: session.format) }
        guard let converter, let audio = converted(buffer, using: converter, to: session.format) else { return }
        session.input?.yield(AnalyzerInput(buffer: audio))
    }
    private func flush() {
        guard active, let session, session.input != nil else { return }
        for buffer in pending { feed(buffer, to: session) }
        pending.removeAll()
    }
    func start() { active = true; flush() }
    func finish(_ callback: @escaping (Outcome) -> Void) {
        completion = callback; releasedAt = Date()
        let gen = generation
        // The audio system delivers sound in chunks, so the chunk that was filling when Fn came up hasn't arrived
        // yet. Listen for a chunk and a half more, or the end of the last word is cut off.
        let tail = engine == nil ? 0 : min(0.2, chunk * 1.5 + 0.02)
        DispatchQueue.main.asyncAfter(deadline: .now() + tail) { [weak self] in
            guard let self, self.generation == gen, !self.finishing else { return }
            self.close(gen)
        }
    }
    private func close(_ gen: Int) {
        finishing = true; stopMic()
        if let session, session.input != nil { flush(); finishSession(session, gen: gen) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.generation == gen, self.finishing else { return }
            Log.event("finalization timeout; using latest result")
            self.deliver(gen: gen)
        }
    }
    private func finishSession(_ session: SpeechSession, gen: Int) {
        guard !finalizing else { return }
        finalizing = true
        Task { @MainActor [self] in
            do { try await session.finish() } catch { Log.event("speech finalization failed") }
            // Result callbacks are dispatched before this main-queue barrier.
            DispatchQueue.main.async { [weak self] in self?.deliver(gen: gen) }
        }
    }
    private func deliver(gen: Int) {
        guard generation == gen, finishing else { return }
        let outcome = Outcome(text: transcript.text, seconds: seconds, silent: peak < 0.0001), callback = completion
        let ready = readyAfter.map { "\(Int($0 * 1000)) ms" } ?? "never"
        let waited = Int(Date().timeIntervalSince(releasedAt ?? Date()) * 1000)
        let level = peak > 0 ? "\(Int((20 * log10(peak)).rounded())) dB" : "silence"
        Log.event("transcribed: \(String(format: "%.1f", seconds)) s of audio, peak \(level), recognizer ready in \(ready), text \(waited) ms after release, \(outcome.text.isEmpty ? "no words" : "words")")
        completion = nil
        cancel()
        keepWarm()
        callback?(outcome)
    }
    func cancel() {
        generation += 1; stopMic(); pending.removeAll(); transcript = Transcript()
        active = false; finishing = false; finalizing = false; completion = nil; converter = nil
        if let session { Task { await session.cancel() } }
        session = nil
    }
    private func stopMic() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine?.stop(); engine?.inputNode.removeTap(onBus: 0); engine = nil
    }
    private func fail(_ failure: Failure, detail: Error? = nil) {
        // Only the error's domain and number: Apple's descriptions are not ours to vouch for.
        let code = detail.map { " (\(($0 as NSError).domain) \(($0 as NSError).code))" } ?? ""
        Log.event("dictation failed: \(failure.rawValue)\(code)"); cancel(); onError(failure)
    }
    private func keepWarm() {
        // A finished analyzer cannot restart. Prepare its replacement, retaining it for 90 s.
        let list = words(), punctuated = punctuation()
        warming = Task { try await SpeechSession.make(words: list, punctuation: punctuated) }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let task = self.warming; self.warming = nil
            Task { if let ready = try? await task?.value { await ready.cancel() } }
            Log.event("released warm recognizer")
        }
        expiry = item; DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: item)
    }
}

func transcribeFile(_ path: String, punctuation: Bool = true) async throws -> String {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    // Use the user's word list when it exists, so the test exercises the same hints as live dictation.
    let list = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Holler/words.txt")
    let words = ((try? String(contentsOf: list, encoding: .utf8)) ?? "").components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
    let session = try await SpeechSession.make(words: words, punctuation: punctuation)
    let lock = NSLock()
    var transcript = Transcript()
    try await session.begin { text, final in
        lock.lock(); transcript.receive(text, isFinal: final); lock.unlock()
    }
    guard let converter = audioConverter(from: file.processingFormat, to: session.format) else {
        throw HollerError(message: "Cannot convert input audio")
    }
    // AVAudioFile.read throws eofErr instead of returning an empty buffer, so stop at the known length.
    while file.framePosition < file.length {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else { break }
        try file.read(into: buffer)
        if buffer.frameLength == 0 { break }
        if let output = converted(buffer, using: converter, to: session.format) { session.input?.yield(AnalyzerInput(buffer: output)) }
    }
    try await session.finish()
    return transcript.text
}
