import SwiftUI
import Photos

@main
struct PhotoReviewApp: App {
    @StateObject private var model = ReviewModel()
    var body: some Scene {
        Window("Photo Review", id: "review") {
            Workspace(model: model)
                .frame(minWidth: 885, minHeight: 620)
                .onAppear { NSApp.setActivationPolicy(.regular); NSApp.activate(ignoringOtherApps: true); model.start() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.start() }
        }
        .defaultSize(width: 1080, height: 740)
    }
}

private let accent = Color(red: 0.10, green: 0.48, blue: 0.39)

private struct ReviewControlStyle: ButtonStyle {
    let selected: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .fontWeight(selected ? .semibold : .regular)
            .foregroundStyle(selected ? Color.white : Color.primary)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(selected ? accent : Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(selected ? .white.opacity(0.55) : .secondary.opacity(0.55))
            }
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
    }
}

struct Workspace: View {
    @ObservedObject var model: ReviewModel
    @AppStorage("hoverPreviewsEnabled") private var hoverEnabled = true
    @State private var quickSearchDraft: QuickSearch?
    @State private var expanded = false
    @State private var albumSheet = false
    @State private var gpuSheet = false
    @State private var pickerOpen = false
    @State private var analysisScope: AnalysisScope?
    @State private var albumSnapshot: [String: Double] = [:]
    @State private var preview: Match?
    @State private var editing: Rule?
    @FocusState private var typing: Bool

