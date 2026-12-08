import AVFoundation
import SwiftUI
import XCTest
@testable import VoicePrompter

/// Stands in for the camera so the recorder's behaviour can be tested without one.
@MainActor
private final class FakeCaptureBackend: CaptureBackend {
    var onEvent: ((CaptureEvent) -> Void)?
    var previewSession: AVCaptureSession? { nil }

    var videoAllowed = true
    var audioAllowed = true
    var runError: Error?
    /// When set, `run` waits until `releaseRun()`.
    var holdsRun = false

    private(set) var runCalls: [(cameraID: String?, microphoneID: String?, withAudio: Bool)] = []
    private(set) var recordingURLs: [URL] = []
    private(set) var stopRecordingCalls = 0
    private(set) var stopCalls = 0
    private var heldRuns: [CheckedContinuation<Void, Never>] = []

    func authorize(_ media: CaptureMedia) async -> Bool {
        media == .video ? videoAllowed : audioAllowed
    }

    func run(cameraID: String?, microphoneID: String?, withAudio: Bool) async throws -> String {
        runCalls.append((cameraID, microphoneID, withAudio))
        if holdsRun {
            await withCheckedContinuation { heldRuns.append($0) }
        }
        if let runError { throw runError }
        return cameraID ?? "default-camera"
    }

    func releaseRun() {
        holdsRun = false
        heldRuns.forEach { $0.resume() }
        heldRuns = []
    }

    func startRecording(to url: URL) { recordingURLs.append(url) }
    func stopRecording() { stopRecordingCalls += 1 }
    func stop() { stopCalls += 1 }
    func waitForRecordingToFinish(timeout: TimeInterval) {}

    func send(_ event: CaptureEvent) { onEvent?(event) }
}

