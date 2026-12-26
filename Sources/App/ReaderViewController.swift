import AppKit
import WebKit

/// The reader slides in from the right. The app shares a single web view.
@MainActor
final class ReaderViewController: NSViewController, WKNavigationDelegate, WKUIDelegate {
    private let model: AppModel
    private let actions: Actions
    private let shade = ShadeView()
    private let panel = LayoutView(Theme.page)
    private let bar = FlatView(Theme.page)
    private let line = FlatView(Theme.separator)
    private var web: ReaderWebView?
    private let images = ReaderImageHandler()
    private var shown: Int64?
    private var isOpen = false
    private var renderTask: Task<Void, Never>?
    private var prepared: (id: Int64, output: HTMLSanitizer.Output)?
    /// Paragraph index and fractional offset to restore when reloading the same article.
    private var savedScroll: (id: Int64, block: Int, part: Double)?
    private var navigation: WKNavigation?
    /// Wait until the current article is visible before letting Space advance again.
    private var loaded = false

    private let close = IconButton("xmark", "Close (Esc)")
    private let previous = IconButton("chevron.up", "Previous Article (K)")
    private let next = IconButton("chevron.down", "Next Article (J)")
    private let save = IconButton("bookmark", "Read later (S)")
    private let read = IconButton("circle", "Mark as Unread (M)")
    private let browser = IconButton("safari", "Open in Browser (V)")
    private let share = IconButton("square.and.arrow.up", "Share")
    private let text = IconButton("textformat.size", "Text")