    var body: some View {
        HStack(spacing: 0) {
            if !expanded {
                sidebar
                Divider()
            }
            VStack(alignment: .leading, spacing: 16) {
                if !expanded { searchControls }
                if let error = model.error, !albumSheet {
                    notice(error, icon: "exclamationmark.circle") { model.error = nil }
                }
                if let message = model.message {
                    notice(message, icon: "info.circle") { model.message = nil }
                }
                if model.importing {
                    emptyPanel("Preparing selected photos…", icon: "photo.stack", detail: "Saving previews for local review.")
                } else if !model.connected { accessPanel }
                else if model.loading && model.total == 0 {
                    emptyPanel("Reading your Photos library", icon: "photo.stack", detail: "Loading capture dates and screenshot metadata.")
                } else if model.rules.isEmpty {
                    emptyPanel("What would you like to review?", icon: "magnifyingglass", detail: "Type a search above, or choose a category in the sidebar.")
                } else {
                    if !expanded {
                        HStack {
                            Text(model.visualRule == nil ? "\(model.matches.count.formatted()) matches" : "Visual results · \(model.matches.count.formatted()) shown").font(.title3.bold()).monospacedDigit()
                            Spacer()
                            Picker("Sort", selection: $model.resultSort) {
                                ForEach(ResultSort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                            }.frame(width: 165)
                                .help(model.visualRule == nil ? "Best match ranks by the number of matching category signals." : "Best match ranks by similarity to your description.")
                            if model.selected.isEmpty {
                                Button(model.visualRule == nil ? "Select all" : "Select shown") {
                                    model.selected = Set(model.matches.map(\.id))
                                }.disabled(model.matches.isEmpty)
                            } else { clearSelectionButton }
                        }
                        if model.visualRule != nil {
                            GPURerankButton(model: model, gpu: model.gpu)
                        }
                        if model.usesVision && model.scopeIndexed < model.scopeCount && !model.indexing {
                            HStack {
                                Text("\(model.scopeIndexed.formatted()) of \(model.scopeCount.formatted()) \(model.visualCoverageLabel)")
                                    .monospacedDigit()
                                Spacer()
                                Button("Analyze eligible photos…") { analysisScope = .search }
                                    .disabled(model.loading || model.changingExample)
                            }.font(.callout)
                        }
                    }
                    if model.matches.isEmpty {
                        if model.ranking {
                            emptyPanel("Searching saved results…", icon: "magnifyingglass", detail: "")
                        } else if model.usesVision && model.scopeIndexed < model.scopeCount {
                            emptyPanel(model.indexing ? "Searching your photos…" : "No saved matches yet", icon: "magnifyingglass",
                                       detail: model.indexing ? "Matches appear as photos are analyzed." : "Choose Analyze eligible photos to check the remaining images.")
                        } else {
                            emptyPanel("No matching photos", icon: "photo.on.rectangle.angled", detail: "Try another category or edit the date filter above.")
                        }
                    } else {
                        PhotoGrid(model: model, expanded: expanded, hoverEnabled: hoverEnabled, inspect: { preview = $0 })
                    }
                    if !expanded && model.visualRule != nil && model.matches.count < model.rankedCount {
                        Button("Show next 100") { model.showMore() }
                    }
                    Divider()
                    HStack {
                        Button {
                            expanded.toggle()
                        } label: {
                            Label(expanded ? "Exit expanded view" : "Expand view",
                                  systemImage: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        }
                        .buttonStyle(ReviewControlStyle(selected: expanded))
                        .disabled(model.matches.isEmpty && !expanded)
                        .keyboardShortcut(expanded && !presentingSheet ? .cancelAction : nil)
                        Button { hoverEnabled.toggle() } label: {
                            Label("Hover previews", systemImage: hoverEnabled ? "checkmark.circle.fill" : "eye")
                        }
                        .buttonStyle(ReviewControlStyle(selected: hoverEnabled))
                        .accessibilityValue(hoverEnabled ? "On" : "Off")
                        .accessibilityAddTraits(hoverEnabled ? .isSelected : [])
                        .help(hoverEnabled ? "Turn off hover previews" : "Turn on hover previews")
                        Text("\(model.selected.count.formatted()) selected").font(.headline)
                        if expanded && !model.selected.isEmpty { clearSelectionButton }
                        Spacer()
                        Button { albumSnapshot = model.selectedSnapshot(); albumSheet = true; model.error = nil } label: { Label("Create review album…", systemImage: "rectangle.stack.badge.plus") }
                            .buttonStyle(.borderedProminent).disabled(model.selected.isEmpty || model.saving)
                    }
                }
            }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onChange(of: model.matches.isEmpty) {
            if model.matches.isEmpty { expanded = false }
        }
        .overlayPreferenceValue(HoverPhotosKey.self) { photos in
            if hoverEnabled && !presentingSheet {
                GeometryReader { workspace in
                    ForEach(photos, id: \.item.id) { photo in
                        HoverPreview(photo: photo, source: workspace[photo.bounds],
                                     workspace: workspace.size, network: model.network)
                            .zIndex(photo.phase == .expanded ? 1 : 0)
                    }
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .tint(accent)
        .sheet(isPresented: $pickerOpen) {
            LimitedPhotoPicker { results in
                pickerOpen = false
                if !results.isEmpty { Task { await model.usePickedPhotos(results) } }
            }.frame(minWidth: 680, minHeight: 520)
        }
        .sheet(item: $quickSearchDraft) { draft in
            let original = model.quickSearches.first { $0.id == draft.id }
            QuickSearchSheet(draft: draft, original: original) { try model.saveQuickSearch($0, replacing: original) }
        }
        .sheet(isPresented: $gpuSheet) { GPUSettings(gpu: model.gpu) }
        .sheet(item: $analysisScope) { scope in BatchOptionsSheet(model: model, scope: scope) }
        .sheet(isPresented: $albumSheet) { AlbumSheet(model: model, snapshot: albumSnapshot) }
        .sheet(item: $editing) { rule in FilterSheet(rule: rule) { model.edit($0) } }
        .sheet(item: $preview) { match in
            PhotoInspector(match: match, network: model.network, selected: model.selected.contains(match.id),
                           toggle: { model.toggle(match.id) }, close: { preview = nil })
        }
    }

    private var presentingSheet: Bool {
        gpuSheet || preview != nil || albumSheet || pickerOpen || analysisScope != nil || editing != nil || quickSearchDraft != nil
    }

    private var clearSelectionButton: some View {
        Button("Clear selection") { model.selected.removeAll() }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Photo Review", systemImage: "rectangle.stack.fill")
                .font(.system(size: 21, weight: .semibold, design: .rounded)).foregroundStyle(accent)
            Divider()
            HStack {
                Text("Quick searches").font(.headline)
                Spacer()
                Button {
                    quickSearchDraft = QuickSearch(query: "", mode: model.searchMode)
                } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add quick search").help("Add quick search")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach([Category.screenshots, .notes, .memes]) { cat in
                        quickSearchRow(cat.rawValue, icon: cat.icon, selection: .builtIn(cat)) {
                            model.search(cat.rawValue, source: .builtIn(cat))
                        }
                    }
                    ForEach(model.quickSearches) { entry in
                        quickSearchRow(entry.name, icon: "magnifyingglass", selection: .saved(entry.id)) { model.openQuickSearch(entry) }
                            .help(entry.query)
                            .contextMenu {
                                Button { quickSearchDraft = entry } label: {
                                    Label("Edit quick search…", systemImage: "pencil")
                                }
                                Button(role: .destructive) { model.removeQuickSearch(entry.id) } label: {
                                    Label("Delete quick search", systemImage: "trash")
                                }
                            }
                    }
                }.padding(.vertical, 2)
            }
            GPUConnectButton(gpu: model.gpu) { gpuSheet = true }
            libraryStatus
        }
        .padding(20).frame(width: 218).frame(maxHeight: .infinity)
        .background(.quaternary.opacity(0.42))
    }

    private func quickSearchRow(_ title: String, icon: String, selection: QuickSearchSelection,
                                action: @escaping () -> Void) -> some View {
        let active = model.activeQuickSearch == selection
        return Button { typing = false; action() } label: {
            HStack {
                Image(systemName: icon).frame(width: 22)
                Text(title).lineLimit(1).fontWeight(active ? .semibold : .regular)
                Spacer(minLength: 0)
                if active { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .padding(.horizontal, 6).padding(.vertical, 5)
            .foregroundStyle(active ? Color.white : Color.primary)
            .background(active ? accent : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder private var searchControls: some View {
        HStack(spacing: 10) {
            Text("Search method").fixedSize().accessibilityHidden(true)
            Picker("Search method", selection: Binding(get: { model.searchMode }, set: { mode in
                model.searchMode = mode
                if !model.query.trimmed.isEmpty { model.search(model.query) }
            })) {
                ForEach(SearchMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
        }
        Text("Search your photos").font(.system(size: 32, weight: .semibold, design: .rounded))
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(accent)
            TextField(model.searchMode == .visual ? "Handwritten equations on lined paper before 2022" : "Find screenshots before 2022, plus all memes", text: $model.query)
                .textFieldStyle(.plain).font(.title3).focused($typing)
                .onSubmit { model.search(model.query) }
            Button("Search") { model.search(model.query) }.buttonStyle(.borderedProminent)
                .disabled(model.query.trimmed.isEmpty)
        }.padding(10).background(.background, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.secondary.opacity(0.35)))
        if !model.query.trimmed.isEmpty || !model.rules.isEmpty {
            HStack(spacing: 8) {
                ForEach(model.rules) { rule in
                    Button { editing = rule } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Label(rule.phrase ?? rule.category.rawValue, systemImage: rule.category.icon).font(.headline)
                            Text(rule.description).font(.caption).foregroundStyle(.secondary)
                        }.padding(4)
                    }.help("Edit the date for \(rule.category.rawValue)")
                }
                Spacer()
                if !model.query.trimmed.isEmpty {
                    Button {
                        quickSearchDraft = QuickSearch(query: model.query.trimmed, mode: model.searchMode)
                    } label: { Label("Save quick search", systemImage: "plus").fixedSize() }
                        .buttonStyle(.borderedProminent)
                        .help("Save this search in the sidebar")
                }
            }
        }
    }

    private func notice(_ text: String, icon: String, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: icon); Text(text).fixedSize(horizontal: false, vertical: true)
            Spacer(); Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Dismiss message")
        }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
    }

    private var libraryStatus: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Photo library", systemImage: "photo.stack").font(.headline)
            if model.connected {
                Text(model.selectedOnly ? "\(model.total.formatted()) chosen photos" : "\(model.total.formatted()) accessible images").foregroundStyle(.secondary)
                Menu("Photo access…") {
                    Button(model.selectedOnly ? "Replace chosen photos…" : "Limited access · Choose photos…") { pickerOpen = true }
                    if model.selectedOnly {
                        Button("Clear chosen photos") { model.clearPickedPhotos() }
                        Button("Use Photos library…") { Task { await model.connect() } }
                    }
                }.disabled(model.indexing || model.saving || model.importing)
                Divider()
                Text("Analysis").font(.headline)
                BatchProgressView(meter: model.meter, running: model.indexing)
                if model.indexing {
                    Button("Pause analysis") { model.pause() }
                } else if model.indexed < model.total {
                    Button("Analyze categories…") { analysisScope = .categories }.disabled(model.loading || model.changingExample || model.importing)
                }
                Menu("Visual examples…") {
                    ForEach([Category.notes, .memes]) { cat in
                        Button("\(model.examples.reference(cat) == nil ? "Choose" : "Replace") \(cat.rawValue.lowercased()) example…") {
                            Task { await model.chooseExample(cat) }
                        }
                    }
                }.disabled(model.indexing || model.loading || model.changingExample)
                if !model.selectedOnly { Toggle("Allow iCloud downloads", isOn: $model.network).font(.caption).toggleStyle(.checkbox)
                    .help("Let Photos fetch images from iCloud for previews and on-device analysis.") }
                Button { model.refresh() } label: { Label("Refresh library", systemImage: "arrow.clockwise") }.disabled(model.loading)
            } else { Text("Awaiting Photos access").font(.callout).foregroundStyle(.secondary) }
        }
    }
    private var accessPanel: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "photo.stack").font(.system(size: 42)).foregroundStyle(accent)
            Text("Connect your Photos library").font(.title2.bold())
            Text("Search photos on this Mac and save your selections to a new album.").foregroundStyle(.secondary)
            Button("Limited access · Choose photos…") { pickerOpen = true }.buttonStyle(.borderedProminent)
            Text("Photo Review saves local previews of the photos you choose. You can replace or clear them later.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if model.access == .denied || model.access == .restricted {
                Text("Enable Photos access in System Settings → Privacy & Security → Photos.").font(.callout)
                Button("Open System Settings") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos")!) }
            } else {
                Button("Request full library access…") { Task { await model.connect() } }
            }
            Spacer()
        }.frame(maxWidth: .infinity)
    }

    private func emptyPanel(_ title: String, icon: String, detail: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.largeTitle).foregroundStyle(accent)
            Text(title).font(.title2.bold())
            Text(detail).foregroundStyle(.secondary)
        }.multilineTextAlignment(.center).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct BatchProgressView: View {
    @ObservedObject var meter: AnalysisMeter
    let running: Bool

    var body: some View {
        let progress = meter.snapshot
        if progress.total > 0 {
            VStack(alignment: .leading, spacing: 4) {
                Text(running ? "Current batch" : "Last batch").foregroundStyle(.secondary)
                ProgressView(value: Double(progress.processed), total: Double(progress.total))
                Text("\(progress.processed.formatted()) of \(progress.total.formatted()) processed")
                Text("\(progress.unavailable.formatted()) unavailable")
                    .foregroundStyle(.secondary).opacity(progress.unavailable == 0 ? 0 : 1)
                    .accessibilityHidden(progress.unavailable == 0)
            }.font(.caption).monospacedDigit().lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .transaction { $0.animation = nil }
        }
    }
}

