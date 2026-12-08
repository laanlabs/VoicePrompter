//
//  TeleprompterRecording.swift
//  VoicePrompter
//
//  The teleprompter's recording controls and the live camera picture, which
//  can sit behind the script or in a small window in the corner.
//

import SwiftUI
import AVFoundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

#if os(macOS)
/// The live camera picture. The view is created once per presentation and
/// kept; it never talks to the capture session after that, so the main thread
/// cannot be held up by a camera that is busy starting or stopping.
struct CameraPreviewView: NSViewRepresentable {
    let session: AVCaptureSession
    /// The camera in use, or nil while the camera is off.
    let cameraID: String?

    func makeNSView(context: Context) -> PreviewView {
        PreviewView(session: session)
    }

    func updateNSView(_ nsView: PreviewView, context: Context) {}

    final class PreviewView: NSView {
        private let previewLayer: AVCaptureVideoPreviewLayer

        init(session: AVCaptureSession) {
            previewLayer = AVCaptureVideoPreviewLayer(session: session)
            previewLayer.videoGravity = .resizeAspectFill
            super.init(frame: .zero)
            // A layer-hosting view: the layer is set before `wantsLayer`.
            layer = previewLayer
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not used")
        }

        // Clicks and scrolling belong to the SwiftUI views around it.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#else
/// The live camera picture, kept upright as the device turns.
struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    /// The camera in use, or nil while the camera is off.
    let cameraID: String?

    func makeUIView(context: Context) -> PreviewView {
        PreviewView(session: session)
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.follow(cameraID: cameraID)
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

        private var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        private var rotation: AVCaptureDevice.RotationCoordinator?
        private var observation: NSKeyValueObservation?
        private var followedCameraID: String?

        init(session: AVCaptureSession) {
            super.init(frame: .zero)
            previewLayer.session = session
            previewLayer.videoGravity = .resizeAspectFill
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not used")
        }

        /// Tracks the device's orientation for the camera now in use.
        func follow(cameraID: String?) {
            guard cameraID != followedCameraID else { return }
            followedCameraID = cameraID
            observation = nil
            rotation = nil
            guard let cameraID, let device = AVCaptureDevice(uniqueID: cameraID) else { return }
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
            rotation = coordinator
            observation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview,
                                              options: [.initial, .new]) { [weak self] coordinator, _ in
                let angle = coordinator.videoRotationAngleForHorizonLevelPreview
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.apply(angle) }
                }
            }
        }

        private func apply(_ angle: CGFloat) {
            guard let connection = previewLayer.connection,
                  connection.isVideoRotationAngleSupported(angle) else { return }
            connection.videoRotationAngle = angle
        }
    }
}
#endif

/// Where the small camera window may sit. Its place is kept as a share of the
/// room it has to move in, so it stays on screen when the phone turns or the
/// Mac window is resized.
struct CameraWindowPlacement: Equatable {
    let windowSize: CGSize
    let containerSize: CGSize

    /// Keeps the window clear of the buttons along the top and bottom edges.
    static let topInset: CGFloat = 76
    static let bottomInset: CGFloat = 86
    static let sideInset: CGFloat = 20

    private var minX: CGFloat { Self.sideInset }
    private var maxX: CGFloat { max(minX, containerSize.width - windowSize.width - Self.sideInset) }
    private var minY: CGFloat { Self.topInset }
    private var maxY: CGFloat { max(minY, containerSize.height - windowSize.height - Self.bottomInset) }

    /// The window's top left corner for a stored position.
    func origin(for position: UnitPoint) -> CGPoint {
        CGPoint(x: minX + Self.unit(position.x) * (maxX - minX),
                y: minY + Self.unit(position.y) * (maxY - minY))
    }

    /// The nearest place to `origin` that keeps the whole window on screen.
    func clamped(_ origin: CGPoint) -> CGPoint {
        CGPoint(x: min(max(minX, origin.x), maxX), y: min(max(minY, origin.y), maxY))
    }

    /// The position to store for a top left corner. With no room to move
    /// along an axis, the window stays at the start of it.
    func position(for origin: CGPoint) -> UnitPoint {
        let placed = clamped(origin)
        return UnitPoint(x: maxX > minX ? (placed.x - minX) / (maxX - minX) : 0,
                         y: maxY > minY ? (placed.y - minY) / (maxY - minY) : 0)
    }

