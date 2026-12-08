//
//  CameraRecorder.swift
//  VoicePrompter
//
//  Records the camera and microphone to a movie file while a script is
//  presented, and supplies the live picture that can sit behind the text or
//  in a small window. The script itself is never part of the recording.
//

import AVFoundation
import Combine
#if os(macOS)
import AppKit
#else
import UIKit
import Photos
#endif

struct CameraDevice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
}

nonisolated enum CaptureMedia: Sendable, Equatable {
    case video
    case audio
}

nonisolated enum CaptureEvent: Sendable {
    case recordingStarted
    /// `saved` is true when the file is complete and playable, even if the
    /// recording was cut short (`message` then says why).
    case recordingFinished(url: URL, saved: Bool, message: String?)
    case sessionFailed(String)
}

nonisolated enum CaptureFailure: LocalizedError, Equatable {
    case noCamera
    case cameraUnavailable
    case noMicrophone
    case couldNotStart

    var errorDescription: String? {
        switch self {
        case .noCamera: String(localized: "No camera was found.")
        case .cameraUnavailable: String(localized: "The camera could not be used. Another app may be using it.")
        case .noMicrophone: String(localized: "No microphone was found to record sound.")
        case .couldNotStart: String(localized: "The camera could not be started.")
        }
    }
}

/// Where a finished recording ended up.
nonisolated enum RecordingExport: Sendable, Equatable {
    /// Still a file at this URL: the Movies folder on the Mac, or on iOS a
    /// file waiting to be shared because it could not be added to Photos.
    case file(URL)
    case photos
}

/// Names and places recordings. On the Mac they are kept in
/// `~/Movies/VoicePrompter/<script title> <date> at <time>.mov`; on iOS they
/// are written to a working folder and then moved into the Photos library.
nonisolated enum RecordingFile {
    static let folderName = "VoicePrompter"

    static func directory() throws -> URL {
        #if os(macOS)
        let movies = try FileManager.default.url(for: .moviesDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
        let folder = movies.appendingPathComponent(folderName, isDirectory: true)
        #else
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Recordings", isDirectory: true)
        #endif
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func baseName(title: String, date: Date, timeZone: TimeZone = .current) -> String {
        // Characters that are path separators or that Finder shows as one.
        let illegal = CharacterSet(charactersIn: "/:\\").union(.newlines).union(.controlCharacters)
        var name = title.components(separatedBy: illegal).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
        // A leading dot would make the file hidden.
        while name.hasPrefix(".") { name.removeFirst() }
        name = String(name.prefix(60)).trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = "Recording" }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "\(name) \(formatter.string(from: date))"
    }

    /// Never returns the URL of an existing file; a recording must not replace another.
    static func uniqueURL(in directory: URL, title: String, date: Date, timeZone: TimeZone = .current) -> URL {
        let base = baseName(title: title, date: date, timeZone: timeZone)
        var url = directory.appendingPathComponent(base).appendingPathExtension("mov")
        var copy = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(base) \(copy)").appendingPathExtension("mov")
            copy += 1
        }
        return url
    }

    #if os(iOS)
    /// Adds the movie to the Photos library and removes the working file. If
    /// Photos access is refused or the save fails, the file is kept so it can be shared.
    static func exportToPhotos(_ url: URL) async -> RecordingExport {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return .file(url) }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
            try? FileManager.default.removeItem(at: url)
            return .photos
        } catch {
            return .file(url)
        }
    }
    #endif
}

#if os(iOS)
/// VoiceTrack and video recording share the app's one audio session. Each
/// says when it is using it, so that one stopping does not cut off the other.
@MainActor
enum SharedAudioSession {
    private(set) static var voiceTrackActive = false
    private(set) static var recordingActive = false

    static func voiceTrackDidStart() {
        voiceTrackActive = true
    }

    /// Returns whether the session may be deactivated now.
    static func voiceTrackDidStop() -> Bool {
        voiceTrackActive = false
        return !recordingActive
    }

    static func beginRecording() throws {
        recordingActive = true
        // VoiceTrack has already set the session up the way it needs it.
        guard !voiceTrackActive else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .videoRecording,
                                options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
    }

