import CryptoKit
import Darwin
import Foundation

enum HDMIUpdateError: LocalizedError {
    case release, checksum, image, changed, replacement, rollback
    var errorDescription: String? {
        switch self {
        case .release: return "無法讀取 GitHub 上的正式版本。"
        case .checksum: return "安裝檔的 SHA-256 不符，已停止更新。"
        case .image: return "無法驗證新版 App 或音訊驅動程式。"
        case .changed: return "目前的 App 已變更，請重新開啟後再檢查更新。"
        case .replacement: return "無法替換 App，請確認「應用程式」資料夾的寫入權限。"
        case .rollback: return "無法重新開啟或還原 App，請從 GitHub 下載 DMG 重新安裝。"
        }
    }
}

struct HDMIRelease: Equatable {
    static let repository = "kimi7011/hdmi-volume-macos"
    static let latestPage = URL(string: "https://github.com/\(repository)/releases/latest")!
    static let imageName = "HDMIVolume.dmg"
    static let appName = "HDMI Volume.app"
    static let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    let version: String
    let notes: String
    let digest: String
    let size: Int

    private struct Metadata: Decodable {
        struct Asset: Decodable {
            let name: String
            let digest: String?
            let size: Int
            let browser_download_url: String
        }
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let body: String?
        let assets: [Asset]
    }

    static func components(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == 3, numbers.allSatisfy({ $0 >= 0 }),
              numbers.map(String.init).joined(separator: ".") == version else { return nil }
        return numbers
    }

    func isNewer(than current: String) -> Bool {
        guard let old = Self.components(current), let new = Self.components(version) else { return false }
        return old.lexicographicallyPrecedes(new)
    }

    private static func url(_ version: String, _ name: String) -> URL {
        URL(string: "https://github.com/\(repository)/releases/download/v\(version)/\(name)")!
    }

    static func parse(_ data: Data) throws -> HDMIRelease {
        guard let info = try? JSONDecoder().decode(Metadata.self, from: data),
              !info.draft, !info.prerelease, info.tag_name.hasPrefix("v") else { throw HDMIUpdateError.release }
        let version = String(info.tag_name.dropFirst())
        guard components(version) != nil else { throw HDMIUpdateError.release }
        func asset(_ name: String) -> Metadata.Asset? {
            info.assets.first { $0.name == name && $0.browser_download_url == url(version, name).absoluteString }
        }
        guard let image = asset(imageName), (1...64 * 1024 * 1024).contains(image.size),
              let checksum = asset("SHA256SUMS.txt"), (1...65536).contains(checksum.size),
              let digest = image.digest, digest.hasPrefix("sha256:"), digest.count == 71,
              digest.dropFirst(7).allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw HDMIUpdateError.release }
        return HDMIRelease(version: version, notes: info.body ?? "",
                           digest: String(digest.dropFirst(7)).lowercased(), size: image.size)
    }

    private static func fetch(_ url: URL, limit: Int) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.setValue("HDMIVolume/\(current)", forHTTPHeaderField: "User-Agent")
        let (file, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme == "https",
              let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0, size <= limit
        else { throw HDMIUpdateError.release }
        return try Data(contentsOf: file)
    }

    static func latest() async throws -> HDMIRelease {
        let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
        return try parse(await fetch(url, limit: 1 << 20))
    }

    func verify(_ image: Data) throws {
        guard image.count == size,
              SHA256.hash(data: image).map({ String(format: "%02x", $0) }).joined() == digest
        else { throw HDMIUpdateError.checksum }
    }

    func download() async throws -> Data {
        let checksums = try await Self.fetch(Self.url(version, "SHA256SUMS.txt"), limit: 65536)
        let line = String(decoding: checksums, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard line == "\(digest)  \(Self.imageName)" else { throw HDMIUpdateError.checksum }
        let data = try await Self.fetch(Self.url(version, Self.imageName), limit: size)
        try verify(data)
        return data
    }
}

/// Keep both bundles on the same volume so replacement and rollback are atomic.
struct HDMIStagedUpdate {
    let installed: URL
    let staged: URL
    let previousVersion: String
    let version: String

    private static func run(_ path: String, _ args: [String]) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = args
        task.standardOutput = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw HDMIUpdateError.image }
    }

    static func check(_ app: URL, version: String) throws {
        guard (try app.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink == false,
              let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == "local.hdmivolume.app",
              info["CFBundleExecutable"] as? String == "HDMIVolume",
              info["CFBundleShortVersionString"] as? String == version,
              let hash = info["HDMIDriverCDHash"] as? String, hash.count == 40,
              hash.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw HDMIUpdateError.image }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        try run("/usr/bin/codesign", ["--verify", "--strict", "-R=cdhash H\"\(hash)\"",
                                     app.appendingPathComponent("Contents/Resources/HDMIVolume.driver").path])
    }

    static func prepare(_ release: HDMIRelease, data: Data, over installed: URL,
                        previousVersion: String = HDMIRelease.current) throws -> Self {
        guard release.isNewer(than: previousVersion) else { throw HDMIUpdateError.changed }
        try release.verify(data)
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let mount = scratch.appendingPathComponent("mount")
        let image = scratch.appendingPathComponent(HDMIRelease.imageName)
        var attached = false
        defer {
            if attached { try? run("/usr/bin/hdiutil", ["detach", "-force", mount.path]) }
            try? fm.removeItem(at: image)
            // Never recursively delete a mount point if detach fails.
            _ = rmdir(mount.path)
            _ = rmdir(scratch.path)
        }
        try data.write(to: image)
        try fm.createDirectory(at: mount, withIntermediateDirectories: false)
        try run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path])
        attached = true
        let source = mount.appendingPathComponent(HDMIRelease.appName)
        try check(source, version: release.version)
        let folder = installed.deletingLastPathComponent().appendingPathComponent(".hdmi-update-\(UUID().uuidString)")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let staged = folder.appendingPathComponent(HDMIRelease.appName)
        do {
            try run("/usr/bin/ditto", [source.path, staged.path])
            try check(staged, version: release.version)
            return Self(installed: installed, staged: staged, previousVersion: previousVersion, version: release.version)
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    func replace() throws {
        guard let info = NSDictionary(contentsOf: installed.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == "local.hdmivolume.app",
              info["CFBundleShortVersionString"] as? String == previousVersion,
              (try installed.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink == false
        else { throw HDMIUpdateError.changed }
        guard swap() else { throw HDMIUpdateError.replacement }
    }

    func swap() -> Bool {
        renameatx_np(AT_FDCWD, installed.path, AT_FDCWD, staged.path, UInt32(RENAME_SWAP)) == 0
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
    }
}
