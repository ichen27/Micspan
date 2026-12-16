import CryptoKit
import Foundation

enum Mode: UInt8 { case muted, speech, tone }

/// The two Macs share a randomly generated pairing key. Every message is
/// authenticated, including the fresh challenge from each end. All integer
/// fields and PCM samples are little endian, with no Swift struct padding.
struct Wire {
    enum Kind: UInt8 { case hello = 1, pong, audio, offer }
    struct Packet {
        var kind: Kind
        var sender: UInt64
        var receiver: UInt64 = 0
        var generation: UInt64 = 0
        var sequence: UInt64 = 0
        var mode: Mode = .muted
        var body = Data()
    }

    private let key: SymmetricKey
    private let version = Data("mic-relay/1".utf8)
    init(key: Data) {
        precondition(key.count == 32)
        self.key = SymmetricKey(data: key)
    }

    func seal(_ packet: Packet) throws -> Data {
        var d = Data([packet.kind.rawValue, packet.mode.rawValue])
        for number in [packet.sender, packet.receiver, packet.generation, packet.sequence] {
            withUnsafeBytes(of: number.littleEndian) { d.append(contentsOf: $0) }
        }
        d.append(packet.body)
        return try ChaChaPoly.seal(d, using: key, authenticating: version).combined
    }

    func open(_ bytes: Data) -> Packet? {
        guard (62...1022).contains(bytes.count),
              let box = try? ChaChaPoly.SealedBox(combined: bytes),
              let d = try? ChaChaPoly.open(box, using: key, authenticating: version),
              let kind = Kind(rawValue: d[0]), let mode = Mode(rawValue: d[1]) else { return nil }
        func number(_ offset: Int) -> UInt64 {
            d.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
        }
        let count = d.count - 34
        switch kind {
        case .hello, .offer: guard count == 0 else { return nil }
        case .pong: guard count == 7 else { return nil }
        case .audio: guard (count == 480 || count == 960), mode != .muted, number(26) != 0,
                           number(26) < UInt64.max / 2 else { return nil }
        }
        return Packet(kind: kind, sender: number(2), receiver: number(10), generation: number(18),
                      sequence: number(26), mode: mode, body: Data(d.dropFirst(34)))
    }
}

struct SessionGate {
    var sender: UInt64 = 0
    private(set) var receiver = UInt64.random(in: 1...UInt64.max)
    private(set) var generation: UInt64 = 0
    private(set) var lastHello: UInt64 = 0
    private(set) var mode: Mode = .muted

    /// A sender must echo the current receiver challenge before any audio is
    /// accepted. Late speech packets cannot reopen a muted stream.
    mutating func accepts(_ p: Wire.Packet) -> Bool {
        guard p.kind == .hello || p.kind == .audio, p.sender != 0, p.receiver == receiver,
              (sender == p.sender || (sender == 0 && p.kind == .hello)),
              p.generation >= generation, p.generation != generation || p.mode == mode else { return false }
        if p.kind == .hello {
            guard p.sequence > lastHello else { return false }
            sender = p.sender
            lastHello = p.sequence
        }
        generation = p.generation
        mode = p.mode
        return true
    }
}
