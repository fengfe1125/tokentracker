//
//  ScrollPerformance.swift
//  TokenTrackerApp
//
//  滚动与布局性能基础设施：
//  - ScrollActivity：O(1) 追踪主窗口实时滚动状态，滚动期间屏蔽悬停重建与重绘，
//    只清理当前正在悬停的 1–2 个元素，不触发全局 ObservableObject 刷新。
//  - AdaptiveLayout：单次求值、单遍测量的响应式 Layout，替代 ScrollView 内的
//    ViewThatFits（避免双重实例化图表与嵌套 2×2 测量）。
//  - CardListRow：供 LazyVStack 列表按首/中/尾行拼出统一卡片圆角，
//    避免对数百行超长卡片套整块 .clipShape 造成离屏遮罩与破坏懒加载。
//  - SegmentedBar：基于 Canvas 的零 GeometryReader 分段占比条。
//

import AppKit
import SwiftUI

// ------------------------------------------------------------------ 滚动悬停协调 ----

@MainActor
final class ScrollActivity {
    static let shared = ScrollActivity()

    private var liveScrollCount = 0
    private var wheelScrolling = false
    private var wheelResetTimer: Timer?
    private var wheelDeadline: TimeInterval = 0
    private var activeHoverClearers: [UUID: () -> Void] = [:]
    private var observers: [NSObjectProtocol] = []
    private var scrollMonitor: Any?
    private var testingOverride: Bool?

    var isScrolling: Bool {
        if let testingOverride { return testingOverride }
        return liveScrollCount > 0 || wheelScrolling
    }

    private init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.liveScrollStarted() }
        })
        observers.append(center.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.liveScrollEnded() }
        })
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated { self?.handleScrollWheel(event) }
            return event
        }
    }

    /// 仅当前处于悬停态的视图（通常 0–2 个）注册清理闭包；滚动开始时 O(1) 清掉。
    @discardableResult
    func registerActiveHover(_ onScrollStart: @escaping () -> Void) -> UUID {
        let id = UUID()
        activeHoverClearers[id] = onScrollStart
        return id
    }

    func unregisterActiveHover(_ id: UUID?) {
        guard let id else { return }
        activeHoverClearers.removeValue(forKey: id)
    }

    /// 供单元测试模拟滚动态切换。
    func setScrollingForTesting(_ active: Bool?) {
        let was = isScrolling
        testingOverride = active
        if !was && isScrolling { clearActiveHovers() }
    }

    private func liveScrollStarted() {
        let was = isScrolling
        liveScrollCount += 1
        if !was { clearActiveHovers() }
    }

    private func liveScrollEnded() {
        liveScrollCount = max(0, liveScrollCount - 1)
    }

    private func handleScrollWheel(_ event: NSEvent) {
        // 离散滚轮或触控板滑动：触控板抬手/惯性结束立即恢复，离散滚轮 140ms 后恢复。
        if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
            stopWheelCooldown()
            return
        }
        if event.phase == .ended || event.phase == .cancelled {
            // 抬手后可能紧接惯性阶段，保留短暂冷却避免首帧闪一下悬停。
            scheduleWheelCooldown(seconds: 0.10)
            return
        }
        let was = isScrolling
        wheelScrolling = true
        if !was { clearActiveHovers() }
        scheduleWheelCooldown(seconds: 0.14)
    }

    private func scheduleWheelCooldown(seconds: TimeInterval) {
        wheelDeadline = ProcessInfo.processInfo.systemUptime + seconds
        guard wheelResetTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if ProcessInfo.processInfo.systemUptime >= self.wheelDeadline {
                    self.stopWheelCooldown()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        wheelResetTimer = timer
    }

    private func stopWheelCooldown() {
        wheelResetTimer?.invalidate()
        wheelResetTimer = nil
        wheelScrolling = false
    }

    private func clearActiveHovers() {
        guard !activeHoverClearers.isEmpty else { return }
        let callbacks = Array(activeHoverClearers.values)
        activeHoverClearers.removeAll()
        for callback in callbacks { callback() }
    }
}

