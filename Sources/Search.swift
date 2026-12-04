import Foundation

enum Category: String, CaseIterable, Identifiable, Codable {
    case screenshots = "Screenshots", notes = "School notes", memes = "Memes", visual = "Visual description"
    var id: Self { self }
    var icon: String {
        switch self { case .screenshots: return "rectangle.dashed"; case .notes: return "note.text"; case .memes: return "face.smiling"; case .visual: return "magnifyingglass" }
    }
}

struct ReviewError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Rule: Identifiable, Equatable, Codable {
    let category: Category
    var start: Date?
    var phrase: String?
    var end: Date?  // Exclusive boundary in the local calendar.
    var id: Category { category }
    func includes(_ date: Date?) -> Bool {
        guard let date else { return start == nil && end == nil }
        return (start.map { date >= $0 } ?? true) && (end.map { date < $0 } ?? true)
    }
    var description: String {
        func label(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .omitted) }
        switch (start, end) {
        case let (a?, b?): return "From \(label(a)) to before \(label(b))"
        case let (a?, nil): return "From \(label(a))"
        case let (nil, b?): return "Before \(label(b))"
        default: return "Any date"
        }
    }
}

extension String {
    func replacing(_ pattern: String, with value: String = "") -> String {
        replacingOccurrences(of: pattern, with: value, options: .regularExpression)
    }
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    func groups(_ pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let hit = regex.firstMatch(in: self, range: NSRange(startIndex..., in: self)) else { return nil }
        return (0..<hit.numberOfRanges).map { i in Range(hit.range(at: i), in: self).map { String(self[$0]) } ?? "" }
    }
}

struct SearchParser {
    var now = Date()
    var calendar = Calendar(identifier: .gregorian)
    private let help = "Try “screenshots before 2022”, “school notes from last year”, or “memes”. Use “plus” to give another category its own date."