    private static func unit(_ value: CGFloat) -> CGFloat {
        value.isFinite ? min(max(0, value), 1) : 0
    }
}

/// The live picture in the teleprompter: across the whole screen behind the
/// script, or shrunk to a small window that can be dragged anywhere. It is one
/// view in both places, so switching between them only moves it.
struct CameraPictureView: View {
    let session: AVCaptureSession
    let cameraID: String?
    let isVisible: Bool
    let isMinimized: Bool
    let isRecording: Bool
    /// Laid over the full-screen picture to keep the script readable.
    let dimColor: Color
    let dimming: Double
    let miniSize: CGSize
    /// The space the small window can be moved around in.
    let containerSize: CGSize
    /// Where the small window was last left.
    let miniPosition: UnitPoint
    let onMove: (UnitPoint) -> Void
    let onExpand: () -> Void

    /// Follows the pointer during a drag. The position is stored once, when the drag ends.
    @State private var draggedOrigin: CGPoint?
    @State private var dragStartOrigin: CGPoint?

    private var placement: CameraWindowPlacement {
        CameraWindowPlacement(windowSize: miniSize, containerSize: containerSize)
    }

    private var miniOrigin: CGPoint {
        // Clamped again here in case the screen turned mid-drag.
        draggedOrigin.map(placement.clamped) ?? placement.origin(for: miniPosition)
    }

    /// Measured on the screen, not in the window's own space, which moves with it.
    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { value in
                let start = dragStartOrigin ?? miniOrigin
                dragStartOrigin = start
                draggedOrigin = placement.clamped(CGPoint(x: start.x + value.translation.width,
                                                          y: start.y + value.translation.height))
            }
            .onEnded { _ in
                if let draggedOrigin { onMove(placement.position(for: draggedOrigin)) }
                draggedOrigin = nil
                dragStartOrigin = nil
            }
    }

    var body: some View {
        CameraPreviewView(session: session, cameraID: cameraID)
            // Until the first frame arrives the picture is empty; the script
            // must not show through the small window.
            .background(Color.black)
            .overlay(dimColor.opacity(isMinimized ? 0 : dimming))
            .frame(width: isMinimized ? miniSize.width : nil, height: isMinimized ? miniSize.height : nil)
            .clipShape(RoundedRectangle(cornerRadius: isMinimized ? 10 : 0))
            .overlay {
                // Red while recording, so the small window also says the camera is rolling.
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isRecording ? Color.red : Color.white.opacity(0.6),
                                  lineWidth: isMinimized ? 2 : 0)
            }
            .overlay(alignment: .topTrailing) {
                if isMinimized {
                    Image(systemName: "pip.exit")
                        .font(.caption.bold())
                        .foregroundColor(.white)
                        .padding(5)
                        .background(Color.black.opacity(0.55))
                        .clipShape(Circle())
                        .padding(5)
                }
            }
            .shadow(color: .black.opacity(isMinimized ? 0.5 : 0), radius: 6, y: 2)
            .contentShape(Rectangle())
            .onTapGesture {
                if isMinimized { onExpand() }
            }
            .gesture(moveGesture)
            .allowsHitTesting(isMinimized && isVisible)
            .accessibilityElement()
            .accessibilityLabel("Camera Picture")
            .accessibilityHint(isMinimized ? "Shows the camera behind the text. Drag to move it." : "")
            .accessibilityAddTraits(isMinimized ? .isButton : [])
            .accessibilityHidden(!isVisible)
            .accessibilityIdentifier("teleprompter.cameraPicture")
            .help(isMinimized ? "Drag to Move. Click to Show the Camera Behind the Text." : "")
            .offset(x: isMinimized ? miniOrigin.x : 0, y: isMinimized ? miniOrigin.y : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .ignoresSafeArea(edges: isMinimized ? [] : .all)
            .opacity(isVisible ? 1 : 0)
            .animation(.easeInOut(duration: 0.2), value: isMinimized)
    }
}

