//
//  AppState.swift
//  TokenTrackerApp
//
//  应用状态：持有只读 store（UI 查询）与写 store（ScanScheduler），
//  驱动 5s 轮询（扫描状态 + 设置热生效）与 60s 数据刷新。
//  对齐 Python 版数据流：menubar 轮询 /api/scan/status、60s 拉统计与配额。
//

import AppKit
import Observation
import Foundation
import TokenTrackerCore

/// 主窗口导航
enum NavSelection: Hashable {
    case overview, usage, ports, activity, reports, accounts, sessions, settings
}

/// 主窗口里的下钻页（代替原来的独立详情窗口）
enum DetailRoute: Equatable {
    /// 当前选中的会话（selectedSessionID）
    case session
    /// Agent 活动的完整分页明细（可带预选类型与搜索词）
    case activity(kind: ActivityKind? = nil, query: String? = nil)
}

/// 「项目」页的两个标签
enum UsageTab: String, CaseIterable, Identifiable {
    case projects, models
    var id: String { rawValue }
}

@MainActor
@Observable
final class AppState {
    // 状态栏数据
    var today: MenuBarToday?
    var quotaEntries: [MenuBarQuotaEntry] = []
    private(set) var quotas = QuotaPresentation(cards: [])
    var subscriptionCards: [SubscriptionCard] {
        get { quotas.cards }
        set { quotas = QuotaPresentation(cards: newValue) }
    }
    private(set) var subscriptionRefreshing = false
    /// 进行中的订阅登录（设置页弹窗）
    private(set) var subscriptionLogin: SubscriptionLoginState?
    private var subscriptionNoticeTemplate: L10n.Template?
    var subscriptionNotice: String? { subscriptionNoticeTemplate.map(L10n.text) }
    private(set) var cloudSyncRemoteUsage: [CloudUsageDay] = []
    var scanning = false
    var lastScan: ScanSchedulerStatus.Last?

    // 主面板数据
    var selection: NavSelection = .overview {
        didSet { if selection != oldValue { detail = nil } }
    }
    /// 非 nil 时详情区显示下钻页，工具栏出现返回
    var detail: DetailRoute? {
        didSet {
            if detail != .session {
                detailSessionOrder = nil
                directSession = nil
            }
        }
    }
    /// 上传记录面板（附着在主窗口上）
    var showingPublishHistory = false
    var usageTab = UsageTab.projects

    /// 项目子标签只在项目页参与路由。一次操作同时切换页面和标签时只刷新一次。
    struct Page: Equatable {
        let selection: NavSelection
        let tab: UsageTab?
    }
    var page: Page { Page(selection: selection, tab: selection == .usage ? usageTab : nil) }
    @ObservationIgnored private var refreshedPage: Page?
    /// 账号页当前选中的账号；从概览或状态栏面板点配额行时带过来
    var accountFocus: String?
    // 全局范围：时间 + Agent。概览、用量、活动共用，切页保留。
    var range = "week" {
        didSet {
            guard range != oldValue else { return }
            persistScope()
            refreshVisibleData(scopeOnly: true)
        }
    }
    /// nil = 全部 Agent
    var agentFilter: String? {
        didSet {
            guard agentFilter != oldValue else { return }
            persistScope()
            refreshVisibleData(scopeOnly: true)
        }
    }
    var statRows: [UsageStore.ToolStats] = []
    var statTotal = UsageStore.ToolStats()
    var statSummary = UsageStore.TimeSummary(unallocatedTokens: 0, unallocatedCost: 0,
                                                        unallocatedEvents: 0, estimatedTokens: 0)
    var dailyRows: [UsageStore.DailyRow] = []
    /// 仅在 range == "day" 时填充：昨日截至当前相同时刻的可计数总 Token，用于概览今日脉冲对比。
    var yesterdaySameTimeTokens: Int64?
    let heatmap: UsageHeatmapModel
    private(set) var dataLoading = false
    private(set) var loadedOverviewScope: UsageDisplayScope?
    private(set) var loadedSessionScope: UsageDisplayScope?
    var loadedRange: String? { loadedOverviewScope?.range }
    var loadedAgentFilter: String? { loadedOverviewScope?.tool }
    var overviewScope: UsageDisplayScope {
        loadedOverviewScope ?? UsageDisplayScope(range: range, tool: agentFilter, search: "")
    }
    var sessionScope: UsageDisplayScope {
        loadedSessionScope ?? UsageDisplayScope(range: range, tool: agentFilter, search: sessionSearch)
    }
    private var dataErrorTemplate: L10n.Template?
    var dataError: String? { dataErrorTemplate.map(L10n.text) }
    var modelRows: [UsageStore.ModelRow] = [] {
        didSet { modelSummary = ModelSummary(rows: modelRows) }
    }
    private(set) var modelSummary = ModelSummary(rows: [])
    var sessionRows: [UsageStore.SessionRow] = [] {
        didSet { sessionKeys = sessionRows.map(\.sessionKey) }
    }
    private var sessionKeys: [String] = []
    private let sessionList = SessionListCache()
    /// 实时探测到的正在进行或刚刚活跃的会话（轻量尾部读取 + FSEvents/Hook 唤醒，不写库）
    var liveSessions: [LiveSessionSnapshot] = []
    /// 菜单栏速览面板当前是否展开；打开时同样允许实时会话探测并立即刷新一次。
    var isMenuBarPanelOpen = false {
        didSet {
            if isMenuBarPanelOpen && !oldValue {
                pollLiveSessions(force: true)
            }
        }
    }
    var sessionSearch = ""
    @ObservationIgnored private(set) var requestedSessionSearch = ""
    /// 表格选中行；详情面板跟着它走，所以放在 AppState 而不是视图 @State
    var selectedSessionID: String?
    /// 会话详情当前分页（overview / conversation / timeline）；翻看上一个/下一个会话时保持不变
    var sessionDetailTab = "overview"
    let activityPage = ActivityPageState()
    var detectInfo: [String: DetectInfo] = [:]
    var todayByTool: [String: Int64] = [:]   // 侧栏今日量（按工具）
    /// 今天 0–23 时各小时的 Token（速览面板的迷你柱；不随所选范围变化）
    var todayHours: [Double] = Array(repeating: 0, count: 24)
    /// 今天最近活动的几个会话（速览面板）
    var recentSessions: [UsageStore.SessionRow] = []
    var updateInfo: UpdateInfo?              // 更新检查（缓存 24h）
    var updatedAt: Date?
    private(set) var priceSyncState = "never"
    private(set) var priceSyncMessage = ""
    private(set) var priceSyncLastSuccessAtMs: Int64 = 0
    private(set) var priceSyncRunning = false

    /// Codex 多账号切换（账号页管理区）；状态与读写都在这个模型里
    let codex: CodexAccountsModel

    // 公开统计上报（设置页 + 独立记录窗口）
    var publishState = PublishState()
    var publishHistory: [PublishAttempt] = []
    private(set) var publishFailed = false
    var publishBusy = false
    private var publishNotice: L10n.Template?
    var publishMessage: String? { publishNotice.map(L10n.text) }
    var publishTokenConfigured = false

    // 设置（effective = 默认值 + 校验后的已存值）
    var settings: [String: Any] = [:]

    /// 会话列表查询上限（顶栏计数要据此区分「共 N 个」和「最近 N 个」）
    nonisolated static let sessionLimit = 300

    /// 自动扫描/刷新节奏（秒）；设置键 scan_interval，默认 60
    var scanIntervalSeconds: Int {
        prefs.scanInterval
    }

    let insights: InsightsModel
    /// 端口页与状态栏面板共用
    let ports: PortsModel
    let readStore: UsageStore
    let settingsStore: SettingsStore
    let cloud: CloudAccountModel
    let scanRoots: ScanRoots
    let priceCatalogPath: String
    @ObservationIgnored private(set) var scheduler: ScanScheduler!

