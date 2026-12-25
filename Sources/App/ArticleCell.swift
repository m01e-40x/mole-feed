import AppKit

/// Draw article text directly to avoid the cost of subviews and Auto Layout while scrolling.
final class ArticleCell: NSView {
    private(set) var row: ArticleRow?
    private var style = ListLayout.magazine
    private var source = "", meta = "", terms: [String] = []
    private var summary = ""
    private let image = CALayer()
    private var iconImage: NSImage?
    private var hasImage = false, showsSource = true
    var isSelected = false { didSet { if oldValue != isSelected { needsDisplay = true } } }
    var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        image.cornerRadius = 6
        image.masksToBounds = true
        image.contentsGravity = .resizeAspectFill
        layer?.addSublayer(image)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    func set(_ r: ArticleRow, layout: ListLayout, source: String, showsSource: Bool, terms: [String], icon: NSImage?, thumb: CGImage?) {
        if row?.id != r.id { isHovered = false }
        row = r
        style = layout
        self.source = source
        self.showsSource = showsSource
        self.terms = terms
        iconImage = icon
        summary = r.summary
        let author = r.author?.nonEmpty.flatMap { $0 == source ? nil : $0 }
        let who = [showsSource ? source : nil, author.map { "by \($0)" }].compactMap { $0 }.joined(separator: " ")
        meta = who.isEmpty ? TimeText.relative(r.date) : "\(who) / \(TimeText.relative(r.date))"
        setThumb(thumb)
        toolTip = nil
        setAccessibilityLabel("\(r.isRead ? "" : "Unread. ")\(r.title). \(source), \(TimeText.relative(r.date))")
        needsDisplay = true
        needsLayout = true
    }

    func setSummary(_ s: String) { summary = s; needsDisplay = true }

    func setThumb(_ i: CGImage?) {
        hasImage = i != nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        image.contents = i
        image.isHidden = style == .titleOnly || i == nil
        CATransaction.commit()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        image.frame = NSRect(x: 12, y: 13, width: Theme.thumb.width, height: Theme.thumb.height)
        image.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()
    }

    private func attributed(_ s: String, _ font: NSFont, _ color: NSColor, line: CGFloat, wrap: Bool) -> NSMutableAttributedString {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = wrap ? .byWordWrapping : .byTruncatingTail
        p.minimumLineHeight = line
        p.maximumLineHeight = line
        let a = NSMutableAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: p])
        for t in terms {
            let ns = s as NSString
            var from = 0
            while from < ns.length {
                let r = ns.range(of: t, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], range: NSRange(location: from, length: ns.length - from))
                guard r.length > 0 else { break }
                a.addAttribute(.backgroundColor, value: Theme.highlight, range: r)
                from = r.location + r.length
            }
        }
        return a
    }

    private static let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]

    override func draw(_ dirtyRect: NSRect) {
        guard let r = row else { return }
        let box = bounds.insetBy(dx: 0, dy: 1)
        if isSelected || isHovered {
            Theme.rowSelected.setFill()
            NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        }
        if isSelected {
            Theme.accent.setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: box.minY + 8, width: 3, height: box.height - 16), xRadius: 1.5, yRadius: 1.5).fill()
        }
        let color = r.isRead ? Theme.readTitle : Theme.text
        if style == .titleOnly { drawCompact(r, color) } else { drawMagazine(r, color) }
    }

    private func drawCompact(_ r: ArticleRow, _ color: NSColor) {
        let y: CGFloat = (bounds.height - 18) / 2
        var right = bounds.width - 12
        let time = attributed(TimeText.relative(r.date), Theme.count, Theme.tertiary, line: 18, wrap: false)
        time.draw(at: NSPoint(x: right - time.size().width, y: y))
        right -= max(time.size().width, 34) + 10
        if showsSource { attributed(source, Theme.body, Theme.tertiary, line: 18, wrap: false).draw(with: NSRect(x: 12, y: y, width: 120, height: 18), options: Self.options) }
        var x: CGFloat = showsSource ? 144 : 12
        if r.isSaved, let i = Theme.symbol("bookmark.fill", size: 10).tinted(Theme.accent) { i.draw(in: NSRect(x: x, y: y + 3, width: 9, height: 12)); x += 15 }
        let title = attributed(r.title, r.isRead ? Theme.body : Theme.compactTitle, color, line: 18, wrap: false)
        let w = min(title.size().width, right - x)
        title.draw(with: NSRect(x: x, y: y, width: w, height: 18), options: Self.options)
        if right - x - w > 60 {
            attributed(summary, Theme.body, Theme.tertiary, line: 18, wrap: false).draw(with: NSRect(x: x + w + 10, y: y, width: right - x - w - 10, height: 18), options: Self.options)
        }
    }

    private func drawMagazine(_ r: ArticleRow, _ color: NSColor) {
        let thumb = NSRect(x: 12, y: 13, width: Theme.thumb.width, height: Theme.thumb.height)
        if !hasImage {
            // Use the feed icon as a placeholder to keep titles aligned when an image is missing.
            Theme.placeholder.setFill()
            NSBezierPath(roundedRect: thumb, xRadius: 6, yRadius: 6).fill()
            if let i = iconImage {
                i.draw(in: NSRect(x: thumb.midX - 12, y: thumb.midY - 12, width: 24, height: 24), from: .zero, operation: .sourceOver, fraction: 0.75, respectFlipped: true, hints: nil)
            }
        }
        let x = thumb.maxX + 20, width = max(60, bounds.width - x - 12)
        // Leave room for hover buttons beside the title.
        let titleWidth = max(60, width - 104)
        let title = attributed(r.title, Theme.rowTitle, color, line: 20, wrap: true)
        title.addAttribute(.kern, value: -0.2, range: NSRange(location: 0, length: title.length))
        let h = min(40, ceil(title.boundingRect(with: NSSize(width: titleWidth, height: 1000), options: .usesLineFragmentOrigin).height))
        title.draw(with: NSRect(x: x, y: 12, width: titleWidth, height: h), options: Self.options)
        var y = 12 + h + 4, mx = x
        if r.isSaved, let i = Theme.symbol("bookmark.fill", size: 10).tinted(Theme.accent) { i.draw(in: NSRect(x: mx, y: y + 2, width: 9, height: 12)); mx += 15 }
        attributed(meta, Theme.body, Theme.tertiary, line: 16, wrap: false).draw(with: NSRect(x: mx, y: y, width: width - (mx - x), height: 16), options: Self.options)
        y += 20
        attributed(summary, Theme.body, Theme.tertiary, line: 16, wrap: true).draw(with: NSRect(x: x, y: y, width: width, height: 48), options: Self.options)
    }

    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    override func accessibilityPerformPress() -> Bool {
        guard let id = row?.id, let c = window?.windowController as? MainWindowController else { return false }
        c.model.open(id)
        return true
    }
}

extension NSImage {
    func tinted(_ c: NSColor) -> NSImage? { withSymbolConfiguration(.init(paletteColors: [c])) }
}

final class GroupCell: NSView {
    var title = "" { didSet { needsDisplay = true; setAccessibilityLabel(title) } }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSAttributedString(string: title, attributes: [.font: Theme.body, .foregroundColor: Theme.secondary]).draw(at: NSPoint(x: 12, y: bounds.height - 28))
    }
}
