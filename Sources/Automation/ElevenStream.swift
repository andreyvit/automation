import AutomationShared
import Foundation

/// One Scribe v3 Live recording. Only the serial queue touches mutable state.
final class ElevenStream: @unchecked Sendable {
    private static let session = URLSession(configuration: .ephemeral)
    private static let frameBytes = 3_200 // 100 ms, mono PCM16 at 16 kHz
    private static let segmentBytes = 25 * 32_000
    private let queue: DispatchQueue
    private let request: URLRequest
    private let terms: [String]
    private let timeout: TimeInterval
    private let timing: VoiceTiming?
    private let onCaption: ((String) -> Void)?
    private let makeSocket: (URLRequest) -> FunctionSocket
    private var completion: ((Result<String, Error>) -> Void)?

    private enum Phase { case opening, updating, streaming, segment, final }
    private var phase = Phase.opening
    private var socket: FunctionSocket?
    private var sending = false
    private var retried = false
    private var audio = Data()
    private var offset = 0
    private var segmentStart = 0
    private var segments: [String] = []
    private var stabilizer = CaptionStabilizer()
    private var finishDeadline: DispatchTime?
    private var watchdog: DispatchSourceTimer?

    convenience init(apiKey: String, terms: [String], timing: VoiceTiming? = nil,
                     onCaption: ((String) -> Void)? = nil,
                     completion: @escaping (Result<String, Error>) -> Void) {
        self.init(apiKey: apiKey, terms: terms, timeout: 30, timing: timing,
                  onCaption: onCaption, makeSocket: { Self.session.webSocketTask(with: $0) }, completion: completion)
    }

    init(apiKey: String, terms: [String], timeout: TimeInterval, timing: VoiceTiming? = nil,
         queue: DispatchQueue = DispatchQueue(label: "Automation.ElevenStream", qos: .userInitiated),
         onCaption: ((String) -> Void)? = nil,
         makeSocket: @escaping (URLRequest) -> FunctionSocket,
         completion: @escaping (Result<String, Error>) -> Void) {
        var url = URLComponents(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!
        url.queryItems = [URLQueryItem(name: "model_id", value: "scribe_v3_live"),
                          URLQueryItem(name: "audio_format", value: "pcm_16000"),
                          URLQueryItem(name: "language_code", value: "en"),
                          URLQueryItem(name: "no_verbatim", value: "true"),
                          URLQueryItem(name: "commit_strategy", value: "manual")]
        var request = URLRequest(url: url.url!)
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        self.request = request
        self.queue = queue
        self.timeout = timeout
        self.timing = timing
        self.onCaption = onCaption
        self.makeSocket = makeSocket
        self.completion = completion

        var keyterms: [String] = []
        var remaining = 1_000
        for term in terms {
            let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
            let count = term.unicodeScalars.count
            guard count > 0, count <= remaining else { continue }
            keyterms.append(term)
            remaining -= count
            if keyterms.count == 100 || remaining == 0 { break }
        }
        self.terms = keyterms
    }

    func start() {
        queue.async { [self] in
            guard completion != nil, socket == nil else { return }
            connect()
        }
    }

    func append(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        queue.async { [self] in
            guard completion != nil, finishDeadline == nil else { return }
            guard pcm.count <= 600 * 32_000 - audio.count else { return fail(.tooLong) }
            audio.append(pcm)
            pump()
        }
    }

    func cancel() {
        queue.async { self.complete(.failure(CancellationError())) }
    }

    func finish() {
        queue.async { [self] in
            guard completion != nil, finishDeadline == nil else { return }
            guard !audio.isEmpty else { return complete(.success("")) }
            guard audio.count.isMultiple(of: 2) else { return fail(.invalidAudio) }
            timing?.mark("eleven finish queued ms=" + String((audio.count - offset) / 32))
            finishDeadline = .now() + timeout
            if socket == nil { connect() }
            armWatchdog()
            pump()
        }
    }

    private func connect() {
        phase = .opening
        sending = false
        offset = 0
        stabilizer.reset()
        let task = makeSocket(request)
        socket = task
        // Retain the stream through the deadline even if the caller releases it on stop.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [self] in
            guard socket === task else { return }
            disconnected(URLError(.timedOut), task)
        }
        watchdog = timer
        armWatchdog()
        timer.activate()
        timing?.mark(retried ? "eleven reconnect" : "eleven connect")
        task.resume()
        receive(task)
    }

    private func armWatchdog() {
        let limit: TimeInterval = phase == .segment || phase == .final ? timeout : 10
        watchdog?.schedule(deadline: min(.now() + limit, finishDeadline ?? .distantFuture))
    }

    private func receive(_ task: FunctionSocket) {
        task.receive { [weak self] result in
            self?.queue.async { [weak self] in
                guard let self, self.socket === task else { return }
                switch result {
                case .failure(let error): disconnected(error, task)
                case .success(let message):
                    handle(message)
                    if socket === task { receive(task) }
                }
            }
        }
    }

