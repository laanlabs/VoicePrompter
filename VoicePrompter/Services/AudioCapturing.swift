//
//  AudioCapturing.swift
//  VoicePrompter
//
//  Microphone capture pieces shared by the iOS and macOS services.
//

import AVFoundation
import Accelerate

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
nonisolated final class TapProcessor: @unchecked Sendable {
    static let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                            sampleRate: 16000, channels: 1, interleaved: false)

    private let targetFormat: AVAudioFormat
    private let onAudio: (@Sendable (Data) -> Void)?
    private let onLevel: (@Sendable (Float) -> Void)?
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private let gainLock = NSLock()
    private var currentGain: Float
    private var isInvalidated = false

    /// Mic boost. Settable from the main actor while the tap is running.
    var gain: Float {
        get { gainLock.lock(); defer { gainLock.unlock() }; return currentGain }
        set { gainLock.lock(); currentGain = newValue; gainLock.unlock() }
    }

    /// Drops everything from now on. An engine that is still winding down on
    /// another thread may deliver a few more buffers after capture has stopped.
    func invalidate() {
        gainLock.lock()
        isInvalidated = true
        gainLock.unlock()
    }

    private var isActive: Bool {
        gainLock.lock(); defer { gainLock.unlock() }
        return !isInvalidated
    }

    init(targetFormat: AVAudioFormat, gain: Float,
         onAudio: (@Sendable (Data) -> Void)?, onLevel: (@Sendable (Float) -> Void)?) {
        self.targetFormat = targetFormat
        self.currentGain = gain
        self.onAudio = onAudio
        self.onLevel = onLevel
    }

    func process(_ tapped: AVAudioPCMBuffer) {
        guard isActive else { return }
        // Audio interfaces can expose many input channels with the microphone on
        // just one of them; mixing them all down would bury it.
        let buffer = tapped.format.channelCount > 2 ? (Self.loudestChannel(of: tapped) ?? tapped) : tapped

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

    /// A mono copy of whichever channel carries the most signal in this buffer.
    static func loudestChannel(of buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let channels = buffer.floatChannelData,
              !buffer.format.isInterleaved,
              let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: buffer.format.sampleRate,
                                             channels: 1, interleaved: false),
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
              let destination = mono.floatChannelData?[0] else { return nil }

        var loudest = 0
        var loudestLevel: Float = -1
        for channel in 0..<Int(buffer.format.channelCount) {
            var level: Float = 0
            vDSP_rmsqv(channels[channel], 1, &level, vDSP_Length(frames))
            if level > loudestLevel {
                loudestLevel = level
                loudest = channel
            }
        }
        destination.update(from: channels[loudest], count: frames)
        mono.frameLength = buffer.frameLength
        return mono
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
        var gain = gain
        if gain > 1.0 {
            // Apply gain using vDSP for efficiency
            processedData = [Float](repeating: 0, count: frameLength)
            vDSP_vsmul(channelData, 1, &gain, &processedData, 1, vDSP_Length(frameLength))

            // Clip so boosted peaks stay in range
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
    private var tokens: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    func add(_ token: NSObjectProtocol, center: NotificationCenter = .default) {
        lock.lock()
        tokens.append((center, token))
        lock.unlock()
    }

    deinit {
        for entry in tokens {
            entry.center.removeObserver(entry.token)
        }
    }
}

struct AudioInputSource: Identifiable, Equatable {
    enum Kind {
        case builtIn, headset, bluetooth, usb, car, other
    }

    let id: String
    let name: String
    let kind: Kind

    var icon: String {
        switch kind {
        case .builtIn:
            #if os(macOS)
            return "laptopcomputer"
            #else
            return "iphone"
            #endif
        case .headset:
            return "headphones"
        case .bluetooth:
            return "airpodspro"
        case .usb:
            return "cable.connector"
        case .car:
            return "car"
        case .other:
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
    /// Gain multiplier (1.0 to 4.0). Takes effect immediately, also while capturing.
    var micBoost: Float { get set }
    /// Read when capture starts; changing it needs a stop and start.
    var voiceIsolation: Bool { get set }
    func requestPermission() async throws
    func start() throws
    func stop()
    func getAvailableInputs() -> [AudioInputSource]
    func getCurrentInput() -> AudioInputSource?
    func setInput(_ source: AudioInputSource) throws
}

nonisolated enum AudioCaptureError: LocalizedError, Equatable {
    case microphoneDenied
    case formatCreationFailed
    case inputNotFound

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            #if os(macOS)
            return String(localized: "Microphone access is off. Enable it for VoicePrompter in System Settings › Privacy & Security › Microphone, then try again.")
            #else
            return String(localized: "Microphone access is off. Enable it for VoicePrompter in Settings, then try again.")
            #endif
        case .formatCreationFailed:
            return String(localized: "The microphone is unavailable. Reconnect your microphone or headset, then try again.")
        case .inputNotFound:
            return String(localized: "No microphone is available. Connect a microphone or disconnect your headset, then try again.")
        }
    }
}