    @ObservationIgnored private var dataGeneration = 0
    @ObservationIgnored private var dataCancellation: ExportCancellation?
    private let queryLoader: OverviewQueryLoader
    @ObservationIgnored private var cachedScopeVersion: Int64?
    @ObservationIgnored private var cachedScopeZone: String?
    @ObservationIgnored private var cachedScopeHour: Date?
    @ObservationIgnored private var cachedScopes: [OverviewQueryLoader.ScopeKey: OverviewQueryLoader.ScopeSnapshot] = [:]
    @ObservationIgnored private var sessionsGeneration = 0
    private static let localQuotaKey = "tt.claudeLocalQuota"
    @ObservationIgnored private var serviceCards: [SubscriptionCard] = []
    @ObservationIgnored private var localQuota: SubscriptionCard?
    @ObservationIgnored private var localRead: Task<Void, Never>?
    var claudeLocalQuotaEnabled = false {
        didSet {
            guard oldValue != claudeLocalQuotaEnabled else { return }
            if !isPreview { UserDefaults.standard.set(claudeLocalQuotaEnabled, forKey: Self.localQuotaKey) }
            refreshLocalQuota()
        }
    }
    @ObservationIgnored private var quotaBusy = false
    @ObservationIgnored private var quotaPending = false
    /// 订阅查询（预览模式为 nil，改用虚构卡片）
    private let subscriptionService: SubscriptionService?
    private let quotaQueue = DispatchQueue(label: "tokentracker.quotas")
    private let detailQueue = DispatchQueue(label: "tokentracker.details")
    private let queryQueue = DispatchQueue(label: "tokentracker.query")
    /// 上报独占一条队列：网络最长阻塞 12 秒，不能占着查询队列。
    private let publishQueue = DispatchQueue(label: "tokentracker.publish")
    /// 5s 轮询文件变更检测队列：不在主线程读磁盘或解码 JSON。
    private let pollQueue = DispatchQueue(label: "tokentracker.poll", qos: .utility)
    /// 2s 实时会话尾部探测队列（只读最近活跃文件）。
    private let liveQueue = DispatchQueue(label: "tokentracker.live", qos: .utility)
    private let isPreview = ProcessInfo.processInfo.environment["TT_UI_PREVIEW"] == "1"
    private let publishTokenStore: KeychainPublishTokenStore
    private let publishHistoryStore: PublishHistoryStore
    private let publisher: PublicStatsPublisher
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var liveTimer: Timer?
    @ObservationIgnored private var refreshTimer: Timer?
    @ObservationIgnored private var priceSyncTimer: Timer?
    @ObservationIgnored private var priceSyncTask: Task<Void, Never>?
    @ObservationIgnored private var liveWatcher: LiveDirectoryWatcher?
    @ObservationIgnored private var hookScanWorkItem: DispatchWorkItem?
    @ObservationIgnored private var pendingHookScanTools: Set<String> = []
    @ObservationIgnored private var terminateObserver: NSObjectProtocol?
    @ObservationIgnored private var settingsFingerprint: String = ""
    @ObservationIgnored private var pollInFlight = false
    @ObservationIgnored private var liveInFlight = false
    @ObservationIgnored private var previousLiveInProgressIDs: Set<String> = []
    private let pollStateBox = PollFileStateBox()

    /// 数值刷新闪光（状态栏动画）；由 StatusItemController 消费。
    var onTokensChanged: (() -> Void)?
    var sessionSortOrder = [KeyPathComparator(\SessionListRow.sortTime, order: .reverse)]
    var showingRemovedSessions = false
    private(set) var removedSessionIDs: Set<String> = []
    private static let removedKey = "tt.sessions.removed"
    private var detailSessionOrder: [String]?
    // 实时卡片或项目下钻的会话可能不在当前搜索结果中。只在详情打开时保留该行元数据。
    private var directSession: UsageStore.SessionRow?
    private var sessionDay = UIFormat.todayString

    func setSessionRemoved(_ id: String, _ removed: Bool) {
        if removed { removedSessionIDs.insert(id) } else { removedSessionIDs.remove(id) }
        if !isPreview, let data = try? JSONEncoder().encode(removedSessionIDs) {
            UserDefaults.standard.set(data, forKey: Self.removedKey)
        }
        selectedSessionID = nil
    }

    var sessionListContent: SessionListContent {
        sessionList.content(sessionRows, cloud: cloudSyncRemoteUsage, scope: sessionScope,
                            removedIDs: removedSessionIDs, removed: showingRemovedSessions,
                            sortedBy: sessionSortOrder, today: sessionDay)
    }

    var visibleSessionRows: [SessionRowModel] { sessionListContent.local }

    var selectedSession: SessionRowModel? {
        guard let id = selectedSessionID else { return nil }
        if let index = sessionKeys.firstIndex(of: id) {
            return SessionRowModel(row: sessionRows[index], today: sessionDay)
        }
        guard let directSession, directSession.sessionKey == id else { return nil }
        return SessionRowModel(row: directSession, today: sessionDay)
    }

    /// 双击 / 回车 / ⌘I / 右键「查看详情」：在主窗口里下钻到会话详情
    func showSessionDetail(tab: String = "overview", visibleIDs: [String]? = nil) {
        guard let id = selectedSessionID else { return }
        directSession = visibleIDs == nil ? sessionKeys.firstIndex(of: id).map { sessionRows[$0] } : nil
        detailSessionOrder = visibleIDs
        sessionDetailTab = tab
        detail = .session
    }
    func showActivityDetail(kind: ActivityKind? = nil, query: String? = nil) {
        detail = .activity(kind: kind, query: query)
    }
    func showPublishHistory() { showingPublishHistory = true }
    func closeDetail() { detail = nil }

    // 从列表进入时沿用当时的排序和分组，刷新后跳过不再存在的行。
    private func adjacentSession(by offset: Int) -> String? {
        guard let current = selectedSessionID else { return nil }
        let keys = sessionKeys, removed = removedSessionIDs
        let ids: [String]
        if let order = detailSessionOrder {
            let available = Set(keys), trash = showingRemovedSessions
            ids = order.filter { available.contains($0) && removed.contains($0) == trash }
        } else {
            ids = removed.isEmpty ? keys : keys.filter { !removed.contains($0) }
        }
        guard let index = ids.firstIndex(of: current), ids.indices.contains(index + offset) else { return nil }
        return ids[index + offset]
    }

    func stepSession(by offset: Int) {
        if let id = adjacentSession(by: offset) { selectedSessionID = id }
    }

    func canStepSession(by offset: Int) -> Bool { adjacentSession(by: offset) != nil }

    /// 用量库打开失败的提示文案（独立出来便于测试）。
    nonisolated static func storeFailureMessage(_ error: Error, path: String) -> (title: String, detail: String) {
        if case let UsageStoreError.newerSchema(found, supported) = error {
            return (L10n.text("用量数据库来自更新版本的 TokenTracker"),
                    L10n.text("数据库版本 \(found) 高于当前版本支持的 \(supported)。请安装最新版 TokenTracker；为避免损坏数据，当前版本不会读写它。\n\n\(path)"))
        }
        return (L10n.text("无法打开用量数据库"),
                L10n.text("请检查磁盘空间与文件权限后重新启动 TokenTracker。\n\n\(path)\n\(String(describing: error))"))
    }

