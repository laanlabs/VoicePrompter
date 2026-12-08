//
//  AudioCaptureService.swift
//  VoicePrompter
//
//  Created by jclaan on 12/21/25.
//

#if os(iOS)
import AVFoundation
import UIKit

private extension AudioInputSource {
    init(port: AVAudioSessionPortDescription) {
        let kind: Kind
        switch port.portType {
        case .builtInMic: kind = .builtIn
        case .headsetMic: kind = .headset
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE: kind = .bluetooth
        case .usbAudio: kind = .usb
        case .carAudio: kind = .car
        default: kind = .other
        }
        self.init(id: port.uid, name: port.portName, kind: kind)
    }
}

@MainActor
final class AudioCaptureService: NSObject, AudioCapturing {
    private var audioEngine: AVAudioEngine?
    private var inputNode: AVAudioInputNode?
    private var isCapturing = false
    private var isInterrupted = false
    private var hasInstalledTap = false
    private var sessionIsActive = false
    private var processor: TapProcessor?
    private let observers = NotificationObserverStore()

    var onAudioBuffer: (@Sendable (Data) -> Void)?
    var onMicLevel: (@Sendable (Float) -> Void)?
    var onInterruption: ((AudioInterruptionEvent) -> Void)?
    var onRouteChange: (() -> Void)?

    // Audio enhancement settings
    var micBoost: Float = 1.0 {  // Gain multiplier (1.0 to 4.0)
        didSet { processor?.gain = micBoost }
    }
    var voiceIsolation: Bool = false

    override init() {
        super.init()
        registerObservers()
    }

    /// Get all available audio input sources
    func getAvailableInputs() -> [AudioInputSource] {
        let session = AVAudioSession.sharedInstance()
        guard let inputs = session.availableInputs else { return [] }

        return inputs.map(AudioInputSource.init(port:))
    }

    /// Get the currently active input source
    func getCurrentInput() -> AudioInputSource? {
        let session = AVAudioSession.sharedInstance()
        guard let currentRoute = session.currentRoute.inputs.first else { return nil }

        return AudioInputSource(port: currentRoute)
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
            // A video recording may still be using the audio session; it
            // deactivates the session itself when it ends.
            if SharedAudioSession.voiceTrackDidStop() {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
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
        SharedAudioSession.voiceTrackDidStart()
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
              let targetFormat = TapProcessor.targetFormat else {
            throw AudioCaptureError.formatCreationFailed
        }

        // The tap runs on an audio thread. Capture values instead of calling
        // main-actor methods or reading mutable UI settings from that thread.
        let processor = TapProcessor(targetFormat: targetFormat, gain: micBoost,
                                     onAudio: onAudioBuffer, onLevel: onMicLevel)
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
            processor.process(buffer)
        }
        self.processor = processor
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
        processor = nil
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
        // Outside an interruption nothing else will retry, so report the failure
        // instead of leaving a stopped engine behind a "Listening" status.
        let wasInterrupted = isInterrupted
        if !resumeAfterInterruption(), !wasInterrupted {
            onInterruption?(.ended(resumed: false))
        }
    }
}
#endif
