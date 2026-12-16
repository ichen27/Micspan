import XCTest
@testable import Relay

final class PlayoutTests: XCTestCase {
    private func packet(_ value: Int16) -> [Int16] { Array(repeating: value, count: 240) }

    func testStartupAndInterpolationAcrossPackets() throws {
        var buffer = Playout()
        var first = packet(0)
        first[1] = 16384
        buffer.push(sequence: 1, samples: first, previous: nil)
        XCTAssertNil(buffer.tick())
        buffer.push(sequence: 2, samples: packet(.min), previous: nil)
        XCTAssertNil(buffer.tick())
        buffer.push(sequence: 3, samples: packet(0), previous: nil)
        XCTAssertEqual(buffer.bufferedMs, 30)
        let block = try XCTUnwrap(buffer.tick())
        XCTAssertEqual(block.count, 480)
        XCTAssertEqual(Array(block.prefix(3)), [0, 0.25, 0.5])
        XCTAssertEqual(block.last, -0.5)
        XCTAssertEqual(buffer.bufferedMs, 20)
        XCTAssertEqual(buffer.tick()?.first, -1)
        XCTAssertNotNil(buffer.tick())
        XCTAssertNil(buffer.tick())
    }

    func testReorderingBackupsAndLateDuplicates() {
        var buffer = Playout()
        buffer.push(sequence: 3, samples: packet(8192), previous: packet(16384))
        buffer.push(sequence: 1, samples: packet(4096), previous: nil)
        XCTAssertEqual(buffer.tick()?.first, 0.125)
        buffer.push(sequence: 1, samples: packet(0), previous: nil)
        XCTAssertEqual(buffer.tick()?.first, 0.5)
        buffer.push(sequence: 4, samples: packet(0), previous: packet(0))
        XCTAssertEqual(buffer.tick()?.first, 0.25)
        XCTAssertEqual(buffer.recovered, 1)
        XCTAssertEqual(buffer.lost, 0)
    }

    func testOriginalWinsIfBackupArrivesFirst() {
        var buffer = Playout()
        buffer.push(sequence: 3, samples: packet(0), previous: packet(0))
        buffer.push(sequence: 2, samples: packet(16384), previous: packet(0))
        buffer.push(sequence: 1, samples: packet(0), previous: nil)
        _ = buffer.tick()
        XCTAssertEqual(buffer.tick()?.first, 0.5)
        XCTAssertEqual(buffer.recovered, 0)
    }

    func testDirectDeliveryAtOldestPositionWithinWindow() {
        var buffer = Playout()
        for seq: UInt64 in 2...10 { buffer.push(sequence: seq, samples: packet(0), previous: packet(0)) }
        buffer.push(sequence: 1, samples: packet(8192), previous: nil)
        XCTAssertEqual(buffer.tick()?.first, 0.25)
        XCTAssertEqual(buffer.recovered, 0)
    }

    func testGapFadesToSilenceAndBack() throws {
        var buffer = Playout()
        for seq: UInt64 in [1, 3, 4] {
            buffer.push(sequence: seq, samples: packet(16384), previous: nil)
        }
        _ = buffer.tick()
        let gap = try XCTUnwrap(buffer.tick())
        XCTAssertGreaterThan(gap[0], 0.45)
        XCTAssertEqual(gap[120], 0)
        XCTAssertEqual(gap.last, 0)
        let resumed = try XCTUnwrap(buffer.tick())
        XCTAssertEqual(resumed[0], 0)
        XCTAssertEqual(resumed[120], 0.5)
        XCTAssertEqual(buffer.lost, 1)
        buffer.reset()
        XCTAssertEqual(buffer.lost, 0)
        XCTAssertNil(buffer.tick())
    }

    func testStaleFragmentsExpireAndResetRestartsSequenceNumbers() {
        var buffer = Playout()
        buffer.push(sequence: 1, samples: packet(16384), previous: nil)
        for _ in 0..<10 { XCTAssertNil(buffer.tick()) }
        XCTAssertEqual(buffer.bufferedMs, 0)
        buffer.push(sequence: 2, samples: packet(0), previous: packet(16384))
        buffer.push(sequence: 3, samples: packet(0), previous: nil)
        XCTAssertNil(buffer.tick())
        buffer.reset()
        for seq: UInt64 in 1...3 { buffer.push(sequence: seq, samples: packet(8192), previous: nil) }
        XCTAssertEqual(buffer.tick()?.first, 0.25)
    }

    func testBoundedAfterStallAndInvalidInput() {
        var buffer = Playout()
        buffer.push(sequence: 0, samples: packet(1), previous: nil)
        buffer.push(sequence: 1, samples: [0], previous: nil)
        buffer.push(sequence: .max, samples: packet(1), previous: nil)
        XCTAssertEqual(buffer.bufferedMs, 0)
        for seq: UInt64 in 1...100 {
            buffer.push(sequence: seq, samples: packet(0), previous: packet(0))
            XCTAssertLessThanOrEqual(buffer.bufferedMs, 100)
        }
        _ = buffer.tick()
        buffer.push(sequence: .max - 1, samples: packet(1), previous: packet(1))
        XCTAssertEqual(buffer.bufferedMs, 20)
        buffer.push(sequence: .max - 3, samples: packet(1), previous: nil)
        for _ in 0..<3 { XCTAssertEqual(buffer.tick()?.count, 480) }
        XCTAssertNil(buffer.tick())
        XCTAssertEqual(buffer.lost, 0)
    }

    func testDriftBothWaysKeepsLatencyBounded() {
        // Gain or lose one 10 ms packet per 20 seconds (500 ppm).
        let samples = packet(8192)
        for direction in [-1, 1] {
            var buffer = Playout()
            var sequence: UInt64 = 1
            for tick in 0...12_000 {
                let count = tick == 0 ? 3 : (tick % 2000 == 0 ? 1 + direction : 1)
                for _ in 0..<count {
                    buffer.push(sequence: sequence, samples: samples, previous: nil)
                    sequence += 1
                }
                XCTAssertLessThanOrEqual(buffer.bufferedMs, 60)
                XCTAssertEqual(buffer.tick()?.count, 480)
            }
            XCTAssertEqual(buffer.lost, 0)
        }
    }

    func testDuplicateOrConsumedPacketDoesNotRefreshLiveIndicator() {
        var b = Playout()
        let samples = [Int16](repeating: 33, count: 240)
        for n: UInt64 in 1...3 {
            XCTAssertTrue(b.push(sequence: n, samples: samples, previous: nil))
            XCTAssertFalse(b.push(sequence: n, samples: samples, previous: nil))
        }
        XCTAssertNotNil(b.tick())
        XCTAssertFalse(b.push(sequence: 1, samples: samples, previous: nil))
    }
}
