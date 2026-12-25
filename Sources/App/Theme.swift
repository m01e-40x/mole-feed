import AppKit

/// Colors, fonts, and dimensions. Light mode uses measurements from Feedly's web app. Dark mode uses a custom palette.
enum Theme {
    private static func color(_ light: UInt32, _ dark: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        func make(_ v: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(v >> 16 & 0xff) / 255, green: CGFloat(v >> 8 & 0xff) / 255, blue: CGFloat(v & 0xff) / 255, alpha: alpha)
        }
        return NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? make(dark) : make(light) }
    }

    static let sidebar = color(0xF7F7F7, 0x1E1F21)
    static let sidebarSelected = color(0xEAECEE, 0x33363A)
    static let sidebarHover = color(0xF0F0F0, 0x292B2E)
    static let page = color(0xFFFFFF, 0x17181A)
    static let text = color(0x333333, 0xE2E3E5)
    static let secondary = color(0x757575, 0x9B9EA3)
    static let tertiary = color(0x9E9E9E, 0x85888D)
    static let readTitle = color(0x888888, 0x7E8186)
    static let accent = color(0x2BB24C, 0x3CC75F)
    static let separator = color(0xE6E6E6, 0x303236)
    static let placeholder = color(0xF1F2F3, 0x26282B)
    static let rowSelected = color(0xF5F6F7, 0x202225)
    static let highlight = color(0xFFF1A8, 0x5C5015)
    static let toast = color(0x2E3033, 0x3A3D42)

    static let rowTitle = NSFont.systemFont(ofSize: 16, weight: .semibold)
    static let compactTitle = NSFont.systemFont(ofSize: 13, weight: .semibold)
    static let body = NSFont.systemFont(ofSize: 13)
    static let bodyBold = NSFont.systemFont(ofSize: 13, weight: .semibold)
    static let count = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    static let pageTitle = NSFont.systemFont(ofSize: 26, weight: .semibold)

    static let thumb = NSSize(width: 130, height: 78)
    static let columnWidth: CGFloat = 640
    static let magazineRow: CGFloat = 144
    static let titleRow: CGFloat = 36
    static let readerGap: CGFloat = 100

    static func symbol(_ name: String, size: CGFloat = 15, weight: NSFont.Weight = .regular) -> NSImage {
        let c = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(c) ?? NSImage()
    }

    /// Hide zero counts and display 1K+ for counts of 1,000 or more.
    static func count(_ n: Int) -> String { n <= 0 ? "" : n < 1000 ? "\(n)" : "\(n / 1000)K+" }
}

enum TimeText {
    private static let sameYear = formatter("MMM d"), otherYear = formatter("MMM d, yyyy")
    static let full: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US"); f.dateStyle = .full; f.timeStyle = .short; return f }()

    private static func formatter(_ s: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = s
        return f
    }

    static func relative(_ t: Timestamp, now: Date = Date()) -> String {
        let s = Int(now.timeIntervalSince1970) - Int(t)
        if s < 60 { return "now" }
        if s < 3600 { return "\(s / 60)min" }
        if s < 86_400 { return "\(s / 3600)h" }
        if s < 30 * 86_400 { return "\(s / 86_400)d" }
        let d = Date(t)
        return (Calendar.current.isDate(d, equalTo: now, toGranularity: .year) ? sameYear : otherYear).string(from: d)
    }

    static func group(_ day: Date, now: Date = Date()) -> String {
        let c = Calendar.current
        if c.isDate(day, inSameDayAs: now) { return "Today" }
        if let y = c.date(byAdding: .day, value: -1, to: now), c.isDate(day, inSameDayAs: y) { return "Yesterday" }
        return otherYear.string(from: day)
    }
}

/// A borderless icon button with a light gray background on hover.
final class IconButton: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }
    var onPress: (() -> Void)?
    var badge = "" { didSet { needsDisplay = true } }

    init(_ symbol: String, _ label: String, size: CGFloat = 15, _ action: (() -> Void)? = nil) {
        super.init(frame: .zero)
        isBordered = false
        imagePosition = .imageOnly
        title = ""
        refusesFirstResponder = true
        contentTintColor = Theme.secondary
        set(symbol, label, size: size)
        onPress = action
        target = self
        self.action = #selector(press)
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ symbol: String, _ label: String, size: CGFloat = 15, tint: NSColor = Theme.secondary) {
        image = Theme.symbol(symbol, size: size)
        toolTip = label
        contentTintColor = tint
        setAccessibilityLabel(label)
    }

    @objc private func press() { onPress?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        if hovering && isEnabled {
            Theme.text.withAlphaComponent(0.07).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        super.draw(dirtyRect)
        if !badge.isEmpty {
            let s = NSAttributedString(string: badge, attributes: [.font: NSFont.systemFont(ofSize: 9, weight: .medium), .foregroundColor: Theme.secondary])
            s.draw(at: NSPoint(x: 1, y: isFlipped ? 0 : bounds.height - s.size().height))
        }
    }
}

/// A view with top-down coordinates and a dynamic background color.
class FlatView: NSView {
    var fill: NSColor? { didSet { needsDisplay = true } }
    init(_ fill: NSColor? = nil) {
        super.init(frame: .zero)
        self.fill = fill
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = fill?.cgColor }
}

func label(_ s: String = "", _ font: NSFont = Theme.body, _ color: NSColor = Theme.text) -> NSTextField {
    let l = NSTextField(labelWithString: s)
    l.font = font
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    l.cell?.usesSingleLineMode = true
    return l
}
