import SwiftUI
import WebKit
import wBlockCoreService

enum CodeMirrorLanguage: String, Encodable {
    case javascript, css
    /// No grammar; lines take the rule type colors the viewer uses.
    case filterRules
}

struct CodeMirrorDocumentAnalysis: Equatable {
    let isLargeDocument: Bool
    let hasLongLine: Bool
    let longestLine: Int
    let lineWrapping: Bool
    let syntaxHighlightingEnabled: Bool
}

@MainActor
final class CodeMirrorEditorController: ObservableObject {
    fileprivate let language: CodeMirrorLanguage
    /// Filter list editors color each line by rule type as it is typed.
    private let classifiesRules: Bool
    private var classifyTask: Task<Void, Never>?
    fileprivate var documentText: String
    fileprivate var lineKinds: [Int: String] = [:]
    fileprivate var isDocumentClean = true
    fileprivate weak var bridge: (any CodeMirrorEditorBridge)?

    @Published private(set) var isDirty = false
    /// Increments for document edits so consumers can debounce bounded metadata scans.
    @Published private(set) var documentRevision = 0
    @Published private(set) var analysis: CodeMirrorDocumentAnalysis?
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false

    init(text: String, language: CodeMirrorLanguage, classifiesRules: Bool = false) {
        self.language = language
        self.classifiesRules = classifiesRules
        self.documentText = text
    }

    func currentText() async -> String {
        guard let text = await bridge?.currentText() else { return documentText }
        documentText = text
        return text
    }

    func undo() { bridge?.undo() }
    func redo() { bridge?.redo() }

    func openSearch() {
        bridge?.openSearch()
    }

    func focus() {
        bridge?.focus()
    }

    private static let maxClassifiedCharacters = 400_000

    deinit {
        classifyTask?.cancel()
    }

    func updateLineKinds(_ lineKinds: [Int: String]) {
        self.lineKinds = lineKinds
        bridge?.setLineKinds(lineKinds)
    }

    func currentTextPrefix(maxCharacters: Int) async -> String {
        guard let bridge else { return String(documentText.prefix(maxCharacters)) }
        return await bridge.currentTextPrefix(maxCharacters: maxCharacters)
    }

    func replaceText(_ text: String, lineKinds: [Int: String] = [:], markClean: Bool = false) {
        documentText = text
        self.lineKinds = lineKinds
        isDocumentClean = markClean
        updateDirtyState(!markClean)
        bridge?.resetDocument(to: text, lineKinds: lineKinds, markClean: markClean)
        classifyRules(after: 0)
    }

    private func classifyRules(after delay: UInt64) {
        guard classifiesRules else { return }
        classifyTask?.cancel()
        classifyTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, !Task.isCancelled else { return }
            let text = await currentText()
            guard !Task.isCancelled else { return }
            guard text.count <= Self.maxClassifiedCharacters else {
                if !lineKinds.isEmpty {
                    lineKinds = [:]
                    bridge?.setLineKinds([:])
                }
                return
            }
            let worker = Task.detached(priority: .userInitiated) { () -> [Int: String] in
                let analyzed = FilterRuleAnalysis.analyze(
                    content: text,
                    isCancelled: { Task.isCancelled }
                )
                guard !Task.isCancelled else { return [:] }
                var kinds: [Int: String] = [:]
                kinds.reserveCapacity(analyzed.lines.count)
                for (index, line) in analyzed.lines.enumerated() {
                    if Task.isCancelled { return [:] }
                    kinds[index] = line.kind.rawValue
                }
                return kinds
            }
            let kinds = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            lineKinds = kinds
            bridge?.setLineKinds(kinds)
        }
    }

    fileprivate func bind(_ bridge: any CodeMirrorEditorBridge) {
        self.bridge = bridge
    }

    fileprivate func updateDirtyState(_ isDirty: Bool) {
        guard self.isDirty != isDirty else { return }
        self.isDirty = isDirty
    }

    fileprivate func noteDocumentChanged() {
        documentRevision &+= 1
        classifyRules(after: 300_000_000)
    }

    fileprivate func updateHistory(canUndo: Bool, canRedo: Bool) {
        if self.canUndo != canUndo { self.canUndo = canUndo }
        if self.canRedo != canRedo { self.canRedo = canRedo }
    }

    fileprivate func updateAnalysis(_ analysis: CodeMirrorDocumentAnalysis) {
        guard self.analysis != analysis else { return }
        self.analysis = analysis
    }
}

