import SwiftUI
import WebKit

struct SolidWorksDrawingView: View {
    let sheets: [SolidWorksSheet]
    @ViewState private var selectedIndex = 0

    var body: some View {
        let index = min(selectedIndex, sheets.count - 1)
        let sheet = sheets[index]
        VStack(spacing: 8) {
            if sheets.count > 1 {
                Picker("图纸页", selection: $selectedIndex) {
                    ForEach(sheets.indices, id: \.self) { index in
                        Text("第 \(sheets[index].id) 页").tag(index)
                    }
                }
                .fixedSize()
                .accessibilityLabel("工程图图页")
            }
            if sheet.isPreview {
                Text("当前图页显示文件内嵌预览")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            DrawingPageWebView(sheet: sheet)
                .accessibilityLabel("SolidWorks 工程图第 \(sheet.id) 页")
        }
        .padding(8)
    }
}

private struct DrawingPageWebView: NSViewRepresentable {
    let sheet: SolidWorksSheet

    final class Coordinator {
        var displayed: Data?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsMagnification = true
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        guard context.coordinator.displayed != sheet.data else { return }
        context.coordinator.displayed = sheet.data
        let mime = sheet.isPreview ? "image/png" : "image/svg+xml"
        let data = sheet.data.base64EncodedString()
        webView.magnification = 1
        webView.loadHTMLString("""
        <!doctype html><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
        <style>
          body { margin: 0; text-align: center; background: #fff; }
          img { display: block; max-width: 100%; height: auto; margin: 0 auto; }
          img.vector { width: 100%; }
        </style>
        <img class="\(sheet.isPreview ? "preview" : "vector")" alt="工程图" src="data:\(mime);base64,\(data)">
        """, baseURL: nil)
    }
}
