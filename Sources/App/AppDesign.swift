// Shared theme and active modal controls.
import AppKit
import QuartzCore

extension NSColor {
    convenience init(paletteHex: UInt32, alpha: CGFloat = 1) {
        self.init(name: nil, dynamicProvider: { _ in
            AppTheme.rawColor(AppTheme.isDay ? (AppTheme.dayColors[paletteHex] ?? paletteHex) : paletteHex, alpha: alpha)
        })
    }
}

/// Shared semantic colors for day/night; titanium is reserved for the capsule/notes.
enum AppDesign {
    static let background = NSColor(paletteHex: 0x0F171B)
    static let backgroundBottom = NSColor(paletteHex: 0x0B1117)
    static let card = NSColor(paletteHex: 0x1D2B32)
    static let control = NSColor(paletteHex: 0x293A42)
    static let border = NSColor(paletteHex: 0x34464D, alpha: 0.65)
    static let ink = NSColor(paletteHex: 0xDFEDE7)
    static let muted = NSColor(paletteHex: 0x90A9AE)
    static let attention = AppTheme.rawColor(0xFF3B30)
    static let mint = NSColor(paletteHex: 0xA8D5C9)
    static let violet = NSColor(paletteHex: 0xAAA7CF)
    static let silver = NSColor(paletteHex: 0xCFD8E6)
    static let silverInk = NSColor(paletteHex: 0xEBEEF4)
    static let silverMuted = NSColor(paletteHex: 0x919AA9)
    static let silverCard = NSColor(paletteHex: 0x191C22)
    static let neutral = AppTheme.color(dark: 0xFFFFFF, day: 0x243044)
    static let inset = AppTheme.color(dark: 0x010101, day: 0xDCE3ED)
    // 日间为不透明白底，只有夜间黑底半透；不能降低整个胶囊的 opacity。
    static let capsule = NSColor(name: nil) { _ in
        AppTheme.rawColor(AppTheme.isDay ? 0xFCFCFC : 0x0B1016,
                            alpha: AppTheme.isDay ? 1 : 0.75)
    }
}

/// Native button target/action, focus, accessibility and hit testing are preserved.
class AppHoverButton: NSButton {
    private let hoverWash = CALayer()
    var hoverAccent: NSColor = AppDesign.mint
    override var isEnabled: Bool {
        didSet { if !isEnabled { setHover(false) } }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { setHover(false) }
    }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        hoverWash.backgroundColor = AppDesign.mint.withAlphaComponent(0.075).cgColor
        hoverWash.cornerRadius = 7
        hoverWash.opacity = 0
        layer?.addSublayer(hoverWash)
        AppTheme.register(self)
    }
    required init?(coder: NSCoder) { nil }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func layout() { super.layout(); hoverWash.frame = bounds.insetBy(dx: 1, dy: 1) }
    override func mouseEntered(with event: NSEvent) { setHover(true) }
    override func mouseExited(with event: NSEvent) { setHover(false) }
    private func setHover(_ value: Bool) {
        guard isEnabled || !value else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        hoverWash.backgroundColor = hoverAccent.withAlphaComponent(0.12).cgColor
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = hoverWash.presentation()?.opacity ?? hoverWash.opacity
        fade.toValue = value ? 1 : 0; fade.duration = 0.16
        hoverWash.opacity = value ? 1 : 0
        hoverWash.add(fade, forKey: "app-button-fade")
        CATransaction.commit()
    }
}

class AppHoverSurface: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        let appear = CABasicAnimation(keyPath: "opacity")
        appear.fromValue = 0.25; appear.toValue = 1; appear.duration = 0.45
        appear.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer?.add(appear, forKey: "app-card-fade")
    }

    override func makeBackingLayer() -> CALayer {
        let gradient = CAGradientLayer()
        gradient.colors = [NSColor(paletteHex: 0x1D2B2F).cgColor, NSColor(paletteHex: 0x172029).cgColor]
        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 1, y: 0)
        return gradient
    }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        AppTheme.register(self)
    }
    required init?(coder: NSCoder) { nil }
}