struct Picture: View {
    let item: LibraryItem
    let network: Bool
    let size: CGFloat
    var hoverPhase: HoverPhase = .idle
    @State private var image: NSImage?
    @State private var failed = false
    var body: some View {
        ZStack {
            Color.secondary.opacity(0.08)
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
                    .anchorPreference(key: HoverPhotosKey.self, value: .bounds) { bounds in
                        hoverPhase == .idle ? [] : [HoverPhoto(item: item, thumbnail: image, bounds: bounds, phase: hoverPhase)]
                    }
            }
            else if failed { Label("Preview unavailable", systemImage: "icloud.slash").font(.caption).foregroundStyle(.secondary) }
            else { ProgressView().controlSize(.small) }
        }
        .task(id: "\(item.id)/\(item.stamp)/\(network)") {
            image = nil; failed = false
            do {
                let loaded = try await Pictures.load(item, size: size, network: network)
                if !Task.isCancelled { image = loaded }
            } catch { if !Task.isCancelled { failed = true } }
        }
    }
}

struct Tile: View {
    let match: Match
    let selected: Bool
    let network: Bool
    let hoverEnabled: Bool
    let photosOnly: Bool
    let toggle: () -> Void
    let inspect: () -> Void
    @State private var hoverPhase = HoverPhase.idle
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Picture(item: match.item, network: network, size: 350, hoverPhase: hoverPhase).frame(height: photosOnly ? 156 : 130)
                    .contentShape(Rectangle())
                    .gesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { tap in
                        switch tap {
                        case .first: inspect()
                        case .second: toggle()
                        }
                    })
                    .accessibilityHidden(true)
                    .overlay(alignment: .topLeading) {
                        Button(action: toggle) {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle").font(.title3)
                                .foregroundStyle(selected ? accent : Color.secondary)
                                .background(.regularMaterial, in: Circle())
                        }.buttonStyle(.plain).padding(6)
                            .accessibilityLabel(selected ? "Deselect photo" : "Select photo")
                    }
                Button(action: inspect) { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    .buttonStyle(.bordered).controlSize(.small).padding(4).help("Inspect photo")
            }
            .onHover { inside in
                if hoverEnabled { hoverPhase = hoverPhase.pointerChanged(inside: inside) }
            }
            .onChange(of: hoverEnabled) { if !hoverEnabled { hoverPhase = .idle } }
            .task(id: hoverPhase) {
                let phase = hoverPhase
                guard let delay = phase.delay else { return }
                do { try await Task.sleep(for: delay) } catch { return }
                if hoverPhase == phase { hoverPhase = phase.afterDelay }
            }
            .onDisappear { hoverPhase = .idle }
            if !photosOnly {
                Text(match.item.date?.formatted(date: .abbreviated, time: .omitted) ?? "Unknown date").font(.headline).padding(.horizontal, 7)
                Text(match.reasons.joined(separator: " • ")).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).help(match.reasons.joined(separator: "\n")).padding(.horizontal, 7).padding(.bottom, 7)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? accent : .secondary.opacity(0.25), lineWidth: selected ? 2 : 1))
    }
}

