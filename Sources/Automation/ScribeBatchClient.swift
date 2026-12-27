import Foundation

struct ScribeBatchResponse: Codable, Sendable {
    let text: String
    let languageCode: String?
    let words: [ScribeWord]

    enum CodingKeys: String, CodingKey {
        case text, words
        case languageCode = "language_code"
    }
}

struct ScribeWord: Codable, Equatable, Sendable {
    let text: String
    let type: String
    let start: Double?
    let end: Double?
    let speakerId: String?

    enum CodingKeys: String, CodingKey {
        case text, type, start, end
        case speakerId = "speaker_id"
    }
}

struct ScribeBatchClient: Sendable {
    private let session: URLSession
    private let readKey: @Sendable () -> String?
    private let readKeyterms: @Sendable () -> [String]

    init(
        session: URLSession? = nil,
        readKey: @escaping @Sendable () -> String? = { VoiceProvider.elevenLabs.readKey() },
        readKeyterms: @escaping @Sendable () -> [String] = { ScribeBatchClient.loadDefaultKeyterms() }
    ) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1800
        config.timeoutIntervalForResource = 1800
        self.session = session ?? URLSession(configuration: config)
        self.readKey = readKey
        self.readKeyterms = readKeyterms
    }

    static func loadDefaultKeyterms(
        in directory: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".secrets/Automation")
    ) -> [String] {
        let files = ["RussianMessengerDictionary.json", "Dictionary.json"]
        let raw = files.flatMap { file -> [String] in
            guard let data = try? Data(contentsOf: directory.appending(path: file)) else { return [] }
            return (try? JSONDecoder().decode([String].self, from: data)) ?? []
        }
        return sanitizeKeyterms(raw)
    }

    /// ElevenLabs Scribe batch accepts up to 1,000 keyterms, each <= 50 characters and <= 5 words.
    static func sanitizeKeyterms(_ terms: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in terms {
            let trimmed = raw
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 50 else { continue }
            let words = trimmed.split(whereSeparator: \.isWhitespace)
            guard !words.isEmpty, words.count <= 5 else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
                if result.count >= 1000 { break }
            }
        }
        return result
    }

    func transcribe(file: URL, diarize: Bool) async throws -> ScribeBatchResponse {
        guard let key = readKey() else { throw Failure("Missing ~/.secrets/ElevenLabs.key") }
        let boundary = UUID().uuidString
        let body = FileManager.default.temporaryDirectory.appendingPathComponent("scribe-\(boundary)")
        defer { try? FileManager.default.removeItem(at: body) }
        try Self.writeMultipart(file: file, diarize: diarize, keyterms: readKeyterms(), boundary: boundary, to: body)

        var request = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        for attempt in 1...3 {
            do {
                let (data, response) = try await session.upload(for: request, fromFile: body, delegate: NoRedirects.shared)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                if (200...299).contains(http.statusCode) {
                    return try JSONDecoder().decode(ScribeBatchResponse.self, from: data)
                }
                if attempt == 3 || !(500...599).contains(http.statusCode) {
                    throw Failure("Scribe returned HTTP \(http.statusCode)")
                }
            } catch let error as URLError where attempt < 3 && [
                .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                .networkConnectionLost, .notConnectedToInternet
            ].contains(error.code) {
                // Reuse the same multipart file after a transient network failure.
            }
            try await Task.sleep(for: .seconds(attempt))
        }
        throw URLError(.badServerResponse)
    }

    static func writeMultipart(file: URL, diarize: Bool, keyterms: [String] = [], boundary: String, to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw Failure("Cannot create Scribe upload file") }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        func write(_ string: String) throws { try output.write(contentsOf: Data(string.utf8)) }
        for (name, value) in [
            ("model_id", "scribe_v3"), ("no_verbatim", "true"), ("tag_audio_events", "false"),
            ("timestamps_granularity", "word"), ("use_multi_channel", "false"), ("diarize", String(diarize))
        ] {
            try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        for term in sanitizeKeyterms(keyterms) {
            try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"keyterms\"\r\n\r\n\(term)\r\n")
        }

        let pcm = file.pathExtension == "pcm"
        let format = pcm ? "wav" : "flac"
        try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.\(format)\"\r\n")
        try write("Content-Type: audio/\(format)\r\n\r\n")
        if pcm {
            // Unfinalized recordings are raw mono 16 kHz Int16. Wrap them in WAV during the copy.
            let size = try input.seekToEnd()
            guard size <= UInt32.max - 36 else { throw Failure("PCM track exceeds the WAV size limit") }
            try input.seek(toOffset: 0)
            func writeLE<T: FixedWidthInteger>(_ value: T) throws {
                try withUnsafeBytes(of: value.littleEndian) { try output.write(contentsOf: $0) }
            }
            try write("RIFF")
            try writeLE(UInt32(size) + 36)
            try write("WAVEfmt ")
            try writeLE(UInt32(16)) // fmt chunk size
            try writeLE(UInt16(1))  // PCM
            try writeLE(UInt16(1))  // mono
            try writeLE(UInt32(16000))
            try writeLE(UInt32(32000))
            try writeLE(UInt16(2))  // bytes per frame
            try writeLE(UInt16(16)) // bits per sample
            try write("data")
            try writeLE(UInt32(size))
        }
        while true {
            try Task.checkCancellation()
            let copied = try autoreleasepool {
                guard let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty else { return false }
                try output.write(contentsOf: chunk)
                return true
            }
            if !copied { break }
        }
        try write("\r\n--\(boundary)--\r\n")
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
