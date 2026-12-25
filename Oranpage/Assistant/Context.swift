import Foundation
import PDFKit
import Vision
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
}

struct ReadingSource {
    let title: String
    let kind: Kind
    let content: String
    let payload: Data?
    let page: Int
    let offset: Double

    init(_ entry: Entry) {
        title = entry.title
        kind = entry.kind
        content = entry.content
        payload = entry.payload
        page = Int(entry.page)
        offset = entry.offset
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

    static func recognize(_ image: CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n") ?? ""
    }

    // Rank short passages locally so a long paper does not have to fit in the prompt.
    func excerpts(question: String, limit: Int) -> String {
        let words = question.lowercased().split { !$0.isLetter && !$0.isNumber }
        var terms = Set<String>()
        for word in words.prefix(40) where word.count > 1 {
            if word.first?.isASCII == true { terms.insert(String(word)) }
            else {
                let chars = Array(word.prefix(60))
                for i in 1..<chars.count { terms.insert(String(chars[(i-1)...i])) }
            }
        }
        var candidates: [(Int, Int, String)] = []
        func add(_ source: String, label: String, current: Bool) {
            var rest = source[...]
            while !rest.isEmpty && candidates.count < 900 {
                let chunk = rest.prefix(850)
                rest = rest.dropFirst(chunk.count)
                let lower = chunk.lowercased()
                let score = terms.reduce(0) { $0 + (lower.contains($1) ? 1 : 0) }
                let boost = current ? 2 : 0
                candidates.append((score + boost, candidates.count, label + chunk))
            }
        }
        if let doc = document() {
            let indexes = [page] + (0..<min(doc.pageCount, 300)).filter { $0 != page }
            for index in indexes where index >= 0 && index < doc.pageCount {
                if Task.isCancelled || candidates.count >= 900 { break }
                autoreleasepool {
                    guard let sheet = doc.page(at: index) else { return }
                    var text = sheet.string ?? ""
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, index == page,
                       let image = sheet.thumbnail(of: CGSize(width: 1500, height: 1900), for: .cropBox).bitmap {
                        text = Self.recognize(image)
                    }
                    add(text, label: "第 \(index + 1) 页\n", current: index == page)
                }
            }
        } else {
            add(content, label: "", current: false)
            let focus = Int(offset * Double(max(0, candidates.count - 1)))
            if candidates.indices.contains(focus) { candidates[focus].0 += 2 }
        }
        let selected = candidates.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 > $1.0 }
        let text = selected.prefix(6).map(\.2).joined(separator: "\n")
        return "《\(title)》\n" + (text.isEmpty ? "未识别到正文" : String(text.prefix(limit)))
    }
}