    static func endRecording() {
        guard recordingActive else { return }
        recordingActive = false
        if !voiceTrackActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
#endif

/// The capture hardware, behind a protocol so the recorder's logic can be tested without a camera.
@MainActor
protocol CaptureBackend: AnyObject {
    var onEvent: ((CaptureEvent) -> Void)? { get set }
    /// The session to show in a preview layer, if there is one.
    var previewSession: AVCaptureSession? { get }

    func authorize(_ media: CaptureMedia) async -> Bool
    /// Starts the session, or reconfigures a running one. Returns the ID of the camera in use.
    func run(cameraID: String?, microphoneID: String?, withAudio: Bool) async throws -> String
    func startRecording(to url: URL)
    func stopRecording()
    /// Finishes any recording, then releases the camera and microphone.
    func stop()
    /// Blocks until a recording that is being finished has been written, or the timeout passes.
    func waitForRecordingToFinish(timeout: TimeInterval)
}

final class CameraRecorder: ObservableObject {
    enum Status: Equatable {
        case idle
        case starting
        case recording(since: Date)
        case finishing
    }

    @Published private(set) var status: Status = .idle
    /// True while the camera is live.
    @Published private(set) var isSessionRunning = false
    @Published private(set) var currentCameraID: String?
    /// The last recording, when it is a file the user can be shown.
    @Published private(set) var lastRecording: URL?
    /// The last recording went into the Photos library (iOS).
    @Published private(set) var savedToPhotos = false
    @Published private(set) var errorMessage: String?
    /// Set when the error is a refused permission, so the UI can point at Settings.
    @Published private(set) var deniedMedia: CaptureMedia?

    var previewSession: AVCaptureSession? { backend.previewSession }

    var isRecording: Bool {
        if case .recording = status { return true }
        return false
    }

    private let backend: CaptureBackend
    private let directory: () throws -> URL
    private let exporter: ((URL) async -> RecordingExport)?
    private let finishTimeout: Duration
    private let linger: Duration
    private var previewWanted = false
    private var preferredCameraID: String?
    private var microphoneID: String?
    /// What the running session was started with.
    private var runningCameraPreference: String?
    private var sessionHasAudio = false
    private var recordingRequested = false
    /// The session failed mid-recording and is to be released once the file is written.
    private var sessionBroken = false
    // Operations that wait on the hardware run one after another, so a quick
    // toggle cannot start the camera after it was asked to stop.
    private var work: Task<Void, Never>?
    private var finishWatchdog: Task<Void, Never>?
    private var lingerTask: Task<Void, Never>?
    private var observers = NotificationObserverStore()

    /// - Parameter linger: How long the camera stays on after the picture is
    ///   turned off. Starting and stopping a camera takes the hardware a while,
    ///   so switching the picture off and on again quickly should not do either.
    init(backend: CaptureBackend? = nil,
         directory: @escaping () throws -> URL = RecordingFile.directory,
         exporter: ((URL) async -> RecordingExport)? = CameraRecorder.defaultExporter,
         finishTimeout: Duration = .seconds(15),
         linger: Duration = .seconds(2)) {
        self.backend = backend ?? AVCaptureBackend()
        self.directory = directory
        self.exporter = exporter
        self.finishTimeout = finishTimeout
        self.linger = linger
        self.backend.onEvent = { [weak self] event in self?.handle(event) }
        // Quitting mid-recording would otherwise leave a movie without its index.
        let backend = self.backend
        #if os(macOS)
        let willTerminate = NSApplication.willTerminateNotification
        #else
        let willTerminate = UIApplication.willTerminateNotification
        #endif
        observers.add(NotificationCenter.default.addObserver(
            forName: willTerminate, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                backend.stop()
                backend.waitForRecordingToFinish(timeout: 3)
            }
        })
    }

    /// On iOS a finished recording goes to the Photos library; on the Mac it stays in Movies.
    static var defaultExporter: ((URL) async -> RecordingExport)? {
        #if os(iOS)
        { await RecordingFile.exportToPhotos($0) }
        #else
        nil
        #endif
    }

    // MARK: - Live picture

    /// Turns the live picture on or off. A recording in progress keeps the camera on either way.
    func setPreview(_ wanted: Bool, cameraID: String?) {
        let cameraChanged = preferredCameraID != cameraID
        guard wanted != previewWanted || cameraChanged else { return }
        previewWanted = wanted
        preferredCameraID = cameraID
        lingerTask?.cancel()
        lingerTask = nil
        if wanted {
            enqueue { [self] in
                // While recording the camera is already on, and switching cameras
                // would cut the recording short; a change applies when it ends.
                guard previewWanted, status == .idle else { return }
                // Still on from a moment ago: nothing for the hardware to do.
                if isSessionRunning, runningCameraPreference == preferredCameraID, !sessionHasAudio { return }
                await runSession(withAudio: false)
                // Turned off again while the camera was starting.
                settleSession()
            }
        } else {
            settleSession()
        }
    }

    // MARK: - Recording

    func startRecording(title: String, microphoneID: String?) {
        guard status == .idle else { return }
        status = .starting
        clearNotices()
        self.microphoneID = microphoneID
        lingerTask?.cancel()
        lingerTask = nil
        enqueue { [self] in
            guard status == .starting else { return }
            guard await runSession(withAudio: true) else {
                if status == .starting { status = .idle }
                settleSession()
                return
            }
            // Stopped or shut down while the camera was starting.
            guard status == .starting else {
                settleSession()
                return
            }
            do {
                let url = RecordingFile.uniqueURL(in: try directory(), title: title, date: Date())
                recordingRequested = true
                backend.startRecording(to: url)
            } catch {
                errorMessage = String(localized: "The recording could not be saved. \(error.localizedDescription)")
                status = .idle
                settleSession()
            }
        }
    }

    func stopRecording() {
        switch status {
        case .recording:
            finish()
        case .starting:
            if recordingRequested {
                finish()
            } else {
                status = .idle
            }
        case .idle, .finishing:
            break
        }
    }

    func toggleRecording(title: String, microphoneID: String?) {
        if status == .idle {
            startRecording(title: title, microphoneID: microphoneID)
        } else {
            stopRecording()
        }
    }

    /// The presentation is over: finish the file and release the camera.
    func shutDown() {
        previewWanted = false
        lingerTask?.cancel()
        lingerTask = nil
        if status == .starting, !recordingRequested {
            status = .idle
        } else if status != .idle {
            status = .finishing
            startFinishWatchdog()
        }
        // The backend finishes the file before it stops, and does so even if
        // this object has gone away with its window by then.
        backend.stop()
        isSessionRunning = false
        sessionHasAudio = false
    }

    func clearNotices() {
        errorMessage = nil
        deniedMedia = nil
        lastRecording = nil
        savedToPhotos = false
    }

    // MARK: - Internals

    private func finish() {
        status = .finishing
        backend.stopRecording()
        startFinishWatchdog()
    }

    /// The file is normally written within a moment of stopping. If the
    /// system never reports back, do not leave the record button stuck.
    private func startFinishWatchdog() {
        finishWatchdog?.cancel()
        finishWatchdog = Task { [weak self, finishTimeout] in
            try? await Task.sleep(for: finishTimeout)
            guard let self, !Task.isCancelled, self.status == .finishing else { return }
            self.recordingRequested = false
            self.status = .idle
            self.errorMessage = String(localized: "The recording did not finish saving.")
            self.settleSession()
        }
    }

    private func enqueue(_ operation: @escaping () async -> Void) {
        let previous = work
        work = Task {
            await previous?.value
            await operation()
        }
    }

    @discardableResult
    private func runSession(withAudio: Bool) async -> Bool {
        guard await backend.authorize(.video) else {
            deniedMedia = .video
            errorMessage = String(localized: "VoicePrompter does not have permission to use the camera.")
            return false
        }
        if withAudio {
            guard await backend.authorize(.audio) else {
                deniedMedia = .audio
                errorMessage = String(localized: "VoicePrompter does not have permission to use the microphone, so it cannot record sound.")
                return false
            }
        }
        let preference = preferredCameraID
        do {
            currentCameraID = try await backend.run(cameraID: preference,
                                                    microphoneID: microphoneID, withAudio: withAudio)
            isSessionRunning = true
            runningCameraPreference = preference
            sessionHasAudio = withAudio
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Releases the camera once nothing needs it, after a short wait in case
    /// the picture is turned straight back on.
    private func settleSession() {
        lingerTask?.cancel()
        lingerTask = nil
        guard !previewWanted, status == .idle, isSessionRunning else { return }
        guard linger > .zero else {
            releaseSession()
            return
        }
        lingerTask = Task { [weak self, linger] in
            try? await Task.sleep(for: linger)
            guard let self, !Task.isCancelled,
                  !self.previewWanted, self.status == .idle, self.isSessionRunning else { return }
            self.releaseSession()
        }
    }

    private func releaseSession() {
        backend.stop()
        isSessionRunning = false
        sessionHasAudio = false
    }

    private func recordingWasSaved(at url: URL) {
        guard let exporter else {
            lastRecording = url
            return
        }
        Task { [weak self] in
            let result = await exporter(url)
            guard let self else { return }
            switch result {
            case .photos:
                self.savedToPhotos = true
            case .file(let kept):
                self.lastRecording = kept
            }
        }
    }

    private func handle(_ event: CaptureEvent) {
        switch event {
        case .recordingStarted:
            if status == .starting {
                status = .recording(since: Date())
            }
        case .recordingFinished(let url, let saved, let message):
            finishWatchdog?.cancel()
            recordingRequested = false
            status = .idle
            if saved {
                recordingWasSaved(at: url)
            }
            if let message {
                errorMessage = saved ? String(localized: "The recording stopped early: \(message)")
                    : String(localized: "The recording failed: \(message)")
            }
            if sessionBroken {
                sessionBroken = false
                releaseSession()
            }
            settleSession()
            if previewWanted, isSessionRunning {
                // The picture stays on: let go of the microphone, and apply a
                // camera change that was asked for mid-recording.
                enqueue { [self] in
                    guard previewWanted, status == .idle else { return }
                    await runSession(withAudio: false)
                    settleSession()
                }
            }
        case .sessionFailed(let message):
            errorMessage = message
            switch status {
            case .starting where !recordingRequested:
                status = .idle
                releaseSession()
            case .starting, .recording:
                // Whatever was captured is still written out.
                isSessionRunning = false
                sessionBroken = true
                finish()
            case .finishing:
                isSessionRunning = false
                sessionBroken = true
            case .idle:
                releaseSession()
            }
        }
    }
}

// MARK: - AVFoundation

/// The real camera. Everything that can block runs on a private queue.
final class AVCaptureBackend: CaptureBackend {
    var onEvent: ((CaptureEvent) -> Void)?
    var previewSession: AVCaptureSession? { core.session }

    private let core = CaptureCore()
    private var observers = NotificationObserverStore()
    /// Counts recordings' use of the microphone, so a late "microphone
    /// released" from one cannot end the audio session of the next.
    private var audioGeneration = 0

    init() {
        core.onEvent = { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.onEvent?(event) }
            }
        }
        #if os(iOS)
        core.onAudioInputRemoved = { [weak self] generation in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.audioInputWasRemoved(generation: generation) }
            }
        }
        #endif
        let core = self.core
        observers.add(NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: core.session, queue: nil) { [weak self] note in
            let message = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription
                ?? String(localized: "The camera stopped unexpectedly.")
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.onEvent?(.sessionFailed(message)) }
            }
        })
        observers.add(NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] note in
            guard let device = note.object as? AVCaptureDevice, device.hasMediaType(.video) else { return }
            let id = device.uniqueID
            core.cameraWasDisconnected(id: id) {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.onEvent?(.sessionFailed(String(localized: "The camera was disconnected."))) }
                }
            }
        })
    }

    /// Cameras the user can choose from. Needs no permission.
    nonisolated static func availableCameras() -> [CameraDevice] {
        CaptureCore.discoverCameras().map { CameraDevice(id: $0.uniqueID, name: $0.localizedName) }
    }

    func authorize(_ media: CaptureMedia) async -> Bool {
        let type: AVMediaType = media == .video ? .video : .audio
        switch AVCaptureDevice.authorizationStatus(for: type) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: type)
        default:
            return false
        }
    }

    func run(cameraID: String?, microphoneID: String?, withAudio: Bool) async throws -> String {
        var generation = audioGeneration
        if withAudio {
            audioGeneration += 1
            generation = audioGeneration
            #if os(iOS)
            try SharedAudioSession.beginRecording()
            #endif
        }
        do {
            return try await withCheckedThrowingContinuation { continuation in
                core.run(cameraID: cameraID, microphoneID: microphoneID, withAudio: withAudio,
                         audioGeneration: generation) { result in
                    continuation.resume(with: result)
                }
            }
        } catch {
            #if os(iOS)
            if withAudio { audioInputWasRemoved(generation: generation) }
            #endif
            throw error
        }
    }

    #if os(iOS)
    private func audioInputWasRemoved(generation: Int) {
        guard generation == audioGeneration else { return }
        SharedAudioSession.endRecording()
    }
    #endif

    func startRecording(to url: URL) { core.startRecording(to: url) }
    func stopRecording() { core.stopRecording() }
    func stop() { core.stop() }
    func waitForRecordingToFinish(timeout: TimeInterval) { core.waitForRecordingToFinish(timeout: timeout) }
}

