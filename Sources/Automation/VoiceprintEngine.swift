import AVFoundation
import CoreML
import CryptoKit
import Darwin
import Foundation

enum VoiceModels {
    static let directory = Voiceprint.root.appendingPathComponent("Models/speaker-diarization")
    static let revision = "7eab74f3463c736418d0eb10296261ae581146c9"
    static let manifest = [
        "NOTICE.md": "d8e53d399c5345cabc4763732ba096e7e18ff42c861d57b73edb73b0c9ce9356",
        "FBank.mlmodelc/weights/weight.bin": "9e83fdd3ea78064b078069e4d9141603c61c47a27fd19e7e3142ff7476f8db36",
        "FBank.mlmodelc/metadata.json": "2623785f5d186893b82d01e84aa33a7704ef763c3309e02055f22dc9d871ce9a",
        "FBank.mlmodelc/model.mil": "27aaeb21569e81bdbe2eef87789f50a37cfea800039bd134448a9417de2f30ed",
        "FBank.mlmodelc/coremldata.bin": "57ac436bb0671cbb5527a339134d695f752eb77f7a18966b93c6835335595759",
        "FBank.mlmodelc/analytics/coremldata.bin": "0e8bd3a8b82ac123580989f490e4d9245127c535857630b543311268accc3f0a",
        "Embedding.mlmodelc/weights/weight.bin": "99356b2985b8d43880a657024d941d450b38820451ccff903f76ed4e52d1868b",
        "Embedding.mlmodelc/metadata.json": "1854371eb6b438fb8aeac96afb45c999af7902581c06afdfcd7ff3cb1ce66be5",
        "Embedding.mlmodelc/model.mil": "22fa958aef72a561c21f874a07cbdcd30fdf40ee961c0bc2fb67c119273b46d3",
        "Embedding.mlmodelc/coremldata.bin": "4a705bac27d151d9642f37609296042a15602a42253039e0921dc9e75da7e004",
        "Embedding.mlmodelc/analytics/coremldata.bin": "8d6706436639b53830b4dbe8aaf9c9a843f7f582d63e16f3cb8bb7c6ccd58682"
    ]

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func available(in dir: URL) -> Bool {
        manifest.keys.allSatisfy {
            ($0 == "NOTICE.md" && dir != directory) ||
                FileManager.default.isReadableFile(atPath: dir.appendingPathComponent($0).path)
        }
    }

