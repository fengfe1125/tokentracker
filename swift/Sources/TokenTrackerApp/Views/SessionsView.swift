//
//  SessionsView.swift
//  TokenTrackerApp
//
//  会话记录：工具栏搜索 + 可排序表。
//  单击选中；双击、回车、⌘I 或右键「查看详情」在主窗口里下钻到会话详情。
//

import AppKit
import SwiftUI
import TokenTrackerCore

struct SessionsView: View {
    @ObservedObject private var language = LanguageManager.shared
    @ObservedObject var state: AppState

    @State private var sortOrder = [KeyPathComparator(\SessionRowModel.sortTs, order: .reverse)]
    /// nil = 本视图还没发过查询（首次 .task 只记账不重查，避免和 RootView 的刷新撞车）
    @State private var lastQueriedSearch: String?
    @State private var cachedSortedRows: [SessionRowModel]

    init(state: AppState) {
        self.state = state
        let initialOrder = [KeyPathComparator(\SessionRowModel.sortTs, order: .reverse)]
        _sortOrder = State(initialValue: initialOrder)
        _cachedSortedRows = State(initialValue: Self.buildSortedRows(state.sessionRows, order: initialOrder))
    }

    private static func buildSortedRows(_ raw: [UsageStore.SessionRow],
                                        order: [KeyPathComparator<SessionRowModel>]) -> [SessionRowModel] {
        let today = UIFormat.todayString
        return raw.map { SessionRowModel(row: $0, today: today) }.sorted(using: order)
    }

    private func rebuildSortedRows() {
        cachedSortedRows = Self.buildSortedRows(state.sessionRows, order: sortOrder)
    }

    @AppStorage("tt.sessions.removed") private var removedData = Data()
    @State private var removed = false
    @State private var pendingRemoval: SessionRowModel?
    @State private var errorMessage: String?
    @State private var handoff: AgentHandoff?
    private var removedIDs: Set<String> {
        (try? JSONDecoder().decode(Set<String>.self, from: removedData)) ?? []
    }

    private var yi: Bool { state.prefs.unitYi }

    private var title: String {
        state.agentFilter.map { L10n.text("\(toolDisplayName($0)) 的会话") } ?? L10n.text("会话记录")
    }

    private var subtitle: String {
        let n = sortedRows.count
        if state.sessionRows.count >= AppState.sessionLimit { return L10n.text("仅显示最近 300 个查询结果中的会话") }
        return state.sessionSearch.isEmpty ? L10n.text("共 \(n) 个会话") : L10n.text("匹配 \(n) 个会话")
    }

