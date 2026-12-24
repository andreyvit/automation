import Foundation

protocol FunctionSocket: AnyObject, Sendable {
    var response: URLResponse? { get }
    var closeCode: URLSessionWebSocketTask.CloseCode { get }
    func resume()
    func cancel()
    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void)
    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)
}

extension URLSessionWebSocketTask: FunctionSocket {}

/// One recording. All state changes, including socket callbacks, run on the same queue.
final class FunctionStream: @unchecked Sendable {
    private static let session = URLSession(configuration: .ephemeral)
    private static let frameBytes = 3_200 // 100 ms of mono PCM16 at 16 kHz
    private static let maxBytes = 600 * 32_000 // Function's ten-minute limit
    private let queue: DispatchQueue
    private let request: URLRequest
    private let terms: [String]
    private let makeSocket: (URLRequest) -> FunctionSocket
    private let timing: VoiceTiming?
    private let mode: String
    private let timeout: TimeInterval
    private var completion: ((Result<String, Error>) -> Void)?

    private enum Phase { case opening, updating, streaming, committing }
    private var phase = Phase.opening
    private var socket: FunctionSocket?
    private var retried = false
    private var sending = false
    private var audio = Data()
    private var offset = 0
    private var finishDeadline: DispatchTime?
    private var watchdog: DispatchSourceTimer?

    convenience init(apiKey: String, model: String, terms: [String], timing: VoiceTiming? = nil, autoLanguage: Bool = false,
                     completion: @escaping (Result<String, Error>) -> Void) {
        self.init(apiKey: apiKey, model: model, terms: terms, timeout: 30, timing: timing, autoLanguage: autoLanguage,
                  makeSocket: { Self.session.webSocketTask(with: $0) }, completion: completion)
    }