@MainActor
final class CameraRecorderTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecordingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// No linger and no export unless a test asks for them, so each step can be checked as it happens.
    private func makeRecorder(_ backend: FakeCaptureBackend,
                              exporter: ((URL) async -> RecordingExport)? = nil,
                              finishTimeout: Duration = .seconds(15),
                              linger: Duration = .zero) -> CameraRecorder {
        let folder = folder!
        return CameraRecorder(backend: backend, directory: { folder }, exporter: exporter,
                              finishTimeout: finishTimeout, linger: linger)
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for \(what)", file: file, line: line)
    }

    func testRecordingWithoutThePreviewUsesTheCameraOnlyWhileRecording() async {
        let backend = FakeCaptureBackend()
        let recorder = makeRecorder(backend)

        recorder.startRecording(title: "Keynote", microphoneID: "mic-uid")
        XCTAssertEqual(recorder.status, .starting)
        await waitUntil("the recording to be requested") { backend.recordingURLs.count == 1 }

        XCTAssertEqual(backend.runCalls.count, 1)
        XCTAssertTrue(backend.runCalls[0].withAudio)
        XCTAssertEqual(backend.runCalls[0].microphoneID, "mic-uid")
        let url = backend.recordingURLs[0]
        XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, folder.standardizedFileURL)
        XCTAssertTrue(url.lastPathComponent.hasPrefix("Keynote "))
        XCTAssertEqual(url.pathExtension, "mov")

        backend.send(.recordingStarted)
        XCTAssertTrue(recorder.isRecording)

        recorder.stopRecording()
        XCTAssertEqual(recorder.status, .finishing)
        XCTAssertEqual(backend.stopRecordingCalls, 1)

        backend.send(.recordingFinished(url: url, saved: true, message: nil))
        XCTAssertEqual(recorder.status, .idle)
        XCTAssertEqual(recorder.lastRecording, url)
        XCTAssertNil(recorder.errorMessage)
        XCTAssertEqual(backend.stopCalls, 1, "the camera is released once the recording is saved")
        XCTAssertFalse(recorder.isSessionRunning)
    }

    func testPreviewRunsWithoutTheMicrophoneAndSurvivesARecording() async {
        let backend = FakeCaptureBackend()
        let recorder = makeRecorder(backend)

        recorder.setPreview(true, cameraID: "usb-camera")
        await waitUntil("the camera to start") { recorder.isSessionRunning }
        XCTAssertEqual(backend.runCalls.count, 1)
        XCTAssertFalse(backend.runCalls[0].withAudio, "showing the picture must not open the microphone")
        XCTAssertEqual(recorder.currentCameraID, "usb-camera")

        recorder.startRecording(title: "", microphoneID: nil)
        await waitUntil("the recording to be requested") { backend.recordingURLs.count == 1 }
        XCTAssertTrue(backend.runCalls[1].withAudio)
        XCTAssertTrue(backend.recordingURLs[0].lastPathComponent.hasPrefix("Recording "))
        backend.send(.recordingStarted)

        recorder.stopRecording()
        backend.send(.recordingFinished(url: backend.recordingURLs[0], saved: true, message: nil))
        await waitUntil("the microphone to be released") { backend.runCalls.count == 3 }
        XCTAssertFalse(backend.runCalls[2].withAudio)
        XCTAssertEqual(backend.stopCalls, 0, "the picture stays on behind the text")
        XCTAssertTrue(recorder.isSessionRunning)

        recorder.setPreview(false, cameraID: "usb-camera")
        XCTAssertEqual(backend.stopCalls, 1)
        XCTAssertFalse(recorder.isSessionRunning)
    }

    func testTurningThePreviewOffWhileRecordingKeepsRecording() async {
        let backend = FakeCaptureBackend()
        let recorder = makeRecorder(backend)
        recorder.setPreview(true, cameraID: nil)
        await waitUntil("the camera to start") { recorder.isSessionRunning }
        recorder.startRecording(title: "Take", microphoneID: nil)
        await waitUntil("the recording to be requested") { backend.recordingURLs.count == 1 }
        backend.send(.recordingStarted)

        recorder.setPreview(false, cameraID: nil)
        XCTAssertEqual(backend.stopCalls, 0)
        XCTAssertTrue(recorder.isRecording)

        recorder.stopRecording()
        backend.send(.recordingFinished(url: backend.recordingURLs[0], saved: true, message: nil))
        XCTAssertEqual(backend.stopCalls, 1)
    }

    func testRefusedCameraPermissionIsReported() async {
        let backend = FakeCaptureBackend()
        backend.videoAllowed = false
        let recorder = makeRecorder(backend)

        recorder.startRecording(title: "Take", microphoneID: nil)
        await waitUntil("the refusal to be reported") { recorder.status == .idle }

        XCTAssertEqual(recorder.deniedMedia, .video)
        XCTAssertNotNil(recorder.errorMessage)
        XCTAssertTrue(backend.runCalls.isEmpty)
        XCTAssertTrue(backend.recordingURLs.isEmpty)
    }

    func testRefusedMicrophonePermissionStopsTheRecordingButNotThePreview() async {
        let backend = FakeCaptureBackend()
        backend.audioAllowed = false
        let recorder = makeRecorder(backend)
        recorder.setPreview(true, cameraID: nil)
        await waitUntil("the camera to start") { recorder.isSessionRunning }

        recorder.startRecording(title: "Take", microphoneID: nil)
        await waitUntil("the refusal to be reported") { recorder.status == .idle }

        XCTAssertEqual(recorder.deniedMedia, .audio)
        XCTAssertTrue(backend.recordingURLs.isEmpty, "a silent recording would be a surprise")
        XCTAssertEqual(backend.stopCalls, 0)
        XCTAssertTrue(recorder.isSessionRunning)
    }

    func testCameraFailureIsReported() async {
        let backend = FakeCaptureBackend()
        backend.runError = CaptureFailure.noCamera
        let recorder = makeRecorder(backend)

        recorder.startRecording(title: "Take", microphoneID: nil)
        await waitUntil("the failure to be reported") { recorder.status == .idle }

        XCTAssertEqual(recorder.errorMessage, CaptureFailure.noCamera.errorDescription)
        XCTAssertNil(recorder.deniedMedia)
        XCTAssertTrue(backend.recordingURLs.isEmpty)
    }

    func testStoppingWhileTheCameraStartsCancelsTheRecording() async {
        let backend = FakeCaptureBackend()
        backend.holdsRun = true
        let recorder = makeRecorder(backend)

        recorder.startRecording(title: "Take", microphoneID: nil)
        await waitUntil("the camera to be asked for") { backend.runCalls.count == 1 }
        recorder.stopRecording()
        XCTAssertEqual(recorder.status, .idle)

        backend.releaseRun()
        await waitUntil("the camera to be released") { backend.stopCalls == 1 }
        XCTAssertTrue(backend.recordingURLs.isEmpty)
        XCTAssertFalse(recorder.isSessionRunning)
    }

    func testClosingThePresentationFinishesTheRecording() async {
        let backend = FakeCaptureBackend()
        let recorder = makeRecorder(backend)
        recorder.setPreview(true, cameraID: nil)
        recorder.startRecording(title: "Take", microphoneID: nil)
        await waitUntil("the recording to be requested") { backend.recordingURLs.count == 1 }
        backend.send(.recordingStarted)
        let runsBeforeClosing = backend.runCalls.count

        recorder.shutDown()
        XCTAssertEqual(backend.stopCalls, 1, "the backend finishes the file, then releases the camera")
        XCTAssertEqual(recorder.status, .finishing)
        XCTAssertFalse(recorder.isSessionRunning)

        backend.send(.recordingFinished(url: backend.recordingURLs[0], saved: true, message: nil))
        XCTAssertEqual(recorder.status, .idle)
        XCTAssertEqual(recorder.lastRecording, backend.recordingURLs[0])
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(backend.runCalls.count, runsBeforeClosing, "nothing restarts the camera after the window closed")
    }

    func testARecordingCutShortIsStillReportedAsSaved() async {
        let backend = FakeCaptureBackend()
        let recorder = makeRecorder(backend)
        recorder.startRecording(title: "Take", microphoneID: nil)
        await waitUntil("the recording to be requested") { backend.recordingURLs.count == 1 }
        backend.send(.recordingStarted)

        backend.send(.sessionFailed("The camera was disconnected."))
        XCTAssertEqual(recorder.status, .finishing)
        XCTAssertEqual(backend.stopRecordingCalls, 1)

        backend.send(.recordingFinished(url: backend.recordingURLs[0], saved: true, message: "The device was disconnected."))
        XCTAssertEqual(recorder.status, .idle)
        XCTAssertEqual(recorder.lastRecording, backend.recordingURLs[0])
        XCTAssertEqual(recorder.errorMessage, "The recording stopped early: The device was disconnected.")
        XCTAssertEqual(backend.stopCalls, 1, "a broken session is released")
    }

    func testAFailedRecordingIsNotReportedAsSaved() async {
        let backend = FakeCaptureBackend()
        let recorder = makeRecorder(backend)
        recorder.startRecording(title: "Take", microphoneID: nil)
        await waitUntil("the recording to be requested") { backend.recordingURLs.count == 1 }

        backend.send(.recordingFinished(url: backend.recordingURLs[0], saved: false, message: "The disk is full."))
        XCTAssertEqual(recorder.status, .idle)
        XCTAssertNil(recorder.lastRecording)
        XCTAssertEqual(recorder.errorMessage, "The recording failed: The disk is full.")
    }

    func testSwitchingThePictureOffAndOnQuicklyLeavesTheCameraAlone() async {
        let backend = FakeCaptureBackend()
        let recorder = makeRecorder(backend, linger: .milliseconds(150))
        recorder.setPreview(true, cameraID: nil)
        await waitUntil("the camera to start") { recorder.isSessionRunning }

        for _ in 0..<20 {
            recorder.setPreview(false, cameraID: nil)
            recorder.setPreview(true, cameraID: nil)
        }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(backend.runCalls.count, 1, "the camera is not restarted for each switch")
        XCTAssertEqual(backend.stopCalls, 0, "the camera is not stopped for each switch")
        XCTAssertTrue(recorder.isSessionRunning)

        recorder.setPreview(false, cameraID: nil)
        XCTAssertEqual(backend.stopCalls, 0, "the camera stays on for a moment in case it is wanted again")
        await waitUntil("the camera to be released") { backend.stopCalls == 1 }
        XCTAssertFalse(recorder.isSessionRunning)

        recorder.setPreview(true, cameraID: nil)
        await waitUntil("the camera to start again") { recorder.isSessionRunning }
        XCTAssertEqual(backend.runCalls.count, 2)
    }

    func testChoosingAnotherCameraRestartsThePicture() async {
        let backend = FakeCaptureBackend()
        let recorder = makeRecorder(backend)
        recorder.setPreview(true, cameraID: nil)
        await waitUntil("the camera to start") { recorder.isSessionRunning }

        recorder.setPreview(true, cameraID: "usb-camera")
        await waitUntil("the other camera to start") { recorder.currentCameraID == "usb-camera" }
        XCTAssertEqual(backend.runCalls.count, 2)
        XCTAssertEqual(backend.stopCalls, 0)
    }

    func testARecordingAddedToPhotosIsReportedThatWay() async {
        let backend = FakeCaptureBackend()
        let recorder = makeRecorder(backend, exporter: { _ in .photos })
        recorder.startRecording(title: "Take", microphoneID: nil)
        await waitUntil("the recording to be requested") { backend.recordingURLs.count == 1 }
        backend.send(.recordingStarted)
        recorder.stopRecording()
        backend.send(.recordingFinished(url: backend.recordingURLs[0], saved: true, message: nil))

        await waitUntil("the export to finish") { recorder.savedToPhotos }
        XCTAssertNil(recorder.lastRecording)

        recorder.clearNotices()
        XCTAssertFalse(recorder.savedToPhotos)
    }

    func testARecordingThatCouldNotGoToPhotosIsKeptForSharing() async {
        let backend = FakeCaptureBackend()
        let recorder = makeRecorder(backend, exporter: { .file($0) })
        recorder.startRecording(title: "Take", microphoneID: nil)
        await waitUntil("the recording to be requested") { backend.recordingURLs.count == 1 }
        backend.send(.recordingStarted)
        recorder.stopRecording()
        backend.send(.recordingFinished(url: backend.recordingURLs[0], saved: true, message: nil))

        await waitUntil("the export to finish") { recorder.lastRecording != nil }
        XCTAssertEqual(recorder.lastRecording, backend.recordingURLs[0])
        XCTAssertFalse(recorder.savedToPhotos)
    }

    func testTheRecordButtonDoesNotStayStuckIfSavingNeverReportsBack() async {
        let backend = FakeCaptureBackend()
        let recorder = makeRecorder(backend, finishTimeout: .milliseconds(40))
        recorder.startRecording(title: "Take", microphoneID: nil)
        await waitUntil("the recording to be requested") { backend.recordingURLs.count == 1 }
        backend.send(.recordingStarted)

        recorder.stopRecording()
        await waitUntil("the recorder to give up waiting") { recorder.status == .idle }
        XCTAssertNotNil(recorder.errorMessage)
    }
}

