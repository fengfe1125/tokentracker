//
//  ScopeToolbar.swift
//  TokenTrackerApp
//
//  全局范围：时间范围 + Agent，放在页面栏（RootView）里。概览、用量、活动三页共用同一份
//  AppState.range / agentFilter，切页不用重选。前面可以放页面自己的分段控件。
//

import SwiftUI
import TokenTrackerCore

enum ScopeRange {
    static let primaryOptions: [(key: String, title: L10n.Template)] = [
        ("day", "今天"),
        ("week", "近七天"),
        ("month", "本月"),
        ("all", "全部"),
    ]

    static let historyOptions: [(key: String, title: L10n.Template)] = [
        ("prevWeek", "上七天"),
        ("lastMonth", "上个月"),
    ]

    static let options = primaryOptions + historyOptions

    static func title(for key: String) -> String {
        if let match = options.first(where: { $0.key == key }) {
            return L10n.text(match.title)
        }
        if key == "day@1" { return L10n.text("昨天") }
        let calendar = Calendar.current
        if let period = UsagePeriod(key: key),
           let bounds = period.calendarBounds(now: Date(), calendar: calendar) {
            let format = Date.FormatStyle.dateTime.year().month().day().locale(L10n.locale)
            switch period.span {
            case .day:
                return bounds.lowerBound.formatted(format)
            case .month:
                return bounds.lowerBound.formatted(.dateTime.year().month(.wide).locale(L10n.locale))
            case .week:
                let last = bounds.upperBound.addingTimeInterval(-1)
                let firstFormat = calendar.isDate(bounds.lowerBound, equalTo: last, toGranularity: .year)
                    ? Date.FormatStyle.dateTime.month().day().locale(L10n.locale) : format
                return bounds.lowerBound.formatted(firstFormat) + " – " + last.formatted(format)
            case .all:
                break
            }
        }
        return key
    }
}

struct ScopeBar<Leading: View>: View {
    @ObservedObject private var language = LanguageManager.shared
    @ObservedObject private var sidebar = SidebarPreferences.shared
    @Bindable var state: AppState
    @ViewBuilder var leading: () -> Leading

    /// 顺序与隐藏沿用设置里的 Agent 列表；当前选中的即使被隐藏也保留
    private var agents: [String] {
        sidebar.layout.agents.filter { sidebar.isVisible($0, in: .agents) || $0 == state.agentFilter }
    }

    var body: some View {
        HStack(spacing: 8) {
            leading()
            ViewThatFits(in: .horizontal) {
                SegmentedPillPicker(
                    accessibilityTitle: L10n.text("时间范围"),
                    selection: $state.range,
                    options: ScopeRange.primaryOptions.map { SegmentedOption(value: $0.key, title: L10n.text($0.title)) }
                )
                rangeMenu
            }
            agentMenu
        }
    }

    /// 窄窗页面栏放不下四段胶囊时退回下拉菜单。
    private var rangeMenu: some View {
        let selected = ScopeRange.primaryOptions.first { $0.key == state.range }
        return PageMenuPill {
            Image(systemName: "calendar")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text(L10n.text(selected?.title ?? "时间范围"))
        } content: {
            ForEach(ScopeRange.primaryOptions, id: \.key) { option in
                Button { state.range = option.key } label: {
                    if option.key == selected?.key {
                        Label(L10n.text(option.title), systemImage: "checkmark")
                    } else {
                        Text(L10n.text(option.title))
                    }
                }
            }
        }
        .help(L10n.text("时间范围"))
    }

    /// Agent 筛选：胶囊下拉菜单，选中特定 Agent 时带对应色点与柔和色调。
    private var agentMenu: some View {
        PageMenuPill(activeTint: state.agentFilter.map(toolColor)) {
            if let agent = state.agentFilter {
                Circle().fill(toolColor(agent)).frame(width: 7, height: 7)
                Text(toolDisplayName(agent))
            } else {
                Image(systemName: "person.2")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(L10n.text("全部 Agent"))
            }
        } content: {
            Picker("Agent", selection: $state.agentFilter) {
                Text(L10n.text("全部 Agent")).tag(String?.none)
                Divider()
                ForEach(agents, id: \.self) { agent in
                    Text(toolDisplayName(agent)).tag(Optional(agent))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        .help(L10n.text("只看某个 Agent 的用量"))
    }
}

struct PreviousPeriodButton: View {
    @ObservedObject private var language = LanguageManager.shared
    let state: AppState
    var compact = false

    var body: some View {
        let period = UsagePeriod(key: state.range)
        let previous = period?.previousKey
        Button {
            if let next = UsagePeriod(key: state.range)?.previousKey {
                state.insights.customRange = false
                state.range = next
            }
        } label: {
            let label = Label(L10n.text("上一周期"), systemImage: "chevron.left")
            Group {
                if compact { label.labelStyle(.iconOnly) } else { label }
            }
            .font(.system(size: PageControl.fontSize, weight: .medium))
            .padding(.horizontal, 11)
            .frame(height: PageControl.height)
            .contentShape(Capsule())
        }
        .buttonStyle(PagePillButtonStyle(activeTint: (period?.offset ?? 0) > 0 ? .brand : nil))
        .fixedSize()
        .disabled(previous == nil)
        .opacity(previous == nil ? 0.5 : 1)
        .help(previous.map { ScopeRange.title(for: $0) } ?? L10n.text("上一周期"))
    }
}

extension ScopeBar where Leading == EmptyView {
    init(state: AppState) { self.init(state: state) { EmptyView() } }
}
