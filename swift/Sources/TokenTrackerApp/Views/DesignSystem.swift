//
//  DesignSystem.swift
//  TokenTrackerApp
//
//  主面板共用的视觉基础：间距、卡片表面、Token 四类配色、指标块、占比条，
//  以及把页面标题与操作交给固定页面栏的 pageChrome。
//  各页面不再各自定义卡片背景和阴影。
//

import AppKit
import SwiftUI
import TokenTrackerCore

enum Metrics {
    static let pagePadding: CGFloat = 20
    static let sectionSpacing: CGFloat = 16
    static let gridSpacing: CGFloat = 12
    static let cardRadius: CGFloat = 16
    static let cardPadding: CGFloat = 16
}

extension NSColor {
    /// 主窗口画布底色：macOS 26+（SDK 26+）在浅色模式下把 `windowBackgroundColor` 调整为纯白，
    /// 会让无描边白色卡片融进背景；浅色使用柔和浅灰以保持卡片清晰浮起，深色沿用系统原生窗口底色。
    static let windowCanvas = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? .windowBackgroundColor
            : NSColor(srgbRed: 0.933, green: 0.933, blue: 0.941, alpha: 1)
    }

    /// 卡片表面：浅色为白，深色为叠在窗口背景上的一层微亮。
    static let cardSurface = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.06) : .white
    }
}

extension Color {
    static let windowCanvas = Color(nsColor: .windowCanvas)
    /// 卡片表面：浅色为白，深色为叠在窗口背景上的一层微亮。
    static let cardSurface = Color(nsColor: .cardSurface)
    static let cardBorder = Color.primary.opacity(0.07)
    /// 卡片内的下沉面板、输入底色
    static let sunkSurface = Color.primary.opacity(0.05)
    /// 强调色：导航选中、主按钮、图表主色
    static let brand = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.66, green: 0.55, blue: 1.0, alpha: 1)
            : NSColor(red: 0.48, green: 0.31, blue: 0.88, alpha: 1)
    })
    static let costSeries = Color.pink
}

private struct CardSurface: ViewModifier {
    let padding: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
        content
            .padding(padding)
            .background(Color.cardSurface, in: shape)
    }
}

extension View {
    /// 统一卡片：内边距 + 表面，不描边也不用阴影。
    func card(padding: CGFloat = Metrics.cardPadding) -> some View {
        modifier(CardSurface(padding: padding))
    }

    /// 页面标题、副标题与操作交给 RootView 的固定页面栏显示，不进窗口工具栏：
    /// 工具栏只放导航和扫描，切页时不增删项目，导航标签就不会跟着挪。
    func pageChrome<Actions: View>(title: String, subtitle: String? = nil,
                                   compactSubtitle: String? = nil,
                                   @ViewBuilder leading: () -> some View = { EmptyView() },
                                   @ViewBuilder actions: () -> Actions) -> some View {
        preference(key: PageChromeKey.self,
                   value: PageChrome(title: title, subtitle: subtitle ?? "", compactSubtitle: compactSubtitle,
                                     leading: AnyView(leading()), actions: AnyView(actions())))
    }

