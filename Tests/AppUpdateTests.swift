import CryptoKit
import Foundation

@main
enum AppUpdateTests {
    static func main() throws {
        let image = Data("test".utf8)
        let digest = SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined()
        func release(_ version: String = "0.10.0", test: Bool = false, draft: Bool = false,
                     host: String = "github.com", tag: String? = nil) -> HDMIRelease? {
            let prefix = "https://\(host)/\(HDMIRelease.repository)/releases/download/v\(tag ?? version)/"
            let assets: [[String: Any]] = [HDMIRelease.imageName, "SHA256SUMS.txt"].map {
                ["name": $0, "browser_download_url": prefix + $0, "digest": "sha256:" + digest, "size": image.count]
            }
            return try? HDMIRelease.parse(JSONSerialization.data(withJSONObject: [
                "tag_name": "v" + version, "draft": draft, "prerelease": test, "assets": assets
            ]))
        }
        let candidate = release()!
        precondition(candidate.isNewer(than: "0.9.99"))
        precondition(!candidate.isNewer(than: "0.10.0") && !candidate.isNewer(than: "1.0.0"))
        precondition(release(test: true) == nil && release(draft: true) == nil)
        precondition(release(host: "example.com") == nil && release(tag: "1.2.3") == nil)
        for bad in ["1.2.3-beta", "1.2.3/..", "0..3", "1.2.-1", "01.2.3", "1.0"] { precondition(release(bad) == nil) }
        try candidate.verify(image)
        precondition((try? candidate.verify(Data("fail".utf8))) == nil)
        print("Release versions, asset origins, stable channel and checksums passed.")

        guard CommandLine.arguments.count == 3 else { return }
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let version = CommandLine.arguments[2]
        let real = HDMIRelease(version: version, notes: "",
                               digest: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), size: data.count)
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: scratch) }
        let app = scratch.appendingPathComponent(HDMIRelease.appName)
        try fm.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let plist = app.appendingPathComponent("Contents/Info.plist")
        let old: NSDictionary = ["CFBundleIdentifier": "local.hdmivolume.app", "CFBundleShortVersionString": "0.0.1"]
        try old.write(to: plist)
        let update = try HDMIStagedUpdate.prepare(real, data: data, over: app, previousVersion: "0.0.1")
        defer { update.cleanUp() }
        try update.replace()
        try HDMIStagedUpdate.check(app, version: version)
        precondition(update.swap())
        precondition(NSDictionary(contentsOf: plist) == old)
        try fm.removeItem(at: plist)
        precondition((try? update.replace()) == nil)
        print("Read-only DMG staging, app and driver verification, atomic replacement, rollback and stale target passed.")
    }
}
