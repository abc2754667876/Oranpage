import Foundation
import PDFKit
import Vision
import CryptoKit
import ImageIO

#if os(macOS)
import AppKit
typealias PlatformImage = NSImage
#else
import UIKit
typealias PlatformImage = UIImage
#endif

extension PlatformImage {
    var bitmap: CGImage? {
        #if os(macOS)
        return cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        return cgImage
        #endif
    }
}

struct Reference {
    var text: String
    var image: Data?
    var page: Int?
    var documentID: UUID?
}

struct ReadingFocus {
    var page: Int?
    var offset: Double?
    var text = ""
}

struct ReadingSource {
    let id: UUID
    let revision: String
    let title: String
    let kind: Kind
    let content: String
    let payload: Data?
    let page: Int
    let offset: Double

    init(_ entry: Entry) {
        id = entry.uid
        revision = "6-\(entry.modified.timeIntervalSinceReferenceDate.bitPattern)"
        title = entry.title
        kind = entry.kind
        content = entry.content
        payload = entry.payload
        page = Int(entry.page)
        offset = entry.offset
    }

    // Computed on the search actor, never while scrolling or listing documents.
    private var cachedVersion: String?
    func versioned() -> Self {
        var copy = self
        copy.cachedVersion = indexVersion
        return copy
    }

    var indexVersion: String {
        if let cachedVersion { return cachedVersion }
        let data = kind == .pdf || kind == .image ? payload ?? Data() : Data(content.utf8)
        return revision + "-elements2-" + kind.rawValue + "-" + Data(SHA256.hash(data: data)).base64EncodedString()
    }

    func document() -> PDFDocument? {
        guard let payload else { return nil }
        if kind == .pdf { return PDFDocument(data: payload) }
        guard let image = PlatformImage(data: payload), let sheet = PDFPage(image: image) else { return nil }
        let document = PDFDocument()
        document.insert(sheet, at: 0)
        return document
    }

    static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(encoder, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(encoder) else { return nil }
        return data as Data
    }

    func preview() -> Data? {
        guard kind == .image, let payload, let source = CGImageSourceCreateWithData(payload as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceThumbnailMaxPixelSize: 1280]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return Self.jpeg(image)
    }

    static func recognize(_ image: CGImage, level: VNRequestTextRecognitionLevel = .accurate) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n") ?? ""
    }
}
