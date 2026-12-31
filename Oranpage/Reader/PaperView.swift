import CoreData
import SwiftUI
import PDFKit
import Combine
#if os(iOS)
import PencilKit
typealias PaperOverlay = UIView
#else
typealias PaperOverlay = NSView
#endif

private struct InkLayer: Codable {
    var strokes: Data
    var preview: Data
}

@MainActor
final class PaperController: NSObject, ObservableObject, PDFPageOverlayViewProvider {
    let view = PDFView()
    @Published var page = 0
    @Published var count = 0
    @Published var selection = ""
    @Published var drawing = false {
        didSet {
            view.isInMarkupMode = drawing
            #if os(iOS)
            updateTools()
            #endif
        }
    }
    private weak var library: Library?
    private weak var entry: Entry?
    private var tracking = false
    private var pendingCitation: Citation?
    private var observer: AnyCancellable?
    #if os(iOS)
    private var layers: [Int: PKCanvasView] = [:]
    private let picker = PKToolPicker()
    #endif

    func load(_ entry: Entry, library: Library) {
        guard self.entry == nil else { return }
        self.entry = entry
        self.library = library
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displayBox = .cropBox
        view.pageOverlayViewProvider = self
        view.autoScales = true
        #if os(iOS)
        view.backgroundColor = .secondarySystemBackground
        #else
        view.backgroundColor = .windowBackgroundColor
        #endif
        view.document = ReadingSource(entry).document()
        observer = NotificationCenter.default.publisher(for: .PDFViewSelectionChanged, object: view)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self else { return }
                self.selection = String((self.view.currentSelection?.string ?? "").prefix(3000))
            }
        DispatchQueue.main.async { [weak self] in
            guard let self, let document = view.document, !document.isLocked, document.pageCount > 0 else {
                library.error = "无法打开文档，请检查文件或密码保护"
                return
            }
            count = document.pageCount
            page = max(0, min(count - 1, Int(entry.page)))
            view.autoScales = true
            if let target = document.page(at: page) {
                let bounds = target.bounds(for: .cropBox)
                let y = entry.offset == 0 ? bounds.maxY : bounds.maxY - entry.offset * bounds.height
                view.go(to: PDFDestination(page: target, at: CGPoint(x: bounds.minX, y: y)))
            }
            tracking = true
            if let pendingCitation { reveal(pendingCitation) }
        }
    }

    func track() {
        guard tracking, let entry, !entry.isDeleted, entry.managedObjectContext != nil,
              view.bounds.height > 0 else { return }
        #if os(macOS)
        let top = view.isFlipped ? view.bounds.minY + 2 : view.bounds.maxY - 2
        #else
        let top = view.bounds.minY + 2
        #endif
        let anchor = CGPoint(x: view.bounds.midX, y: top)
        guard let sheet = view.page(for: anchor, nearest: true),
              let index = view.document?.index(for: sheet), index < count else { return }
        let bounds = sheet.bounds(for: .cropBox)
        let point = view.convert(anchor, to: sheet)
        let fraction = max(0, min(1, (bounds.maxY - point.y) / max(1, bounds.height)))
        if page != index { page = index }
        if entry.page != index || abs(entry.offset - fraction) > 0.001 {
            entry.page = Int64(index)
            entry.offset = fraction
            library?.scheduleSave()
        }
    }

    var selectionPage: Int? {
        guard let sheet = view.currentSelection?.pages.first else { return nil }
        return view.document?.index(for: sheet)
    }

    func readingFocus() -> ReadingFocus {
        let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        guard let sheet = view.page(for: center, nearest: true), let document = view.document else { return .init() }
        let bounds = sheet.bounds(for: .cropBox)
        let visible = view.convert(view.bounds, to: sheet).intersection(bounds)
        let offset = (bounds.maxY - visible.midY) / max(1, bounds.height)
        let band = CGRect(x: visible.minX, y: visible.midY - 32, width: visible.width, height: 64)
        let text = sheet.selection(for: band)?.string ?? ""
        return ReadingFocus(page: document.index(for: sheet), offset: max(0, min(1, offset)), text: text)
    }

    func reveal(_ citation: Citation) {
        guard tracking else { pendingCitation = citation; return }
        pendingCitation = nil
        let index = citation.page ?? 0
        guard let sheet = view.document?.page(at: index) else { return }
        view.highlightedSelections = []
        go(index)
        guard let text = sheet.string, !citation.snippet.isEmpty else { return }
        let start = min(text.count, max(0, citation.block - PassageStore.key(index)))
        let from = text.index(text.startIndex, offsetBy: start)
        let sample = String(citation.snippet.prefix(90))
        guard let match = text.range(of: sample, range: from..<text.endIndex) ?? text.range(of: sample),
              let target = sheet.selection(for: NSRange(match, in: text)) else { return }
        target.color = .systemYellow.withAlphaComponent(0.45)
        view.highlightedSelections = [target]
        view.go(to: target)
    }

    func go(_ index: Int) {
        guard index >= 0, index < count, let page = view.document?.page(at: index) else { return }
        view.go(to: page)
        track()
    }

    func crop(_ rect: CGRect) -> CGImage? {
        let clipped = rect.intersection(CGRect(origin: .zero, size: view.bounds.size))
        guard clipped.width > 6 && clipped.height > 6 else { return nil }
        #if os(macOS)
        var frame = clipped
        if !view.isFlipped { frame.origin.y = view.bounds.height - clipped.maxY }
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: frame) else { return nil }
        view.cacheDisplay(in: frame, to: bitmap)
        return bitmap.cgImage
        #else
        return UIGraphicsImageRenderer(size: clipped.size).image { _ in
            view.drawHierarchy(in: view.bounds.offsetBy(dx: -clipped.minX, dy: -clipped.minY), afterScreenUpdates: true)
        }.cgImage
        #endif
    }

    private func ink(_ index: Int) -> Entry? {
        library?.items.first { $0.kind == .ink && $0.parent == entry?.uid && $0.page == index }
    }

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> PaperOverlay? {
        guard let index = view.document?.index(for: page) else { return nil }
        let layer = ink(index)?.payload.flatMap { try? PropertyListDecoder().decode(InkLayer.self, from: $0) }
        #if os(iOS)
        if let existing = layers[index] { return existing }
        let canvas = PKCanvasView()
        canvas.tag = index
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.isScrollEnabled = false
        canvas.drawingPolicy = .pencilOnly
        canvas.tool = PKInkingTool(.pen, color: .black, width: 2)
        canvas.overrideUserInterfaceStyle = .light
        if let layer, let drawing = try? PKDrawing(data: layer.strokes) { canvas.drawing = drawing }
        canvas.delegate = self
        layers[index] = canvas
        picker.addObserver(canvas)
        return canvas
        #else
        guard let layer, let image = NSImage(data: layer.preview) else { return nil }
        let overlay = NSImageView()
        overlay.imageScaling = .scaleAxesIndependently
        overlay.image = image
        return overlay
        #endif
    }
}