struct AlbumSheet: View {
    @ObservedObject var model: ReviewModel
    let snapshot: [String: Double]
    @Environment(\.dismiss) var dismiss
    @State private var name = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Create a review album").font(.title2.bold())
            Text("Add \(snapshot.count.formatted()) selected images to a new album in Photos.")
            if model.selectedOnly && !model.libraryAuthorized {
                Text("Creating an album of existing originals requires Photos library access. macOS will ask for permission when you create the album. Search will stay limited to your chosen photos.").font(.callout)
            }
            TextField("New album name", text: $name).textFieldStyle(.roundedBorder)
            if let error = model.error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create album") { Task { if await model.saveAlbum(name: name, snapshot: snapshot) { dismiss() } } }
                    .keyboardShortcut(.defaultAction).disabled(name.trimmed.isEmpty || snapshot.isEmpty)
            }
        }.padding(24).frame(width: 420).disabled(model.saving).interactiveDismissDisabled(model.saving)
    }
}

struct FilterSheet: View {
    let rule: Rule
    let apply: (Rule) -> Void
    @Environment(\.dismiss) var dismiss
    @State private var hasStart: Bool
    @State private var hasEnd: Bool
    @State private var start: Date
    @State private var end: Date
    init(rule: Rule, apply: @escaping (Rule) -> Void) {
        self.rule = rule; self.apply = apply
        _hasStart = State(initialValue: rule.start != nil); _hasEnd = State(initialValue: rule.end != nil)
        _start = State(initialValue: rule.start ?? Date()); _end = State(initialValue: rule.end ?? Date())
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(rule.category.rawValue).font(.title2.bold())
            Toggle("On or after", isOn: $hasStart)
            if hasStart { DatePicker("Start date", selection: $start, displayedComponents: .date) }
            Toggle("Before", isOn: $hasEnd)
            if hasEnd { DatePicker("Exclusive cutoff", selection: $end, displayedComponents: .date) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply filter") {
                    apply(Rule(category: rule.category, start: hasStart ? Calendar.current.startOfDay(for: start) : nil, phrase: rule.phrase, end: hasEnd ? Calendar.current.startOfDay(for: end) : nil)); dismiss()
                }.keyboardShortcut(.defaultAction).disabled(hasStart && hasEnd && Calendar.current.startOfDay(for: start) >= Calendar.current.startOfDay(for: end))
            }
        }.padding(22).frame(width: 350)
    }
}


