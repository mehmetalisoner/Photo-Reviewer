import AppKit
import PhotosUI
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import CryptoKit

// A selected-photo collection works independently of PhotoKit read/write authorization.
// Only downsampled previews are retained. The manifest is published after every transfer succeeds.
struct PickedEntry: Codable {
    let filename: String
    let originalID: String?
    let date: Date?
    let screenshot: Bool
    let stamp: Double
    var id: String { "picked:" + (originalID ?? filename) }
}

struct PickedCatalog {
    let directory: URL
    private var manifest: URL { directory.appendingPathComponent("selection.json") }
    var active: Bool { FileManager.default.fileExists(atPath: manifest.path) }

    struct Selection: Codable {
        let generation: UUID
        let entries: [PickedEntry]
    }

    // The index lives with this selection. Replacing or clearing it removes its
    // derived data together with its previews, without opening the full-library index.
    var indexDirectory: URL {
        guard let selection = try? JSONDecoder().decode(Selection.self, from: Data(contentsOf: manifest)) else {
            return directory.appendingPathComponent("empty-index")
        }
        return directory.appendingPathComponent(selection.generation.uuidString).appendingPathComponent("Index")
    }

    func items(lookupMetadata: Bool = false) throws -> [LibraryItem] {
        let selection = try JSONDecoder().decode(Selection.self, from: Data(contentsOf: manifest))
        let folder = directory.appendingPathComponent(selection.generation.uuidString)
        var metadata: [String: PHAsset] = [:]
        if lookupMetadata {
            let ids = selection.entries.compactMap(\.originalID)
            PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in metadata[asset.localIdentifier] = asset }
        }
        return selection.entries.map { LibraryItem(entry: $0, preview: folder.appendingPathComponent($0.filename),
                                                   metadata: $0.originalID.flatMap { metadata[$0] }) }.sorted {
            if $0.date == $1.date { return $0.id < $1.id }
            return ($0.date ?? .distantPast) > ($1.date ?? .distantPast)
        }
    }

    func replace(with results: [PHPickerResult]) async throws {
        guard !results.isEmpty else { return }
        let generation = UUID()
        let folder = directory.appendingPathComponent(generation.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            var entries: [PickedEntry] = []
            var seen = Set<String>()
            for result in results {
                try Task.checkCancellation()
                let originalID = result.assetIdentifier
                let entry: PickedEntry = try await withCheckedThrowingContinuation { continuation in
                    let provider = result.itemProvider
                    let type = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true } ?? UTType.image.identifier
                    provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                        do {
                            guard let url else { throw error ?? ReviewError("Photos could not deliver a selected image.") }
                            continuation.resume(returning: try Self.importPreview(url, originalID: originalID, into: folder))
                        } catch { continuation.resume(throwing: error) }
                    }
                }
                if seen.insert(entry.id).inserted { entries.append(entry) }
            }
            try commit(Selection(generation: generation, entries: entries))
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    func commit(_ selection: Selection) throws {
        try JSONEncoder().encode(selection).write(to: manifest, options: .atomic)
        removeOtherPreviews(keeping: selection.generation)
    }

    func stopUsingSelection() throws {
        if active { try FileManager.default.removeItem(at: manifest) }
        removeOtherPreviews(keeping: nil)
    }

    private func removeOtherPreviews(keeping generation: UUID?) {
        let paths = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for path in paths where UUID(uuidString: path.lastPathComponent) != nil && path.lastPathComponent != generation?.uuidString {
            try? FileManager.default.removeItem(at: path)
        }
    }

    static func importPreview(_ url: URL, originalID: String?, into folder: URL) throws -> PickedEntry {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw ReviewError("Cannot open selected photo.") }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 1600]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary),
              let jpeg = NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else {
            throw ReviewError("Cannot read selected photo.")
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any]
        let exif = properties?[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let tiff = properties?[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        let rawDate = exif?[kCGImagePropertyExifDateTimeOriginal as String] as? String ?? tiff?[kCGImagePropertyTIFFDateTime as String] as? String
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy:MM:dd HH:mm:ss"
        if let offset = exif?["OffsetTimeOriginal"] as? String,
           let zone = TimeZone(abbreviation: "GMT" + offset) { format.timeZone = zone }
        let date = rawDate.flatMap { format.date(from: $0) }
        let digest = SHA256.hash(data: jpeg)
        let filename = digest.map { String(format: "%02x", $0) }.joined() + ".jpg"
        let stamp = digest.prefix(6).reduce(0.0) { $0 * 256 + Double($1) }
        try jpeg.write(to: folder.appendingPathComponent(filename), options: .atomic)
        let screenshot = (exif?[kCGImagePropertyExifUserComment as String] as? String)?.lowercased() == "screenshot"
        return PickedEntry(filename: filename, originalID: originalID, date: date, screenshot: screenshot, stamp: stamp)
    }
}

struct LimitedPhotoPicker: NSViewControllerRepresentable {
    let finish: ([PHPickerResult]) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeNSViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = 0
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }
    func updateNSViewController(_ nsViewController: PHPickerViewController, context: Context) {}
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let finish: ([PHPickerResult]) -> Void
        init(_ finish: @escaping ([PHPickerResult]) -> Void) { self.finish = finish }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) { finish(results) }
    }
}