/// Decides whether pressing Record should first check that the speech model is on the device.
enum RecordPreflight {
    /// Only for a take that is about to start in VoiceTrack mode, while the
    /// model is neither in use nor already being set up.
    static func shouldCheckModel(recorderStatus: CameraRecorder.Status,
                                 scrollMode: ScrollMode,
                                 voiceTrackState: VoiceTrackState) -> Bool {
        recorderStatus == .idle && scrollMode == .voiceTrack && voiceTrackState == .idle
    }
}

/// The classic record control: a red dot in a ring, a red square while recording.
struct RecordButton: View {
    let status: CameraRecorder.Status
    let action: () -> Void

    private var isBusy: Bool { status == .starting || status == .finishing }

    private var isRecording: Bool {
        if case .recording = status { return true }
        return false
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Color.black.opacity(0.55))
                Circle()
                    .strokeBorder(Color.white.opacity(0.9), lineWidth: 3)
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .colorScheme(.dark)
                } else {
                    RoundedRectangle(cornerRadius: isRecording ? 4 : 14)
                        .fill(Color.red)
                        .frame(width: isRecording ? 16 : 28, height: isRecording ? 16 : 28)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(status == .finishing)
        .keyboardShortcut("r", modifiers: .command)
        .accessibilityLabel(isRecording ? "Stop Recording" : "Record")
        .accessibilityIdentifier("teleprompter.record")
        .help(isRecording ? "Stop Recording (⌘R)" : "Record Video (⌘R)")
        .animation(.easeInOut(duration: 0.15), value: isRecording)
    }
}

/// "REC 0:12" beside the status pill while a recording is running.
struct RecordingBadge: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 0.5)) { context in
            let seconds = max(0, Int(context.date.timeIntervalSince(since)))
            HStack(spacing: 8) {
                Circle()
                    .fill(Color.red)
                    .frame(width: 12, height: 12)
                    // Blink once a second.
                    .opacity(Int(context.date.timeIntervalSince(since) * 2) % 2 == 0 ? 1 : 0.35)
                Text("REC \(RecordingBadge.format(seconds))")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundColor(.white.opacity(0.9))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.6))
            .cornerRadius(20)
        }
        .accessibilityIdentifier("teleprompter.recordingBadge")
    }

    static func format(_ seconds: Int) -> String {
        if seconds >= 3600 {
            return String(format: "%d:%02d:%02d", seconds / 3600, (seconds % 3600) / 60, seconds % 60)
        }
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// Says where a finished recording went, or what went wrong.
struct RecordingNotice: View {
    @ObservedObject var recorder: CameraRecorder

    var body: some View {
        VStack(spacing: 8) {
            if let error = recorder.errorMessage {
                pill {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.yellow)
                    Text(error)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    if let media = recorder.deniedMedia {
                        Button("Open Settings") {
                            Platform.openPrivacySettings(for: media)
                        }
                    }
                }
            }
            if recorder.savedToPhotos {
                pill {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("Saved to Photos")
                }
                .task {
                    try? await Task.sleep(for: .seconds(8))
                    if !Task.isCancelled, recorder.savedToPhotos {
                        recorder.clearNotices()
                    }
                }
            }
            if let url = recorder.lastRecording {
                #if os(macOS)
                pill {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("Saved “\(url.deletingPathExtension().lastPathComponent)” to Movies › \(RecordingFile.folderName)")
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
                // Long enough to read and click; it is not something to dismiss by hand mid-take.
                .task(id: url) {
                    try? await Task.sleep(for: .seconds(12))
                    if !Task.isCancelled, recorder.lastRecording == url {
                        recorder.clearNotices()
                    }
                }
                #else
                // Photos was not available. The file stays until this is
                // dismissed, so it is not dismissed automatically.
                pill {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.yellow)
                    Text("The recording could not be added to Photos. Share it to keep it.")
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    ShareLink(item: url) {
                        Text("Share")
                    }
                }
                #endif
            }
        }
        .frame(maxWidth: 560)
    }

    private func pill<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 10) {
            content()
            Button {
                recorder.clearNotices()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.bold())
                    .foregroundColor(.white.opacity(0.7))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .font(.callout)
        .foregroundColor(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.8))
        .cornerRadius(12)
        .colorScheme(.dark)
    }
}
