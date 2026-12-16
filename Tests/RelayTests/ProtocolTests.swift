import XCTest
@testable import Relay

final class ProtocolTests: XCTestCase {
    func testPacketAuthBoundaries() throws {
        let wire = Wire(key: Data(repeating: 5, count: 32))
        let other = Wire(key: Data(repeating: 6, count: 32))
        var p = Wire.Packet(kind: .audio, sender: 2, receiver: 3, generation: 4, sequence: 6,
                            mode: .speech, body: Data(repeating: 9, count: 960))
        var bytes = try wire.seal(p)
        XCTAssertLessThan(bytes.count, 1200)
        let decoded = try XCTUnwrap(wire.open(bytes))
        XCTAssertEqual(decoded.sequence, 6)
        XCTAssertEqual(decoded.body, p.body)
        XCTAssertNil(other.open(bytes))
        bytes[40] ^= 1
        XCTAssertNil(wire.open(bytes))
        XCTAssertNil(wire.open(bytes.dropLast(1000)))
        p.body.removeLast()
        XCTAssertNil(wire.open(try wire.seal(p)))
        p.body = Data(repeating: 0, count: 480)
        p.mode = .muted
        XCTAssertNil(wire.open(try wire.seal(p)))
    }

    func testStaleFramesCannotReopenMic() {
        var gate = SessionGate()
        var greeting = Wire.Packet(kind: .hello, sender: 12, sequence: 1)
        XCTAssertFalse(gate.accepts(greeting))
        greeting.receiver = gate.receiver
        let audio = Wire.Packet(kind: .audio, sender: 12, receiver: gate.receiver, generation: 1,
                                sequence: 1, mode: .speech)
        XCTAssertFalse(gate.accepts(audio))
        XCTAssertTrue(gate.accepts(greeting))
        XCTAssertFalse(gate.accepts(greeting))
        XCTAssertTrue(gate.accepts(audio))
        greeting.generation = 2
        greeting.sequence = 2
        XCTAssertTrue(gate.accepts(greeting))
        XCTAssertFalse(gate.accepts(audio))
        var stale = audio
        stale.generation = 2
        XCTAssertFalse(gate.accepts(stale))
        gate = SessionGate()
        XCTAssertFalse(gate.accepts(greeting))
        XCTAssertFalse(gate.accepts(audio))
    }

    func testPairingConstraints() throws {
        let key = Pairing.generate()
        let p = try Pairing(role: .send, local: "100.64.0.1", peer: "100.127.255.254", secret: key)
        XCTAssertEqual(p.key.count, 32)
        for ip in ["127.0.0.1", "100.128.0.1", "100.63.255.255", "100.64.0.1", "host", "0.0.0.0", "100.64.0.2\0junk"] {
            XCTAssertThrowsError(try Pairing(role: .receive, local: p.local, peer: ip, secret: key))
        }
        XCTAssertThrowsError(try Pairing(role: .receive, local: p.local, peer: p.peer, secret: "bad"))
    }

    func testFeedback() {
        var receiver = LinkStatus()
        receiver.installed = true
        receiver.reading = true
        receiver.peak = 0.6
        receiver.lost = 65536
        receiver.recovered = 1025
        receiver.bufferedMs = 30
        var sender = LinkStatus()
        sender.apply(receiver.report)
        XCTAssertTrue(sender.installed && sender.reading)
        XCTAssertEqual(sender.remoteLevel, 0.6, accuracy: 0.01)
        XCTAssertEqual(sender.bufferedMs, 30)
        XCTAssertEqual(sender.lost, 65535)
        XCTAssertEqual(sender.recovered, 1025)
    }
}
