import AppKit
import ImageIO
import XCTest
@testable import Automation

final class DeckTests: XCTestCase {
    func testSleepAndWakeTransitions() {
        var power = DeckPower()
        XCTAssertEqual(power.update(NSWorkspace.screensDidSleepNotification), false)
        XCTAssertNil(power.update(NSWorkspace.screensDidSleepNotification))
        XCTAssertNil(power.update(NSWorkspace.willSleepNotification))
        XCTAssertNil(power.update(NSWorkspace.didWakeNotification))
        XCTAssertEqual(power.update(NSWorkspace.screensDidWakeNotification), true)
        XCTAssertNil(power.update(NSWorkspace.screensDidWakeNotification))
        XCTAssertEqual(power.update(NSWorkspace.willSleepNotification), false)
        XCTAssertEqual(power.update(NSWorkspace.didWakeNotification), true)
    }

    private func event(_ code: UInt8, input: inout DeckInput) -> DeckEvent? {
        var report = [UInt8](repeating: 0, count: 512)
        report[0] = 0x41
        report[9] = code
        return report.withUnsafeBufferPointer { input.receive($0) }
    }

    func testOverlappingPressesAndReleases() {
        var input = DeckInput()
        let controls: [(UInt8, DeckEvent)] = [
            (1, .key(0)), (2, .key(1)), (3, .key(2)), (4, .key(3)), (5, .key(4)), (6, .key(5)),
            (0x25, .small(0)), (0x30, .small(1)), (0x31, .small(2)),
            (0x33, .effortPress), (0x34, .speedPress), (0x35, .volumePress),
        ]
        for (code, expected) in controls { XCTAssertEqual(event(code, input: &input), expected) }
        for (code, _) in controls.reversed() { XCTAssertNil(event(code, input: &input)) }
        for (code, expected) in controls { XCTAssertEqual(event(code, input: &input), expected) }
    }

    func testEveryDetentCountsEvenWhileHeld() {
        var input = DeckInput()
        XCTAssertEqual(event(0x35, input: &input), .volumePress)
        for _ in 0..<3 {
            XCTAssertEqual(event(0x51, input: &input), .volume(1))
            XCTAssertEqual(event(0x50, input: &input), .volume(-1))
            XCTAssertEqual(event(0x91, input: &input), .effort(1))
            XCTAssertEqual(event(0x90, input: &input), .effort(-1))
            XCTAssertEqual(event(0x61, input: &input), .speed(1))
            XCTAssertEqual(event(0x60, input: &input), .speed(-1))
        }
        XCTAssertNil(event(0x35, input: &input))
    }

    func testIgnoresShortEmptyAndUnknownReports() {
        var input = DeckInput()
        for bytes in [[], [1], Array(repeating: UInt8(1), count: 9), Array(repeating: 0, count: 9) + [1]] {
            XCTAssertNil(bytes.withUnsafeBufferPointer { input.receive($0) })
        }
        XCTAssertNil(event(0, input: &input))
        XCTAssertNil(event(0xff, input: &input))
        XCTAssertEqual(event(1, input: &input), .key(0))
    }

    func testCommandBytesAndPadding() {
        for (report, command) in [
            (DeckReport.initialize, "DIS"), (DeckReport.brightness, "LIG\0\0F"),
            (DeckReport.sleep, "HAN"), (DeckReport.keepAlive, "CONNECT"), (DeckReport.flush, "STP"),
        ] {
            let prefix = Data(("CRT\0\0" + command).utf8)
            XCTAssertEqual(report.count, 1024)
            XCTAssertTrue(report.starts(with: prefix))
            XCTAssertTrue(report.dropFirst(prefix.count).allSatisfy { $0 == 0 })
        }
    }

    func testClearDisplayUsesFullScreenSelectorOnlyOnInitialization() throws {
        var clear = Data(count: 1024)
        clear.replaceSubrange(0..<8, with: "CRT\0\0CLE".utf8)
        clear[11] = 0xff
        var display = DeckDisplay()
        var packets: [Data] = []
        display.initialize { packets.append($0) }
        XCTAssertEqual(packets, [DeckReport.initialize, DeckReport.brightness, clear])

        display.set(try image(), at: 0)
        packets.removeAll()
        display.update { packets.append($0) }
        XCTAssertFalse(packets.contains(clear))
        XCTAssertEqual(packets.last, DeckReport.flush)
    }

