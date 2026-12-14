// AKP03E rev 2, Mirabox v2. Independent Swift implementation. Protocol references:
// https://github.com/devic021/pult-akp03e (Djordje Devic, MIT), especially
// vendor/ajazz-sdk/PATCHES.md for the panel orientation on V3.AKP03E_PXL.02.010.
// https://github.com/mishamyrt/ajazz-sdk (TheJebForge and mishamyrt, MPL-2.0).
// Only wire-format facts and hardware observations are used here.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum DeckEvent: Equatable {
    case key(Int), effort(Int), speed(Int), volume(Int)
    case effortPress, speedPress, volumePress, small(Int)
}

struct DeckInput {
    // The same code arrives on both edges. Track each control independently.
    private var held: Set<UInt8> = []

    mutating func receive(_ report: UnsafeBufferPointer<UInt8>) -> DeckEvent? {
        guard report.count >= 10, report[0] != 0 else { return nil }
        let code = report[9]
        let press: DeckEvent
        switch code {
        case 1...6: press = .key(Int(code) - 1)
        case 0x25: press = .small(0)
        case 0x30: press = .small(1)
        case 0x31: press = .small(2)
        case 0x33: press = .effortPress
        case 0x34: press = .speedPress
        case 0x35: press = .volumePress
        case 0x90, 0x91: return .effort(code == 0x91 ? 1 : -1)
        case 0x60, 0x61: return .speed(code == 0x61 ? 1 : -1)
        case 0x50, 0x51: return .volume(code == 0x51 ? 1 : -1)
        default: return nil
        }
        if held.remove(code) != nil { return nil }
        held.insert(code)
        return press
    }
}

enum DeckReport {
    // IOKit takes report ID 0 separately. The first byte on the wire is 'C'
    // for a command, or the first byte of the JPEG chunk for a data report.
    static let size = 1024
    static let initialize = command("DIS")
    static let brightness = command("LIG", [70])
    // AKP03E PXL: CLE reads the selector at offset 11. 0xff clears the
    // full display buffer to black without replacing the stored logo.
    static let clearDisplay = command("CLE", [0, 0xff])
    static let keepAlive = command("CONNECT")
    static let sleep = command("HAN")
    static let flush = command("STP")

    private static func command(_ name: String, _ arguments: [UInt8] = []) -> Data {
        var report = Data(count: size)
        report.replaceSubrange(0..<3, with: "CRT".utf8)
        report.replaceSubrange(5..<(5 + name.utf8.count), with: name.utf8)
        report.replaceSubrange(10..<(10 + arguments.count), with: arguments)
        return report
    }

    static func send(_ jpeg: Data, at index: Int, write: (Data) throws -> Void) rethrows {
        let length = UInt16(jpeg.count)
        try write(command("BAT", [UInt8(length >> 8), UInt8(truncatingIfNeeded: length), UInt8(index + 1)]))
        var rest = jpeg[...]
        while !rest.isEmpty {
            var chunk = rest.prefix(size)
            rest = rest.dropFirst(chunk.count)
            if chunk.count < size {
                chunk.append(Data(count: size - chunk.count))
            }
            try write(chunk)
        }
    }
}

struct DeckDisplay {
    static let keyCount = 6
    static let side = 60

    private var desired = [Data?](repeating: nil, count: keyCount)
    private var sent = [Data?](repeating: nil, count: keyCount)

    mutating func set(_ image: CGImage, at index: Int) {
        if let jpeg = Self.jpeg(image) {
            desired[index] = jpeg
        }
    }

    mutating func initialize(write: (Data) throws -> Void) rethrows {
        sent = [Data?](repeating: nil, count: Self.keyCount)
        try write(DeckReport.initialize)
        try write(DeckReport.brightness)
        try write(DeckReport.clearDisplay)
        try update(write: write)
    }

    mutating func update(write: (Data) throws -> Void) rethrows {
        guard desired != sent else { return }
        for index in desired.indices {
            guard let jpeg = desired[index], sent[index] != jpeg else { continue }
            try DeckReport.send(jpeg, at: index, write: write)
        }
        try write(DeckReport.flush)
        sent = desired
    }

    static func jpeg(_ image: CGImage) -> Data? {
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(rect)
        context.translateBy(x: 0, y: CGFloat(side))
        context.rotate(by: -.pi / 2)
        context.interpolationQuality = .high
        context.draw(image, in: rect)

        let data = NSMutableData()
        guard let rotated = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, rotated, [
            kCGImageDestinationLossyCompressionQuality: 0.9,
            kCGImageDestinationOptimizeColorForSharing: false,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination), (1...Int(UInt16.max)).contains(data.length) else { return nil }
        return data as Data
    }
}