    private static func terminateForUnopenableStore(_ error: Error, path: String) -> Never {
        let message = storeFailureMessage(error, path: path)
        FileHandle.standardError.write(Data("TokenTracker: \(message.title): \(error)\n".utf8))
        if NSApp != nil, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            NSApp.setActivationPolicy(.accessory)
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = message.title
            alert.informativeText = message.detail
            alert.addButton(withTitle: L10n.text("退出"))
            alert.addButton(withTitle: L10n.text("在 Finder 中显示"))
            if alert.runModal() == .alertSecondButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
        }
        exit(1)
    }

    init(dbPath: String? = nil) {
        let env = ProcessInfo.processInfo.environment
        let preview = env["TT_UI_PREVIEW"] == "1"
        let home = NSHomeDirectory() + "/.tokentracker"
        let requested = dbPath ?? env["TOKENTRACKER_DB"]
        let path = preview
            ? CloudLocalFiles.previewDatabase(requested: requested, productionHome: home)
            : (requested ?? home + "/usage.db")
        do {
            readStore = try UsageStore(path: path)
        } catch {
            // 打不开用量库（更高版本写入、磁盘已满、文件损坏……）时说明原因后退出，
            // 不静默崩溃，也不尝试改动库文件。
            Self.terminateForUnopenableStore(error, path: path)
        }
        queryLoader = OverviewQueryLoader(path: path)
        insights = InsightsModel(path: path)
        heatmap = UsageHeatmapModel(path: path)
        if !preview, let data = UserDefaults.standard.data(forKey: Self.removedKey) {
            removedSessionIDs = (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? []
        }
        claudeLocalQuotaEnabled = !preview && UserDefaults.standard.bool(forKey: Self.localQuotaKey)
        let previewHome = (path as NSString).deletingLastPathComponent
        priceCatalogPath = env["TOKENTRACKER_PRICES"]
            ?? (preview ? previewHome + "/prices.json" : PriceCatalogStore.sharedPath)
        // A development run can isolate preferences (e.g. disable publishing)
        // while still using the real usage database and normal official login.
        let settingsStore = SettingsStore(path: env["TOKENTRACKER_SETTINGS"]
            ?? (preview ? previewHome + "/settings.json" : nil))
        let files = CloudLocalFiles(directory: preview || requested != nil ? previewHome : home,
                                    development: !preview && Bundle.main.bundleIdentifier != "com.tokentracker.desktop.v2",
                                    databasePath: path)
        let configuration = CloudSyncConfiguration.current
        // Preview builds use simulated mail and a loopback Worker only.
        let client = CloudSyncClient(configuration: preview && configuration.baseURL?.host() != "127.0.0.1"
                                     ? .init() : configuration)
        cloud = CloudAccountModel(path: path, store: CloudAccountStore(path: files.sessionPath),
                                  client: client, deviceID: files.deviceID)
        let tokenStore = KeychainPublishTokenStore()
        let historyStore = PublishHistoryStore(path: preview ? previewHome + "/publish_history.json" : NSHomeDirectory() + "/.tokentracker/publish_history.json")
        self.settingsStore = settingsStore
        ports = PortsModel(path: path, settings: settingsStore)
        publishTokenStore = tokenStore
        publishHistoryStore = historyStore
        publisher = PublicStatsPublisher(settings: settingsStore, tokens: tokenStore,
                                         history: historyStore)
        scanRoots = preview ? ScanRoots(environment: [:], home: previewHome) : ScanRoots()
        codex = CodexAccountsModel(switcher: preview
            ? CodexAccountSwitcher(ctx: BillingContext(home: previewHome, env: ["CODEX_HOME": previewHome + "/.codex"]))
            : CodexAccountSwitcher())
        subscriptionService = preview ? nil : SubscriptionService()
        if preview {
            if env["TT_UI_TEST_LIVE"] == "1", env["TOKENTRACKER_DB"] != nil {
                // Preview fixtures live beside the isolated database, independent of user log paths.
                let roots = ScanRoots(environment: [:], home: previewHome + "/live-fixtures")
                liveSessions = LiveSessionProbe.probe(roots: roots)
            }
            publishSubscriptions(SubscriptionCard.previewCards())
        }
        settings = settingsStore.effective()
        settingsFingerprint = Self.fingerprint(settings)
        let priceStatus = PriceCatalogDocument.load(from: priceCatalogPath)
        priceSyncState = priceStatus.syncStatus
        priceSyncMessage = priceStatus.syncMessage
        priceSyncLastSuccessAtMs = priceStatus.lastSuccessAtMs
        publishState = PublishState.load(path: isPreview ? (readStore.path as NSString).deletingLastPathComponent + "/publish_state.json" : NSHomeDirectory() + "/.tokentracker/publish_state.json")
        publishHistory = historyStore.load()
        let handle = prefs.publishHandle
        publishTokenConfigured = !preview && tokenStore.read(handle: handle) != nil
        cloud.readSettings = { [weak self] in self?.cloudSettingsSnapshot ?? .init() }
        cloud.applySettings = { [weak self] in self?.applyCloudSettings($0) ?? false }
        cloud.showUsage = { [weak self] rows in
            guard let self, self.cloudSyncRemoteUsage != rows else { return }
            self.sessionList.clearSummaries()
            self.cloudSyncRemoteUsage = rows
        }
        codex.onActiveChanged = { [weak self] active in
            guard let self else { return }
            let next = active ?? "unknown"
            guard self.insights.codexAccountID != next else { return }
            self.insights.codexAccountID = next
            self.insights.risks.removeAll { $0.id.hasPrefix("quota:codex:") }
            self.insights.refresh()
        }
        codex.onSwitched = { [weak self] in
            // 换了账号：旧账号的配额采样作废，立即重查
            self?.insights.mutate { store in
                _ = try store.conn.execute("DELETE FROM quota_samples WHERE identity LIKE 'codex:%'")
                try store.conn.commit()
            }
            self?.refreshQuotas(force: true)
        }
        codex.reload()
        // 预览与测试不读写真实偏好
        if !preview {
            let defaults = UserDefaults.standard
            if let saved = defaults.string(forKey: Self.scopeRangeKey),
               UsagePeriod(key: saved) != nil { range = saved }
            if let saved = defaults.string(forKey: Self.scopeAgentKey),
               ScannerRegistry.all.contains(saved) { agentFilter = saved }
        }
    }

    private static let scopeRangeKey = "tt.scope.range"
    private static let scopeAgentKey = "tt.scope.agent"

    private func persistScope() {
        guard !isPreview else { return }
        UserDefaults.standard.set(range, forKey: Self.scopeRangeKey)
        UserDefaults.standard.set(agentFilter, forKey: Self.scopeAgentKey)
    }

    /// 把全局范围同步到洞察查询与活动页。概览总是看全部项目；
    /// 用量页保留已选的项目 / 模型，自定义日期范围只覆盖时间。
    private func applyScope() {
        switch selection {
        case .usage where usageTab == .projects: insights.focus = .projects
        case .reports: insights.focus = .reports
        default: insights.focus = .summary
        }
        if activityPage.range != range { activityPage.range = range }
        if activityPage.agent != agentFilter { activityPage.agent = agentFilter }
        var query = UsageQuery.period(range)
        query.tool = agentFilter
        if selection == .overview {
            insights.customRange = false
            insights.search = ""
        } else {
            query.projectID = insights.query.projectID
            query.model = insights.query.model
            if insights.customRange {
                query.start = insights.query.start
                query.end = insights.query.end
            }
        }
        if insights.query != query { insights.query = query }
    }

    /// 启动调度：启动扫一次 + 每 60s 增量（写库用独立连接）。
    func start(dbPath: String? = nil) {
        let path = dbPath ?? readStore.path
        let pricesPath = priceCatalogPath
        let roots = scanRoots
        let publisher = publisher
        let publishQueue = publishQueue
        scheduler = ScanScheduler(
            scan: { tools, full in
                let writeStore = try UsageStore(path: path)
                let prices = PriceTable.load(from: pricesPath)
                writeStore.priceTableForMigration = prices
                let runner = ScanRunner(store: writeStore, prices: prices, roots: roots)
                let results = runner.runAll(tools: tools, full: full)
                let repriced = try writeStore.reprice(prices)
                return (results, repriced)
            },
            interval: Double(scanIntervalSeconds))
        scheduler.onFinish = { [weak self] in
            DispatchQueue.main.async {
                self?.pollScanStatus()
                self?.refreshVisibleData(afterScan: true)
            }
            // 上报另开只读连接：与 scan 另开 writeStore 同一纪律，
            // 绝不从后台线程序列化 readStore。三道闸在 publishIfNeeded 内部，
            // 关闭时会在碰数据库之前就返回。
            publishQueue.async {
                guard let store = try? UsageStore(path: path) else { return }
                publisher.publishIfNeeded(store: store, trigger: .automatic)
            }
        }
        if !isPreview { scheduler.startAuto() }

        // 5s 轮询：扫描状态 + 设置热生效（对齐 menubar.py tt_loop）
        pollTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollTick()
            }
        }
        // 2s 轻量实时会话探测（主窗口可见、菜单栏面板展开或已有进行中任务时读磁盘）
        liveTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollLiveSessions()
            }
        }
        pollLiveSessions()
        if !isPreview {
            startLiveWatchers(roots: roots)
        }
        // 60s 数据刷新
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshVisibleData()
                self?.refreshQuotas()
                self?.cloud.syncIfDue()
            }
        }
        refreshVisibleData(afterScan: isPreview)
        refreshQuotas()
        configurePriceSyncTimer(enabled: prefs.priceSyncEnabled)
        cloud.syncIfDue()

        // 更新检查：启动后延迟 30s 的后台一次性请求（对齐 updatecheck.py 注释），
        // 网络失败静默，绝不阻塞启动
        guard !isPreview else { return }
        let checker = UpdateChecker()
        let beta = prefs.updateBeta
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) { [weak self] in
            let info = checker.check(beta: beta)
            DispatchQueue.main.async { self?.updateInfo = info }
        }
    }

    func requestScan(full: Bool = false) {
        if ProcessInfo.processInfo.environment["TT_UI_PREVIEW"] == "1" { insights.refresh(); return }
        scanning = true   // 立即反馈；真实状态以 poll 为准
        scheduler.request(full: full, source: "manual")
    }

    /// 跳转到实时会话对应的会话详情；若尚未落库则先触发一次增量扫描并临时补一行以便下钻。
    func openLiveSession(_ live: LiveSessionSnapshot) {
        if !sessionKeys.contains(live.id) {
            var stats = UsageStore.ToolStats()
            stats.tool = live.tool
            stats.tokens = live.recentTokens
            stats.output = live.recentOutputTokens
            let placeholder = UsageStore.SessionRow(
                tool: live.tool,
                sessionID: live.sessionID,
                project: live.project,
                lastSeen: nil,
                firstTs: live.stepStartedAtMs ?? live.lastActivityAtMs,
                ts: live.lastActivityAtMs,
                model: live.model,
                models: live.model.isEmpty ? [] : [live.model],
                title: live.title,
                stats: stats)
            sessionRows.insert(placeholder, at: 0)
            if !isPreview {
                _ = scheduler?.request(tools: [live.tool], full: false, source: "live_open")
            }
        }
        selectedSessionID = live.id
        showSessionDetail()
    }

    /// 每 2s 或经 FSEvents / Hook 唤醒探测正在进行或刚结束的会话；完全空闲且界面不可见时跳过以省电。
    func pollLiveSessions(force: Bool = false) {
        guard !isPreview, !liveInFlight else { return }
        let mainVisible = NSApp?.windows.contains { $0.isVisible && !$0.isMiniaturized && $0.level == .normal } ?? true
        guard force || mainVisible || isMenuBarPanelOpen || !previousLiveInProgressIDs.isEmpty else { return }
        liveInFlight = true
        let roots = scanRoots
        liveQueue.async { [weak self] in
            let snapshots = LiveSessionProbe.probe(roots: roots)
            DispatchQueue.main.async {
                guard let self else { return }
                self.liveInFlight = false
                if self.liveSessions != snapshots {
                    self.liveSessions = snapshots
                }
                let currentInProgress = Set(snapshots.filter(\.isInProgress).map(\.id))
                let finished = self.previousLiveInProgressIDs.subtracting(currentInProgress)
                self.previousLiveInProgressIDs = currentInProgress
                if !finished.isEmpty {
                    let tools = Array(Set(finished.compactMap { $0.split(separator: "|").first.map(String.init) }))
                    _ = self.scheduler?.request(tools: tools.isEmpty ? nil : tools,
                                                full: false, source: "live_finish")
                }
            }
        }
    }

    private func startLiveWatchers(roots: ScanRoots) {
        stopLiveWatchers()
        let dirs = LiveSessionProbe.watchedDirectories(roots: roots)
        if !dirs.isEmpty {
            let watcher = LiveDirectoryWatcher(directories: dirs, latency: 0.5, debounceInterval: 0.5) { [weak self] _ in
                Task { @MainActor in
                    self?.pollLiveSessions(force: true)
                }
            }
            watcher.start()
            liveWatcher = watcher
        }
        TaskReminderModel.shared.server.onObserveEvent = { [weak self] event in
            Task { @MainActor in
                self?.handleObservedHookEvent(event)
            }
        }
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopLiveWatchers() }
        }
    }

    func stopLiveWatchers() {
        liveWatcher?.stop()
        liveWatcher = nil
        hookScanWorkItem?.cancel()
        hookScanWorkItem = nil
        pendingHookScanTools.removeAll()
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
            self.terminateObserver = nil
        }
    }

    /// 收到任意 Hook 事件（即使任务提醒弹窗关闭）时立即刷新实时会话；结束类事件防抖触发增量扫描。
    func handleObservedHookEvent(_ event: TaskHookEvent) {
        pollLiveSessions(force: true)
        if ["Stop", "SessionEnd", "Interrupt"].contains(event.event) {
            pendingHookScanTools.insert(event.provider.rawValue)
            hookScanWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let tools = Array(self.pendingHookScanTools).sorted()
                self.pendingHookScanTools.removeAll()
                self.hookScanWorkItem = nil
                guard !tools.isEmpty else { return }
                _ = self.scheduler?.request(tools: tools, full: false, source: "hook_stop")
            }
            hookScanWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
        }
    }

    // ------------------------------------------------------------ 轮询 ----

    private var publishStatePath: String {
        isPreview
            ? (readStore.path as NSString).deletingLastPathComponent + "/publish_state.json"
            : NSHomeDirectory() + "/.tokentracker/publish_state.json"
    }

    private func pollTick() {
        pollScanStatus()
        guard !pollInFlight else { return }
        pollInFlight = true
        let settingsPath = settingsStore.path
        let pricesPath = priceCatalogPath
        let checkPublish = selection == .settings
        let statePath = publishStatePath
        let historyStore = publishHistoryStore
        let box = pollStateBox
        pollQueue.async { [weak self] in
            let settingsChanged = box.checkChanged(path: settingsPath, slot: .settings)
            var priceUpdate: (status: String, message: String, lastSuccessAtMs: Int64)?
            if box.checkChanged(path: pricesPath, slot: .prices) {
                let catalog = PriceCatalogDocument.load(from: pricesPath)
                priceUpdate = (catalog.syncStatus, catalog.syncMessage, catalog.lastSuccessAtMs)
            }
            var publishUpdate: (state: PublishState, history: [PublishAttempt])?
            if checkPublish {
                let stateChanged = box.checkChanged(path: statePath, slot: .publishState)
                let historyChanged = box.checkChanged(path: historyStore.path, slot: .publishHistory)
                if stateChanged || historyChanged {
                    publishUpdate = (PublishState.load(path: statePath), historyStore.load())
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.pollInFlight = false
                if settingsChanged { self.reloadSettingsIfChanged() }
                if let priceUpdate {
                    self.applyPriceSyncStatus(status: priceUpdate.status,
                                              message: priceUpdate.message,
                                              lastSuccessAtMs: priceUpdate.lastSuccessAtMs)
                }
                if let publishUpdate {
                    if self.publishState != publishUpdate.state { self.publishState = publishUpdate.state }
                    if self.publishHistory != publishUpdate.history { self.publishHistory = publishUpdate.history }
                }
            }
        }
    }

    private func pollScanStatus() {
        let snap = scheduler?.snapshot() ?? ScanSchedulerStatus()
        if scanning != snap.running { scanning = snap.running }
        if lastScan != snap.last { lastScan = snap.last }
    }

    private func reloadSettingsIfChanged() {
        let wasPriceSyncEnabled = prefs.priceSyncEnabled
        let effective = settingsStore.effective()
        let fp = Self.fingerprint(effective)
        if fp != settingsFingerprint {
            settingsFingerprint = fp
            settings = effective
            scheduler?.setInterval(Double(scanIntervalSeconds))
            let handle = prefs.publishHandle
            publishTokenConfigured = !isPreview && publishTokenStore.read(handle: handle) != nil
            let enabled = prefs.priceSyncEnabled
            if enabled != wasPriceSyncEnabled { configurePriceSyncTimer(enabled: enabled) }
        }
    }

    func updateSetting(key: String, value: Any) {
        let wasPriceSyncEnabled = prefs.priceSyncEnabled
        if settingsStore.set(key: key, value: value) {
            settings = settingsStore.effective()
            settingsFingerprint = Self.fingerprint(settings)
            scheduler?.setInterval(Double(scanIntervalSeconds))
            if key == "price_sync_enabled" {
                let enabled = prefs.priceSyncEnabled
                if enabled != wasPriceSyncEnabled { configurePriceSyncTimer(enabled: enabled) }
            }
        }
    }

    // --------------------------------------------------------- TokenTracker 账号 ----

    private var cloudSettingsSnapshot: CloudSyncedSettings {
        CloudSyncedSettings(
            unitYi: prefs.unitYi,
            menubarProvider: prefs.menubarProvider,
            menubarCompact: prefs.menubarCompact,
            menubarStyle: prefs.menubarStyle.rawValue,
            terminalApp: prefs.terminalApp,
            scanInterval: prefs.scanInterval,
            priceSyncEnabled: prefs.priceSyncEnabled,
            updateBeta: prefs.updateBeta,
            overviewQuotaPosition: prefs.overviewQuotaPosition,
            language: LanguageManager.shared.selection.rawValue)
    }

    private func applyCloudSettings(_ value: CloudSyncedSettings) -> Bool {
        let values: [String: Any] = [
            "unit_yi": value.unitYi,
            "menubar_provider": value.menubarProvider,
            "menubar_compact": value.menubarCompact,
            "menubar_style": value.menubarStyle,
            "terminal_app": value.terminalApp,
            "scan_interval": value.scanInterval,
            "price_sync_enabled": value.priceSyncEnabled,
            "update_beta": value.updateBeta,
            "overview_quota_position": value.overviewQuotaPosition,
        ]
        guard let language = AppLanguage(rawValue: value.language),
              settingsStore.set(values: values) else { return false }
        // The legacy settings writer reports validation only. Check persistence before
        // marking the sync successful and before applying the language change.
        let saved = settingsStore.load() as NSDictionary
        guard values.allSatisfy({ key, value in
            (saved[key] as? NSObject)?.isEqual(value) == true
        }) else { return false }
        reloadSettingsIfChanged()
        if LanguageManager.shared.selection != language { LanguageManager.shared.selection = language }
        return true
    }

    private func configurePriceSyncTimer(enabled: Bool) {
        priceSyncTimer?.invalidate()
        priceSyncTimer = nil
        guard !isPreview else { return }
        if !enabled {
            priceSyncTask?.cancel()
            priceSyncRunning = false
            reloadPriceSyncStatus()
            return
        }
        syncPricesIfDue()
        priceSyncTimer = Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.syncPricesIfDue() }
        }
    }

    private func syncPricesIfDue() {
        guard !isPreview,
              prefs.priceSyncEnabled else { return }
        let catalog = PriceCatalogDocument.load(from: priceCatalogPath)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        guard PriceSyncService.isDue(lastSuccessAtMs: catalog.lastSuccessAtMs, nowMs: now) else { return }
        beginPriceSync()
    }

    func syncPricesNow() { beginPriceSync() }

    private func beginPriceSync() {
        guard !isPreview, priceSyncTask == nil else { return }
        priceSyncRunning = true
        priceSyncState = "syncing"
        let service = PriceSyncService(path: priceCatalogPath)
        priceSyncTask = Task { [weak self] in
            let result = await service.synchronize()
            guard let self else { return }
            self.priceSyncTask = nil
            self.priceSyncRunning = false
            if result.status == "cancelled" {
                if self.prefs.priceSyncEnabled {
                    self.syncPricesIfDue()
                }
                return
            }
            self.reloadPriceSyncStatus()
            if result.status == "success" || result.status == "partial" {
                self.scheduler?.request(full: false, source: "price_sync")
            }
        }
    }

    private func reloadPriceSyncStatus() {
        let catalog = PriceCatalogDocument.load(from: priceCatalogPath)
        applyPriceSyncStatus(status: catalog.syncStatus,
                             message: catalog.syncMessage,
                             lastSuccessAtMs: catalog.lastSuccessAtMs)
    }

    private func applyPriceSyncStatus(status: String, message: String, lastSuccessAtMs: Int64) {
        if priceSyncState != status { priceSyncState = status }
        if priceSyncMessage != message { priceSyncMessage = message }
        if priceSyncLastSuccessAtMs != lastSuccessAtMs { priceSyncLastSuccessAtMs = lastSuccessAtMs }
    }

    // ------------------------------------------------------ 公开统计 ----

    var publishConfigurationReady: Bool {
        let endpoint = prefs.publishEndpoint
        let handle = prefs.publishHandle
        return SettingsStore.isValid(key: "publish_endpoint", value: endpoint)
            && !endpoint.isEmpty
            && SettingsStore.isValid(key: "publish_handle", value: handle)
            && !handle.isEmpty
            && publishTokenConfigured
    }

    var publicStatsURL: URL? {
        guard publishConfigurationReady else { return nil }
        let endpoint = prefs.publishEndpoint
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let handle = prefs.publishHandle
        return URL(string: endpoint + "/v1/stats/" + handle)
    }

    func savePublishConfiguration(endpoint: String, handle: String, days: Int, token: String) {
        let endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let handle = handle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let values: [String: Any] = [
            "publish_endpoint": endpoint,
            "publish_handle": handle,
            "publish_days": NSNumber(value: days),
        ]
        guard values.allSatisfy({ SettingsStore.isValid(key: $0.key, value: $0.value) })
        else {
            publishFailed = true
            publishNotice = L10n.message("保存失败：请检查 HTTPS 地址、用户名和公开天数")
            return
        }
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanToken.isEmpty,
           publishTokenStore.writeReportingLocation(handle: handle, token: cleanToken) == nil {
            publishFailed = true
            publishNotice = L10n.message("保存失败：无法写入发布 Token")
            return
        }
        guard settingsStore.set(values: values) else {
            publishFailed = true
            publishNotice = L10n.message("保存失败：配置校验未通过")
            return
        }
        publishFailed = false
        settings = settingsStore.effective()
        settingsFingerprint = Self.fingerprint(settings)
        publishTokenConfigured = !isPreview && publishTokenStore.read(handle: handle) != nil
        publishNotice = publishTokenConfigured ? L10n.message("公开统计配置已保存") : L10n.message("配置已保存，请填写发布 Token")
    }

    func setPublishEnabled(_ enabled: Bool) {
        if enabled && !publishConfigurationReady {
            publishNotice = L10n.message("请先保存完整的服务地址、用户名和发布 Token")
            return
        }
        publishFailed = false
        updateSetting(key: "publish_enabled", value: enabled)
        publishNotice = enabled ? L10n.message("自动上传已开启") : L10n.message("自动上传已关闭")
    }

    func performPublish(trigger: PublishTrigger) {
        guard trigger != .automatic, publishConfigurationReady, !publishBusy else { return }
        publishFailed = false
        publishBusy = true
        publishNotice = trigger == .forced ? L10n.message("正在强制上传…") : L10n.message("正在按规则检查并上传…")
        let path = readStore.path
        let publisher = publisher
        publishQueue.async { [weak self] in
            guard let store = try? UsageStore(path: path) else {
                DispatchQueue.main.async {
                    self?.publishBusy = false
                    self?.publishFailed = true
                    self?.publishNotice = L10n.message("无法打开本地统计数据库")
                }
                return
            }
            let outcome = publisher.publishIfNeeded(store: store, trigger: trigger)
            DispatchQueue.main.async {
                guard let self else { return }
                self.publishBusy = false
                self.publishFailed = !outcome.error.isEmpty
                self.publishNotice = Self.publishOutcomeText(outcome)
                self.refreshPublishInfo()
            }
        }
    }

    func refreshPublishInfo(refreshToken: Bool = true) {
        let nextState = PublishState.load(path: publishStatePath)
        if publishState != nextState { publishState = nextState }
        let nextHistory = publishHistoryStore.load()
        if publishHistory != nextHistory { publishHistory = nextHistory }
        if refreshToken {
            let handle = prefs.publishHandle
            let configured = !isPreview && publishTokenStore.read(handle: handle) != nil
            if publishTokenConfigured != configured { publishTokenConfigured = configured }
        }
    }

    func clearPublishHistory() {
        publishHistoryStore.clear()
        publishHistory = []
    }

    private static func publishOutcomeText(_ outcome: PublishOutcome) -> L10n.Template {
        switch outcome.decision {
        case .publish:
            return outcome.error.isEmpty ? L10n.message("上传成功（\(outcome.bytes) 字节）") : L10n.message("上传失败：\(outcome.error)")
        case .skipDisabled: return L10n.message("自动上传未开启")
        case .skipUnconfigured: return L10n.message("服务地址或用户名未配置")
        case .skipUnchanged: return L10n.message("公开数据没有变化，无需重复上传")
        case .skipThrottled: return L10n.message("距离上次上传不足 15 分钟")
        case .skipBackoff: return L10n.message("服务暂不可用，当前处于失败退避期")
        }
    }

    private static func fingerprint(_ dict: [String: Any]) -> String {
        (try? String(data: JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
                     encoding: .utf8)) ?? ""
    }

    // ------------------------------------------------------------ 数据 ----

    /// 启动、定时刷新和扫描完成时也要更新菜单栏、风险提醒和健康数据。
    func refreshVisibleData(scopeOnly: Bool = false, afterScan: Bool = false) {
        refreshedPage = page
        applyScope()
        insights.refresh(afterScan: afterScan)
        refreshData(scopeOnly: scopeOnly)
        if selection == .activity { refreshActivity() }
    }

    /// 切页只查询目标页面会用到的数据，避免反复探测工具、读取账号和汇总全部项目。
    func refreshOnNavigation() {
        guard refreshedPage != page else { return }
        guard refreshedPage != nil else { return refreshVisibleData() }
        refreshedPage = page
        applyScope()
        switch selection {
        case .overview:
            insights.refresh()
            refreshData(scopeOnly: true)
        case .usage:
            if usageTab == .projects { insights.refresh() }
            else { refreshData(scopeOnly: true) }
        case .reports:
            insights.refresh()
        case .sessions:
            refreshData(scopeOnly: true)
        case .activity:
            refreshActivity()
        case .accounts:
            refreshData()
        case .ports, .settings:
            break
        }
    }

    private func applyScopeSnapshot(_ snapshot: OverviewQueryLoader.ScopeSnapshot, range: String, search: String) {
        let today = UIFormat.todayString
        if sessionDay != today { sessionDay = today }
        if statRows != snapshot.rows { statRows = snapshot.rows }
        if statTotal != snapshot.total { statTotal = snapshot.total }
        if statSummary != snapshot.summary { statSummary = snapshot.summary }
        if dailyRows != snapshot.daily { dailyRows = snapshot.daily }
        if yesterdaySameTimeTokens != snapshot.yesterdaySameTimeTokens {
            yesterdaySameTimeTokens = snapshot.yesterdaySameTimeTokens
        }
        if modelRows != snapshot.models { modelRows = snapshot.models }
        let scope = UsageDisplayScope(range: range, tool: agentFilter, search: search, now: cachedScopeHour ?? Date())
        if search == activeSessionSearch {
            if sessionRows != snapshot.sessions { sessionRows = snapshot.sessions }
            if loadedSessionScope != scope { loadedSessionScope = scope }
        }
        if loadedOverviewScope != scope { loadedOverviewScope = scope }
    }

    // 保留会话页的搜索词，概览中的主要会话仍按当前日期与 Agent 展示。
    private var activeSessionSearch: String { selection == .sessions ? sessionSearch : "" }

    func refreshData(scopeOnly: Bool = false) {
        sessionsGeneration += 1  // 上一页未完成的搜索结果不能覆盖这次查询。
        let range = range
        let search = activeSessionSearch
        requestedSessionSearch = search
        let roots = scanRoots
        let toolFilter = agentFilter
        let fullSessions = selection == .sessions
        let nextHeatmap = HeatmapRequest(range: range, tool: toolFilter)
        if heatmap.request != nextHeatmap { heatmap.request = nextHeatmap }
        var warmHit = false
        if scopeOnly {
            let calendar = Calendar.current
            let currentZone = calendar.timeZone.identifier
            let currentHour = calendar.dateInterval(of: .hour, for: Date())?.start
            let key = OverviewQueryLoader.ScopeKey(
                range: range, tool: toolFilter, search: search, fullSessions: fullSessions)
            let fullKey = OverviewQueryLoader.ScopeKey(
                range: range, tool: toolFilter, search: search, fullSessions: true)
            if cachedScopeZone == currentZone, cachedScopeHour == currentHour,
               let hit = cachedScopes[key] ?? (!fullSessions ? cachedScopes[fullKey] : nil) {
                applyScopeSnapshot(hit, range: range, search: search)
                warmHit = true
            }
            // 同帧同步切换热力图缓存，避免「今天 ↔ 近 7 天」出现主卡片与热力图先后跳动。
            if selection == .overview { heatmap.applyCachedIfAvailable(for: nextHeatmap) }
        }
        if selection == .overview { heatmap.refresh() }
        dataGeneration += 1
        let generation = dataGeneration
        dataCancellation?.cancel()
        let cancellation = ExportCancellation()
        dataCancellation = cancellation
        if !warmHit && !dataLoading { dataLoading = true }
        if dataErrorTemplate != nil { dataErrorTemplate = nil }
        if !scopeOnly {
            codex.reload()   // 账号列表与 active 跟随轮询/切页热反映，切换范围时不重复触发
        }
        let loader = queryLoader
        queryQueue.async { [weak self] in
            guard let self else { return }
            do {
                let result = try loader.load(
                    range: range,
                    tool: toolFilter,
                    search: search,
                    fullSessions: fullSessions,
                    refreshDetect: !scopeOnly,
                    roots: roots,
                    cancellation: cancellation)
                DispatchQueue.main.async {
                    guard generation == self.dataGeneration, range == self.range,
                          toolFilter == self.agentFilter else { return }
                    if self.cachedScopeVersion != result.dataVersion
                        || self.cachedScopeZone != result.zone
                        || self.cachedScopeHour != result.hour {
                        self.cachedScopes.removeAll()
                        self.cachedScopeVersion = result.dataVersion
                        self.cachedScopeZone = result.zone
                        self.cachedScopeHour = result.hour
                    }
                    for (scopeKey, snapshot) in result.warmedScopes {
                        self.cachedScopes[scopeKey] = snapshot
                    }
                    let newTokens = result.today.today.tokens
                    if let prev = self.today?.tokens, prev != newTokens {
                        self.onTokensChanged?()   // 数值刷新闪光
                    }
                    if self.today != result.today.today { self.today = result.today.today }
                    self.applyScopeSnapshot(result.scope, range: range, search: search)
                    if let detect = result.detect, self.detectInfo != detect {
                        self.detectInfo = detect
                    }
                    if self.todayByTool != result.today.todayByTool {
                        self.todayByTool = result.today.todayByTool
                    }
                    if self.todayHours != result.today.todayHours {
                        self.todayHours = result.today.todayHours
                    }
                    if self.recentSessions != result.today.recent {
                        self.recentSessions = result.today.recent
                    }
                    self.updatedAt = Date()
                    if self.dataLoading { self.dataLoading = false }
                    if ProcessInfo.processInfo.environment["TT_DEBUG_TITLE"] == "1" {
                        FileHandle.standardError.write(Data(
                            "[tt] refreshData OK: today=\(newTokens) sessions=\(result.scope.sessions.count)\n".utf8))
                    }
                }
            } catch is CancellationError {
                // A newer range superseded this query; it owns the loading state.
            } catch {
                // 读库失败（如迁移中短暂锁定）：写到 stderr 便于诊断，下一轮再试
                FileHandle.standardError.write(Data(
                    "[tt] refreshData FAILED: \(error)\n".utf8))
                DispatchQueue.main.async {
                    guard generation == self.dataGeneration else { return }
                    if self.dataLoading { self.dataLoading = false }
                    self.dataErrorTemplate = L10n.message("用量读取失败，请重新扫描后重试")
                }
            }
        }
    }

    /// 把「今天」的小时桶（"HH:00" × 工具）合成 24 个小时的总 Token。
    nonisolated static func hourBuckets(_ rows: [UsageStore.DailyRow]) -> [Double] {
        var hours = [Double](repeating: 0, count: 24)
        for row in rows {
            // 只认 "HH:00"；按天的标签（"2026-11-12"）不能被当成 20 点
            guard row.day.count == 5, row.day.hasSuffix(":00"),
                  let hour = Int(row.day.prefix(2)), hours.indices.contains(hour) else { continue }
            hours[hour] += Double(row.stats.tokens)
        }
        return hours
    }

    // 本机额度仅参与展示。关闭时立即撤下快照，异步读取完成后也不能恢复。
    private func refreshLocalQuota() {
        localRead?.cancel()
        guard claudeLocalQuotaEnabled else {
            localQuota = nil
            publishSubscriptions(serviceCards)
            return
        }
        let home = isPreview ? (readStore.path as NSString).deletingLastPathComponent : NSHomeDirectory()
        let env = isPreview ? [:] : ProcessInfo.processInfo.environment
        localRead = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let card = await Task.detached { ClaudeLocalQuota.read(home: home, env: env) }.value
            guard let self, !Task.isCancelled, self.claudeLocalQuotaEnabled else { return }
            self.localQuota = card
            self.publishSubscriptions(self.serviceCards)
        }
    }

    /// 订阅配额与余额：每分钟重新发现来源，到期账号才查询（成功缓存 5 分钟）。
    /// force = 设置页「重新发现」或账号切换后，跳过 5 分钟缓存（仍遵守 Retry-After）。
    func refreshQuotas(force: Bool = false) {
        if claudeLocalQuotaEnabled { refreshLocalQuota() }
        guard let service = subscriptionService else { return }
        guard !quotaBusy else { quotaPending = quotaPending || force; return }
        quotaBusy = true
        subscriptionRefreshing = force
        let path = readStore.path
        quotaQueue.async { [weak self] in
            service.discover()
            let initial = service.cards()
            DispatchQueue.main.async { self?.publishSubscriptions(initial) }
            service.refresh(force: force) { cards in
                DispatchQueue.main.async { self?.publishSubscriptions(cards) }
            }
            let final = service.cards()
            if let store = try? UsageStore(path: path) { try? QuotaRefresh.record(store: store, cards: final) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.publishSubscriptions(final)
                self.quotaBusy = false
                self.subscriptionRefreshing = false
                self.insights.refresh()
                if self.quotaPending {
                    self.quotaPending = false
                    self.refreshQuotas(force: true)
                }
            }
        }
    }

    private func publishSubscriptions(_ official: [SubscriptionCard]) {
        serviceCards = official
        let cards = ClaudeLocalQuota.adding(localQuota, to: official)
        if subscriptionCards != cards { subscriptionCards = cards }
        let entries = QuotaRefresh.menuEntries(cards)
        if quotaEntries != entries { quotaEntries = entries }
    }

    // ------------------------------------------------------ 订阅账号 ----

    /// 发起 TokenTracker 自己的登录：设备码/浏览器流程自动等待完成，粘贴授权码流程等用户提交。
    func startSubscriptionLogin(_ provider: SubscriptionProvider, region: String? = nil) {
        guard subscriptionService != nil else { return }
        cancelSubscriptionLogin()
        let login = SubscriptionLoginState(provider: provider)
        subscriptionLogin = login
        let cancelled = login.cancelled
        quotaQueue.async { [weak self] in
            do {
                let flow = try SubscriptionAuth.start(provider, region: region)
                DispatchQueue.main.async {
                    guard let self, self.subscriptionLogin?.id == login.id else { return }
                    self.subscriptionLogin?.flow = flow
                    self.subscriptionLogin?.phase = .waiting
                    if let url = flow.prompt.url { NSWorkspace.shared.open(url) }
                    if !flow.needsPastedCode { self.finishSubscriptionLogin(flow, code: nil, login: login) }
                }
            } catch {
                DispatchQueue.main.async { self?.failSubscriptionLogin(login, error) }
            }
            _ = cancelled
        }
    }

    func submitSubscriptionCode(_ code: String) {
        guard let login = subscriptionLogin, let flow = login.flow else { return }
        subscriptionLogin?.phase = .finishing
        finishSubscriptionLogin(flow, code: code, login: login)
    }

    private func finishSubscriptionLogin(_ flow: SubscriptionLoginFlow, code: String?, login: SubscriptionLoginState) {
        guard let service = subscriptionService else { return }
        let cancelled = login.cancelled
        // 设备码轮询可能持续数分钟，不占用配额查询队列。
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let account = try flow.complete(pastedCode: code) { cancelled.isSet }
                try service.accountStore.upsert(account)
                DispatchQueue.main.async {
                    guard let self, self.subscriptionLogin?.id == login.id else { return }
                    self.subscriptionLogin = nil
                    self.subscriptionNoticeTemplate = "已登录 \(flow.provider.displayName)"
                    self.refreshQuotas(force: true)
                }
            } catch {
                DispatchQueue.main.async { self?.failSubscriptionLogin(login, error) }
            }
        }
    }

    private func failSubscriptionLogin(_ login: SubscriptionLoginState, _ error: Error) {
        guard subscriptionLogin?.id == login.id else { return }
        if (error as? SubscriptionAuthError) == .cancelled { subscriptionLogin = nil; return }
        if login.flow?.needsPastedCode == true, (error as? SubscriptionAuthError) == .invalidCode {
            subscriptionLogin?.phase = .waiting
            subscriptionLogin?.error = (error as? SubscriptionAuthError)
            return
        }
        subscriptionLogin?.phase = .failed
        subscriptionLogin?.error = (error as? SubscriptionAuthError) ?? .network
    }

    func cancelSubscriptionLogin() {
        subscriptionLogin?.cancelled.set()
        subscriptionLogin = nil
    }

    func addSubscriptionKey(provider: SubscriptionProvider, key: String, label: String, region: String?) -> Bool {
        guard let service = subscriptionService else { return false }
        do {
            try service.accountStore.addAPIKey(provider: provider, key: key, label: label, region: region)
            subscriptionNoticeTemplate = "已添加 \(provider.displayName) API Key"
            refreshQuotas(force: true)
            return true
        } catch {
            subscriptionNoticeTemplate = "API Key 无效，未保存"
            return false
        }
    }

    func importSubscriptionKeys() {
        guard let service = subscriptionService else { return }
        quotaQueue.async { [weak self] in
            let count = (try? service.accountStore.importAPIKeys()) ?? 0
            DispatchQueue.main.async {
                self?.subscriptionNoticeTemplate = count > 0 ? "已导入 \(count) 个 API Key" : "没有可导入的新 API Key"
                self?.refreshQuotas(force: true)
            }
        }
    }

    /// 卡片 id 为 "provider:记录 id"。
    private func subscriptionRecordID(_ cardID: String) -> String {
        String(cardID.split(separator: ":", maxSplits: 1).last ?? "")
    }

    func removeSubscriptionAccount(_ cardID: String) {
        guard let service = subscriptionService else { return }
        try? service.accountStore.remove(id: subscriptionRecordID(cardID))
        refreshQuotas(force: true)
    }

    func setSubscriptionMenuBarAccount(_ cardID: String) {
        guard let service = subscriptionService else { return }
        try? service.accountStore.setMenuBar(id: subscriptionRecordID(cardID))
        refreshQuotas(force: true)
    }

    func refreshSessions() {
        requestedSessionSearch = sessionSearch
        sessionsGeneration += 1
        let generation = sessionsGeneration
        let path = readStore.path, range = range, search = sessionSearch
        let tool = agentFilter, roots = scanRoots
        detailQueue.async { [weak self] in
            do {
                let scope = UsageDisplayScope(range: range, tool: tool, search: search)
                let rows = try UsageStore(path: path).sessions(rangeKey: range, tool: tool,
                    limit: Self.sessionLimit, query: search.isEmpty ? nil : search, roots: roots, includeSpeedSamples: true)
                DispatchQueue.main.async {
                    guard let self, generation == self.sessionsGeneration,
                          search == self.sessionSearch, range == self.range, tool == self.agentFilter else { return }
                    if self.sessionRows != rows { self.sessionRows = rows }
                    if self.loadedSessionScope != scope { self.loadedSessionScope = scope }
                }
            } catch { }
        }
    }

    /// Activity 统计比普通概览查询更重，只在活动页或筛选变化时加载。
    func refreshActivity() {
        guard let request = activityPage.beginRefresh() else { return }
        performActivityRefresh(request)
    }

    private func performActivityRefresh(_ request: ActivityRefreshRequest) {
        let store = readStore
        let filter = request.filter
        let scan = lastScan
        queryQueue.async { [weak self] in
            guard let self else { return }
            do {
                let exact = try store.activitySummary(
                    rangeKey: filter.range, agent: filter.agent, group: "agent", confidence: "exact")
                let derived = try store.activitySummary(
                    rangeKey: filter.range, agent: filter.agent, group: "agent", confidence: "derived")
                let tools = try store.activitySummary(
                    rangeKey: filter.range, agent: filter.agent, group: "tool",
                    confidence: filter.confidence)
                let exactSkills = try store.activitySummary(
                    rangeKey: filter.range, agent: filter.agent, group: "skill", confidence: "exact")
                let derivedSkills = try store.activitySummary(
                    rangeKey: filter.range, agent: filter.agent, group: "skill", confidence: "derived")
                let skills = switch filter.confidence {
                case "exact": exactSkills
                case "derived": derivedSkills
                default: try store.activitySummary(rangeKey: filter.range, agent: filter.agent,
                                                   group: "skill", confidence: filter.confidence)
                }
                let agentCalls = try store.activitySummary(
                    rangeKey: filter.range, agent: filter.agent, group: "agent",
                    confidence: filter.confidence, kind: .agent)
                let timeline = try store.activityTimeline(
                    rangeKey: filter.range, agent: filter.agent,
                    confidence: filter.confidence, limit: 80)
                let matrix = try store.activityMatrixSummary(
                    rangeKey: filter.range, confidence: filter.confidence)
                var skillCoverage: [String: ActivityAgentCoverage] = [:]
                for agent in ScannerRegistry.all {
                    let rows = try store.activitySummary(
                        rangeKey: filter.range, agent: agent, group: "skill", confidence: "all")
                    skillCoverage[agent] = ActivityAgentCoverage(
                        capability: activityCapability(agent: agent, category: "skills"),
                        calls: rows.reduce(0) { $0 + $1.calls },
                        exact: rows.reduce(0) { $0 + $1.exact },
                        derived: rows.reduce(0) { $0 + $1.derived })
                }
                let snapshot = ActivityDashboardSnapshot(
                    exactRows: exact, derivedRows: derived, toolRows: tools,
                    skillRows: skills, exactSkillRows: exactSkills,
                    derivedSkillRows: derivedSkills, agentRows: agentCalls,
                    timelineRows: timeline, matrixRows: matrix,
                    skillCoverage: skillCoverage, lastScan: scan)
                DispatchQueue.main.async {
                    if let next = self.activityPage.finish(request, snapshot: snapshot) {
                        self.performActivityRefresh(next)
                    }
                }
            } catch {
                FileHandle.standardError.write(Data(
                    "[tt] refreshActivity FAILED: \(error)\n".utf8))
                DispatchQueue.main.async {
                    if let next = self.activityPage.finish(request, snapshot: nil) {
                        self.performActivityRefresh(next)
                    }
                }
            }
        }
    }

    /// 详情窗口使用的稳定游标分页查询；只返回规范化活动元数据。
    func activityTimelinePage(range: String, agent: String?, sessionID: String?,
                              confidence: String, status: String?, limit: Int, before: Int64?,
                              beforeID: Int64?, kind: ActivityKind?, query: String?) async
        -> UsageStore.ActivityTimelinePage? {
        let path = readStore.path
        return await withCheckedContinuation { continuation in
            detailQueue.async {
                continuation.resume(returning: try? UsageStore(path:path).activityTimelinePage(
                    rangeKey: range, agent: agent, sessionID: sessionID,
                    confidence: confidence, limit: limit, before: before,
                    beforeID: beforeID, kind: kind, query: query, status: status))
            }
        }
    }

    /// 详情窗口的 Skill 能力覆盖，区分「没有调用」与「日志无法判断」。
    func activitySkillCoverage(range: String, agent: String?) async
        -> [String: ActivityAgentCoverage] {
        let store = readStore
        return await withCheckedContinuation { continuation in
            queryQueue.async {
                var result: [String: ActivityAgentCoverage] = [:]
                let agents = agent.map { [$0] } ?? ScannerRegistry.all
                for name in agents {
                    let rows = (try? store.activitySummary(
                        rangeKey: range, agent: name, group: "skill", confidence: "all")) ?? []
                    result[name] = ActivityAgentCoverage(
                        capability: activityCapability(agent: name, category: "skills"),
                        calls: rows.reduce(0) { $0 + $1.calls },
                        exact: rows.reduce(0) { $0 + $1.exact },
                        derived: rows.reduce(0) { $0 + $1.derived })
                }
                continuation.resume(returning: result)
            }
        }
    }

    func activitySkillSummary(range: String, agent: String?, confidence: String) async
        -> [UsageStore.ActivitySummaryRow] {
        let store = readStore
        return await withCheckedContinuation { continuation in
            queryQueue.async {
                continuation.resume(returning: (try? store.activitySummary(
                    rangeKey: range, agent: agent, group: "skill", confidence: confidence)) ?? [])
            }
        }
    }

    func showInsightSession(tool:String,sessionID:String,tab:String = "overview") {
        let path=readStore.path, roots=scanRoots
        detailQueue.async { [weak self] in
            guard let row=try? UsageStore(path:path).sessions(rangeKey:"all",tool:tool,limit:300,query:sessionID,roots:roots).first(where:{$0.sessionID==sessionID}) else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                if !self.sessionKeys.contains(row.sessionKey) { self.sessionRows.insert(row, at: 0) }
                self.selection = .sessions
                self.selectedSessionID = row.sessionKey
                self.showSessionDetail(tab:tab)
            }
        }
    }

    /// 会话详情走查询队列：选中一行不应该在主线程读库（大库时会顿）。
    func sessionDetail(tool: String, sessionID: String) async -> UsageStore.SessionDetail? {
        let path = readStore.path, roots = scanRoots
        return await withCheckedContinuation { cont in
            detailQueue.async {
                cont.resume(returning: try? UsageStore(path:path).sessionDetail(tool: tool, sessionID: sessionID, roots: roots))
            }
        }
    }
}