/// 持有 ScrollActivity 注册句柄而不触发 SwiftUI @State 重算。
@MainActor
final class HoverTokenBox {
    var id: UUID?

    func setActive(_ active: Bool, clear: @escaping () -> Void) {
        if active {
            if id == nil {
                id = ScrollActivity.shared.registerActiveHover { [weak self] in
                    self?.id = nil
                    clear()
                }
            }
        } else if let current = id {
            id = nil
            ScrollActivity.shared.unregisterActiveHover(current)
        }
    }

    func unregister() {
        if let current = id {
            id = nil
            ScrollActivity.shared.unregisterActiveHover(current)
        }
    }
}

// ------------------------------------------------------------------ 响应式 Layout ----

/// 所有布局共用一次测量得到的相对坐标。宽度、规则或子视图改变时失效，
/// 放置时只平移坐标，不再逐项测量图表和长列表。
struct AdaptiveLayout: Layout, Equatable {
    enum Style: Equatable {
        /// 放不下整行时逐项堆叠。固定高度只用于横排。
        case row(minColumnWidth: CGFloat, spacing: CGFloat, equalHeight: Bool = false,
                 horizontalHeight: CGFloat? = nil, minHorizontalWidthOverride: CGFloat? = nil)
        /// 指标卡片按指定断点折行，实时会话网格则按可用宽度逐列变化。
        case tiles(maxColumns: Int, fallbackColumns: Int, minColumnWidth: CGFloat, spacing: CGFloat)
        case grid(minColumnWidth: CGFloat, maxColumns: Int, spacing: CGFloat)
        case fixedLeading(leadingWidth: CGFloat, minTrailingWidth: CGFloat, spacing: CGFloat,
                          verticalSpacing: CGFloat? = nil, horizontalAlignment: VerticalAlignment = .top,
                          stackCenterLeading: Bool = false, equalHeight: Bool = false)
        case fixedTrailing(minLeadingWidth: CGFloat, trailingWidth: CGFloat, spacing: CGFloat, equalHeight: Bool = false)
        /// 中间子视图是分隔线，窄屏收起。
        case divided(minFirstWidth: CGFloat, minSecondWidth: CGFloat, horizontalSpacing: CGFloat, verticalSpacing: CGFloat)
    }

    let style: Style

    init(_ style: Style) { self.style = style }

    struct Measurement {
        let layout: AdaptiveLayout
        let size: CGSize
        let frames: [CGRect]
    }

    func makeCache(subviews: Subviews) -> Measurement? { nil }

