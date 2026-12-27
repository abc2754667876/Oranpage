import CoreData
import ImageIO
import UniformTypeIdentifiers
import WebKit

@MainActor
final class MarkdownImageHandler: NSObject, WKURLSchemeHandler {
    var images: MarkdownImages?

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, url.host == "local", let path = url.query(percentEncoded: false),
              let item = images?.image(for: path), !item.isDeleted, let data = item.payload,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source), let mime = UTType(type as String)?.preferredMIMEType,
              mime.hasPrefix("image/") else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
