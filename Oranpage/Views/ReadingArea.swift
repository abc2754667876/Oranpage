import SwiftUI

private enum Region: Hashable {
    case pane(Desk.Pane), strip(Desk.Pane), tab(UUID)
}

private struct ReadingFrames: PreferenceKey {
    static let defaultValue: [Region: CGRect] = [:]
    static func reduce(value: inout [Region: CGRect], nextValue: () -> [Region: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private extension View {
    func measure(_ region: Region) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(key: ReadingFrames.self, value: [region: proxy.frame(in: .named("readingArea"))])
            }
        }
    }
}

struct ReadingArea: View {
    private struct Drag {
        let id: UUID
        let point: CGPoint
    }

    private struct Target {
        let pane: Desk.Pane
        var before: UUID?
        let marker: CGRect
    }

    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var library: Library
    @State private var frames: [Region: CGRect] = [:]
    @GestureState private var drag: Drag?
    @GestureState private var resize: CGFloat?
    @SceneStorage("readingWidthRatio") private var widthRatio = 0.5
    @SceneStorage("readingHeightRatio") private var heightRatio = 0.5

    var body: some View {
        GeometryReader { area in
            let horizontal = area.size.width >= 610
            let ratio = horizontal ? $widthRatio : $heightRatio
            let length = max(0, (horizontal ? area.size.width : area.size.height) - PaneDivider.thickness)
            let minimum = min(horizontal ? 280 : 180, length / 2)
            let maximum = length - minimum
            let start = min(maximum, max(minimum, length * ratio.wrappedValue))
            let first = min(maximum, max(minimum, start + (resize ?? 0)))
            let layout = horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                column(.primary, entry: library.find(desk.primary), tabs: desk.primaryTabs)
                    .frame(width: desk.isSplit && horizontal ? first : nil,
                           height: desk.isSplit && !horizontal ? first : nil)
                if desk.isSplit {
                    PaneDivider(axis: horizontal ? .horizontal : .vertical, drag: $resize,
                                label: horizontal ? "左侧阅读区宽度" : "上方阅读区高度", length: first) { delta in
                        if maximum > minimum {
                            ratio.wrappedValue = min(maximum, max(minimum, start + delta)) / length
                        }
                    }
                    column(.secondary, entry: library.find(desk.secondary), tabs: desk.secondaryTabs)
                }
            }
        }
        .coordinateSpace(name: "readingArea")
        .onPreferenceChange(ReadingFrames.self) { frames = $0 }
        .overlay(alignment: .topLeading) {
            if let drag, let item = library.find(drag.id) {
                if let marker = target(for: drag)?.marker {
                    Group {
                        if marker.width == 2 { Capsule().fill(Color.accentColor) }
                        else { Rectangle().strokeBorder(Color.accentColor, lineWidth: 2) }
                    }
                    .frame(width: marker.width, height: marker.height)
                    .offset(x: marker.minX, y: marker.minY)
                    .allowsHitTesting(false)
                }
                Label(item.title, systemImage: item.kind.icon)
                    .font(.callout).lineLimit(1).frame(maxWidth: 170)
                    .padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
                    .position(x: drag.point.x, y: drag.point.y + 36).allowsHitTesting(false)
            }
        }
    }

    private func column(_ pane: Desk.Pane, entry: Entry?, tabs: [UUID]) -> some View {
        VStack(spacing: 0) {
            if desk.isSplit || !tabs.isEmpty {
                tabStrip(pane, tabs: tabs, selection: entry?.uid)
                Divider()
            }
            if let entry, entry.kind.isDocument {
                ReaderPane(entry: entry).id(entry.uid)
            } else if pane == .primary && (entry != nil || !desk.isSplit || desk.location == .recent) {
                Directory(folder: entry)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "rectangle.split.2x1").font(.title)
                    Text("拖入标签页或从侧栏打开文献").font(.callout)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { desk.focus(pane) }
                .overlay(alignment: .top) {
                    if desk.focusedPane == pane { Color.primary.frame(height: 2) }
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .measure(.pane(pane))
    }

    private func tabStrip(_ pane: Desk.Pane, tabs: [UUID], selection: UUID?) -> some View {
        let next = scrollTarget(pane, tabs: tabs)
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(tabs, id: \.self) { id in
                        if let entry = library.find(id) {
                            tab(entry, selected: id == selection)
                                .measure(.tab(id))
                                .id(id)
                        }
                    }
                }
                .frame(minHeight: 32)
                .padding(.horizontal, 12).padding(.vertical, 6)
            }
            .fixedSize(horizontal: false, vertical: true)
            .measure(.strip(pane))
            #if os(iOS)
            .scrollDisabled(drag != nil)
            #endif
            .task(id: next) {
                guard let next else { return }
                do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
                proxy.scrollTo(next)
            }
            .onAppear { if let selection { proxy.scrollTo(selection) } }
            .onChange(of: selection) { id in if let id { proxy.scrollTo(id) } }
        }
        .id(desk.isSplit)
    }

    private func scrollTarget(_ pane: Desk.Pane, tabs: [UUID]) -> UUID? {
        guard let point = drag?.point, let strip = frames[.strip(pane)], strip.contains(point) else { return nil }
        if point.x < strip.minX + 24 {
            return tabs.last { (frames[.tab($0)]?.minX ?? strip.minX) < strip.minX - 1 }
        }
        if point.x > strip.maxX - 24 {
            return tabs.first { (frames[.tab($0)]?.maxX ?? strip.maxX) > strip.maxX + 1 }
        }
        return nil
    }

    private func tab(_ entry: Entry, selected: Bool) -> some View {
        let id = entry.uid
        let move = DragGesture(minimumDistance: 5, coordinateSpace: .named("readingArea"))
        return HStack(spacing: 6) {
            Button { desk.open(entry, in: library) } label: {
                Label(entry.title, systemImage: entry.kind.icon).lineLimit(1).frame(maxWidth: 170)
            }
            Button { desk.close(id, in: library) } label: {
                Image(systemName: "xmark").font(.caption).frame(width: 22, height: 26)
            }.accessibilityLabel("关闭标签页")
        }
        .font(.callout)
        .buttonStyle(.plain)
        .padding(.leading, 10).padding(.trailing, 3).padding(.vertical, 3)
        .background(.primary.opacity(selected ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .opacity(drag?.id == id ? 0.4 : 1)
        #if os(macOS)
        .highPriorityGesture(move.updating($drag) { value, state, _ in
            state = Drag(id: id, point: value.location)
        }.onEnded { finish(Drag(id: id, point: $0.location)) })
        #else
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.22).sequenced(before: move)
            .updating($drag) { value, state, _ in
                if case .second(true, let event?) = value { state = Drag(id: id, point: event.location) }
            }.onEnded { value in
                if case .second(true, let event?) = value { finish(Drag(id: id, point: event.location)) }
            })
        #endif
        .contextMenu { ItemActions(item: entry) }
    }

    private func target(for drag: Drag) -> Target? {
        for pane in [Desk.Pane.primary, .secondary] {
            guard let bounds = frames[.pane(pane)], bounds.contains(drag.point),
                  let strip = frames[.strip(pane)] else { continue }
            let tabs = pane == .primary ? desk.primaryTabs : desk.secondaryTabs
            guard strip.contains(drag.point) else {
                return tabs.contains(drag.id) ? nil : Target(pane: pane, marker: bounds)
            }
            var x = strip.minX + 12
            var before: UUID?
            for id in tabs {
                guard let frame = frames[.tab(id)] else { continue }
                if drag.point.x < frame.midX {
                    before = id
                    x = frame.minX - 2.5
                    break
                }
                x = frame.maxX + 2.5
            }
            x = min(strip.maxX - 1, max(strip.minX + 1, x))
            return Target(pane: pane, before: before, marker: CGRect(x: x - 1, y: strip.midY - 15, width: 2, height: 30))
        }
        return nil
    }

    private func finish(_ drag: Drag) {
        guard let target = target(for: drag) else { return }
        desk.moveTab(drag.id, to: target.pane, before: target.before)
    }
}
