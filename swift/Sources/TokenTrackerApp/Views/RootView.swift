//
//  RootView.swift
//  TokenTrackerApp
//
//  主面板骨架：窗口工具栏中间是导航标签（TopTabBar），右侧是扫描状态与扫描，切页时不变；
//  工具栏下是高度固定的页面栏（范围 / 标题 + 页面操作），再下面是页面。快捷键 ⌘1–⌘7 切视图、⌘R 扫描。
//

import SwiftUI
import TokenTrackerCore

struct RootView: View {
    @ObservedObject private var language = LanguageManager.shared
    @Bindable var state: AppState
    @ObservedObject private var sidebar = SidebarPreferences.shared

    @State private var windowWidth: CGFloat = 1080
    @State private var alternateToolbarID = false

    private var yi: Bool { state.prefs.unitYi }

    /// 时间范围和 Agent 筛选只对这四页有意义。
    private var scoped: Bool {
        state.detail == nil && [.overview, .usage, .sessions, .activity].contains(state.selection)
    }

    var body: some View {
        // 不用 NavigationStack：它会把页面标题画进工具栏，和中间的导航标签抢位置。
        // 工具栏只放固定的导航与扫描；页面标题、筛选与操作都在下面高度固定的页面栏里，
        // 切页时只换页面栏的内容，工具栏和页面栏本身不动。
        VStack(spacing: 0) {
            // 页面栏和内容是同一块背景，中间不画分隔线
            Color.clear.frame(height: showsPageBar ? Self.pageBarHeight : 0)
            page.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlayPreferenceValue(PageChromeKey.self, alignment: .top) { chrome in
            if showsPageBar { pageBar(chrome) }
        }
        .toolbar {
            // 整条顶栏是一个居中的工具栏项，宽度与窗口左右对称（左边让出红绿灯）：
            // 导航标签落在窗口正中，扫描控件贴右边，不再由系统决定摆放位置
            principalToolbarItem
        }
        // 工具栏不单独画背景，和页面栏、内容连成一整块
        .toolbarBackground(.hidden, for: .windowToolbar)
        .background(Color.windowCanvas.ignoresSafeArea())
        .tint(.brand)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            // 贴靠或还原窗口时，AppKit 可能用上一帧的宽度把整排导航收进溢出菜单。
            // 只在宽度大幅跳变时让原生工具栏重新测量，正常拖动和切页保持同一组控件。
            if abs(width - windowWidth) >= 64 { alternateToolbarID.toggle() }
            windowWidth = width
        }
        .background { HealthSheetHost(model: state.insights, yi: yi) }
        .frame(minWidth: 820, minHeight: 520)
        .environment(\.unitYi, yi)
        // 快捷键：⌘1–⌘7 按导航顺序切页 · ⌘R 扫描（⌘, 设置走系统 Settings 场景，⌘W 关闭面板）
        .background {
            VStack {
                ForEach(Array(TopTabBar.items(sidebar).prefix(9).enumerated()), id: \.element.id) { index, item in
                    Button("") { state.selection = item.selection }
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
                Button("") { state.requestScan() }
                    .keyboardShortcut("r", modifiers: .command)
            }
            .opacity(0)
            .allowsHitTesting(false)
        }
        .onChange(of: state.page, initial: true) { _, _ in state.refreshOnNavigation() }
    }

    @ViewBuilder
    private var page: some View {
        if let route = state.detail {
            detailPage(route)
        } else {
            switch state.selection {
            case .overview:
                OverviewView(state: state)
            case .usage:
                UsageView(state: state)
            case .sessions:
                SessionsView(state: state)
            case .ports:
                PortsView(model: state.ports, state: state)
            case .activity:
                ActivityView(state: state.activityPage, refresh: state.refreshActivity,
                             openDetail: { kind, query in state.showActivityDetail(kind: kind, query: query) })
                    .equatable()
            case .reports:
                ReportsView(model: state.insights)
            case .accounts:
                AccountsView(state: state)
            case .settings:
                SettingsPanelView(state: state)
            }
        }
    }

    static let pageBarHeight: CGFloat = 44
    /// 顶栏左右各留出的宽度：左边是红绿灯，右边对称留同样的边距
    static let titlebarInset: CGFloat = 86

    @ToolbarContentBuilder
    private var principalToolbarItem: some ToolbarContent {
        let item = ToolbarItem(id: alternateToolbarID ? "navigation-2" : "navigation", placement: .principal) {
            topBar
        }
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            item.sharedBackgroundVisibility(.hidden)
        } else {
            item
        }
        #else
        item
        #endif
    }