    var body: some View {
        VStack(spacing: 0) {
            tableView
            if let selected = selectedRow {
                Divider()
                selectedSessionCard(selected)
                    .padding(.horizontal, Metrics.pagePadding)
                    .padding(.vertical, 10)
            } else if !sortedRows.isEmpty && !removed {
                Divider()
                SessionSummaryDock(rows: sortedRows, yi: yi) { id in
                    state.selectedSessionID = id
                }
                .padding(.horizontal, Metrics.pagePadding)
                .padding(.vertical, 10)
            }
        }
        .pageChrome(title: title, subtitle: subtitle) {
            Menu {
                Button(L10n.text("时间")) { sortOrder = [KeyPathComparator(\.sortTs, order: .reverse)] }
                Button(L10n.text("成本")) { sortOrder = [KeyPathComparator(\.sortCost, order: .reverse)] }
                Button(L10n.text("活动")) { sortOrder = [KeyPathComparator(\.activityExact, order: .reverse)] }
                Button(L10n.text("首帧")) { sortOrder = [KeyPathComparator(\.sortTtft, order: .reverse)] }
                Button(L10n.text("工具")) { sortOrder = [KeyPathComparator(\.toolName)] }
                Divider()
                Button(L10n.text("反转排序")) {
                    guard var first = sortOrder.first else { return }
                    first.order = first.order == .forward ? .reverse : .forward
                    sortOrder = [first]
                }
            } label: { Image(systemName: "arrow.up.arrow.down") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(L10n.text("排序"))
            Button { removed.toggle(); state.selectedSessionID = nil } label: {
                Label(removed ? L10n.text("返回会话") : L10n.text("已移除"),
                      systemImage: removed ? "arrow.left" : "trash")
            }.buttonStyle(.borderless)
            PageSearchField(text: $state.sessionSearch,
                            prompt: L10n.text("搜索标题 / 项目 / 会话 / 模型"))
                .frame(width: 220)
        }
        .sheet(item: $handoff) { item in
            AgentHandoffSheet(item: item, terminal: state.prefs.terminalApp)
        }
        .alert(L10n.text("从会话列表移除？"), isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
        ), presenting: pendingRemoval) { row in
            Button(L10n.text("移除"), role: .destructive) { setRemoved(row, true) }
            Button(L10n.text("取消"), role: .cancel) {}
        } message: { row in
            Text(row.title + "\n" + L10n.text("保留原始日志和用量统计，可在「已移除」中恢复。"))
        }
        .alert(errorMessage ?? "", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) { Button(L10n.text("确定")) {} }
        .onChange(of: state.sessionRows) { _, _ in rebuildSortedRows() }
        .onChange(of: sortOrder) { _, _ in rebuildSortedRows() }
        .onChange(of: language.locale) { _, _ in rebuildSortedRows() }
        // 搜索防抖：refreshData 连带跑统计、detectAll 和配额（含官方 HTTP），
        // 每敲一个字符跑一次太重
        .task(id: state.sessionSearch) {
            guard let last = lastQueriedSearch else {
                lastQueriedSearch = state.sessionSearch
                return
            }
            guard last != state.sessionSearch else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            lastQueriedSearch = state.sessionSearch
            state.refreshSessions()
        }
        // ⌘I 打开详情面板（对齐「显示简介」的习惯用法）
        .background {
            Button("") { state.showSessionDetail() }
                .keyboardShortcut("i", modifiers: .command)
                .opacity(0)
                .allowsHitTesting(false)
        }
    }

    // ------------------------------------------------------------ 表 ----

    private var sortedRows: [SessionRowModel] {
        let ids = removedIDs
        return cachedSortedRows.filter { ids.contains($0.id) == removed }
    }

    private var selectedRow: SessionRowModel? {
        guard let id = state.selectedSessionID else { return nil }
        return sortedRows.first { $0.id == id }
    }

