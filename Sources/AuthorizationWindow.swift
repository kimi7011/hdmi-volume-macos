import AppKit

@MainActor
final class HDMIAuthorizationWindowController: NSWindowController, NSWindowDelegate {
    private let onOpenSettings: () -> Void
    private let onCancel: () -> Void
    private let instructions = NSTextField(wrappingLabelWithString: "")
    private let hint = NSTextField(wrappingLabelWithString: "")

    init(onOpenSettings: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.onOpenSettings = onOpenSettings
        self.onCancel = onCancel

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 162),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.isReleasedWhenClosed = false
        window.delegate = self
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

    func present(for authorization: HDMIAuthorizationKind) {
        switch authorization {
        case .keyboard:
            window?.title = "等待鍵盤音量鍵授權"
            instructions.stringValue = "請在「隱私權與安全性」的「裝置控制和資料取用」（輔助使用）允許 HDMI Volume。授權後會自動繼續。"
            hint.stringValue = "若權限已開啟但仍在等待，請移除舊項目，再加入「應用程式」裡的 HDMI Volume。"
        case .systemAudio:
            window?.title = "等待系統音訊擷取授權"
            instructions.stringValue = "請在「隱私權與安全性」的「螢幕與系統錄音」允許 HDMI Volume 擷取系統音訊。驗證成功後會自動繼續。"
            hint.stringValue = "若已允許但仍在等待，請確認「應用程式」裡的 HDMI Volume 已加入僅錄製系統音訊的清單。"
        }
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
