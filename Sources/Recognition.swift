import AppKit
import Vision
import SQLite3

struct Recognition: Codable {
    var version = ""
    let stamp: Double
    var notes: String?
    var memes: String?
    var noteEvidence: Int?
    var memeEvidence: Int?
}

struct TextLine {
    let text: String
    let box: CGRect
}

enum Recognizer {
    static func recognize(image: NSImage, stamp: Double, matcher: ExampleMatcher) throws -> Recognition {
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { throw ReviewError("Unable to decode this photo.") }
        let ocr = VNRecognizeTextRequest()
        ocr.recognitionLevel = .accurate
        ocr.automaticallyDetectsLanguage = true
        let classifier = VNClassifyImageRequest()
        let feature = VNGenerateImageFeaturePrintRequest()
        feature.revision = VNGenerateImageFeaturePrintRequestRevision2
        try VNImageRequestHandler(cgImage: cg).perform(matcher.active ? [ocr, classifier, feature] : [ocr, classifier])
        let lines = (ocr.results ?? []).compactMap { observation -> TextLine? in
            guard let guess = observation.topCandidates(1).first, guess.confidence >= 0.25 else { return nil }
            return TextLine(text: guess.string, box: observation.boundingBox)
        }
        let labels = (classifier.results ?? []).filter { $0.confidence >= 0.18 }.map { $0.identifier.lowercased() }
        var record = evaluate(lines: lines, labels: labels, stamp: stamp)
        let candidate = feature.results?.first as? VNFeaturePrintObservation
        if try matcher.isSimilar(candidate, to: matcher.notes) { record.noteEvidence = (record.noteEvidence ?? 0) + 1; record.notes = "Visually similar to your school-note example" }
        if try matcher.isSimilar(candidate, to: matcher.memes) { record.memeEvidence = (record.memeEvidence ?? 0) + 1; record.memes = "Visually similar to your meme example" }
        record.version = matcher.version
        return record
    }