    private struct Event: Decodable {
        let message_type: String
        let text: String?
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        let data: Data
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let bytes): data = bytes
        @unknown default: return fail(.invalidResponse)
        }
        guard let event = try? JSONDecoder().decode(Event.self, from: data) else {
            return fail(.invalidResponse)
        }
        switch event.message_type {
        case "session_started" where phase == .opening:
            if !terms.isEmpty {
                phase = .updating
                return send(["message_type": "update_keyterms", "keyterms": terms])
            }
            ready()
        case "keyterms_updated", "keyterms_update_rejected":
            guard phase == .updating else { return }
            // A rejected vocabulary leaves the session usable. Never log the server detail.
            if event.message_type == "keyterms_update_rejected" { timing?.mark("eleven keyterms rejected") }
            ready()
        case "committed_transcript":
            guard phase == .streaming || phase == .segment || phase == .final,
                  let text = event.text?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return fail(.invalidResponse)
            }
            if !text.isEmpty { segments.append(text) }
            stabilizer.reset()
            if phase == .final {
                timing?.mark("eleven response")
                return complete(.success(segments.joined(separator: " ")))
            }
            // Also keep unsolicited server commits received while still streaming.
            onCaption?(segments.joined(separator: " "))
            segmentStart = offset
            phase = .streaming
            pump()
        case "partial_transcript":
            guard let onCaption, phase == .streaming || phase == .segment,
                  let text = event.text?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            // Each update replaces the uncommitted tail. Only commits enter the final result.
            let display = stabilizer.update(text)
            onCaption((display.isEmpty ? segments : segments + [display]).joined(separator: " "))
        case "committed_transcript_with_timestamps", "warning": break
        default: fail(.rejected)
        }
    }

    private func ready() {
        timing?.mark("eleven ready")
        phase = .streaming
        pump()
    }

    private func pump() {
        guard phase == .streaming, !sending else { return }
        let remaining = audio.count - offset
        let finishing = finishDeadline != nil
        guard finishing || remaining >= Self.frameBytes else { return armWatchdog() }

        // Scribe auto-commits around 36 s, with no way to identify which commit a
        // response belongs to. Commit sooner and wait for each reply in order.
        // Keep a second for the next segment so a nearby stop won't cut off a word.
        let count = min(remaining, Self.frameBytes)
        let atBoundary = offset - segmentStart + count == Self.segmentBytes
        let split = atBoundary && remaining - count >= 32_000
        if atBoundary && !split && !finishing { return armWatchdog() }

        let frame = audio.subdata(in: offset..<(offset + count))
        offset += count
        if finishing && offset == audio.count {
            phase = .final
            timing?.mark("eleven commit")
        } else if split {
            phase = .segment
        }
        // An empty commit is valid when the last full frame already went out.
        send(["message_type": "input_audio_chunk", "audio_base_64": frame.base64EncodedString(),
              "sample_rate": 16_000, "commit": phase != .streaming])
    }

    private func send(_ payload: [String: Any]) {
        guard let task = socket, let data = try? JSONSerialization.data(withJSONObject: payload) else {
            return fail(.invalidAudio)
        }
        sending = true
        armWatchdog()
        task.send(.string(String(decoding: data, as: UTF8.self))) { [weak self] error in
            self?.queue.async { [weak self] in
                guard let self, self.socket === task else { return }
                if let error { return disconnected(error, task) }
                sending = false
                pump()
            }
        }
    }

    private func disconnected(_ error: Error, _ task: FunctionSocket) {
        let status = (task.response as? HTTPURLResponse)?.statusCode
        if let status, (400..<500).contains(status), status != 408 { return fail(.http(status)) }
        let code = (error as? URLError)?.code
        let transient = status == 408 || (status ?? 0) >= 500 || task.closeCode == .goingAway ||
            task.closeCode == .abnormalClosure || task.closeCode == .internalServerError ||
            (error as NSError).domain == NSPOSIXErrorDomain || code == .timedOut ||
            code == .networkConnectionLost || code == .cannotConnectToHost ||
            code == .cannotFindHost || code == .dnsLookupFailed || code == .notConnectedToInternet
        // Never replay a segment that may already have been committed.
        if transient, !retried, segmentStart == 0, phase != .segment, phase != .final,
           DispatchTime.now() < (finishDeadline ?? .distantFuture) {
            retried = true
            close()
            connect()
        } else {
            fail(code == .timedOut ? .timeout : .disconnected)
        }
    }

    private func close() {
        watchdog?.cancel()
        watchdog = nil
        socket?.cancel()
        socket = nil
    }

    private func fail(_ error: Failure) { complete(.failure(error)) }

    private func complete(_ result: Result<String, Error>) {
        guard let completion else { return }
        self.completion = nil
        close()
        audio = Data()
        segments = []
        completion(result)
    }

    private enum Failure: LocalizedError {
        case tooLong, invalidAudio, invalidResponse, rejected, http(Int), disconnected, timeout

        var errorDescription: String? {
            switch self {
            case .tooLong: return "ElevenLabs recordings are limited to ten minutes."
            case .invalidAudio: return "Invalid PCM audio."
            case .invalidResponse: return "Invalid ElevenLabs response."
            case .rejected: return "ElevenLabs rejected the recording."
            case .http(let status): return "ElevenLabs returned HTTP \(status)."
            case .disconnected: return "ElevenLabs disconnected before returning a transcript."
            case .timeout: return "ElevenLabs timed out."
            }
        }
    }
}