    private func selectedSessionCard(_ row: SessionRowModel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(toolColor(row.tool))
                    .frame(width: 8, height: 8)
                Text(row.toolName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("·")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Text(row.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                Button {
                    state.selectedSessionID = row.id
                    state.showSessionDetail()
                } label: {
                    HStack(spacing: 3) {
                        Text(L10n.text("查看详情"))
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button {
                    state.selectedSessionID = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(L10n.text("关闭预览"))
            }
            SessionMetadataRows(
                tool: row.tool,
                timeText: row.fullTimeText,
                folderPath: row.workspacePath,
                folderExists: row.workspaceExists,
                fallbackProject: row.project,
                sessionID: row.sessionID,
                models: row.models,
                stats: row.stats,
                filePath: row.filePath,
                fileExists: row.fileExists,
                yi: yi,
                showTool: false,
                compact: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 12)
    }

    private func sessionLabel(_ row: SessionRowModel) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "bubble.left.fill")
                .font(.system(size: 14))
                .foregroundStyle(toolColor(row.tool))
                .frame(width: 32, height: 32)
                .background(toolColor(row.tool).opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 5) {
                Button(row.title) {
                    state.selectedSessionID = row.id
                    state.showSessionDetail()
                }
                .buttonStyle(.plain).font(.body.weight(.semibold))
                Text([row.toolName, row.folderShort == row.title ? "" : row.folderShort,
                      row.modelShort, String(row.sessionID.prefix(8))]
                    .filter { !$0.isEmpty && $0 != "—" }.joined(separator: "  ·  "))
                    .foregroundStyle(.secondary).font(.caption)
            }
            .lineLimit(1)
        }
        .help(row.sessionTooltip + "\n" + row.modelsText)
    }

    private func rowActions(_ row: SessionRowModel) -> some View {
        HStack(spacing: 8) {
            if removed {
                Button(L10n.text("恢复到列表")) { setRemoved(row, false) }
                    .buttonStyle(.bordered)
            } else {
                Button(L10n.text("继续")) { launch(row, copyOnly: false) }
                    .buttonStyle(.bordered).tint(.brand)
                    .disabled(!canResume(row))
                    .help(L10n.text("在首选终端继续原会话"))
                Menu {
                    Button(L10n.text("复制恢复命令")) { launch(row, copyOnly: true) }
                        .disabled(!canResume(row))
                    Button(L10n.text("在终端打开目录")) { openDirectory(row) }
                        .disabled(!row.workspaceExists)
                    Divider()
                    Button(L10n.text("在 Finder 中显示记录文件")) {
                        SessionFileActions.revealFile(row.filePath)
                    }.disabled(!row.fileExists)
                } label: { Image(systemName: "terminal") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help(L10n.text("终端与文件"))
                Menu {
                    ForEach(Resume.resumePrefix.keys.sorted().filter { $0 != row.tool }, id: \.self) { target in
                        Button(toolDisplayName(target)) { handoff = AgentHandoff(row: row, target: target) }
                    }
                } label: {
                    Text(L10n.text("换 Agent"))
                }.fixedSize().help(L10n.text("换 Agent 继续"))
                Button { pendingRemoval = row } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .help(L10n.text("从会话列表移除"))
            }
        }
        .controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func canResume(_ row: SessionRowModel) -> Bool {
        Resume.resumePrefix[row.tool] != nil && !row.sessionID.isEmpty &&
            (row.tool != "codex" || row.fileExists && [".jsonl", ".jsonl.zst", ".jsonl.zstd"].contains(where: row.filePath.hasSuffix))
    }

    private func setRemoved(_ row: SessionRowModel, _ value: Bool) {
        var ids = removedIDs
        if value { ids.insert(row.id) } else { ids.remove(row.id) }
        removedData = (try? JSONEncoder().encode(ids)) ?? removedData
        state.selectedSessionID = nil
    }

    private func openDirectory(_ row: SessionRowModel) {
        let pref = state.prefs.terminalApp
        Task {
            let ok = await Task.detached {
                Resume().openTerminal("cd " + Resume.shlexQuote(row.workspacePath), pref: pref)
            }.value
            if !ok { errorMessage = L10n.text("终端打开失败") }
        }
    }

    private func launch(_ row: SessionRowModel, copyOnly: Bool) {
        let pref = state.prefs.terminalApp
        Task {
            let info = await Task.detached {
                Resume().info(row.tool, row.sessionID, row.workspaceExists ? row.workspacePath : row.project)
            }.value
            guard info.ok else { errorMessage = L10n.label(info.reason); return }
            if copyOnly { SessionFileActions.copy(info.command); return }
            let ok = await Task.detached { Resume().openTerminal(info.command, pref: pref) }.value
            if !ok { errorMessage = L10n.text("终端打开失败") }
        }
    }

    private var tableView: some View {
        Table(sortedRows, selection: $state.selectedSessionID, sortOrder: $sortOrder) {
            TableColumn(L10n.text("会话"), value: \SessionRowModel.title) { row in
                sessionLabel(row)
            }.width(min: 155, ideal: 175)
            TableColumn(L10n.text("时间"), value: \.sortTs) { row in
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.timeText).monospacedDigit()
                    Text(row.dateText.map { String($0.suffix(5)) } ?? (row.hasTime ? L10n.text("今天") : "—"))
                        .font(.caption).foregroundStyle(.secondary)
                }.help(row.fullTimeText)
            }.width(58)
            TableColumn("Tokens", value: \.tokens) { row in
                VStack(alignment: .trailing, spacing: 4) {
                    Text(UIFormat.tokens(row.tokens, yi: yi)).fontWeight(.medium)
                    Text(row.costLabel).font(.callout)
                        .foregroundStyle(row.isUnpriced ? Color.secondary : Color.green)
                }.monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                    .help(UIFormat.sessionTokenBreakdown(row.stats, yi: yi) + "\n" + row.costLabel)
            }.width(min: 76, ideal: 78, max: 100)
            TableColumn(L10n.text("速度"), value: \.sortSpeed) { row in
                VStack(alignment: .trailing, spacing: 4) {
                    SpeedTrace(samples: row.row.speedSamples).frame(width: 76, height: 18)
                    Text(row.speedLabel).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .help(L10n.text("最近 32 次计时输出 · 下方为区间平均速度") + "\n" +
                      UIFormat.speedTooltip(timedEvents: row.stats.timedEvents, totalEvents: row.stats.events))
            }.width(84)
            TableColumn(L10n.text("操作")) { row in rowActions(row) }.width(198)
        }
        .environment(\.defaultMinListRowHeight, 62)
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .scrollContentBackground(.hidden)
        .card(padding: 4)
        .padding(.horizontal, Metrics.pagePadding)
        .contextMenu(forSelectionType: String.self) { selection in
            if let id = selection.first, let row = cachedSortedRows.first(where: { $0.id == id }) {
                Button(L10n.text("查看详情")) {
                    state.selectedSessionID = id
                    state.showSessionDetail(tab: "overview")
                }
                Button(L10n.text("查看对话")) {
                    state.selectedSessionID = id
                    state.showSessionDetail(tab: "conversation")
                }
                .disabled(!row.fileExists)
                Text(L10n.text("首帧") + " " + row.ttftLabel + " · " + L10n.text("\(row.activityExact) 次") + " " + activitySubtitle(row))
                Divider()
                Button(L10n.text("在 Finder 中显示记录文件")) {
                    SessionFileActions.revealFile(row.filePath)
                }
                .disabled(!row.fileExists)
                Button(L10n.text("在 Finder 中打开文件夹")) {
                    SessionFileActions.openFolder(row.workspacePath)
                }
                .disabled(!row.workspaceExists)
                Divider()
                Button(L10n.text("复制会话 ID")) {
                    SessionFileActions.copy(row.sessionID)
                }
                if !row.filePath.isEmpty {
                    Button(L10n.text("复制文件路径")) {
                        SessionFileActions.copy(row.filePath)
                    }
                }
            }
        } primaryAction: { selection in    // primaryAction = 双击
            if let id = selection.first {
                state.selectedSessionID = id
                state.showSessionDetail()
            }
        }
        .overlay {
            if sortedRows.isEmpty {
                ContentUnavailableView(
                    state.sessionSearch.isEmpty ? L10n.text("暂无会话") : L10n.text("没有匹配的会话"),
                    systemImage: state.sessionSearch.isEmpty
                        ? "list.bullet.rectangle" : "magnifyingglass",
                    description: Text(state.sessionSearch.isEmpty
                                      ? L10n.text("换个时间范围，或到概览点「扫描」") : L10n.text("试试清空搜索词")))
            }
        }
    }

}

/// Table 需要 Identifiable + Comparable 键路径；包一层模型并预计算展示文本，
/// 避免表格滚动复用行时重复拼接字符串或格式化日期。
struct SessionRowModel: Identifiable {
    let row: UsageStore.SessionRow
    let id: String
    let toolName: String
    let title: String
    let folderShort: String
    let displayFolder: String
    let sessionSubtitle: String
    let sessionTooltip: String
    let models: [String]
    let modelShort: String
    let modelsText: String
    let timeText: String
    let dateText: String?
    let fullTimeText: String
    let costLabel: String
    let speedLabel: String
    let ttftLabel: String

    init(row: UsageStore.SessionRow) {
        self.init(row: row, today: UIFormat.todayString)
    }

    init(row: UsageStore.SessionRow, today: String) {
        self.row = row
        self.id = "\(row.tool)|\(row.sessionID)"
        self.toolName = toolDisplayName(row.tool)

        let resolvedTitle: String
        if let t = row.title, !t.isEmpty {
            resolvedTitle = t
        } else if !row.workspacePath.isEmpty {
            resolvedTitle = (row.workspacePath as NSString).lastPathComponent
        } else {
            resolvedTitle = row.project.isEmpty ? row.sessionID : row.project
        }
        self.title = resolvedTitle

        let resolvedFolderShort: String
        if !row.workspacePath.isEmpty {
            resolvedFolderShort = (row.workspacePath as NSString).lastPathComponent
        } else if row.project.isEmpty {
            resolvedFolderShort = "—"
        } else if row.project.hasPrefix("/") {
            resolvedFolderShort = (row.project as NSString).lastPathComponent
        } else {
            resolvedFolderShort = row.project
        }
        self.folderShort = resolvedFolderShort

        let resolvedDisplayFolder = !row.workspacePath.isEmpty
            ? abbreviateHomePath(row.workspacePath) : row.project
        self.displayFolder = resolvedDisplayFolder

        var subParts: [String] = []
        if resolvedFolderShort != "—" { subParts.append(resolvedFolderShort) }
        if !row.sessionID.isEmpty { subParts.append(row.sessionID) }
        self.sessionSubtitle = subParts.isEmpty ? "—" : subParts.joined(separator: " · ")

        var tipLines = [resolvedTitle]
        if !resolvedDisplayFolder.isEmpty { tipLines.append(resolvedDisplayFolder) }
        if !row.sessionID.isEmpty { tipLines.append(row.sessionID) }
        self.sessionTooltip = tipLines.joined(separator: "\n")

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

        if let s = row.lastSeen {
            let parts = s.split(separator: " ")
            if parts.count == 2 {
                let d = String(parts[0])
                self.timeText = String(parts[1].prefix(5))
                self.dateText = d == today ? nil : d
            } else {
                self.timeText = "—"
                self.dateText = nil
            }
        } else {
            self.timeText = "—"
            self.dateText = nil
        }

        self.fullTimeText = UIFormat.sessionTimeRange(
            firstMs: row.firstTs, lastMs: row.ts, fallbackLastSeen: row.lastSeen
        )
        self.costLabel = UIFormat.sessionCost(row.stats)
        self.speedLabel = UIFormat.tokenSpeed(row.stats.outputTokensPerSecond)
        self.ttftLabel = UIFormat.ttft(row.stats.averageTtftMs)
    }

    var tool: String { row.tool }
    var sessionID: String { row.sessionID }
    var project: String { row.project }
    var workspacePath: String { row.workspacePath }
    var workspaceExists: Bool { row.workspaceExists }
    var filePath: String { row.filePath }
    var fileExists: Bool { row.fileExists }
    var stats: UsageStore.ToolStats { row.stats }
    var projectShort: String { folderShort }
    var model: String { row.model }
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

private func activitySubtitle(_ row: SessionRowModel) -> String {
    var parts: [String] = []
    if row.activityDerived > 0 { parts.append(L10n.text("推断 \(row.activityDerived)")) }
    if row.skills > 0 { parts.append("Skill \(row.skills)") }
    return parts.joined(separator: " · ")
}

private struct SpeedTrace: View {
    let samples: [Double]

    var body: some View {
        Canvas { context, size in
            guard let peak = samples.max(), peak > 0 else { return }
            let points = samples.enumerated().map { index, value in
                CGPoint(x: 2 + (size.width - 4) * Double(index) / Double(max(samples.count - 1, 1)),
                        y: size.height - 2 - (size.height - 4) * value / peak)
            }
            var trace = Path()
            trace.addLines(points)
            context.stroke(trace, with: .color(.brand), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
            if let end = points.last {
                context.fill(Path(ellipseIn: CGRect(x: end.x - 2, y: end.y - 2, width: 4, height: 4)),
                             with: .color(.brand))
            }
        }
    }
}