    init(model: AppModel, actions: Actions) {
        self.model = model
        self.actions = actions
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = LayoutView()
        root.onLayout = { [weak self] in self?.layout() }
        view = root
        view.isHidden = true
        shade.onClick = { [weak self] in self?.model.closeReader() }
        view.addSubview(shade)
        panel.shadow = NSShadow()
        panel.layer?.shadowOpacity = 0.2
        panel.layer?.shadowRadius = 15
        panel.layer?.shadowOffset = .zero
        view.addSubview(panel)
        panel.addSubview(bar)
        bar.addSubview(line)
        [close, previous, next, save, read, browser, share, text].forEach(bar.addSubview)
        close.onPress = { [weak self] in self?.model.closeReader() }
        previous.onPress = { [weak self] in self?.model.step(-1, open: true) }
        next.onPress = { [weak self] in self?.model.step(1, open: true) }
        save.onPress = { [weak self] in self?.model.toggleSaved() }
        read.onPress = { [weak self] in self?.model.toggleRead() }
        browser.onPress = { [weak self] in if let id = self?.model.openID { self?.actions.openInBrowser(id, background: false) } }
        share.onPress = { [weak self] in self?.showShare() }
        text.onPress = { [weak self] in guard let self else { return }; actions.textMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: text.bounds.height + 4), in: text) }
        model.observe { [weak self] e in
            switch e {
            case .reader: self?.sync()
            case .selection: self?.web?.animator().alphaValue = self?.model.skimming == true ? 0.25 : 1
            default: break
            }
        }
        panel.setAccessibilityLabel("Article")
    }

    private func layout() {
        let b = view.bounds
        shade.frame = b
        let w = max(400, b.width - Theme.readerGap)
        panel.frame = NSRect(x: isOpen ? b.width - w : b.width, y: 0, width: w, height: b.height)
        layoutPanel()
    }

    private func layoutPanel() {
        let w = panel.bounds.width, h: CGFloat = 52
        bar.frame = NSRect(x: 0, y: 0, width: w, height: h)
        line.frame = NSRect(x: 0, y: h - 1, width: w, height: 1)
        for (i, b) in [close, previous, next].enumerated() { b.frame = NSRect(x: 16 + CGFloat(i) * 36, y: 11, width: 30, height: 30) }
        for (i, b) in [text, share, browser, read, save].enumerated() { b.frame = NSRect(x: w - 46 - CGFloat(i) * 36, y: 11, width: 30, height: 30) }
        web?.frame = NSRect(x: 0, y: h, width: w, height: max(0, panel.bounds.height - h))
    }

    // MARK: Web view

    /// Create the web view at startup to avoid a delay when opening the first article.
    func warmUp() { if web == nil { makeWeb() } }

    private func makeWeb() {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .nonPersistent()
        c.defaultWebpagePreferences.allowsContentJavaScript = false
        c.preferences.javaScriptCanOpenWindowsAutomatically = false
        c.preferences.isElementFullscreenEnabled = false
        c.setURLSchemeHandler(images, forURLScheme: "rrimg")
        c.userContentController.addUserScript(WKUserScript(source: ReaderTemplate.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let w = ReaderWebView(frame: .zero, configuration: c)
        w.navigationDelegate = self
        w.uiDelegate = self
        w.underPageBackgroundColor = Theme.page
        w.allowsMagnification = true
        w.menuBuilder = { [weak self] link, image in self?.contextMenu(link, image) ?? [] }
        web = w
        panel.addSubview(w)
        layoutPanel()
        w.loadHTMLString("<meta name=\"color-scheme\" content=\"light dark\">", baseURL: nil)
    }

    /// Release the view when the window closes and save the reading position for reopening.
    func releaseWeb() async {
        await rememberPosition()
        renderTask?.cancel()
        web?.stopLoading()
        web?.removeFromSuperview()
        web = nil
        shown = nil
        prepared = nil
        images.current = nil
    }

    func restore() { if isOpen, web == nil { sync() } }

    // MARK: Display

    private func sync() {
        guard let id = model.openID, let a = model.article(id) else { slide(open: false); return }
        save.set(a.isSaved ? "bookmark.fill" : "bookmark", a.isSaved ? "Remove from Read later (S)" : "Read later (S)", tint: a.isSaved ? Theme.accent : Theme.secondary)
        read.set(a.isRead ? "circle" : "circle.inset.filled", a.isRead ? "Mark as Unread (M)" : "Mark as Read (M)")
        browser.isEnabled = a.url != nil
        share.isEnabled = a.url != nil
        web?.alphaValue = 1
        if web == nil { makeWeb() }
        if shown != id { render(a) }
        slide(open: true)
    }

    /// Rebuild the page after a font or size change and restore the reading position.
    func rerender() {
        guard isOpen else { return }
        Task {
            await rememberPosition()
            shown = nil
            sync()
        }
    }

    private func rememberPosition() async {
        // The page position is unreliable while a previous restore is still in progress.
        guard isOpen, let web, let id = shown, savedScroll?.id != id, let at = try? await web.evaluateJavaScript("mf.where()") as? [Double], at.count == 2 else { return }
        savedScroll = (id, Int(at[0]), at[1])
    }

    private func render(_ a: ArticleRow) {
        shown = a.id
        loaded = false
        if savedScroll?.id != a.id { savedScroll = nil }
        renderTask?.cancel()
        images.cancelAll()
        renderTask = Task {
            let output: HTMLSanitizer.Output
            if let p = prepared, p.id == a.id { output = p.output } else {
                let c = await model.content(a.id)
                output = await Self.clean(c, a)
            }
            guard !Task.isCancelled, shown == a.id, let web else { return }
            let token = UUID().uuidString, nonce = UUID().uuidString
            images.current = .init(token: token, urls: output.images, referer: a.url, pipeline: model.library?.images)
            let firstSeen = !a.hasPublicationDate && model.subs.feeds[a.feedID]?.url.hasPrefix(WeReadAccount.latestPrefix) == true
            let html = ReaderTemplate.html(a, output, source: model.feedName(a.feedID), token: token, nonce: nonce, firstSeen: firstSeen)
            navigation = web.loadHTMLString(html, baseURL: nil)
            // Sanitize the next article ahead of time without downloading its images.
            if let id = model.following, prepared?.id != id, let n = model.article(id) {
                let c = await model.content(id)
                let o = await Self.clean(c, n)
                if !Task.isCancelled { prepared = (id, o) }
            }
        }
    }

    private nonisolated static func clean(_ c: ArticleContent?, _ a: ArticleRow) async -> HTMLSanitizer.Output {
        HTMLSanitizer.clean(c?.html ?? "", base: c?.baseURL ?? a.url, title: a.title)
    }

    private func slide(open: Bool) {
        guard open != isOpen else { return }
        isOpen = open
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let b = view.bounds, x = open ? b.width - panel.frame.width : b.width
        if open {
            view.isHidden = false
            panel.frame.origin.x = reduce ? x : b.width
            shade.alphaValue = 0
            panel.alphaValue = reduce ? 0 : 1
        }
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.25
            c.timingFunction = CAMediaTimingFunction(name: .easeOut)
            shade.animator().alphaValue = open ? 1 : 0
            if reduce { panel.animator().alphaValue = open ? 1 : 0 } else { panel.animator().setFrameOrigin(NSPoint(x: x, y: 0)) }
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isOpen else { return }
                self.view.isHidden = true
                self.renderTask?.cancel()
                self.shown = nil
                self.web?.loadHTMLString("<meta name=\"color-scheme\" content=\"light dark\">", baseURL: nil)
            }
        }
        if !open { view.window?.makeFirstResponder(nil) }
    }

    // MARK: Scrolling

    /// Return true at the end of the article.
    func page(_ d: Int) async -> Bool {
        guard loaded else { return false }
        return (try? await web?.evaluateJavaScript("mf.page(\(d))") as? Bool) ?? false
    }
    func line(_ d: Int) { web?.evaluateJavaScript("mf.line(\(d))") }
    func zoom(_ d: Int) { Settings.fontSize = d == 0 ? 16 : Settings.fontSize + d; if isOpen { rerender() } }

    // MARK: Navigation

    // WebKit always calls these methods on the main thread.
    nonisolated func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(MainActor.assumeIsolated { policy(w, action) })
    }

    private func policy(_ w: WKWebView, _ action: WKNavigationAction) -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if action.navigationType == .other, url.scheme == "about" { return .allow }
        if action.navigationType == .linkActivated {
            if url.scheme == "about", let f = url.fragment(percentEncoded: false) {
                // Pass the in-page link as an argument to avoid building script strings.
                w.callAsyncJavaScript("mf.jump(id)", arguments: ["id": f], in: nil, in: .page)
            } else { actions.open(url, background: action.modifierFlags.contains(.command) || action.buttonNumber == 2) }
        }
        return .cancel
    }

    nonisolated func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        MainActor.assumeIsolated {
            guard n === navigation else { return }
            loaded = true
            if let s = savedScroll, s.id == shown { savedScroll = nil; w.evaluateJavaScript("mf.restore(\(s.block), \(s.part))") }
        }
    }

    nonisolated func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration, for a: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    nonisolated func webViewWebContentProcessDidTerminate(_ w: WKWebView) { MainActor.assumeIsolated { if isOpen { rerender() } } }

    private func contextMenu(_ link: String, _ image: String) -> [NSMenuItem] {
        var out: [NSMenuItem] = []
        if let u = URL(string: link), FeedParser.isHTTP(link) {
            out.append(ActionItem("Open Link in Browser") { [actions] in actions.open(u, background: false) })
            out.append(ActionItem("Copy Link") { copyText(link) })
        }
        if let i = Int(image), let urls = images.current?.urls, urls.indices.contains(i), let u = URL(string: urls[i]) {
            out.append(ActionItem("Open Image in Browser") { [actions] in actions.open(u, background: false) })
            out.append(ActionItem("Copy Image Address") { copyText(urls[i]) })
        }
        return out
    }

    private func showShare() {
        guard let id = model.openID, let u = model.article(id)?.url.flatMap({ URL(string: $0) }) else { return }
        NSSharingServicePicker(items: [u]).show(relativeTo: share.bounds, of: share, preferredEdge: .maxY)
    }
}