    /// 卡片里的下沉面板。
    func sunkPanel(padding: CGFloat = 12, radius: CGFloat = 12) -> some View {
        self.padding(padding)
            .background(Color.sunkSurface, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    func pageChrome(title: String, subtitle: String? = nil) -> some View {
        pageChrome(title: title, subtitle: subtitle) { EmptyView() }
    }
}

/// 当前页面交给页面栏的标题与操作。
struct PageChrome {
    var title: String
    var subtitle: String
    var compactSubtitle: String? = nil
    var leading: AnyView
    var actions: AnyView
}

struct PageChromeKey: PreferenceKey {
    static var defaultValue: PageChrome? { nil }
    static func reduce(value: inout PageChrome?, nextValue: () -> PageChrome?) {
        if let next = nextValue() { value = next }
    }
}

/// 页面栏控件共用尺寸与表面：分段胶囊、下拉筛选胶囊、搜索框与图标按钮保持同一高度和质感。
enum PageControl {
    static let height: CGFloat = 30
    static let thumbInset: CGFloat = 3
    static let thumbHeight: CGFloat = height - thumbInset * 2
    static let fontSize: CGFloat = 12.5

    /// 分段底轨：浅色略深于窗口底色，深色为微亮凹槽，让浮起滑块清晰立住。
    static let trackFill = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.07)
            : NSColor(white: 0, alpha: 0.055)
    })

    static let trackBorder = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.06)
            : NSColor(white: 0, alpha: 0.04)
    })

    /// 浮起表面：分段当前滑块、筛选胶囊与搜索框共用。
    static let pillSurface = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.12)
            : .white
    })

    static let pillBorder = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.11)
            : NSColor(white: 0, alpha: 0.08)
    })

    static let pillBorderHover = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.18)
            : NSColor(white: 0, alpha: 0.15)
    })

    static let pillShadow = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0, alpha: 0.22)
            : NSColor(white: 0, alpha: 0.06)
    })
}

struct SegmentedOption<Value: Hashable>: Identifiable {
    let value: Value
    let title: String
    var id: Value { value }
}

private struct SegmentBoundsKey<Value: Hashable>: PreferenceKey {
    static var defaultValue: [Value: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [Value: Anchor<CGRect>],
                       nextValue: () -> [Value: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// 自绘开关、分段按钮和设置分类共用按压反馈。按钮离开窗口时清除高亮。
struct PressTrackingButtonStyle: ButtonStyle {
    @Binding var isPressed: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, active in isPressed = active }
            .onDisappear { if isPressed { isPressed = false } }
    }
}

/// 让滑块和悬停状态留在控件内，滑动时不需要重新构建右侧设置页。
struct SlidingPicker<Value: Hashable, Track: InsettableShape, Label: View>: View {
    @Binding var selection: Value
    let options: [SegmentedOption<Value>]
    let axis: Axis
    let shape: Track
    @ViewBuilder var label: (SegmentedOption<Value>, Bool, Bool) -> Label

