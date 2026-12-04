import AppKit
import Photos
import Combine

struct AnalysisProgress: Equatable {
    let total: Int
    var processed = 0
    var unavailable = 0
    var cloudOnly = 0
}

@MainActor
final class AnalysisMeter: ObservableObject {
    @Published private(set) var snapshot = AnalysisProgress(total: 0)
    func publish(_ next: AnalysisProgress) {
        if snapshot != next { snapshot = next }
    }
}

enum AnalyzedPhoto {
    case recognized(Recognition)
    case encoded(PhotoVector)
    case unavailable(cloudOnly: Bool)
    case visionError(String)
}

// Only the active workers retain previews. A completion frees one slot for the next asset.
enum PhotoAnalysis {
    static let maximumWorkers = 16
    static let automaticWorkers: Int = {
        let system = ProcessInfo.processInfo
        let cap = system.physicalMemory <= 8 * 1024 * 1024 * 1024 ? 4 : 8
        return min(cap, max(1, system.activeProcessorCount / 2))
    }()

    static func workerCount(preference: Int) -> Int {
        preference <= 0 ? automaticWorkers : min(preference, maximumWorkers)
    }

    @MainActor
    static func run(_ items: [LibraryItem], workerPreference: Int = 0,
                    process: @escaping @Sendable (LibraryItem) async throws -> AnalyzedPhoto,
                    consume: (LibraryItem, AnalyzedPhoto) async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: (LibraryItem, AnalyzedPhoto).self) { group in
            var remaining = items.makeIterator()
            func submit(_ item: LibraryItem) {
                group.addTask(priority: .utility) {
                    try Task.checkCancellation()
                    return (item, try await process(item))
                }
            }
            for _ in 0..<min(workerCount(preference: workerPreference), items.count) {
                if let item = remaining.next() { submit(item) }
            }
            while let (item, output) = try await group.next() {
                try Task.checkCancellation()
                try await consume(item, output)
                try Task.checkCancellation()
                if let next = remaining.next() { submit(next) }
            }
        }
    }
}

struct AnalysisOptions {
    let start: Date?
    let endExclusive: Date?
    let limit: Int?
    let workerPreference: Int

    init(start: Date? = nil, through: Date? = nil, limit: Int? = nil, workerPreference: Int = 0, calendar: Calendar = .current) {
        self.start = start.map(calendar.startOfDay(for:))
        endExclusive = through.flatMap { calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: $0)) }
        self.limit = limit
        self.workerPreference = workerPreference
    }
    var valid: Bool {
        if let start, let endExclusive, start >= endExclusive { return false }
        return limit.map { $0 > 0 } ?? true
    }
    func includes(_ date: Date?) -> Bool {
        guard let date else { return start == nil && endExclusive == nil }
        return (start.map { date >= $0 } ?? true) && (endExclusive.map { date < $0 } ?? true)
    }
}