    func parse(_ input: String) throws -> [Rule] {
        var s = input.lowercased().replacing(#"\s+"#, with: " ").trimmed
        s = s.replacing(#"[.?!]+$"#).replacing(#"^(please )?(find|show( me)?|search( for)?|look for|get|list|give me)\s+"#)
        s = s.replacing(#"\b(\d{1,2}),\s*(\d{4})\b"#, with: "$1 $2")
        s = s.replacing(#"\b(screen ?shots?|screen captures?)\b"#, with: "screenshots")
            .replacing(#"\b((school|class|lecture|course) notes?|notes|handwritten pages|whiteboards|lecture slides|course material)\b"#, with: "notes")
            .replacing(#"\bmemes?\b"#, with: "memes")
        // “plus” marks an explicit boundary. A trailing date after a plain list needs clarification.
        let sections = s.replacing(#"\s*,?\s*\bplus\b\s*"#, with: "|").components(separatedBy: "|")
        var rules: [Rule] = []
        for section in sections {
            let clauses = section.replacing(#"\s*,\s*(and\s+|or\s+)?|\s+and\s+|\s+or\s+(?!(?:before|after)\b)|\s*&\s*"#, with: "|").components(separatedBy: "|")
            var previousUnqualified = false
            for raw in clauses {
                let clause = raw.trimmed.replacing(#"^(all |the |my |of |pictures of |photos of )+"#)
                guard let hit = clause.groups(#"^(old |older )?(screenshots|notes|memes)\b(.*)$"#) else { throw ReviewError(help) }
                let cat: Category = hit[2] == "screenshots" ? .screenshots : hit[2] == "notes" ? .notes : .memes
                guard !rules.contains(where: { $0.category == cat }) else { throw ReviewError("Use one date filter per category.") }
                let suffix = hit[3].trimmed.replacing(#"^(that |which )?(i (took|saved|captured) |(taken|saved|captured) )"#)
                if !hit[1].isEmpty && suffix.isEmpty { throw ReviewError("What does “old” mean for \(cat.rawValue.lowercased())? Enter a cutoff such as “before September 2020”.") }
                if previousUnqualified && !suffix.isEmpty {
                    throw ReviewError("Which categories should the date apply to? Give each dated category a cutoff. Use “plus” to separate it from any undated categories.")
                }
                rules.append(try makeRule(cat, suffix))
                previousUnqualified = suffix.isEmpty
            }
        }
        return rules
    }

    func visualRules(_ input: String) throws -> [Rule] {
        // Preserve the existing meaning of compound rules, screenshot flags, and date scope.
        if let parsed = try? parse(input) {
            guard parsed.count == 1, let rule = parsed.first, rule.category != .screenshots else { return parsed }
            let specific = input.lowercased().groups(#"\b(whiteboards?|handwritten pages?|lecture slides?|course material)\b"#)?[1]
            return [Rule(category: .visual, start: rule.start, phrase: specific ?? rule.category.rawValue, end: rule.end)]
        }
        let text = input.lowercased().trimmed.replacing(#"[.?!]+$"#)
            .replacing(#"^(?:please )?(?:show me|find|search for|look for) +"#)
        guard !text.isEmpty else { throw ReviewError("Enter a description of the photos to find.") }
        if text.groups(#"^(?:all |my )*(?:old |older )?(?:school notes|class notes|notes|memes|screenshots)\b"#) != nil,
           text.groups(#"\b(?:plus|before|after|since|old|older|last year|last month)\b"#) != nil,
           text.groups(#"^(?:all |my )*(?:old |older )?(?:school notes|class notes|notes|memes|screenshots)(?:$| (?:from|before|after|since|and|or|plus|older|last)\b)"#) != nil {
            return try parse(input)
        }
        let qualifier = #"^(.+?)\s+((?:from )?(?:on or before|on or after|prior to|after|since|before|older than) .+|(?:from |in )?(?:last|this) (?:year|month)|(?:in|from|on) (?:[a-z]+ )?\d{4}(?:-\d{2}-\d{2})?)$"#
        if let parts = text.groups(qualifier) {
            var rule = try makeRule(.visual, parts[2])
            rule.phrase = parts[1].trimmed
            return [rule]
        }
        return [Rule(category: .visual, phrase: text)]
    }

    private func makeRule(_ cat: Category, _ suffix: String) throws -> Rule {
        var rule = Rule(category: cat)
        if suffix.isEmpty { return rule }
        let s = suffix.replacing(#"^from (before|after|last|this|since) "#, with: "$1 ")
        let today = calendar.startOfDay(for: now)
        if let hit = s.groups(#"^older than (\d{1,3}) (days?|weeks?|months?|years?)$"#), let n = Int(hit[1]), n > 0 {
            let units: [String: Calendar.Component] = ["d": .day, "w": .weekOfYear, "m": .month, "y": .year]
            rule.end = calendar.date(byAdding: units[String(hit[2].prefix(1))]!, value: -n, to: today)
            return rule
        }
        if let hit = s.groups(#"^(?:in |from )?(last|this) (year|month)$"#) {
            let unit: Calendar.Component = hit[2] == "year" ? .year : .month
            let current = calendar.dateInterval(of: unit, for: today)!
            let start = calendar.date(byAdding: unit, value: hit[1] == "last" ? -1 : 0, to: current.start)!
            rule.start = start
            rule.end = calendar.date(byAdding: unit, value: 1, to: start)
            return rule
        }
        guard let hit = s.groups(#"^(before|prior to|after|since|on or after|on or before|through|in|from|on) (.+)$"#),
              let (start, end) = period(hit[2]) else { throw ReviewError(help + " Dates can be a year, a month and year, or a full date such as 2022-09-01.") }
        switch hit[1] {
        case "before", "prior to": rule.end = start
        case "through", "on or before": rule.end = end
        case "after": rule.start = end
        case "since", "on or after": rule.start = start
        default: rule.start = start; rule.end = end
        }
        return rule
    }

    private func period(_ text: String) -> (Date, Date)? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.isLenient = false
        for (format, unit): (String, Calendar.Component) in [("yyyy", .year), ("MMMM yyyy", .month), ("MMM yyyy", .month), ("yyyy-MM-dd", .day), ("MMMM d yyyy", .day), ("MMM d yyyy", .day)] {
            formatter.dateFormat = format
            guard let start = formatter.date(from: text), formatter.string(from: start).lowercased() == text,
                  let end = calendar.date(byAdding: unit, value: 1, to: start) else { continue }
            return (start, end)
        }
        return nil
    }
}
