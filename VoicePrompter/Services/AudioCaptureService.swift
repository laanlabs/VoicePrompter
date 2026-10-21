//
//  AudioCaptureService.swift
//  VoicePrompter
//
//  Created by jclaan on 12/21/25.
//

import AVFoundation
import Accelerate
import UIKit

nonisolated private final class SingleBufferConverterInput: @unchecked Sendable {
    private let buffer: AVAudioPCMBuffer
    private let lock = NSLock()
    private var wasSupplied = false

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func next(status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        lock.lock()
        defer { lock.unlock() }

        guard !wasSupplied else {
            status.pointee = .noDataNow
            return nil
        }

        wasSupplied = true
        status.pointee = .haveData
        return buffer
    }
}

/// Converts tapped microphone buffers to 16 kHz mono Float32 on the audio thread.
/// It owns the sample-rate converter so filter state carries across buffers;
/// rebuilding the converter for every callback put a discontinuity at each
/// buffer boundary.
nonisolated private final class TapProcessor: @unchecked Sendable {
    private let targetFormat: AVAudioFormat
    private let gain: Float
    private let onAudio: (@Sendable (Data) -> Void)?
    private let onLevel: (@Sendable (Float) -> Void)?
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?

    init(targetFormat: AVAudioFormat, gain: Float,
         onAudio: (@Sendable (Data) -> Void)?, onLevel: (@Sendable (Float) -> Void)?) {
        self.targetFormat = targetFormat
        self.gain = gain
        self.onAudio = onAudio
        self.onLevel = onLevel
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        // If formats match, use buffer directly
        if buffer.format.isEqual(targetFormat) {
            emit(buffer)
            return
        }

        if converter == nil || converterInputFormat?.isEqual(buffer.format) != true {
            converter = AVAudioConverter(from: buffer.format, to: targetFormat)
            converterInputFormat = buffer.format
        }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16
        guard let converter,
              let convertedBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            return
        }

        var error: NSError?
        let inputProvider = SingleBufferConverterInput(buffer: buffer)
        converter.convert(to: convertedBuffer, error: &error) { _, outStatus in
            inputProvider.next(status: outStatus)
        }

        guard error == nil, convertedBuffer.frameLength > 0 else {
            return
        }

        emit(convertedBuffer)
    }

    private func emit(_ buffer: AVAudioPCMBuffer) {
        guard let floatChannelData = buffer.floatChannelData else {
            return
        }

        let channelData = floatChannelData[0]
        let frameLength = Int(buffer.frameLength)

        guard frameLength > 0 else { return }

        // Apply mic boost (gain) if greater than 1.0
        var processedData: [Float]
        if gain > 1.0 {
            // Apply gain using vDSP for efficiency
            var gain = gain
            processedData = [Float](repeating: 0, count: frameLength)
            vDSP_vsmul(channelData, 1, &gain, &processedData, 1, vDSP_Length(frameLength))

            // Soft clip to prevent harsh distortion
            for i in 0..<frameLength {
                processedData[i] = max(-1.0, min(1.0, processedData[i]))
            }
        } else {
            processedData = Array(UnsafeBufferPointer(start: channelData, count: frameLength))
        }

        // Calculate RMS level for mic meter (from processed audio)
        var rms: Float = 0
        processedData.withUnsafeBufferPointer { ptr in
            vDSP_rmsqv(ptr.baseAddress!, 1, &rms, vDSP_Length(frameLength))
        }
        let level = min(1.0, max(0.0, rms * 10.0)) // Scale for visibility

        onLevel?(level)

        // Convert to Data for Whisper
        let data = processedData.withUnsafeBytes { Data($0) }
        onAudio?(data)
    }
}

