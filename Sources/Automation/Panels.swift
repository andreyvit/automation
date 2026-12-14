import AppKit

final class Panels {
    private var polling: Task<Void, Never>?

    func start(_ update: @escaping (CGImage, Int) -> Void) {
        precondition(Thread.isMainThread)
        stop()
        polling = Task { @MainActor in
            while !Task.isCancelled {
                let limits = try? await PanelLimits.fetch()
                let now = Date()
                for (index, tile) in PanelTile.allCases.enumerated() {
                    guard !Task.isCancelled else { return }
                    update(tile.image(limits?.reading(for: tile, now: now)), index)
                }
                try? await Task.sleep(for: .seconds(30))
            }
        }
        for (index, tile) in PanelTile.allCases.enumerated() {
            guard polling != nil else { return }
            update(tile.image(nil), index)
        }
    }

    func stop() {
        polling?.cancel()
        polling = nil
    }

    deinit { polling?.cancel() }
}

struct PanelReading: Equatable {
    let percent: Int
    let pace: Double?
}

struct PanelLimits: Decodable {
    private struct Response: Decodable {
        struct Result: Decodable { let structuredContent: PanelLimits }
        let result: Result
    }

    private struct Provider: Decodable {
        struct Window: Decodable {
            let remainingPercent: Double?
            let resetsAt: String?
        }
        let id: String
        let state: String
        let observedAt: String?
        let remainingPercent: Double?
        let resetsAt: String?
        let fable: Window?
    }
    private let providers: [Provider]

    static func fetch() async throws -> PanelLimits {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:42389/mcp")!, timeoutInterval: 4)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_usage_limits","arguments":{}}}"#.utf8)
        let (data, response) = try await URLSession.shared.data(for: request, delegate: PanelNoRedirects())
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> PanelLimits {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Response.self, from: data).result.structuredContent
    }

    func reading(for tile: PanelTile, now: Date) -> PanelReading? {
        guard let p = providers.first(where: { $0.id == tile.provider }),
              let stamp = p.observedAt, let observed = Self.date(stamp),
              (0...600).contains(now.timeIntervalSince(observed)) else { return nil }

        // Claude can report Fable even when the all-model weekly row is absent.
        let window: Provider.Window
        if tile == .fable {
            guard p.state == "ok" || p.state == "unavailable", let fable = p.fable else { return nil }
            window = fable
        } else {
            guard p.state == "ok" else { return nil }
            window = .init(remainingPercent: p.remainingPercent, resetsAt: p.resetsAt)
        }
        guard let value = window.remainingPercent, (0...100).contains(value) else { return nil }
        var pace: Double?
        if let stamp = window.resetsAt {
            guard let reset = Self.date(stamp), reset > now else { return nil }
            pace = min(1, reset.timeIntervalSince(now) / (7 * 86400))
        }
        return PanelReading(percent: Int(value.rounded()), pace: pace)
    }

    private static func date(_ value: String) -> Date? {
        (try? Date(value, strategy: .iso8601)) ??
            (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}

// Keep the local tool call on loopback even if a different process owns the port.
private final class PanelNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