nonisolated private final class CaptureCore: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    var onEvent: (@Sendable (CaptureEvent) -> Void)?
    /// Called with the generation the microphone was attached for.
    var onAudioInputRemoved: (@Sendable (Int) -> Void)?

    private let output = AVCaptureMovieFileOutput()
    private let queue = DispatchQueue(label: "com.laan.labs.VoicePrompter.capture")
    // Only touched on `queue`.
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var audioGeneration = 0
    private var releaseGeneration = 0
    private var isRecording = false {
        didSet {
            recordingFlag.lock()
            recordingFlagValue = isRecording
            recordingFlag.unlock()
            // The teleprompter that owns this object can go away while a file
            // is still being written; stay alive until the file is finished.
            keepAlive = isRecording ? self : nil
        }
    }
    private var stopSessionWhenFinished = false
    private var keepAlive: CaptureCore?
    // A copy of `isRecording` that can be read without waiting for `queue`,
    // which may be busy stopping the camera.
    private let recordingFlag = NSLock()
    private var recordingFlagValue = false
    #if os(iOS)
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    #endif

    override init() {
        super.init()
        #if os(iOS)
        // The app's audio session is shared with VoiceTrack and set up by
        // SharedAudioSession; the capture session must not reconfigure it.
        session.automaticallyConfiguresApplicationAudioSession = false
        #endif
    }

    static func discoverCameras() -> [AVCaptureDevice] {
        #if os(macOS)
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external, .continuityCamera]
        #else
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        #endif
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
    }

    private static func camera(id: String?) -> AVCaptureDevice? {
        let cameras = discoverCameras()
        if let id, !id.isEmpty, let chosen = cameras.first(where: { $0.uniqueID == id }) {
            return chosen
        }
        #if os(iOS)
        // A teleprompter is read facing the screen.
        if let front = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) {
            return front
        }
        #endif
        return AVCaptureDevice.default(for: .video) ?? cameras.first
    }

    private static func microphone(id: String?) -> AVCaptureDevice? {
        #if os(macOS)
        // Core Audio device UIDs, which VoiceTrack uses, are also capture device IDs.
        if let id, !id.isEmpty, let chosen = AVCaptureDevice(uniqueID: id), chosen.hasMediaType(.audio) {
            return chosen
        }
        #endif
        // On iOS the microphone follows the app's audio session, which
        // VoiceTrack's microphone choice already steers.
        return AVCaptureDevice.default(for: .audio)
    }

    func run(cameraID: String?, microphoneID: String?, withAudio: Bool, audioGeneration: Int,
             completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        queue.async { [self] in
            stopSessionWhenFinished = false
            // A stop that has not happened yet is overtaken by this start.
            releaseGeneration += 1
            do {
                // Changing inputs would end a recording in progress.
                if !isRecording {
                    try configure(cameraID: cameraID, microphoneID: microphoneID,
                                  withAudio: withAudio, audioGeneration: audioGeneration)
                    mirrorPreview()
                }
                if !session.isRunning {
                    session.startRunning()
                }
                guard session.isRunning, let camera = videoInput?.device else {
                    throw CaptureFailure.couldNotStart
                }
                completion(.success(camera.uniqueID))
            } catch {
                completion(.failure(error))
            }
        }
    }

    private func configure(cameraID: String?, microphoneID: String?, withAudio: Bool, audioGeneration: Int) throws {
        guard let camera = Self.camera(id: cameraID) else { throw CaptureFailure.noCamera }
        let microphone = withAudio ? Self.microphone(id: microphoneID) : nil
        if withAudio, microphone == nil { throw CaptureFailure.noMicrophone }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if session.canSetSessionPreset(.high) {
            session.sessionPreset = .high
        }

        if videoInput?.device.uniqueID != camera.uniqueID {
            if let old = videoInput {
                session.removeInput(old)
                videoInput = nil
            }
            let input: AVCaptureDeviceInput
            do {
                input = try AVCaptureDeviceInput(device: camera)
            } catch {
                throw CaptureFailure.cameraUnavailable
            }
            guard session.canAddInput(input) else { throw CaptureFailure.cameraUnavailable }
            session.addInput(input)
            videoInput = input
            #if os(iOS)
            rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: nil)
            #endif
        }

        if !withAudio {
            // Only a recording needs the microphone.
            removeAudioInput()
        }

        if let microphone, audioInput?.device.uniqueID != microphone.uniqueID {
            removeAudioInput()
            guard let input = try? AVCaptureDeviceInput(device: microphone), session.canAddInput(input) else {
                throw CaptureFailure.noMicrophone
            }
            session.addInput(input)
            audioInput = input
        }
        if audioInput != nil {
            self.audioGeneration = audioGeneration
        }

        if !session.outputs.contains(output) {
            guard session.canAddOutput(output) else { throw CaptureFailure.couldNotStart }
            session.addOutput(output)
        }
    }

    private func removeAudioInput() {
        guard let old = audioInput else { return }
        session.removeInput(old)
        audioInput = nil
        onAudioInputRemoved?(audioGeneration)
    }

    /// The live picture reads like a mirror; the recording is not mirrored.
    /// Done here, on the session's queue, so the main thread never waits on a
    /// session that is busy starting or stopping. iOS mirrors the front camera itself.
    private func mirrorPreview() {
        #if os(macOS)
        for connection in session.connections where connection.videoPreviewLayer != nil
            && connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
        #endif
    }

    func startRecording(to url: URL) {
        queue.async { [self] in
            guard session.isRunning, !isRecording else {
                onEvent?(.recordingFinished(url: url, saved: false, message: String(localized: "The camera is not running.")))
                return
            }
            #if os(iOS)
            // Record the right way up however the device is held.
            if let connection = output.connection(with: .video), let rotationCoordinator {
                let angle = rotationCoordinator.videoRotationAngleForHorizonLevelCapture
                if connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                }
            }
            #endif
            isRecording = true
            output.startRecording(to: url, recordingDelegate: self)
        }
    }

    func stopRecording() {
        queue.async { [self] in
            if isRecording {
                output.stopRecording()
            }
        }
    }

    func stop() {
        queue.async { [self] in
            if isRecording {
                // Stopping the session first can truncate the file.
                stopSessionWhenFinished = true
                output.stopRecording()
            } else {
                scheduleRelease()
            }
        }
    }

    /// The camera is released a moment after it is asked to stop. By then the
    /// view that showed the picture has been taken down, so that the main
    /// thread is not detaching it from a session that is in the middle of stopping.
    private func scheduleRelease() {
        releaseGeneration += 1
        let generation = releaseGeneration
        queue.asyncAfter(deadline: .now() + 0.4) { [self] in
            guard generation == releaseGeneration, !isRecording else { return }
            releaseDevices()
        }
    }

    private func releaseDevices() {
        if session.isRunning {
            session.stopRunning()
        }
        // Without its inputs the session does not hold the microphone open.
        session.beginConfiguration()
        if let videoInput { session.removeInput(videoInput) }
        removeAudioInput()
        session.commitConfiguration()
        videoInput = nil
        #if os(iOS)
        rotationCoordinator = nil
        #endif
    }

    func cameraWasDisconnected(id: String, report: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            guard videoInput?.device.uniqueID == id else { return }
            if !isRecording {
                releaseDevices()
            }
            report()
        }
    }

    func waitForRecordingToFinish(timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            recordingFlag.lock()
            let recording = recordingFlagValue
            recordingFlag.unlock()
            if !recording { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    // MARK: AVCaptureFileOutputRecordingDelegate

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection]) {
        onEvent?(.recordingStarted)
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        var saved = true
        var message: String?
        if let error = error as NSError? {
            // A recording that hit a limit or lost its device is still a valid file.
            saved = (error.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool) ?? false
            message = error.localizedDescription
        }
        queue.async { [self] in
            isRecording = false
            if stopSessionWhenFinished {
                stopSessionWhenFinished = false
                scheduleRelease()
            }
        }
        onEvent?(.recordingFinished(url: outputFileURL, saved: saved, message: message))
    }
}
