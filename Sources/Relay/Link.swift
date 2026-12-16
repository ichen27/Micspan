import Foundation

struct LinkStatus: Equatable {
    var connected = false
    var mode: Mode = .muted
    var installed = false
    var reading = false
    var paused = false
    var remoteLevel: Double = 0
    var peak: Double = 0
    var rtt: Int?
    var bufferedMs = 0
    var lost = 0
    var recovered = 0
    var issue: String?
    var ready: Bool { connected && installed && !paused && issue == nil }

    var report: Data {
        let flags = (installed ? 1 : 0) | (reading ? 2 : 0) | (paused ? 4 : 0)
        var bytes = Data([UInt8(flags), UInt8(clamping: Int(peak * 255)), UInt8(clamping: bufferedMs)])
        for n in [lost, recovered] {
            withUnsafeBytes(of: UInt16(clamping: n).littleEndian) { bytes.append(contentsOf: $0) }
        }
        return bytes
    }

    mutating func apply(_ bytes: Data) {
        installed = bytes[0] & 1 != 0
        reading = bytes[0] & 2 != 0
        paused = bytes[0] & 4 != 0
        remoteLevel = Double(bytes[1]) / 255
        bufferedMs = Int(bytes[2])
        lost = Int(bytes[3]) | Int(bytes[4]) << 8
        recovered = Int(bytes[5]) | Int(bytes[6]) << 8
    }
}

/// All mutable transport state belongs to one serial queue. Audio callbacks
/// carry the generation captured at start, so queued frames expire on mute.
final class Link {
    let pair: Pairing
    private let queue = DispatchQueue(label: "mic.relay", qos: .userInitiated)
    private let wire: Wire
    private let driver = DriverLink()
    private var port: DatagramPort?
    private var timer: DispatchSourceTimer?
    private var status = LinkStatus()
    private var gate = SessionGate()
    private var playout = Playout()
    private var sender = UInt64.random(in: 1...UInt64.max)
    private var receiver: UInt64 = 0
    private var generation: UInt64 = 0
    private var sequence: UInt64 = 0
    private var lastFrame = Data()
    private var hello: UInt64 = 0
    private var lastReply: UInt64 = 0
    private var pending = [UInt64: TimeInterval]()
    private var lastContact: Double = 0
    private var nextPoll: Double = 0
    private var nextUpdate: Double = 0
    private var nextOpen: Double = 0
    private var toneTicks = 0
    private var fastClock = false

