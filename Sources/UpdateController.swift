import AppKit

@MainActor
final class HDMIUpdateController: NSObject {
    private let defaults = UserDefaults.standard
    private let canInstall: () -> Bool
    private let stopAudio: () -> Bool
    private let resumeAudio: () -> Void
    private let menuChanged: () -> Void
    private var ready: (release: HDMIRelease, data: Data)?
    private var window: HDMIMenuWindow?
    private var checking = false
    private var manual = false
    private(set) var installing = false

    init(canInstall: @escaping () -> Bool, stopAudio: @escaping () -> Bool,
         resumeAudio: @escaping () -> Void, menuChanged: @escaping () -> Void) {
        self.canInstall = canInstall
        self.stopAudio = stopAudio
        self.resumeAudio = resumeAudio
        self.menuChanged = menuChanged
    }

    func schedule() {
        let timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check(manually: false) }
        }
        timer.tolerance = 120
        check(manually: false)
    }

    func addItem(to menu: NSMenu) {
        let title: String
        if installing { title = "正在安裝更新⋯" }
        else if checking { title = "正在檢查與下載更新⋯" }
        else if let ready { title = "安裝更新 \(ready.release.version)⋯" }
        else { title = "檢查更新⋯" }
        let item = menu.addItem(withTitle: title, action: #selector(checkNow), keyEquivalent: "")
        item.target = self
        item.isEnabled = !installing
    }

    @objc private func checkNow() {
        if ready != nil { present(manually: true) }
        else { check(manually: true) }
    }

    private func check(manually: Bool) {
        guard !installing else { return }
        if checking {
            manual = manual || manually
            return
        }
        if !manually, let last = defaults.object(forKey: "LastUpdateCheck") as? Date,
           (0..<3600).contains(Date().timeIntervalSince(last)) { return }
        checking = true
        manual = manually
        menuChanged()
        Task {
            defer { checking = false; menuChanged() }
            do {
                let release = try await HDMIRelease.latest()
                if !release.isNewer(than: HDMIRelease.current) {
                    ready = nil
                    window?.orderOut(nil)
                    if manual { message("已是最新版本", "HDMI 音量控制 \(HDMIRelease.current)") }
                } else if manual || defaults.string(forKey: "SkippedUpdateVersion") != release.version {
                    if ready?.release != release {
                        let data = try await release.download()
                        window?.orderOut(nil)
                        ready = (release, data)
                    }
                    present(manually: manual)
                }
                defaults.set(Date(), forKey: "LastUpdateCheck")
            } catch {
                if manual { message("無法檢查更新", error.localizedDescription, offerDownload: true) }
            }
        }
    }

    private func present(manually: Bool) {
        guard let ready else { return }
        if !manually && (!canInstall() || window?.isVisible == true) { return }
        window?.orderOut(nil)
        let panel = HDMIMenuWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 280),
                                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = "HDMI 音量控制 \(ready.release.version) 已下載"
        let notes = NSTextView.scrollableTextView()
        let text = notes.documentView as! NSTextView
        text.isEditable = false
        text.font = .systemFont(ofSize: 13)
        text.textContainerInset = NSSize(width: 8, height: 8)
        text.string = ready.release.notes
        let hint = NSTextField(wrappingLabelWithString: "已核對 SHA-256。更新會重新開啟 App，音訊可能短暫中斷。設定會保留，macOS 可能要求重新授權。")
        let buttons = NSStackView(views: [
            NSButton(title: "略過此版本", target: self, action: #selector(skip)),
            NSButton(title: "稍後", target: self, action: #selector(later)),
            NSButton(title: "立即更新", target: self, action: #selector(install))
        ])
        let stack = NSStackView(views: [notes, hint, buttons])
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = panel.contentView!
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
            notes.widthAnchor.constraint(equalTo: stack.widthAnchor),
            hint.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        panel.center()
        window = panel
        // Background checks never activate the app over the user's current task.
        if manually { panel.presentFromMenu() } else { panel.orderFront(nil) }
    }

    @objc private func later() { window?.orderOut(nil) }

    @objc private func skip() {
        defaults.set(ready?.release.version, forKey: "SkippedUpdateVersion")
        ready = nil
        later()
        menuChanged()
    }

    @objc private func install() {
        guard let ready, !checking, !installing else { return }
        guard canInstall() else {
            message("請稍後再更新", "請先完成或取消音訊授權。")
            return
        }
        later()
        installing = true
        menuChanged()
        let bundle = Bundle.main.bundleURL
        Task {
            var resume = false
            do {
                let update = try await Task.detached(priority: .userInitiated) {
                    try HDMIStagedUpdate.prepare(ready.release, data: ready.data, over: bundle)
                }.value
                guard canInstall() else {
                    update.cleanUp()
                    throw HDMIUpdateError.changed
                }
                do { try update.replace() } catch { update.cleanUp(); throw error }
                resume = stopAudio()
                let config = NSWorkspace.OpenConfiguration()
                config.createsNewApplicationInstance = true
                config.activates = false
                if resume { config.arguments = ["--resume"] }
                do {
                    _ = try await NSWorkspace.shared.openApplication(at: bundle, configuration: config)
                } catch {
                    guard update.swap() else { throw HDMIUpdateError.rollback }
                    update.cleanUp()
                    throw error
                }
                update.cleanUp()
                installing = false
                NSApp.terminate(nil)
            } catch {
                installing = false
                menuChanged()
                if resume { resumeAudio() }
                message("無法安裝更新", error.localizedDescription, offerDownload: true)
            }
        }
    }

    private func message(_ title: String, _ detail: String, offerDownload: Bool = false) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "好")
        if offerDownload { alert.addButton(withTitle: "開啟下載頁面") }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(HDMIRelease.latestPage) }
    }
}