func copyText(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

private final class ShadeView: NSView {
    var onClick: (() -> Void)?
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.38).cgColor
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func scrollWheel(with event: NSEvent) {}
}

/// Use custom menu items for links and images because WebKit's defaults expose internal URLs.
final class ReaderWebView: WKWebView {
    var menuBuilder: ((String, String) -> [NSMenuItem])?

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        let keep: Set<String> = ["WKMenuItemIdentifierCopy", "WKMenuItemIdentifierLookUp", "WKMenuItemIdentifierTranslate", "WKMenuItemIdentifierShareMenu", "WKMenuItemIdentifierSpeechMenu"]
        for i in menu.items where !keep.contains(i.identifier?.rawValue ?? "") { menu.removeItem(i) }
        let p = convert(event.locationInWindow, from: nil), y = isFlipped ? p.y : bounds.height - p.y
        // The menu is already open. Prepend the hit-test results when they arrive.
        evaluateJavaScript("mf.hit(\(p.x), \(y))") { [weak self, weak menu] r, _ in
            guard let d = r as? [String: String], let items = self?.menuBuilder?(d["link"] ?? "", d["image"] ?? ""), let menu else { return }
            for (i, item) in items.enumerated() { menu.insertItem(item, at: i) }
        }
    }
}

/// Route rrimg URLs to the image pipeline. Accept only images registered for the current article.
final class ReaderImageHandler: NSObject, WKURLSchemeHandler {
    struct Current { var token: String; var urls: [String]; var referer: String?; var pipeline: ImagePipeline? }
    @MainActor var current: Current?
    private struct Job { var request: WKURLSchemeTask; var url: String; var referer: String?; var pipeline: ImagePipeline; var running: Task<Void, Never>? }
    @MainActor private var jobs: [ObjectIdentifier: Job] = [:]
    @MainActor private var waiting: [ObjectIdentifier] = []

