//
//  UpdateInstaller.swift
//  TokenTrackerCore
//
//  应用内更新：拉 GitHub 最新 release → 下载 dmg → 校验 → 挂载 → 换掉自身
//  bundle → 重启。Swift 版独有（Python 版只有 updatecheck 的检查部分），
//  不碰 ~/.tokentracker/update_check.json 的格式，两版缓存仍然通用。
//
//  ⚠️ 签名现状：仓库目前是 ad-hoc 签名、未公证。从网上下回来的 dmg 带
//  com.apple.quarantine，ad-hoc 的包过不了 Gatekeeper 评估，所以安装的最后
//  一步必须清掉 quarantine 属性，否则换完直接起不来。这是在给自己开后门，
//  因此清之前必须全部通过：GitHub API（HTTPS）给出的 sha256（缺失即拒装）、codesign 校验、
//  bundle id 一致。正经解法是 Developer ID 签名 + 公证，那样这一步就能删掉。
//

import CryptoKit
import Foundation

public struct ReleaseAsset: Equatable, Sendable {
    public var name: String
    public var downloadURL: String
    public var size: Int64
    /// GitHub API 的 digest 字段，形如 "sha256:abc..."；老 release 可能没有
    public var sha256: String?
}

public struct ReleaseInfo: Equatable, Sendable {
    public var tag: String
    public var htmlURL: String
    public var dmg: ReleaseAsset?
}

public enum UpdateInstallError: LocalizedError, Equatable {
    case noRelease
    case noAsset
    case badJSON
    case checksumMismatch(expected: String, actual: String)
    /// 发布资产没有 GitHub digest：ad-hoc 签名包无法另行证明来源，拒绝自动安装。
    case missingChecksum
    case notAnAppBundle(String)
    case appNotFoundInDMG
    case bundleIDMismatch(expected: String, actual: String)
    case commandFailed(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .noRelease: return "没有查到发布版本"
        case .noAsset: return "这个版本没有提供 .dmg 安装包"
        case .badJSON: return "GitHub 返回的内容无法解析"
        case .checksumMismatch(let e, let a):
            return "下载校验失败（期望 \(e.prefix(12))…，实际 \(a.prefix(12))…）"
        case .missingChecksum: return "这个版本没有提供安装包校验值，无法自动安装，请从发布页手动下载"
        case .notAnAppBundle(let p): return "当前不是以 .app 方式运行（\(p)），无法自我更新"
        case .appNotFoundInDMG: return "安装包里找不到 TokenTracker.app"
        case .bundleIDMismatch(let e, let a):
            return "安装包的标识不匹配（期望 \(e)，实际 \(a)）"
        case .commandFailed(let cmd, let code): return "\(cmd) 失败（退出码 \(code)）"
        }
    }
}

public struct UpdateInstaller: Sendable {
    /// 当前构建写进 Info.plist 的 Bundle ID（见 scripts/build_swift_app.sh）。
    public static let bundleID = "com.tokentracker.desktop.v2"

    /// 本项目的 Bundle ID 命名空间。
    public static let bundleIDRoot = "com.tokentracker.desktop"

    /// 安装包的 Bundle ID 是否属于本项目。
    ///
    /// 用命名空间而不是精确单值，是因为精确匹配会让每一次 Bundle ID 迁移都
    /// 切断升级链：旧版本编译进去的是旧值，拿到新 DMG 会判成「冒名」而拒装，
    /// 用户只能手工下载。v0.2.11 从 com.tokentracker.desktop 迁到 .v2 时就是
    /// 这样（那批已发布的版本无法追溯修复，只能靠发版说明提示手动安装）。
    ///
    /// 这不削弱防冒名：前缀后必须紧跟 "."，所以 com.tokentracker.desktopEVIL
    /// 之类的近似名仍会被拒；而真正的冒名包还要先过 SHA-256 校验与
    /// codesign --verify 两道。
    public static func isAcceptedBundleID(_ id: String) -> Bool {
        id == bundleIDRoot || id.hasPrefix(bundleIDRoot + ".")
    }

    /// 注入缝：抓 JSON（测试注入）
    public var fetch: @Sendable (String) throws -> Data
    /// 注入缝：下载文件到本地（测试注入）。progress 取值 0…1
    public var downloadFile: @Sendable (String, @escaping @Sendable (Double) -> Void) throws -> URL
    /// 注入缝：跑外部命令，返回 stdout（测试注入，避免真的挂载/替换）
    public var run: @Sendable ([String]) throws -> String

    public init(fetch: (@Sendable (String) throws -> Data)? = nil,
                downloadFile: (@Sendable (String, @escaping @Sendable (Double) -> Void) throws -> URL)? = nil,
                run: (@Sendable ([String]) throws -> String)? = nil) {
        self.fetch = fetch ?? Self.defaultFetch
        self.downloadFile = downloadFile ?? Self.defaultDownload
        self.run = run ?? Self.defaultRun
    }