@MainActor
final class RecordingFileTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    private let date = Date(timeIntervalSince1970: 1_796_729_412)   // 2026-12-08 11:30:12 UTC

    func testNameCarriesTheTitleAndTime() {
        XCTAssertEqual(RecordingFile.baseName(title: "Launch Day", date: date, timeZone: utc),
                       "Launch Day 2026-12-08 at 11.30.12")
    }

    func testNameIsSafeForTheFileSystem() {
        XCTAssertEqual(RecordingFile.baseName(title: "Q4/Q1: plan\nv2", date: date, timeZone: utc),
                       "Q4-Q1- plan-v2 2026-12-08 at 11.30.12")
        XCTAssertEqual(RecordingFile.baseName(title: "  ", date: date, timeZone: utc),
                       "Recording 2026-12-08 at 11.30.12")
        XCTAssertEqual(RecordingFile.baseName(title: "..hidden", date: date, timeZone: utc),
                       "hidden 2026-12-08 at 11.30.12")
        let long = RecordingFile.baseName(title: String(repeating: "a", count: 300), date: date, timeZone: utc)
        XCTAssertEqual(long, String(repeating: "a", count: 60) + " 2026-12-08 at 11.30.12")
    }

    func testARecordingNeverReplacesAnExistingFile() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecordingFileTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let first = RecordingFile.uniqueURL(in: folder, title: "Take", date: date, timeZone: utc)
        XCTAssertEqual(first.lastPathComponent, "Take 2026-12-08 at 11.30.12.mov")
        try Data().write(to: first)
        let second = RecordingFile.uniqueURL(in: folder, title: "Take", date: date, timeZone: utc)
        XCTAssertEqual(second.lastPathComponent, "Take 2026-12-08 at 11.30.12 2.mov")
        try Data().write(to: second)
        let third = RecordingFile.uniqueURL(in: folder, title: "Take", date: date, timeZone: utc)
        XCTAssertEqual(third.lastPathComponent, "Take 2026-12-08 at 11.30.12 3.mov")
    }

    func testBadgeTimeFormat() {
        XCTAssertEqual(RecordingBadge.format(0), "0:00")
        XCTAssertEqual(RecordingBadge.format(75), "1:15")
        XCTAssertEqual(RecordingBadge.format(3_725), "1:02:05")
    }
}