/// Removes block-based observers when the owning service goes away.
nonisolated final class NotificationObserverStore {
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []

    func add(_ token: NSObjectProtocol) {
        lock.lock()
        tokens.append(token)
        lock.unlock()
    }

    deinit {
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

struct AudioInputSource: Identifiable, Equatable {
    let id: String
    let name: String
    let portType: AVAudioSession.Port

    var icon: String {
        switch portType {
        case .builtInMic:
            return "iphone"
        case .headsetMic:
            return "headphones"
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE:
            return "airpodspro"
        case .usbAudio:
            return "cable.connector"
        case .carAudio:
            return "car"
        default:
            return "mic"
        }
    }

    static func == (lhs: AudioInputSource, rhs: AudioInputSource) -> Bool {
        lhs.id == rhs.id
    }
}

nonisolated enum AudioInterruptionEvent: Equatable, Sendable {
    /// Another app, a call, or Siri took the microphone.
    case began
    /// The interruption is over. `resumed` is false when capture could not restart.
    case ended(resumed: Bool)
}

@MainActor
protocol AudioCapturing: AnyObject {
    var onAudioBuffer: (@Sendable (Data) -> Void)? { get set }
    var onMicLevel: (@Sendable (Float) -> Void)? { get set }
    /// Called on the main actor when capture is interrupted or comes back.
    var onInterruption: ((AudioInterruptionEvent) -> Void)? { get set }
    /// Called on the main actor when the available or active inputs change.
    var onRouteChange: (() -> Void)? { get set }
    var micBoost: Float { get set }
    var voiceIsolation: Bool { get set }
    func requestPermission() async throws
    func start() throws
    func stop()
    func getAvailableInputs() -> [AudioInputSource]
    func getCurrentInput() -> AudioInputSource?
    func setInput(_ source: AudioInputSource) throws
}

@MainActor
final class AudioCaptureService: NSObject, AudioCapturing {
    private var audioEngine: AVAudioEngine?
    private var inputNode: AVAudioInputNode?
    private var isCapturing = false
    private var isInterrupted = false
    private var hasInstalledTap = false
    private var sessionIsActive = false
    private let observers = NotificationObserverStore()

    var onAudioBuffer: (@Sendable (Data) -> Void)?
    var onMicLevel: (@Sendable (Float) -> Void)?
    var onInterruption: ((AudioInterruptionEvent) -> Void)?
    var onRouteChange: (() -> Void)?

    // Audio enhancement settings
    var micBoost: Float = 1.0  // Gain multiplier (1.0 to 4.0)
    var voiceIsolation: Bool = false

    override init() {
        super.init()
        registerObservers()
    }

    /// Get all available audio input sources
    func getAvailableInputs() -> [AudioInputSource] {
        let session = AVAudioSession.sharedInstance()
        guard let inputs = session.availableInputs else { return [] }

        return inputs.map { port in
            AudioInputSource(
                id: port.uid,
                name: port.portName,
                portType: port.portType
            )
        }
    }

    /// Get the currently active input source
    func getCurrentInput() -> AudioInputSource? {
        let session = AVAudioSession.sharedInstance()
        guard let currentRoute = session.currentRoute.inputs.first else { return nil }

        return AudioInputSource(
            id: currentRoute.uid,
            name: currentRoute.portName,
            portType: currentRoute.portType
        )
    }

    /// Switch to a specific input source. While capturing, the resulting route
    /// change restarts the engine with the new input's format.
    func setInput(_ source: AudioInputSource) throws {
        let session = AVAudioSession.sharedInstance()
        guard let inputs = session.availableInputs,
              let port = inputs.first(where: { $0.uid == source.id }) else {
            throw AudioCaptureError.inputNotFound
        }

        try session.setPreferredInput(port)
    }

    func requestPermission() async throws {
        let granted = await AVAudioApplication.requestRecordPermission()
        try Task.checkCancellation()
        guard granted else { throw AudioCaptureError.microphoneDenied }
    }

    func start() throws {
        guard !isCapturing else { return }
        do {
            try configureSession()
            try buildAndStartEngine()
            isCapturing = true
            isInterrupted = false
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        tearDownEngine()
        isCapturing = false
        isInterrupted = false
        if sessionIsActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            sessionIsActive = false
        }
    }

    // MARK: - Engine lifecycle

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        let mode: AVAudioSession.Mode = voiceIsolation ? .voiceChat : .measurement
        try session.setCategory(.playAndRecord, mode: mode, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
        sessionIsActive = true
        guard session.isInputAvailable else { throw AudioCaptureError.inputNotFound }
    }

    /// The input format is read fresh each time: it changes when the route does
    /// (a Bluetooth headset runs at a different rate than the built-in mic), and a
    /// tap installed with a stale format stops the engine.
    private func buildAndStartEngine() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                  sampleRate: 16000, channels: 1, interleaved: false) else {
            throw AudioCaptureError.formatCreationFailed
        }

        // The tap runs on an audio thread. Capture values instead of calling
        // main-actor methods or reading mutable UI settings from that thread.
        let processor = TapProcessor(targetFormat: targetFormat, gain: micBoost,
                                     onAudio: onAudioBuffer, onLevel: onMicLevel)
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
            processor.process(buffer)
        }
        audioEngine = engine
        inputNode = input
        hasInstalledTap = true
        try engine.start()
    }

    private func tearDownEngine() {
        if hasInstalledTap { inputNode?.removeTap(onBus: 0) }
        hasInstalledTap = false
        audioEngine?.stop()
        audioEngine = nil
        inputNode = nil
    }

    private func restartEngine() throws {
        tearDownEngine()
        let session = AVAudioSession.sharedInstance()
        try session.setActive(true)
        sessionIsActive = true
        guard session.isInputAvailable else { throw AudioCaptureError.inputNotFound }
        try buildAndStartEngine()
    }

    /// Returns false when the engine could not be restarted.
    @discardableResult
    private func resumeAfterInterruption() -> Bool {
        guard isCapturing else { return false }
        do {
            try restartEngine()
            isInterrupted = false
            onInterruption?(.ended(resumed: true))
            return true
        } catch {
            print("❌ Audio capture could not resume: \(error)")
            return false
        }
    }

    // MARK: - System notifications

    /// Without these, a phone call, Siri, a headset being unplugged, or switching
    /// to another app left the engine stopped while the UI still said "Listening".
    private func registerObservers() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        observers.add(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                         object: session, queue: .main) { [weak self] note in
            guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
            MainActor.assumeIsolated { self?.handleInterruption(type) }
        })

        observers.add(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                         object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleRouteChange() }
        })

        observers.add(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                         object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMediaServicesReset() }
        })

        observers.add(center.addObserver(forName: .AVAudioEngineConfigurationChange,
                                         object: nil, queue: .main) { [weak self] note in
            let engine = note.object as? AVAudioEngine
            MainActor.assumeIsolated { self?.handleConfigurationChange(of: engine) }
        })

        observers.add(center.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                         object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleDidBecomeActive() }
        })
    }

    private func handleInterruption(_ type: AVAudioSession.InterruptionType) {
        guard isCapturing else { return }
        switch type {
        case .began:
            guard !isInterrupted else { return }
            isInterrupted = true
            audioEngine?.pause()
            onInterruption?(.began)
        case .ended:
            // The app is on screen, so try to resume whether or not the system
            // hinted .shouldResume; a failure is reported to the UI either way.
            guard isInterrupted else { return }
            if !resumeAfterInterruption() {
                isInterrupted = false
                onInterruption?(.ended(resumed: false))
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange() {
        defer { onRouteChange?() }
        guard isCapturing, !isInterrupted, let engine = audioEngine, !engine.isRunning else { return }
        do {
            try restartEngine()
        } catch {
            print("❌ Audio capture could not follow the route change: \(error)")
            onInterruption?(.ended(resumed: false))
        }
    }

    private func handleConfigurationChange(of engine: AVAudioEngine?) {
        guard isCapturing, !isInterrupted, let engine, engine === audioEngine else { return }
        do {
            try restartEngine()
        } catch {
            print("❌ Audio capture could not restart after a configuration change: \(error)")
            onInterruption?(.ended(resumed: false))
        }
        onRouteChange?()
    }

    private func handleMediaServicesReset() {
        guard isCapturing else { return }
        isInterrupted = false
        do {
            tearDownEngine()
            try configureSession()
            try buildAndStartEngine()
            onInterruption?(.ended(resumed: true))
        } catch {
            print("❌ Audio capture could not recover from a media services reset: \(error)")
            onInterruption?(.ended(resumed: false))
        }
    }

    /// Leaving the app stops recording; the session does not always send an
    /// interruption end when the app returns, so restart here when needed.
    private func handleDidBecomeActive() {
        guard isCapturing else { return }
        if let engine = audioEngine, engine.isRunning, !isInterrupted { return }
        // During an ongoing call the session cannot activate yet; stay in the
        // interrupted state and let the interruption-ended notification retry.
        resumeAfterInterruption()
    }
}

nonisolated enum AudioCaptureError: LocalizedError, Equatable {
    case microphoneDenied
    case formatCreationFailed
    case inputNotFound

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return "Microphone access is off. Enable it for VoicePrompter in Settings, then try again."
        case .formatCreationFailed:
            return "The microphone is unavailable. Reconnect your microphone or headset, then try again."
        case .inputNotFound:
            return "No microphone is available. Connect a microphone or disconnect your headset, then try again."
        }
    }
}
