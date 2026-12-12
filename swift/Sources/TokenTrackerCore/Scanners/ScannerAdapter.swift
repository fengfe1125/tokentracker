//
//  ScannerAdapter.swift
//  TokenTrackerCore
//
//  扫描器协议与注册表（对齐 tokentracker/scanners/__init__.py）。
//

import Foundation

public struct ScanOutcome: Equatable, Sendable {
    public var added: Int = 0
    public var updated: Int = 0
    public var files: Int = 0
    public var counterResets: Int = 0
    public var activityAdded: Int = 0
    public var activityUpdated: Int = 0
    public var warning: String?
    public var skipped: String?
    public var error: String?
}

public protocol ScannerAdapter {
    var name: String { get }
    var detail: String { get }
    func detect() -> Bool
    /// 抛错由 ScanRunner 捕获并回滚该工具的事务。
    func scan(_ store: UsageStore, _ prices: PriceTable, full: Bool) throws -> ScanOutcome
}

/// 各工具数据源根目录（默认取环境变量 / 本机路径；差分测试注入语料目录）。
public struct ScanRoots: Sendable {
    public var claude: String
    public var codexLogsDB: String
    public var codexSessions: String {
        didSet {
            if !codexArchivedSessionsCustom {
                let parent = (codexSessions as NSString).deletingLastPathComponent
                codexArchivedSessionsStorage = (parent as NSString).appendingPathComponent("archived_sessions")
            }
        }
    }
    private var codexArchivedSessionsStorage: String
    private var codexArchivedSessionsCustom: Bool
    public var codexArchivedSessions: String {
        get { codexArchivedSessionsStorage }
        set {
            codexArchivedSessionsCustom = true
            codexArchivedSessionsStorage = newValue
        }
    }
    public var opencodeDB: String
    public var dshSessions: String
    public var hermesHome: String
    public var kimiCodeHome: String
    public var kimiCLI: String
    public var piRoots: [String]
    private var antigravityRootsStorage: [String]
    private var antigravityRootsCustom: Bool
    public var antigravityRoots: [String] {
        get { antigravityRootsStorage }
        set {
            antigravityRootsCustom = true
            antigravityRootsStorage = newValue
        }
    }
    public var antigravityWorkspaceMap: String
    private let homeDir: String
    private let t3UserDataDir: String

