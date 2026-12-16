/// Single-queue jitter buffer. One tick consumes 10 ms at 24 kHz and returns
/// one 48 kHz driver block. The caller resets on mute and session changes.
struct Playout {
    private static let samplesPerPacket = 240
    private static let startupPackets = 3
    private static let maxPackets: UInt64 = 10

    private struct Packet {
        let pcm: [Int16]
        let redundant: Bool
    }

    private var packets: [UInt64: Packet] = [:]
    private var floor: UInt64 = 1  // Never replay an already consumed sequence.
    private var playing = false
    private var waitingTicks = 0
    private var carry: [Float] = []
    private var lastSample: Float = 0
    private var fadeIn = false
    private var meanDepth = 30.0
    private var correctionTick = 0

    private(set) var lost = 0
    private(set) var recovered = 0

    /// Span still to play, including any holes awaiting a redundant copy.
    private var queuedSamples: Int {
        guard let last = packets.keys.max(),
              let first = playing ? floor : packets.keys.min() else { return carry.count }
        return carry.count + Int(last - first + 1) * Self.samplesPerPacket
    }

    var bufferedMs: Int { queuedSamples / 24 }

    mutating func reset() { self = Playout() }

    @discardableResult
    mutating func push(sequence: UInt64, samples: [Int16], previous: [Int16]?) -> Bool {
        guard sequence >= floor, sequence < UInt64.max,
              samples.count == Self.samplesPerPacket else { return false }
        // After a burst or scheduling stall, skip to the live edge instead
        // of accumulating latency or allocating a queue for a large gap.
        let first = playing ? floor : (packets.keys.min() ?? sequence)
        let slots = Self.maxPackets - (carry.isEmpty ? 0 : 1)
        if sequence >= first, sequence - first >= slots {
            floor = sequence - UInt64(Self.startupPackets - 1)
            packets = packets.filter { $0.key >= floor }
            carry.removeAll(keepingCapacity: true)
            playing = false
            waitingTicks = 0
            fadeIn = true
        }
        let newest = max(sequence, packets.keys.max() ?? sequence)
        guard newest - sequence < Self.maxPackets else { return false }
        if sequence > floor, newest - sequence < Self.maxPackets - 1,
           let previous, previous.count == Self.samplesPerPacket,
           packets[sequence - 1] == nil {
            packets[sequence - 1] = Packet(pcm: previous, redundant: true)
        }
        // Direct delivery takes priority even if its backup arrived first.
        if packets[sequence]?.redundant != false {
            packets[sequence] = Packet(pcm: samples, redundant: false)
            return true
        }
        return false
    }

    mutating func tick() -> [Float]? {
        if !playing {
            guard let first = packets.keys.min() else { return nil }
            guard queuedSamples >= Self.startupPackets * Self.samplesPerPacket else {
                waitingTicks += 1
                if waitingTicks >= 6, let last = packets.keys.max() {
                    // A fragment left before a long pause must never play later.
                    floor = last + 1
                    packets.removeAll(keepingCapacity: true)
                    waitingTicks = 0
                }
                return nil
            }
            floor = first
            playing = true
            waitingTicks = 0
            meanDepth = 30
            correctionTick = 0
        }

        let available = queuedSamples
        guard available > 0 else {
            playing = false
            fadeIn = true
            return nil
        }
        let count = min(available, samplesToConsume())
        while carry.count < count { appendPacket() }

        // Interpolate across packet boundaries. The extra source sample
        // comes from lookahead and is retained for the following tick.
        let after: Float
        if carry.count > count {
            after = carry[count]
        } else if fadeIn {
            after = 0
        } else {
            after = packets[floor].map { Float($0.pcm[0]) / 32768 } ?? carry[count - 1]
        }
        var output = [Float](repeating: 0, count: 480)
        let length = count < 239 ? count * 2 : 480
        for i in 0..<length {
            let position = Float(i * count) / Float(length)
            let index = Int(position)
            let a = carry[index]
            let b = index + 1 < count ? carry[index + 1] : after
            output[i] = a + (b - a) * (position - Float(index))
        }
        carry.removeFirst(count)
        if available == count {
            // Fade the last 2 ms into silence rather than ending on a step.
            for i in max(0, length - 96)..<length { output[i] *= Float(length - 1 - i) / 96 }
            fadeIn = true
            playing = false
        }
        return output
    }

    /// Correct independent hardware clocks gradually. At most one sample
    /// every four packets (~0.1%), ignoring brief changes in network timing.
    private mutating func samplesToConsume() -> Int {
        meanDepth += (Double(bufferedMs) - meanDepth) / 100
        correctionTick = (correctionTick + 1) % 4
        guard correctionTick == 0 else { return Self.samplesPerPacket }
        if meanDepth > 40 { return Self.samplesPerPacket + 1 }
        if meanDepth < 25 { return Self.samplesPerPacket - 1 }
        return Self.samplesPerPacket
    }

    private mutating func appendPacket() {
        defer { floor += 1 }
        guard let packet = packets.removeValue(forKey: floor) else {
            lost += 1
            for i in 0..<Self.samplesPerPacket {
                carry.append(lastSample * Float(max(0, 47 - i)) / 48)
            }
            lastSample = 0
            fadeIn = true
            return
        }
        if packet.redundant { recovered += 1 }
        for (i, sample) in packet.pcm.enumerated() {
            let gain = fadeIn ? Float(min(48, i)) / 48 : 1
            carry.append(Float(sample) / 32768 * gain)
        }
        lastSample = carry.last ?? 0
        fadeIn = false
    }
}
