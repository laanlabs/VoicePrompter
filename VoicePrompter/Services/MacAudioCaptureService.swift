//
//  MacAudioCaptureService.swift
//  VoicePrompter
//
//  Microphone capture on macOS. There is no AVAudioSession here: inputs are
//  Core Audio devices, and the engine is pointed at one through its audio unit.
//

#if os(macOS)
import AVFoundation
import AppKit
import CoreAudio

/// Read-only Core Audio device queries.
nonisolated enum AudioDevices {
    struct Device: Equatable {
        let id: AudioDeviceID
        let uid: String
        let name: String
        let transport: UInt32
    }

    static func inputDevices() -> [Device] {
        deviceIDs().compactMap { id in
            guard inputChannelCount(of: id) > 0,
                  let uid = string(kAudioDevicePropertyDeviceUID, of: id) else { return nil }
            let name = string(kAudioObjectPropertyName, of: id) ?? String(localized: "Microphone")
            let transport: UInt32 = value(kAudioDevicePropertyTransportType, of: id) ?? 0
            return Device(id: id, uid: uid, name: name, transport: transport)
        }
    }

    static func defaultInputDevice() -> Device? {
        guard let id: AudioDeviceID = value(kAudioHardwarePropertyDefaultInputDevice,
                                            of: AudioObjectID(kAudioObjectSystemObject)),
              id != kAudioObjectUnknown else { return nil }
        return inputDevices().first { $0.id == id }
    }

    static func device(uid: String) -> Device? {
        inputDevices().first { $0.uid == uid }
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func deviceIDs() -> [AudioDeviceID] {
        var propertyAddress = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &propertyAddress, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &propertyAddress, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size))
    }

    private static func inputChannelCount(of id: AudioDeviceID) -> Int {
        var propertyAddress = address(kAudioDevicePropertyStreamConfiguration,
                                      scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &propertyAddress, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<UInt32>.size) else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                                   alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &propertyAddress, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func value<T>(_ selector: AudioObjectPropertySelector, of id: AudioObjectID) -> T? {
        var propertyAddress = address(selector)
        var size = UInt32(MemoryLayout<T>.size)
        let pointer = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { pointer.deallocate() }
        guard AudioObjectGetPropertyData(id, &propertyAddress, 0, nil, &size, pointer) == noErr,
              size == UInt32(MemoryLayout<T>.size) else { return nil }
        return pointer.pointee
    }

    private static func string(_ selector: AudioObjectPropertySelector, of id: AudioObjectID) -> String? {
        var propertyAddress = address(selector)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var result: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &result) {
            AudioObjectGetPropertyData(id, &propertyAddress, 0, nil, &size, $0)
        }
        guard status == noErr, let result else { return nil }
        return result.takeRetainedValue() as String
    }
}

/// Core Audio listener blocks, removed when the owning service goes away.
nonisolated private final class HardwareListenerStore {
    private struct Entry {
        var address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }
    private var entries: [Entry] = []

    func listen(_ selector: AudioObjectPropertySelector, handler: @escaping @Sendable () -> Void) {
        var address = AudioObjectPropertyAddress(mSelector: selector,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                               &address, DispatchQueue.main, block) == noErr {
            entries.append(Entry(address: address, block: block))
        }
    }

    deinit {
        for var entry in entries {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                                   &entry.address, DispatchQueue.main, entry.block)
        }
    }
}

private extension AudioInputSource {
    init(device: AudioDevices.Device) {
        let kind: Kind
        switch device.transport {
        case kAudioDeviceTransportTypeBuiltIn: kind = .builtIn
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: kind = .bluetooth
        case kAudioDeviceTransportTypeUSB: kind = .usb
        default: kind = .other
        }
        self.init(id: device.uid, name: device.name, kind: kind)
    }
}

@MainActor
final class AudioCaptureService: NSObject, AudioCapturing {
    private var audioEngine: AVAudioEngine?
    private var processor: TapProcessor?
    private var isCapturing = false
    private var hasInstalledTap = false
    /// nil follows the system's default input.
    private var selectedDeviceUID: String?
    private let observers = NotificationObserverStore()
    private let hardwareListeners = HardwareListenerStore()

    var onAudioBuffer: (@Sendable (Data) -> Void)?
    var onMicLevel: (@Sendable (Float) -> Void)?
    var onInterruption: ((AudioInterruptionEvent) -> Void)?
    var onRouteChange: (() -> Void)?

    var micBoost: Float = 1.0 {
        didSet { processor?.gain = micBoost }
    }
    /// Not used on macOS; the setting is hidden there.
    var voiceIsolation: Bool = false

    override init() {
        super.init()
        registerObservers()
    }

    func getAvailableInputs() -> [AudioInputSource] {
        AudioDevices.inputDevices().map(AudioInputSource.init(device:))
    }

    func getCurrentInput() -> AudioInputSource? {
        if let uid = selectedDeviceUID, let device = AudioDevices.device(uid: uid) {
            return AudioInputSource(device: device)
        }
        return AudioDevices.defaultInputDevice().map(AudioInputSource.init(device:))
    }