    // ------------------------------------------------------------ 查询 ----

    /// 解析 GitHub releases/latest 的响应；挑第一个 .dmg 资产。
    public static func parseRelease(_ data: Data) throws -> ReleaseInfo {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UpdateInstallError.badJSON
        }
        return try parseRelease(obj)
    }

    private static func parseRelease(_ obj: [String: Any]) throws -> ReleaseInfo {
        let tag = obj["tag_name"] as? String ?? ""
        guard !tag.isEmpty else { throw UpdateInstallError.noRelease }
        let assets = obj["assets"] as? [[String: Any]] ?? []
        let dmg = assets.first { ($0["name"] as? String ?? "").hasSuffix(".dmg") }.map {
            ReleaseAsset(name: $0["name"] as? String ?? "",
                         downloadURL: $0["browser_download_url"] as? String ?? "",
                         size: ($0["size"] as? NSNumber)?.int64Value ?? 0,
                         sha256: ($0["digest"] as? String)?
                             .replacingOccurrences(of: "sha256:", with: ""))
        }
        return ReleaseInfo(tag: tag, htmlURL: obj["html_url"] as? String ?? "", dmg: dmg)
    }

    public func latestRelease(beta: Bool = false) throws -> ReleaseInfo {
        let url = UpdateChecker.releasesURL(beta: beta)
        guard beta else { return try Self.parseRelease(fetch(url)) }
        let listing = Result { try fetch(url) }
        let listed = (try? listing.get()).flatMap(UpdateChecker.newestRelease(inList:))
            .flatMap { try? Self.parseRelease($0) }
        if let tagged = publishedReleaseFromTags(newerThan: listed?.tag) { return tagged }
        if let listed { return listed }
        _ = try listing.get()
        throw UpdateInstallError.noRelease
    }

    private struct RepositoryTag: Decodable {
        let name: String
    }

    /// GitHub may expose a published release by tag before it appears in the release list.
    private func publishedReleaseFromTags(newerThan listedTag: String?) -> ReleaseInfo? {
        let repo = "https://api.github.com/repos/\(UpdateChecker.repo)"
        guard let data = try? fetch("\(repo)/tags?per_page=30"),
              let tags = try? JSONDecoder().decode([RepositoryTag].self, from: data) else { return nil }
        let candidates = tags.map(\.name).filter { tag in
            tag.range(of: #"^v?[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$"#,
                      options: .regularExpression) != nil
                && listedTag.map { UpdateChecker.compareVersions(tag, $0) > 0 } != false
        }.sorted { UpdateChecker.compareVersions($0, $1) > 0 }

        for tag in candidates {
            if let data = try? fetch("\(repo)/releases/tags/\(tag)"),
               let release = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               release["draft"] as? Bool == false,
               release["tag_name"] as? String == tag,
               let confirmed = try? Self.parseRelease(release) {
                return confirmed
            }
        }
        return nil
    }

    // ------------------------------------------------------------ 校验 ----

    public static func sha256Hex(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 必须有 GitHub 给出的 digest 且对上。ad-hoc 签名的 codesign --verify 只能证明
    /// 包内部完整、不能证明来源，缺少 digest 时没有别的依据，因此拒绝而不是跳过。
    public static func verifyChecksum(_ file: URL, expected: String?) throws {
        guard let expected = expected?.trimmingCharacters(in: .whitespacesAndNewlines),
              !expected.isEmpty else { throw UpdateInstallError.missingChecksum }
        let actual = try sha256Hex(of: file)
        guard actual.caseInsensitiveCompare(expected) == .orderedSame else {
            throw UpdateInstallError.checksumMismatch(expected: expected, actual: actual)
        }
    }

    // ------------------------------------------------------------ 安装 ----

    /// hdiutil attach 的输出里挑出挂载点（最后一列是路径）。
    public static func mountPoint(fromAttachOutput output: String) -> String? {
        for line in output.split(separator: "\n").reversed() {
            guard let range = line.range(of: "\t/") ?? line.range(of: "  /") else { continue }
            let path = line[range.lowerBound...].trimmingCharacters(in: .whitespaces)
            if path.hasPrefix("/") { return path }
        }
        return nil
    }

    /// 下载 → 校验 → 挂载 → 校验签名与 bundle id → 就地替换 → 卸载。
    /// 返回被替换的 .app 路径。中途任何一步失败都不会动原来的 bundle。
    @discardableResult
    public func install(dmg: URL, into appPath: String, expectedSHA256: String?) throws
        -> String {
        guard appPath.hasSuffix(".app") else {
            throw UpdateInstallError.notAnAppBundle(appPath)
        }
        try Self.verifyChecksum(dmg, expected: expectedSHA256)

        let attach = try run(["/usr/bin/hdiutil", "attach", "-nobrowse", "-readonly",
                              "-mountrandom", "/tmp", dmg.path])
        guard let mount = Self.mountPoint(fromAttachOutput: attach) else {
            throw UpdateInstallError.appNotFoundInDMG
        }
        defer { _ = try? run(["/usr/bin/hdiutil", "detach", mount, "-quiet"]) }

        let newApp = mount + "/TokenTracker.app"
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: newApp, isDirectory: &isDir),
              isDir.boolValue else {
            throw UpdateInstallError.appNotFoundInDMG
        }
        // 签名完整（没被中途篡改）
        _ = try run(["/usr/bin/codesign", "--verify", "--strict", newApp])
        // 身份一致（不是别的 app 冒名）
        let gotID = try run(["/usr/libexec/PlistBuddy", "-c", "Print :CFBundleIdentifier",
                             newApp + "/Contents/Info.plist"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isAcceptedBundleID(gotID) else {
            throw UpdateInstallError.bundleIDMismatch(expected: Self.bundleIDRoot + ".*",
                                                      actual: gotID)
        }

        // 先拷到目标同卷的临时位置，成功后再换——中途失败原 bundle 原封不动
        let staging = appPath + ".incoming"
        _ = try? run(["/bin/rm", "-rf", staging])
        _ = try run(["/bin/cp", "-R", newApp, staging])
        // 见文件头说明：ad-hoc 签名 + 网络下载 = 过不了 Gatekeeper，
        // 上面三道校验都过了才走到这里
        _ = try? run(["/usr/bin/xattr", "-dr", "com.apple.quarantine", staging])

        let backup = appPath + ".old"
        _ = try? run(["/bin/rm", "-rf", backup])
        _ = try run(["/bin/mv", appPath, backup])
        do {
            _ = try run(["/bin/mv", staging, appPath])
        } catch {
            _ = try? run(["/bin/mv", backup, appPath])   // 回滚
            throw error
        }
        _ = try? run(["/bin/rm", "-rf", backup])
        return appPath
    }

    /// 等当前进程退出后把新版本拉起来（自身 bundle 已被换掉，只能靠外部进程）。
    public func scheduleRelaunch(appPath: String, pid: Int32 = ProcessInfo.processInfo.processIdentifier) {
        let script = "while /bin/kill -0 \(pid) 2>/dev/null; do /bin/sleep 0.2; done; "
            + "/usr/bin/open \(Resume.shlexQuote(appPath))"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        try? process.run()
    }

    // ------------------------------------------------------------ 默认实现 ----

    private static let defaultFetch: @Sendable (String) throws -> Data = { url in
        var request = URLRequest(url: URL(string: url)!, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("TokenTracker-update-check", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: Result<Data, Error>?
            func set(_ value: Result<Data, Error>) { lock.lock(); stored = value; lock.unlock() }
            var result: Result<Data, Error>? { lock.lock(); defer { lock.unlock() }; return stored }
        }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: request) { data, _, error in
            if let data { box.set(.success(data)) }
            else { box.set(.failure(error ?? URLError(.unknown))) }
            semaphore.signal()
        }
        task.resume()
        guard semaphore.wait(timeout: .now() + 20) == .success, let result = box.result else {
            task.cancel()
            throw URLError(.timedOut)
        }
        return try result.get()
    }

    private static let defaultDownload:
        @Sendable (String, @escaping @Sendable (Double) -> Void) throws -> URL = { url, progress in
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: Result<URL, Error>?
            var observation: NSKeyValueObservation?
            func set(_ value: Result<URL, Error>) { lock.lock(); stored = value; lock.unlock() }
            var result: Result<URL, Error>? { lock.lock(); defer { lock.unlock() }; return stored }
        }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        let task = URLSession.shared.downloadTask(with: URL(string: url)!) { temp, _, error in
            if let temp {
                // 回调返回后系统会删掉 temp，先挪到自己的位置
                let dest = FileManager.default.temporaryDirectory
                    .appendingPathComponent("tokentracker-update-\(UUID().uuidString).dmg")
                do {
                    try FileManager.default.moveItem(at: temp, to: dest)
                    box.set(.success(dest))
                } catch {
                    box.set(.failure(error))
                }
            } else {
                box.set(.failure(error ?? URLError(.unknown)))
            }
            semaphore.signal()
        }
        box.observation = task.progress.observe(\.fractionCompleted) { p, _ in
            progress(p.fractionCompleted)
        }
        task.resume()
        let finished = semaphore.wait(timeout: .now() + 300) == .success
        box.observation?.invalidate()
        guard finished, let result = box.result else {
            // 超时：取消下载，避免它在后台继续跑并留下临时文件。
            task.cancel()
            throw URLError(.timedOut)
        }
        return try result.get()
    }

    private static let defaultRun: @Sendable ([String]) throws -> String = { args in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: args[0])
        process.arguments = Array(args.dropFirst())
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateInstallError.commandFailed(
                (args[0] as NSString).lastPathComponent, process.terminationStatus)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
