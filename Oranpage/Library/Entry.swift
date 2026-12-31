import CoreData
import UniformTypeIdentifiers

enum Kind: String, CaseIterable {
    case project, folder, markdown, text, pdf, image, chat, ink, relation

    var isDocument: Bool { [.markdown, .text, .pdf, .image].contains(self) }
    var isContainer: Bool { self == .project || self == .folder }

    var icon: String {
        switch self {
        case .project: return "books.vertical"
        case .folder: return "folder"
        case .markdown: return "doc.richtext"
        case .text: return "doc.plaintext"
        case .pdf: return "doc.text"
        case .image: return "photo"
        case .chat: return "bubble.left"
        case .ink: return "pencil"
        case .relation: return "link"
        }
    }

    static let types: [UTType] = [.pdf, .image, .plainText, UTType(filenameExtension: "md") ?? .text]

    static func imported(from url: URL) throws -> (Kind, Data, String) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let type = UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .pdf) == true { return (.pdf, data, "") }
        if type?.conforms(to: .image) == true { return (.image, data, "") }
        guard let source = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return (["md","markdown","mdown"].contains(url.pathExtension.lowercased()) ? .markdown : .text,
                Data(), source)
    }
}

@objc(Entry)
final class Entry: NSManagedObject {
    @NSManaged var uid: UUID
    @NSManaged var project: UUID
    @NSManaged var parent: UUID?
    @NSManaged var category: String
    @NSManaged var title: String
    @NSManaged var content: String
    @NSManaged var payload: Data?
    @NSManaged var trashed: Date?
    @NSManaged var modified: Date
    @NSManaged var opened: Date?
    @NSManaged var page: Int64
    @NSManaged var offset: Double

    var kind: Kind { Kind(rawValue: category) ?? .text }

    static func model() -> NSManagedObjectModel {
        let entity = NSEntityDescription()
        entity.name = "Entry"
        entity.managedObjectClassName = NSStringFromClass(Entry.self)
        // UUID links keep the hierarchy independent of CloudKit import order.
        func field(_ name: String, _ type: NSAttributeType, _ value: Any? = nil) -> NSAttributeDescription {
            let field = NSAttributeDescription()
            field.name = name
            field.attributeType = type
            field.isOptional = value == nil
            field.defaultValue = value
            field.allowsExternalBinaryDataStorage = type == .binaryDataAttributeType
            return field
        }
        entity.properties = [
            field("uid", .UUIDAttributeType), field("project", .UUIDAttributeType),
            field("parent", .UUIDAttributeType), field("category", .stringAttributeType, ""),
            field("title", .stringAttributeType, ""), field("content", .stringAttributeType, ""),
            field("payload", .binaryDataAttributeType), field("trashed", .dateAttributeType),
            field("modified", .dateAttributeType), field("opened", .dateAttributeType),
            field("page", .integer64AttributeType, 0), field("offset", .doubleAttributeType, 0)
        ]
        let model = NSManagedObjectModel()
        model.entities = [entity]
        return model
    }
}
