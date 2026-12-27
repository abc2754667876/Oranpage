import CoreData
import UniformTypeIdentifiers

// 只索引当前项目的目录和图片。等 WebKit 请求图片时再取二进制内容。
struct MarkdownImages: Equatable {
    struct Index: Equatable {
        var parents: [UUID: UUID] = [:]
        var children: [UUID: [String: Entry]] = [:]

        init(project: UUID, items: [Entry]) {
            for item in items where item.project == project && item.trashed == nil {
                guard let parent = item.parent, item.kind == .folder || item.kind == .image else { continue }
                if item.kind == .folder { parents[item.uid] = parent }
                children[parent, default: [:]][item.title.lowercased()] = item
            }
        }
    }

    let directory: UUID
    let index: Index

    func image(for source: String) -> Entry? {
        let path = source.prefix { $0 != "?" && $0 != "#" }
        guard let decoded = path.removingPercentEncoding, !decoded.hasPrefix("/"),
              !decoded.contains(":"), !decoded.contains("\\") else { return nil }
        var parts = decoded.lowercased().split(separator: "/")
        guard let name = parts.popLast() else { return nil }
        var folder = directory
        for part in parts {
            if part == "." { continue }
            if part == ".." {
                guard let parent = index.parents[folder] else { return nil }
                folder = parent
            } else {
                guard let next = index.children[folder]?[String(part)], next.kind == .folder else { return nil }
                folder = next.uid
            }
        }
        let files = index.children[folder]
        if let exact = files?[String(name)], exact.kind == .image { return exact }
        // 导入时 Desk 会去掉文件扩展名，保留名称中其余的点。
        let filename = String(name) as NSString
        guard UTType(filenameExtension: filename.pathExtension)?.conforms(to: .image) == true,
              let item = files?[filename.deletingPathExtension], item.kind == .image else { return nil }
        return item
    }
}
