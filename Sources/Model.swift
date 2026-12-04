import AppKit
import Combine
import Photos
import PhotosUI
import UniformTypeIdentifiers
import SwiftUI

enum ResultSort: String, CaseIterable { case rank = "Best match", newest = "Newest first", oldest = "Oldest first" }

enum SearchMode: String, CaseIterable, Codable {
    case visual = "Visual search", categories = "Category filters"

    func parse(_ text: String) throws -> [Rule] {
        try self == .visual ? SearchParser().visualRules(text) : SearchParser().parse(text)
    }
}

struct Match: Identifiable {
    let item: LibraryItem
    let reasons: [String]
    var id: String { item.id }

    static func reasons(date: Date?, screenshot: Bool, record: Recognition?, rules: [Rule]) -> [String] {
        rules.compactMap { rule in
            guard rule.includes(date) else { return nil }
            switch rule.category {
            case .visual: return nil
            case .screenshots: return screenshot ? "Screenshot" : nil
            case .notes: return record?.notes.map { "School notes · " + $0 }
            case .memes: return record?.memes.map { "Meme · " + $0 }
            }
        }
    }
}

@MainActor
final class ReviewModel: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published private(set) var quickSearches: [QuickSearch] = []
    @Published private(set) var activeQuickSearch: QuickSearchSelection?
    private var appliedMode: SearchMode?
    private var appliedQuery = ""
    private var editedRules: [Rule] = []
    @Published var query = ""
    @Published var searchMode: SearchMode = .visual
    @Published private(set) var rankedCount = 0
    var visualRule: Rule? { rules.first(where: { $0.category == .visual }) }
    private var resultLimit = 100
    private var indexes: [VectorSpace: VectorIndex] = [:]
    private var scores: [String: Float] = [:]
    private var rankingTask: Task<Void, Never>?
    private var queryVectors: [VectorSpace: [[Float]]] = [:]
    @Published private(set) var ranking = false
    let gpu = GPUConnection()
    @Published private(set) var rerankProgress: String?
    private var rerankScores: [String: Float] = [:]
    private var rerankTask: Task<Void, Never>?
    private var gpuObservation: AnyCancellable?
    private var indexingAt384 = false
    private let gpuTextEncoder: any PhotoTextEncoder
    private let encoder: any PhotoTextEncoder
    @Published var resultSort: ResultSort = .rank { didSet { updateMatches() } }
    @Published private(set) var selectedOnly: Bool
    @Published private(set) var importing = false
    private let pickedCatalog: PickedCatalog
    @Published var rules: [Rule] = []
    @Published var matches: [Match] = []
    @Published var selected = Set<String>()
    @Published var access = PHAuthorizationStatus.notDetermined
    @Published var loading = false
    @Published var indexing = false
    @Published var saving = false
    @Published var indexed = 0
    @Published var total = 0
    let meter = AnalysisMeter()
    var progress: AnalysisProgress { meter.snapshot }
    var unavailable: Int { progress.unavailable }
    var cloudOnly: Int { progress.cloudOnly }
    @Published var scopeCount = 0
    @Published var scopeIndexed = 0
    private var scopeIDs = Set<String>()
    private var scanningSearch = false
    @Published var error: String?
    @Published var message: String?
    @Published var network = UserDefaults.standard.bool(forKey: "allowDownloads") {
        didSet { UserDefaults.standard.set(network, forKey: "allowDownloads") }
    }
    @Published var examples = VisualExamples()
    @Published var changingExample = false
    private var stamps: [String: Double] = [:]
    private var items: [LibraryItem] = []
    private var records: [String: Recognition] = [:]
    private var scanTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var hasLoadedLibrary = false
    private var loadedCache = false
    private var observerInstalled = false
    private static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Photo Review")
    private var store: IndexStore
    private let rootDirectory: URL
    private let readItems: () -> [LibraryItem]
    private let loadImage: (LibraryItem, CGFloat, Bool) async throws -> NSImage
    private let recognize: (NSImage, Double, ExampleMatcher) throws -> Recognition

    init(directory: URL? = nil, encoder: any PhotoTextEncoder = SigLIPEncoder(),
         gpuTextEncoder: any PhotoTextEncoder = SigLIPEncoder(space: .gpu384), readItems: @escaping () -> [LibraryItem] = Library.items,
         loadImage: @escaping (LibraryItem, CGFloat, Bool) async throws -> NSImage = Pictures.load,
         recognize: @escaping (NSImage, Double, ExampleMatcher) throws -> Recognition = Recognizer.recognize) {
        let root = directory ?? Self.support
        rootDirectory = root
        pickedCatalog = PickedCatalog(directory: root.appendingPathComponent("Chosen Photos"))
        selectedOnly = pickedCatalog.active
        store = IndexStore(directory: pickedCatalog.active ? pickedCatalog.indexDirectory : root)
        self.encoder = encoder
        self.gpuTextEncoder = gpuTextEncoder
        self.readItems = readItems
        self.loadImage = loadImage
        self.recognize = recognize
        super.init()
        gpuObservation = gpu.$ready.sink { [weak self] backend in
            guard let self else { return }
            self.indexingAt384 = backend?.model == .siglip
            self.publishCoverage()
        }
        do { quickSearches = try readQuickSearches() }
        catch { self.error = "Could not read quick searches. " + error.localizedDescription }

    }
    private var exampleFile: URL { rootDirectory.appendingPathComponent("visual-examples.json") }

    var libraryAuthorized: Bool { access == .authorized || access == .limited }
    var connected: Bool { selectedOnly || libraryAuthorized }
    var usesVision: Bool { rules.contains { $0.category != .screenshots } }

    func start() {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let changed = current != access
        access = current
        if selectedOnly {
            if !hasLoadedLibrary && !loading { loadExamples(); refresh() }
            return
        }
        if connected {
            if !observerInstalled {
                loadExamples()
                PHPhotoLibrary.shared().register(self); observerInstalled = true; refresh()
            }
            else if changed { refresh() }
        } else {
            clearRerank(); refreshTask?.cancel(); pause()
            if observerInstalled { PHPhotoLibrary.shared().unregisterChangeObserver(self); observerInstalled = false }
            rankingTask?.cancel(); ranking = false; indexes = [:]; scores = [:]; queryVectors = [:]
            items = []; stamps = [:]; matches = []; selected = []; records = [:]; indexed = 0; total = 0; loading = false; hasLoadedLibrary = false; loadedCache = false; rebuildScope()
        }
    }
    private func loadExamples() {
        if FileManager.default.fileExists(atPath: exampleFile.path) {
            do { examples = try JSONDecoder().decode(VisualExamples.self, from: Data(contentsOf: exampleFile)) }
            catch { self.error = "Saved visual examples could not be loaded." }
        }
    }
    func connect() async {
        guard !indexing, !importing, !saving else { return }
        access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        if selectedOnly {
            guard libraryAuthorized else { error = "Library access was not granted. You can continue using your chosen photos."; return }
            do { try pickedCatalog.stopUsingSelection() }
            catch { self.error = error.localizedDescription; return }
            resetScope(picked: false)
        }
        start()
    }
    func usePickedPhotos(_ results: [PHPickerResult]) async {
        guard !results.isEmpty, !indexing, !saving, !importing else { return }
        importing = true
        defer { importing = false }
        do {
            try await pickedCatalog.replace(with: results)
            resetScope(picked: true)
            refresh()
        } catch { self.error = error.localizedDescription }
    }

    func clearPickedPhotos() {
        guard selectedOnly, !indexing, !saving, !importing else { return }
        do {
            try pickedCatalog.commit(.init(generation: UUID(), entries: []))
            resetScope(picked: true)
            refresh()
        } catch { self.error = error.localizedDescription }
    }

    private func resetScope(picked: Bool) {
        clearRerank()
        refreshTask?.cancel(); rankingTask?.cancel()
        if observerInstalled { PHPhotoLibrary.shared().unregisterChangeObserver(self); observerInstalled = false }
        selectedOnly = picked
        store = IndexStore(directory: picked ? pickedCatalog.indexDirectory : rootDirectory)
        loadedCache = false; hasLoadedLibrary = false; ranking = false
        items = []; stamps = [:]; indexes = [:]; records = [:]; scores = [:]; queryVectors = [:]
        matches = []; selected = []; rankedCount = 0; total = 0; loading = false; error = nil; message = nil
        meter.publish(AnalysisProgress(total: 0))
        rebuildScope()
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in if self.libraryAuthorized && !self.selectedOnly { self.refresh() } }
    }

    func refresh() {
        guard connected else { return }
        clearRerank()
        refreshTask?.cancel()
        refreshTask = Task {
            loading = true
            let read = readItems
            let picked = self.selectedOnly, catalog = self.pickedCatalog, authorized = libraryAuthorized
            let fresh: [LibraryItem]
            do {
                fresh = try await Task.detached(priority: .userInitiated) {
                    try picked ? catalog.items(lookupMetadata: authorized) : read()
                }.value
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription; loading = false }
                return
            }
            guard !Task.isCancelled else { return }
            let firstLoad = !loadedCache
            if firstLoad {
                do {
                    let savedRecords = try await store.load()
                    let savedIndexes = try await store.loadIndexes()
                    try Task.checkCancellation()
                    records.merge(savedRecords) { current, _ in current }
                    indexes = savedIndexes
                    loadedCache = true
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                }
            }
            guard !Task.isCancelled else { return }
            hasLoadedLibrary = true
            items = fresh
            stamps = Dictionary(uniqueKeysWithValues: fresh.map { ($0.id, $0.stamp) })
            for space in VectorSpace.allCases { indexes[space]?.retain(current: stamps) }
            scores = scores.filter { preferredSpace(for: $0.key) != nil }
            total = fresh.count
            records = Dictionary(uniqueKeysWithValues: fresh.compactMap { item in
                guard let entry = records[item.id], entry.stamp == item.stamp, entry.version == examples.version else { return nil }
                return (item.id, entry)
            })
            indexed = records.count
            loading = false
            rebuildScope()
            updateMatches()
            if firstLoad { rankCached() }
        }
    }
    private var quickSearchFile: URL { rootDirectory.appendingPathComponent("quick-searches.json") }

    private func readQuickSearches() throws -> [QuickSearch] {
        do { return try JSONDecoder().decode([QuickSearch].self, from: Data(contentsOf: quickSearchFile)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    private func writeQuickSearches(_ entries: [QuickSearch]) throws {
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(entries).write(to: quickSearchFile, options: .atomic)
        quickSearches = entries
    }

    func saveQuickSearch(_ draft: QuickSearch, replacing original: QuickSearch? = nil) throws {
        var entry = draft
        entry.query = entry.query.trimmed
        guard !entry.query.isEmpty else { throw ReviewError("Enter a search phrase.") }
        _ = try entry.mode.parse(entry.query)
        entry.name = entry.name.trimmed.isEmpty ? entry.query : entry.name.trimmed
        var existing = try readQuickSearches()
        let otherNames = existing.filter { $0.id != original?.id }.map(\.name)
        let names = [Category.screenshots.rawValue, Category.notes.rawValue, Category.memes.rawValue] + otherNames
        guard !names.contains(where: { $0.localizedCaseInsensitiveCompare(entry.name) == .orderedSame }) else {
            throw ReviewError("That sidebar name is already in use. Choose another name.")
        }
        if let original {
            guard entry.id == original.id, let index = existing.firstIndex(of: original) else {
                throw ReviewError("This quick search has changed or was deleted. Close this editor and reopen it from the sidebar.")
            }
            entry.edits = entry.query == original.query && entry.mode == original.mode ? original.edits : []
            existing[index] = entry
        } else {
            guard !existing.contains(where: { $0.id == entry.id }) else { throw ReviewError("This quick search is already saved.") }
            entry.edits = entry.query == appliedQuery && entry.mode == appliedMode ? editedRules : []
            existing.append(entry)
        }
        try writeQuickSearches(existing)
        let matchesAppliedSearch = !rules.isEmpty && entry.mode == appliedMode &&
            entry.query == appliedQuery && entry.edits == editedRules
        if original == nil && matchesAppliedSearch {
            activeQuickSearch = .saved(entry.id)
        } else if activeQuickSearch == .saved(entry.id) && !matchesAppliedSearch {
            activeQuickSearch = nil
        }
    }

    func removeQuickSearch(_ id: UUID) {
        do {
            try writeQuickSearches(readQuickSearches().filter { $0.id != id })
            if activeQuickSearch == .saved(id) { activeQuickSearch = nil }
        }
        catch { self.error = error.localizedDescription }
    }

    func openQuickSearch(_ entry: QuickSearch) {
        searchMode = entry.mode
        search(entry.query, edits: entry.edits, source: .saved(entry.id))
    }

    func search(_ text: String, edits: [Rule] = [], source: QuickSearchSelection? = nil) {
        let sameSearch = appliedQuery == text.trimmed && appliedMode == searchMode && editedRules == edits
        appliedMode = searchMode
        appliedQuery = text.trimmed
        editedRules = edits
        do {
            let parsed = try searchMode.parse(text).map { rule in
                edits.first { $0.category == rule.category } ?? rule
            }
            activeQuickSearch = source ?? (sameSearch ? activeQuickSearch : nil)
            query = text; rules = parsed; selected.removeAll()
            error = nil; message = nil
            applySearch()
        } catch {
            activeQuickSearch = nil
            rules = []; matches = []; selected = []; message = nil
            self.error = error.localizedDescription
            applySearch()
        }
    }
    func edit(_ rule: Rule) {
        guard let i = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        guard rules[i] != rule else { return }
        activeQuickSearch = nil
        rules[i] = rule
        editedRules.removeAll { $0.category == rule.category }
        editedRules.append(rule)
        selected = []; message = nil
        applySearch()
    }

    private func rebuildScope() {
        let visionRules = rules.filter { $0.category != .screenshots }
        scopeIDs = Set(items.lazy.filter { item in visionRules.contains { $0.includes(item.date) } }.map(\.id))
        scopeCount = scopeIDs.count
        publishCoverage()
    }

    private func preferredSpace(for id: String) -> VectorSpace? {
        if indexes[.gpu384]?.stamp(for: id) != nil { return .gpu384 }
        return indexes[.base224]?.stamp(for: id) == nil ? nil : .base224
    }

    private func needsVisualIndex(_ id: String) -> Bool {
        indexingAt384 ? indexes[.gpu384]?.stamp(for: id) == nil : preferredSpace(for: id) == nil
    }

    var visualCoverageLabel: String {
        indexingAt384 && visualRule != nil ? "eligible photos analyzed at 384 px" : "eligible photos analyzed"
    }

    private func publishCoverage() {
        let count = visualRule != nil
            ? scopeIDs.reduce(0) { $0 + (needsVisualIndex($1) ? 0 : 1) }
            : scopeIDs.reduce(0) { $0 + (records[$1] == nil ? 0 : 1) }
        if scopeIndexed != count { scopeIndexed = count }
        if indexed != records.count { indexed = records.count }
    }

    private func applySearch() {
        clearRerank()
        if scanningSearch { pause() }
        rankingTask?.cancel()
        ranking = false; queryVectors = [:]; scores = [:]; resultLimit = 100; rankedCount = 0
        rebuildScope()
        updateMatches()
        rankCached()
    }

    // Filter navigation can encode query text and score existing vectors, but never loads photo pixels.
    private func rankCached() {
        guard connected, hasLoadedLibrary, let phrase = visualRule?.phrase else { return }
        rankingTask?.cancel()
        let snapshot = indexes
        var scopes: [VectorSpace: Set<String>] = [:]
        if snapshot.count == 1, let space = snapshot.keys.first, !scopeIDs.isEmpty {
            scopes[space] = scopeIDs
        } else {
            for id in scopeIDs {
                if let space = preferredSpace(for: id) { scopes[space, default: []].insert(id) }
            }
        }
        guard !scopes.isEmpty else { ranking = false; return }
        ranking = true
        rankingTask = Task {
            do {
                for (space, ids) in scopes {
                    guard let index = snapshot[space] else { continue }
                    let queries = try await encodeQuery(phrase, space: space)
                    try Task.checkCancellation()
                    queryVectors[space] = queries
                    let worker = Task.detached(priority: .userInitiated) {
                        try index.scores(prompts: queries, ids: ids)
                    }
                    let ranked = try await withTaskCancellationHandler {
                        try await worker.value
                    } onCancel: { worker.cancel() }
                    try Task.checkCancellation()
                    for (id, score) in ranked where stamps[id] == index.stamp(for: id) && preferredSpace(for: id) == space {
                        scores[id] = score
                    }
                }
                updateMatches()
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
            if !Task.isCancelled { ranking = false }
        }
    }

    private func encodeQuery(_ phrase: String, space: VectorSpace) async throws -> [[Float]] {
        let prompts: [String]
        switch phrase.lowercased() {
        case "school notes":
            prompts = ["handwritten school notes on notebook paper", "a classroom whiteboard covered in equations or diagrams",
                       "a projected university lecture slide", "a screenshot of school course material"]
        case "memes": prompts = ["an internet meme with a humorous caption", "a reaction image meme"]
        default: prompts = [phrase]
        }
        let textEncoder = space == .gpu384 ? gpuTextEncoder : encoder
        var queries: [[Float]] = []
        for prompt in prompts {
            try Task.checkCancellation()
            let vector = try await textEncoder.text(prompt)
            guard vector.count == PhotoVector.dimensions, vector.allSatisfy(\.isFinite) else {
                throw ReviewError("Invalid search embedding.")
            }
            queries.append(vector)
        }
        return queries
    }

    func cancelRerank() {
        rerankTask?.cancel()
        rerankTask = nil
        rerankProgress = nil
    }

    private func clearRerank() {
        cancelRerank()
        rerankScores.removeAll()
    }

    func rerank(on backend: GPUBackend) {
        guard backend.model == .qwen, let phrase = visualRule?.phrase, !indexing, !ranking,
              !loading, rerankTask == nil else { return }
        let candidates = items.filter { scopeIDs.contains($0.id) && scores[$0.id] != nil }.sorted {
            let left = scores[$0.id]!, right = scores[$1.id]!
            return left == right ? $0.id < $1.id : left > right
        }.prefix(50)
        guard !candidates.isEmpty else { return }
        let network = self.network
        rerankProgress = "Reranking 0 of \(candidates.count)"
        rerankTask = Task {
            defer { if !Task.isCancelled { rerankProgress = nil; rerankTask = nil } }
            do {
                var result: [String: Float] = [:]
                var skipped = 0
                for (index, item) in candidates.enumerated() {
                    try Task.checkCancellation()
                    let image: NSImage
                    do { image = try await loadImage(item, 1024, network) }
                    catch { try Task.checkCancellation(); skipped += 1; continue }
                    try Task.checkCancellation()
                    let reply = try await backend.infer(image, phrase: phrase)
                    guard let score = reply.score, score.isFinite, (0...1).contains(score) else {
                        throw ReviewError("The PC returned an invalid relevance score.")
                    }
                    try Task.checkCancellation()
                    if stamps[item.id] == item.stamp { result[item.id] = score }
                    rerankProgress = "Reranking \(index + 1) of \(candidates.count)"
                }
                try Task.checkCancellation()
                rerankScores = result
                resultSort = .rank
                message = "Qwen reranked \(result.count) candidates." + (skipped > 0 ? " \(skipped) previews unavailable." : "")
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func updateMatches() {
        guard !rules.isEmpty else { matches = []; selected = []; return }
        if let visualRule {
            let ranked = items.compactMap { item -> (LibraryItem, Float)? in
                guard let score = scores[item.id], visualRule.includes(item.date) else { return nil }
                return (item, score)
            }.sorted { lhs, rhs in
                let a = rerankScores[lhs.0.id] ?? -1, b = rerankScores[rhs.0.id] ?? -1
                if a != b { return a > b }
                return lhs.1 == rhs.1 ? lhs.0.id < rhs.0.id : lhs.1 > rhs.1
            }
            rankedCount = ranked.count
            let all = ranked.enumerated().map { index, row in
                let source = rerankScores[row.0.id] == nil ? "Visual similarity" : "Qwen relevance"
                return Match(item: row.0, reasons: ["\(source) · rank \(index + 1)"])
            }
            let ordered = resultSort == .rank ? all : all.sorted { dateOrder($0.item, $1.item) }
            matches = ordered.enumerated().compactMap { index, match in
                index < resultLimit || selected.contains(match.id) ? match : nil
            }
        } else {
            let all = items.compactMap { item -> (Match, Int)? in
                let record = records[item.id]
                let reasons = Match.reasons(date: item.date, screenshot: item.screenshot, record: record, rules: rules)
                guard !reasons.isEmpty else { return nil }
                let evidence = rules.reduce(0) { count, rule in
                    guard rule.includes(item.date) else { return count }
                    switch rule.category {
                    case .screenshots: return count + (item.screenshot ? 1 : 0)
                    case .notes: return count + (record?.notes == nil ? 0 : record?.noteEvidence ?? 1)
                    case .memes: return count + (record?.memes == nil ? 0 : record?.memeEvidence ?? 1)
                    case .visual: return count
                    }
                }
                return (Match(item: item, reasons: reasons), evidence)
            }
            matches = all.sorted { lhs, rhs in
                if resultSort == .rank && lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return dateOrder(lhs.0.item, rhs.0.item)
            }.map(\.0)
        }
        if !selected.isEmpty { selected.formIntersection(matches.map(\.id)) }
    }

    private func dateOrder(_ a: LibraryItem, _ b: LibraryItem) -> Bool {
        if let first = a.date, let second = b.date, first != second { return resultSort == .oldest ? first < second : first > second }
        if (a.date == nil) != (b.date == nil) { return a.date != nil }
        return a.id < b.id
    }
    func showMore() { resultLimit += 100; updateMatches() }

    func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }
    func chooseExample(_ category: Category) async {
        guard !indexing, !changingExample, !loading else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = "Choose a representative image. New analyses will use its visual features. Existing images can be analyzed again."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        changingExample = true
        defer { changingExample = false }
        let previous = examples
        do {
            let next = try await Task.detached(priority: .userInitiated) {
                var next = previous
                try next.replace(category, url: url)
                return next
            }.value
            try FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: exampleFile, options: .atomic)
            examples = next; records = [:]; indexed = 0
            applySearch()
            message = "Saved your visual example."
        } catch { self.error = error.localizedDescription }
    }
    func pause() { scanTask?.cancel() }

    func eligibleForAnalysis(_ options: AnalysisOptions, searchOnly: Bool) -> [LibraryItem] {
        guard options.valid else { return [] }
        let visual = searchOnly && visualRule != nil
        return items.filter { item in
            options.includes(item.date) && (!searchOnly || scopeIDs.contains(item.id)) &&
                (visual ? needsVisualIndex(item.id) : records[item.id] == nil)
        }
    }

    func analyze(options: AnalysisOptions = AnalysisOptions(), searchOnly: Bool = false) {
        guard connected, hasLoadedLibrary, !loading, !indexing, !importing, !changingExample else { return }
        let phrase = searchOnly ? visualRule?.phrase : nil
        let todo = eligibleForAnalysis(options, searchOnly: searchOnly)
        let batch = options.limit.map { Array(todo.prefix($0)) } ?? todo
        guard !batch.isEmpty else { return }
        clearRerank()
        let remote = phrase != nil && gpu.ready?.model == .siglip ? gpu.ready : nil
        let matcher: ExampleMatcher?
        do { matcher = phrase == nil ? try ExampleMatcher(examples) : nil }
        catch { self.error = error.localizedDescription; return }

        let load = loadImage, recognize = self.recognize, encoder = self.encoder
        scanningSearch = searchOnly; indexing = true; error = nil; message = nil
        var current = AnalysisProgress(total: batch.count)
        meter.publish(current)
        scanTask = Task {
            defer {
                meter.publish(current); indexing = false; scanningSearch = false; scanTask = nil
                if connected { publishCoverage(); updateMatches() }
            }
            do {
                let space: VectorSpace = remote == nil ? .base224 : .gpu384
                if let phrase, queryVectors[space] == nil {
                    let encoded = try await encodeQuery(phrase, space: space)
                    try Task.checkCancellation()
                    queryVectors[space] = encoded
                }
                let clock = ContinuousClock()
                var nextProgress = clock.now + .milliseconds(250)
                var nextResults = clock.now + .seconds(1)
                var failures = 0
                try await PhotoAnalysis.run(batch, workerPreference: options.workerPreference) { item in
                    let image: NSImage
                    do { image = try await load(item, matcher == nil ? 512 : 1280, await self.network) }
                    catch {
                        try Task.checkCancellation()
                        return .unavailable(cloudOnly: error as? PictureError == .needsDownload)
                    }
                    try Task.checkCancellation()
                    if let matcher {
                        do { return .recognized(try autoreleasepool { try recognize(image, item.stamp, matcher) }) }
                        catch { return .visionError(error.localizedDescription) }
                    }
                    if let remote { return .encoded(try await remote.vector(image, stamp: item.stamp)) }
                    return .encoded(PhotoVector(stamp: item.stamp, values: try await encoder.image(image)))
                } consume: { item, output in
                    if self.stamps[item.id] == item.stamp {
                        switch output {
                        case .recognized(let entry):
                            try await self.store.save(entry, id: item.id)
                            if self.stamps[item.id] == item.stamp { self.records[item.id] = entry }
                            failures = 0
                        case .encoded(let vector):
                            try await self.store.saveVector(vector, id: item.id)
                            if self.stamps[item.id] == item.stamp {
                                self.indexes[vector.space, default: VectorIndex()].upsert(id: item.id, vector: vector)
                                if !Task.isCancelled, self.preferredSpace(for: item.id) == vector.space, let prompts = self.queryVectors[vector.space] {
                                    self.scores[item.id] = vector.similarity(to: prompts)
                                }
                            }
                        case .unavailable(let cloud):
                            current.unavailable += 1
                            if cloud { current.cloudOnly += 1 }
                        case .visionError(let reason):
                            current.unavailable += 1; failures += 1
                            if failures == 3 {
                                current.processed += 1
                                throw ReviewError("Analysis paused after three Vision errors. " + reason)
                            }
                        }
                    }
                    current.processed += 1
                    let now = clock.now
                    if now >= nextProgress {
                        self.meter.publish(current)
                        nextProgress = now + .milliseconds(250)
                    }
                    if now >= nextResults {
                        self.updateMatches()
                        nextResults = now + .seconds(1)
                    }
                }
                if current.unavailable > 0 {
                    message = "\(current.unavailable) photos were unavailable." + (current.cloudOnly > 0 ? " Enable iCloud downloads to include cloud-only photos." : " Choose Analyze to retry.")
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func selectedSnapshot() -> [String: Double] {
        Dictionary(uniqueKeysWithValues: matches.compactMap { match in
            selected.contains(match.id) ? (match.id, match.item.stamp) : nil
        })
    }

    func saveAlbum(name: String, snapshot: [String: Double]) async -> Bool {
        guard !saving else { return false }
        saving = true
        defer { saving = false }
        do {
            var draft = try AlbumDraft(name: name, stamps: snapshot)
            if selectedOnly {
                guard snapshot.allSatisfy({ stamps[$0.key] == $0.value }) else { throw ReviewError("The chosen photos changed. Review your selection again.") }
                let originals = try items.filter { snapshot[$0.id] != nil }.map { item -> String in
                    guard case .picked(_, let id?) = item.source else { throw ReviewError("Photos did not provide an original identifier for one of these images.") }
                    return id
                }
                access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                guard libraryAuthorized else { throw ReviewError("Photos requires library access to create an album of existing originals. Your chosen photos are still available for analysis.") }
                let assets = PHAsset.fetchAssets(withLocalIdentifiers: originals, options: nil)
                guard assets.count == snapshot.count else { throw ReviewError("Some selected originals are unavailable in Photos.") }
                var resolved: [String: Double] = [:]
                assets.enumerateObjects { asset, _, _ in resolved[asset.localIdentifier] = LibraryItem(asset).stamp }
                draft = try AlbumDraft(name: name, stamps: resolved)
            }
            let count = try await Library.createAlbum(draft)
            message = "Created “\(name.trimmed)” in Photos with \(count.formatted()) selected images."
            selected.removeAll()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}
