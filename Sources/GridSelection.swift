import Foundation

enum GridDirection { case left, right, up, down }

struct GridSelection {
    private(set) var cursor: String?
    private var anchor: String?
    private var verticalOrigin: (column: Int, width: Int)?
    // Keep selections made before the current Shift range, even when the range shrinks.
    private var baseline: Set<String>?

    mutating func focus(_ id: String?) {
        cursor = id
        anchor = id
        baseline = nil
        verticalOrigin = nil
    }

    mutating func move(_ direction: GridDirection, extending: Bool, ids: [String], columns: Int,
                       selected: Set<String>) -> Set<String> {
        guard !ids.isEmpty else { focus(nil); return [] }
        let current = cursor.flatMap { ids.firstIndex(of: $0) } ?? ids.firstIndex(where: selected.contains)
        let index = current ?? 0
        let width = max(1, columns)
        var next = index
        if current != nil || extending {
            switch direction {
            case .left, .right:
                verticalOrigin = nil
                next = min(ids.count - 1, max(0, index + (direction == .left ? -1 : 1)))
            case .up, .down:
                let column = verticalOrigin.flatMap { $0.width == width ? $0.column : nil } ?? index % width
                verticalOrigin = (column, width)
                let row = index / width
                let nextRow = row + (direction == .up ? -1 : 1)
                if (0...((ids.count - 1) / width)).contains(nextRow) {
                    next = min(ids.count - 1, nextRow * width + column)
                }
            }
        }

        guard extending else {
            cursor = ids[next]
            anchor = cursor
            baseline = nil
            return [ids[next]]
        }
        let start = anchor.flatMap { ids.firstIndex(of: $0) } ?? index
        if baseline == nil || anchor != ids[start] {
            anchor = ids[start]
            baseline = selected
        }
        cursor = ids[next]
        let range = min(start, next)...max(start, next)
        return selected.intersection(baseline ?? []).union(ids[range])
    }
}