    /// Cancel all image requests for the previous article to free up slots immediately.
    @MainActor func cancelAll() {
        waiting = []
        for j in jobs.values {
            j.running?.cancel()
            j.request.didFailWithError(URLError(.cancelled))
        }
        jobs = [:]
    }

    @MainActor func webView(_ w: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let c = current, let p = c.pipeline, url.pathComponents.count == 3, url.pathComponents[1] == c.token,
              let i = Int(url.pathComponents[2]), c.urls.indices.contains(i) else { task.didFailWithError(URLError(.badURL)); return }
        let key = ObjectIdentifier(task)
        jobs[key] = Job(request: task, url: c.urls[i], referer: c.referer, pipeline: p)
        waiting.append(key)
        startNext()
    }

    /// Load up to four article images at a time.
    @MainActor private func startNext() {
        while jobs.values.filter({ $0.running != nil }).count < 4, !waiting.isEmpty {
            let key = waiting.removeFirst()
            guard let j = jobs[key] else { continue }
            jobs[key]!.running = Task { @MainActor in
                let r = await j.pipeline.body(j.url, referer: j.referer)
                // Sending data to a stopped task causes WebKit to throw an exception.
                guard jobs[key]?.request === j.request, !Task.isCancelled else { return }
                jobs[key] = nil
                if let r {
                    j.request.didReceive(URLResponse(url: j.request.request.url!, mimeType: r.mime, expectedContentLength: r.data.count, textEncodingName: nil))
                    j.request.didReceive(r.data)
                    j.request.didFinish()
                } else { j.request.didFailWithError(URLError(.cannotDecodeContentData)) }
                startNext()
            }
        }
    }

    @MainActor func webView(_ w: WKWebView, stop task: WKURLSchemeTask) {
        let key = ObjectIdentifier(task)
        jobs.removeValue(forKey: key)?.running?.cancel()
        waiting.removeAll { $0 == key }
        startNext()
    }
}