/// 复用 queryQueue 专属只读连接与按 PRAGMA data_version 失效的内存快照，
/// 让概览里切换「今天 / 近 7 天 / 本月 / 全部」和 Agent 时跳过重复开库、检测与全量扫描。
private final class OverviewQueryLoader: @unchecked Sendable {
    struct ScopeKey: Hashable {
        let range: String
        let tool: String?
        let search: String
        let fullSessions: Bool
    }

    struct ScopeSnapshot {
        let rows: [UsageStore.ToolStats]
        let total: UsageStore.ToolStats
        let summary: UsageStore.TimeSummary
        let daily: [UsageStore.DailyRow]
        let yesterdaySameTimeTokens: Int64?
        let models: [UsageStore.ModelRow]
        let sessions: [UsageStore.SessionRow]
    }

    struct TodaySnapshot {
        let today: MenuBarToday
        let todayByTool: [String: Int64]
        let todayHours: [Double]
        let recent: [UsageStore.SessionRow]
    }

    struct LoadResult {
        let scope: ScopeSnapshot
        let today: TodaySnapshot
        let detect: [String: DetectInfo]?
        let dataVersion: Int64
        let zone: String
        let hour: Date
        let warmedScopes: [ScopeKey: ScopeSnapshot]
    }

    private let path: String
    private var store: UsageStore?
    private var dataVersion: Int64?
    private var zoneID: String?
    private var hourStamp: Date?
    private var dayStamp: Date?
    private var scopeCache: [ScopeKey: ScopeSnapshot] = [:]
    private var todayCache: TodaySnapshot?
    private var detectCache: [String: DetectInfo]?