    func updateCache(_ cache: inout Measurement?, subviews: Subviews) { cache = nil }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Measurement?) -> CGSize {
        measurement(width: proposal.width, subviews: subviews, cache: &cache).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Measurement?) {
        let plan = measurement(width: bounds.width, subviews: subviews, cache: &cache)
        for (view, frame) in zip(subviews, plan.frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       proposal: ProposedViewSize(frame.size))
        }
    }

    private func measurement(width: CGFloat?, subviews: Subviews, cache: inout Measurement?) -> Measurement {
        let width = width.flatMap { $0.isFinite ? max(0, $0) : nil }
        if let cache, cache.layout == self, cache.size.width == width, cache.frames.count == subviews.count {
            return cache
        }
        let result = measure(width: width, count: subviews.count) { index, proposedWidth in
            subviews[index].sizeThatFits(ProposedViewSize(width: proposedWidth, height: nil))
        }
        cache = result
        return result
    }

    static func maxColumnsFitting(width: CGFloat?, minColumnWidth: CGFloat, maxColumns: Int, spacing: CGFloat) -> Int {
        let cap = max(1, maxColumns)
        guard let width, width.isFinite else { return cap }
        let fit = ((width + spacing) / max(1, minColumnWidth + spacing)).rounded(.down)
        return Int(min(CGFloat(cap), max(1, fit)))
    }

    static func columns(for width: CGFloat?, itemCount: Int, minColumnWidth: CGFloat,
                        maxColumns: Int, spacing: CGFloat) -> Int {
        min(max(1, itemCount), maxColumnsFitting(width: width, minColumnWidth: minColumnWidth,
                                                maxColumns: maxColumns, spacing: spacing))
    }

    func measure(width: CGFloat?, count: Int, size: (Int, CGFloat) -> CGSize) -> Measurement {
        guard count > 0 else { return Measurement(layout: self, size: .zero, frames: []) }

        func gridWidth(_ columns: Int, _ minimum: CGFloat, _ gap: CGFloat) -> CGFloat {
            CGFloat(columns) * minimum + CGFloat(columns - 1) * gap
        }

        func grid(_ width: CGFloat, _ columns: Int, _ gap: CGFloat, equal: Bool = true,
                  height: CGFloat? = nil) -> Measurement {
            let cellWidth = max(1, (width - CGFloat(columns - 1) * gap) / CGFloat(columns))
            var frames = [CGRect]()
            frames.reserveCapacity(count)
            var y: CGFloat = 0
            for start in stride(from: 0, to: count, by: columns) {
                let row = start..<min(count, start + columns)
                var rowHeight: CGFloat = 0
                if start > 0 { y += gap }
                for index in row {
                    let h = height ?? size(index, cellWidth).height
                    rowHeight = max(rowHeight, h)
                    frames.append(CGRect(x: CGFloat(index - start) * (cellWidth + gap), y: y,
                                         width: cellWidth, height: h))
                }
                if equal && height == nil && columns > 1 {
                    for index in row { frames[index].size.height = rowHeight }
                }
                y += rowHeight
            }
            return Measurement(layout: self, size: CGSize(width: width, height: y), frames: frames)
        }

        func pair(_ first: CGFloat, _ last: CGFloat, gap: CGFloat, verticalGap: CGFloat,
                  leadingFixed: Bool = false, divided: Bool = false, equal: Bool = false,
                  centered: Bool = false, centerStack: Bool = false) -> Measurement {
            let threshold = first + last + (divided ? 2 * gap + 1 : gap)
            let width = width ?? threshold
            guard count == (divided ? 3 : 2) else { return grid(width, 1, verticalGap) }
            if width < threshold {
                let w = centerStack ? min(first, width) : width
                let a = size(0, w)
                let x = centerStack ? (width - a.width) / 2 : 0
                let b = size(count - 1, width)
                var frames = [CGRect(x: x, y: 0, width: w, height: a.height)]
                if divided { frames.append(.zero) }
                frames.append(CGRect(x: 0, y: a.height + verticalGap, width: width, height: b.height))
                return Measurement(layout: self, size: CGSize(width: width, height: a.height + verticalGap + b.height),
                                   frames: frames)
            }
            let widths: [CGFloat]
            if divided {
                let w = max(1, (width - 1 - 2 * gap) / 2)
                widths = [w, 1, w]
            } else {
                widths = leadingFixed ? [first, max(1, width - first - gap)] : [max(1, width - last - gap), last]
            }
            let heights = widths.indices.map { size($0, widths[$0]).height }
            let rowHeight = heights.max() ?? 0
            var x: CGFloat = 0
            let frames = widths.indices.map { index in
                let h = equal ? rowHeight : heights[index]
                defer { x += widths[index] + gap }
                return CGRect(x: x, y: centered ? (rowHeight - h) / 2 : 0, width: widths[index], height: h)
            }
            return Measurement(layout: self, size: CGSize(width: width, height: rowHeight), frames: frames)
        }

        switch style {
        case let .row(minimum, gap, equal, height, override):
            let threshold = override ?? gridWidth(count, minimum, gap)
            let width = width ?? threshold
            let across = count > 1 && width >= threshold
            return grid(width, across ? count : 1, gap, equal: equal, height: across ? height : nil)
        case let .tiles(maximum, fallback, minimum, gap):
            let full = max(1, min(count, maximum))
            let threshold = gridWidth(full, minimum, gap)
            let width = width ?? threshold
            return grid(width, width >= threshold ? full : max(1, min(count, fallback)), gap)
        case let .grid(minimum, maximum, gap):
            let columns = Self.columns(for: width, itemCount: count, minColumnWidth: minimum,
                                       maxColumns: maximum, spacing: gap)
            return grid(width ?? gridWidth(columns, minimum, gap), columns, gap)
        case let .fixedLeading(first, last, gap, verticalGap, alignment, centerStack, equal):
            return pair(first, last, gap: gap, verticalGap: verticalGap ?? gap, leadingFixed: true,
                        equal: equal, centered: alignment == .center, centerStack: centerStack)
        case let .fixedTrailing(first, last, gap, equal):
            return pair(first, last, gap: gap, verticalGap: gap, equal: equal)
        case let .divided(first, last, gap, verticalGap):
            return pair(first, last, gap: gap, verticalGap: verticalGap, divided: true)
        }
    }
}

