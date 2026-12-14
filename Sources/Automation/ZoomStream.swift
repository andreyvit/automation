import Foundation

/// A single Zoom Scribe Live session. All socket and capture callbacks are serialized.
final class ZoomStream: VoiceStream, @unchecked Sendable {
    private static let session = URLSession(configuration: .ephemeral)
    private static let frameBytes = 3_200 // 100 ms of 16 kHz mono PCM16
    private let queue: DispatchQueue
    private let request: URLRequest
    private let update: String
    private let timing: VoiceTiming
    private let timeout: TimeInterval
    private let makeSocket: (URLRequest) -> FunctionSocket
    private var completion: ((Result<String, Error>) -> Void)?

    private enum Phase { case opening, streaming, closing }
    private var phase = Phase.opening
    private var socket: FunctionSocket?
    private var sending = false
    private var retried = false
    private var audio = Data()
    private var offset = 0
    private var raw = [String]()
    private let onCaption: ((String) -> Void)?
    private var partials: [(id: String, text: String)] = []
    private var finishedItems = Set<String>()
    private var finishDeadline: DispatchTime?
    private var watchdog: DispatchSourceTimer?

    convenience init(apiKey: String? = nil, terms: [String], timing: VoiceTiming,
                     onCaption: ((String) -> Void)? = nil,
                     completion: @escaping (Result<String, Error>) -> Void) {
        self.init(apiKey: apiKey, terms: terms, timing: timing,
                  timeout: 30, onCaption: onCaption, makeSocket: { Self.session.webSocketTask(with: $0) }, completion: completion)
    }

    init(apiKey: String?, terms: [String], timing: VoiceTiming,
         timeout: TimeInterval, queue: DispatchQueue = DispatchQueue(label: "Automation.ZoomStream", qos: .userInitiated),
         onCaption: ((String) -> Void)? = nil, makeSocket: @escaping (URLRequest) -> FunctionSocket,
         completion: @escaping (Result<String, Error>) -> Void) {
        var request = URLRequest(url: URL(string: "wss://api.zoom.us/v2/aiservices/scribe/live")!)
        if let apiKey { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        request.setValue("live-asr", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        self.request = request
        self.queue = queue
        self.timing = timing
        self.timeout = timeout
        self.onCaption = onCaption
        self.makeSocket = makeSocket
        self.completion = completion

        var config: [String: Any] = ["language": "en-US", "model": "zoom-scribe-en-pro"]
        if onCaption != nil { config["interim_results"] = true }
        let phrases = terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !phrases.isEmpty { config["vocabulary"] = ["phrases": phrases] }
        let payload: [String: Any] = ["type": "session.update", "config": config, "audio": ["format": "pcm16"]]
        // Only strings, arrays and dictionaries can enter the configuration.
        update = String(decoding: try! JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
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

    func finish() {
        queue.async { [self] in
            guard completion != nil, finishDeadline == nil else { return }
            guard !audio.isEmpty else { return complete(.success("")) }
            guard audio.count.isMultiple(of: 2) else { return fail(.invalidAudio) }
            timing.mark("zoom finish queued ms=" + String((audio.count - offset) / 32))
            finishDeadline = .now() + timeout
            if socket == nil { connect() }
            armWatchdog()
            pump()
        }
    }

    func cancel() {
        queue.async { self.complete(.failure(CancellationError())) }
    }

    private func connect() {
        phase = .opening
        partials.removeAll()
        finishedItems.removeAll()
        if retried { onCaption?("") }
        sending = false
        offset = 0
        var authorized = request
        if authorized.value(forHTTPHeaderField: "Authorization") == nil {
            guard let key = ZoomCredential.shared.get() else { return fail(.keyUnavailable) }
            authorized.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        let task = makeSocket(authorized)
        socket = task
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [self] in
            guard socket === task else { return }
            disconnected(URLError(.timedOut), task)
        }
        watchdog = timer
        armWatchdog()
        timer.activate()
        timing.mark(retried ? "zoom reconnect" : "zoom connect")
        task.resume()
        receive(task)
        send(.string(update))
    }

    private func armWatchdog() {
        // Long utterances can legitimately produce no server events until session.close.
        let delay: TimeInterval = phase == .closing ? timeout : 10
        watchdog?.schedule(deadline: min(.now() + delay, finishDeadline ?? .distantFuture))
    }

    private func pump() {
        guard phase == .streaming, !sending else { return }
        let remaining = audio.count - offset
        if remaining >= Self.frameBytes || (finishDeadline != nil && remaining > 0) {
            let end = min(offset + Self.frameBytes, audio.count)
            let frame = audio.subdata(in: offset..<end)
            offset = end
            send(.data(frame))
        } else if finishDeadline != nil {
            phase = .closing
            timing.mark("zoom commit")
            send(.string(#"{"type":"session.close"}"#))
        } else {
            armWatchdog()
        }
    }

    private func send(_ message: URLSessionWebSocketTask.Message) {
        guard let task = socket else { return }
        sending = true
        armWatchdog()
        task.send(message) { [weak self] error in
            self?.queue.async { [weak self] in
                guard let self, self.socket === task else { return }
                if let error { return disconnected(error, task) }
                sending = false
                pump()
            }
        }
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
        let transcript: String?
        let item_id: String?
        let delta: String?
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
        switch event.type {
        case "session.updated" where phase == .opening:
            timing.mark("zoom ready")
            phase = .streaming
            pump()
        case "transcription.delta":
            // Each delta replaces the whole hypothesis for this item. Adjacent
            // items can overlap while the server finalizes the previous one.
            guard onCaption != nil, phase != .opening, let delta = event.delta else { return }
            let id = event.item_id ?? ""
            guard !finishedItems.contains(id) else { return }
            if let index = partials.firstIndex(where: { $0.id == id }) {
                partials[index].text = delta
            } else {
                partials.append((id, delta))
            }
            publishCaption()
        case "transcription.completed":
            guard phase != .opening, let text = event.transcript?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return fail(.invalidResponse)
            }
            if let id = event.item_id, !finishedItems.insert(id).inserted { return }
            partials.removeAll { $0.id == (event.item_id ?? "") }
            if !text.isEmpty { raw.append(text) }
            publishCaption()
        case "session.closed":
            guard phase == .closing else { return fail(.disconnected) }
            timing.mark("zoom response")
            complete(.success(raw.joined(separator: " ")))
        case "error": fail(.rejected)
        default: break // session.created, speech boundaries
        }
    }

    private func publishCaption() {
        guard let onCaption else { return }
        let tail = (raw.suffix(2) + partials.map(\.text)).joined(separator: " ")
        onCaption(String(tail.suffix(512)))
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
        // Before any committed result we can safely replay the PCM once.
        if transient, !retried, raw.isEmpty, phase != .closing,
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
        completion(result)
    }

    private enum Failure: LocalizedError {
        case keyUnavailable, tooLong, invalidAudio, invalidResponse, rejected, http(Int), disconnected, timeout

        var errorDescription: String? {
            switch self {
            case .keyUnavailable: return "Zoom key unavailable"
            case .tooLong: return "Zoom recordings are limited to ten minutes."
            case .invalidAudio: return "Invalid PCM audio."
            case .invalidResponse: return "Invalid Zoom response."
            case .rejected: return "Zoom rejected the recording."
            case .http(let status): return "Zoom returned HTTP \(status)."
            case .disconnected: return "Zoom disconnected before returning a transcript."
            case .timeout: return "Zoom timed out."
            }
        }
    }
}