/// Code-drawn controls share the approved glass surface instead of OS bezel variants.
class AppOptionButton: AppHoverButton {
    var optionSelected = false { didSet { needsDisplay = true } }
    var drawsDot = true
    var primaryAction = false
    var dotColor: NSColor?
    override var state: NSControl.StateValue { didSet { needsDisplay = true } }
    override var isHighlighted: Bool { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let inDock = window?.contentView?.subviews.contains { $0.identifier?.rawValue == "nexus.device-card" } == true
        let isDay = AppTheme.isDay
        let dockAccent = AppTheme.rawColor(isDay ? 0x087E96 : 0x64C7D9)
        let accent = inDock ? dockAccent : AppDesign.mint
        let ink = inDock ? AppTheme.rawColor(isDay ? 0x172536 : 0xF4F6FF) : AppDesign.ink
        let muted = inDock ? AppTheme.rawColor(isDay ? 0x33475B : 0xA5B0C7) : AppDesign.muted
        let border = inDock ? AppTheme.rawColor(isDay ? 0x172536 : 0xF4F6FF, alpha: isDay ? 0.22 : 0.18) : AppDesign.border
        let selected = optionSelected || state == .on
        let rect = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: rect, xRadius: 13, yRadius: 13)
        if inDock {
            (selected
                ? dockAccent.withAlphaComponent(isDay ? 0.18 : 0.14)
                : AppTheme.rawColor(isDay ? 0x172536 : 0xF4F6FF, alpha: isDay ? 0.06 : 0.08)).setFill()
            path.fill()
        } else {
            NSGradient(starting: NSColor(paletteHex: selected ? 0x243237 : 0x1B252D), ending: NSColor(paletteHex: 0x1A242C))?.draw(in: path, angle: -45)
        }
        if primaryAction { accent.withAlphaComponent(isEnabled ? 1 : 0.25).setFill(); path.fill() }
        (selected ? accent.withAlphaComponent(0.40) : border.withAlphaComponent(0.65)).setStroke()
        path.lineWidth = selected ? 1.2 : 0.8; path.stroke()
        if selected {
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow(); shadow.shadowColor = accent.withAlphaComponent(0.18); shadow.shadowBlurRadius = 8; shadow.set()
            accent.withAlphaComponent(0.10).setStroke(); path.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
        let displayTitle = title.replacingOccurrences(of: "✓ ", with: "").replacingOccurrences(of: "○ ", with: "").replacingOccurrences(of: "按键触发 · 点亮", with: "按键触发")
        let textFont = font ?? NSFont.systemFont(ofSize: 12.5)
        let attrs: [NSAttributedString.Key: Any] = [.font: textFont, .foregroundColor: (isEnabled ? (primaryAction ? AppDesign.background : (selected ? ink : muted)) : muted.withAlphaComponent(0.40))]
        let size = (displayTitle as NSString).size(withAttributes: attrs)
        let groupWidth = size.width + (drawsDot ? 21 : 0)
        let start = (bounds.width - groupWidth) / 2
        if drawsDot {
            let dot = NSBezierPath(ovalIn: NSRect(x: start, y: bounds.midY - 4, width: 8, height: 8))
            if selected { (dotColor ?? accent).setFill(); dot.fill() }
            else { muted.withAlphaComponent(0.65).setStroke(); dot.lineWidth = 1; dot.stroke() }
        }
        (displayTitle as NSString).draw(at: NSPoint(x: start + (drawsDot ? 21 : 0), y: (bounds.height-size.height)/2), withAttributes: attrs)
        if NSApp.keyWindow?.firstResponder === self {
            NSColor.keyboardFocusIndicatorColor.withAlphaComponent(0.7).setStroke(); path.lineWidth = 2; path.stroke()
        }
    }
}

