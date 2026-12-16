import AVFoundation
import CoreAudio
import Foundation
import os

private enum CaptureError: LocalizedError {
    case permission, format, conversion

    var errorDescription: String? {
        switch self {
        case .permission: return "Allow microphone access in Privacy & Security, then try again."
        case .format: return "Select an available microphone in Sound settings, then try again."
        case .conversion: return "The microphone format changed or could not be converted. Start again."
        }
    }
}

/// One session owns its engine, converter and buffers. A route change ends the
/// session so switching input devices never silently picks up a different mic.
final class Microphone {
    private var engine: AVAudioEngine?
    private var pipe: CapturePipe?
    private var routeObservation: NSObjectProtocol?
    private var inputListener: AudioObjectPropertyListenerBlock?
    private var inputProperty = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private let system = AudioObjectID(kAudioObjectSystemObject)

    func start(onFrame: @escaping ([Int16]) -> Void, onFailure: @escaping (String) -> Void) throws {
        precondition(Thread.isMainThread)
        stop()
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw CaptureError.permission
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hardware = input.inputFormat(forBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard hardware.channelCount > 0, hardware.sampleRate > 0,
              hardware.sampleRate == format.sampleRate else { throw CaptureError.format }

        let fail: (String) -> Void = { [weak self, weak engine] message in
            DispatchQueue.main.async {
                guard let self, let engine, self.engine === engine else { return }
                self.stop()
                onFailure(message)
            }
        }
        let pipe = try CapturePipe(format: format, onFrame: onFrame, onFailure: fail)
        let sink = AVAudioSinkNode { _, count, data in
            pipe.receive(count, data)
            return noErr
        }
        engine.attach(sink)
        engine.connect(input, to: sink, format: format)
        self.engine = engine
        self.pipe = pipe
        routeObservation = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in
            fail("Audio devices changed. Check the selected microphone and start again.")
        }
        // A new default device can have the same format as the previous
        // one. Watch the device itself in addition to engine reconfiguration.
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            fail("The default microphone changed. Check the new input and start again.")
        }
        guard AudioObjectAddPropertyListenerBlock(system, &inputProperty, .main, listener) == noErr else {
            stop()
            throw CaptureError.format
        }
        inputListener = listener
        do {
            try engine.start()
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let routeObservation { NotificationCenter.default.removeObserver(routeObservation) }
        routeObservation = nil
        if let inputListener {
            AudioObjectRemovePropertyListenerBlock(system, &inputProperty, .main, inputListener)
            self.inputListener = nil
        }
        engine?.stop()
        pipe?.stop()
        engine = nil
        pipe = nil
    }

    deinit { stop() }
}

/// Feed a continuous converter with hardware-sized buffers. Keep the partial
/// frame across input callbacks. A new session always starts with empty audio.
final class SpeechFrames {
    private let converter: AVAudioConverter
    private let converted: AVAudioPCMBuffer
    private var partial: [Int16] = []
    private let pending = OSAllocatedUnfairLock(initialState: false)
    static let maxInput: AVAudioFrameCount = 4096

    init(format: AVAudioFormat) throws {
        guard format.isStandard, (8_000...192_000).contains(format.sampleRate),
              (1...32).contains(format.channelCount),
              let wire = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000,
                                       channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: wire),
              let output = AVAudioPCMBuffer(pcmFormat: wire, frameCapacity: Self.maxInput * 3 + 240)
        else { throw CaptureError.format }
        converter.downmix = true
        converter.primeMethod = .none
        self.converter = converter
        converted = output
        partial.reserveCapacity(240)
    }

    func append(_ input: AVAudioPCMBuffer, emit: ([Int16]) -> Void) throws {
        guard input.format == converter.inputFormat,
              input.frameLength <= Self.maxInput else { throw CaptureError.conversion }
        guard input.frameLength != 0 else { return }

        // AVAudioConverter can request input repeatedly during one call.
        // Satisfy it once, then mark this buffer drained without ending the stream.
        pending.withLock { $0 = true }
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { [pending] _, state in
            let supply = pending.withLock { flag in
                defer { flag = false }
                return flag
            }
            state.pointee = supply ? .haveData : .noDataNow
            return supply ? input : nil
        }
        guard status == .inputRanDry || status == .haveData,
              let output = converted.int16ChannelData?[0] else {
            if let error { throw error }
            throw CaptureError.conversion
        }
        let samples = UnsafeBufferPointer(start: output, count: Int(converted.frameLength))
        var index = 0
        while index < samples.count {
            let end = min(samples.count, index + 240 - partial.count)
            partial.append(contentsOf: samples[index..<end])
            index = end
            if partial.count == 240 {
                emit(partial)
                partial.removeAll(keepingCapacity: true)
            }
        }
    }
}

/// The audio thread copies into a fixed pool and never waits on conversion
/// or a network callback. If overloaded, drop input instead of queuing stale speech.
final class CapturePipe {
    private final class Slot {
        let buffer: AVAudioPCMBuffer
        let planes: UnsafePointer<UnsafeMutablePointer<Float>>
        var length: AVAudioFrameCount = 0

        init(_ format: AVAudioFormat) throws {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: SpeechFrames.maxInput),
                  let planes = buffer.floatChannelData else { throw CaptureError.format }
            self.buffer = buffer
            self.planes = planes
        }
    }

    private struct Ring {
        var head = 0
        var count = 0
        var invalid = false
    }

    private let slots: [Slot]
    private let channels: Int
    private let ring = OSAllocatedUnfairLock(initialState: Ring())
    private let queue = DispatchQueue(label: "relay.capture", qos: .userInitiated)
    private let ready: DispatchSourceUserDataAdd

    init(format: AVAudioFormat, onFrame: @escaping ([Int16]) -> Void, onFailure: @escaping (String) -> Void) throws {
        let frames = try SpeechFrames(format: format)
        slots = try (0..<6).map { _ in try Slot(format) }
        channels = Int(format.channelCount)
        ready = DispatchSource.makeUserDataAddSource(queue: queue)
        ready.setEventHandler { [weak self] in
            guard let self else { return }
            do {
                while !ready.isCancelled {
                    let state = ring.withLock { $0 }
                    guard !state.invalid else { throw CaptureError.conversion }
                    guard state.count > 0 else { break }
                    let slot = slots[state.head]
                    slot.buffer.frameLength = slot.length
                    try frames.append(slot.buffer, emit: onFrame)
                    ring.withLock {
                        $0.head = ($0.head + 1) % self.slots.count
                        $0.count -= 1
                    }
                }
            } catch {
                ready.cancel()
                onFailure(error.localizedDescription)
            }
        }
        ready.activate()
    }

    func receive(_ count: AVAudioFrameCount, _ data: UnsafePointer<AudioBufferList>) {
        guard count > 0 else { return }
        let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: data))
        let queued = ring.withLockIfAvailableUnchecked { state in
            guard state.count < slots.count else { return false }
            guard count <= SpeechFrames.maxInput, input.count == channels else {
                state.invalid = true
                return true
            }
            let slot = slots[(state.head + state.count) % slots.count]
            let size = Int(count) * MemoryLayout<Float>.stride
            for channel in 0..<channels {
                let plane = input[channel]
                guard plane.mNumberChannels == 1, plane.mDataByteSize >= size,
                      let source = plane.mData else {
                    state.invalid = true
                    return true
                }
                memcpy(slot.planes[channel], source, size)
            }
            slot.length = count
            state.count += 1
            return true
        }
        if queued == true { ready.add(data: 1) }
    }

    func stop() {
        ready.cancel()
        queue.sync {}
    }
}
