//
//  AppDelegate.swift
//  TokenTrackerApp
//
//  组装应用：AppState（数据 + 调度）→ StatusItemController（状态栏）→
//  MainWindowController（主面板）。5s 轮询驱动状态栏渲染/自愈。
//

import AppKit
import SwiftUI
import TokenTrackerCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let appState = AppState()
    private var statusItem: StatusItemController?
    private var notchHUD: NotchHUDController?
    private var taskWindows: TaskReminderWindowController?
    private var mainWindow: MainWindowController?
    private var tickTimer: Timer?
    private var wasScanning = false
    private var languageObserver: NSObjectProtocol?
    private var windowObserver: NSObjectProtocol?
    private var menuObserver: NSObjectProtocol?
    private var menuCompositionObserver: NSObjectProtocol?
    private var menuLocalizationPending = false

    private func dbg(_ message: String) {
        // 诊断输出（TT_DEBUG_TITLE=1 时生效；.app 场景 stderr 不可见，只用于排障）
        guard ProcessInfo.processInfo.environment["TT_DEBUG_TITLE"] == "1" else { return }
        FileHandle.standardError.write(Data("[tt] \(message)\n".utf8))
    }

    // MainWindowController owns launch/reopen presentation. In a Settings-only
    // SwiftUI scene, AppKit's default window creation/restoration can otherwise
    // bring back Settings alongside the dashboard (or during a login launch).
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }

    func applicationShouldRestoreApplicationState(_ app: NSApplication, coder: NSCoder) -> Bool { false }

    func applicationShouldSaveApplicationState(_ app: NSApplication, coder: NSCoder) -> Bool { false }

    func applicationShouldRestoreSecureApplicationState(_ app: NSApplication, coder: NSCoder) -> Bool { false }

    func applicationShouldSaveSecureApplicationState(_ app: NSApplication, coder: NSCoder) -> Bool { false }

    func applicationDidFinishLaunching(_: Notification) {
        let showOnLaunch = AppLaunchPolicy.showsMainWindow(for: NSAppleEventManager.shared().currentAppleEvent)
        dbg("AppDelegate.start")
        if ProcessInfo.processInfo.environment["TT_UI_PREVIEW"] == "1", ProcessInfo.processInfo.environment["TT_UI_PREVIEW_DARK"] == "1" { NSApp.appearance = NSAppearance(named:.darkAqua) }
        NSApp.setActivationPolicy(.accessory)   // 无 Dock 图标

        let bar = StatusItemController(appState: appState)
        bar.onOpenMain = { [weak self] in self?.showMainPanel() }
        bar.onOpenSettings = { [weak self] in self?.openSettings() }
        bar.onQuit = { NSApp.terminate(nil) }
        bar.onOpenSession = { [weak self] tool, session in
            self?.showMainPanel()
            self?.appState.showInsightSession(tool: tool, sessionID: session)
        }
        bar.onOpenAccounts = { [weak self] in
            self?.showMainPanel()
            self?.appState.selection = .accounts
        }
        bar.onOpenAccount = { [weak self] accountID in
            self?.showMainPanel()
            self?.appState.accountFocus = accountID
            self?.appState.selection = .accounts
        }
        bar.install()
        statusItem = bar
        let hud = NotchHUDController(state: appState)
        hud.onOpenMain = { [weak self] in self?.showMainPanel() }
        hud.start()
        notchHUD = hud
        NotificationRouter.shared.start()
        let tasks = TaskReminderModel.shared
        let taskWindows = TaskReminderWindowController(model: tasks, hud: hud)
        taskWindows.start()
        self.taskWindows = taskWindows
        bar.onOpenTasks = { [weak taskWindows] in taskWindows?.showList() }
        tasks.start()
        dbg("statusItem installed")

        mainWindow = MainWindowController(appState: appState)
        // 预览验收：自动弹出菜单栏速览面板（状态栏图标不在应用窗口里，无法从外部点到）
        if ProcessInfo.processInfo.environment["TT_UI_PREVIEW"] == "1",
           ProcessInfo.processInfo.environment["TT_UI_TEST_SHOW_PANEL"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak bar] in bar?.showPanel() }
        }
        if ProcessInfo.processInfo.environment["TT_UI_TEST_SHOW_MAIN"] == "1" {
            // 验收截图：TT_UI_TEST_PAGE 指定页面（导航项 rawValue 或 settings），
            // TT_UI_TEST_SETTINGS_TAB 指定设置分类
            let env = ProcessInfo.processInfo.environment
            if env["TT_UI_TEST_PAGE"] == "settings" {
                appState.selection = .settings
            } else {
                appState.selection = env["TT_UI_TEST_PAGE"].flatMap(SidebarNavigationItem.init(rawValue:))?.selection
                    ?? .activity
            }
            if let rawRange = env["TT_UI_TEST_RANGE"], UsageStore.supportedRanges.contains(rawRange) {
                appState.range = rawRange
            }
            if let rawTab = env["TT_UI_TEST_SETTINGS_TAB"], !rawTab.isEmpty {
                let tab = SettingsTab.resolve(rawTab)
                UserDefaults.standard.set(tab.rawValue, forKey: SettingsTab.storageKey)
            }
            DispatchQueue.main.async { [weak self] in self?.showMainPanel() }
            // TT_UI_TEST_SESSION=tool|sessionID 直接下钻会话详情，TT_UI_TEST_SESSION_TAB 指定分页
            if let target = env["TT_UI_TEST_SESSION"], let bar = target.firstIndex(of: "|") {
                let tool = String(target[..<bar]), sid = String(target[target.index(after: bar)...])
                let tab = env["TT_UI_TEST_SESSION_TAB"] ?? "overview"
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                    self?.appState.showInsightSession(tool: tool, sessionID: sid, tab: tab)
                }
            }
        }
        appState.insights.onInspect = { [weak self] in self?.appState.selection = .usage; self?.appState.usageTab = .projects; self?.showMainPanel() }
        appState.insights.onSession = { [weak self] tool,session in self?.appState.showInsightSession(tool:tool,sessionID:session) }
        appState.insights.onNavigate = { [weak self] project in
            self?.appState.insights.query.projectID = project
            self?.appState.selection = .usage
            self?.appState.usageTab = .projects
            self?.showMainPanel()
        }
        appState.start()
        dbg("appState started")

        // 5s 一件事：渲染 / 动画启停 / 自愈 / 轻推（对齐 menubar.py tt_loop）
        tickTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.appState.scanning && !self.wasScanning {
                    self.statusItem?.noteScanningStarted()
                }
                self.wasScanning = self.appState.scanning
                self.statusItem?.tickMain()
                TaskReminderModel.shared.maintainHistory()
            }
        }

        _ = LanguageManager.shared
        languageObserver = NotificationCenter.default.addObserver(forName: .appLanguageChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.statusItem?.languageDidChange()
                self?.installFileMenu()
                self?.localizeStandardMenus()
            }
        }
        windowObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleMenuLocalization() }
        }
        menuObserver = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleMenuLocalization() }
        }
        menuCompositionObserver = NotificationCenter.default.addObserver(forName: NSMenu.didAddItemNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleMenuLocalization() }
        }
        installFileMenu()
        localizeStandardMenus()   // ⌘W 关闭主面板（只隐藏）
        let hudPreview = ProcessInfo.processInfo.environment["TT_UI_PREVIEW"] == "1"
            && ProcessInfo.processInfo.environment["TT_UI_TEST_HUD_ONLY"] == "1"
        if showOnLaunch && !hudPreview {
            DispatchQueue.main.async { [weak self] in self?.showMainPanel() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if ProcessInfo.processInfo.environment["TT_UI_PREVIEW"] == "1",
           ProcessInfo.processInfo.environment["TT_UI_TEST_HUD_ONLY"] == "1" { return false }
        showMainPanel()
        return false
    }

    func applicationWillTerminate(_: Notification) {
        taskWindows?.close()
        TaskReminderModel.shared.stop()
        notchHUD?.stop()
        appState.scheduler.stop()
    }

    private func showMainPanel() {
        mainWindow?.show()
    }

    func openSettings() {
        showMainPanel()
        appState.selection = .settings
    }


    private func scheduleMenuLocalization() {
        guard !menuLocalizationPending else { return }
        menuLocalizationPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.menuLocalizationPending = false
            self.installFileMenu()
            self.localizeStandardMenus()
        }
    }

    private func localizeStandardMenus() {
        let actions: [String: String] = [
            "undo:": "撤销", "redo:": "重做", "cut:": "剪切", "copy:": "拷贝",
            "paste:": "粘贴", "delete:": "删除", "pasteAsPlainText:": "粘贴并匹配样式", "selectAll:": "全选",
            "performMiniaturize:": "最小化", "performZoom:": "缩放", "toggleFullScreen:": "切换全屏",
            "hide:": "隐藏 TokenTracker", "hideOtherApplications:": "隐藏其他", "unhideAllApplications:": "全部显示",
            "terminate:": "退出 TokenTracker", "orderFrontStandardAboutPanel:": "关于 TokenTracker",
            "showSettingsWindow:": "设置…", "showPreferencesWindow:": "设置…"
        ]
        let headings = ["编辑": "Edit", "显示": "View", "窗口": "Window", "帮助": "Help", "服务": "Services"]
        func update(_ menu: NSMenu) {
            for item in menu.items {
                if let action = item.action, let key = actions[NSStringFromSelector(action)] {
                    item.title = L10n.label(key)
                } else if let key = headings.first(where: { $0.key == item.title || $0.value == item.title })?.key {
                    item.title = L10n.label(key)
                }
                if let submenu = item.submenu {
                    submenu.title = item.title
                    update(submenu)
                }
            }
        }
        if let menu = NSApp.mainMenu { update(menu) }
    }

    /// 文件菜单提供 ⌘W（关闭主面板 = 隐藏）。
    private func installFileMenu() {
        guard let mainMenu = NSApp.mainMenu else { return }
        if let existing = mainMenu.items.first(where: { $0.identifier?.rawValue == "tt.file" }) {
            existing.title = L10n.text("文件")
            existing.submenu?.items.first?.title = L10n.text("关闭")
            return
        }
        let fileMenu = NSMenu(title: L10n.text("文件"))
        let closeItem = NSMenuItem(title: L10n.text("关闭"), action: #selector(NSWindow.performClose(_:)),
                                   keyEquivalent: "w")
        fileMenu.addItem(closeItem)
        let fileMenuItem = NSMenuItem(title: L10n.text("文件"), action: nil, keyEquivalent: "")
        fileMenuItem.identifier = NSUserInterfaceItemIdentifier("tt.file")
        fileMenuItem.submenu = fileMenu
        mainMenu.insertItem(fileMenuItem, at: 1)
    }
}