enum AnalysisScope: String, Identifiable {
    case search, categories
    var id: Self { self }
}

struct BatchOptionsSheet: View {
    @ObservedObject var model: ReviewModel
    let scope: AnalysisScope
    @Environment(\.dismiss) var dismiss
    @State private var useStart = false
    @State private var useEnd = false
    @State private var start = Date()
    @State private var through = Date()
    @State private var limitEnabled = false
    @State private var amount = "100"
    @AppStorage("analysisWorkerPreference") private var workerPreference = 0

    var body: some View {
        let options = AnalysisOptions(start: useStart ? start : nil, through: useEnd ? through : nil,
                                      limit: limitEnabled ? (Int(amount.trimmed) ?? 0) : nil,
                                      workerPreference: workerPreference)
        let remaining = model.eligibleForAnalysis(options, searchOnly: scope == .search).count
        let batchSize = min(options.limit ?? remaining, remaining)
        VStack(alignment: .leading, spacing: 14) {
            Text(scope == .search ? "Analyze eligible photos" : "Analyze school notes and memes").font(.title2.bold())
            if scope == .search && model.visualRule != nil {
                GPUAnalysisLabel(gpu: model.gpu)
            }
            Text(scope == .search ? "Use the current search filters and the capture dates below." : "Check unprocessed photos for category matches.").foregroundStyle(.secondary)
            HStack { Toggle("Start date", isOn: $useStart); Spacer(); DatePicker("Start date", selection: $start, displayedComponents: .date).labelsHidden().disabled(!useStart) }
            HStack { Toggle("End date (inclusive)", isOn: $useEnd); Spacer(); DatePicker("End date", selection: $through, displayedComponents: .date).labelsHidden().disabled(!useEnd) }
            HStack {
                Toggle("Limit number of photos", isOn: $limitEnabled)
                Spacer()
                TextField("Maximum", text: $amount).frame(width: 80).textFieldStyle(.roundedBorder).disabled(!limitEnabled)
            }
            Picker("Parallel photos", selection: $workerPreference) {
                Text("Automatic (\(PhotoAnalysis.automaticWorkers))").tag(0)
                ForEach(1...PhotoAnalysis.maximumWorkers, id: \.self) { Text(String($0)).tag($0) }
            }
            if options.valid {
                Text("\(batchSize.formatted()) of \(remaining.formatted()) eligible, unprocessed photos will be analyzed.").monospacedDigit()
                if limitEnabled { Text("The newest eligible photos are processed first.").font(.caption).foregroundStyle(.secondary) }
                if useStart || useEnd {
                    let undated = model.eligibleForAnalysis(AnalysisOptions(), searchOnly: scope == .search).filter { $0.date == nil }.count
                    if undated > 0 { Text("\(undated.formatted()) photos have no capture date and are outside this range.").font(.caption) }
                }
            } else {
                Text("Use a positive whole-number limit and an end date on or after the start date.").foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start analysis") {
                    if scope == .categories { model.search("school notes plus memes") }
                    model.analyze(options: options, searchOnly: scope == .search)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
                    .disabled(!options.valid || batchSize < 1 || model.loading || model.indexing || model.importing)
            }
        }.padding(24).frame(width: 455)
    }
}