    @State private var hovered: Value?
    @State private var pressed: Value?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var horizontal: Bool { axis == .horizontal }
    private var pressScale: CGFloat { horizontal ? 0.96 : 0.98 }
    private var pressAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.18, dampingFraction: 0.82)
    }

    var body: some View {
        let layout = horizontal ? AnyLayout(HStackLayout(spacing: 2))
                                : AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
        layout {
            ForEach(options) { option in
                let value = option.value
                let selected = selection == value
                let down = pressed == value
                let over = hovered == value && !selected
                Button {
                    if !selected { selection = value }
                } label: {
                    label(option, selected, over || down)
                        .scaleEffect(down ? pressScale : 1)
                        .contentShape(shape)
                        .animation(reduceMotion || !horizontal ? nil : .easeOut(duration: 0.14), value: selected)
                        .animation(reduceMotion || !horizontal ? nil : .easeOut(duration: 0.12), value: over)
                        .animation(pressAnimation, value: down)
                }
                .buttonStyle(PressTrackingButtonStyle(isPressed: Binding(
                    get: { pressed == value },
                    set: { active in
                        if active { pressed = value }
                        else if pressed == value { pressed = nil }
                    }
                )))
                .anchorPreference(key: SegmentBoundsKey<Value>.self, value: .bounds) { [value: $0] }
                .onHover { active in
                    if active { hovered = value }
                    else if hovered == value { hovered = nil }
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .backgroundPreferenceValue(SegmentBoundsKey<Value>.self) { anchors in
            GeometryReader { proxy in
                ZStack(alignment: .topLeading) {
                    // 滑块保持同一身份。悬停色块单独淡入淡出，不打断弹簧。
                    ZStack(alignment: .topLeading) {
                        let highlight = horizontal && pressed != selection ? pressed ?? hovered : hovered
                        if let highlight, highlight != selection, let anchor = anchors[highlight] {
                            let rect = proxy[anchor]
                            shape.fill(Color.primary.opacity(horizontal ? (pressed == highlight ? 0.085 : 0.045) : 0.05))
                                .frame(width: rect.width, height: rect.height)
                                .offset(x: rect.minX, y: rect.minY)
                                .id(highlight)
                                .transition(.opacity)
                        }
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
                    .animation(reduceMotion || !horizontal ? nil : .easeOut(duration: 0.10), value: pressed)

                    if let anchor = anchors[selection] {
                        let rect = proxy[anchor]
                        let down = pressed == selection
                        shape.fill(PageControl.pillSurface)
                            .overlay(shape.strokeBorder(PageControl.pillBorder, lineWidth: 0.5))
                            .shadow(color: PageControl.pillShadow, radius: horizontal && down ? 1 : 2,
                                    x: 0, y: horizontal && down ? 0.5 : 1)
                            .frame(width: rect.width, height: rect.height)
                            .scaleEffect(down ? pressScale : 1)
                            .offset(x: rect.minX, y: rect.minY)
                            .animation(reduceMotion ? nil : .spring(response: horizontal ? 0.28 : 0.26,
                                                                   dampingFraction: 0.84), value: selection)
                            .animation(pressAnimation, value: down)
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }
}

struct SegmentedPillPicker<Value: Hashable>: View {
    let accessibilityTitle: String
    @Binding var selection: Value
    let options: [SegmentedOption<Value>]

    var body: some View {
        SlidingPicker(selection: $selection, options: options, axis: .horizontal, shape: Capsule()) { option, selected, active in
            // 按 medium 字重预留宽度，选中加粗不挤压相邻项。
            Text(option.title)
                .font(.system(size: PageControl.fontSize, weight: .medium))
                .lineLimit(1)
                .hidden()
                .overlay {
                    Text(option.title)
                        .font(.system(size: PageControl.fontSize, weight: selected ? .medium : .regular))
                        .lineLimit(1)
                        .fixedSize()
                }
                .foregroundStyle(selected ? Color.primary : (active ? Color.primary.opacity(0.88) : Color.secondary))
                .padding(.horizontal, 11)
                .frame(height: PageControl.thumbHeight)
        }
        .padding(PageControl.thumbInset)
        .frame(height: PageControl.height)
        .background(PageControl.trackFill, in: Capsule())
        .overlay(Capsule().strokeBorder(PageControl.trackBorder, lineWidth: 0.5))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityTitle)
        .fixedSize()
    }
}

/// 页面栏下拉胶囊：保留原生 NSMenu 弹出交互，外框统一为 30pt 白色胶囊；激活筛选时叠加柔和语义底色。
struct PageMenuPill<Label: View, Content: View>: View {
    var activeTint: Color? = nil
    @ViewBuilder let label: () -> Label
    @ViewBuilder let content: () -> Content

    var body: some View {
        Menu {
            content()
        } label: {
            HStack(spacing: 6) {
                label()
                    .font(.system(size: PageControl.fontSize,
                                  weight: activeTint == nil ? .regular : .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(activeTint.map { $0.opacity(0.8) } ?? Color.secondary.opacity(0.75))
            }
            .foregroundStyle(Color.primary)
            .padding(.leading, 11)
            .padding(.trailing, 10)
            .frame(height: PageControl.height)
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(PagePillButtonStyle(activeTint: activeTint))
        .fixedSize()
    }
}

struct PagePillButtonStyle: ButtonStyle {
    let activeTint: Color?

    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration, activeTint: activeTint)
    }

    private struct BodyView: View {
        let configuration: Configuration
        let activeTint: Color?
        @State private var hovering = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let pressed = configuration.isPressed
            configuration.label
                .background {
                    ZStack {
                        Capsule().fill(PageControl.pillSurface)
                        if let activeTint {
                            Capsule().fill(activeTint.opacity(pressed ? 0.18 : (hovering ? 0.13 : 0.09)))
                        } else if pressed {
                            Capsule().fill(Color.primary.opacity(0.055))
                        } else if hovering {
                            Capsule().fill(Color.primary.opacity(0.025))
                        }
                    }
                    .shadow(color: PageControl.pillShadow,
                            radius: pressed ? 0.5 : 1.5, x: 0, y: pressed ? 0 : 0.5)
                }
                .overlay {
                    Capsule().strokeBorder(borderColor(pressed: pressed),
                                           lineWidth: activeTint == nil ? 0.5 : 0.75)
                }
                .scaleEffect(pressed ? 0.97 : 1.0)
                .animation(reduceMotion ? nil : .spring(response: 0.20, dampingFraction: 0.82), value: pressed)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: activeTint != nil)
                .onHover { hovering = $0 }
        }

        private func borderColor(pressed: Bool) -> Color {
            if let activeTint {
                return activeTint.opacity(pressed ? 0.52 : (hovering ? 0.42 : 0.28))
            }
            return (hovering || pressed) ? PageControl.pillBorderHover : PageControl.pillBorder
        }
    }
}

/// 页面栏右侧操作组之间的细分隔线。
struct PageActionDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.09))
            .frame(width: 1, height: 14)
    }
}

extension View {
    /// 切页和筛选本身会发起查询。只有尚未查询过的搜索词才需要额外刷新。
    func debouncedSearch(_ query: String, requested: @escaping @MainActor () -> String,
                         refresh: @escaping @MainActor () -> Void) -> some View {
        task(id: query) { @MainActor in
            guard query != requested() else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, query != requested() else { return }
            refresh()
        }
    }
}

/// 页面栏里的搜索框：与筛选胶囊同高（30pt）同圆角，聚焦时显示柔和的品牌色描边。
struct PageSearchField: View {
    @Binding var text: String
    let prompt: String

    @FocusState private var focused: Bool
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(focused ? Color.brand : Color.secondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .help(prompt)
                .font(.system(size: PageControl.fontSize))
                .focused($focused)
                .onExitCommand {
                    if !text.isEmpty { text = "" }
                    focused = false
                }
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help(L10n.text("清除搜索"))
                .transition(.scale(scale: 0.8).combined(with: .opacity))
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, text.isEmpty ? 10 : 8)
        .frame(height: PageControl.height)
        .background {
            Capsule()
                .fill(PageControl.pillSurface)
                .shadow(color: PageControl.pillShadow, radius: 1.5, x: 0, y: 0.5)
        }
        .overlay {
            Capsule()
                .strokeBorder(borderColor, lineWidth: focused ? 1.2 : 0.5)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: focused)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: text.isEmpty)
        .contentShape(Capsule())
        .onTapGesture { focused = true }
        .onHover { hovering = $0 }
    }

    private var borderColor: Color {
        if focused { return Color.brand.opacity(0.55) }
        return hovering ? PageControl.pillBorderHover : PageControl.pillBorder
    }
}

