import AVFoundation
import SwiftUI
import XCTest
@testable import VoicePrompter

/// Collects what the tap processor emits; the callbacks arrive on the caller's thread here.
private final class Sink: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Float] = []

    func append(_ data: Data) {
        let floats = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        lock.lock()
        storage.append(contentsOf: floats)
        lock.unlock()
    }

    var samples: [Float] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var peak: Float { samples.map(abs).max() ?? 0 }
}

final class TapProcessorTests: XCTestCase {
    /// `frames` of a 440 Hz tone at `amplitude` on one channel, silence on the rest.
    private func buffer(sampleRate: Double, channels: AVAudioChannelCount, toneChannel: Int,
                        amplitude: Float = 0.2, frames: AVAudioFrameCount = 4_800) throws -> AVAudioPCMBuffer {
        let layout = try XCTUnwrap(AVAudioChannelLayout(
            layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                   interleaved: false, channelLayout: layout)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let data = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0..<Int(frames) {
            data[toneChannel][frame] = amplitude * sin(2 * .pi * 440 * Float(frame) / Float(sampleRate))
        }
        return buffer
    }

    private func makeProcessor(gain: Float = 1, sink: Sink) throws -> TapProcessor {
        TapProcessor(targetFormat: try XCTUnwrap(TapProcessor.targetFormat), gain: gain,
                     onAudio: { sink.append($0) }, onLevel: nil)
    }

    func testResamplesToSixteenKilohertzMono() throws {
        let sink = Sink()
        let processor = try makeProcessor(sink: sink)

        // Ten 100 ms buffers at 48 kHz are one second of audio.
        for _ in 0..<10 {
            processor.process(try buffer(sampleRate: 48_000, channels: 1, toneChannel: 0))
        }

        XCTAssertEqual(Double(sink.samples.count), 16_000, accuracy: 400)
        XCTAssertEqual(sink.peak, 0.2, accuracy: 0.05)
    }

    func testMicrophoneOnOneChannelOfAnInterfaceIsNotMixedAway() throws {
        let sink = Sink()
        let processor = try makeProcessor(sink: sink)

        for _ in 0..<10 {
            processor.process(try buffer(sampleRate: 48_000, channels: 8, toneChannel: 5))
        }

        XCTAssertEqual(Double(sink.samples.count), 16_000, accuracy: 400)
        XCTAssertEqual(sink.peak, 0.2, accuracy: 0.05, "the one live channel should come through at full level")
    }

    func testGainCanChangeWhileRunning() throws {
        let sink = Sink()
        let processor = try makeProcessor(sink: sink)
        let format = try XCTUnwrap(TapProcessor.targetFormat)
        let quiet = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600))
        quiet.frameLength = 1_600
        let data = try XCTUnwrap(quiet.floatChannelData)
        for frame in 0..<1_600 { data[0][frame] = 0.1 }

        processor.process(quiet)
        XCTAssertEqual(sink.peak, 0.1, accuracy: 0.001)

        processor.gain = 3
        processor.process(quiet)
        XCTAssertEqual(sink.peak, 0.3, accuracy: 0.001)

        processor.gain = 40
        processor.process(quiet)
        XCTAssertEqual(sink.peak, 1.0, accuracy: 0.001, "boosted audio is clipped to full scale")
    }
}

@MainActor
final class CodableColorTests: XCTestCase {
    func testColorsRoundTripThroughStorage() throws {
        let stored = CodableColor(Color(red: 0.25, green: 0.5, blue: 0.75))
        let decoded = try XCTUnwrap(CodableColor.decode(try JSONEncoder().encode(stored)))

        XCTAssertEqual(decoded.red, 0.25, accuracy: 0.01)
        XCTAssertEqual(decoded.green, 0.5, accuracy: 0.01)
        XCTAssertEqual(decoded.blue, 0.75, accuracy: 0.01)
        XCTAssertEqual(decoded.alpha, 1, accuracy: 0.01)
    }

    func testNamedColorsResolveToTheirComponents() {
        let white = CodableColor(Color.white)
        XCTAssertEqual(white.red + white.green + white.blue, 3, accuracy: 0.01)
        let black = CodableColor(Color.black)
        XCTAssertEqual(black.red + black.green + black.blue, 0, accuracy: 0.01)
    }

    /// The overlay controls use black on light backgrounds and white on dark ones.
    func testLightBackgroundsAreDetected() {
        XCTAssertTrue(CodableColor.white.isLight)
        XCTAssertTrue(CodableColor(Color.yellow).isLight)
        XCTAssertFalse(CodableColor.black.isLight)
        XCTAssertFalse(CodableColor(Color(red: 0.1, green: 0.1, blue: 0.4)).isLight)
        XCTAssertFalse(CodableColor(Color.blue).isLight)
    }
}

#if os(macOS)
final class AudioDevicesTests: XCTestCase {
    /// Reads the real hardware list, so it only checks what holds on any Mac.
    func testInputDevicesHaveUniqueIdentifiersAndNames() {
        let devices = AudioDevices.inputDevices()
        XCTAssertEqual(Set(devices.map(\.uid)).count, devices.count)
        XCTAssertTrue(devices.allSatisfy { !$0.uid.isEmpty && !$0.name.isEmpty })
        if let current = AudioDevices.defaultInputDevice() {
            XCTAssertTrue(devices.contains(current))
            XCTAssertEqual(AudioDevices.device(uid: current.uid), current)
        }
        XCTAssertNil(AudioDevices.device(uid: "no-such-device"))
    }
}
#endif