// ------------------------------------------------------------------ 懒列表卡片行背景 ----

/// 只在列表首尾裁剪悬停高亮，中间行仅填色，避免给整张长列表套遮罩。
struct CardListRow: ViewModifier {
    let isFirst: Bool
    let isLast: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if isFirst || isLast {
            let top = isFirst ? Metrics.cardRadius : 0
            let bottom = isLast ? Metrics.cardRadius : 0
            content.background(Color.cardSurface)
                .clipShape(UnevenRoundedRectangle(
                    topLeadingRadius: top, bottomLeadingRadius: bottom,
                    bottomTrailingRadius: bottom, topTrailingRadius: top, style: .continuous
                ))
        } else {
            content.background(Color.cardSurface)
        }
    }
}

// ------------------------------------------------------------------ 零 GeometryReader 分段条 ----

struct SegmentedBarSegment: Equatable {
    let value: Double
    let color: Color
    var minWidth: CGFloat = 3
}

/// 单遍 Canvas 绘制的多段占比胶囊条，避免在 ScrollView 中堆叠 GeometryReader。
struct SegmentedBar: View {
    let segments: [SegmentedBarSegment]
    var height: CGFloat = 10
    var spacing: CGFloat = 2
    var cornerRadius: CGFloat? = nil
    var emptyColor: Color = Color.primary.opacity(0.08)

    var body: some View {
        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            let active = segments.filter { $0.value > 0 }
            let fullRect = CGRect(origin: .zero, size: size)
            if let radius = cornerRadius {
                if active.isEmpty {
                    context.fill(Path(roundedRect: fullRect, cornerRadius: radius), with: .color(emptyColor))
                    return
                }
                let total = active.reduce(0.0) { $0 + $1.value }
                let usableWidth = max(0, size.width - CGFloat(max(0, active.count - 1)) * spacing)
                var x: CGFloat = 0
                for (index, seg) in active.enumerated() {
                    let isLast = index == active.count - 1
                    let rawW = max(seg.minWidth, usableWidth * CGFloat(seg.value / total))
                    let w = isLast ? max(0, size.width - x) : min(rawW, max(0, size.width - x))
                    if w > 0 {
                        let rect = CGRect(x: x, y: 0, width: w, height: size.height)
                        context.fill(Path(roundedRect: rect, cornerRadius: radius), with: .color(seg.color))
                    }
                    x += w + spacing
                }
            } else {
                let clipPath = Capsule().path(in: fullRect)
                context.clip(to: clipPath)
                if active.isEmpty {
                    context.fill(Path(fullRect), with: .color(emptyColor))
                    return
                }
                let total = active.reduce(0.0) { $0 + $1.value }
                let largestIdx = active.indices.max { active[$0].value < active[$1].value } ?? 0
                let totalSpacing = CGFloat(max(0, active.count - 1)) * spacing
                var widths = [CGFloat](repeating: 0, count: active.count)
                var fixedSum: CGFloat = 0
                for i in active.indices where i != largestIdx {
                    let w = max(active[i].minWidth, size.width * CGFloat(active[i].value / total))
                    widths[i] = w
                    fixedSum += w
                }
                widths[largestIdx] = max(0, size.width - totalSpacing - fixedSum)
                var x: CGFloat = 0
                for (i, seg) in active.enumerated() {
                    let w = widths[i]
                    if w > 0 {
                        context.fill(Path(CGRect(x: x, y: 0, width: w, height: size.height)),
                                     with: .color(seg.color))
                    }
                    x += w + spacing
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}
