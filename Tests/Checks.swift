import AppKit
import Foundation
import Vision
import Photos
import Combine

private final class FixtureAsset: PHAsset, @unchecked Sendable {
    let key: String
    let taken: Date
    init(_ key: String, _ date: Date) { self.key = key; taken = date; super.init() }
    override var localIdentifier: String { key }
    override var creationDate: Date? { taken }
    override var modificationDate: Date? { taken }
    override var mediaSubtypes: PHAssetMediaSubtype { key == "new" ? .photoScreenshot : [] }
}

private actor FixtureImages {
    private(set) var requested: [String] = []
    func load(_ asset: LibraryItem, size: CGFloat, network: Bool) async throws -> NSImage {
        requested.append(asset.id)
        if asset.id == "cloud" && requested.filter({ $0 == "cloud" }).count == 1 { throw PictureError.needsDownload }
        try await Task.sleep(for: .milliseconds(8))
        return NSImage(size: NSSize(width: size, height: size))
    }
}

@main
struct Checks {
    static func require(_ value: Bool, _ label: String) throws {
        guard value else { throw ReviewError("Check failed: " + label) }
    }

    static func main() async {
        do { try checkMatrix(); try checkGridSelection(); try await run() } catch {
            FileHandle.standardError.write(Data("Failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
    static func checkMatrix() throws {
        func basis(_ k: Int, _ value: Float) -> [Float] {
            var vector = [Float](repeating: 0, count: PhotoVector.dimensions)
            vector[k] = value
            return vector
        }
        let queries = [basis(0, 1), basis(1, -1)]
        var index = VectorIndex(), expected: [String: Float] = [:]
        for i in 0..<1050 {
            let row = PhotoVector(stamp: Double(i), values: basis(i % 3, i % 2 == 0 ? 1 : -1))
            index.upsert(id: String(i), vector: row)
            expected[String(i)] = row.similarity(to: queries)
        }
        try require(try index.scores(prompts: queries, ids: Set(expected.keys)) == expected, "multi-block matrix equals per-photo scores")
        let subset: Set<String> = ["4", "6", "1049", "missing"]
        try require(try index.scores(prompts: queries, ids: subset) == expected.filter { subset.contains($0.key) }, "sparse date scope")
        index.upsert(id: "4", vector: PhotoVector(stamp: 3000, values: basis(0, -1)))
        index.retain(current: ["4": 3000, "1049": 1049, "6": 2000])
        try require(try index.scores(prompts: [queries[0]], ids: subset) == ["4": -1, "1049": 0], "edited rows, stale stamps and negative scores")
        try require((try? index.scores(prompts: [[1]], ids: subset)) == nil, "reject malformed prompt before BLAS")
    }

    static func checkGridSelection() throws {
        let ids = (0..<10).map(String.init)
        var grid = GridSelection()
        var selected: Set<String> = ["0", "3"]
        grid.focus("3")
        func move(_ direction: GridDirection, _ shift: Bool = true, columns: Int = 4) {
            selected = grid.move(direction, extending: shift, ids: ids, columns: columns, selected: selected)
        }
        move(.down)
        try require(selected == ["0", "3", "4", "5", "6", "7"], "Shift+Down extends in displayed order")
        move(.down)
        try require(grid.cursor == "9" && selected.count == 8, "short last row is reachable")
        move(.up)
        move(.up)
        try require(grid.cursor == "3" && selected == ["0", "3"], "reversing restores the anchor and prior selections")
        move(.left)
        move(.left)
        try require(selected == ["0", "1", "2", "3"], "Shift+Left extends before the anchor")
        move(.right, false)
        try require(selected == ["2"], "an unmodified arrow starts a new selection")
        move(.down, columns: 3)
        try require(grid.cursor == "5" && selected == ["2", "3", "4", "5"], "vertical travel follows resized columns")
        let filtered = grid.move(.right, extending: true, ids: ["8", "9"], columns: 1, selected: [])
        try require(filtered == ["8", "9"], "missing focus and anchor recover in the filtered set")
        print("PASS: keyboard range selection, reversal, partial rows and resized grids")
    }

    @MainActor
    static func checkQuickSearches(directory: URL) throws {
        let model = ReviewModel(directory: directory)
        let text = "handwritten school notes before 2020"
        model.search(text)
        var edited = try SearchMode.visual.parse(text)[0]
        edited.end = Date(timeIntervalSince1970: 1_500_000_000)
        model.edit(edited)
        try model.saveQuickSearch(QuickSearch(name: "Class notes", query: text, mode: .visual))
        try require(model.activeQuickSearch == .saved(model.quickSearches[0].id), "saving the current search highlights it")
        try model.saveQuickSearch(QuickSearch(query: "screenshots from last year", mode: .categories))
        try require(model.quickSearches.count == 2 && model.quickSearches[1].edits.isEmpty,
                    "saving a different search does not copy edits or freeze relative dates")
        for invalid in [QuickSearch(name: "class NOTES", query: text, mode: .visual),
                        QuickSearch(query: "   ", mode: .visual),
                        QuickSearch(query: "parked bicycles", mode: .categories)] {
            var rejected = false
            do { try model.saveQuickSearch(invalid) } catch { rejected = true }
            try require(rejected && model.quickSearches.count == 2, "invalid or duplicate quick searches do not change saved entries")
        }
        let reopened = ReviewModel(directory: directory)
        let category = reopened.quickSearches[1]
        try require(category.name == category.query, "name defaults to the phrase")
        reopened.openQuickSearch(category)
        try require(reopened.searchMode == .categories && reopened.rules == (try category.mode.parse(category.query)), "category shortcut restores query and mode")
        reopened.openQuickSearch(reopened.quickSearches[0])
        try require(reopened.searchMode == .visual && reopened.query == text && reopened.rules == [edited] && !reopened.indexing,
                    "visual shortcut restores edited dates through normal search without starting analysis")
        let original = reopened.quickSearches[0]
        try require(reopened.activeQuickSearch == .saved(original.id), "opening a saved search selects its own ID")
        var renamed = original
        renamed.name = "Lecture pages"
        try reopened.saveQuickSearch(renamed, replacing: original)
        try require(reopened.quickSearches == [renamed, category] && renamed.edits == [edited],
                    "renaming preserves the shortcut ID, order and date edits")
        try require(reopened.activeQuickSearch == .saved(original.id), "renaming retains the active row")
        var collision = renamed
        collision.name = category.name.uppercased()
        do {
            try reopened.saveQuickSearch(collision, replacing: renamed)
            throw ReviewError("An edit unexpectedly overwrote another shortcut's name.")
        } catch let error as ReviewError where error.message.contains("already in use") {}
        var revised = renamed
        revised.query = "lecture slides after 2021"
        try reopened.saveQuickSearch(revised, replacing: renamed)
        try require(reopened.activeQuickSearch == nil, "editing the active definition detaches its old results")
        let reloaded = ReviewModel(directory: directory)
        let saved = reloaded.quickSearches[0]
        reloaded.openQuickSearch(saved)
        try require(saved.id == original.id && saved.edits.isEmpty && reloaded.rules == (try saved.mode.parse(revised.query)),
                    "a changed phrase supplies its own rules after relaunch")
        reloaded.search(Category.memes.rawValue, source: .builtIn(.memes))
        try require(reloaded.activeQuickSearch == .builtIn(.memes), "built-in searches select their row")
        reloaded.search("other photos")
        try require(reloaded.activeQuickSearch == nil, "an unrelated search clears the sidebar selection")
        reloaded.openQuickSearch(saved)
        var revisedFilter = reloaded.rules[0]
        revisedFilter.end = Date()
        reloaded.edit(revisedFilter)
        try require(reloaded.activeQuickSearch == nil, "changing a filter detaches the saved search")
        reloaded.openQuickSearch(saved)
        reloaded.removeQuickSearch(saved.id)
        try require(reloaded.activeQuickSearch == nil, "deleting the active shortcut clears its highlight")
        var staleEditRejected = false
        do { try reopened.saveQuickSearch(revised, replacing: saved) } catch { staleEditRejected = true }
        try require(staleEditRejected && ReviewModel(directory: directory).quickSearches == [category],
                    "deletion persists and a stale editor cannot recreate the shortcut")
        print("PASS: saved search add, rename, revise, validation, reopen and delete")
    }

    @MainActor
    static func checkSearchFlow(directory: URL) async throws {
        let old = Date(timeIntervalSince1970: 1_500_000_000)
        let recent = Date(timeIntervalSince1970: 1_740_000_000)
        let items = [FixtureAsset("new", recent), FixtureAsset("old", old), FixtureAsset("cloud", old)].map(LibraryItem.init)
        let images = FixtureImages()
        let model = ReviewModel(directory: directory, readItems: { items }, loadImage: images.load,
                                recognize: { _, stamp, _ in Recognition(stamp: stamp, notes: "Fixture lecture", memes: nil) })
        func until(_ predicate: () -> Bool) async throws {
            let clock = ContinuousClock()
            let end = clock.now + .seconds(5)
            while !predicate() {
                if clock.now >= end { throw ReviewError("Search-flow test timed out. " + (model.error ?? "analysis did not finish")) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        model.searchMode = .categories
        model.access = .authorized
        model.search("school notes before 2020, plus all screenshots")
        model.refresh()
        try await until { model.scopeCount == 2 && !model.loading }
        try require(!model.indexing && model.matches.map(\.id) == ["new"], "landing on a filter returns metadata and waits for Analyze")
        model.refresh()
        try await Task.sleep(for: .milliseconds(60))
        try require(await images.requested.isEmpty, "refresh and early filter selection never analyze images")
        model.analyze(searchOnly: true)
        try await until { model.unavailable == 1 && !model.indexing }
        try require(model.scopeCount == 2 && model.scopeIndexed == 1 && model.cloudOnly == 1, "date-scoped coverage and cloud-only status")
        try require(Set(model.matches.map(\.id)) == ["old", "new"], "cold search streams notes alongside metadata matches")
        try require(await images.requested.sorted() == ["cloud", "old"], "explicit scan starts and respects category dates")
        model.analyze(searchOnly: true)
        try await until { model.scopeIndexed == 2 && !model.indexing }
        try require(model.matches.count == 3, "retry previously unavailable image")
        model.search("School notes before 2020")
        try require(!model.indexing && model.matches.count == 2, "cached results on repeated search")
        model.search("School notes")
        model.analyze(searchOnly: true)
        model.pause()
        try await until { !model.indexing }
        try require(model.scopeIndexed == 2, "pause persists until resumed")
        model.search("Screenshots")
        try require(!model.indexing && model.matches.map(\.id) == ["new"], "screenshots require no scan")
        model.search("School notes")
        model.analyze(searchOnly: true)
        try await until { !model.indexing && model.matches.count == 3 }
        try require(await images.requested.sorted() == ["cloud", "cloud", "new", "old"], "cache reuse across filter changes")
        print("PASS: cold school-notes search, scoped analysis, iCloud retry, pause, cache reuse and screenshot search")
    }
    @MainActor
    static func checkParallelAnalysis(directory: URL) async throws {
        final class WorkerProbe: @unchecked Sendable {
            let lock = NSLock()
            var active = 0, peak = 0
            func recognize(_ image: NSImage, _ stamp: Double, _ matcher: ExampleMatcher) -> Recognition {
                lock.lock(); active += 1; peak = max(peak, active); lock.unlock()
                Thread.sleep(forTimeInterval: 0.055)
                lock.lock(); active -= 1; lock.unlock()
                return Recognition(stamp: stamp, notes: "Test note", memes: nil)
            }
        }
        let probe = WorkerProbe()
        let items = (0..<96).map { LibraryItem(FixtureAsset("item-\($0)", Date(timeIntervalSince1970: 42))) }
        let model = ReviewModel(directory: directory, readItems: { items },
                                loadImage: { _, _, _ in NSImage(size: NSSize(width: 2, height: 2)) },
                                recognize: probe.recognize)
        model.searchMode = .categories
        model.access = .authorized
        model.search("School notes"); model.refresh()
        func wait(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(8)
            while !condition() {
                if ContinuousClock.now > deadline { throw ReviewError("Parallel analysis test timed out") }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try await wait { model.scopeCount == items.count }
        var snapshots: [AnalysisProgress] = []
        let capture = model.meter.$snapshot.sink { if $0.total > 0 { snapshots.append($0) } }
        model.analyze(options: AnalysisOptions(workerPreference: 8), searchOnly: true)
        try await wait { model.progress.processed > 0 }
        model.pause()
        try await wait { !model.indexing }
        let saved = model.indexed
        try require(saved > 0 && saved < items.count, "pause saves completed work")
        try require(probe.peak > 1 && probe.peak <= 8, "recognition overlaps within the worker limit")
        try require(snapshots.allSatisfy { $0.total == items.count } && snapshots.map(\.processed) == snapshots.map(\.processed).sorted(), "stable total and monotonic completion count")
        try require(snapshots.count < saved, "progress does not publish per photo")
        model.edit(Rule(category: .notes))
        model.refresh()
        try await Task.sleep(for: .milliseconds(100))
        try require(!model.indexing && model.indexed == saved, "filter edit and refresh leave a paused analysis idle")
        snapshots.removeAll()
        model.analyze(searchOnly: true)
        try await wait { !model.indexing }
        try require(model.indexed == items.count && model.matches.count == items.count, "resume completes all remaining photos")
        try require(model.progress.processed == items.count - saved && snapshots.allSatisfy { $0.total == items.count - saved }, "resume counts exactly the remaining batch")
        try require(PhotoAnalysis.workerCount(preference: 0) == PhotoAnalysis.automaticWorkers &&
                    PhotoAnalysis.workerCount(preference: 50) == 16, "automatic and maximum worker settings")

        actor Overlap {
            var active = 0, peak = 0
            func load() async throws {
                active += 1
                peak = max(peak, active)
                defer { active -= 1 }
                try await Task.sleep(for: .milliseconds(75))
            }
        }
        for workers in [1, 8, 16] {
            let observed = Overlap()
            var completed = Set<String>()
            try await PhotoAnalysis.run(Array(items.prefix(12)), workerPreference: workers) { _ in
                try await observed.load()
                return .unavailable(cloudOnly: true)
            } consume: { item, _ in completed.insert(item.id) }
            try require(await observed.peak == min(12, workers) && completed.count == 12,
                        "the scheduler honors the chosen concurrency and processes the whole batch")
        }
        capture.cancel()
        print("PASS: manual analysis, \(probe.peak) concurrent recognition workers, stable batched progress, pause and resume")
    }

    @MainActor
    static func connectFixture(_ gpu: GPUConnection, model: GPUModel) async throws -> GPUBackend {
        let worker = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Tests/gpu_fixture.py")
        let link = try GPUChannel(executable: URL(fileURLWithPath: "/usr/bin/env"), arguments: ["python3", "-B", worker.path])
        gpu.prepare(link, model: model)
        let deadline = ContinuousClock.now + .seconds(12)
        while gpu.busy {
            if ContinuousClock.now > deadline { gpu.disconnect(); throw ReviewError("Fixture handshake timed out.") }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let backend = gpu.ready, backend.model == model, gpu.transfer.contains("Mbps") else {
            throw ReviewError("Worker handshake failed: " + gpu.status)
        }
        return backend
    }

    @MainActor
    static func checkVisualRetrieval(directory: URL, models: URL, pictures: URL) async throws {
        let encoder = SigLIPEncoder(directory: models)
        let old = Date(timeIntervalSince1970: 1_500_000_000)
        let recent = Date(timeIntervalSince1970: 1_740_000_000)
        let items = [FixtureAsset("cat", recent), FixtureAsset("astronaut", old), FixtureAsset("slide", recent)].map(LibraryItem.init)
        actor Reads {
            var count = 0
            func load(_ asset: LibraryItem, from directory: URL) throws -> NSImage {
                count += 1
                if asset.id == "slide" {
                    return NSImage(size: CGSize(width: 900, height: 600), flipped: false) { bounds in
                        NSColor.white.setFill(); bounds.fill()
                        NSColor.systemBlue.setFill(); CGRect(x: 0, y: 485, width: 900, height: 115).fill()
                        ("Biology 101 • Lecture 4" as NSString).draw(at: CGPoint(x: 32, y: 510), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 48), .foregroundColor: NSColor.white])
                        for (index, line) in ["Cell division", "• Interphase and DNA replication", "• Phases of mitosis", "• Compare meiosis and mitosis", "Questions for next class"].enumerated() {
                            (line as NSString).draw(at: CGPoint(x: 45, y: 400 - 76 * index), withAttributes: [.font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.black])
                        }
                        return true
                    }
                }
                guard let image = NSImage(contentsOf: directory.appendingPathComponent(asset.id + ".png")) else {
                    throw ReviewError("Missing visual retrieval fixture.")
                }
                return image
            }
        }
        let reads = Reads()
        func open() -> ReviewModel {
            let model = ReviewModel(directory: directory, encoder: encoder, readItems: { items },
                                    loadImage: { asset, _, _ in try await reads.load(asset, from: pictures) })
            model.access = .authorized
            model.refresh()
            return model
        }
        func wait(_ model: ReviewModel, expected: Int) async throws {
            let clock = ContinuousClock(), end = clock.now + .seconds(60)
            while model.indexing || model.ranking || model.matches.count != expected || model.loading {
                if let error = model.error { throw ReviewError(error) }
                if clock.now > end { throw ReviewError("Timed out waiting for the semantic retrieval test.") }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        let first = open()
        first.search("a tabby cat")
        let deadline = ContinuousClock.now + .seconds(5)
        while first.scopeCount != 3 {
            if ContinuousClock.now >= deadline { throw ReviewError("Visual filter did not load") }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(await reads.count == 0 && !first.indexing, "visual navigation uses no photo previews")
        first.analyze(searchOnly: true)
        try await wait(first, expected: 3)
        try require(first.matches.first?.id == "cat" && first.scopeIndexed == 3, "actual SigLIP photo-to-text retrieval")
        first.search("an astronaut in a space suit")
        try await wait(first, expected: 3)
        try require(first.matches.first?.id == "astronaut", "a changed description reverses the ranking")
        first.search("School notes")
        try await wait(first, expected: 3)
        try require(first.matches.first?.id == "slide", "school-notes prompts rank a lecture slide first")
        first.toggle("slide")
        first.resultSort = .oldest
        try require(first.matches.first?.id == "astronaut" && first.selected == ["slide"], "chronological sort on semantic results")
        first.resultSort = .rank
        try require(first.matches.first?.id == "slide" && first.selected == ["slide"], "restore semantic rank after analysis")
        let second = open()
        second.search("an astronaut before 2020")
        try await wait(second, expected: 1)
        try require(second.matches.first?.id == "astronaut" && second.scopeCount == 1, "saved vectors and exact date filters")
        try require(await reads.count == 3, "subsequent searches and relaunch read no photo previews")
        // Exercise the entire worker transport, including the 1 MiB probe, without a GPU.
        let remote = try await connectFixture(first.gpu, model: .qwen)
        first.rerank(on: remote)
        while first.rerankProgress != nil { try await Task.sleep(for: .milliseconds(10)) }
        try require(first.matches.allSatisfy { $0.reasons[0].contains("Qwen") } &&
                    first.matches.first?.id != "slide" && first.selected == ["slide"], "Qwen reorders actual candidates without losing selection")
        first.search("an astronaut before 2020")
        try await wait(first, expected: 1)
        try require(first.matches.first?.reasons[0].contains("Qwen") == false, "reranking is scoped to its query")
        first.gpu.disconnect()
        let gpuDirectory = directory.appendingPathComponent("gpu-index")
        let gpuText = SigLIPEncoder(directory: models, space: .gpu384)
        let testStore = IndexStore(directory: gpuDirectory)
        let legacy = PhotoVector(stamp: items[0].stamp, values: try await encoder.text("a cat"), sourceModel: PhotoVector.legacyGPUModel)
        try await testStore.saveVector(legacy, id: items[0].id)
        try await testStore.saveVector(PhotoVector(stamp: items[2].stamp, values: try await encoder.text("another phrase")), id: items[2].id)
        let accelerated = ReviewModel(directory: gpuDirectory, encoder: encoder, gpuTextEncoder: gpuText, readItems: { items },
                                     loadImage: { asset, _, _ in try await reads.load(asset, from: pictures) })
        accelerated.access = .authorized
        accelerated.refresh()
        accelerated.search("photos of cats")
        while accelerated.scopeCount != 3 { try await Task.sleep(for: .milliseconds(10)) }
        _ = try await connectFixture(accelerated.gpu, model: .siglip)
        try require(accelerated.scopeIndexed == 0 && accelerated.eligibleForAnalysis(AnalysisOptions(), searchOnly: true).count == 3, "224 rows remain eligible for GPU upgrades")
        let preview = try GPUPreview.jpeg(try await reads.load(items[0], from: pictures), model: .siglip)
        guard let rep = NSBitmapImageRep(data: preview), rep.pixelsWide == 384, rep.pixelsHigh == 384 else {
            throw ReviewError("GPU preview did not contain 384 x 384 pixels.")
        }
        accelerated.analyze(options: AnalysisOptions(limit: 2), searchOnly: true)
        try await wait(accelerated, expected: 3)
        accelerated.gpu.disconnect()
        let stored = try await testStore.loadIndexes()
        let ids = Set(items.map(\.id))
        let gpuScores = try stored[.gpu384]?.scores(prompts: [[1] + [Float](repeating: 0, count: 767)], ids: ids)
        try require(gpuScores?.count == 2 && gpuScores?.values.allSatisfy { $0 == 1 } == true &&
                    stored[.base224]?.stamp(for: items[0].id) == legacy.stamp,
                    "limited GPU upgrade persists alongside the legacy row")
        accelerated.search("another phrase")
        try await wait(accelerated, expected: 3)
        try require(accelerated.error == nil && accelerated.matches.first?.id == items[2].id, "mixed offline ranking uses the matching text encoders and returns each photo once")
        let offline = ReviewModel(directory: gpuDirectory, encoder: encoder, gpuTextEncoder: gpuText, readItems: { items })
        offline.access = .authorized
        offline.refresh()
        offline.search("school notes before 2020")
        try await wait(offline, expected: 1)
        try require(offline.matches.first?.id == "astronaut", "reopened 384 index ranks with the paired offline encoder and date scope")
        for bad in ["-oProxyCommand=x", "host name", "me@pc;cmd"] {
            try require((try? GPUChannel.arguments(host: bad, windows: true)) == nil, "invalid SSH destination")
        }
        print("PASS: worker handshake, transfer probe, both GPU paths, scope, selection and offline cache")
        print("PASS: real SigLIP 2 retrieval, reversed ranking, school-notes retrieval, disk cache across reopen and date scoping")
    }

    @MainActor
    static func checkPickedBatch(directory: URL, calendar: Calendar) async throws {
        let catalog = PickedCatalog(directory: directory.appendingPathComponent("Chosen Photos"))
        let generation = UUID(), folder = catalog.directory.appendingPathComponent(generation.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = calendar.date(from: DateComponents(year: 2026, month: 3, day: 8))!
        let nextDay = calendar.date(byAdding: .day, value: 1, to: base)!
        func preview(_ name: String, color: NSColor) throws -> PickedEntry {
            let sample = NSImage(size: NSSize(width: 64, height: 48), flipped: false) { bounds in color.setFill(); bounds.fill(); return true }
            let url = directory.appendingPathComponent(name + ".tiff")
            try sample.tiffRepresentation!.write(to: url)
            return try PickedCatalog.importPreview(url, originalID: name, into: folder)
        }
        var entries: [PickedEntry] = []
        for (i, color) in [NSColor.red, .blue, .green, .white].enumerated() {
            let imported = try preview("fixture-\(i)", color: color)
            let dates: [Date?] = [base, nextDay.addingTimeInterval(-1), nextDay, nil]
            entries.append(PickedEntry(filename: imported.filename, originalID: imported.originalID, date: dates[i],
                                       screenshot: false, stamp: imported.stamp))
        }
        try catalog.commit(.init(generation: generation, entries: entries))
        try await catalog.replace(with: [])  // Cancelled picker leaves the previous selection intact.
        let highEvidence = entries[0].stamp
        final class LibraryReads: @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            func read() -> [LibraryItem] { lock.withLock { calls += 1 }; return [] }
            var count: Int { lock.withLock { calls } }
        }
        let library = LibraryReads()
        let model = ReviewModel(directory: directory, readItems: library.read, recognize: { _, stamp, _ in
            Recognition(stamp: stamp, notes: "Fixture", memes: nil, noteEvidence: stamp == highEvidence ? 3 : 1)
        })
        func until(_ predicate: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(6)
            while !predicate() {
                if ContinuousClock.now >= deadline { throw ReviewError("Picked-photo test timed out. " + (model.error ?? "")) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        model.searchMode = .categories
        model.search("school notes before 2027")
        model.refresh()
        try await until { model.total == 4 && !model.loading }
        try require(model.selectedOnly && model.connected && !model.libraryAuthorized && model.indexed == 0, "picker mode works without read/write authorization")
        let limited = AnalysisOptions(start: base, through: base, limit: 1, calendar: calendar)
        let eligible = model.eligibleForAnalysis(limited, searchOnly: true)
        try require(eligible.map(\.id) == [entries[1].id, entries[0].id], "inclusive capture-day range on a daylight-saving boundary")
        model.analyze(options: limited, searchOnly: true)
        try await until { !model.indexing }
        try require(model.progress.total == 1 && model.matches.map(\.id) == [entries[1].id], "custom limit caps actual preview loads and analysis")
        let uncapped = AnalysisOptions(start: base, through: base, limit: 999, calendar: calendar)
        model.analyze(options: uncapped, searchOnly: true)
        try await until { !model.indexing }
        try require(model.progress.total == 1 && model.matches.count == 2, "larger limit clamps to remaining uncached photos")
        model.toggle(entries[0].id)
        model.resultSort = .newest
        try require(model.matches.first?.id == entries[1].id, "newest-first order")
        model.resultSort = .rank
        try require(model.matches.first?.id == entries[0].id && model.selected == [entries[0].id], "category evidence ranking preserves selection")
        model.resultSort = .oldest
        try require(model.matches.first?.id == entries[0].id, "oldest-first order")
        let invalid = AnalysisOptions(start: nextDay, through: base, limit: 0, calendar: calendar)
        model.analyze(options: invalid, searchOnly: true)
        try require(!model.indexing && !invalid.valid, "invalid range and count cannot start a batch")
        model.clearPickedPhotos()
        try await until { !model.loading && model.total == 0 }
        try require(try catalog.items().isEmpty && !FileManager.default.fileExists(atPath: folder.path), "clearing chosen scope drops previews and scoped index")
        try require(library.count == 0 && model.selectedOnly, "opening, searching, analyzing and clearing never enumerate the full library")
        print("PASS: selected-only scope and import, date bounds, batch limit, sort and preserved selection")
    }

    static func run() async throws {
        var parser = SearchParser()
        parser.calendar.timeZone = TimeZone(identifier: "America/New_York")!
        func date(_ y: Int, _ m: Int, _ d: Int) -> Date { parser.calendar.date(from: DateComponents(year: y, month: m, day: d))! }
        parser.now = date(2026, 11, 30)
        let scoped = try parser.parse("Find school notes from before September 2020, plus all screenshots and memes.")
        try require(scoped.count == 3 && scoped[0].end == date(2020, 9, 1) && scoped[1].end == nil && scoped[2].end == nil, "per-category dates")
        let record = Recognition(stamp: 0, notes: "Course-related wording", memes: "Common meme caption")
        let atCutoff = Match.reasons(date: date(2020, 9, 1), screenshot: true, record: record, rules: scoped)
        try require(atCutoff.count == 2 && !atCutoff.joined().contains("School notes"), "exclusive boundary and overlapping categories")
        try require(Match.reasons(date: nil, screenshot: true, record: nil, rules: scoped) == ["Screenshot"], "undated assets")
        let samples: [(String, Date?, Date?)] = [
            ("Show me all my screenshots I took last year", date(2025, 1, 1), date(2026, 1, 1)),
            ("screenshots older than 6 months", nil, date(2026, 5, 30)),
            ("old school notes before September 1, 2020", nil, date(2020, 9, 1)),
            ("memes after 2020", date(2021, 1, 1), nil),
            ("screenshots since 2020-09-01", date(2020, 9, 1), nil),
            ("class notes from Feb 2024", date(2024, 2, 1), date(2024, 3, 1)),
            ("screenshots on or before 2024-02-29", nil, date(2024, 3, 1))
        ]
        for (query, start, end) in samples {
            let rule = try parser.parse(query)[0]
            try require(rule.start == start && rule.end == end, query)
        }
        for ambiguous in ["old notes", "screenshots and memes before 2020", "screenshots before 2023-02-29", "screenshots except memes", "everything", "screenshots before 2020 or screenshots after 2024"] {
            do { _ = try parser.parse(ambiguous); throw ReviewError("Unexpected parse: " + ambiguous) }
            catch let e as ReviewError where !e.message.hasPrefix("Unexpected parse") { }
        }
        let pair = try parser.parse("Screenshots before 2018 and memes after 2020")
        try require(pair.count == 2 && pair[1].start == date(2021, 1, 1), "different cutoffs")
        print("PASS: natural-language rules, ambiguous input, date boundaries and union matching")

        let draft = try AlbumDraft(name: "  Review  ", stamps: ["first": 1, "second": 2])
        try require(draft.name == "Review", "normalized album name")
        try draft.validate(current: ["second": 2, "first": 1], nameExists: false)
        for (stamps, exists) in [(["first": 1.0], false), (["first": 3.0, "second": 2.0], false), (draft.stamps, true)] {
            var rejected = false
            do { try draft.validate(current: stamps, nameExists: exists) } catch { rejected = true }
            try require(rejected, "stale or conflicting album save rejected")
        }
        print("PASS: review album preflight, stale selection and interrupted-save name protection")

        func line(_ text: String, _ y: Double) -> TextLine {
            TextLine(text: text, box: CGRect(x: 0.1, y: y, width: 0.7, height: 0.08))
        }
        let board = Recognizer.evaluate(lines: [], labels: ["whiteboard"], stamp: 1)
        let slide = Recognizer.evaluate(lines: [line("Week two", 0.8), line("• Method", 0.6), line("• Models", 0.4)], labels: [], stamp: 2)
        let meme = Recognizer.evaluate(lines: [line("I make a plan", 0.8), line("My cat has other plans", 0.1)], labels: [], stamp: 3)
        let plain = Recognizer.evaluate(lines: [], labels: ["lake"], stamp: 4)
        try require(board.notes != nil && slide.notes != nil && meme.memes != nil && plain.notes == nil && plain.memes == nil, "visual and text rules")
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try await checkQuickSearches(directory: scratch.appendingPathComponent("quick-searches"))
        try await checkPickedBatch(directory: scratch.appendingPathComponent("picked"), calendar: parser.calendar)
        try await checkParallelAnalysis(directory: scratch.appendingPathComponent("parallel"))
        try await checkSearchFlow(directory: scratch.appendingPathComponent("search-flow"))
        let store = IndexStore(directory: scratch)
        try await store.save(board, id: "one")
        try await store.save(meme, id: "one")
        let reopened = try await IndexStore(directory: scratch).load()
        try require(reopened.count == 1 && reopened["one"]?.stamp == 3, "resumable SQLite upsert")
        print("PASS: candidate scoring and persistent index reload")

        let detail = try parser.visualRules("find handwritten equations on paper before September 2020")
        try require(detail.first?.phrase == "handwritten equations on paper" && detail.first?.end == date(2020, 9, 1), "visual phrase and strict cutoff")
        try require(try parser.visualRules("lecture slides")[0].phrase == "lecture slides", "specific descriptions survive alias parsing")
        try require(try parser.visualRules("screenshots before 2020, plus all memes") == parser.parse("screenshots before 2020, plus all memes"), "existing scoped category union")
        if let models = ProcessInfo.processInfo.environment["PHOTO_REVIEW_TEST_MODELS"],
           let pictures = ProcessInfo.processInfo.environment["PHOTO_REVIEW_TEST_PICTURES"] {
            try await checkVisualRetrieval(directory: scratch.appendingPathComponent("semantic-test"),
                                           models: URL(fileURLWithPath: models), pictures: URL(fileURLWithPath: pictures))
        }

        if CommandLine.arguments.contains("--vision") {
            let image = NSImage(size: NSSize(width: 840, height: 600), flipped: false) { bounds in
                NSColor.white.setFill(); bounds.fill()
                for (idx, text) in ["Biology Lecture", "Learning objectives", "Photosynthesis and mitosis", "Homework assignment"].enumerated() {
                    (text as NSString).draw(at: CGPoint(x: 35, y: 490 - idx * 108), withAttributes: [.font: NSFont.systemFont(ofSize: 42), .foregroundColor: NSColor.black])
                }
                return true
            }
            let detected = try Recognizer.recognize(image: image, stamp: 9, matcher: ExampleMatcher(VisualExamples()))
            try require(detected.notes == "Course-related wording", "actual Vision OCR positive")
            let url = scratch.appendingPathComponent("fixture.tiff")
            try image.tiffRepresentation!.write(to: url)
            var examples = VisualExamples()
            try examples.replace(.notes, url: url)
            let similar = try Recognizer.recognize(image: image, stamp: 9, matcher: ExampleMatcher(examples))
            try require(similar.notes == "Visually similar to your school-note example", "archived reference print and similarity")
            print("PASS: real Vision OCR, image classification and feature-print matching on a generated lecture slide")
        }
    }
}