    private static func nonEmptyEnv(_ env: [String: String], _ key: String) -> String? {
        guard let value = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func normalizedDir(_ path: String) -> String {
        let expanded = expandPath(path)
        return expanded.count > 1 && expanded.hasSuffix("/") ? String(expanded.dropLast()) : expanded
    }

    public init(environment: [String: String] = ProcessInfo.processInfo.environment,
                home: String = NSHomeDirectory()) {
        let normalizedHome = Self.normalizedDir(home)
        homeDir = normalizedHome
        t3UserDataDir = Self.nonEmptyEnv(environment, "T3CODE_USERDATA_DIR")
            .map(Self.normalizedDir) ?? "\(normalizedHome)/.t3/userdata"

        claude = Self.nonEmptyEnv(environment, "CLAUDE_PROJECTS_DIR") ?? "\(normalizedHome)/.claude/projects"
        let codexHome = Self.nonEmptyEnv(environment, "CODEX_HOME")
            .map(Self.normalizedDir) ?? "\(normalizedHome)/.codex"
        codexLogsDB = Self.nonEmptyEnv(environment, "CODEX_LOGS_DB") ?? "\(codexHome)/logs_2.sqlite"
        codexSessions = Self.nonEmptyEnv(environment, "CODEX_SESSIONS_DIR") ?? "\(codexHome)/sessions"
        if let customArchived = Self.nonEmptyEnv(environment, "CODEX_ARCHIVED_SESSIONS_DIR") {
            codexArchivedSessionsStorage = customArchived
            codexArchivedSessionsCustom = true
        } else {
            codexArchivedSessionsStorage = "\(codexHome)/archived_sessions"
            codexArchivedSessionsCustom = false
        }
        opencodeDB = Self.nonEmptyEnv(environment, "OPENCODE_DB") ?? "\(normalizedHome)/.local/share/opencode/opencode.db"
        dshSessions = Self.nonEmptyEnv(environment, "DSH_SESSIONS_DIR") ?? "\(normalizedHome)/.dsh/sessions"
        hermesHome = Self.nonEmptyEnv(environment, "HERMES_HOME") ?? "\(normalizedHome)/.hermes"
        kimiCodeHome = Self.nonEmptyEnv(environment, "KIMI_CODE_HOME") ?? "\(normalizedHome)/.kimi-code/server/events"
        kimiCLI = "\(normalizedHome)/.kimi/sessions"
        piRoots = [Self.nonEmptyEnv(environment, "PI_HOME") ?? "\(normalizedHome)/.pi/agent/sessions", "\(normalizedHome)/.omp"]
        if let custom = Self.nonEmptyEnv(environment, "ANTIGRAVITY_BRAIN_DIR") {
            antigravityRootsStorage = [custom]
            antigravityRootsCustom = true
        } else if let customHome = Self.nonEmptyEnv(environment, "ANTIGRAVITY_HOME") {
            antigravityRootsStorage = ["\(Self.normalizedDir(customHome))/brain"]
            antigravityRootsCustom = true
        } else {
            antigravityRootsStorage = Self.geminiAntigravityRoots(home: normalizedHome)
                + Self.t3CodeAntigravityRoots(userData: t3UserDataDir)
            antigravityRootsCustom = false
        }
        antigravityWorkspaceMap = Self.nonEmptyEnv(environment, "TOKENTRACKER_ANTIGRAVITY_WORKSPACES")
            ?? AntigravityWorkspaceMap.defaultPath
    }

    /// 返回当前生效的 Antigravity brain 根目录列表。
    /// 若调用方显式指定或改写了 `antigravityRoots`，则原样返回以保持隔离；
    /// 否则动态合并 `~/.gemini/antigravity*/brain` 与 T3 Code ACP 目录。
    public func resolvedAntigravityRoots() -> [String] {
        if antigravityRootsCustom {
            return antigravityRootsStorage
        }
        return Self.deduplicatedPaths(
            antigravityRootsStorage
                + Self.geminiAntigravityRoots(home: homeDir)
                + Self.t3CodeAntigravityRoots(userData: t3UserDataDir)
        )
    }

    /// 发现 `~/.gemini/antigravity*/brain`，始终保留默认三个标准路径顺序并附加磁盘上存在的其他实例。
    static func geminiAntigravityRoots(home: String) -> [String] {
        let normalizedHome = normalizedDir(home)
        var roots = [
            "\(normalizedHome)/.gemini/antigravity/brain",
            "\(normalizedHome)/.gemini/antigravity-cli/brain",
            "\(normalizedHome)/.gemini/antigravity-ide/brain",
        ]
        let geminiDir = "\(normalizedHome)/.gemini"
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: geminiDir) {
            for entry in entries.sorted() {
                guard !entry.hasPrefix("."), entry.hasPrefix("antigravity") else { continue }
                let brain = (geminiDir as NSString).appendingPathComponent("\(entry)/brain")
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: brain, isDirectory: &isDir),
                   isDir.boolValue, !roots.contains(brain) {
                    roots.append(brain)
                }
            }
        }
        return roots
    }

    private static func deduplicatedPaths(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for path in paths {
            if seen.insert(path).inserted {
                out.append(path)
            }
        }
        return out
    }

    /// T3 Code 以 ACP 模式启动 Antigravity 时为每个安装实例使用独立数据目录：
    /// `<userdata>/providers/antigravity/<实例哈希>/antigravity-acp/brain`，
    /// 布局与 `~/.gemini/antigravity*/brain` 相同（含同级 `conversation_summaries.db`）。
    static func t3CodeAntigravityRoots(userData: String) -> [String] {
        let base = (expandPath(userData) as NSString).appendingPathComponent("providers/antigravity")
        guard let instances = try? FileManager.default.contentsOfDirectory(atPath: base) else { return [] }
        return instances.sorted().compactMap { instance in
            guard !instance.hasPrefix(".") else { return nil }
            let brain = (base as NSString).appendingPathComponent("\(instance)/antigravity-acp/brain")
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: brain, isDirectory: &isDir) && isDir.boolValue
                ? brain : nil
        }
    }
}

