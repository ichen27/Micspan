import AVFoundation
import XCTest
@testable import Relay

final class CaptureTests: XCTestCase {
    private func buffer(rate: Double, channels: AVAudioChannelCount = 1,
                        length: Int, offset: Int = 0) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)))
        pcm.frameLength = AVAudioFrameCount(length)
        for channel in 0..<Int(channels) {
            let samples = try XCTUnwrap(pcm.floatChannelData?[channel])
            for i in 0..<length {
                samples[i] = 0.5 * Float(sin(2 * Double.pi * 440 * Double(offset + i) / rate))
            }
        }
        return pcm
    }

    func testIrregularCallbacksProduceContinuousTenMillisecondFrames() throws {
        for rate in [8_000.0, 16_000, 24_000, 44_100, 48_000, 96_000] {
            let channels: AVAudioChannelCount = rate >= 44_100 ? 2 : 1
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
            let converter = try SpeechFrames(format: format)
            var offset = 0
            var audio = [Int16]()
            while offset < Int(rate) {
                let length = min(offset.isMultiple(of: 2) ? 137 : 511, Int(rate) - offset)
                let chunk = try buffer(rate: rate, channels: channels, length: length, offset: offset)
                try converter.append(chunk) { frame in
                    XCTAssertEqual(frame.count, 240)
                    audio.append(contentsOf: frame)
                }
                offset += length
            }
            // Allow less than one frame of sample-rate converter delay.
            XCTAssertTrue((23_760...24_000).contains(audio.count), "Rate \(rate), samples \(audio.count)")
            // Ignore the resampling filter's initial transient. Measure the
            // amplitude of the input frequency across every callback boundary.
            var sine = 0.0, cosine = 0.0
            let steady = audio.dropFirst(240)
            for (i, sample) in steady.enumerated() {
                let phase = 2 * Double.pi * 440 * Double(i) / 24_000
                sine += Double(sample) * sin(phase)
                cosine += Double(sample) * cos(phase)
            }
            let amplitude = 2 * hypot(sine, cosine) / Double(steady.count)
            XCTAssertEqual(amplitude, 16_384, accuracy: 250, "Rate \(rate)")
            XCTAssertTrue((15_000...18_000).contains(Int(audio.max() ?? 0)))
        }
    }

    func testSinkDeliversCopiedStereoInputAsMono() throws {
        let input = try buffer(rate: 48_000, channels: 2, length: 1_600)
        let delivered = expectation(description: "Three full frames arrived")
        let pipe = try CapturePipe(format: input.format, onFrame: { frame in
            XCTAssertEqual(frame.count, 240)
            XCTAssertGreaterThan(frame.max() ?? 0, 15_000)
            delivered.fulfill()
        }, onFailure: { XCTFail($0) })
        delivered.expectedFulfillmentCount = 3
        defer { pipe.stop() }
        pipe.receive(input.frameLength, input.audioBufferList)
        wait(for: [delivered], timeout: 2)
    }

    func testNewSessionDoesNotCarryPartialSpeechAcrossMute() throws {
        let fragment = try buffer(rate: 24_000, length: 239)
        let old = try SpeechFrames(format: fragment.format)
        try old.append(fragment) { _ in XCTFail("Sent a partial frame") }
        let fresh = try SpeechFrames(format: fragment.format)
        let silence = try buffer(rate: 24_000, length: 240)
        let plane = try XCTUnwrap(silence.floatChannelData?[0])
        plane.update(repeating: 0, count: 240)
        var result = [Int16]()
        try fresh.append(silence) { result.append(contentsOf: $0) }
        XCTAssertEqual(result.count, 240)
        XCTAssertTrue(result.allSatisfy { abs(Int($0)) <= 1 })
    }

    func testSinkRejectsStaleChannelLayout() throws {
        let stereo = try buffer(rate: 48_000, channels: 2, length: 1_024)
        let mono = try buffer(rate: 48_000, channels: 1, length: 1_024)
        let stopped = expectation(description: "Input change reported")
        let pipe = try CapturePipe(format: stereo.format, onFrame: { _ in
            XCTFail("Delivered audio from an unexpected input")
        }, onFailure: { _ in stopped.fulfill() })
        defer { pipe.stop() }
        pipe.receive(mono.frameLength, mono.audioBufferList)
        wait(for: [stopped], timeout: 2)
    }

    func testUnexpectedFormatOrOversizeBufferFailsClosed() throws {
        let input = try buffer(rate: 48_000, length: 128)
        let converter = try SpeechFrames(format: input.format)
        let changed = try buffer(rate: 44_100, length: 128)
        let oversized = try buffer(rate: 48_000, length: Int(SpeechFrames.maxInput) + 1)
        for invalid in [changed, oversized] {
            XCTAssertThrowsError(try converter.append(invalid) { _ in XCTFail("Unexpected output") })
        }
    }
}
