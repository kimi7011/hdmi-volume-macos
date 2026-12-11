import AppKit
import CoreAudio
import Foundation

private let arguments = CommandLine.arguments
if arguments.count == 5 && arguments[1] == "--recover" {
    let route = Originals(media: arguments[2].isEmpty ? nil : arguments[2],
                          alerts: arguments[3].isEmpty ? nil : arguments[3], target: arguments[4])
    try FileHandle.standardOutput.write(contentsOf: Data([1]))
    _ = FileHandle.standardInput.readDataToEndOfFile()
    route.restore()
    exit(0)
}

if arguments.count == 4 && arguments[1] == "--probe",
   let rate = Double(arguments[2]), rate.isFinite, (8_000...384_000).contains(rate) {
    do {
        try AudioBridge.emitProbe(rate: rate, deviceUID: arguments[3])
        exit(0)
    } catch {
        fputs("HDMI capture probe: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

if arguments.count == 2 && arguments[1] == "--recover-login-route" {
    _ = AudioDevices.restoreOrphanedVirtualRoute()
    exit(0)
}

if arguments.count == 2 && arguments[1] == "--check" {
    let device = AudioDevices.id(for: virtualUID)
    let media = AudioDevices.defaultDevice(AudioDevices.media)
    let outputs = AudioDevices.hdmiOutputs()
    print("virtual: \(device.map(AudioDevices.name) ?? "missing")")
    print("virtual gain: \(device.flatMap(AudioDevices.gain).map { String($0) } ?? "missing")")
    print("media: \(AudioDevices.name(media))")
    print("alerts: \(AudioDevices.name(AudioDevices.defaultDevice(AudioDevices.alerts)))")
    for output in outputs { print("HDMI output: \(AudioDevices.name(output))") }
    if let selected = AudioDevices.preferredHDMIOutput(from: outputs, current: media) {
        print("HDMI selected: \(AudioDevices.name(selected))")
    }
    exit(device == nil ? 1 : 0)
}

enum HDMIAuthorizationKind: String {
    case keyboard
    case systemAudio = "system audio"
}

private enum HDMIAudioStartInterruption: Error {
    case canceled
    case keyboardAuthorizationLost
}

@MainActor
final class HDMIApplication: NSObject, NSApplicationDelegate {
    private var item: NSStatusItem?
    private var bridge: AudioBridge?
    private var timer: Timer?
    private var busy = false
    private lazy var updates = HDMIUpdateController(
        canInstall: { [weak self] in self?.busy == false && self?.pendingAuthorization == nil },
        stopAudio: { [weak self] in
            let active = self?.bridge != nil
            self?.stop()
            return active
        },
        resumeAudio: { [weak self] in self?.start() },
        menuChanged: { [weak self] in self?.updateMenu() }
    )
    private var settings = HDMIPreferences.load()
    private var savedVolume = AudioVolumeState.load(from: HDMIPreferences.volumeStateURL)
    private lazy var mixerSettings = HDMIMixerPreferences.load()
    private var runningMixerApps: [String: MixerRunningApplication] = [:]
    private var currentAppLevels: [String: HDMIMixerLevel] = [:]
    private var nextMixerDiscovery: TimeInterval = 0
    private var displayedVolume: Float32?
    private var testMode: Bool { arguments.count == 3 && arguments[1] == "--test-output" }
    private var loginMode: Bool { arguments.dropFirst().first == "--activate-at-login" }
    private var launcher: URL? { Bundle.main.url(forResource: "activate-at-login", withExtension: "sh") }
    private var settingsWindow: HDMISettingsWindowController?
    private var authorizationWindow: HDMIAuthorizationWindowController?
    private var authorizationTimer: Timer?
    private var pendingAuthorization: HDMIAuthorizationKind?
    private var preparingAudio = false
    private var preparationCanceled = false
    private var mixerWindow: HDMIAppMixerWindowController?
    private var volumeHUD: HDMIVolumeHUD?
    private var keyboardPermission = false
    private var keyboardTapActive = false
    private var nextKeyboardCheck: TimeInterval = 0
    private lazy var keyboardVolume = HDMIKeyboardVolume(onStep: { [weak self] direction in
        guard let self, self.settings.keyboardVolumeKeys else { return }
        self.stepVolume(direction, showsHUD: true)
    })

    func applicationDidFinishLaunching(_ notification: Notification) {
        let bundle = Bundle.main.bundleURL
        if bundle.path.contains("/AppTranslocation/") ||
            (try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true {
            showAlert("請先安裝 HDMI 音量控制", "把 DMG 裡的 HDMI Volume 拖到「應用程式」，再從「應用程式」開啟。")
            NSApp.terminate(nil)
            return
        }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item?.button?.image = NSImage(systemSymbolName: "hifispeaker", accessibilityDescription: "HDMI 音量控制")
        updateMenu()
        ProcessInfo.processInfo.disableAutomaticTermination("HDMI audio routing")
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspace.addObserver(self, selector: #selector(mixerApplicationChanged(_:)), name: name, object: nil)
        }
        if settings.launchAtLogin, let launcher, HDMIPreferences.loginNeedsMigration(launcher: launcher) {
            do { try HDMIPreferences.setLoginEnabled(true, launcher: launcher) }
            catch { fputs("HDMI login migration: \(error.localizedDescription)\n", stderr) }
        }
        // A previous crash can leave the virtual device selected with no bridge, which
        // silences the Mac and blocks the authorization probe from starting again.
        _ = AudioDevices.restoreOrphanedVirtualRoute()
        let shouldStart = testMode || (loginMode && settings.launchAtLogin) || arguments.dropFirst().first == "--resume"
        if !testMode { updates.schedule() }
        if shouldStart { start() }
        else if !HDMIDriverInstaller.isInstalled { installDriver(thenStart: false) }
        if loginMode && arguments.contains("--request-keyboard-access") && pendingAuthorization == nil {
            showSettings()
            requestKeyboardPermission()
        }
    }

    private func updateMenu() {
        let menu = NSMenu()
        if let bridge {
            let connected = menu.addItem(withTitle: "輸出至 " + AudioDevices.name(bridge.target), action: nil, keyEquivalent: "")
            connected.isEnabled = false
        }
        let title: String
        if pendingAuthorization == .keyboard {
            title = "正在等待鍵盤音量鍵授權⋯"
        } else if pendingAuthorization == .systemAudio {
            title = "正在等待系統音訊擷取授權⋯"
        } else if busy {
            title = "正在檢查音訊⋯"
        } else {
            title = bridge == nil ? "開始控制 HDMI 音量" : "停止並恢復音訊"
        }
        let toggle = menu.addItem(withTitle: title, action: #selector(toggleAudio), keyEquivalent: "")
        toggle.target = self
        toggle.isEnabled = !busy || pendingAuthorization != nil
        let mixer = menu.addItem(withTitle: "各 App 音量⋯", action: #selector(showMixer), keyEquivalent: "")
        mixer.target = self
        let preferences = menu.addItem(withTitle: "設定⋯", action: #selector(showSettings), keyEquivalent: ",")
        preferences.target = self
        updates.addItem(to: menu)
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "結束 HDMI 音量控制", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        item?.menu = menu
        item?.button?.toolTip = bridge == nil ? "HDMI 音量控制" : "HDMI 音量控制使用中"
    }

    @objc private func showSettings() {
        synchronizeKeyboard(force: true)
        if settingsWindow == nil {
            settingsWindow = HDMISettingsWindowController(
                onChange: { [weak self] in self?.changeSettings($0) },
                onVolume: { [weak self] in self?.changeVolume($0) },
                onStep: { [weak self] in self?.stepVolume($0) },
                onKeyboardPermission: { [weak self] in self?.requestKeyboardPermission() }
            )
        }
        settingsWindow?.present(settings: settings, volume: liveVolume()?.gain, keyboardPermission: keyboardPermission)
    }

    @objc private func showMixer() {
        refreshMixerApplications(force: true)
        if mixerWindow == nil {
            mixerWindow = HDMIAppMixerWindowController(
                onCurrentChange: { [weak self] app, level in self?.changeAppVolume(app, level: level) },
                onDefaultChange: { [weak self] app, level in self?.changeAppDefault(app, level: level) },
                onVisibilityChange: { [weak self] app, hidden in self?.changeAppVisibility(app, hidden: hidden) }
            )
        }
        mixerWindow?.present(rows: mixerRows(), enabled: bridge?.isPerAppMixerActive == true,
                             fallbackReason: bridge?.perAppMixerFallbackReason)
    }

    private func mixerRows() -> [HDMIMixerRowState] {
        let identifiers = Set(runningMixerApps.keys).union(mixerSettings.defaults.keys).union(mixerSettings.hiddenIDs)
        return identifiers.map { identifier in
            let app = runningMixerApps[identifier]?.app ?? MixerApplicationCatalog.savedApp(identifier)
            return HDMIMixerRowState(app: app, currentLevel: currentAppLevels[identifier],
                                     defaultLevel: mixerSettings[identifier], isHidden: mixerSettings.hiddenIDs.contains(identifier))
        }.sorted {
            if ($0.currentLevel != nil) != ($1.currentLevel != nil) { return $0.currentLevel != nil }
            let byName = $0.app.displayName.localizedStandardCompare($1.app.displayName)
            return byName == .orderedSame ? $0.app.bundleID < $1.app.bundleID : byName == .orderedAscending
        }
    }

    private func refreshMixerWindow() {
        guard let mixerWindow else { return }
        mixerWindow.refresh(rows: mixerRows(), enabled: bridge?.isPerAppMixerActive == true,
                            fallbackReason: bridge?.perAppMixerFallbackReason)
    }

    private func refreshMixerApplications(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now >= nextMixerDiscovery else { return }
        nextMixerDiscovery = now + 0.75
        let running = MixerApplicationCatalog.running()
        guard running.mapValues(\.processIDs) != runningMixerApps.mapValues(\.processIDs) else { return }
        for (identifier, app) in running {
            if runningMixerApps[identifier]?.processIDs.isDisjoint(with: app.processIDs) ?? true {
                currentAppLevels[identifier] = mixerSettings[identifier]
            }
        }
        currentAppLevels = currentAppLevels.filter { running[$0.key] != nil }
        runningMixerApps = running
        applyAppMix()
        refreshMixerWindow()
    }

    @objc nonisolated private func mixerApplicationChanged(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.busy || self.bridge?.isPerAppMixerActive == true ||
                    self.mixerWindow?.window?.isVisible == true else { return }
            self.refreshMixerApplications(force: true)
        }
    }

    private func appGains() -> [String: Float] {
        mixerSettings.defaults.mapValues(\.gain).merging(currentAppLevels.mapValues(\.gain)) { _, current in current }
    }

    private func applyAppMix() {
        // Hidden Wine helpers (e.g. Nexon Launcher) should not steal device-bypass taps.
        let processIDs = runningMixerApps
            .filter { !mixerSettings.hiddenIDs.contains($0.key) }
            .mapValues(\.processIDs)
        bridge?.setAppMix(gains: appGains(), processIDs: processIDs)
    }

    private func changeAppVolume(_ identifier: String, level: HDMIMixerLevel) {
        guard bridge?.isPerAppMixerActive == true, let current = currentAppLevels[identifier], current != level else { return }
        currentAppLevels[identifier] = level
        applyAppMix()
        refreshMixerWindow()
    }

    private func changeAppDefault(_ identifier: String, level: HDMIMixerLevel) {
        var next = mixerSettings
        next[identifier] = level
        saveMixerSettings(next)
    }

    private func changeAppVisibility(_ identifier: String, hidden: Bool) {
        var next = mixerSettings
        if hidden { next.hiddenIDs.insert(identifier) } else { next.hiddenIDs.remove(identifier) }
        saveMixerSettings(next)
    }

    private func saveMixerSettings(_ next: HDMIMixerSettings) {
        do {
            try HDMIMixerPreferences.save(next)
            mixerSettings = next
            applyAppMix()
        } catch {
            showAlert("無法儲存混音設定", error.localizedDescription)
        }
        refreshMixerWindow()
    }

    @objc private func toggleAudio() {
        if let pendingAuthorization {
            authorizationWindow?.present(for: pendingAuthorization)
        } else if bridge != nil {
            stop()
        } else {
            start()
        }
    }

    private func start() {
        guard !busy, !updates.installing, bridge == nil, pendingAuthorization == nil else { return }
        if !testMode && !HDMIDriverInstaller.isInstalled {
            installDriver(thenStart: true)
            return
        }
        startAudio()
    }

    private func installDriver(thenStart: Bool) {
        busy = true
        updateMenu()
        Task {
            do {
                if try HDMIDriverInstaller.requestInstallation() {
                    for _ in 0..<24 where AudioDevices.id(for: virtualUID) == nil {
                        try await Task.sleep(for: .milliseconds(500))
                    }
                    guard AudioDevices.id(for: virtualUID) != nil else {
                        throw AudioFailure(message: "macOS 尚未載入音訊驅動程式，請重新啟動 Mac 後再試。")
                    }
                    if !thenStart { showAlert("已安裝音訊驅動程式", "從選單列的喇叭圖示選「開始控制 HDMI 音量」。") }
                    busy = false
                    updateMenu()
                    if thenStart { start() }
                    return
                }
            } catch {
                showAlert("無法啟用音訊驅動程式", error.localizedDescription)
            }
            busy = false
            updateMenu()
        }
    }

    private func startAudio() {
        guard !busy else { return }
        _ = AudioDevices.restoreOrphanedVirtualRoute()
        let target: AudioDeviceID
        if testMode {
            guard let selected = AudioDevices.id(for: arguments[2]), AudioDevices.canOutput(selected) else {
                finishAuthorizationWait()
                stop()
                showStartupError("找不到指定的測試輸出。")
                return
            }
            target = selected
        } else {
            let devices = AudioDevices.hdmiOutputs()
            let current = AudioDevices.defaultDevice(AudioDevices.media)
            guard let selected = AudioDevices.preferredHDMIOutput(from: devices, current: current) else {
                finishAuthorizationWait()
                stop()
                let message = devices.isEmpty ? "找不到 HDMI 音訊輸出。請確認電視或螢幕已開啟，並切換到這台 Mac 使用的 HDMI 輸入。"
                    : "找到多個 HDMI 音訊輸出。請在「系統設定 → 聲音」選取要控制的 HDMI 裝置，再按一次開始。"
                showStartupError(message)
                return
            }
            target = selected
        }
        guard synchronizeKeyboard(force: true, preparing: true) else {
            waitForAuthorization(.keyboard)
            return
        }

        let startingVolume = settings.rememberVolume ? savedVolume ?? .initial : .initial
        refreshMixerApplications(force: true)
        let initialGains = appGains()
        let initialProcessIDs = runningMixerApps
            .filter { !mixerSettings.hiddenIDs.contains($0.key) }
            .mapValues(\.processIDs)
        let keyboardRequired = settings.keyboardVolumeKeys
        busy = true
        preparingAudio = true
        if pendingAuthorization != .systemAudio {
            logAuthorization(.systemAudio, "pending")
        }
        updateMenu()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                let route = try AudioBridge(target: target, perAppMixer: true)
                route.setAppMix(gains: initialGains, processIDs: initialProcessIDs)
                try route.prepare()
                try DispatchQueue.main.sync {
                    guard let self else { throw HDMIAudioStartInterruption.canceled }
                    try self.validateAudioActivation()
                }
                try route.activate(initialVolume: startingVolume) {
                    guard !keyboardRequired || HDMIKeyboardVolume.hasPermission else {
                        throw HDMIAudioStartInterruption.keyboardAuthorizationLost
                    }
                }
                return route
            }
            DispatchQueue.main.async {
                self?.finishAudioActivation(result)
            }
        }
    }

    private func validateAudioActivation() throws {
        preparingAudio = false
        guard !preparationCanceled else { throw HDMIAudioStartInterruption.canceled }
        logAuthorization(.systemAudio, "ready")
        finishAuthorizationWait()
        guard synchronizeKeyboard(force: true, preparing: true) else {
            throw HDMIAudioStartInterruption.keyboardAuthorizationLost
        }
        updateMenu()
    }

    private func finishAudioActivation(_ result: Result<AudioBridge, Error>) {
        preparingAudio = false
        busy = false
        if preparationCanceled {
            preparationCanceled = false
            updateMenu()
            return
        }
        switch result {
        case .failure(let error):
            handleAudioStartFailure(error)
        case .success(let route):
            bridge = route
            guard checkActiveKeyboard(force: true) else { return }
            applyAppMix()
            let timer = Timer(timeInterval: 0.12, target: self, selector: #selector(updateAudio),
                              userInfo: nil, repeats: true)
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
            updateAudio()
            guard bridge != nil else { return }
            if testMode || loginMode || arguments.dropFirst().first == "--resume" { fputs("HDMI route active\n", stderr) }
            refreshMixerWindow()
            updateMenu()
        }
    }

    private func handleAudioStartFailure(_ error: Error) {
        if error is HDMISystemAudioAuthorizationRequired {
            waitForAuthorization(.systemAudio)
        } else if (error as? HDMIAudioStartInterruption) == .keyboardAuthorizationLost {
            waitForAuthorization(.keyboard)
        } else if (error as? HDMIAudioStartInterruption) == .canceled {
            stop()
        } else {
            finishAuthorizationWait()
            stop()
            showStartupError(error.localizedDescription)
        }
    }

    private func liveVolume() -> AudioVolumeState? {
        guard let bridge, AudioDevices.defaultDevice(AudioDevices.media) == bridge.virtual else { return nil }
        return AudioDevices.volumeState(bridge.virtual)
    }

    private func remember(_ state: AudioVolumeState?) {
        guard settings.rememberVolume, let state, state != savedVolume else { return }
        do {
            try state.save(to: HDMIPreferences.volumeStateURL)
            savedVolume = state
        } catch {
            fputs("HDMI volume memory: \(error.localizedDescription)\n", stderr)
        }
    }

    @objc private func updateAudio() {
        let previousFallback = bridge?.perAppMixerFallbackReason
        guard bridge?.refreshGain() == true else { stop(); return }
        guard checkActiveKeyboard() else { return }
        if bridge?.isPerAppMixerActive == true { refreshMixerApplications() }
        if bridge?.perAppMixerFallbackReason != previousFallback { refreshMixerWindow() }
        let state = liveVolume()
        remember(state)
        if state?.gain != displayedVolume {
            displayedVolume = state?.gain
            settingsWindow?.refresh(settings: settings, volume: displayedVolume, keyboardPermission: keyboardPermission)
        }
    }

    private func changeVolume(_ requested: Float32) {
        guard requested.isFinite else { return }
        setVolume(VolumeControl.closestLevel(to: requested, steps: settings.volumeSteps))
    }

    private func stepVolume(_ direction: Int, showsHUD: Bool = false) {
        guard let current = liveVolume() else { return }
        let next = VolumeControl.nextLevel(from: current.gain, direction: direction, steps: settings.volumeSteps)
        setVolume(next, showsHUD: showsHUD)
    }

    private func setVolume(_ level: Float32, showsHUD: Bool = false) {
        guard let bridge, AudioDevices.defaultDevice(AudioDevices.media) == bridge.virtual else { return }
        do {
            try AudioDevices.setVolumeState(AudioVolumeState(volume: level, muted: level == 0), on: bridge.virtual)
            updateAudio()
            if showsHUD, let applied = liveVolume()?.gain {
                if volumeHUD == nil { volumeHUD = HDMIVolumeHUD() }
                let anchor = item?.button.flatMap { button in
                    button.window?.convertToScreen(button.convert(button.bounds, to: nil))
                }
                volumeHUD?.show(volume: applied, anchor: anchor)
            }
        } catch {
            settingsWindow?.refresh(settings: settings, volume: liveVolume()?.gain, keyboardPermission: keyboardPermission)
            showAlert("無法調整 HDMI 音量", error.localizedDescription)
        }
    }

    private func changeSettings(_ next: HDMISettings) {
        guard !busy else {
            settingsWindow?.refresh(settings: settings, volume: liveVolume()?.gain, keyboardPermission: keyboardPermission)
            return
        }
        let previous = settings
        do {
            if next.launchAtLogin != previous.launchAtLogin {
                guard let launcher else { throw AudioFailure(message: "找不到登入啟動程式。") }
                try HDMIPreferences.setLoginEnabled(next.launchAtLogin, launcher: launcher)
                do { try HDMIPreferences.save(next) }
                catch {
                    try? HDMIPreferences.setLoginEnabled(previous.launchAtLogin, launcher: launcher)
                    throw error
                }
            } else {
                try HDMIPreferences.save(next)
            }
            settings = next
            if pendingAuthorization != nil {
                pollAuthorization()
            } else if bridge != nil {
                _ = checkActiveKeyboard(force: true)
            } else {
                synchronizeKeyboard(force: true)
            }
            remember(liveVolume())
        } catch {
            showAlert("無法儲存 HDMI 設定", error.localizedDescription)
        }
        settingsWindow?.refresh(settings: settings, volume: liveVolume()?.gain, keyboardPermission: keyboardPermission)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if bridge != nil { _ = checkActiveKeyboard(force: true) }
        else { synchronizeKeyboard(force: true) }
    }

    @objc private func requestKeyboardPermission() {
        if HDMIKeyboardVolume.hasPermission {
            openKeyboardAuthorizationSettings()
            return
        }
        HDMIKeyboardVolume.requestPermission()
        synchronizeKeyboard(force: true)
    }

    private func openKeyboardAuthorizationSettings() {
        openAuthorizationSettings(.keyboard)
    }

    private func openAuthorizationSettings(_ kind: HDMIAuthorizationKind) {
        let pane = kind == .keyboard ? "Privacy_Accessibility" : "Privacy_ScreenCapture"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func logAuthorization(_ kind: HDMIAuthorizationKind, _ state: String) {
        fputs("HDMI \(kind.rawValue) authorization \(state)\n", stderr)
    }

    private func waitForAuthorization(_ kind: HDMIAuthorizationKind) {
        guard pendingAuthorization != kind else { return }
        finishAuthorizationWait()
        pendingAuthorization = kind
        let timer = Timer(timeInterval: kind == .keyboard ? 1 : 5, target: self, selector: #selector(pollAuthorization),
                          userInfo: nil, repeats: true)
        authorizationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        if authorizationWindow == nil {
            authorizationWindow = HDMIAuthorizationWindowController(
                onOpenSettings: { [weak self] in
                    guard let self, let kind = self.pendingAuthorization else { return }
                    self.openAuthorizationSettings(kind)
                },
                onCancel: { [weak self] in self?.cancelAuthorization() }
            )
        }
        logAuthorization(kind, "pending")
        updateMenu()
        authorizationWindow?.present(for: kind)
        if kind == .keyboard, !HDMIKeyboardVolume.hasPermission { HDMIKeyboardVolume.requestPermission() }
    }

    private func finishAuthorizationWait() {
        authorizationTimer?.invalidate()
        authorizationTimer = nil
        pendingAuthorization = nil
        authorizationWindow?.dismiss()
    }

    @objc private func pollAuthorization() {
        guard let pendingAuthorization, !busy else { return }
        if pendingAuthorization == .keyboard {
            guard synchronizeKeyboard(force: true, preparing: true) else { return }
            finishAuthorizationWait()
            logAuthorization(.keyboard, "ready")
        }
        startAudio()
    }

    private func cancelAuthorization() {
        guard let kind = pendingAuthorization ?? (preparingAudio ? .systemAudio : nil) else { return }
        preparationCanceled = preparingAudio
        finishAuthorizationWait()
        logAuthorization(kind, "canceled")
        stop()
    }

    private func checkActiveKeyboard(force: Bool = false) -> Bool {
        guard synchronizeKeyboard(force: force) else {
            stop()
            waitForAuthorization(.keyboard)
            return false
        }
        return true
    }

    @discardableResult
    private func synchronizeKeyboard(force: Bool = false, preparing: Bool = false) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now >= nextKeyboardCheck else { return !settings.keyboardVolumeKeys || keyboardTapActive }
        nextKeyboardCheck = now + 1

        let needsTap = preparing || busy || bridge != nil || pendingAuthorization != nil
        let permission = settings.keyboardVolumeKeys && HDMIKeyboardVolume.hasPermission
        let ready = permission && (!needsTap || keyboardVolume.start())
        let tapping = ready && bridge != nil
        if !needsTap || !ready { keyboardVolume.stop() }
        keyboardVolume.interceptsVolumeKeys = tapping
        if tapping && !keyboardTapActive {
            fputs("HDMI keyboard volume keys active\n", stderr)
        }
        keyboardTapActive = tapping
        if !tapping { volumeHUD?.dismiss() }
        if keyboardPermission != ready {
            keyboardPermission = ready
            settingsWindow?.refresh(settings: settings, volume: liveVolume()?.gain, keyboardPermission: ready)
        }
        return !settings.keyboardVolumeKeys || ready
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        keyboardVolume.stop()
        volumeHUD?.dismiss()
        keyboardTapActive = false
        remember(liveVolume())
        bridge?.stop()
        bridge = nil
        displayedVolume = nil
        settingsWindow?.refresh(settings: settings, volume: nil, keyboardPermission: keyboardPermission)
        refreshMixerWindow()
        updateMenu()
    }

    private func showStartupError(_ message: String) {
        if testMode || loginMode {
            fputs("HDMI error: \(message)\n", stderr)
            NSApp.terminate(nil)
            return
        }
        showAlert("無法啟動 HDMI 音量控制", message)
    }

    private func showAlert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func quitApp() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        updates.installing || (busy && !preparingAudio) ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if pendingAuthorization != nil || preparingAudio {
            cancelAuthorization()
        } else {
            stop()
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = HDMIApplication()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
