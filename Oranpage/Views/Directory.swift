import SwiftUI

struct Directory: View {
    var folder: Entry?
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var desk: Desk
    private var bin: Bool { desk.location == .trash }
    private var items: [Entry] {
        if bin { return library.trash }
        if let folder { return library.children(folder.uid) }
        return library.recent
    }
    private var heading: String {
        if bin { return "回收站" }
        if let folder { return folder.title }
        return library.children(nil).isEmpty ? "Oranpage" : "最近阅读"
    }

    var body: some View {
        if items.isEmpty {
            VStack(spacing: 22) {
                if bin {
                    Image(systemName: "trash").font(.system(size: 42, weight: .light)).foregroundStyle(.secondary)
                    Text("回收站为空").font(.title3.weight(.medium))
                } else {
                    PaperMark()
                    Text(heading).font(.system(size: 30, weight: .semibold, design: .rounded)).lineLimit(2)
                    actions
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let parent = library.find(folder?.parent) {
                        Button { desk.open(parent, in: library) } label: {
                            Label(parent.title, systemImage: "chevron.left")
                        }.buttonStyle(.plain).foregroundStyle(.secondary).padding(.bottom, 14)
                    }
                    Text(heading).font(.largeTitle.bold()).padding(.bottom, 20)
                    if !bin { actions.padding(.bottom, 26) }
                    ForEach(items, id: \.uid) { item in
                        Divider()
                        HStack(spacing: 12) {
                            Image(systemName: item.kind.icon)
                                .font(.title2.weight(.light)).frame(width: 28)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.title).font(.body.weight(.medium)).lineLimit(1)
                                HStack {
                                    if folder == nil, let parent = library.find(item.parent) {
                                        Text(parent.title).lineLimit(1)
                                    }
                                    Text(item.trashed ?? item.opened ?? item.modified, style: .date)
                                }.foregroundStyle(.secondary).font(.caption)
                            }
                            Spacer()
                            if bin {
                                Button("恢复") { library.toggleTrash(item) }.buttonStyle(.bordered)
                                Button(role: .destructive) { desk.deleting = item } label: {
                                    Label("永久删除", systemImage: "trash").labelStyle(.iconOnly)
                                }.buttonStyle(.borderless)
                            } else {
                                Menu { ItemActions(item: item) } label: {
                                    Image(systemName: "ellipsis").frame(width: 32, height: 38)
                                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            }
                        }
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                        .onTapGesture { if !bin { desk.open(item, in: library) } }
                        .contextMenu { if !bin { ItemActions(item: item) } }
                    }
                }.frame(maxWidth: 820).padding(28).frame(maxWidth: .infinity)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Button {
                if let folder { desk.prompt(.markdown, in: folder) }
                else { desk.prompt(.project) }
            } label: {
                Label(folder == nil ? "新建项目" : "新建文档", systemImage: "plus")
                    .padding(.horizontal, 16).frame(height: 40)
                    .foregroundStyle(Color.paper)
                    .background(Color.primary, in: Capsule())
            }
            Button { desk.pick(in: folder) } label: {
                Label("导入文件", systemImage: "square.and.arrow.down")
                    .padding(.horizontal, 16).frame(height: 40)
                    .background(.primary.opacity(0.065), in: Capsule())
            }
        }.font(.callout.weight(.medium)).buttonStyle(.plain)
    }
}

extension Color {
    static var paper: Color {
        #if os(macOS)
        Color(nsColor: .textBackgroundColor)
        #else
        Color(uiColor: .systemBackground)
        #endif
    }
}

struct PaperMark: View {
    var body: some View {
        ZStack {
            ForEach([-17.0, -6, 6], id: \.self) { angle in
                RoundedRectangle(cornerRadius: 9)
                    .fill(angle == 6 ? Color.paper : Color.primary.opacity(0.10))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(.primary.opacity(0.24), lineWidth: 1))
                    .overlay {
                        if angle == 6 {
                            VStack(alignment: .leading, spacing: 7) {
                                Image(systemName: "bookmark.fill").font(.title3).padding(.bottom, 4)
                                ForEach(0..<3) { n in
                                    Capsule().fill(.primary.opacity(0.65)).frame(width: n == 2 ? 30 : 49, height: 2)
                                }
                            }
                        }
                    }
                    .frame(width: 78, height: 98)
                    .rotationEffect(.degrees(angle))
                    .offset(x: angle * 0.8)
            }
        }.padding(10)
    }
}
