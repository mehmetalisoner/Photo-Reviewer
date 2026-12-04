import SwiftUI

enum HoverPhase {
    case idle, waiting, expanded, closing

    func pointerChanged(inside: Bool) -> Self {
        if inside {
            if self == .closing { return .expanded }
            return self == .idle ? .waiting : self
        }
        return self == .expanded || self == .closing ? .closing : .idle
    }

    var delay: Duration? {
        switch self {
        case .waiting: return .milliseconds(320)
        case .closing: return .milliseconds(220)
        default: return nil
        }
    }
    var afterDelay: Self { self == .waiting ? .expanded : .idle }
}

struct HoverPhoto {
    let item: LibraryItem
    let thumbnail: NSImage
    let bounds: Anchor<CGRect>
    let phase: HoverPhase
}

struct HoverPhotosKey: PreferenceKey {
    static let defaultValue: [HoverPhoto] = []
    static func reduce(value: inout [HoverPhoto], nextValue: () -> [HoverPhoto]) {
        value.append(contentsOf: nextValue())
    }
}

struct HoverPreview: View {
    let photo: HoverPhoto
    let source: CGRect
    let workspace: CGSize
    let network: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var detail: NSImage?

    static func expandedFrame(from source: CGRect, in workspace: CGSize) -> CGRect {
        guard source.width > 0, source.height > 0 else { return source }
        let margin: CGFloat = 12
        let scale = min(3.4, min(580, max(1, workspace.width - 2 * margin)) / source.width,
                        min(475, max(1, workspace.height - 2 * margin)) / source.height)
        let width = source.width * scale, height = source.height * scale
        let x = max(margin, min(source.midX - width / 2, workspace.width - width - margin))
        let y = max(margin, min(source.midY - height / 2, workspace.height - height - margin))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    var body: some View {
        let expanded = photo.phase == .expanded
        let target = Self.expandedFrame(from: source, in: workspace)
        let frame = expanded || reduceMotion ? target : source
        Image(nsImage: detail ?? photo.thumbnail).resizable().scaledToFit()
            .frame(width: frame.width, height: frame.height)
            .background(.background)
            .clipShape(RoundedRectangle(cornerRadius: expanded ? 8 : 0))
            .shadow(color: .black.opacity(expanded ? 0.35 : 0), radius: 12, y: 4)
            .position(x: frame.midX, y: frame.midY)
            .opacity(expanded ? 1 : 0)
            .animation(.easeInOut(duration: expanded ? 0.22 : 0.16), value: expanded)
            .task(id: expanded ? network : nil) {
                guard expanded, detail == nil else { return }
                let loaded = try? await Pictures.load(photo.item, size: 1200, network: network)
                if !Task.isCancelled { detail = loaded }
            }
    }
}

struct PhotoInspector: View {
    let match: Match
    let network: Bool
    let selected: Bool
    let toggle: () -> Void
    let close: () -> Void
    @State private var zoom = 1

    var body: some View {
        let screen = NSApp?.keyWindow?.screen?.visibleFrame.size ?? CGSize(width: 1100, height: 800)
        VStack(alignment: .leading, spacing: 12) {
            GeometryReader { viewport in
                ScrollView([.horizontal, .vertical]) {
                    Picture(item: match.item, network: network, size: 3200)
                        .frame(width: viewport.size.width * CGFloat(zoom),
                               height: viewport.size.height * CGFloat(zoom))
                }.scrollDisabled(zoom == 1)
            }
            Text(match.reasons.joined(separator: " • ")).font(.headline).lineLimit(2)
            HStack {
                Text(match.item.date?.formatted(date: .long, time: .shortened) ?? "Unknown date")
                Spacer()
                Picker("Zoom", selection: $zoom) {
                    Text("Fit").tag(1)
                    Text("2×").tag(2)
                    Text("3×").tag(3)
                }.pickerStyle(.segmented).frame(width: 172)
                Button(selected ? "Deselect" : "Select", action: toggle)
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: min(1200, screen.width * 0.85), height: min(960, screen.height * 0.80))
        .onExitCommand(perform: close)
    }
}
