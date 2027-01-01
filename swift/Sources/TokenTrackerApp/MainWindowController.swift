//
//  MainWindowController.swift
//  TokenTrackerApp
//
//  主面板窗口：红绿灯 + 原生阴影；关闭（红灯/⌘W）只隐藏不退出，
//  从状态栏随时唤回。无 Dock 图标（主面板打开时临时出现）。
//

import AppKit
import SwiftUI

@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let appState: AppState

    init(appState: AppState) {
        self.appState = appState
        super.init()
    }

    func show() {
        _ = ScrollActivity.shared
        log2("MainWindowController.show: window=\(window == nil ? "新建" : "唤回")")
        if window == nil {
            let narrow = ProcessInfo.processInfo.environment["TT_UI_PREVIEW_NARROW"] == "1"
            let size = NSSize(width: narrow ? 820 : 1080, height: narrow ? 520 : 720)
            let hosting = Self.contentController(rootView: RootView(state: appState).appLanguage(), size: size)
            // 标题固定为 TokenTracker，只用于调度中心和辅助功能，顶栏里不显示
            let window = TitlelessWindow(contentViewController: hosting)
            window.title = "TokenTracker"
            window.setContentSize(size)
            window.minSize = NSSize(width: 820, height: 520)
            window.styleMask.formUnion([.miniaturizable, .resizable, .fullSizeContentView])
            window.toolbarStyle = .unified
            // 标题栏透明、不画分隔线：工具栏、页面栏和内容是同一块背景
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.backgroundColor = .windowCanvas
            window.isReleasedWhenClosed = false     // 关闭只隐藏
            window.isRestorable = false             // 启动显示由 AppLaunchPolicy 管理
            window.delegate = self
            self.window = window
        }
        NSApp.setActivationPolicy(.regular)         // 主面板打开时临时出现 Dock 图标
        NSApp.activate(ignoringOtherApps: true)
        if window?.isVisible == false { window?.center() }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        // 不让页面栏里的搜索框一打开就抢焦点、亮起蓝框
        DispatchQueue.main.async { [weak self] in self?.window?.makeFirstResponder(nil) }
        log2("MainWindowController.show: done, visible=\(window?.isVisible == true)")
    }

    static func contentController<Content: View>(
        rootView: Content, size: NSSize,
        macOSMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    ) -> NSViewController {
        if macOSMajorVersion == 15 {
            let view = SequoiaHostingView(rootView: rootView)
            view.sceneBridgingOptions = [.toolbars]
            // 保留根视图最小高度和工具栏的安全区，避免窄窗口中导航覆盖筛选栏。
            view.sizingOptions = [.minSize]
            view.setFrameSize(size)
            let controller = NSViewController()
            controller.view = view
            return controller
        }
        let hosting = NSHostingController(rootView: rootView)
        hosting.sceneBridgingOptions = [.toolbars]
        return hosting
    }

    private func log2(_ message: String) {
        AppLog.write(message)
    }

    func hide() {
        window?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }

    // NSWindowDelegate：红点关闭 → 只隐藏不退出
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hide()
        return false
    }
}

/// macOS 15 上 SwiftUI 取消异步渲染时，可能在布局或约束更新期间再次请求约束。
/// 同一轮不断重入会触发 NSWindow 的更新次数上限。保留工具栏和内容区正常的
/// 多轮测量，只将连续超额的请求合并到下一轮主队列。清除标记始终同步执行。
private final class SequoiaHostingView<Content: View>: NSHostingView<Content> {
    private var requestsThisTurn = 0
    private var needsAnotherPass = false

    override var needsUpdateConstraints: Bool {
        get { super.needsUpdateConstraints }
        set {
            guard newValue, let window else {
                super.needsUpdateConstraints = newValue
                return
            }
            // 真机首屏和窗口缩放可能连续测量近十次，远低于失控时的百余次。
            if requestsThisTurn >= 12 {
                needsAnotherPass = true
                return
            }
            requestsThisTurn += 1
            if requestsThisTurn == 1 {
                scheduleReset(for: ObjectIdentifier(window))
            }
            super.needsUpdateConstraints = true
        }
    }

    private func scheduleReset(for windowID: ObjectIdentifier) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.requestsThisTurn = 0
            guard self.needsAnotherPass else { return }
            self.needsAnotherPass = false
            if let window = self.window, ObjectIdentifier(window) == windowID, !self.needsUpdateConstraints {
                self.needsUpdateConstraints = true
            }
        }
    }
}

/// 顶栏中间是导航标签，标题文字不画出来。SwiftUI 的标题桥接会反复把可见性改回去，
/// 所以在窗口这一层固定为隐藏；标题本身仍然保留（调度中心、辅助功能要用）。
private final class TitlelessWindow: NSWindow {
    override var titleVisibility: NSWindow.TitleVisibility {
        get { .hidden }
        set { super.titleVisibility = .hidden }
    }
}
