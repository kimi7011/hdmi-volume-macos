import AppKit

@MainActor
final class HDMIKeyboardAuthorizationWindowController: NSWindowController, NSWindowDelegate {
    private let onOpenSettings: () -> Void
    private let onCancel: () -> Void

    init(onOpenSettings: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.onOpenSettings = onOpenSettings
        self.onCancel = onCancel

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 150),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "等待鍵盤音量鍵授權"
        window.isReleasedWhenClosed = false
        window.delegate = self

        let instructions = NSTextField(wrappingLabelWithString:
            "請在「隱私權與安全性」的「裝置控制和資料取用」（輔助使用）允許 HDMI Volume。授權後會自動繼續。")
        let hint = NSTextField(wrappingLabelWithString:
            "若權限已開啟但仍在等待，請移除舊項目，再加入「應用程式」裡的 HDMI Volume。")
        hint.textColor = .secondaryLabelColor

        let cancelButton = NSButton(title: "取消", target: self, action: #selector(cancelAuthorization))
        cancelButton.keyEquivalent = "\u{1b}"
        let settingsButton = NSButton(title: "開啟系統設定", target: self, action: #selector(openSystemSettings))
        settingsButton.keyEquivalent = "\r"
        window.defaultButtonCell = settingsButton.cell as? NSButtonCell

        let buttons = NSStackView(views: [cancelButton, settingsButton])
        buttons.alignment = .centerY
        buttons.spacing = 8

        let stack = NSStackView(views: [instructions, hint, buttons])
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 8
        stack.setCustomSpacing(14, after: hint)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        window.contentView = content
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -18),
            instructions.widthAnchor.constraint(equalTo: stack.widthAnchor),
            hint.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func dismiss() {
        window?.orderOut(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancelAuthorization()
        return false
    }

    @objc private func openSystemSettings() {
        onOpenSettings()
    }

    @objc private func cancelAuthorization() {
        dismiss()
        onCancel()
    }
}