    func testDataReportsAtAndAcrossBoundaries() {
        for count in [1, 1023, 1024, 1025, 2048, 3081] {
            let payload = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 + 1) })
            var packets: [Data] = []
            DeckReport.send(payload, at: 5) { packets.append($0) }
            XCTAssertEqual(packets.count, 1 + (count + 1023) / 1024)
            XCTAssertTrue(packets.allSatisfy { $0.count == 1024 })
            let header = packets.removeFirst()
            XCTAssertTrue(header.starts(with: Array("CRT\0\0BAT\0\0".utf8) + [UInt8(count >> 8), UInt8(count & 255), 6]))
            XCTAssertTrue(header.dropFirst(13).allSatisfy { $0 == 0 })
            let data = Data(packets.joined())
            XCTAssertEqual(data.prefix(count), payload)
            XCTAssertTrue(data.dropFirst(count).allSatisfy { $0 == 0 })
        }
    }

    private func image(_ gray: CGFloat = 1) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 120, height: 80, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: gray, alpha: 1)
        context.fill(CGRect(x: 0, y: 40, width: 60, height: 40))
        return try XCTUnwrap(context.makeImage())
    }

    func testScalesAndRotatesTopLeftToTopRightOnBlack() throws {
        let jpeg = try XCTUnwrap(DeckDisplay.jpeg(image()))
        XCTAssertTrue(jpeg.starts(with: [0xff, 0xd8]))
        XCTAssertEqual(jpeg.suffix(2), Data([0xff, 0xd9]))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(decoded.width, 60)
        XCTAssertEqual(decoded.height, 60)
        let context = try XCTUnwrap(CGContext(data: nil, width: 60, height: 60, bitsPerComponent: 8,
                                              bytesPerRow: 60, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        context.draw(decoded, in: CGRect(x: 0, y: 0, width: 60, height: 60))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan(pixels[15 * 60 + 45], 240)
        for offset in [15 * 60 + 15, 45 * 60 + 15, 45 * 60 + 45] {
            XCTAssertLessThan(pixels[offset], 15)
        }
    }

    func testSingleFlushOnlyChangedKeysAndFullReplay() throws {
        var display = DeckDisplay()
        var packets: [Data] = []
        let announce = Data("CRT\0\0BAT".utf8)
        display.set(try image(), at: 0)
        display.set(try image(0.5), at: 4)
        display.initialize { packets.append($0) }
        XCTAssertEqual(Array(packets.prefix(3)), [DeckReport.initialize, DeckReport.brightness, DeckReport.clearDisplay])
        XCTAssertEqual(packets.filter { $0 == DeckReport.clearDisplay }.count, 1)
        XCTAssertTrue(packets[3].starts(with: announce))
        XCTAssertEqual(packets.filter { $0.starts(with: announce) }.map { $0[12] }, [1, 5])
        XCTAssertEqual(packets.filter { $0 == DeckReport.flush }.count, 1)
        XCTAssertEqual(packets.last, DeckReport.flush)
        let frame = packets
        display.set(try image(), at: 0)
        display.update { _ in XCTFail("Redundant write") }
        packets.removeAll()
        display.initialize { packets.append($0) }
        XCTAssertEqual(packets, frame)
        packets.removeAll()
        display.set(try image(0.25), at: 4)
        display.update { packets.append($0) }
        XCTAssertFalse(packets.contains(DeckReport.clearDisplay))
        XCTAssertEqual(packets.filter { $0.starts(with: announce) }.map { $0[12] }, [5])
        XCTAssertEqual(packets.last, DeckReport.flush)
    }

    func testFailedFlushDoesNotCommitTheFrame() throws {
        enum Failure: Error { case disconnected }
        var display = DeckDisplay()
        display.set(try image(), at: 3)
        var attempted: [Data] = []
        XCTAssertThrowsError(try display.update { report in
            attempted.append(report)
            if report == DeckReport.flush { throw Failure.disconnected }
        })
        var replay: [Data] = []
        display.update { replay.append($0) }
        XCTAssertEqual(replay, attempted)
    }
}