@MainActor
final class CameraWindowPlacementTests: XCTestCase {
    private let phone = CameraWindowPlacement(windowSize: CGSize(width: 100, height: 178),
                                              containerSize: CGSize(width: 390, height: 760))

    func testTheWindowStartsAtTheBottomLeft() async {
        XCTAssertEqual(phone.origin(for: UnitPoint(x: 0, y: 1)), CGPoint(x: 20, y: 760 - 178 - 86))
    }

    func testADragIsKeptOnScreenAndClearOfTheControls() async {
        XCTAssertEqual(phone.clamped(CGPoint(x: -500, y: -500)), CGPoint(x: 20, y: 76))
        XCTAssertEqual(phone.clamped(CGPoint(x: 5_000, y: 5_000)), CGPoint(x: 390 - 100 - 20, y: 760 - 178 - 86))
        XCTAssertEqual(phone.clamped(CGPoint(x: 150, y: 300)), CGPoint(x: 150, y: 300))
    }

    func testAPositionSurvivesBeingStoredAndRestored() async {
        let dropped = CGPoint(x: 210, y: 240)
        let restored = phone.origin(for: phone.position(for: dropped))
        XCTAssertEqual(restored.x, dropped.x, accuracy: 0.001)
        XCTAssertEqual(restored.y, dropped.y, accuracy: 0.001)
    }

