import AppKit
import Accelerate

struct PhotoVector {
    static let model = "siglip2-base-224-ba1f3b0-int8-v1"
    static let legacyGPUModel = "siglip2-base-224-75de2d5-fp32-jpeg-v1"
    static let gpuModel = "siglip2-base-384-f775b65-fp32-jpeg-v1"
    var space: VectorSpace { sourceModel == Self.gpuModel ? .gpu384 : .base224 }
    static let dimensions = 768
    let stamp: Double
    let values: [Float]
    var sourceModel = PhotoVector.model

    func similarity(to prompts: [[Float]]) -> Float {
        prompts.map { query in
            var value: Float = 0
            vDSP_dotpr(values, 1, query, 1, &value, vDSP_Length(Self.dimensions))
            return value
        }.max() ?? -1
    }
}

enum VectorSpace: CaseIterable {
    case base224, gpu384
}

// One packed row per Photos asset in this model's embedding space.
struct VectorIndex {
    private var rows: [String: Int] = [:]
    private var ids: [String] = []
    private var stamps: [Double] = []
    private var matrix: [Float] = []
    private static let dims = PhotoVector.dimensions

    func stamp(for id: String) -> Double? { rows[id].map { stamps[$0] } }

    mutating func upsert(id: String, vector: PhotoVector) {
        precondition(vector.values.count == Self.dims)
        if let row = rows[id] {
            stamps[row] = vector.stamp
            let start = row * Self.dims
            matrix.replaceSubrange(start..<(start + Self.dims), with: vector.values)
        } else {
            rows[id] = ids.count
            ids.append(id)
            stamps.append(vector.stamp)
            matrix.append(contentsOf: vector.values)
        }
    }

    mutating func retain(current: [String: Double]) {
        for row in ids.indices.reversed() where current[ids[row]] != stamps[row] {
            rows.removeValue(forKey: ids[row])
            let last = ids.count - 1
            if row != last {
                ids[row] = ids[last]
                stamps[row] = stamps[last]
                rows[ids[row]] = row
                for col in 0..<Self.dims { matrix[row * Self.dims + col] = matrix[last * Self.dims + col] }
            }
            ids.removeLast()
            stamps.removeLast()
            matrix.removeLast(Self.dims)
        }
    }

    func scores(prompts: [[Float]], ids scope: Set<String>) throws -> [String: Float] {
        guard !scope.isEmpty, !ids.isEmpty else { return [:] }
        guard !prompts.isEmpty, prompts.count <= Int(Int32.max),
              prompts.allSatisfy({ $0.count == Self.dims && $0.allSatisfy(\.isFinite) }) else {
            throw ReviewError("Invalid search embedding.")
        }
        // Narrow date ranges gather just the eligible rows. Broad searches use the
        // existing matrix directly, filtering the inexpensive scalar results.
        let sparse = scope.count < ids.count / 2
        let selectedRows = sparse ? scope.compactMap { rows[$0] }.sorted() : []
        let count = sparse ? selectedRows.count : ids.count
        let queries = prompts.flatMap { $0 }
        let p = prompts.count, dims = Self.dims
        var result: [String: Float] = [:]
        result.reserveCapacity(min(scope.count, count))
        for start in stride(from: 0, to: count, by: 1024) {
            try Task.checkCancellation()
            let end = min(count, start + 1024)
            var output = [Float](repeating: 0, count: (end - start) * p)
            func multiply(_ buffer: UnsafePointer<Float>) {
                cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(end - start), Int32(p), Int32(dims),
                            1, buffer, Int32(dims), queries, Int32(dims), 0, &output, Int32(p))
            }
            if sparse {
                var packed: [Float] = []
                packed.reserveCapacity((end - start) * dims)
                for row in selectedRows[start..<end] {
                    packed.append(contentsOf: matrix[(row * dims)..<((row + 1) * dims)])
                }
                packed.withUnsafeBufferPointer { multiply($0.baseAddress!) }
            } else {
                matrix.withUnsafeBufferPointer { multiply($0.baseAddress! + start * dims) }
            }
            for index in start..<end {
                let id = ids[sparse ? selectedRows[index] : index]
                guard sparse || scope.contains(id) else { continue }
                let offset = (index - start) * p
                result[id] = p == 1 ? output[offset] : output[offset..<(offset + p)].max()!
            }
        }
        return result
    }
}

protocol PhotoTextEncoder {
    func text(_ phrase: String) async throws -> [Float]
    func image(_ image: NSImage) async throws -> [Float]
}

// ONNX Runtime permits concurrent Run calls on a shared CPU session. Each call
// owns its tensors and output buffer. This owner keeps the native handle alive.
private final class NativeSession: @unchecked Sendable {
    let handle: UnsafeMutableRawPointer
    init(directory: URL, space: VectorSpace) throws {
        var error = [CChar](repeating: 0, count: 1024)
        guard let loaded = pr_open(directory.path, space == .gpu384 ? 1 : 0, &error, 1024) else {
            throw ReviewError("Could not load the bundled visual search model. " + String(cString: error))
        }
        handle = loaded
    }
    deinit { pr_close(handle) }
}

actor SigLIPEncoder: PhotoTextEncoder {
    private let directory: URL
    private var loaded: NativeSession?
    private let space: VectorSpace
    init(directory: URL? = nil, space: VectorSpace = .base224) {
        self.space = space
        self.directory = directory ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/SigLIP2")
    }
    private func session() throws -> NativeSession {
        if let loaded { return loaded }
        let instance = try NativeSession(directory: directory, space: space)
        loaded = instance
        return instance
    }
    func text(_ phrase: String) throws -> [Float] {
        let session = try session()
        var output = [Float](repeating: 0, count: PhotoVector.dimensions)
        var error = [CChar](repeating: 0, count: 1024)
        guard pr_text(session.handle, phrase.trimmed.lowercased(), &output, &error, 1024) == 1 else {
            throw ReviewError("Text encoding failed. " + String(cString: error))
        }
        return output
    }
    nonisolated func image(_ image: NSImage) async throws -> [Float] {
        let session = try await session()
        try Task.checkCancellation()
        return try autoreleasepool {
            let side = 224, plane = side * side
            var rect = CGRect(origin: .zero, size: image.size)
            guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil),
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw ReviewError("Unable to read the photo preview.") }
            var rgba = [UInt8](repeating: 0, count: plane * 4)
            try rgba.withUnsafeMutableBytes { raw in
                let flags = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
                guard let context = CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                              bytesPerRow: side * 4, space: space, bitmapInfo: flags) else {
                    throw ReviewError("Unable to resize the photo preview.")
                }
                context.interpolationQuality = .medium
                context.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            }
            var pixels = [Float](repeating: 0, count: plane * 3)
            for channel in 0..<3 {
                for i in 0..<plane { pixels[channel * plane + i] = Float(rgba[i * 4 + channel]) / 127.5 - 1 }
            }
            var output = [Float](repeating: 0, count: PhotoVector.dimensions)
            var error = [CChar](repeating: 0, count: 1024)
            guard pr_image(session.handle, &pixels, &output, &error, 1024) == 1 else {
                throw ReviewError("Image encoding failed. " + String(cString: error))
            }
            return output
        }
    }
}
