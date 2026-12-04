import SwiftUI

enum QuickSearchSelection: Equatable {
    case builtIn(Category)
    case saved(UUID)
}

struct QuickSearch: Codable, Identifiable, Equatable {
    var id = UUID()
    var name = ""
    var query: String
    var mode: SearchMode
    var edits: [Rule] = []
}

struct QuickSearchSheet: View {
    @State var draft: QuickSearch
    let original: QuickSearch?
    let save: (QuickSearch) throws -> Void
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(original == nil ? "Add quick search" : "Edit quick search").font(.title2.bold())
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow {
                    Text("Search method")
                    Picker("Search method", selection: $draft.mode) {
                        ForEach(SearchMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented)
                }
                GridRow {
                    Text("Search")
                    TextField("Search phrase", text: $draft.query).textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Sidebar name")
                    TextField(draft.query.trimmed.isEmpty ? "Optional" : draft.query, text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                }
            }
            if let original, !original.edits.isEmpty,
               original.query != draft.query.trimmed || original.mode != draft.mode {
                Text("The new search will use the dates in its search phrase.").font(.callout)
            }
            if let error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(original == nil ? "Add quick search" : "Save changes") {
                    do { try save(draft); dismiss() }
                    catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(draft.query.trimmed.isEmpty)
            }
        }.padding(22).frame(width: 446)
    }
}
