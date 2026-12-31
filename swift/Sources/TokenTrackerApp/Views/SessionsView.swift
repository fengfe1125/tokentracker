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
    @Bindable var state: AppState

    private var removed: Bool { state.showingRemovedSessions }
    @State private var selectedSummaryID: String?
    @State private var pendingRemoval: SessionRowModel?
    @State private var errorMessage: String?
    @State private var handoff: AgentHandoff?
    private var yi: Bool { state.prefs.unitYi }

    private var title: String {
        state.sessionScope.tool.map { L10n.text("\(toolDisplayName($0)) 的会话") } ?? L10n.text("会话记录")
    }

    private func subtitle(_ content: SessionListContent) -> String {
        let n = content.local.count
        if content.cloudCount > 0 {
            if state.sessionRows.count >= AppState.sessionLimit {
                return L10n.text("最近 \(n) 个本机会话 · \(content.cloudCount) 条云端摘要")
            }
            return L10n.text("\(n) 个本机会话 · \(content.cloudCount) 条云端摘要")
        }
        if state.sessionRows.count >= AppState.sessionLimit { return L10n.text("仅显示最近 300 个查询结果中的会话") }
        return state.sessionScope.search.isEmpty ? L10n.text("共 \(n) 个会话") : L10n.text("匹配 \(n) 个会话")
    }

    private func compactSubtitle(_ content: SessionListContent) -> String? {
        if content.cloudCount > 0 {
            return L10n.text("本机 \(content.local.count) · 云端 \(content.cloudCount)")
        }
        return state.sessionRows.count >= AppState.sessionLimit ? L10n.text("最近 300 条") : nil
    }

    var body: some View {
        let content = state.sessionListContent
        let rows = content.local
        let summary = content.summarySelection(selectedSummaryID)
        VStack(spacing: 0) {
            tableView(content)
            if let id = state.selectedSessionID, let selected = rows.first(where: { $0.id == id }) {
                Divider()
                selectedSessionCard(selected)
                    .padding(.horizontal, Metrics.pagePadding)
                    .padding(.vertical, 10)
            } else if summary != nil {
                Divider()
                Label(cloudSummaryHelp, systemImage: "icloud")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Metrics.pagePadding)
                    .padding(.vertical, 10)
            } else if !rows.isEmpty && !removed {
                Divider()
                SessionSummaryDock(rows: rows, yi: yi, includesCloudSummaries: content.cloudCount > 0) { id in
                    state.selectedSessionID = id
                }
                .padding(.horizontal, Metrics.pagePadding)
                .padding(.vertical, 10)
            }
        }
        .pageChrome(title: title, subtitle: subtitle(content), compactSubtitle: compactSubtitle(content)) {
            Menu {
                Button(L10n.text("时间")) { state.sessionSortOrder = [KeyPathComparator(\.sortTime, order: .reverse)] }
                Button(L10n.text("成本")) { state.sessionSortOrder = [KeyPathComparator(\.sortCost, order: .reverse)] }
                Button(L10n.text("活动")) { state.sessionSortOrder = [KeyPathComparator(\.activityExact, order: .reverse)] }
                Button(L10n.text("首帧")) { state.sessionSortOrder = [KeyPathComparator(\.sortTtft, order: .reverse)] }
                Button(L10n.text("工具")) { state.sessionSortOrder = [KeyPathComparator(\.toolName)] }
                Divider()
                Button(L10n.text("反转排序")) {
                    guard var first = state.sessionSortOrder.first else { return }
                    first.order = first.order == .forward ? .reverse : .forward
                    state.sessionSortOrder = [first]
                }
            } label: { Image(systemName: "arrow.up.arrow.down") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(L10n.text("排序"))
            Button { state.showingRemovedSessions.toggle(); state.selectedSessionID = nil } label: {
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
        .onChange(of: summary) { _, current in
            if current == nil { selectedSummaryID = nil }
        }
        .onChange(of: state.selectedSessionID) { _, current in
            if current != nil { selectedSummaryID = nil }
        }
        .debouncedSearch(state.sessionSearch, requested: { state.requestedSessionSearch }) {
            state.refreshSessions()
        }
        // ⌘I 打开详情面板（对齐「显示简介」的习惯用法）
        .background {
            Button("") { openDetail() }
                .keyboardShortcut("i", modifiers: .command)
                .opacity(0)
                .allowsHitTesting(false)
        }
    }

    // ------------------------------------------------------------ 表 ----

    /// 摘要只在当前列表中选中。AppState 的会话详情、上下翻页和恢复操作始终只接收本机 ID。
    private var tableSelection: Binding<String?> {
        Binding(get: { state.selectedSessionID ?? selectedSummaryID }, set: { id in
            let content = state.sessionListContent
            state.selectedSessionID = content.local.first(where: { $0.id == id })?.id
            selectedSummaryID = content.summarySelection(id)
        })
    }

    private var cloudSummaryHelp: String {
        L10n.text("云端摘要仅含每日用量和费用，无法查看或继续会话")
    }

    private func openDetail(tab: String = "overview") {
        let ids = state.visibleSessionRows.map(\.id)
        guard let selected = state.selectedSessionID, ids.contains(selected) else { return }
        state.showSessionDetail(tab: tab, visibleIDs: ids)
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
                    openDetail()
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
                    openDetail()
                }
                .buttonStyle(.plain).font(.body.weight(.semibold))
                Text(row.caption)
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
        state.setSessionRemoved(row.id, value)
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

    @ViewBuilder
    private func listLabel(_ item: SessionListRow) -> some View {
        switch item {
        case let .local(row):
            sessionLabel(row)
        case .remote:
            HStack(spacing: 8) {
                Image(systemName: "icloud.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.teal)
                    .frame(width: 32, height: 32)
                    .background(.teal.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.title).font(.body.weight(.semibold))
                    Text(L10n.text("云端摘要") + " · " + L10n.text("其他设备"))
                        .foregroundStyle(.secondary).font(.caption)
                }
                .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func listTime(_ item: SessionListRow) -> some View {
        switch item {
        case let .local(row):
            VStack(alignment: .leading, spacing: 4) {
                Text(row.timeText).monospacedDigit()
                Text(row.dateText.map { String($0.suffix(5)) } ?? (row.hasTime ? L10n.text("今天") : "—"))
                    .font(.caption).foregroundStyle(.secondary)
            }.help(row.fullTimeText)
        case let .remote(row):
            VStack(alignment: .leading, spacing: 4) {
                Text(String(row.day.suffix(5)))
                Text(String(row.day.prefix(4))).font(.caption).foregroundStyle(.secondary)
            }
            .monospacedDigit()
            .help(row.day)
        }
    }

    private func listTokens(_ item: SessionListRow) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(UIFormat.tokens(item.tokens, yi: yi)).fontWeight(.medium)
            Text(item.costLabel).font(.callout)
                .foregroundStyle(item.sortCost < 0 ? Color.secondary : Color.green)
        }.monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
            .help(item.localSession.map { UIFormat.sessionTokenBreakdown($0.stats, yi: yi) + "\n" + $0.costLabel }
                  ?? "\(item.tokens) Tokens · \(item.costLabel)")
    }

    @ViewBuilder
    private func listSpeed(_ item: SessionListRow) -> some View {
        if let row = item.localSession {
            VStack(alignment: .trailing, spacing: 4) {
                SpeedTrace(samples: row.row.speedSamples).frame(width: 76, height: 18)
                Text(row.speedLabel).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .help(L10n.text("最近 32 次计时输出 · 下方为区间平均速度") + "\n" +
                  UIFormat.speedTooltip(timedEvents: row.stats.timedEvents, totalEvents: row.stats.events))
        } else {
            Text("—").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func tableView(_ content: SessionListContent) -> some View {
        Table(content.rows, selection: tableSelection, sortOrder: $state.sessionSortOrder) {
            TableColumn(L10n.text("会话"), value: \SessionListRow.title) { listLabel($0) }
                .width(min: 155, ideal: 175)
            TableColumn(L10n.text("时间"), value: \.sortTime) { listTime($0) }.width(58)
            TableColumn("Tokens", value: \.tokens) { listTokens($0) }
                .width(min: 76, ideal: 78, max: 100)
            TableColumn(L10n.text("速度"), value: \.sortSpeed) { listSpeed($0) }.width(84)
            TableColumn(L10n.text("操作")) { item in
                if let row = item.localSession {
                    rowActions(row)
                } else {
                    Text(L10n.text("按天汇总")).font(.callout).foregroundStyle(.secondary)
                        .help(cloudSummaryHelp)
                }
            }.width(L10n.isEnglish ? 230 : 198)
        }
        .environment(\.defaultMinListRowHeight, SessionTableRowHeight.height)
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .scrollContentBackground(.hidden)
        .background { SessionTableRowHeight().allowsHitTesting(false) }
        .card(padding: 4)
        .padding(.horizontal, Metrics.pagePadding)
        .contextMenu(forSelectionType: String.self) { selection in
            if let id = selection.first, let row = content.local.first(where: { $0.id == id }) {
                Button(L10n.text("查看详情")) {
                    state.selectedSessionID = id
                    openDetail(tab: "overview")
                }
                Button(L10n.text("查看对话")) {
                    state.selectedSessionID = id
                    openDetail(tab: "conversation")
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
            if let id = selection.first, content.local.contains(where: { $0.id == id }) {
                state.selectedSessionID = id
                openDetail()
            }
        }
        .overlay {
            if content.rows.isEmpty {
                ContentUnavailableView(
                    state.sessionScope.search.isEmpty ? L10n.text("暂无会话") : L10n.text("没有匹配的会话"),
                    systemImage: state.sessionScope.search.isEmpty
                        ? "list.bullet.rectangle" : "magnifyingglass",
                    description: Text(state.sessionScope.search.isEmpty
                                      ? L10n.text("换个时间范围，或到概览点「扫描」") : L10n.text("试试清空搜索词")))
            }
        }
    }

}

/// 会话各列固定为一至两行。批量重排时，自动测量行高会重入 SwiftUI 的表格代理。
/// 挂载后只配置与此背景重合的原生表格，空列表也生效。布局不匹配就保留系统行为。
private struct SessionTableRowHeight: NSViewRepresentable {
    static let height: CGFloat = 62

    final class Anchor: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let root = window?.contentView else { return }
                let center = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: root.superview)
                guard let scroll = root.hitTest(center)?.enclosingScrollView,
                      scroll.bounds.size == bounds.size,
                      let table = scroll.documentView as? NSTableView, table.rowHeight == height,
                      table.numberOfRows == 0 || table.rect(ofRow: 0).height <= height + table.intercellSpacing.height
                else { return }
                table.usesAutomaticRowHeights = false
            }
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}
}

private func activitySubtitle(_ row: SessionRowModel) -> String {
    var parts: [String] = []
    if row.activityDerived > 0 { parts.append(L10n.text("推断 \(row.activityDerived)")) }
    if row.skills > 0 { parts.append("Skill \(row.skills)") }
    return parts.joined(separator: " · ")
}

struct SpeedTrace: View {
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