    static func setup(in dir: URL) throws {
        let fm = FileManager.default
        let staging = dir.deletingLastPathComponent().appendingPathComponent(".voice-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let base = "https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/\(revision)/"
        for (path, digest) in manifest.sorted(by: { $0.key < $1.key }) {
            let data = try Data(contentsOf: URL(string: base + path)!)
            guard hash(data) == digest else { throw VoiceError("SHA-256 mismatch for \(path).") }
            let file = staging.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        var flags = UInt32(RENAME_EXCL)
        if fm.fileExists(atPath: dir.path) {
            let info = try fm.attributesOfItem(atPath: dir.path)
            guard info[.type] as? FileAttributeType == .typeDirectory,
                  try fm.subpathsOfDirectory(atPath: dir.path).allSatisfy({ path in
                      manifest[path] != nil || manifest.keys.contains { $0.hasPrefix(path + "/") }
                  }) else { throw VoiceError("Refusing to replace an unrelated model directory.") }
            flags = UInt32(RENAME_SWAP)
        }
        guard renamex_np(staging.path, dir.path, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

/// One decoder per recording. Read at most one ten-second model piece into memory at a time.
final class VoiceAudio {
    private let file: AVAudioFile
    private let buffer: AVAudioPCMBuffer
    private let converter: AVAudioConverter?
    private let rate: Double

    init(url: URL) throws {
        file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        rate = format.sampleRate
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65536),
              let mono = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1) else {
            throw VoiceError("Invalid recording format.")
        }
        self.buffer = buffer
        if rate == 16000 && format.channelCount == 1 {
            converter = nil
        } else {
            guard let resampler = AVAudioConverter(from: format, to: mono) else {
                throw VoiceError("Unsupported recording format.")
            }
            resampler.downmix = true
            converter = resampler
        }
    }

    func bounds(start: Double, end: Double) throws -> Range<Int> {
        func frame(_ seconds: Double) -> Int {
            Int(min(max(0, seconds * 16000), Double(file.length) * 16000 / rate).rounded())
        }
        guard start.isFinite, end.isFinite else { throw VoiceError("Invalid audio span.") }
        let a = frame(start), b = frame(end)
        guard b > a else { throw VoiceError("Empty audio span.") }
        return a..<b
    }

    func samples(_ span: Range<Int>) throws -> [Float] {
        func source(_ frame: Int) -> Int64 { min(file.length, Int64((Double(frame) * rate / 16000).rounded())) }
        file.framePosition = source(span.lowerBound)
        var remaining = source(span.upperBound) - file.framePosition
        guard remaining > 0 else { throw VoiceError("Empty source span.") }
        func read(_ requested: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
            try file.read(into: buffer, frameCount: min(requested, buffer.frameCapacity, AVAudioFrameCount(remaining)))
            guard buffer.frameLength > 0 else { throw VoiceError("Unexpected end of audio.") }
            remaining -= Int64(buffer.frameLength)
            return buffer
        }
        var result: [Float] = []
        result.reserveCapacity(span.count)
        if let converter {
            converter.reset()
            guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 8192) else {
                throw VoiceError("Cannot allocate conversion buffer.")
            }
            while true {
                var error: NSError?
                var readError: Error?
                let before = remaining
                let status = converter.convert(to: output, error: &error) { count, status in
                    guard remaining > 0 else { status.pointee = .endOfStream; return nil }
                    do {
                        status.pointee = .haveData
                        return try read(count)
                    } catch {
                        readError = error
                        status.pointee = .endOfStream
                        return nil
                    }
                }
                if let readError { throw readError }
                if let error { throw error }
                guard status != .error else { throw VoiceError("Audio conversion failed.") }
                // Drain the converter, trimming any filter padding outside the requested span.
                let count = min(Int(output.frameLength), span.count - result.count)
                result.append(contentsOf: UnsafeBufferPointer(start: output.floatChannelData![0], count: count))
                if status == .endOfStream {
                    guard remaining == 0, !result.isEmpty else { throw VoiceError("Incomplete audio conversion.") }
                    return result
                }
                guard remaining < before || output.frameLength > 0 else { throw VoiceError("Audio conversion stalled.") }
            }
        }
        while remaining > 0 {
            let chunk = try read(buffer.frameCapacity)
            result.append(contentsOf: UnsafeBufferPointer(start: chunk.floatChannelData![0], count: Int(chunk.frameLength)))
        }
        return result
    }
}

final class VoiceprintEngine {
    private let bank: MLModel
    private let encoder: MLModel
    private let audio: MLMultiArray
    private let weights: MLMultiArray
    private let input: MLDictionaryFeatureProvider
    private static let size = 160_000

    init(models: URL) throws {
        guard VoiceModels.available(in: models) else { throw VoiceError("Missing models. Run --voice-setup.") }
        func load(_ name: String, _ units: MLComputeUnits) throws -> MLModel {
            let config = MLModelConfiguration()
            config.computeUnits = units
            return try MLModel(contentsOf: models.appendingPathComponent(name + ".mlmodelc"), configuration: config)
        }
        bank = try load("FBank", .cpuOnly)
        encoder = try load("Embedding", .cpuAndNeuralEngine)
        audio = try MLMultiArray(shape: [1, 1, 160000], dataType: .float32)
        weights = try MLMultiArray(shape: [1, 589], dataType: .float32)
        guard audio.strides.last == 1, weights.strides.last == 1 else { throw VoiceError("Invalid input layout.") }
        weights.dataPointer.assumingMemoryBound(to: Float.self).update(repeating: 1, count: 589)
        input = try MLDictionaryFeatureProvider(dictionary: ["audio": audio])
    }

    private func accumulate(_ samples: [Float], into sum: inout [Float]) throws {
        let dst = audio.dataPointer.assumingMemoryBound(to: Float.self)
        samples.withUnsafeBufferPointer { src in
            for j in stride(from: 0, to: Self.size, by: src.count) {
                (dst + j).update(from: src.baseAddress!, count: min(Self.size - j, src.count))
            }
        }
        guard let features = try bank.prediction(from: input).featureValue(for: "fbank_features")?.multiArrayValue,
              features.shape == [1, 1, 80, 998], features.dataType == .float32 else {
            throw VoiceError("Invalid FBank output.")
        }
        let request = try MLDictionaryFeatureProvider(dictionary: ["fbank_features": features, "weights": weights])
        guard let vector = try encoder.prediction(from: request).featureValue(for: "embedding")?.multiArrayValue,
              vector.shape == [1, 256], vector.dataType == .float32 else { throw VoiceError("Invalid embedding.") }
        let ptr = vector.dataPointer.assumingMemoryBound(to: Float.self)
        let step = vector.strides[1].intValue
        for j in sum.indices { sum[j] += ptr[j * step] }
    }

    func analyze(_ source: VoiceAudio, start: Double, end: Double) throws -> (ratio: Double, vector: [Float]?) {
        let span = try source.bounds(start: start, end: end)
        let pieces = (span.count + Self.size - 1) / Self.size
        func piece(_ i: Int) -> Range<Int> {
            let a = span.lowerBound + i * span.count / pieces
            return a..<(span.lowerBound + (i + 1) * span.count / pieces)
        }
        var activity = VoiceActivity()
        // Re-read long spans after the activity gate to keep memory independent of turn length.
        var first = [Float]()
        for i in 0..<pieces {
            try autoreleasepool {
                let samples = try source.samples(piece(i))
                activity.add(samples)
                if pieces == 1 { first = samples }
            }
        }
        let ratio = activity.ratio
        guard ratio >= 0.35 else { return (ratio, nil) }
        var sum = [Float](repeating: 0, count: 256)
        for i in 0..<pieces {
            try autoreleasepool {
                let samples = pieces == 1 ? first : try source.samples(piece(i))
                try accumulate(samples, into: &sum)
            }
        }
        return (ratio, try Voiceprint.unit(sum.map { $0 / Float(pieces) }))
    }
}

struct VoiceActivity {
    private var power = 0.0
    private var count = 0
    private var frames = 0
    private var active = 0

    mutating func add(_ samples: [Float]) {
        for sample in samples {
            power += Double(sample) * Double(sample)
            count += 1
            if count == 320 {
                if power > 0.00001 * 320 { active += 1 }
                frames += 1
                count = 0
                power = 0
            }
        }
    }

    var ratio: Double { frames == 0 ? 0 : Double(active) / Double(frames) }
}