    // Idle control traffic needs only a low-rate timer. The first incoming
    // audio packet or outgoing test starts the ten-millisecond playout clock.
    private func setClock(active: Bool) {
        guard fastClock != active else { return }
        fastClock = active
        let interval = DispatchTimeInterval.milliseconds(active ? 10 : 100)
        timer?.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(active ? 1 : 8))
    }
    private var lastAudio: Double = 0
    private var reportPeak: Double = 0
    private let update: (LinkStatus) -> Void
    private let interrupted: () -> Void
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(_ pair: Pairing, update: @escaping (LinkStatus) -> Void, interrupted: @escaping () -> Void) {
        self.pair = pair
        wire = Wire(key: pair.key)
        self.update = update
        self.interrupted = interrupted
    }

    func start() {
        queue.async { [self] in
            let clock = DispatchSource.makeTimerSource(queue: self.queue)
            self.timer = clock
            clock.setEventHandler { [weak self] in self?.tick() }
            clock.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(8))
            clock.resume()
        }
    }

    func stop() {
        queue.sync {
            if pair.role == .send { change(.muted) }
            timer?.cancel()
            timer = nil
            port = nil
        }
    }

    func begin(_ mode: Mode) -> UInt64? {
        queue.sync {
            guard pair.role == .send, status.ready, status.mode == .muted else { return nil }
            change(mode)
            return generation
        }
    }

    func mute() { queue.sync { if pair.role == .send { change(.muted) } } }

    func pause(_ enabled: Bool) {
        queue.sync {
            guard pair.role == .receive else { return }
            status.paused = enabled
            status.mode = .muted
            playout.reset()
            gate = SessionGate()
            status.connected = false
            status.peak = 0
        }
    }

    func push(_ samples: [Int16], stream: UInt64) {
        queue.async { [self] in
            guard self.generation == stream, self.status.mode == .speech else { return }
            self.transmit(samples)
        }
    }

    private func change(_ mode: Mode) {
        generation &+= 1
        sequence = 0
        lastFrame = Data()
        status.mode = mode
        setClock(active: mode != .muted)
        status.peak = 0
        status.remoteLevel = 0
        toneTicks = 0
        lastAudio = now
        ping()
    }

    private func silence() {
        let wasLive = status.mode == .speech
        if status.mode != .muted { change(.muted) }
        if wasLive { DispatchQueue.main.async(execute: interrupted) }
    }

    private func tick() {
        let t = now
        if port == nil && t >= nextOpen {
            nextOpen = t + 2
            do {
                port = try DatagramPort(pair: pair, queue: queue) { [weak self] data in self?.receive(data) }
                status.issue = nil
            } catch { status.issue = error.localizedDescription }
        }
        if status.connected, t - lastContact > 1.5 {
            if pair.role == .send {
                silence()
                receiver = 0
                pending.removeAll()
                status.rtt = nil
                status.remoteLevel = 0
            } else {
                gate = SessionGate()
                playout.reset()
                status.mode = .muted
            }
            status.connected = false
            port = nil
            nextOpen = 0
        }
        if t >= nextPoll {
            nextPoll = t + 0.25
            if pair.role == .send { ping() }
            else {
                if !status.connected {
                    // Announce availability to the single paired endpoint. No
                    // discovery broadcast and no microphone data in offers.
                    send(.init(kind: .offer, sender: 0, receiver: gate.receiver))
                }
                let state = VirtualInput.status()
                status.installed = state.installed
                status.reading = state.reading
            }
        }
        if pair.role == .receive {
            if let frame = playout.tick(), status.installed, !status.paused {
                if driver.write(frame) {
                    let peak = Double(frame.reduce(Float(0)) { max($0, abs($1)) })
                    status.peak = max(peak, status.peak)
                    reportPeak = max(peak, reportPeak)
                }
            }
            status.bufferedMs = playout.bufferedMs
            status.recovered = playout.recovered
            status.lost = playout.lost
            if t - lastAudio > 0.3 {
                status.mode = .muted
                setClock(active: false)
            }
        } else if status.mode == .tone {
            if toneTicks < 200 {
                transmit(Self.tone)
                toneTicks += 1
            } else if toneTicks < 205 {
                // Let the last test frames drain. Explicit mic mute is immediate.
                toneTicks += 1
            } else { change(.muted) }
        } else if status.mode == .speech && t - lastAudio > 2 {
            silence()
        }
        if t >= nextUpdate {
            nextUpdate = t + 0.08
            let snapshot = status
            DispatchQueue.main.async { [update] in update(snapshot) }
            status.peak = status.peak < 0.0001 ? 0 : status.peak * 0.5
        }
    }

    static let tone = (0..<240).map { Int16(6_000 * sin(Double($0) * 2 * .pi / 24)) }

    private func send(_ packet: Wire.Packet) {
        if let data = try? wire.seal(packet) { port?.send(data) }
    }

    private func ping() {
        hello &+= 1
        let t = now
        pending = pending.filter { t - $0.value < 1.5 }
        pending[hello] = t
        send(.init(kind: .hello, sender: sender, receiver: receiver, generation: generation,
                   sequence: hello, mode: status.mode))
    }

    private func transmit(_ samples: [Int16]) {
        guard samples.count == 240, status.ready else { return }
        lastAudio = now
        status.peak = max(status.peak, Double(samples.reduce(0) { max($0, abs(Int($1))) }) / 32768)
        sequence &+= 1
        let pcm = samples.withUnsafeBytes { Data($0) }
        send(.init(kind: .audio, sender: sender, receiver: receiver, generation: generation,
                   sequence: sequence, mode: status.mode, body: pcm + lastFrame))
        lastFrame = pcm
    }

    private func receive(_ data: Data) {
        guard let packet = wire.open(data) else { return }
        if pair.role == .send {
            if packet.kind == .offer && !status.connected && receiver != packet.receiver {
                receiver = packet.receiver
                ping()
                return
            }
            guard packet.kind == .pong, packet.sender == sender, packet.sequence > lastReply,
                  let sent = pending.removeValue(forKey: packet.sequence), now - sent < 1.5 else { return }
            lastReply = packet.sequence
            if packet.receiver != receiver {
                silence()
                receiver = packet.receiver
                status.connected = false
                ping()
                return
            }
            lastContact = now
            status.connected = true
            status.rtt = Int(((lastContact - sent) * 1000).rounded())
            status.apply(packet.body)
            if packet.generation != generation { status.remoteLevel = 0 }
            if !status.ready { silence() }
            return
        }

        let before = gate.generation
        let accepted = gate.accepts(packet)
        if before != gate.generation {
            playout.reset()
            reportPeak = 0
            status.peak = 0
            status.mode = .muted
        }
        if packet.kind == .hello {
            guard gate.sender == 0 || gate.sender == packet.sender else { return }
            var report = status
            report.peak = accepted ? reportPeak : 0
            if accepted {
                status.connected = true
                lastContact = now
                reportPeak = 0
            }
            send(.init(kind: .pong, sender: packet.sender, receiver: gate.receiver, generation: gate.generation,
                       sequence: packet.sequence, body: report.report))
            return
        }
        guard accepted, packet.kind == .audio, !status.paused, status.installed else { return }
        let frames = packet.body.withUnsafeBytes { ptr in
            (0..<(ptr.count / 2)).map { ptr.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self) }
        }
        guard playout.push(sequence: packet.sequence, samples: Array(frames.prefix(240)),
                           previous: frames.count == 480 ? Array(frames.suffix(240)) : nil) else { return }
        lastAudio = now
        setClock(active: true)
        status.mode = packet.mode
    }
}
