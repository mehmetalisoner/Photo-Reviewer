import AppKit
import Photos

struct LibraryItem: Identifiable {
    enum Source { case library(PHAsset), picked(URL, originalID: String?) }
    let source: Source
    let id: String
    let date: Date?
    let stamp: Double
    let screenshot: Bool

    init(_ asset: PHAsset) {
        source = .library(asset)
        id = asset.localIdentifier
        date = asset.creationDate
        stamp = asset.modificationDate?.timeIntervalSince1970 ?? asset.creationDate?.timeIntervalSince1970 ?? 0
        screenshot = asset.mediaSubtypes.contains(.photoScreenshot)
    }
    init(entry: PickedEntry, preview: URL, metadata: PHAsset? = nil) {
        source = .picked(preview, originalID: entry.originalID)
        id = entry.id
        date = metadata?.creationDate ?? entry.date
        screenshot = metadata?.mediaSubtypes.contains(.photoScreenshot) ?? entry.screenshot
        stamp = entry.stamp
    }

}

struct AlbumDraft {
    let name: String
    let stamps: [String: Double]

    init(name: String, stamps: [String: Double]) throws {
        self.name = name.trimmed
        self.stamps = stamps
        guard !self.name.isEmpty, !stamps.isEmpty else { throw ReviewError("Name the album and select at least one photo.") }
    }

    func validate(current: [String: Double], nameExists: Bool) throws {
        guard current == stamps else {
            throw ReviewError("Some selected photos changed or are no longer available. Close this dialog, refresh the library and review your selection again.")
        }
        guard !nameExists else {
            throw ReviewError("An album named “\(name)” already exists. If an earlier save was interrupted, check that album in Photos. Choose a different name for a new album.")
        }
    }
}

enum Library {
    static func items() -> [LibraryItem] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let result = PHAsset.fetchAssets(with: .image, options: options)
        var items: [LibraryItem] = []
        items.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in items.append(LibraryItem(asset)) }
        return items
    }

    static func createAlbum(_ draft: AlbumDraft) async throws -> Int {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(draft.stamps.keys), options: nil)
        var current: [String: Double] = [:]
        assets.enumerateObjects { asset, _, _ in
            let item = LibraryItem(asset)
            current[item.id] = item.stamp
        }
        // A unique new name also protects a retry after an interruption. Never append to a namesake.
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        var taken = false
        albums.enumerateObjects { album, _, stop in
            if album.localizedTitle?.compare(draft.name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
                taken = true
                stop.pointee = true
            }
        }
        try draft.validate(current: current, nameExists: taken)
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: draft.name)
            request.addAssets(assets)
        }
        return assets.count
    }
}

// PhotoKit can call back before requestImage returns an ID, or after cancellation.
private final class ImageTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var continuation: CheckedContinuation<NSImage, Error>?
    private var id: PHImageRequestID?
    private var cancelled = false
    let manager: PHImageManager
    init(_ manager: PHImageManager) { self.manager = manager }

    func start(_ continuation: CheckedContinuation<NSImage, Error>) -> Bool {
        lock.lock()
        if done { lock.unlock(); continuation.resume(throwing: CancellationError()); return false }
        self.continuation = continuation
        lock.unlock()
        return true
    }
    func register(_ id: PHImageRequestID) {
        lock.lock(); self.id = id; let cancel = cancelled; lock.unlock()
        if cancel { manager.cancelImageRequest(id) }
    }
    func finish(_ value: Result<NSImage, Error>) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(with: value)
    }
    func cancel() {
        lock.lock(); cancelled = true; let id = self.id; lock.unlock()
        finish(.failure(CancellationError()))
        if let id { manager.cancelImageRequest(id) }
    }
}

enum PictureError: LocalizedError {
    case needsDownload, timedOut
    var errorDescription: String? {
        switch self {
        case .needsDownload: return "This photo needs an iCloud download."
        case .timedOut: return "Photos did not supply a preview in time."
        }
    }
}

enum Pictures {
    static let manager = PHCachingImageManager()
    static func load(_ item: LibraryItem, size: CGFloat, network: Bool) async throws -> NSImage {
        switch item.source {
        case .library(let asset): return try await load(asset, size: size, network: network)
        case .picked(let url, _):
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: Int(size)]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw ReviewError("Selected photo preview is unavailable. Choose the photo again.") }
            return NSImage(cgImage: image, size: .zero)
        }
    }

    static func load(_ asset: PHAsset, size: CGFloat, network: Bool) async throws -> NSImage {
        try await withThrowingTaskGroup(of: NSImage.self) { group in
            group.addTask { try await request(asset, size: size, network: network) }
            group.addTask {
                try await Task.sleep(for: .seconds(network ? 90 : 20))
                throw PictureError.timedOut
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private static func request(_ asset: PHAsset, size: CGFloat, network: Bool) async throws -> NSImage {
        let ticket = ImageTicket(manager)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard ticket.start(continuation) else { return }
                let options = PHImageRequestOptions()
                options.deliveryMode = .highQualityFormat
                options.resizeMode = .fast
                options.isNetworkAccessAllowed = network
                let id = manager.requestImage(for: asset, targetSize: CGSize(width: size, height: size), contentMode: .aspectFit, options: options) { image, info in
                    let error = info?[PHImageErrorKey] as? NSError
                    let requiresNetwork = error?.domain == PHPhotosErrorDomain && error?.code == PHPhotosError.Code.networkAccessRequired.rawValue
                    if requiresNetwork {
                        ticket.finish(.failure(PictureError.needsDownload))
                    } else if !network, info?[PHImageResultIsInCloudKey] as? Bool == true,
                       image == nil || info?[PHImageResultIsDegradedKey] as? Bool == true {
                        ticket.finish(.failure(PictureError.needsDownload))
                    } else if let error { ticket.finish(.failure(error)) }
                    else if info?[PHImageCancelledKey] as? Bool == true { ticket.finish(.failure(CancellationError())) }
                    else if info?[PHImageResultIsDegradedKey] as? Bool != true {
                        if let image { ticket.finish(.success(image)) }
                        else { ticket.finish(.failure(ReviewError("Image unavailable. Allow iCloud downloads or try again later."))) }
                    }
                }
                ticket.register(id)
            }
        } onCancel: { ticket.cancel() }
    }
}