public struct DetectInfo: Equatable, Sendable {
    public var installed: Bool
    public var detail: String
    public init(installed: Bool, detail: String) {
        self.installed = installed
        self.detail = detail
    }
}

public enum ScannerRegistry {
    public static let all = ["claude", "codex", "opencode", "dsh", "hermes", "kimi", "pi", "antigravity"]

    public static func make(_ name: String, roots: ScanRoots) -> ScannerAdapter? {
        switch name {
        case "claude": return ClaudeScanner(root: roots.claude)
        case "codex":
            return CodexScanner(logsDB: roots.codexLogsDB,
                                sessionsDir: roots.codexSessions,
                                archivedSessionsDir: roots.codexArchivedSessions)
        case "opencode": return OpencodeScanner(dbPath: roots.opencodeDB)
        case "dsh": return DshScanner(root: roots.dshSessions)
        case "hermes": return HermesScanner(home: roots.hermesHome)
        case "kimi": return KimiScanner(journalDir: roots.kimiCodeHome, cliDir: roots.kimiCLI)
        case "pi": return PiScanner(roots: roots.piRoots)
        case "antigravity":
            return AntigravityScanner(roots: roots.resolvedAntigravityRoots(),
                                      workspaceMapPath: roots.antigravityWorkspaceMap)
        default: return nil
        }
    }
}

/// run_all：单工具出错不影响其他工具；事务语义对齐 Python
/// （BEGIN IMMEDIATE → scan → error? rollback : commit）。
public struct ScanRunner {
    public let store: UsageStore
    public let prices: PriceTable
    public let roots: ScanRoots

    public init(store: UsageStore, prices: PriceTable, roots: ScanRoots) {
        self.store = store
        self.prices = prices
        self.roots = roots
    }

    public func detectAll() -> [String: DetectInfo] {
        var out: [String: DetectInfo] = [:]
        for name in ScannerRegistry.all {
            if let adapter = ScannerRegistry.make(name, roots: roots) {
                out[name] = DetectInfo(installed: adapter.detect(), detail: adapter.detail)
            } else {
                out[name] = DetectInfo(installed: false, detail: "未知工具")
            }
        }
        return out
    }

    @discardableResult
    public func runAll(tools: [String]? = nil, full: Bool = false) -> [String: ScanOutcome] {
        var results: [String: ScanOutcome] = [:]
        // 旧版本存下的噪声标题只修一次；失败不影响扫描
        if (try? store.repairSessionTitles()) != nil { try? store.conn.commit() }
        for name in tools ?? ScannerRegistry.all {
            guard let adapter = ScannerRegistry.make(name, roots: roots) else { continue }
            ScanDiagnostics.begin()
            let started = store.nowMs()
            if !adapter.detect() {
                results[name] = ScanOutcome(skipped: "未检测到数据源")
                try? store.recordHealth(tool: name, outcome: results[name]!, started: started, finished: store.nowMs())
                continue
            }
            do {
                if !store.conn.inTransaction { try store.conn.beginImmediate() }
                var effectiveFull = full
                let cursor = try store.getScanCursor(tool: name)
                if activityNeedsBackfill(cursor) {
                    // Activity metadata is rebuildable. Keep token history and
                    // session metadata, but reparse this Agent from source.
                    _ = try store.clearActivityEvents(agent: name)
                    effectiveFull = true
                }
                let outcome = try adapter.scan(store, prices, full: effectiveFull)
                if outcome.error != nil {
                    try store.conn.rollback()
                } else {
                    try store.conn.commit()
                }
                results[name] = outcome
            } catch {
                try? store.conn.rollback()
                results[name] = ScanOutcome(error: String(describing: error))
            }
            if let outcome = results[name] {
                try? store.recordHealth(tool: name, outcome: outcome, started: started, finished: store.nowMs())
            }
        }
        try? store.conn.commit()
        return results
    }
}