    /// Switch to a specific input. While capturing, the engine is rebuilt on
    /// the new device, whose format may differ.
    func setInput(_ source: AudioInputSource) throws {
        guard AudioDevices.device(uid: source.id) != nil else { throw AudioCaptureError.inputNotFound }
        let previous = selectedDeviceUID
        selectedDeviceUID = source.id
        guard isCapturing else { return }
        do {
            try restartEngine()
        } catch {
            // Keep the session alive on the input that was working.
            selectedDeviceUID = previous
            recover(reason: "a failed input switch")
            throw error
        }
    }

    func requestPermission() async throws {
        let granted = await AVAudioApplication.requestRecordPermission()
        try Task.checkCancellation()
        guard granted else { throw AudioCaptureError.microphoneDenied }
    }

    func start() throws {
        guard !isCapturing else { return }
        do {
            try buildAndStartEngine()
            isCapturing = true
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        tearDownEngine()
        isCapturing = false
    }

    // MARK: - Engine lifecycle

    private func buildAndStartEngine() throws {
        guard !AudioDevices.inputDevices().isEmpty else { throw AudioCaptureError.inputNotFound }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        if let uid = selectedDeviceUID {
            if let device = AudioDevices.device(uid: uid), Self.route(input, to: device.id) {
                // Using the chosen device.
            } else {
                // It was unplugged, or refused; fall back to the system default.
                selectedDeviceUID = nil
            }
        }

        // Read after choosing the device: each one has its own rate and channel count.
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let targetFormat = TapProcessor.targetFormat else {
            throw AudioCaptureError.formatCreationFailed
        }

        // The tap runs on an audio thread. Capture values instead of calling
        // main-actor methods from that thread.
        let processor = TapProcessor(targetFormat: targetFormat, gain: micBoost,
                                     onAudio: onAudioBuffer, onLevel: onMicLevel)
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
            processor.process(buffer)
        }
        self.processor = processor
        audioEngine = engine
        hasInstalledTap = true
        try engine.start()
    }

    private static func route(_ input: AVAudioInputNode, to deviceID: AudioDeviceID) -> Bool {
        guard let unit = input.audioUnit else { return false }
        var deviceID = deviceID
        return AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                    kAudioUnitScope_Global, 0, &deviceID,
                                    UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr
    }

    /// Stopping an engine waits on the audio hardware, which can take seconds
    /// with a Bluetooth or iPhone microphone. Done here, off the main thread,
    /// so closing the teleprompter never freezes the app.
    private static let teardownQueue = DispatchQueue(label: "com.laan.labs.VoicePrompter.audio-teardown")

    private func tearDownEngine() {
        // No audio reaches the app after this line, even while the engine winds down.
        processor?.invalidate()
        processor = nil
        let hadTap = hasInstalledTap
        hasInstalledTap = false
        guard let engine = audioEngine else { return }
        audioEngine = nil
        nonisolated(unsafe) let stopping = engine
        Self.teardownQueue.async {
            if hadTap { stopping.inputNode.removeTap(onBus: 0) }
            stopping.stop()
        }
    }

    private func restartEngine() throws {
        tearDownEngine()
        try buildAndStartEngine()
    }

    /// Rebuild the engine after the hardware changed under it, and tell the
    /// engine's owner if that is not possible.
    private func recover(reason: String) {
        do {
            try restartEngine()
        } catch {
            print("❌ Audio capture could not restart after \(reason): \(error)")
            onInterruption?(.ended(resumed: false))
        }
    }

    // MARK: - System notifications

    private func registerObservers() {
        // Posted when the device behind the engine changes format or goes away,
        // including a change of the system default input. The engine has stopped.
        // Handled asynchronously: the engine posts this from its own queue and
        // waits for observers, so handling it synchronously on the main thread
        // can deadlock with a main-thread call into the same engine.
        observers.add(NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] note in
            guard let engine = note.object as? AVAudioEngine else { return }
            nonisolated(unsafe) let changed = engine
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handleConfigurationChange(of: changed) }
            }
        })

        let workspace = NSWorkspace.shared.notificationCenter
        observers.add(workspace.addObserver(forName: NSWorkspace.didWakeNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleWake() }
        }, center: workspace)

        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            hardwareListeners.listen(selector) { [weak self] in
                Task { @MainActor [weak self] in self?.handleDevicesChanged() }
            }
        }
    }

    private func handleConfigurationChange(of engine: AVAudioEngine?) {
        guard isCapturing, let engine, engine === audioEngine else { return }
        recover(reason: "a configuration change")
        onRouteChange?()
    }

    private func handleDevicesChanged() {
        defer { onRouteChange?() }
        guard isCapturing else { return }
        if let uid = selectedDeviceUID, AudioDevices.device(uid: uid) == nil {
            // The chosen microphone was unplugged; carry on with the default one.
            selectedDeviceUID = nil
            recover(reason: "the microphone was disconnected")
        } else if let engine = audioEngine, !engine.isRunning {
            recover(reason: "a device change")
        }
    }

    private func handleWake() {
        guard isCapturing, let engine = audioEngine, !engine.isRunning else { return }
        recover(reason: "waking from sleep")
    }
}
#endif
