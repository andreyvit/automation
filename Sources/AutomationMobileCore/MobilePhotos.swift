import Foundation

public struct MobilePhotoRequest: Codable, Sendable {
    public let requestId: String
    public var type: String? = nil
    public var url: String? = nil
    public var runId: String? = nil
    func matches(run: String) -> Bool {
        !requestId.isEmpty && (runId == nil || runId == run)
    }
    public let limit: Int?
    public let assetId: String?
    public let maxPixel: Int?
    public var count: Int { min(10, max(1, limit ?? 5)) }
    public var pixels: Int {
        let ceiling = assetId == nil ? 320 : 1600
        return min(ceiling, max(64, maxPixel ?? ceiling))
    }
}

public struct MobilePhotoReply: Codable, Sendable {
    public struct Asset: Codable, Sendable {
        public let id, createdAt: String
        public let screenshot: Bool
        public let jpegBase64: String
        public init(id: String, createdAt: String, screenshot: Bool, jpeg: Data) {
            self.id = id
            self.createdAt = createdAt
            self.screenshot = screenshot
            self.jpegBase64 = jpeg.base64EncodedString()
        }
    }
    public let requestId: String
    public let assets: [Asset]
    public let error: String?
    public init(_ request: MobilePhotoRequest, assets: [Asset] = [], error: String? = nil) {
        requestId = request.requestId
        self.assets = assets
        self.error = error
    }
}

public protocol MobilePhotoSource: Sendable {
    func reply(to request: MobilePhotoRequest) async -> MobilePhotoReply
}
