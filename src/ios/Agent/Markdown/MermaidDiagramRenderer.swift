//
//  MermaidDiagramRenderer.swift
//  Minis
//
//  [feat-opencode-import] Renders a mermaid diagram (the body of a ```mermaid
//  fence) to a UIImage.
//
//  Structured after KaTeXRenderer on purpose — same offscreen WKWebView, same
//  request queue, same snapshot-and-crop — so the two share one set of
//  failure modes we have already learned to handle (blank snapshots on
//  alpha=0 views, no-window-yet at launch, load failures).
//
//  Where it differs, the difference is deliberate:
//  - No bitmap post-processing. KaTeX has to snapshot black-on-white and
//    hand-invert for dark mode; mermaid has a real dark theme and a
//    transparent background, so the snapshot comes out correct as-is.
//  - Longer timeout (5s vs 3s): mermaid lays out text-measured boxes with
//    fonts, which takes materially longer than one formula.
//

import UIKit
import WebKit

private let mermaidLogger = AppLogger(category: "MermaidDiagram")

final class MermaidDiagramRenderer: NSObject {
    static let shared = MermaidDiagramRenderer()

    private var webView: WKWebView?
    private var isReady = false

    /// Cache rendered images keyed by source + colour scheme. Diagrams repeat
    /// across re-parses of the same message far more than formulas do (the
    /// whole document is re-parsed on every streaming delta).
    private let cache = NSCache<NSString, MermaidRenderResult>()

    private var pendingCompletion: ((UIImage?, CGSize) -> Void)?
    private var pendingTimeout: DispatchWorkItem?
    private var requestQueue: [(source: String, fontSize: CGFloat, completion: (UIImage?, CGSize) -> Void)] = []
    private var isRendering = false

    /// CSS font size for diagram labels. Matches the chat theme base font, so
    /// a diagram reads at the same size as the code blocks around it.
    static let defaultFontSize: CGFloat = 15

    /// Longest diagram we accept before rendering. A pasted 200-line diagram
    /// is a mistake, not a chart, and mermaid will happily spend 30s on it.
    static let maxSourceChars = 20_000

    override private init() {
        cache.countLimit = 60
        super.init()
    }

    // MARK: - Public API

    /// Pre-create the WKWebView and load mermaid so the first diagram is not
    /// slow. Called where KaTeXRenderer.warmUp() is called (app launch).
    func warmUp() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.webView == nil else { return }
            self.setupWebView()
        }
    }

    func render(source: String, fontSize: CGFloat = MermaidDiagramRenderer.defaultFontSize, completion: @escaping (UIImage?, CGSize) -> Void) {
        let isDark = UITraitCollection.current.userInterfaceStyle == .dark
        let key = "\(isDark ? "dk:" : "lt:"):\(Int(fontSize)):\(source)"
        if let cached = cache.object(forKey: key as NSString) {
            DispatchQueue.main.async { completion(cached.image, cached.size) }
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.requestQueue.append((source, fontSize, completion))
            self.processNextRequest()
        }
    }

    // MARK: - Internal

    private func processNextRequest() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isRendering, !requestQueue.isEmpty else { return }
        if webView == nil {
            setupWebView()
            return
        }
        guard isReady else { return }

        isRendering = true
        let req = requestQueue.removeFirst()
        executeRender(source: req.source, fontSize: req.fontSize, completion: req.completion)
    }

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        let contentController = WKUserContentController()
        contentController.add(self, name: "diagramRendered")
        config.userContentController = contentController
        // [T-ios-mac-uncaught-nsexception] Same undocumented KVC key as
        // KaTeXRenderer, same reason it is wrapped: if a WebKit release drops
        // it, setting it is an NSUnknownKeyException, Swift cannot catch ObjC
        // exceptions, and the process dies. Failing here costs mermaid its
        // local-file access (the bundled mermaid.min.js) — the diagram falls
        // back to its source text — which is acceptable; dying is not.
        SafeKVCSetTrue.apply(config.preferences, key: "allowFileAccessFromFileURLs")

        // Offscreen, not alpha=0: iOS skips compositing near-invisible views and
        // takeSnapshot then returns a blank image (learned on the KaTeX path).
        let wv = WKWebView(frame: CGRect(x: -2048, y: -2048, width: 1024, height: 512), configuration: config)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.isUserInteractionEnabled = false
        wv.navigationDelegate = self
        self.webView = wv

        attachToWindow(wv)

        guard let htmlURL = Bundle.main.url(forResource: "mermaid-render", withExtension: "html", subdirectory: "Mermaid") else {
            mermaidLogger.error("mermaid-render.html not found in bundle")
            drainQueueWithError()
            return
        }
        wv.loadFileURL(htmlURL, allowingReadAccessTo: htmlURL.deletingLastPathComponent())
    }

    private func executeRender(source: String, fontSize: CGFloat, completion: @escaping (UIImage?, CGSize) -> Void) {
        guard let wv = webView else {
            isRendering = false
            completion(nil, .zero)
            processNextRequest()
            return
        }

        guard source.count <= MermaidDiagramRenderer.maxSourceChars else {
            isRendering = false
            completion(nil, .zero)
            processNextRequest()
            return
        }

        pendingCompletion = completion

        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async {
                mermaidLogger.warning("render timeout (\(source.count) chars)")
                self.finishRender(image: nil, size: .zero)
            }
        }
        pendingTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: timeout)

        // Escaped for embedding in a JS string literal. Mermaid source is
        // usually plain text, but a diagram can legitimately contain quotes and
        // backslashes (edge labels), and an unescaped one silently truncates.
        let escaped = source
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "")
        let isDark = UITraitCollection.current.userInterfaceStyle == .dark
        let maxWidth: CGFloat = 900
        let js = "renderDiagram('\(escaped)', \(isDark), \(Int(fontSize)), \(Int(maxWidth)))"
        wv.evaluateJavaScript(js) { _, error in
            if let error {
                mermaidLogger.error("JS error: \(error.localizedDescription)")
            }
        }
    }

    private func finishRender(image: UIImage?, size: CGSize) {
        dispatchPrecondition(condition: .onQueue(.main))
        pendingTimeout?.cancel()
        pendingTimeout = nil
        let completion = pendingCompletion
        pendingCompletion = nil
        isRendering = false
        completion?(image, size)
        processNextRequest()
    }

    /// Attach to the key window so takeSnapshot has a live rendering context.
    /// Same retry ladder as KaTeXRenderer: at launch there may be no window yet.
    private func attachToWindow(_ wv: WKWebView, retries: Int = 10) {
        if let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first,
           let keyWindow = windowScene.windows.first(where: { $0.isKeyWindow }) ?? windowScene.windows.first {
            keyWindow.insertSubview(wv, at: 0)
            mermaidLogger.info("WKWebView attached to window")
        } else if retries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak wv] in
                guard let wv else { return }
                self?.attachToWindow(wv, retries: retries - 1)
            }
        } else {
            mermaidLogger.warning("no window for WKWebView — snapshots may fail")
        }
    }

    private func drainQueueWithError() {
        let queued = requestQueue
        requestQueue.removeAll()
        for req in queued {
            DispatchQueue.main.async { req.completion(nil, .zero) }
        }
    }
}