    init(path: String) { self.path = path }

    func load(range: String, tool: String?, search: String, fullSessions: Bool,
              refreshDetect: Bool, roots: ScanRoots,
              cancellation: ExportCancellation) throws -> LoadResult {
        try cancellation.check()
        do {
            if store == nil { store = try UsageStore(path: path) }
            let store = store!
            try store.conn.execute("BEGIN")
            defer { try? store.conn.rollback() }
            // 先建立读快照，再读 PRAGMA data_version，才能感知其他连接的新提交。
            _ = try store.conn.queryOne("SELECT id FROM usage_events LIMIT 1")
            let version = try store.conn.scalarInt("PRAGMA data_version")
            let calendar = Calendar.current
            let now = Date()
            let currentZone = calendar.timeZone.identifier
            let currentDay = calendar.startOfDay(for: now)
            let currentHour = calendar.dateInterval(of: .hour, for: now)!.start

            if version != dataVersion || currentZone != zoneID || currentDay != dayStamp {
                dataVersion = version
                zoneID = currentZone
                dayStamp = currentDay
                hourStamp = currentHour
                scopeCache.removeAll()
                todayCache = nil
            } else if currentHour != hourStamp {
                hourStamp = currentHour
                scopeCache.removeAll()
                todayCache = nil
            }

            let key = ScopeKey(range: range, tool: tool, search: search, fullSessions: fullSessions)
            let fullKey = ScopeKey(range: range, tool: tool, search: search, fullSessions: true)
            let scopeSnapshot: ScopeSnapshot
            var dayAllDaily: [UsageStore.DailyRow]?
            if let hit = scopeCache[key] ?? (!fullSessions ? scopeCache[fullKey] : nil) {
                scopeSnapshot = hit
            } else {
                try cancellation.check()
                let (rows, total, summary) = try store.stats(rangeKey: range, tool: tool)
                try cancellation.check()
                let allDaily = try store.daily(rangeKey: range)
                if range == "day" { dayAllDaily = allDaily }
                let daily = tool.map { selected in allDaily.filter { $0.tool == selected } } ?? allDaily
                try cancellation.check()
                let yesterdayTokens: Int64? = range == "day"
                    ? try store.yesterdaySameTimeTokens(tool: tool)
                    : nil
                try cancellation.check()
                let models = try store.models(rangeKey: range, tool: tool)
                try cancellation.check()
                let sessions = try store.sessions(
                    rangeKey: range, tool: tool,
                    limit: AppState.sessionLimit,
                    query: search.isEmpty ? nil : search,
                    roots: fullSessions ? roots : nil,
                    includeMetadata: fullSessions, includeSpeedSamples: fullSessions)
                scopeSnapshot = ScopeSnapshot(
                    rows: rows, total: total, summary: summary,
                    daily: daily, yesterdaySameTimeTokens: yesterdayTokens,
                    models: models, sessions: sessions)
                scopeCache[key] = scopeSnapshot
            }

            var loadedDayStats: (rows: [UsageStore.ToolStats], total: UsageStore.ToolStats, summary: UsageStore.TimeSummary)?
            var loadedDayDaily: [UsageStore.DailyRow]?
            let todaySnapshot: TodaySnapshot
            if let cachedToday = todayCache {
                todaySnapshot = cachedToday
            } else {
                try cancellation.check()
                let dayStats = try store.stats(rangeKey: "day")
                let dayDaily = try dayAllDaily ?? store.daily(rangeKey: "day")
                loadedDayStats = dayStats
                loadedDayDaily = dayDaily
                let dayHours = AppState.hourBuckets(dayDaily)
                let recent = try store.sessions(rangeKey: "day", limit: 3, roots: roots)
                let today = MenuBarToday(
                    tokens: dayStats.total.tokens,
                    cost: dayStats.total.cost,
                    unpriced: dayStats.total.events > 0 && dayStats.total.unpriced == dayStats.total.events)
                let byTool = Dictionary(uniqueKeysWithValues: dayStats.rows.map { ($0.tool, $0.tokens) })
                todaySnapshot = TodaySnapshot(today: today, todayByTool: byTool,
                                              todayHours: dayHours, recent: recent)
                todayCache = todaySnapshot
            }

            // 默认在「近 7 天」启动时 TodaySnapshot 已查出今天的 stats/daily，
            // 顺手补齐「今天」的 models/sessions 轻量快照，首次点「今天」零延迟直出。
            if range == "week", tool == nil, search.isEmpty, !fullSessions {
                let dayKey = ScopeKey(range: "day", tool: nil, search: "", fullSessions: false)
                if scopeCache[dayKey] == nil, let dayStats = loadedDayStats, let dayDaily = loadedDayDaily {
                    try cancellation.check()
                    let dayYesterday = try store.yesterdaySameTimeTokens(tool: nil)
                    try cancellation.check()
                    let dayModels = try store.models(rangeKey: "day", tool: nil)
                    try cancellation.check()
                    let daySessions = try store.sessions(
                        rangeKey: "day", tool: nil,
                        limit: AppState.sessionLimit, query: nil,
                        roots: nil, includeMetadata: false)
                    scopeCache[dayKey] = ScopeSnapshot(
                        rows: dayStats.rows, total: dayStats.total, summary: dayStats.summary,
                        daily: dayDaily, yesterdaySameTimeTokens: dayYesterday,
                        models: dayModels, sessions: daySessions)
                }
            }

            let detect: [String: DetectInfo]?
            if refreshDetect || detectCache == nil {
                try cancellation.check()
                let scanned = ScanRunner(store: store, prices: .default, roots: roots).detectAll()
                detectCache = scanned
                detect = scanned
            } else {
                detect = nil
            }
            return LoadResult(scope: scopeSnapshot, today: todaySnapshot, detect: detect,
                              dataVersion: version, zone: currentZone, hour: currentHour,
                              warmedScopes: scopeCache)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            store = nil
            dataVersion = nil
            throw error
        }
    }
}

/// 在后台轮询队列上记录文件修改时间与体积，文件未变化时跳过磁盘读取与 JSON 解码。
private final class PollFileStateBox: @unchecked Sendable {
    enum Slot: Hashable { case settings, prices, publishState, publishHistory }

    private struct Stamp: Equatable {
        let exists: Bool
        let modified: TimeInterval
        let size: UInt64
    }

    private var stamps: [Slot: Stamp] = [:]

    func checkChanged(path: String, slot: Slot) -> Bool {
        let current = readStamp(path: path)
        if let previous = stamps[slot] {
            if previous == current { return false }
            stamps[slot] = current
            return true
        }
        // 首次轮询先记下基线（AppState.init 已加载过初始值），避免第 5 秒无故全量解码。
        stamps[slot] = current
        return false
    }

    private func readStamp(path: String) -> Stamp {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return Stamp(exists: false, modified: 0, size: 0)
        }
        let mod = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return Stamp(exists: true, modified: mod, size: size)
    }
}
