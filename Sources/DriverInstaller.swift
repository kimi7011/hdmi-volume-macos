import AppKit

enum HDMIDriverInstaller {
    static let installedPath = "/Library/Audio/Plug-Ins/HAL/HDMIVolume.driver"

    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: installedPath)
    }

    // Only publish a root-owned copy after checking it against the signed app's
    // embedded driver hash. Never execute a script from a user-writable folder as root.
    static func installCommand(source: String, hash: String) throws -> String {
        guard hash.count == 40, hash.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let quoted = "'" + source.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return """
        set -eu
        hal=/Library/Audio/Plug-Ins/HAL
        /bin/mkdir -p "$hal"
        target="$hal/HDMIVolume.driver"
        test ! -e "$target" && test ! -L "$target" || exit 1
        tmp=$(/usr/bin/mktemp -d "$hal/.hdmi-install.XXXXXXXX")
        trap '/bin/rm -rf "$tmp"' EXIT
        driver="$tmp/HDMIVolume.driver"
        /usr/bin/ditto \(quoted) "$driver"
        test -z "$(/usr/bin/find "$driver" -type l -print)"
        /usr/sbin/chown -R root:wheel "$driver"
        /bin/chmod -RN "$driver"
        /bin/chmod -R go-w "$driver"
        /usr/bin/codesign --verify --strict -R='cdhash H"\(hash)"' "$driver"
        /bin/mv -n "$driver" "$target"
        test ! -e "$driver"
        /usr/bin/killall coreaudiod || true
        """
    }

    @MainActor
    static func requestInstallation() throws -> Bool {
        let alert = NSAlert()
        alert.messageText = "安裝 HDMI 音量控制的音訊驅動程式"
        alert.informativeText = "第一次使用需要管理員授權。安裝會短暫中斷這台 Mac 的音訊，請先暫停通話或播放。"
        alert.addButton(withTitle: "安裝")
        alert.addButton(withTitle: "稍後")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        guard let driver = Bundle.main.url(forResource: "HDMIVolume", withExtension: "driver"),
              let hash = Bundle.main.object(forInfoDictionaryKey: "HDMIDriverCDHash") as? String else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let command = try installCommand(source: driver.path, hash: hash)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        guard let script = NSAppleScript(source: "do shell script \"\(command)\" with administrator privileges") else {
            throw CocoaError(.executableLoad)
        }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
        if let error {
            if error[NSAppleScript.errorNumber] as? Int == -128 { return false }
            throw NSError(domain: "HDMIDriver", code: 1, userInfo: [
                NSLocalizedDescriptionKey: error[NSAppleScript.errorMessage] as? String ?? "請重新下載安裝檔。"
            ])
        }
        return true
    }
}