    func testTheWindowStaysOnScreenWhenThePhoneTurns() async {
        // Dragged to the bottom right in portrait, then turned to landscape.
        let stored = phone.position(for: CGPoint(x: 5_000, y: 5_000))
        let landscape = CameraWindowPlacement(windowSize: CGSize(width: 178, height: 100),
                                              containerSize: CGSize(width: 760, height: 370))
        XCTAssertEqual(landscape.origin(for: stored), CGPoint(x: 760 - 178 - 20, y: 370 - 100 - 86))
    }

    func testASpaceTooSmallToMoveInPinsTheWindow() async {
        let cramped = CameraWindowPlacement(windowSize: CGSize(width: 220, height: 124),
                                            containerSize: CGSize(width: 200, height: 150))
        XCTAssertEqual(cramped.origin(for: UnitPoint(x: 1, y: 1)), CGPoint(x: 20, y: 76))
        XCTAssertEqual(cramped.position(for: CGPoint(x: 90, y: 90)), UnitPoint(x: 0, y: 0))
        // A stored value that is not a usable number falls back to the start.
        XCTAssertEqual(phone.origin(for: UnitPoint(x: .nan, y: 7)), CGPoint(x: 20, y: 760 - 178 - 86))
    }
}

@MainActor
final class RecordPreflightTests: XCTestCase {
    func testOnlyANewTakeInVoiceTrackModeChecksTheModel() async {
        XCTAssertTrue(RecordPreflight.shouldCheckModel(recorderStatus: .idle, scrollMode: .voiceTrack,
                                                       voiceTrackState: .idle))
        // Stopping a take never asks.
        XCTAssertFalse(RecordPreflight.shouldCheckModel(recorderStatus: .recording(since: Date()),
                                                        scrollMode: .voiceTrack, voiceTrackState: .idle))
        // The other scroll modes do not use the speech model.
        XCTAssertFalse(RecordPreflight.shouldCheckModel(recorderStatus: .idle, scrollMode: .fixedSpeed,
                                                        voiceTrackState: .idle))
        XCTAssertFalse(RecordPreflight.shouldCheckModel(recorderStatus: .idle, scrollMode: .manual,
                                                        voiceTrackState: .idle))
        // Already listening or being set up: the model is there or on its way.
        XCTAssertFalse(RecordPreflight.shouldCheckModel(recorderStatus: .idle, scrollMode: .voiceTrack,
                                                        voiceTrackState: .listening))
        XCTAssertFalse(RecordPreflight.shouldCheckModel(recorderStatus: .idle, scrollMode: .voiceTrack,
                                                        voiceTrackState: .loadingModel))
    }
}
