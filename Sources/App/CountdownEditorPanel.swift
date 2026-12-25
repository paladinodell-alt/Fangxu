import AppKit

/// Independent titled utility window: no modal loop and no child/scrim on
/// the transient Island panel. The host keeps exactly one editor alive.
final class CountdownEditorPanel: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private let errorLabel: NSTextField
    private let saveAction: () -> String?
    var onClose: (() -> Void)?

    init(title: String, detail: String, accessory: NSView, save: @escaping () -> String?) {
        saveAction = save
        let width = max(440, accessory.frame.width + 48)
        let height = accessory.frame.height + 160
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                        styleMask: [.titled, .closable, .utilityWindow],
                        backing: .buffered, defer: false)
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.appearance = AppTheme.appearance
        let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        panel.contentView = content

        let description = NSTextField(wrappingLabelWithString: detail)
        description.font = .systemFont(ofSize: 13)
        description.textColor = .secondaryLabelColor
        description.frame = NSRect(x: 24, y: height - 64, width: width - 48, height: 44)
        content.addSubview(description)

        accessory.frame.origin = NSPoint(x: 24, y: 90)
        content.addSubview(accessory)
        errorLabel = NSTextField(wrappingLabelWithString: "")
        errorLabel.textColor = .systemRed
        errorLabel.font = .systemFont(ofSize: 12)
        errorLabel.frame = NSRect(x: 24, y: 52, width: width - 48, height: 32)
        content.addSubview(errorLabel)

        super.init()
        panel.delegate = self
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelEditing))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        cancel.frame = NSRect(x: width - 204, y: 14, width: 84, height: 32)
        content.addSubview(cancel)
        let saveButton = NSButton(title: "保存", target: self, action: #selector(saveEditing))
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        saveButton.frame = NSRect(x: width - 112, y: 14, width: 88, height: 32)
        content.addSubview(saveButton)
        panel.defaultButtonCell = saveButton.cell as? NSButtonCell
    }

    var isVisible: Bool { panel.isVisible }
    func show() {
        if !panel.isVisible { panel.center() }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
    }

    @objc func saveEditing() {
        // Commit an in-progress text/stepper edit before validation.
        guard panel.makeFirstResponder(nil) else { return }
        if let error = saveAction() {
            errorLabel.stringValue = error
            return
        }
        panel.close()
    }

    @objc func cancelEditing() { panel.close() }

    func windowWillClose(_ notification: Notification) {
        // Clear the retained editor; close/cancel never call the save closure.
        let callback = onClose
        onClose = nil
        callback?()
    }
}