#if os(iOS)
extension PaperController: PKCanvasViewDelegate {
    func pdfView(_ pdfView: PDFView, willDisplayOverlayView overlayView: UIView, for page: PDFPage) {
        if drawing { DispatchQueue.main.async { [weak self] in self?.updateTools() } }
    }

    func pdfView(_ pdfView: PDFView, willEndDisplayingOverlayView overlayView: UIView, for page: PDFPage) {
        guard let canvas = overlayView as? PKCanvasView else { return }
        picker.removeObserver(canvas)
        layers[canvas.tag] = nil
    }

    private func updateTools() {
        for canvas in layers.values {
            picker.setVisible(drawing, forFirstResponder: canvas)
            if !drawing { canvas.resignFirstResponder() }
        }
        if drawing { (layers[page] ?? layers.values.first)?.becomeFirstResponder() }
    }

    func canvasViewDrawingDidChange(_ canvas: PKCanvasView) {
        guard let entry, let library, entry.managedObjectContext != nil, !entry.isDeleted,
              canvas.bounds.width > 0, canvas.bounds.height > 0 else { return }
        let strokes = canvas.drawing
        let previous = ink(canvas.tag)
        guard !strokes.strokes.isEmpty || previous != nil else { return }
        let scale = min(2, 2200 / max(canvas.bounds.width, canvas.bounds.height))
        let preview = strokes.image(from: canvas.bounds, scale: scale).pngData() ?? Data()
        let layer = InkLayer(strokes: strokes.dataRepresentation(), preview: preview)
        let item = previous ?? library.create(.ink, "批注", in: entry)
        item.page = Int64(canvas.tag)
        item.modified = Date()
        item.payload = try? PropertyListEncoder().encode(layer)
        library.scheduleSave()
    }
}
#endif

struct PaperView: NativeView {
    let controller: PaperController
    let entry: Entry
    let library: Library
    #if os(macOS)
    func makeNSView(context: Context) -> PDFView {
        controller.load(entry, library: library)
        return controller.view
    }
    func updateNSView(_ view: PDFView, context: Context) {}
    #else
    func makeUIView(context: Context) -> PDFView {
        controller.load(entry, library: library)
        return controller.view
    }
    func updateUIView(_ view: PDFView, context: Context) {}
    #endif
}