/// Token 的四个组成部分；构成条、趋势图和图例共用同一套名称与颜色。
enum TokenKind: String, CaseIterable, Identifiable {
    case cacheRead, input, cacheWrite, output

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cacheRead: L10n.text("缓存命中")
        case .input: L10n.text("非缓存输入")
        case .cacheWrite: L10n.text("缓存创建")
        case .output: L10n.text("输出")
        }
    }

    func tokens(in stats: UsageStore.ToolStats) -> Int64 {
        switch self {
        case .cacheRead: stats.cacheRead
        case .input: stats.input
        case .cacheWrite: stats.cacheWrite
        case .output: stats.output
        }
    }

    var color: Color {
        switch self {
        case .cacheRead: .indigo
        case .input: .blue
        case .cacheWrite: .orange
        case .output: .green
        }
    }
}

/// 卡片标题行：左标题，右侧放次要说明或操作。
struct CardHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.headline)
            Spacer(minLength: 8)
            trailing()
        }
    }
}

extension CardHeader where Trailing == EmptyView {
    init(title: String) { self.init(title: title) { EmptyView() } }
}

/// 指标块：小标题 + 大数字 + 一行说明，可在底部附加内容（如进度条）。
struct StatTile<Footer: View>: View {
    let title: String
    let value: String
    var caption: String?
    var tint: Color = .primary
    @ViewBuilder let footer: () -> Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 26, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            if let caption {
                Text(caption)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .help(caption)
            }
            footer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 14)
        .accessibilityElement(children: .combine)
    }
}