private final class AppDialogPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}
private final class AppModalHost: NSObject {
    let panel: NSPanel
    var response = NSApplication.ModalResponse.alertSecondButtonReturn
    init(panel: NSPanel) { self.panel = panel }
    @objc func choose(_ sender: NSButton) { response = NSApplication.ModalResponse(rawValue: sender.tag); NSApp.stopModal(withCode: response) }
}
extension NSAlert {
    @discardableResult func runAppModal() -> NSApplication.ModalResponse {
        let parent = NSApp.keyWindow
        let width = max(420, (accessoryView?.frame.width ?? 0) + 48)
        let accessoryHeight = accessoryView?.frame.height ?? 0
        let height = 182 + accessoryHeight
        let panel = AppDialogPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
        panel.animationBehavior = .utilityWindow
        panel.isReleasedWhenClosed = false; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.appearance = AppTheme.appearance; panel.hasShadow = true
        let surface = AppHoverSurface(frame: NSRect(x: 0,y: 0,width: width,height: height))
        surface.layer?.cornerRadius = 20; surface.layer?.borderWidth = 1; surface.layer?.borderColor = AppDesign.mint.withAlphaComponent(0.25).cgColor
        panel.contentView = surface
        AppTheme.register(surface)
        let title = NSTextField(labelWithString: messageText)
        title.frame = NSRect(x:24,y:height-52,width:width-78,height:27); title.font = .systemFont(ofSize:17,weight:.medium); title.textColor = AppDesign.ink
        surface.addSubview(title)
        let subtitle = NSTextField(wrappingLabelWithString: informativeText)
        subtitle.frame = NSRect(x:24,y:height-99,width:width-48,height:40); subtitle.font = .systemFont(ofSize:11.5); subtitle.textColor = AppDesign.muted
        surface.addSubview(subtitle)
        func tint(_ node: NSView) {
            if let text = node as? NSTextView { text.drawsBackground = true; text.textContainerInset = NSSize(width: 12, height: 10); text.backgroundColor = AppDesign.backgroundBottom; text.textColor = AppDesign.ink }
            if let scroll = node as? NSScrollView { scroll.drawsBackground = false; scroll.borderType = .noBorder }
            if let text = node as? NSTextField, text.isEditable { text.backgroundColor = AppDesign.backgroundBottom; text.textColor = AppDesign.ink }
            node.subviews.forEach(tint)
        }
        if let content = accessoryView { content.frame.origin = NSPoint(x:(width-content.frame.width)/2,y:64); tint(content); surface.addSubview(content) }
        let host = AppModalHost(panel: panel)
        var right = width-24
        for (index, original) in buttons.enumerated() {
            let button = AppOptionButton(title:original.title,target:host,action:#selector(AppModalHost.choose(_:)))
            button.drawsDot = false; button.isBordered = false; button.font = .systemFont(ofSize:12)
            button.optionSelected = index == 0; button.primaryAction = index == 0 && buttons.count > 1 && original.title != "关闭" && !original.title.contains("移除"); button.tag = 1000 + index
            let w = max(72, (original.title as NSString).size(withAttributes:[.font:NSFont.systemFont(ofSize:12)]).width+28)
            right -= w; button.frame = NSRect(x:right,y:18,width:w,height:32); right -= 10
            if index == 0 { button.keyEquivalent = "\r" }
            if original.title.contains("取消") || original.title == "关闭" { button.keyEquivalent = "\u{1b}" }
            surface.addSubview(button)
        }
        let close = AppHoverButton(title:"×",target:host,action:#selector(AppModalHost.choose(_:)))
        close.isBordered=false; close.tag=1001; close.frame=NSRect(x:width-48,y:height-50,width:28,height:28); close.wantsLayer=true; close.layer?.cornerRadius=8; close.layer?.borderWidth=0.8; close.layer?.borderColor=AppDesign.border.cgColor; close.contentTintColor=AppDesign.muted; close.keyEquivalent="\u{1b}"; close.setAccessibilityLabel("关闭")
        if let cancelIndex = buttons.firstIndex(where: { $0.title.contains("取消") || $0.title == "关闭" }) { close.tag = 1000 + cancelIndex }
        else if buttons.count == 1 { close.tag=1000 }
        surface.addSubview(close)
        var scrim: NSView?
        if let parent, let content = parent.contentView {
            let dim = NSView(frame:content.bounds); dim.autoresizingMask=[.width,.height]; dim.wantsLayer=true; dim.layer?.backgroundColor=NSColor.black.withAlphaComponent(0.48).cgColor
            content.addSubview(dim); scrim=dim
            panel.setFrameOrigin(NSPoint(x:parent.frame.midX-width/2,y:parent.frame.midY-height/2))
            parent.addChildWindow(panel,ordered:.above)
        } else { panel.center() }
        panel.makeKeyAndOrderFront(nil)
        let result = NSApp.runModal(for:panel)
        parent?.removeChildWindow(panel); panel.orderOut(nil); scrim?.removeFromSuperview(); parent?.makeKey()
        return result
    }
}