@MainActor
private protocol CodeMirrorEditorBridge: AnyObject {
    func currentText() async -> String
    func currentTextPrefix(maxCharacters: Int) async -> String
    func openSearch()
    func undo()
    func redo()
    func focus()
    func resetDocument(to text: String, lineKinds: [Int: String], markClean: Bool)
    func setLineKinds(_ lineKinds: [Int: String])
}

private enum CodeMirrorResources {
    static let handlerName = "codeMirror"

    static var htmlURL: URL? {
        Bundle.main.url(forResource: "codemirror", withExtension: "html")
    }

    static var localizedPhrases: [String: String] {
        [
            "Go to line": LocalizedStrings.text("Go to line", comment: "CodeMirror go to line label"),
            "go": LocalizedStrings.text("go", comment: "CodeMirror go button"),
            "Find": LocalizedStrings.text("Find", comment: "CodeMirror find label"),
            "Replace": LocalizedStrings.text("Replace", comment: "CodeMirror replace label"),
            "next": LocalizedStrings.text("next", comment: "CodeMirror next match button"),
            "previous": LocalizedStrings.text("previous", comment: "CodeMirror previous match button"),
            "all": LocalizedStrings.text("all", comment: "CodeMirror all matches button"),
            "match case": LocalizedStrings.text("match case", comment: "CodeMirror match case toggle"),
            "by word": LocalizedStrings.text("by word", comment: "CodeMirror whole word toggle"),
            "replace": LocalizedStrings.text("replace", comment: "CodeMirror replace button"),
            "replace all": LocalizedStrings.text("replace all", comment: "CodeMirror replace all button"),
            "close": LocalizedStrings.text("close", comment: "CodeMirror close button"),
            "current match": LocalizedStrings.text("current match", comment: "CodeMirror current match summary"),
            "replaced $ matches": LocalizedStrings.text(
                "replaced $ matches",
                comment: "CodeMirror replacement summary"
            ),
            "replaced match on line $": LocalizedStrings.text(
                "replaced match on line $",
                comment: "CodeMirror replacement line summary"
            ),
            "on line": LocalizedStrings.text("on line", comment: "CodeMirror current match line label"),
            "$1 of $2": LocalizedStrings.text("$1 of $2", comment: "CodeMirror match counter: current match number, then the total"),
        ]
    }
}

private struct CodeMirrorBootstrapConfig: Encodable {
    let text: String
    let editable: Bool
    let lineWrapping: Bool
    let language: CodeMirrorLanguage
    let phrases: [String: String]
    let lineKinds: [String: String]
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

#if os(macOS)
struct CodeMirrorTextEditor: NSViewRepresentable {
    let controller: CodeMirrorEditorController
    var isEditable: Bool
    var isLineWrappingEnabled: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeNSView(context: Context) -> WKWebView {
        makeWebView(with: context.coordinator)
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        update(webView, coordinator: context.coordinator)
    }
}
#elseif os(iOS)
struct CodeMirrorTextEditor: UIViewRepresentable {
    let controller: CodeMirrorEditorController
    var isEditable: Bool
    var isLineWrappingEnabled: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> WKWebView {
        makeWebView(with: context.coordinator)
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        update(webView, coordinator: context.coordinator)
    }
}
#endif

private extension CodeMirrorTextEditor {
    func makeWebView(with coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let userContentController = WKUserContentController()
        let messageProxy = WeakScriptMessageHandler(delegate: coordinator)
        userContentController.add(messageProxy, name: CodeMirrorResources.handlerName)
        configuration.userContentController = userContentController
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        coordinator.messageHandlerProxy = messageProxy
        coordinator.attach(webView)

        // WebKit paints its own white page background before codemirror.html
        // renders, which flashes on first open in dark mode (#672). Make the
        // view transparent and keep it invisible until the editor is ready.
        #if os(macOS)
        webView.setValue(false, forKey: "drawsBackground")
        webView.alphaValue = 0
        #elseif os(iOS)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        // The under-page layer is what WebKit paints white before the
        // document loads; clearing backgroundColor alone leaves it.
        webView.underPageBackgroundColor = .clear
        webView.alpha = 0
        let scrollView = webView.scrollView
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .clear
        scrollView.bounces = false
        scrollView.bouncesZoom = false
        scrollView.alwaysBounceVertical = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 1
        scrollView.pinchGestureRecognizer?.isEnabled = false
        #endif

        webView.navigationDelegate = coordinator
        webView.allowsBackForwardNavigationGestures = false

        #if DEBUG
        if #available(macOS 13.3, iOS 16.4, *) {
            webView.isInspectable = true
        }
        #endif

