import Foundation
import Vision

// The original image is never copied. Store one local Vision feature print per category.
struct VisualExamples: Codable {
    var notes: Data?
    var memes: Data?
    var version = ""

    func reference(_ category: Category) -> Data? { category == .notes ? notes : memes }

    mutating func replace(_ category: Category, url: URL) throws {
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        try VNImageRequestHandler(url: url).perform([request])
        guard let print = request.results?.first as? VNFeaturePrintObservation else {
            throw ReviewError("Vision could not read that example image.")
        }
        let encoded = try NSKeyedArchiver.archivedData(withRootObject: print, requiringSecureCoding: true)
        if category == .notes { notes = encoded } else { memes = encoded }
        version = UUID().uuidString
    }
}

struct ExampleMatcher {
    let notes: VNFeaturePrintObservation?
    let memes: VNFeaturePrintObservation?
    let version: String
    init(_ examples: VisualExamples) throws {
        func decode(_ data: Data?) throws -> VNFeaturePrintObservation? {
            guard let data else { return nil }
            guard let print = try NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: data)
            else { throw ReviewError("A visual example could not be read. Choose the example again.") }
            return print
        }
        notes = try decode(examples.notes)
        memes = try decode(examples.memes)
        version = examples.version
    }
    var active: Bool { notes != nil || memes != nil }
    func isSimilar(_ candidate: VNFeaturePrintObservation?, to reference: VNFeaturePrintObservation?) throws -> Bool {
        guard let candidate, let reference else { return false }
        var distance: Float = 0
        try candidate.computeDistance(&distance, to: reference)
        // Revision 2 uses normalized feature vectors. Prefer close visual layouts/templates.
        return distance <= 0.48
    }
}
