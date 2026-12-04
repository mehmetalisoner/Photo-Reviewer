import SwiftUI

struct PhotoGrid: View {
    @ObservedObject var model: ReviewModel
    let expanded: Bool
    let hoverEnabled: Bool
    let inspect: (Match) -> Void
    @FocusState private var focused: Bool
    @State private var selection = GridSelection()

    var body: some View {
        GeometryReader { geometry in
            let spacing: CGFloat = 12
            let count = max(1, Int((geometry.size.width - 4 + spacing) / (152 + spacing)))
            let columns = Array(repeating: GridItem(.flexible(), spacing: spacing), count: count)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(model.matches) { match in
                            Tile(match: match, selected: model.selected.contains(match.id), network: model.network,
                                 hoverEnabled: hoverEnabled, photosOnly: expanded, toggle: {
                                     selection.focus(match.id)
                                     focused = true
                                     model.toggle(match.id)
                                 }, inspect: {
                                     selection.focus(match.id)
                                     inspect(match)
                                 })
                                .overlay {
                                    if focused && selection.cursor == match.id {
                                        RoundedRectangle(cornerRadius: 8)
                                            .inset(by: 3)
                                            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                                            .allowsHitTesting(false)
                                    }
                                }
                                .id(match.id)
                                .onAppear {
                                    if expanded, match.id == model.matches.last?.id,
                                       model.visualRule != nil, model.matches.count < model.rankedCount {
                                        model.showMore()
                                    }
                                }
                        }
                    }.padding(2)
                }
                .focusable()
                .focusEffectDisabled()
                .focused($focused)
                .accessibilityLabel("Photo results")
                .accessibilityHint("Use Shift and the arrow keys to select a range of photos.")
                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                    guard focused, press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
                    let direction: GridDirection
                    switch press.key {
                    case .leftArrow: direction = .left
                    case .rightArrow: direction = .right
                    case .upArrow: direction = .up
                    case .downArrow: direction = .down
                    default: return .ignored
                    }
                    model.selected = selection.move(direction, extending: press.modifiers.contains(.shift),
                                                    ids: model.matches.map(\.id), columns: count, selected: model.selected)
                    if let id = selection.cursor { scroll.scrollTo(id) }
                    return .handled
                }
                .onChange(of: focused) {
                    if !focused { selection.focus(selection.cursor) }
                }
                .onChange(of: model.resultSort) { selection.focus(selection.cursor) }
                .onChange(of: model.selected.isEmpty) {
                    if model.selected.isEmpty { selection.focus(selection.cursor) }
                }
                .onChange(of: model.rules) { selection.focus(nil) }
                .onChange(of: expanded) {
                    focused = true
                    if let id = selection.cursor { scroll.scrollTo(id) }
                }
            }
        }
    }
}