final class MermaidRenderResult {
    let image: UIImage?
    let size: CGSize
    init(image: UIImage?, size: CGSize) {
        self.image = image
        self.size = size
    }
}

// MARK: - WKNavigationDelegate

extension MermaidDiagramRenderer: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isReady = true
        processNextRequest()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        mermaidLogger.error("webView didFail: \(error.localizedDescription)")
        isReady = false
        drainQueueWithError()
    }
}

// MARK: - WKScriptMessageHandler

extension MermaidDiagramRenderer: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "diagramRendered",
              let body = message.body as? [String: Any] else { return }

        if let errorMsg = body["error"] as? String {
            mermaidLogger.error("render error: \(errorMsg)")
            finishRender(image: nil, size: .zero)
            return
        }

        let cssWidth = (body["width"] as? CGFloat) ?? (body["width"] as? Int).map { CGFloat($0) } ?? 0
        let cssHeight = (body["height"] as? CGFloat) ?? (body["height"] as? Int).map { CGFloat($0) } ?? 0

        guard cssWidth > 0, cssHeight > 0, let wv = webView else {
            finishRender(image: nil, size: .zero)
            return
        }

        // Exact content size, so the snapshot is tight. Mirrors KaTeXRenderer.
        wv.frame = CGRect(x: -2048, y: -2048, width: cssWidth, height: cssHeight)

        let scale = UIScreen.main.scale
        let snapshotConfig = WKSnapshotConfiguration()
        snapshotConfig.rect = CGRect(origin: .zero, size: CGSize(width: cssWidth, height: cssHeight))
        // afterScreenUpdates: the resize above must land before the capture.
        snapshotConfig.afterScreenUpdates = true

        wv.takeSnapshot(with: snapshotConfig) { [weak self] snapshotImage, error in
            guard let self else { return }
            // Restore full size offscreen for the next render.
            self.webView?.frame = CGRect(x: -2048, y: -2048, width: 1024, height: 512)

            if let error {
                mermaidLogger.error("snapshot error: \(error.localizedDescription)")
                self.finishRender(image: nil, size: .zero)
                return
            }
            guard let snapshotImage else {
                self.finishRender(image: nil, size: .zero)
                return
            }

            let pointSize = CGSize(width: cssWidth, height: cssHeight)
            if let cg = snapshotImage.cgImage {
                // Device scale, so the diagram is crisp rather than upscaled.
                let image = UIImage(cgImage: cg, scale: scale, orientation: .up)
                self.finishRender(image: image, size: pointSize)
            } else {
                self.finishRender(image: snapshotImage, size: pointSize)
            }
        }
    }
}