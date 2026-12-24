import AutomationMobileCore
import Foundation
import Photos
import UIKit

/// One instance per paired transport. Library identifiers never leave the phone.
actor PhonePhotos: MobilePhotoSource {
    private var ids: [String: (local: String, expires: ContinuousClock.Instant)] = [:]

    func reply(to request: MobilePhotoRequest) async -> MobilePhotoReply {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            guard await UIApplication.shared.applicationState == .active else {
                return .init(request, error: "Open Automation to allow Photos access, then ask again.")
            }
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard !Task.isCancelled, status == .authorized || status == .limited else {
            return .init(request, error: "Photos access unavailable. Check Settings > Apps > Automation > Photos.")
        }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = request.count
        ids = ids.filter { $0.value.expires > .now }
        let photos: PHFetchResult<PHAsset>
        if let id = request.assetId {
            guard let local = ids[id]?.local else { return .init(request, error: "Unknown photo. List recent photos again.") }
            photos = PHAsset.fetchAssets(withLocalIdentifiers: [local], options: options)
        } else {
            photos = PHAsset.fetchAssets(with: options)
        }
        var results: [MobilePhotoReply.Asset] = []
        let formatter = ISO8601DateFormatter()
        for index in 0..<photos.count {
            if Task.isCancelled { break }
            let photo = photos.object(at: index)
            let id = request.assetId ?? UUID().uuidString
            if request.assetId == nil { ids[id] = (photo.localIdentifier, .now + .seconds(600)) }
            let size = CGFloat(request.pixels)
            let options = PHImageRequestOptions()
            options.isSynchronous = true
            options.resizeMode = .exact
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = false
            // Synchronous PhotoKit runs on this actor, never on the UI thread.
            var data: Data?
            PHImageManager.default().requestImage(for: photo, targetSize: CGSize(width: size, height: size),
                contentMode: .aspectFit, options: options) { image, _ in
                guard let image else { return }
                let scale = min(1, size / max(image.size.width, image.size.height))
                let bounds = CGRect(x: 0, y: 0, width: max(1, floor(image.size.width * scale)),
                                    height: max(1, floor(image.size.height * scale)))
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = true
                data = UIGraphicsImageRenderer(bounds: bounds, format: format).jpegData(withCompressionQuality: 0.82) { _ in
                    image.draw(in: bounds)
                }
            }
            guard let data, let date = photo.creationDate else { continue }
            results.append(.init(id: id, createdAt: formatter.string(from: date),
                                 screenshot: photo.mediaSubtypes.contains(.photoScreenshot), jpeg: data))
        }
        if results.isEmpty || results.count != photos.count {
            return .init(request, assets: results, error: "Some or all images unavailable locally. Check Photos access or download originals in Photos.")
        }
        return .init(request, assets: results)
    }
}
