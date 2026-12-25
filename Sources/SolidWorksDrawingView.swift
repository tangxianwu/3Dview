import SwiftUI
import WebKit

private enum DrawingZoom {
    case out, fit, zoomIn
}

private struct DrawingZoomRequest: Equatable {
    let command: DrawingZoom
    let id = UUID()
}

struct SolidWorksDrawingView: View {
    let sheets: [SolidWorksSheet]
    @ViewState private var selectedIndex = 0
    @ViewState private var zoomRequest: DrawingZoomRequest?
    @ViewState private var showsPreview = false

    var body: some View {
        let index = min(selectedIndex, sheets.count - 1)
        let sheet = sheets[index]
        let isPreview = sheet.vector == nil || (showsPreview && sheet.preview != nil)
        VStack(spacing: 8) {
            HStack {
                if sheets.count > 1 {
                    Picker("图纸页", selection: $selectedIndex) {
                        ForEach(sheets.indices, id: \.self) { index in
                            Text("第 \(sheets[index].id) 页").tag(index)
                        }
                    }
                    .fixedSize()
                    .accessibilityLabel("工程图图页")
                }
                Spacer()
                if sheet.vector != nil && sheet.preview != nil {
                    Button(isPreview ? "切换到矢量图" : "查看内嵌预览") {
                        showsPreview.toggle()
                    }
                } else if isPreview {
                    Text("当前图页显示文件内嵌预览")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                zoomButton("缩小图纸", "minus.magnifyingglass", .out)
                zoomButton("适合窗口", "arrow.up.left.and.down.right.magnifyingglass", .fit)
                zoomButton("放大图纸", "plus.magnifyingglass", .zoomIn)
            }
            .padding(.horizontal, 8)
            if let data = isPreview ? sheet.preview : sheet.vector {
                DrawingPageWebView(data: data, isPreview: isPreview, zoomRequest: zoomRequest)
                    .accessibilityLabel("SolidWorks 工程图第 \(sheet.id) 页")
            }
        }
        .padding(8)
        .onChange(of: sheet.id) { showsPreview = false }
    }

    private func zoomButton(_ title: String, _ symbol: String, _ command: DrawingZoom) -> some View {
        Button {
            zoomRequest = DrawingZoomRequest(command: command)
        } label: {
            Label(title, systemImage: symbol).labelStyle(.iconOnly)
        }
        .help(title)
        .accessibilityLabel(title)
    }
}

private struct DrawingPageWebView: NSViewRepresentable {
    let data: Data
    let isPreview: Bool
    let zoomRequest: DrawingZoomRequest?

    final class Coordinator {
        var displayed: Data?
        var lastZoomRequest: DrawingZoomRequest?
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
        if context.coordinator.displayed == data {
            if let zoomRequest, zoomRequest != context.coordinator.lastZoomRequest {
                context.coordinator.lastZoomRequest = zoomRequest
                let center = CGPoint(x: webView.bounds.midX, y: webView.bounds.midY)
                switch zoomRequest.command {
                case .out: webView.setMagnification(max(1, webView.magnification / 1.4), centeredAt: center)
                case .fit: webView.magnification = 1
                case .zoomIn: webView.setMagnification(min(8, webView.magnification * 1.4), centeredAt: center)
                }
            }
            return
        }
        context.coordinator.displayed = data
        context.coordinator.lastZoomRequest = zoomRequest
        let mime = isPreview ? "image/png" : "image/svg+xml"
        let encoded = data.base64EncodedString()
        webView.magnification = 1
        webView.loadHTMLString("""
        <!doctype html><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
        <style>
          body { margin: 0; text-align: center; background: #fff; }
          img { display: block; width: 100%; height: 100vh; object-fit: contain; }
          img.preview { object-fit: scale-down; }
        </style>
        <img class="\(isPreview ? "preview" : "vector")" alt="工程图" src="data:\(mime);base64,\(encoded)">
        """, baseURL: nil)
    }
}