    /// 放不下时依次去掉更新时间、把标签收成图标。
    private var topBar: some View {
        ViewThatFits(in: .horizontal) {
            topBarRow(compact: false, showTime: true)
            topBarRow(compact: false, showTime: false)
            topBarRow(compact: true, showTime: false)
        }
        .frame(width: max(windowWidth - 2 * Self.titlebarInset, 480))
    }

    private func topBarRow(compact: Bool, showTime: Bool) -> some View {
        CenteredToolbarLayout {
            TopTabBar(state: state, compact: compact)
            ScanControls(state: state, showTime: showTime)
        }
    }

    /// 只有带筛选或返回的页面才显示页面栏；端口、设置、报告不显示
    /// （顶栏标签已经标出当前页，报告和设置的操作在各自左侧列表里），内容直接从顶栏下开始。
    /// 是否显示只看当前页，不等页面上报，切页时同一帧就定下来，不会先空一条再收起。
    private var showsPageBar: Bool {
        scoped || state.detail != nil || state.selection == .usage || state.selection == .accounts
    }

    /// 页面栏：左边是返回 / 全局范围（概览、用量、活动）或页面标题，右边是页面自己的操作。
    private func pageBar(_ chrome: PageChrome?) -> some View {
        HStack(spacing: 8) {
            if state.detail != nil {
                Button { state.closeDetail() } label: {
                    Label(L10n.text("返回"), systemImage: "chevron.left")
                }
                .buttonStyle(.pageIcon)
                .keyboardShortcut("[", modifiers: .command)
                .help(L10n.text("返回"))
            }
            chrome?.leading
            if scoped {
                // 时间范围与 Agent 在概览、用量、活动三页的同一位置，切页不挪
                ScopeBar(state: state)
                if state.selection == .usage {
                    // 固定在范围栏右侧：切 项目 / 模型 时不会随右侧搜索框增减而左右乱跳
                    PageActionDivider()
                    SegmentedPillPicker(
                        accessibilityTitle: L10n.text("项目"),
                        selection: $state.usageTab,
                        options: [
                            SegmentedOption(value: UsageTab.projects, title: L10n.text("用量")),
                            SegmentedOption(value: UsageTab.models, title: L10n.text("模型")),
                        ]
                    )
                }
                // 左边是固定筛选与视角，右边是当前页自己的搜索与操作
                Spacer(minLength: 8)
                if let subtitle = chrome?.subtitle, !subtitle.isEmpty {
                    Group {
                        if let compact = chrome?.compactSubtitle, windowWidth < 1000 {
                            Text(compact).fixedSize()
                        } else {
                            Text(subtitle).layoutPriority(-1)
                        }
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(subtitle)
                }
                if let period = UsagePeriod(key: state.range), period.offset > 0 {
                    Text(ScopeRange.title(for: state.range))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(-1)
                }
                PreviousPeriodButton(state: state, compact: state.selection == .sessions && windowWidth < 950)
            } else if let chrome, state.detail != nil || !chrome.subtitle.isEmpty {
                // 页面名已在顶栏标签上；只有详情页或带副标题（如周报的日期）时才写标题
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(chrome.title).font(.headline).lineLimit(1)
                    if !chrome.subtitle.isEmpty {
                        Text(chrome.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
            } else {
                Spacer(minLength: 8)
            }
            chrome?.actions
                .buttonStyle(.pageIcon)
                .fixedSize()
        }
        .padding(.horizontal, Metrics.pagePadding)
        .frame(height: Self.pageBarHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 下钻页：会话详情 / 活动明细。返回用页面栏的后退、Esc 或 ⌘[。
    @ViewBuilder
    private func detailPage(_ route: DetailRoute) -> some View {
        Group {
            switch route {
            case .session: SessionDetailView(state: state)
            case .activity(let kind, let query):
                ActivityDetailView(state: state, initialKind: kind, initialQuery: query)
            }
        }
        .background {
            Button("") { state.closeDetail() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .allowsHitTesting(false)
        }
    }
}

/// 导航居中，扫描控件靠右。左边只预留镜像宽度，不再构建第二排隐藏按钮。
private struct CenteredToolbarLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let tabs = subviews[0].sizeThatFits(.unspecified)
        let controls = subviews[1].sizeThatFits(.unspecified)
        let minimum = tabs.width + 2 * (controls.width + 12)
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? minimum
        return CGSize(width: max(minimum, width), height: max(tabs.height, controls.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: .unspecified)
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
    }
}

private struct ScanControls: View {
    @ObservedObject private var language = LanguageManager.shared
    let state: AppState
    let showTime: Bool

    var body: some View {
        HStack(spacing: 2) {
            scanStatus
            scanMenu
        }
        .fixedSize()
    }

    /// 扫描状态：上次更新时间；点按查看各数据源的健康状况。
    private var scanStatus: some View {
        Button {
            state.insights.showHealth(rescan: { state.requestScan() })
        } label: {
            HStack(spacing: 5) {
                Image(systemName: state.dataError == nil ? "checkmark.circle" : "exclamationmark.triangle")
                    .font(.system(size: ToolbarChip.iconSize, weight: .medium))
                    .foregroundStyle(state.dataError == nil ? Color.secondary : Color.orange)
                if showTime {
                    Text(state.updatedAt.map {
                        L10n.text("更新于 ") + $0.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale))
                    } ?? L10n.text("尚未扫描"))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minWidth: ToolbarChip.height)
            .padding(.horizontal, showTime ? 10 : 4)
            .frame(height: ToolbarChip.height)
            .contentShape(Capsule())
        }
        .buttonStyle(ToolbarChipStyle())
        .help(L10n.text("数据健康"))
    }

    /// 扫描：左边立即扫描，右边的小箭头选择自动刷新间隔。
    private var scanMenu: some View {
        HStack(spacing: 0) {
            Button { state.requestScan() } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: ToolbarChip.iconSize, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: ToolbarChip.height, height: ToolbarChip.height)
                    .contentShape(Capsule())
            }
            .buttonStyle(ToolbarChipStyle())
            .disabled(state.scanning)
            .help(state.scanning ? L10n.text("扫描中…") : L10n.text("立即扫描"))
            Menu {
                ScanIntervalPicker(state: state)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: ToolbarChip.height)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(ToolbarChipStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L10n.text("刷新间隔"))
        }
    }
}

/// 数据健康面板：附着在主窗口上。单独成一个视图是为了订阅 InsightsModel 的变化。
private struct HealthSheetHost: View {
    @Bindable var model: InsightsModel
    let yi: Bool

    var body: some View {
        Color.clear
            .sheet(item: $model.healthRequest) { request in
                HealthView(model: model, tool: request.tool, rescan: request.rescan)
                    .appLanguage()
                    .environment(\.unitYi, yi)
            }
    }
}

/// 工具显示名（对齐网页端 TOOL 表）
func toolDisplayName(_ id: String) -> String {
    ["claude": "Claude Code", "codex": "Codex", "opencode": "opencode",
     "dsh": "DSH", "hermes": "Hermes", "kimi": "Kimi", "pi": "Pi",
     "antigravity": "Antigravity", "go": "OpenCode Go"][id] ?? id
}

func toolColor(_ id: String) -> Color {
    guard let hex = MenuBarFmt.toolHex[id] else { return .secondary }
    let (r, g, b) = MenuBarFmt.hexRGB(hex)
    return Color(red: r, green: g, blue: b)
}