extension StatTile where Footer == EmptyView {
    init(title: String, value: String, caption: String? = nil, tint: Color = .primary) {
        self.init(title: title, value: value, caption: caption, tint: tint) { EmptyView() }
    }
}

/// 细进度条（0...1）：直接用 Shape 绘制填充，避免在长列表每行嵌套 GeometryReader 与隐式动画。
private struct MeterFillShape: Shape {
    var fraction: Double

    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let clamped = max(0, min(1, fraction))
        let width = rect.width * clamped
        guard width > 0, rect.height > 0 else { return Path() }
        return Capsule().path(in: CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height))
    }
}

struct MeterBar: View, Equatable {
    let fraction: Double
    var tint: Color = .green
    var height: CGFloat = 5

    var body: some View {
        Capsule()
            .fill(tint.opacity(0.15))
            .overlay {
                MeterFillShape(fraction: fraction)
                    .fill(tint)
            }
            .frame(height: height)
    }
}

/// 排行行：名称在左、数值在右，可选副行展示速度/延迟等元信息，底部一条按占比填充的细条。
struct ShareRow<Leading: View>: View {
    let fraction: Double
    let tint: Color
    let primary: String
    var secondary: String?
    var subtitle: String? = nil
    var subtitleLeadingInset: CGFloat = 16
    @ViewBuilder let leading: () -> Leading

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                leading()
                Spacer(minLength: 6)
                Text(primary)
                    .font(.callout.monospacedDigit())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if let secondary {
                    Text(secondary)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(minWidth: 54, alignment: .trailing)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, subtitleLeadingInset)
            }
            MeterBar(fraction: fraction, tint: tint, height: 3)
        }
        .padding(.vertical, 5)
    }
}

private struct UnitYiKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// 设置项「大数以亿显示」；由 RootView 注入，页面不再各自读 settings 字典。
    var unitYi: Bool {
        get { self[UnitYiKey.self] }
        set { self[UnitYiKey.self] = newValue }
    }
}

private struct HoverHighlight: ViewModifier {
    @State private var hovering = false
    @State private var tokenBox = HoverTokenBox()

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .background(hovering ? Color.primary.opacity(0.05) : .clear)
            .onHover { active in
                if active {
                    guard !ScrollActivity.shared.isScrolling else { return }
                    if !hovering { hovering = true }
                    tokenBox.setActive(true) { hovering = false }
                } else {
                    tokenBox.unregister()
                    if hovering { hovering = false }
                }
            }
            .onDisappear {
                tokenBox.unregister()
                if hovering { hovering = false }
            }
    }
}

extension View {
    /// 可点按行的悬停反馈。
    func hoverHighlight() -> some View { modifier(HoverHighlight()) }
}

/// 状态胶囊：文字 + 同色浅底。
struct Pill: View {
    let text: String
    var tint: Color = .secondary

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .foregroundStyle(tint)
            .background(tint.opacity(0.14), in: Capsule())
    }
}

/// 可选中的筛选胶囊。
struct FilterChip<Label: View>: View {
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) { label() }
                .font(.callout)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .foregroundStyle(selected ? Color.brand : Color.secondary)
                .fontWeight(selected ? .semibold : .regular)
                .background(selected ? Color.brand.opacity(0.14) : .clear, in: Capsule())
                .overlay(Capsule().strokeBorder(selected ? .clear : Color.primary.opacity(0.1)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 配额占用的颜色：充足绿、偏紧橙、告急红；没有数据时为灰。
func quotaColor(_ percent: Double?) -> Color {
    guard percent != nil else { return .secondary }
    switch MenuBarFmt.quotaUrgency(percent) {
    case "quota_crit": return .red
    case "quota_warn": return .orange
    default: return .green
    }
}

/// 订阅账号的代表色：有对应 Agent 的沿用 Agent 颜色。
func providerColor(_ provider: SubscriptionProvider) -> Color {
    MenuBarFmt.toolHex[provider.rawValue] == nil ? Color.brand : toolColor(provider.rawValue)
}