    init(apiKey: String, model: String, terms: [String], timeout: TimeInterval, timing: VoiceTiming? = nil, autoLanguage: Bool = false,
         queue: DispatchQueue = DispatchQueue(label: "Automation.FunctionStream", qos: .userInitiated),
         makeSocket: @escaping (URLRequest) -> FunctionSocket,
         completion: @escaping (Result<String, Error>) -> Void) {
        var url = URLComponents(string: "wss://functionvoice.ai/api/v1/audio/transcriptions")!
        url.queryItems = [URLQueryItem(name: "model", value: model),
                          URLQueryItem(name: "language", value: "en"),
                          URLQueryItem(name: "sample_rate", value: "16000")]
        if autoLanguage { url.queryItems?.removeAll { $0.name == "language" } }
        var request = URLRequest(url: url.url!)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        self.timing = timing
        self.mode = model.contains("transcribe") ? "raw" : "polish"
        self.request = request
        self.terms = terms
        self.queue = queue
        self.timeout = timeout
        self.makeSocket = makeSocket
        self.completion = completion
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
            guard pcm.count <= Self.maxBytes - audio.count else { return fail(.tooLong) }
            audio.append(pcm)
            pump()
        }
    }

    func finish() {
        queue.async { [self] in
            guard completion != nil, finishDeadline == nil else { return }
            guard !audio.isEmpty else { return complete(.success("")) }
            guard audio.count.isMultiple(of: 2) else { return fail(.invalidAudio) }
            timing?.mark(mode + " finish queued ms=" + String((audio.count - offset) / 32))
            let deadline = DispatchTime.now() + timeout
            finishDeadline = deadline
            if socket == nil { connect() }
            watchdog?.schedule(deadline: min(.now() + 10, deadline))
            pump()
        }
    }

    func cancel() {
        queue.async { self.complete(.failure(CancellationError())) }
    }

    private func connect() {
        phase = .opening
        offset = 0
        sending = false
        let task = makeSocket(request)
        socket = task
        // Keep the stream alive through completion, even if the caller releases it on stop.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [self] in
            guard socket === task else { return }
            if let finishDeadline, .now() >= finishDeadline { return fail(.timeout) }
            disconnected(URLError(.timedOut), task)
        }
        watchdog = timer
        timer.schedule(deadline: min(.now() + 10, finishDeadline ?? .distantFuture))
        timer.activate()
        timing?.mark(mode + (retried ? " reconnect" : " connect"))
        task.resume()
        receive(task)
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
        let type: String
        let text: String?
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        let data: Data
        switch message {
        case .data(let bytes): data = bytes
        case .string(let text): data = Data(text.utf8)
        @unknown default: return fail(.invalidResponse)
        }
        guard let event = try? JSONDecoder().decode(Event.self, from: data) else {
            return fail(.invalidResponse)
        }
        switch event.type {
        case "session.created" where phase == .opening:
            // Keep user vocabulary out of the URL. Skip this round trip without hints.
            if terms.isEmpty {
                timing?.mark(mode + " ready")
                phase = .streaming
                pump()
            } else {
                let update: [String: Any] = ["type": "session.update", "session": ["keyterms": terms]]
                guard let data = try? JSONSerialization.data(withJSONObject: update) else {
                    return fail(.rejected)
                }
                phase = .updating
                send(.string(String(decoding: data, as: UTF8.self)))
            }
        case "session.updated" where phase == .updating:
            timing?.mark(mode + " ready")
            phase = .streaming
            pump()
        case "input_audio_buffer.committed":
            timing?.mark(mode + " acknowledged")
        case "transcript.text.done":
            timing?.mark(mode + " response")
            guard phase == .committing, let text = event.text else { return fail(.invalidResponse) }
            complete(.success(text))
        case "error": fail(.rejected)
        default: break
        }
    }

    // Only one write in flight. The cursor resets on reconnect, including a partial last frame.
    private func pump() {
        guard phase == .streaming, !sending else { return }
        let remaining = audio.count - offset
        if remaining >= Self.frameBytes || (finishDeadline != nil && remaining > 0) {
            let end = offset + min(remaining, Self.frameBytes)
            let frame = audio.subdata(in: offset..<end)
            offset = end
            send(.data(frame))
        } else if finishDeadline != nil {
            // From here on, even a failed send could mean Function received the commit.
            timing?.mark(mode + " commit")
            phase = .committing
            audio = Data()
            send(.string(#"{"type":"input_audio_buffer.commit"}"#))
        } else {
            watchdog?.schedule(deadline: .now() + 20)
        }
    }

    private func send(_ message: URLSessionWebSocketTask.Message) {
        guard let task = socket else { return }
        sending = true
        if phase != .committing {
            watchdog?.schedule(deadline: min(.now() + 10, finishDeadline ?? .distantFuture))
        } else if let finishDeadline {
            watchdog?.schedule(deadline: finishDeadline)
        }
        task.send(message) { [weak self] error in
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
        if let status, status >= 400 && status < 500 && status != 408 {
            return fail(.http(status))
        }
        let transient: Bool
        switch task.closeCode {
        case .goingAway, .abnormalClosure, .internalServerError:
            transient = true
        case .invalid:
            let code = (error as? URLError)?.code
            transient = status == 408 || (status ?? 0) >= 500 ||
                (error as NSError).domain == NSPOSIXErrorDomain ||
                code == .timedOut || code == .networkConnectionLost || code == .cannotConnectToHost ||
                code == .cannotFindHost || code == .dnsLookupFailed || code == .notConnectedToInternet
        default:
            transient = false
        }
        if transient, !retried, phase != .committing {
            retried = true
            close()
            connect()
        } else {
            fail((error as? URLError)?.code == .timedOut ? .timeout : .disconnected)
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
        completion(result)
    }

    // Never propagate a server payload, URL or underlying request to caller logs.
    private enum Failure: LocalizedError {
        case tooLong, invalidAudio, invalidResponse, rejected, http(Int), disconnected, timeout

        var errorDescription: String? {
            switch self {
            case .tooLong: return "Function recordings are limited to ten minutes."
            case .invalidAudio: return "Incomplete PCM sample."
            case .invalidResponse: return "Invalid Function response."
            case .rejected: return "Function rejected the recording."
            case .http(let status): return "Function returned HTTP \(status)."
            case .disconnected: return "Function disconnected before returning a transcript."
            case .timeout: return "Function timed out."
            }
        }
    }
}