        if let htmlURL = CodeMirrorResources.htmlURL {
            webView.loadFileURL(htmlURL, allowingReadAccessTo: htmlURL.deletingLastPathComponent())
        }

        return webView
    }

    func update(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.attach(webView)
        coordinator.updateConfiguration(editable: isEditable, lineWrapping: isLineWrappingEnabled)
    }
}

extension CodeMirrorTextEditor {
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler, CodeMirrorEditorBridge {
        private let controller: CodeMirrorEditorController
        fileprivate var messageHandlerProxy: WeakScriptMessageHandler?
        private weak var webView: WKWebView?
        private var hasLoadedPage = false
        private var hasBootedEditor = false
        private var pendingEditable = false
        private var pendingLineWrapping = false
        private var lastAppliedEditable: Bool?
        private var lastAppliedLineWrapping: Bool?

        init(controller: CodeMirrorEditorController) {
            self.controller = controller
            super.init()
            controller.bind(self)
        }

        deinit {
            webView?.navigationDelegate = nil
            webView?.configuration.userContentController.removeScriptMessageHandler(forName: CodeMirrorResources.handlerName)
        }

        func attach(_ webView: WKWebView) {
            guard self.webView !== webView else { return }
            self.webView = webView
            controller.bind(self)
        }

        func updateConfiguration(editable: Bool, lineWrapping: Bool) {
            pendingEditable = editable
            pendingLineWrapping = lineWrapping

            guard hasLoadedPage else { return }
            guard hasBootedEditor else {
                bootEditorIfNeeded()
                return
            }

            if lastAppliedEditable != editable {
                runScript("window.wblockEditor.setEditable(\(editable ? "true" : "false"))")
                lastAppliedEditable = editable
            }

            if lastAppliedLineWrapping != lineWrapping {
                runScript(Self.lineWrappingScript(enabled: lineWrapping))
                lastAppliedLineWrapping = lineWrapping
            }
        }

        private func revealWebView() {
            guard let webView else { return }
            #if os(macOS)
            guard webView.alphaValue < 1 else { return }
            webView.alphaValue = 1
            #else
            guard webView.alpha < 1 else { return }
            UIView.animate(withDuration: 0.12) { webView.alpha = 1 }
            #endif
        }

        func undo() {
            guard hasBootedEditor else { return }
            runScript("window.wblockEditor.undo()")
        }

        func redo() {
            guard hasBootedEditor else { return }
            runScript("window.wblockEditor.redo()")
        }

        func openSearch() {
            guard hasBootedEditor else { return }
            runScript("window.wblockEditor.openSearch()")
        }

        func focus() {
            guard hasBootedEditor else { return }
            runScript("window.wblockEditor.focus()")
        }

        func resetDocument(to text: String, lineKinds: [Int: String], markClean: Bool) {
            controller.documentText = text
            controller.lineKinds = lineKinds
            controller.isDocumentClean = markClean
            guard hasBootedEditor,
                  let encodedText = Self.encodedJSONString(text),
                  let encodedLineKinds = Self.encodedJSON(lineKinds.mapKeys(String.init))
            else { return }
            runScript("window.wblockEditor.setDocument(\(encodedText), \(markClean ? "true" : "false"), \(encodedLineKinds))")
        }

        func setLineKinds(_ lineKinds: [Int: String]) {
            guard hasBootedEditor, let encoded = Self.encodedJSON(lineKinds.mapKeys(String.init)) else { return }
            runScript("window.wblockEditor.setLineKinds(\(encoded))")
        }

        func currentText() async -> String {
            guard hasBootedEditor, let webView else { return controller.documentText }
            let text: String = await webView.evaluateJavaScriptString("window.wblockEditor.getDocument()")
            controller.documentText = text
            return text
        }

        func currentTextPrefix(maxCharacters: Int) async -> String {
            guard hasBootedEditor, let webView else {
                return String(controller.documentText.prefix(maxCharacters))
            }
            return await webView.evaluateJavaScriptString(
                "window.wblockEditor.getDocument().slice(0, \(max(0, maxCharacters)))"
            )
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            hasLoadedPage = true
            bootEditorIfNeeded()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            revealWebView()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            revealWebView()
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == CodeMirrorResources.handlerName else { return }
            guard let payload = message.body as? [String: Any], let type = payload["type"] as? String else { return }

            switch type {
            case "ready":
                hasBootedEditor = true
                revealWebView()
                lastAppliedEditable = pendingEditable
                lastAppliedLineWrapping = pendingLineWrapping
                controller.updateDirtyState(!controller.isDocumentClean)

                if let analysisPayload = payload["analysis"] as? [String: Any],
                   let analysis = Self.analysis(from: analysisPayload)
                {
                    controller.updateAnalysis(analysis)
                }
            case "dirtyStateChanged":
                if let isDirty = payload["isDirty"] as? Bool {
                    controller.isDocumentClean = !isDirty
                    controller.updateDirtyState(isDirty)
                }
            case "documentChanged":
                controller.noteDocumentChanged()
            case "historyChanged":
                controller.updateHistory(
                    canUndo: payload["canUndo"] as? Bool ?? false,
                    canRedo: payload["canRedo"] as? Bool ?? false
                )
            default:
                break
            }
        }

        private func bootEditorIfNeeded() {
            guard hasLoadedPage, !hasBootedEditor else { return }
            guard let script = bootstrapScript() else { return }
            runScript(script)
        }

        private func bootstrapScript() -> String? {
            let config = CodeMirrorBootstrapConfig(
                text: controller.documentText,
                editable: pendingEditable,
                lineWrapping: pendingLineWrapping,
                language: controller.language,
                phrases: CodeMirrorResources.localizedPhrases,
                lineKinds: controller.lineKinds.mapKeys(String.init)
            )
            guard let encodedConfig = Self.encodedJSON(config) else { return nil }
            return """
            window.wblockEditor.boot(\(encodedConfig));
            \(Self.lineWrappingScript(enabled: pendingLineWrapping))
            """
        }

        private func runScript(_ script: String) {
            webView?.evaluateJavaScript(script, completionHandler: nil)
        }

        private static func encodedJSON<T: Encodable>(_ value: T) -> String? {
            let encoder = JSONEncoder()
            guard let data = try? encoder.encode(value) else { return nil }
            return String(data: data, encoding: .utf8)
        }

        private static func encodedJSONString(_ value: String) -> String? {
            encodedJSON(value)
        }

        private static func lineWrappingScript(enabled: Bool) -> String {
            """
            window.wblockEditor.setLineWrapping(\(enabled ? "true" : "false"));
            document.body.classList.toggle("cm-wrap-lines", \(enabled ? "true" : "false"));
            """
        }

        private static func analysis(from payload: [String: Any]) -> CodeMirrorDocumentAnalysis? {
            guard let isLargeDocument = payload["isLargeDocument"] as? Bool,
                  let hasLongLine = payload["hasLongLine"] as? Bool,
                  let longestLine = payload["longestLine"] as? Int,
                  let lineWrapping = payload["lineWrapping"] as? Bool,
                  let syntaxHighlightingEnabled = payload["syntaxHighlightingEnabled"] as? Bool
            else {
                return nil
            }

            return CodeMirrorDocumentAnalysis(
                isLargeDocument: isLargeDocument,
                hasLongLine: hasLongLine,
                longestLine: longestLine,
                lineWrapping: lineWrapping,
                syntaxHighlightingEnabled: syntaxHighlightingEnabled
            )
        }
    }
}

@MainActor
private extension Dictionary where Key == Int, Value == String {
    func mapKeys(_ transform: (Int) -> String) -> [String: String] {
        [String: String](uniqueKeysWithValues: map { (transform($0.key), $0.value) })
    }
}

@MainActor
private extension WKWebView {
    func evaluateJavaScriptString(_ script: String) async -> String {
        await withCheckedContinuation { continuation in
            evaluateJavaScript(script) { result, _ in
                continuation.resume(returning: result as? String ?? "")
            }
        }
    }
}