    static func evaluate(lines: [TextLine], labels: [String], stamp: Double) -> Recognition {
        let text = lines.map(\.text).joined(separator: " ").lowercased()
        let visual = labels.joined(separator: " ").replacingOccurrences(of: "_", with: " ")
        let course = text.groups(#"\b(lecture|homework|syllabus|midterm|semester|coursework|theorem|learning objectives|problem set|worksheet|assignment|algebra|calculus|photosynthesis|derivative|mitosis)\b"#) != nil
        let board = visual.groups(#"whiteboard|blackboard|chalkboard|handwrit|classroom|presentation slide"#) != nil
        let page = visual.groups(#"notebook|document|paper|book|writing"#) != nil
        let heading = lines.contains { $0.box.midY > 0.68 && $0.box.height > 0.044 }
        let bullets = lines.filter { $0.text.groups(#"^\s*([•●▪◆-]|\d+[.)])\s*\S"#) != nil }.count
        let notes: String?
        if course { notes = "Course-related wording" }
        else if board { notes = "Board, classroom or handwriting cues" }
        else if page && lines.count >= 4 { notes = "Text on a page or notebook" }
        else if heading && bullets >= 2 { notes = "Slide heading and list layout" }
        else { notes = nil }

        let memePhrase = text.groups(#"\b(pov|starter pack|change my mind|me when|nobody:|meanwhile|be like|that feeling when|one does not simply|expectation vs reality)\b"#) != nil
        let captions = lines.filter { $0.box.height > 0.043 && $0.box.width > 0.25 }
        let short = lines.count <= 12 && !lines.isEmpty
        let splitCaption = captions.contains { $0.box.midY > 0.65 } && captions.contains { $0.box.midY < 0.36 }
        let illustration = visual.groups(#"cartoon|comic|illustration|drawing"#) != nil
        let memes: String?
        if memePhrase && short { memes = "Common meme caption" }
        else if short && splitCaption && notes == nil { memes = "Large top and bottom captions" }
        else if short && illustration && !captions.isEmpty { memes = "Captioned illustration" }
        else { memes = nil }
        let noteEvidence = [course, board, page && lines.count >= 4, heading && bullets >= 2].filter { $0 }.count
        let memeEvidence = [memePhrase && short, short && splitCaption && notes == nil, short && illustration && !captions.isEmpty].filter { $0 }.count
        return Recognition(stamp: stamp, notes: notes, memes: memes, noteEvidence: noteEvidence, memeEvidence: memeEvidence)
    }
}

// One row per completed image. Each write commits independently and survives a pause or quit.
actor IndexStore {
    private var db: OpaquePointer?
    private var writer: OpaquePointer?
    private let directory: URL
    init(directory: URL) { self.directory = directory }
    deinit { sqlite3_finalize(writer); sqlite3_close(db) }

    private func connect() throws {
        if db != nil { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        guard sqlite3_open(directory.appendingPathComponent("recognition-v1.sqlite").path, &handle) == SQLITE_OK else {
            sqlite3_close(handle); throw ReviewError("Could not open the recognition index.")
        }
        guard sqlite3_exec(handle, "PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS results(id TEXT PRIMARY KEY, record BLOB NOT NULL)", nil, nil, nil) == SQLITE_OK,
              sqlite3_prepare_v2(handle, "INSERT OR REPLACE INTO results VALUES(?, ?)", -1, &writer, nil) == SQLITE_OK else {
            sqlite3_close(handle); throw ReviewError("Could not initialize the recognition index.")
        }
        db = handle
    }

    private func vectorTable() throws {
        try connect()
        let columns = "(id TEXT PRIMARY KEY, model TEXT NOT NULL, stamp REAL NOT NULL, vector BLOB NOT NULL)"
        let sql = "CREATE TABLE IF NOT EXISTS photo_vectors" + columns + "; CREATE TABLE IF NOT EXISTS gpu384_vectors" + columns
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw ReviewError("Could not initialize visual search storage.") }
    }

    func loadIndexes() throws -> [VectorSpace: VectorIndex] {
        try vectorTable()
        var query: OpaquePointer?
        let sql = """
            SELECT id, stamp, vector, model FROM photo_vectors WHERE model IN (?, ?)
            UNION ALL SELECT id, stamp, vector, model FROM gpu384_vectors WHERE model = ?
            """
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK else {
            throw ReviewError("Could not read saved embeddings.")
        }
        defer { sqlite3_finalize(query) }
        sqlite3_bind_text(query, 1, PhotoVector.model, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(query, 2, PhotoVector.legacyGPUModel, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(query, 3, PhotoVector.gpuModel, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var result: [VectorSpace: VectorIndex] = [:]
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            if sqlite3_column_bytes(query, 2) == PhotoVector.dimensions * 4, let ptr = sqlite3_column_blob(query, 2) {
                var values = [Float](repeating: 0, count: PhotoVector.dimensions)
                values.withUnsafeMutableBytes { $0.copyMemory(from: UnsafeRawBufferPointer(start: ptr, count: $0.count)) }
                let id = String(cString: sqlite3_column_text(query, 0))
                let vector = PhotoVector(stamp: sqlite3_column_double(query, 1), values: values,
                                         sourceModel: String(cString: sqlite3_column_text(query, 3)))
                if values.allSatisfy(\.isFinite) { result[vector.space, default: VectorIndex()].upsert(id: id, vector: vector) }
            }
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw ReviewError("Could not finish loading saved embeddings.") }
        return result
    }

    func saveVector(_ vector: PhotoVector, id: String) throws {
        try vectorTable()
        var query: OpaquePointer?
        let table = vector.space == .gpu384 ? "gpu384_vectors" : "photo_vectors"
        guard vector.values.count == PhotoVector.dimensions, vector.values.allSatisfy(\.isFinite),
              sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO \(table) VALUES(?,?,?,?)", -1, &query, nil) == SQLITE_OK else {
            throw ReviewError("Could not prepare to save the photo embedding.")
        }
        defer { sqlite3_finalize(query) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(query, 1, id, -1, copy) == SQLITE_OK,
              sqlite3_bind_text(query, 2, vector.sourceModel, -1, copy) == SQLITE_OK,
              sqlite3_bind_double(query, 3, vector.stamp) == SQLITE_OK,
              vector.values.withUnsafeBytes({ sqlite3_bind_blob(query, 4, $0.baseAddress, Int32($0.count), copy) }) == SQLITE_OK,
              sqlite3_step(query) == SQLITE_DONE else { throw ReviewError("Could not save the photo embedding. Check available disk space.") }
    }

    func load() throws -> [String: Recognition] {
        try connect()
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, record FROM results", -1, &query, nil) == SQLITE_OK else { throw ReviewError("Could not read the recognition index.") }
        defer { sqlite3_finalize(query) }
        var rows: [String: Recognition] = [:]
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(query, 0))
            if let bytes = sqlite3_column_blob(query, 1) {
                rows[id] = try? JSONDecoder().decode(Recognition.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(query, 1))))
            }
            step = sqlite3_step(query)
        }
        guard step == SQLITE_DONE else { throw ReviewError("Could not finish reading the recognition index.") }
        return rows
    }

    func save(_ record: Recognition, id: String) throws {
        try connect()
        let data = try JSONEncoder().encode(record)
        defer { sqlite3_reset(writer); sqlite3_clear_bindings(writer) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(writer, 1, id, -1, transient) == SQLITE_OK,
              data.withUnsafeBytes({ sqlite3_bind_blob(writer, 2, $0.baseAddress, Int32($0.count), transient) }) == SQLITE_OK,
              sqlite3_step(writer) == SQLITE_DONE else { throw ReviewError("Could not save recognition progress. Check your available disk space and try again.") }
    }
}
