import Foundation
import TokenTrackerCore

extension UsageStore.SessionRow {
    var sessionKey: String { "\(tool)|\(sessionID)" }

    var displayTitle: String {
        if let title, !title.isEmpty { return title }
        if !workspacePath.isEmpty { return (workspacePath as NSString).lastPathComponent }
        return project.isEmpty ? sessionID : project
    }
}

/// 只保留最近一页的展示数据。刷新时按工具和会话 ID 复用未变化的行，
/// 切换排序从原始顺序开始，保证相同排序值仍按查询顺序排列。
@MainActor
final class SessionListCache {
    private struct Format: Equatable {
        let day: String
        let language: String
        let timeZone: TimeZone
    }

    private struct Display: Equatable {
        let scope: UsageDisplayScope
        let cloud: [CloudUsageDay]
        let removedIDs: Set<String>
        let removed: Bool
        let order: [KeyPathComparator<SessionListRow>]
    }

    private var format: Format?
    private var source: [UsageStore.SessionRow] = []
    private var models: [SessionRowModel] = []
    private var cached: (display: Display, content: SessionListContent)?

    /// 退出账号时会话页可能不在前台，立即释放组合列表中的其他设备数据。
    func clearSummaries() {
        cached = nil
    }

    func content(_ rows: [UsageStore.SessionRow], cloud: [CloudUsageDay], scope: UsageDisplayScope,
                 removedIDs: Set<String>, removed: Bool, sortedBy order: [KeyPathComparator<SessionListRow>],
                 today: String = UIFormat.todayString) -> SessionListContent {
        let current = Format(day: today, language: L10n.language, timeZone: .current)
        let display = Display(scope: scope, cloud: removed ? [] : cloud, removedIDs: removedIDs,
                              removed: removed, order: order)
        if format != current || source != rows {
            let previous = format == current ? Dictionary(models.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }) : [:]
            models = rows.map { row in
                if let model = previous[row.sessionKey], model.row == row { return model }
                return SessionRowModel(row: row, today: today)
            }
            source = rows
            format = current
        } else if let cached, cached.display == display {
            return cached.content
        }
        let filtered = scope.summaries(display.cloud).matching(scope.search)
        let result = SessionListContent(models: models, cloud: filtered, removedIDs: removedIDs,
                                        removed: removed, order: order)
        cached = (display, result)
        return result
    }
}

/// Table 需要 Identifiable + Comparable 键路径；包一层模型并预计算展示文本，
/// 避免表格滚动复用行时重复拼接字符串或格式化日期。
final class SessionRowModel: Identifiable, Sendable {
    let row: UsageStore.SessionRow
    let id: String
    let toolName: String
    let title: String
    let folderShort: String
    let caption: String
    let sessionTooltip: String
    let models: [String]
    let modelShort: String
    let modelsText: String
    let timeText: String
    let dateText: String?
    let sortDay: String
    let fullTimeText: String
    let costLabel: String
    let speedLabel: String
    var ttftLabel: String { UIFormat.ttft(row.stats.averageTtftMs) }

    convenience init(row: UsageStore.SessionRow) {
        self.init(row: row, today: UIFormat.todayString)
    }

    init(row: UsageStore.SessionRow, today: String) {
        self.row = row
        id = row.sessionKey
        toolName = toolDisplayName(row.tool)
        title = row.displayTitle
        let folder = row.workspacePath.isEmpty ? row.project : row.workspacePath
        folderShort = folder.isEmpty ? "—" : (folder.hasPrefix("/") || !row.workspacePath.isEmpty
            ? (folder as NSString).lastPathComponent : folder)
        let path = row.workspacePath.isEmpty ? row.project : abbreviateHomePath(row.workspacePath)
        sessionTooltip = [title, path, row.sessionID].filter { !$0.isEmpty }.joined(separator: "\n")

        let filteredModels = row.models.filter { !$0.isEmpty }
        let resolvedModels = !filteredModels.isEmpty ? filteredModels : (row.model.isEmpty ? [] : [row.model])
        self.models = resolvedModels
        let displayModels = resolvedModels.map { UIFormat.modelDisplayName($0) }
        if let primary = displayModels.first {
            self.modelShort = displayModels.count > 1 ? "\(primary) +\(displayModels.count - 1)" : primary
        } else {
            self.modelShort = "—"
        }
        self.modelsText = displayModels.isEmpty ? "—" : displayModels.joined(separator: " · ")

        if let parts = row.lastSeen?.split(separator: " "), parts.count == 2 {
            timeText = String(parts[1].prefix(5))
            sortDay = String(parts[0])
            dateText = parts[0] == today ? nil : sortDay
        } else {
            if let s = row.lastSeen, s.count >= 10 {
                sortDay = String(s.prefix(10))
            } else if let ts = row.ts, ts > 0 {
                sortDay = String(UIFormat.sessionDateTime(ms: ts).prefix(10))
            } else {
                sortDay = ""
            }
            timeText = "—"
            dateText = nil
        }

        self.fullTimeText = UIFormat.sessionTimeRange(
            firstMs: row.firstTs, lastMs: row.ts, fallbackLastSeen: row.lastSeen
        )
        self.costLabel = UIFormat.sessionCost(row.stats)
        self.speedLabel = UIFormat.tokenSpeed(row.stats.outputTokensPerSecond)
        caption = [toolName, folderShort == title ? "" : folderShort, modelShort, String(row.sessionID.prefix(8))]
            .filter { !$0.isEmpty && $0 != "—" }.joined(separator: "  ·  ")
    }

    var tool: String { row.tool }
    var sessionID: String { row.sessionID }
    var project: String { row.project }
    var workspacePath: String { row.workspacePath }
    var workspaceExists: Bool { row.workspaceExists }
    var filePath: String { row.filePath }
    var fileExists: Bool { row.fileExists }
    var stats: UsageStore.ToolStats { row.stats }
    var sessionSubtitle: String {
        let parts = [folderShort, sessionID].filter { !$0.isEmpty && $0 != "—" }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }
    var hasTime: Bool { row.lastSeen != nil || (row.ts ?? 0) > 0 }
    var firstTs: Int64? { row.firstTs }
    var sortTs: Int64 { row.ts ?? 0 }
    var activityExact: Int64 { row.activityExact }
    var activityDerived: Int64 { row.activityDerived }
    var skills: Int64 { row.skills }
    var tokens: Int64 { row.stats.tokens }
    var cost: Double { row.stats.cost }
    var sortCost: Double { isUnpriced ? -1 : cost }
    var sortSpeed: Double { row.stats.outputTokensPerSecond ?? -1 }
    var sortTtft: Double { row.stats.averageTtftMs ?? -1 }
    var isUnpriced: Bool { row.stats.events > 0 && row.stats.unpriced == row.stats.events }
}
