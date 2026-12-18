import Foundation

/// Aqua accepts a completed audio file. Keep PCM in memory until the mic drains.
final class AquaDictation: VoiceStream, @unchecked Sendable {
    enum Mode: Sendable {
        case polished
        case raw([String])

        var label: String {
            switch self {
            case .polished: "aqua"
            case .raw: "avalon"
            }
        }
    }

    private let mode: Mode
    private let queue = DispatchQueue(label: "Automation.AquaDictation", qos: .userInitiated)
    private let key: String
    private let autoLanguage: Bool
    private let timing: VoiceTiming
    private let session: URLSession
    private static let shared = URLSession(configuration: .ephemeral)
    private var pcm = Data()
    private var task: URLSessionDataTask?
    private var completion: ((Result<String, Error>) -> Void)?

    init(key: String, autoLanguage: Bool, timing: VoiceTiming, mode: Mode = .polished, session: URLSession = shared,
         completion: @escaping (Result<String, Error>) -> Void) {
        self.mode = mode
        self.key = key
        self.autoLanguage = autoLanguage
        self.timing = timing
        self.session = session
        self.completion = completion
    }

    func start() {}

    func append(_ bytes: Data) {
        queue.async {
            guard self.completion != nil, self.task == nil else { return }
            self.pcm.append(bytes)
        }
    }

    func finish() {
        queue.async {
            guard self.completion != nil, self.task == nil else { return }
            guard !self.pcm.isEmpty else { return self.complete(.success("")) }
            self.timing.mark(self.mode.label + " upload")
            let request = Self.request(key: self.key, pcm: self.pcm, autoLanguage: self.autoLanguage, mode: self.mode)
            self.pcm = Data()
            let task = self.session.dataTask(with: request) { data, response, error in
                self.queue.async {
                    guard self.completion != nil else { return }
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    self.timing.mark(self.mode.label + " response HTTP " + String(status))
                    self.complete(Result {
                        if let error { throw error }
                        guard (200..<300).contains(status), let data else { throw URLError(.badServerResponse) }
                        return try Self.decode(data)
                    })
                }
            }
            self.task = task
            task.resume()
        }
    }

    func cancel() {
        queue.async {
            self.completion = nil
            self.pcm = Data()
            self.task?.cancel()
            self.task = nil
        }
    }

    private func complete(_ result: Result<String, Error>) {
        let callback = completion
        completion = nil
        task = nil
        callback?(result)
    }

    static func decode(_ data: Data) throws -> String {
        struct Reply: Decodable { let text: String }
        return try JSONDecoder().decode(Reply.self, from: data).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func request(key: String, pcm: Data, autoLanguage: Bool, mode: Mode = .polished) -> URLRequest {
        let boundary = UUID().uuidString
        let path: String
        let field: String
        switch mode {
        case .polished: (path, field) = ("dictations", "audio")
        case .raw: (path, field) = ("audio/transcriptions", "file")
        }
        var request = URLRequest(url: URL(string: "https://api.aquavoice.com/v1/" + path)!, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        var body = Data()
        func write(_ string: String) { body.append(contentsOf: string.utf8) }
        func integer<T: FixedWidthInteger>(_ number: T) {
            withUnsafeBytes(of: number.littleEndian) { body.append(contentsOf: $0) }
        }
        write("--\(boundary)\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\n")
        write(autoLanguage ? "auto" : "en")
        if case .raw(let terms) = mode {
            write("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\navalon-2")
            if !terms.isEmpty {
                write("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"prompt\"\r\n\r\n")
                write(terms.joined(separator: ", "))
            }
        }
        write("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"; filename=\"voice.wav\"\r\n")
        write("Content-Type: audio/wav\r\n\r\n")
        // VoiceCapture delivers little-endian signed 16-bit mono at 16 kHz.
        write("RIFF")
        integer(UInt32(36 + pcm.count))
        write("WAVEfmt ")
        integer(UInt32(16))
        integer(UInt16(1))
        integer(UInt16(1))
        integer(UInt32(16000))
        integer(UInt32(32000))
        integer(UInt16(2))
        integer(UInt16(16))
        write("data")
        integer(UInt32(pcm.count))
        body.append(pcm)
        write("\r\n--\(boundary)--\r\n")
        request.httpBody = body
        return request
    }
}
