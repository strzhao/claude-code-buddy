import AppKit
import Combine

/// 候选导航活动区（D3/D6 统一混排后简化：typing 期恒 .instant）。
/// 决定 ↑↓ 跨区语义与 Enter 派发目标。
enum CandidateZone: Equatable {
    case pluginCandidates   // post-exec 候选输出通道区（隔离其他区）
    case instant            // 统一混排候选区（app/内置/社区插件单一列表）
    case aiRoute            // AI 路由候选兜底（lastRouteCandidates）
}

@MainActor
final class LauncherManager: ObservableObject {
    static let shared = LauncherManager()
    @Published private(set) var isVisible = false

    /// 执行阶段（task 008 追加）
    @Published private(set) var stage: LauncherStage = .idle

    /// 最近一次路由的候选列表（AI 流 submit 期填充，候选回调 C5 查找用）
    @Published private(set) var lastRouteCandidates: [PluginManifest] = []
    /// 最近一次路由选中的候选索引（task 008 改为哨兵 -1）
    @Published private(set) var lastRouteSelectedIndex: Int = -1
    /// 当前 calling/streaming 阶段使用的插件名（供 LauncherStatusFooter 显示）
    @Published private(set) var lastRoutePluginName: String?

    private lazy var launcherWindow: LauncherWindow = makeWindow()
    private var hostingController: LauncherHostingController?
    private var resignKeyObserver: NSObjectProtocol?
    private var isSetup = false

    /// 召唤 launcher 前的前台 app，hide() 时切回去（让光标继续回到原命令行/编辑器）
    private var previousFrontApp: NSRunningApplication?

    /// SC-12 防重入标志（独立于 stage，避免测试间 stage 残留影响）
    private var isSubmitting = false

    /// 缓存 secretStore，避免每次 submit 都 probe Keychain（lazy 在 setup() 中初始化一次）
    private lazy var secretStore: SecretStore? = try? SecretStoreFactory.create()

    /// 测试用：可注入 provider 工厂（默认走 ProviderFactory.create）
    /// 重要-2：production 路径不变，仅测试初始化时可替换
    var providerFactoryOverride: ((ProviderConfig, SecretStore) throws -> LauncherProvider)?

    /// 测试用：可注入 LauncherConfig（默认走 LauncherConfig.load() 读 ~/.buddy/launcher.json）。
    /// 必要性：submit/agent 路径依赖全局配置文件，而开发机常有真实配置，会让「无 provider」类
    /// 测试读到真实 provider 而非走 providerNotConfigured 路径（环境相关 flaky）。测试可注入
    /// .empty 强制无配置、或注入指定配置，使行为与机器上的 ~/.buddy 解耦。
    var configOverride: LauncherConfig?

    /// 测试用：可注入 router 工厂（默认走 LauncherRouter init）
    /// 红队/蓝队共同约定注入点，用于 SC-13/SC-14 mock candidates
    var routerFactoryOverride: ((PluginManager, LauncherProvider, String) -> LauncherRouter)?

    // MARK: - 即时候选管线（task 011 内置插件 → D3 统一混排）

    /// 统一混排候选列表（live 阶段：边输入边搜索；app + 内置 + 社区插件单一列表，C-UNIFIED-SCORE）
    @Published private(set) var instantActions: [LauncherAction] = []
    /// 即时候选选中索引（哨兵 -1；有候选时置 0）
    @Published private(set) var instantSelectedIndex: Int = -1
    /// 启动失败错误（呈现中文文案，修复 SUGGESTION-2）
    @Published private(set) var lastInstantError: LauncherError?
    /// 当前导航活动区（typing 期恒 .instant，D3.5）
    @Published private(set) var activeCandidateZone: CandidateZone = .instant

    /// 锁定的插件（两阶段：Tab/点击锁定 = 锁定 ≠ 执行，C-TAB-LOCK）。
    ///
    /// 进入：候选列表中插件行 Tab/点击显式锁定（D5 `lockPluginCandidate`）。
    /// 退出：esc / 输入框清空 / query 不再以 locked 的 name/keyword 开头 / 执行完成（C-ESC-EXIT）。
    /// 锁定后进入「参数输入态」：候选区隐藏，Enter 执行 `submitCommandDirect`（command mode）
    /// 或 `submitWithPlugin`（stdin/prompt mode，D4）。
    /// 「keyword+空格自动锁定」「唯一命中自动锁定」已退役（C-TAB-LOCK：不存在）。
    @Published var lockedCommand: PluginManifest?

    /// debounce Task（连续输入时 cancel 旧 Task）
    private var debounceTask: Task<Void, Never>?

    /// 测试注入点（SUGGESTION-1）：覆盖 Registry
    var registryOverride: BuiltinPluginRegistry?
    /// 最近一次 updateQuery 的原始输入（D1 插件行 perform 程序化执行入口用，与 Enter 分流同源）
    private(set) var currentQuery = ""
    /// 测试注入点（SUGGESTION-1）：覆盖 debounce 毫秒数（测试置 0 跳过等待）
    var instantDebounceMsOverride: Int?
    /// 测试注入点（I1）：覆盖 updateQuery 读取的 plugins 源（优先于 PluginManager.shared.list()）。
    /// 单测可注入 qzh manifest 构造「command + app 双命中」，不依赖真装插件/真 /Applications。
    var pluginsOverride: [PluginManifest]?
    /// 测试注入点（I6）：覆盖 submitCommandDirect 使用的 StdinExecutor（默认 .shared）。
    /// 红队 spy dispatch 调用次数，禁真起进程（C11 spy seam）。
    var stdinExecutorOverride: StdinExecutor?
    /// 测试注入点：覆盖 submitCommandDirect / submitWithCandidate 使用的 PluginManager（默认 .shared）。
    /// 单测可注入指向 tmpDir 的 PluginManager，不依赖 ~/.buddy/launcher-plugins 目录存在。
    var pluginManagerOverride: PluginManager?

    private init() {}

    #if DEBUG
    /// Test seam: 直接驱动 chip / 候选行隐藏路径所需的派生状态。
    /// 仅限 @testable XCTest 使用；生产代码绝不可调用。
    func _testSetActivePluginState(stage: LauncherStage, name: String?) {
        self.stage = stage
        self.lastRoutePluginName = name
    }
    #endif

    /// 测试用：重置共享单例的提交相关状态（isSubmitting + stage）。
    /// LauncherManager.shared 是跨测试共享的单例：submit() 入口有 `isSubmitting` 再入守卫
    /// （为 true 时返回空流），且 `stage` 会被前序 submit 留成 .error/.calling 等。这些状态
    /// 跨测试泄漏会让后续测试拿到空流或读到错误的初始 stage（顺序相关 flaky，CI 上尤其暴露）。
    /// submit/stage 相关测试可在 setUp 或开头调用本方法清状态。
    func resetSubmittingStateForTesting() {
        isSubmitting = false
        stage = .idle
    }

    private func makeWindow() -> LauncherWindow {
        let w = LauncherWindow()
        let hc = LauncherHostingController(manager: self)
        w.contentViewController = hc
        self.hostingController = hc
        // 注入毛玻璃背景（C1 契约）：contentViewController 设置后 contentView 已就绪
        w.installVisualEffect()

        // 失焦自动隐藏
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: w, queue: .main
        ) { [weak self] _ in self?.hide() }
        return w
    }

    /// AppDelegate 调用：注册全局快捷键 + 探针（仅执行一次）
    func setup() {
        guard !isSetup else { return }
        isSetup = true

        // 触发 launcherWindow lazy 初始化
        _ = launcherWindow

        // 触发 secretStore lazy 初始化（probe Keychain 一次，选择存储后端）
        _ = secretStore

        // T6 迁移：一次性幂等清理旧版（⌘⇧Space 默认时期）可能残留的不兼容 UserDefaults 值
        // 必须在 register 之前执行，确保库用新 default Ctrl+Space 重注册
        LauncherHotkey.migrateLegacyIfNeeded()

        // 注册全局快捷键
        LauncherHotkey.register { [weak self] in self?.toggle() }

        // 探针
        Task { @MainActor in
            let ok = await LauncherHotkey.probeIfNeeded()
            if !ok {
                // 探针失败 → 弹 KeyboardShortcuts.Recorder（task 005 增强；MVP 仅打日志）
                BuddyLogger.shared.warn("hotkey probe failed — user should reconfigure", subsystem: "launcher")
            }
        }

        // task 006: 注入 MarketHUD.shared（生产唯一注入点；同实例多次调用 no-op）
        MarketplaceManager.shared.configureHUD(MarketHUD.shared)

        // task 003 (market) 切换：MarketplaceManager 替换 installBundledPlugins
        // 顺序：先 migrateLegacy 老用户路径 → seedFromBundle 离线 fallback → syncFromRemote 后台拉
        Task.detached {
            do {
                try MarketplaceManager.shared.migrateLegacy()
                try await MarketplaceManager.shared.seedFromBundle()
                await MarketplaceManager.shared.syncFromRemote()
            } catch {
                BuddyLogger.shared.error("marketplace setup failed", subsystem: "launcher", meta: ["error": "\(error)"])
            }
        }

        // task 011：触发 AppIndex 首次后台扫描（fire-and-forget，不阻塞 UI）
        AppIndex.shared.refreshIfStale(ttl: 0)

        // 剪贴板历史：常驻 Timer 监听（幂等，不阻塞 UI）
        ClipboardHistoryService.shared.startMonitoring()
    }

    func show() {
        let w = launcherWindow
        // 记录召唤前的前台 app（Terminal/编辑器等），hide() 时切回去恢复光标位置
        // 排除 buddy app 自己，避免重新激活循环
        let myPID = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != myPID {
            previousFrontApp = front
        }
        // 召唤时清空残留路由状态：避免上次执行的候选行 / 选中项 / footer 文案在新会话开头闪现
        lastRouteCandidates = []
        lastRouteSelectedIndex = -1
        lastRoutePluginName = nil
        stage = .idle
        // 清空即时候选状态（task 011）
        instantActions = []
        instantSelectedIndex = -1
        lastInstantError = nil
        activeCandidateZone = .instant
        // C-ESC-EXIT 复位点：show 时清 lockedCommand（新会话不继承上次锁定）
        lockedCommand = nil
        debounceTask?.cancel()
        debounceTask = nil
        // 重置 panel 尺寸到初始小高度，避免上次执行后的大尺寸导致 centerOnScreen y 算偏高
        w.setContentSize(NSSize(width: LauncherConstants.windowWidth, height: LauncherConstants.windowMinHeight))
        w.centerOnScreen()
        isVisible = true   // 先更新状态，防止 makeKeyAndOrderFront 触发的通知在 isVisible=true 之前 hide()
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func hide() {
        // 防重入：hidesOnDeactivate=true 已让 NSPanel 在失焦时自动 orderOut，
        // didResignKeyNotification 观察者会再次调用 hide()；用 isVisible 短路防多次状态翻转
        // 重要：先设 isVisible=false，再调 orderOut(nil)，防止 orderOut 同步触发
        // didResignKeyNotification → observer 递归调 hide() 时绕过 guard 导致重复发布
        guard isVisible else { return }
        isVisible = false  // 先更新状态，防止 orderOut 触发的通知重入
        // 清空即时候选状态（task 011）
        instantActions = []
        instantSelectedIndex = -1
        lastInstantError = nil
        activeCandidateZone = .instant
        debounceTask?.cancel()
        debounceTask = nil
        launcherWindow.orderOut(nil)
        // 切回召唤前的前台 app（Terminal/编辑器等），光标继续回到原位置
        // 注：必须在 orderOut 后异步执行，否则 macOS 会忽略 activate 调用
        if let prev = previousFrontApp {
            previousFrontApp = nil
            DispatchQueue.main.async {
                prev.activate(options: [])
            }
        }
    }

    func toggle() {
        if isVisible { hide() } else { show() }
    }

    // MARK: - 统一混排候选管线（D2/D3，C-UNIFIED-SCORE）

    /// 统一混排候选（UI typing 期与 CLI debug candidates 共用，D9）：
    /// 1. 内置候选：registry 各插件 fan-out（无截断，含来源 priority）。
    /// 2. 插件候选：全部已启用社区插件（**不分 mode**）→ `UnifiedPluginScorer` 打分 >0 者
    ///    → 映射 `LauncherAction`（id="plugin:<name>"，subtitle=displaySummary，iconEmoji=manifest.icon）。
    ///    某个内置插件已经给出具体候选、并声明替代某个社区插件的通用行时（`replacesCommunityPluginRow`），
    ///    那个社区插件不再出行（2026-12-25，片段即时候选与 snip 插件）。
    /// 3. 合并 → D2 排序键（score desc, 来源稳定序 desc, title 字典序）→ 截 8。
    ///    （计算顺序是先内置后社区：第 2 步要知道哪些社区插件被替代；排列顺序不受计算顺序影响。）
    ///
    /// 来源稳定序（D2）：内置插件按既有 priority 降序（Calculator 200/Snippets 160/Paste 150/System 100/Screenshot 90），
    /// 社区插件视为 50，app（AppLauncher 候选，priority=0）视为 0 —— 同分时内置 > 社区插件 > app。
    func unifiedCandidates(
        for query: String,
        externalRegistry: BuiltinPluginRegistry? = nil
    ) async -> [LauncherAction] {
        guard !query.isEmpty else { return [] }

        var merged: [(action: LauncherAction, sourceRank: Int)] = []

        // 1. 内置候选（sourceRank = plugin priority；app = AppLauncher priority 0）
        //    先于社区插件计算：内置插件可以用具体候选替代某个社区插件的通用插件行（见第 2 步）。
        let registry = registryOverride ?? externalRegistry ?? BuiltinPluginRegistry.shared
        let builtin = await registry.scoredActions(for: query)
        // D1（C-BUILTIN-NO-DUP）：记录已有具体候选的 pluginId——这些插件不再产聚合行（零重复）
        let pluginIdsWithCandidates = Set(builtin.map(\.action.pluginId))
        // 已给出具体候选的内置插件所替代的社区插件名
        let replacedCommunityPlugins = Set(registry.plugins.compactMap { plugin -> String? in
            guard pluginIdsWithCandidates.contains(plugin.id) else { return nil }
            return plugin.replacesCommunityPluginRow
        })

        // 2. 社区插件候选（sourceRank = 50）
        let plugins = pluginsOverride ?? ((try? PluginManager.shared.list()) ?? [])
        for manifest in plugins {
            // 应用内候选已经覆盖了这个插件的用法：不再显示它的通用插件行，
            // 避免同一件事出现两行、回车却走到不同流程
            if replacedCommunityPlugins.contains(manifest.name) { continue }
            let s = UnifiedPluginScorer.score(query: query, manifest: manifest)
            guard s > 0 else { continue }
            let action = LauncherAction(
                id: "plugin:\(manifest.name)",
                title: manifest.name,
                subtitle: manifest.displaySummary,
                icon: nil,
                iconEmoji: manifest.icon,
                pluginId: manifest.name,
                score: s,
                perform: { [weak self] in
                    // D1：插件行 perform = 发起执行（与 Enter 分流同源；程序化/测试入口，
                    // 内部 consume 推进流，真实 UI 输出渲染走 View Enter 分流的 consume）
                    guard let self else { return }
                    let stream = self.executePluginCandidate(manifest, query: self.currentQuery)
                    Task { for await _ in stream {} }
                }
            )
            merged.append((action: action, sourceRank: Self.communityPluginSourceRank))
        }
        for pair in builtin {
            merged.append((action: pair.action, sourceRank: pair.priority))
        }

        // 2.5 内置插件聚合行（D1，C-BUILTIN-FUZZY-ROW）：模糊可命中插件中「无具体候选」者
        // 跑统一 scorer（name=plugin.id，keywords=pluginKeywords），命中 >0 产聚合行——
        // 部分词（pas/剪）也能发现内置插件；完整触发词时条目直显不重复霸屏。
        // perform 空闭包：分流层 builtin: 前缀拦截（submitInstantSelection），perform 通路不可达。
        for (plugin, keywords) in registry.fuzzyMatchablePlugins()
        where !pluginIdsWithCandidates.contains(plugin.id) {
            let s = UnifiedPluginScorer.score(query: query, name: plugin.id, keywords: keywords)
            guard s > 0 else { continue }
            let row = LauncherAction(
                id: "builtin:\(plugin.id)",
                title: plugin.id,
                subtitle: plugin.summary,
                icon: nil,
                iconEmoji: nil,
                pluginId: plugin.id,
                score: s,
                perform: {}
            )
            merged.append((action: row, sourceRank: plugin.priority))
        }

        // 3. D2 排序键 + 截断
        merged.sort { lhs, rhs in
            if lhs.action.score != rhs.action.score { return lhs.action.score > rhs.action.score }
            if lhs.sourceRank != rhs.sourceRank { return lhs.sourceRank > rhs.sourceRank }
            return lhs.action.title < rhs.action.title
        }
        return Array(merged.prefix(LauncherConstants.builtinActionsLimit).map(\.action))
    }

    /// 社区插件的来源稳定序（D2：priority 视为 50，低于内置 Calculator/Paste/System/Screenshot，
    /// 高于 app/launcher 0）
    nonisolated static let communityPluginSourceRank: Int = 50

    /// C7 契约：非空 query → debounce 后更新 instantActions（统一混排）；空 query → 立即清空。
    /// 连续输入时 cancel 旧 debounceTask，只有最后一次落地。
    /// D3：typing 期恒 .instant 单列表；「唯一命中自动锁定」「keyword+空格自动锁定」已退役
    /// （C-TAB-LOCK：仅 Tab/点击显式锁定）。
    func updateQuery(_ query: String) {
        currentQuery = query
        debounceTask?.cancel()
        guard !query.isEmpty else {
            instantActions = []
            instantSelectedIndex = -1
            lastRoutePluginName = nil
            activeCandidateZone = .instant
            // 清空输入 = esc 语义（C-ESC-EXIT）：退出锁定
            lockedCommand = nil
            return
        }

        // C-LOCK-STICKY（Tab 锁定粘性）：lockedCommand 非空时，query 仍以 locked 的
        // name/keyword 前缀开头（lockedPrefixStillMatched）→ 保持锁定，候选清空（参数态隔离），return；
        // 否则解锁落到正常匹配。
        if let locked = lockedCommand {
            if lockedPrefixStillMatched(query: query, manifest: locked) {
                instantActions = []
                instantSelectedIndex = -1
                return
            }
            lockedCommand = nil
        }

        let delayMs = instantDebounceMsOverride ?? LauncherConstants.instantDebounceMs
        debounceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if delayMs > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            }
            guard !Task.isCancelled else { return }
            // C-PARAM-ISOLATE：debounce 落地前再次校验锁定态（用户可能在等待期间退出锁定）
            if self.lockedCommand != nil {
                self.instantActions = []
                self.instantSelectedIndex = -1
                return
            }
            let acts = await self.unifiedCandidates(for: query)
            guard !Task.isCancelled else { return }
            self.instantActions = acts
            self.instantSelectedIndex = acts.isEmpty ? -1 : 0
            self.activeCandidateZone = .instant
        }
    }

    /// 键盘导航 instant 候选（C5 契约：instantActions 非空时生效）。
    func moveInstantSelection(up: Bool) {
        guard !instantActions.isEmpty else { return }
        let count = instantActions.count
        if up {
            instantSelectedIndex = instantSelectedIndex <= 0 ? count - 1 : instantSelectedIndex - 1
        } else {
            instantSelectedIndex = instantSelectedIndex >= count - 1 ? 0 : instantSelectedIndex + 1
        }
    }

    // MARK: - 插件锁定（D5，C-TAB-LOCK）

    /// Tab/点击锁定插件候选（D5，C-TAB-LOCK）：对 unified 列表中的插件行显式锁定该 manifest，
    /// 进入参数输入态（**不执行**）。复用原 selectCommandRouteCandidateForLock 语义：
    /// lockedCommand = manifest，候选隐藏 + instant 隔离。
    /// 仅插件行可锁；app/内置行 Tab 忽略（View 层保证只对插件行调用）。
    func lockPluginCandidate(_ manifest: PluginManifest) {
        lockedCommand = manifest
        instantActions = []
        instantSelectedIndex = -1
        activeCandidateZone = .instant
    }

    /// Tab 锁定核心（D5，C-TAB-LOCK）：统一列表选中行是插件行 → 锁定该 manifest，返回 true；
    /// app/内置行或无有效选中 → false（View 层 Tab 忽略）。View 的 .onKeyPress(.tab) 与测试共用此入口。
    @discardableResult
    func handleTabLock() -> Bool {
        guard instantActions.indices.contains(instantSelectedIndex) else { return false }
        let action = instantActions[instantSelectedIndex]
        // 内置插件聚合行：Tab 忽略（内置无参数语义；不加固守则重名场景下
        // resolvePluginCandidate 命中社区插件会误锁定，C-BUILTIN-TAB-NOLOCK）
        if action.id.hasPrefix("builtin:") { return false }
        guard let manifest = resolvePluginCandidate(pluginId: action.pluginId) else { return false }
        lockPluginCandidate(manifest)
        return true
    }

    /// Tab 锁定的测试入口（对齐 handleEscapeForTesting 惯例）。
    func handleTabForTesting() {
        _ = handleTabLock()
    }

    /// 锁定粘性判定（D3.6）：query 是否仍以 locked manifest 的 name/keyword 前缀开头
    /// （严格分隔：前缀后必须紧跟空白/标点/行尾；与 stripKeywordPrefix 同语义）。
    /// 空 query 不经此函数（updateQuery 空分支直接清锁，C-ESC-EXIT）。
    func lockedPrefixStillMatched(query: String, manifest: PluginManifest) -> Bool {
        let queryLower = query.lowercased()
        let prefixes = ([manifest.name] + manifest.keywords)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }
        for prefix in prefixes {
            let prefixLower = prefix.lowercased()
            guard queryLower.hasPrefix(prefixLower) else { continue }
            let after = query.index(query.startIndex, offsetBy: prefix.count)
            if after == query.endIndex {
                return true  // query 恰是 keyword 本身（行尾）
            }
            let nextChar = query[after]
            if nextChar.isWhitespace || nextChar.isPunctuation {
                return true
            }
        }
        return false
    }

    /// 键盘覆盖 instant 候选索引（C5）：clamp 到 [0, count-1]，空 list no-op。
    /// C-SCROLL-TO-SELECTION：供 LauncherInstantCandidateView 的 @Binding set 调用。
    func setInstantSelectedIndex(_ index: Int) {
        guard !instantActions.isEmpty else { return }
        let clamped = max(0, min(instantActions.count - 1, index))
        instantSelectedIndex = clamped
    }

    /// 切换当前导航活动区：pluginCandidates 通道 / aiRoute 兜底切换时调用。
    func setActiveCandidateZone(_ zone: CandidateZone) {
        activeCandidateZone = zone
    }

    /// 退出锁定（C-ESC-EXIT）：esc / 清空输入框时调用，仅清 `lockedCommand`，**不 hide 面板**。
    /// 注：清空输入框路径由 `updateQuery("")` 空分支自行清 lockedCommand，此方法主要服务 esc 分层。
    func clearLockedCommand() {
        lockedCommand = nil
    }

    /// 测试 seam：镜像 `LauncherInputView.handleEscape` 的退锁分支（C-ESC-EXIT），
    /// 供验收测试从 LauncherManager 直驱 esc 退锁（不经 UI onExitCommand）。
    /// lockedCommand 非空 → 仅清锁（不 hide，保留输入框）；空 → no-op（真实 hide 由 UI 层处理）。
    func handleEscapeForTesting() {
        if lockedCommand != nil {
            clearLockedCommand()
        }
    }

    /// 执行完成复位（C-EXEC-ON-ENTER 收尾 / .done 分支调用）：清 `lockedCommand`，回到初始候选态。
    func resetLockedCommandAfterDone() {
        lockedCommand = nil
    }

    /// C5 契约：若有选中的即时 action，执行并返回 true（已消费，不走 AI）；否则返回 false。
    /// 执行失败：设 lastInstantError + stage = .error（C6/C9）。
    @discardableResult
    func performSelectedInstantAction() -> Bool {
        guard instantActions.indices.contains(instantSelectedIndex) else { return false }
        let action = instantActions[instantSelectedIndex]
        clearInstantActions()
        do {
            try action.perform()
            hide()
        } catch let err as LauncherError {
            lastInstantError = err
            stage = .error
        } catch {
            lastInstantError = .appLaunchFailed(error.localizedDescription)
            stage = .error
        }
        return true
    }

    // MARK: - D4 Enter 分流（C-ENTER-EXEC，可测分流主体）

    /// instant 区选中行 Enter 的分流结果（D4/D5）：
    /// - `.performed`：app/内置行 → `performSelectedInstantAction()` 已执行（含 hide）。
    /// - `.stream`：插件行 → 按 mode 分发得到的执行流（command 零 LLM / stdin·prompt 走 LLM），
    ///   View 层消费该流并记录 callback（候选回调 C5 用）。manifest 供 callback 记录。
    /// - `.expandBuiltin(trigger)`：内置插件聚合行（`builtin:` 前缀）→ View 填触发词
    ///   （query = trigger）展开该插件具体候选（C-BUILTIN-EXPAND）。
    /// - `.notInstant`：无选中行（落 fallback AI 流）。
    enum InstantSelectionRoute {
        case performed
        case stream(AsyncStream<AgentEvent>, manifest: PluginManifest)
        case expandBuiltin(trigger: String)
        case notInstant
    }

    /// D5/D4 共用：pluginId → 已装社区插件 manifest 解析（pluginsOverride 优先，测试缝）。
    func resolvePluginCandidate(pluginId: String) -> PluginManifest? {
        if let override = pluginsOverride {
            return override.first { $0.name == pluginId }
        }
        let manager = pluginManagerOverride ?? PluginManager.shared
        return (try? manager.find(name: pluginId)) ?? nil
    }

    /// D1/D4 插件行统一执行入口（manifest 直达版）：command → submitCommandDirect（零 LLM）；
    /// stdin/prompt → submitWithPlugin。Enter 分流（submitInstantSelection）与插件行 perform 共用。
    func executePluginCandidate(_ manifest: PluginManifest, query: String) -> AsyncStream<AgentEvent> {
        if case .command = manifest.modeConfig {
            return submitCommandDirect(manifest, query: query)
        }
        return submitWithPlugin(manifest, query: query)
    }

    /// D4 分流主体（可测 seam；View 层 submit 只传 query 与消费结果）：
    /// instant 区选中行：
    /// 1. `pluginId` 命中某已装社区插件 manifest → 按 mode 分发：
    ///    - `.command` → `submitCommandDirect(manifest, query:)`（零 LLM、不经 provider 检查，C-ENTER-EXEC）
    ///    - `.stdin`/`.prompt` → `submitWithPlugin(manifest, query:)`（provider + LLM agent loop，
    ///      trust 检查在 withPlugin 分支已有）
    /// 2. 非插件（app/内置）→ `performSelectedInstantAction()` → `.performed`。
    /// 3. 无选中 → `.notInstant`（View 层落 fallback AI 流）。
    func submitInstantSelection(
        query: String,
        externalRegistry: BuiltinPluginRegistry? = nil
    ) -> InstantSelectionRoute {
        guard instantActions.indices.contains(instantSelectedIndex) else { return .notInstant }
        let action = instantActions[instantSelectedIndex]

        // 内置插件聚合行（`builtin:` 前缀）守卫：优先级最高——防社区插件重名（如 paste）时
        // resolvePluginCandidate 误分流到子进程插件（C-BUILTIN-EXPAND）。
        if action.id.hasPrefix("builtin:") {
            guard let match = builtinFuzzyPlugin(pluginId: action.pluginId, externalRegistry: externalRegistry),
                  let trigger = Self.bestTriggerWord(keywords: match.keywords, query: query) else {
                // 防御：找不到插件 / keywords 全空（D1 保证非空才可命中，此分支不可达）
                return .notInstant
            }
            return .expandBuiltin(trigger: trigger)
        }

        // 插件行判定：pluginId == manifest.name（unifiedCandidates 映射约定，D1）
        guard let plugin = resolvePluginCandidate(pluginId: action.pluginId) else {
            // app/内置行：perform 执行（C5 既有契约）
            return performSelectedInstantAction() ? .performed : .notInstant
        }

        clearInstantActions()
        // C-ENTER-EXEC：mode 分发统一经 executePluginCandidate（command → 零 LLM 直执行；
        // stdin/prompt → submitWithPlugin），与插件行 perform / 锁定态 Enter 同源
        return .stream(executePluginCandidate(plugin, query: query), manifest: plugin)
    }

    /// D5：builtin: 行 pluginId → 内置插件解析。解析链与 unifiedCandidates 逐字一致
    /// （registryOverride ?? externalRegistry ?? shared，QA Important 2 对齐——仅注入
    /// externalRegistry 的测试通路不再错落到 shared registry）。
    private func builtinFuzzyPlugin(
        pluginId: String,
        externalRegistry: BuiltinPluginRegistry?
    ) -> (plugin: any BuiltinPlugin, keywords: [String])? {
        let registry = registryOverride ?? externalRegistry ?? BuiltinPluginRegistry.shared
        return registry.fuzzyMatchablePlugins().first { $0.plugin.id == pluginId }
    }

    /// D5（C-BUILTIN-EXPAND）：内置插件展开触发词选择——对 query 档位分最高的 keyword
    /// （D2 scorer 逐 keyword 打分，keyword 通道无 name +30），同分取最短（贴合输入意图：
    /// pas → paste 而非 clipboard、剪 → 剪贴板）。纯函数；全不命中 → nil。
    static func bestTriggerWord(keywords: [String], query: String) -> String? {
        var best: (word: String, score: Int)?
        for kw in keywords {
            let s = UnifiedPluginScorer.score(query: query, name: "", keywords: [kw])
            guard s > 0 else { continue }
            if let b = best {
                if s > b.score || (s == b.score && kw.count < b.word.count) {
                    best = (kw, s)
                }
            } else {
                best = (kw, s)
            }
        }
        return best?.word
    }

    /// 清空即时候选（submit 落回 AI 流前调用，C5 契约）
    func clearInstantActions() {
        debounceTask?.cancel()
        debounceTask = nil
        instantActions = []
        instantSelectedIndex = -1
        activeCandidateZone = .instant
    }

    /// 键盘覆盖候选索引（C4 契约）：@MainActor + 空 list no-op + clamp
    /// clamp 到 [0, count-1]；负数 clamp 到 0，超出上界 clamp 到 count-1
    func setSelectedIndex(_ index: Int) {
        guard !lastRouteCandidates.isEmpty else { return }
        let clamped = max(0, min(lastRouteCandidates.count - 1, index))
        lastRouteSelectedIndex = clamped
    }

    /// 流式返回 AgentEvent，包含 provider/agent/工具执行的全部事件
    /// task 008：两阶段 publish 候选（narrowing → candidates+sentinel → routing → AI 完成 → calling → streaming）
    func submit(_ query: String) -> AsyncStream<AgentEvent> {
        // SC-12：防止重复提交（isSubmitting 为 true 时返回空流）
        guard !isSubmitting else {
            return AsyncStream { continuation in continuation.finish() }
        }

        // 先在 MainActor 上同步读出依赖（不在 detach 后访问 self）
        let config: LauncherConfig
        do {
            config = try configOverride ?? LauncherConfig.load()
        } catch {
            BuddyLogger.shared.error("submit: config load failed", subsystem: "launcher", meta: ["error": "\(error)"])
            isSubmitting = false
            stage = .error
            return Self.errorStream(.networkFailure(error))
        }
        // provider 可选：directChat/stdin/prompt 需要（command mode 走 submitCommandDirect，零 LLM，不经 submit）。
        let providerConfig = config.activeProvider.isEmpty
            ? nil
            : config.providers[config.activeProvider]
        let store = secretStore
        let factoryOverride = providerFactoryOverride
        let routerOverride = routerFactoryOverride

        // 提交前重置路由状态（在 MainActor 上同步）+ 开始 narrowing
        isSubmitting = true
        lastRouteCandidates = []
        lastRouteSelectedIndex = -1
        lastRoutePluginName = nil
        stage = .narrowing
        BuddyLogger.shared.info("submit start", subsystem: "launcher", meta: ["query": query])

        return AsyncStream { continuation in
            // Task.detached 离开 MainActor，避免阻塞 UI 线程（保留 task 003 结构）
            let task = Task.detached {
                // command mode 执行统一经 lockedCommand + submitCommandDirect（方案 B 两阶段，
                // C-LOCK-NOT-EXECUTE / C-EXEC-ON-ENTER）。submit() 仅在落回 AI 流时被调用
                // （command 已被 lockedCommand 在 LauncherInputView 拦截，不会进 submit）。
                // 故此处不再做 command 短路——旧短路段走 narrowCandidatesScored(contains) 判断
                // 唯一/strong 命中直接执行，与新「唯一命中=自动锁定≠执行」语义矛盾，已移除（T2 决策）。
                // 「无 provider 也能用 command」目标由 lockedCommand 自动锁 + submitCommandDirect（零 LLM）保留。

                // 非 command 短路：需 provider（directChat/aiSelect/stdin/prompt）
                guard let providerConfig = providerConfig, let store = store else {
                    BuddyLogger.shared.warn("submit: provider not configured", subsystem: "launcher")
                    await MainActor.run {
                        LauncherManager.shared.stage = .error
                        LauncherManager.shared.isSubmitting = false
                    }
                    continuation.yield(.error(.providerNotConfigured))
                    continuation.finish()
                    return
                }
                let provider: LauncherProvider
                do {
                    provider = try (factoryOverride ?? ProviderFactory.create)(providerConfig, store)
                } catch let err as LauncherError {
                    BuddyLogger.shared.error("submit: provider creation failed", subsystem: "launcher", meta: ["error": "\(err)"])
                    await MainActor.run {
                        LauncherManager.shared.stage = .error
                        LauncherManager.shared.isSubmitting = false
                    }
                    continuation.yield(.error(err))
                    continuation.finish()
                    return
                } catch {
                    BuddyLogger.shared.error("submit: provider creation failed (generic)", subsystem: "launcher", meta: ["error": "\(error)"])
                    await MainActor.run {
                        LauncherManager.shared.stage = .error
                        LauncherManager.shared.isSubmitting = false
                    }
                    continuation.yield(.error(.networkFailure(error)))
                    continuation.finish()
                    return
                }

                // task 008：两阶段路由
                let router = routerOverride?(PluginManager.shared, provider, providerConfig.model)
                    ?? LauncherRouter(
                        pluginManager: PluginManager.shared,
                        provider: provider,
                        routerModel: providerConfig.model
                    )

                // 第 1 阶段：同步 keyword 缩候选
                let candidates = router.narrowCandidates(query)

                // 第 1 次 @Published 变化：candidates + 哨兵 + 进入 routing
                await MainActor.run {
                    LauncherManager.shared.lastRouteCandidates = candidates
                    LauncherManager.shared.lastRouteSelectedIndex = -1
                    LauncherManager.shared.stage = candidates.isEmpty ? .calling : .routing
                }

                // 第 2 阶段：tool 路由（P4：selectWithTools 替代 pickWithAI）
                // candidates 已 keyword 缩候选；再排除 prompt mode（tool 集仅 stdin+command，设计文档约定）
                let decision: RouteDecision
                var extractedQuery: String?
                if candidates.isEmpty {
                    decision = .directChat
                } else {
                    let toolCandidates = candidates.filter { $0.promptConfig == nil }
                    if toolCandidates.isEmpty {
                        // 候选全是 prompt mode → 退回旧 aiSelect 文本路由（prompt mode 暂不作 tool）
                        do {
                            decision = try await router.pickWithAI(query: query, from: candidates)
                        } catch let err as LauncherError {
                            await MainActor.run {
                                LauncherManager.shared.stage = .error
                                LauncherManager.shared.isSubmitting = false
                            }
                            continuation.yield(.error(err))
                            continuation.finish()
                            return
                        } catch {
                            await MainActor.run {
                                LauncherManager.shared.stage = .error
                                LauncherManager.shared.isSubmitting = false
                            }
                            continuation.yield(.error(.networkFailure(error)))
                            continuation.finish()
                            return
                        }
                    } else {
                        do {
                            let result = try await router.selectWithTools(query: query, plugins: toolCandidates)
                            decision = result.decision
                            extractedQuery = result.extractedQuery
                        } catch let err as LauncherError {
                            await MainActor.run {
                                LauncherManager.shared.stage = .error
                                LauncherManager.shared.isSubmitting = false
                            }
                            continuation.yield(.error(err))
                            continuation.finish()
                            return
                        } catch {
                            await MainActor.run {
                                LauncherManager.shared.stage = .error
                                LauncherManager.shared.isSubmitting = false
                            }
                            continuation.yield(.error(.networkFailure(error)))
                            continuation.finish()
                            return
                        }
                    }
                }

                // 第 2 次 @Published 变化：AI 决策完成，更新 selectedIndex + 进入 calling
                await MainActor.run {
                    if let idx = candidates.firstIndex(where: {
                        if case .withPlugin(let m) = decision { return $0 == m }
                        return false
                    }) {
                        LauncherManager.shared.lastRouteSelectedIndex = idx
                    }
                    // 记录 calling 阶段的 plugin 名（用于 status footer 显示）
                    if case .withPlugin(let m) = decision {
                        LauncherManager.shared.lastRoutePluginName = m.name
                    } else {
                        LauncherManager.shared.lastRoutePluginName = nil
                    }
                    // directChat 或 hallucinate fallback 时 selectedIndex 保持 -1（哨兵）
                    LauncherManager.shared.stage = .calling
                }

                // 构造 tools 和 toolExecutor
                var tools: [AgentTool] = []
                var toolExecutor: (String, [String: AnyCodable]) async throws -> String = { _, _ in throw LauncherError.providerNotConfigured }

                switch decision {
                case .directChat:
                    // 默认流：单轮流式 + Buddy system prompt + 框架 meta tools（render-only 按钮）。
                    // 不走 LauncherAgent 的 execute-loop —— attach_action 是「声明按钮」非「执行动作」，
                    // 用 PromptExecutor 单轮路径收集 .action 后随文本一并展示。
                    BuddyLogger.shared.info("submit: directChat start", subsystem: "launcher", meta: ["query": query])
                    let promptExecutor = PromptExecutor(provider: provider, activeProviderModel: providerConfig.model)
                    let cfg = PromptConfig(
                        systemPrompt: DefaultAgentPrompt.system,
                        maxIterations: 1,
                        model: nil,
                        autoCopyToClipboard: false
                    )
                    await MainActor.run { LauncherManager.shared.stage = .streaming }
                    let directChatStart = Date()
                    do {
                        let result = try await promptExecutor.execute(query: query, config: cfg)
                        let durationMs = Int(Date().timeIntervalSince(directChatStart) * 1000)
                        if result.exitCode == 0 {
                            BuddyLogger.shared.info("submit: directChat success", subsystem: "launcher", meta: ["durationMs": durationMs])
                            continuation.yield(.text(result.stdout))
                            for action in result.actions {
                                continuation.yield(.action(action))
                            }
                        } else {
                            BuddyLogger.shared.info("submit: directChat non-zero exit", subsystem: "launcher", meta: ["exitCode": Int(result.exitCode), "durationMs": durationMs])
                            continuation.yield(.text(result.stderr))
                        }
                        continuation.yield(.done(reason: "end_turn"))
                    } catch let err as LauncherError {
                        BuddyLogger.shared.error("submit: directChat failed", subsystem: "launcher", meta: ["error": "\(err)"])
                        continuation.yield(.error(err))
                    } catch {
                        BuddyLogger.shared.error("submit: directChat failed (generic)", subsystem: "launcher", meta: ["error": "\(error)"])
                        continuation.yield(.error(.networkFailure(error)))
                    }
                    await MainActor.run {
                        LauncherManager.shared.stage = .idle
                        LauncherManager.shared.isSubmitting = false
                    }
                    continuation.finish()
                    return // directChat 单轮路径，跳过 LauncherAgent.run

                case .withPlugin(let manifest):
                    // trust check 提前到 mode 分支之前（stdin/prompt 都做）
                    let dir = try PluginManager.shared.pluginDir(for: manifest)
                    let executablePath = dir.appending(path: manifest.cmd)
                    let modeStr: String = {
                        switch manifest.modeConfig {
                        case .stdin: return "stdin"
                        case .command: return "command"
                        case .prompt: return "prompt"
                        }
                    }()
                    BuddyLogger.shared.info("submit: withPlugin entry", subsystem: "launcher", meta: ["plugin": manifest.name, "mode": modeStr])
                    let trusted = await TrustStore.shared.checkAndPrompt(
                        manifest, executablePath: executablePath
                    )
                    guard trusted else {
                        BuddyLogger.shared.warn("submit: withPlugin trust failed", subsystem: "launcher", meta: ["plugin": manifest.name])
                        continuation.yield(.error(.pluginNotTrusted(manifest.name)))
                        continuation.finish()
                        return
                    }

                    switch manifest.modeConfig {
                    case .stdin:
                        // 现有路径：toolExecutor 闭包 + LauncherAgent loop
                        tools = [manifest.toAgentTool()]
                        toolExecutor = { name, input in
                            guard name == manifest.name else {
                                throw LauncherError.pluginNotFound(name)
                            }
                            let pluginInput = PluginInput(
                                query: input["query"]?.value as? String ?? query,
                                sessionId: UUID().uuidString,
                                cwd: NSHomeDirectory()
                            )
                            let result = try await PluginDispatcher.shared.execute(
                                manifest,
                                pluginDir: dir,
                                input: pluginInput
                            )
                            return result.stdout
                        }
                    // 继续走下面 LauncherAgent.run

                    case .command:
                        // command mode bypass agent loop（零 LLM）：直接调 StdinExecutor，结果映射为
                        // AgentEvent.text（stdout 非空时）+ .image（图片通道）+ .done。
                        // 仿 prompt mode 结构（:496-532），但走 stdinExecutor 路径。
                        BuddyLogger.shared.info("submit: command mode entry", subsystem: "launcher", meta: ["plugin": manifest.name])
                        let dispatcher = PluginDispatcher(stdinExecutor: .shared)
                        // P4：优先用 LLM tool_call 提取的 extractedQuery；无则 strip keyword 前缀
                        // （如 LLM 提取 query="https://example.com" 直用；keyword 触发 "qr https://..." → strip）
                        let strippedQuery = extractedQuery ?? Self.stripKeywordPrefix(query, manifest: manifest)
                        let pluginInput = PluginInput(
                            query: strippedQuery,
                            sessionId: UUID().uuidString,
                            cwd: NSHomeDirectory()
                        )
                        await MainActor.run { LauncherManager.shared.stage = .streaming }
                        do {
                            let result = try await dispatcher.execute(manifest, pluginDir: dir, input: pluginInput)
                            if !result.stdout.isEmpty {
                                continuation.yield(.text(result.stdout))
                            }
                            if let imageData = result.image {
                                continuation.yield(.image(imageData))
                            }
                            if let candidates = result.candidates {
                                continuation.yield(.candidates(candidates))
                            }
                            continuation.yield(.done(reason: "end_turn"))
                        } catch let err as LauncherError {
                            continuation.yield(.error(err))
                        } catch {
                            continuation.yield(.error(.networkFailure(error)))
                        }
                        await MainActor.run {
                            LauncherManager.shared.stage = .idle
                            LauncherManager.shared.isSubmitting = false
                        }
                        continuation.finish()
                        return // command mode 提前 return，跳过 LauncherAgent.run

                    case .prompt:
                        // prompt mode bypass agent loop：直接调 PromptExecutor，结果映射为 AgentEvent.text
                        BuddyLogger.shared.info("submit: prompt mode entry", subsystem: "launcher", meta: ["plugin": manifest.name])
                        let promptExecutor = PromptExecutor(provider: provider, activeProviderModel: providerConfig.model)
                        let dispatcher = PluginDispatcher(stdinExecutor: .shared, promptExecutor: promptExecutor)
                        // strip 命中 keyword 前缀（如 "tr buddy" → "buddy"），避免 LLM 把 keyword 当 query
                        let strippedQuery = Self.stripKeywordPrefix(query, manifest: manifest)
                        let pluginInput = PluginInput(
                            query: strippedQuery,
                            sessionId: UUID().uuidString,
                            cwd: NSHomeDirectory()
                        )
                        do {
                            let result = try await dispatcher.execute(manifest, pluginDir: dir, input: pluginInput)
                            if result.exitCode == 0 {
                                continuation.yield(.text(result.stdout))
                                for action in result.actions {
                                    continuation.yield(.action(action))
                                }
                            } else {
                                // 错误时 stderr 作为用户可见文本展示（含"执行超时" / "执行失败:"）
                                continuation.yield(.text(result.stderr))
                            }
                            continuation.yield(.done(reason: "end_turn"))
                        } catch let err as LauncherError {
                            continuation.yield(.error(err))
                        } catch {
                            continuation.yield(.error(.networkFailure(error)))
                        }
                        // D2 bug fix: prompt mode 完成后 stage 必须归 .idle，否则 TextField 永远 disabled
                        // 注：lastRoutePluginName 保留到下次 submit/hide，让 chip 在结果展示期间持续显示
                        await MainActor.run {
                            LauncherManager.shared.stage = .idle
                            LauncherManager.shared.isSubmitting = false
                        }
                        continuation.finish()
                        return // prompt mode 提前 return，跳过 LauncherAgent.run
                    }
                }

                BuddyLogger.shared.info("submit: agent loop start", subsystem: "launcher", meta: ["model": providerConfig.model])
                let agent = LauncherAgent(
                    provider: provider,
                    tools: tools,
                    model: providerConfig.model,
                    toolExecutor: toolExecutor
                )

                var receivedFirstChunk = false
                for await event in agent.run(prompt: query, config: .default) {
                    // 首次 chunk 到达时切换到 streaming 态
                    if !receivedFirstChunk {
                        receivedFirstChunk = true
                        await MainActor.run { LauncherManager.shared.stage = .streaming }
                    }
                    continuation.yield(event)
                    // 流结束事件
                    if case .done = event {
                        await MainActor.run {
                            LauncherManager.shared.stage = .idle
                            // lastRoutePluginName 保留到下次 submit/hide
                            LauncherManager.shared.isSubmitting = false
                        }
                    }
                    if case .error = event {
                        await MainActor.run {
                            LauncherManager.shared.stage = .error
                            LauncherManager.shared.isSubmitting = false
                        }
                    }
                }
                // agent.run 完成但未收到 .done（正常流结束）
                await MainActor.run {
                    if LauncherManager.shared.stage == .streaming ||
                        LauncherManager.shared.stage == .calling {
                        LauncherManager.shared.stage = .idle
                        // lastRoutePluginName 保留到下次 submit/hide
                    }
                    LauncherManager.shared.isSubmitting = false
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
                Task { @MainActor in LauncherManager.shared.isSubmitting = false }
            }
        }
    }

    /// 用指定 plugin 直接执行（键盘选中候选后 Enter 触发，跳过 AI 路由阶段）
    /// task 008 / C5 契约：Enter 优先取 selectedIndex 候选
    func submitWithPlugin(_ manifest: PluginManifest, query: String) -> AsyncStream<AgentEvent> {
        let config: LauncherConfig
        do {
            config = try configOverride ?? LauncherConfig.load()
        } catch {
            BuddyLogger.shared.error("submitWithPlugin: config load failed", subsystem: "launcher", meta: ["plugin": manifest.name, "error": "\(error)"])
            stage = .error
            return Self.errorStream(.networkFailure(error))
        }
        guard !config.activeProvider.isEmpty,
              let providerConfig = config.providers[config.activeProvider] else {
            BuddyLogger.shared.warn("submitWithPlugin: provider not configured", subsystem: "launcher", meta: ["plugin": manifest.name])
            stage = .error
            return Self.errorStream(.providerNotConfigured)
        }
        guard let store = secretStore else {
            BuddyLogger.shared.error("submitWithPlugin: secretStore unavailable", subsystem: "launcher", meta: ["plugin": manifest.name])
            stage = .error
            return Self.errorStream(.secretStoreUnavailable)
        }
        let factoryOverride = providerFactoryOverride
        let executorOverride = stdinExecutorOverride

        // 直接进入 calling 阶段（跳过 narrowing/routing），记录 plugin 名
        lastRoutePluginName = manifest.name
        stage = .calling

        return AsyncStream { continuation in
            let task = Task.detached {
                let provider: LauncherProvider
                do {
                    provider = try (factoryOverride ?? ProviderFactory.create)(providerConfig, store)
                } catch let err as LauncherError {
                    BuddyLogger.shared.error("submitWithPlugin: provider creation failed", subsystem: "launcher", meta: ["plugin": manifest.name, "error": "\(err)"])
                    await MainActor.run { LauncherManager.shared.stage = .error }
                    continuation.yield(.error(err))
                    continuation.finish()
                    return
                } catch {
                    BuddyLogger.shared.error("submitWithPlugin: provider creation failed (generic)", subsystem: "launcher", meta: ["plugin": manifest.name, "error": "\(error)"])
                    await MainActor.run { LauncherManager.shared.stage = .error }
                    continuation.yield(.error(.networkFailure(error)))
                    continuation.finish()
                    return
                }

                let tools = [manifest.toAgentTool()]
                let toolExecutor: (String, [String: AnyCodable]) async throws -> String = { name, input in
                    guard name == manifest.name else {
                        throw LauncherError.pluginNotFound(name)
                    }
                    let dir = try PluginManager.shared.pluginDir(for: manifest)
                    let executablePath = dir.appending(path: manifest.cmd)
                    let trusted = await TrustStore.shared.checkAndPrompt(
                        manifest, executablePath: executablePath
                    )
                    guard trusted else {
                        throw LauncherError.pluginNotTrusted(manifest.name)
                    }
                    let pluginInput = PluginInput(
                        query: input["query"]?.value as? String ?? query,
                        sessionId: UUID().uuidString,
                        cwd: NSHomeDirectory()
                    )
                    let result = try await PluginDispatcher(stdinExecutor: executorOverride ?? .shared).execute(
                        manifest,
                        pluginDir: dir,
                        input: pluginInput
                    )
                    return result.stdout
                }

                let agent = LauncherAgent(
                    provider: provider,
                    tools: tools,
                    model: providerConfig.model,
                    toolExecutor: toolExecutor
                )

                var receivedFirstChunk = false
                for await event in agent.run(prompt: query, config: .default) {
                    if !receivedFirstChunk {
                        receivedFirstChunk = true
                        await MainActor.run { LauncherManager.shared.stage = .streaming }
                    }
                    continuation.yield(event)
                    if case .done = event {
                        await MainActor.run {
                            LauncherManager.shared.stage = .idle
                            // lastRoutePluginName 保留到下次 submit/hide
                        }
                    }
                    if case .error = event {
                        await MainActor.run { LauncherManager.shared.stage = .error }
                    }
                }
                await MainActor.run {
                    if LauncherManager.shared.stage == .streaming ||
                        LauncherManager.shared.stage == .calling {
                        LauncherManager.shared.stage = .idle
                        // lastRoutePluginName 保留到下次 submit/hide
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 选中回调重入（C5）：用户从候选列表选中某项后，以 `LauncherCandidate.selection` 为 PluginInput.selection
    /// 再次调用同一 **command mode** 插件，bypass LLM（零 provider/router/agent loop）。
    ///
    /// 契约（state.md ## 契约规约 C5）：
    ///   - 签名：`submitWithCandidate(_ manifest: PluginManifest, selection: String, query: String)`
    ///   - 执行权留插件：launcher 仅把 selection 透传给插件，**绝不**执行候选携带命令（C2 安全红线）
    ///   - 结果映射：同静态 command 短路（.text/.image/.candidates/.done），不含 stop/start 专属逻辑
    ///
    /// TOFU 不变（C6）：command trustKey = "command:" + SHA256(cmd+args+exeBytes)，不含 stdin/selection，
    /// 同二进制同 args ⇒ 回调 trustKey 不变，不重复弹框（TrustStore.checkAndPrompt 命中已信任记录直接 true）。
    ///
    /// 注：仅支持 command mode 回调（stdin/prompt 回调留待后续，见设计文档「不做」清单）。
    func submitWithCandidate(
        _ manifest: PluginManifest,
        selection: String,
        query: String
    ) -> AsyncStream<AgentEvent> {
        // command mode 才支持候选回调（stdin/prompt 走 LLM loop，语义不同）
        guard case .command = manifest.modeConfig else {
            BuddyLogger.shared.error("submitWithCandidate: not command mode", subsystem: "launcher", meta: ["plugin": manifest.name])
            return Self.errorStream(.pluginCrash(-1, "submitWithCandidate 仅支持 command mode 插件"))
        }

        // 直接进入 calling 阶段（跳过 narrowing/routing），记录 plugin 名
        lastRoutePluginName = manifest.name
        stage = .calling

        // 在 MainActor 上捕获 spy seam，避免 detached 跨 actor 访问（对称 submitCommandDirect L1110）
        let executorOverride = stdinExecutorOverride

        return AsyncStream { continuation in
            let task = Task.detached {
                // 解析插件目录（detached 内独立查，不依赖 submit 的窄结果）
                let dir: URL
                // 测试缝：pluginManagerOverride 优先，不依赖 ~/.buddy/launcher-plugins
                let pm = await MainActor.run { LauncherManager.shared.pluginManagerOverride ?? PluginManager.shared }
                do {
                    dir = try pm.pluginDir(for: manifest)
                } catch {
                    BuddyLogger.shared.error("submitWithCandidate: pluginDir failed", subsystem: "launcher", meta: ["plugin": manifest.name, "error": "\(error)"])
                    await MainActor.run {
                        LauncherManager.shared.stage = .error
                        LauncherManager.shared.isSubmitting = false
                    }
                    continuation.yield(.error((error as? LauncherError) ?? .networkFailure(error)))
                    continuation.finish()
                    return
                }
                let executablePath = dir.appending(path: manifest.cmd)
                // C6：trustKey 不含 selection，同二进制同 args ⇒ 已信任则不弹框
                let trusted = await TrustStore.shared.checkAndPrompt(manifest, executablePath: executablePath)
                guard trusted else {
                    BuddyLogger.shared.warn("submitWithCandidate: trust failed", subsystem: "launcher", meta: ["plugin": manifest.name])
                    continuation.yield(.error(.pluginNotTrusted(manifest.name)))
                    continuation.finish()
                    await MainActor.run {
                        LauncherManager.shared.stage = .idle
                        LauncherManager.shared.isSubmitting = false
                    }
                    return
                }
                // C4：selection 填入 PluginInput.selection，插件据此路由
                let pluginInput = PluginInput(
                    query: query,
                    sessionId: UUID().uuidString,
                    cwd: NSHomeDirectory(),
                    selection: selection
                )
                await MainActor.run { LauncherManager.shared.stage = .streaming }
                // C11/I6 spy seam：stdinExecutorOverride 优先于 .shared（对称 submitCommandDirect）
                let dispatcher = PluginDispatcher(stdinExecutor: executorOverride ?? .shared)
                do {
                    let result = try await dispatcher.execute(manifest, pluginDir: dir, input: pluginInput)
                    if !result.stdout.isEmpty {
                        continuation.yield(.text(result.stdout))
                        // T0 扩展 A（command autoCopy）：候选回调路径对称 submitCommandDirect（L1156-1169）。
                        // result.stdout 非空 + autoCopyToClipboard + 无新候选产物 → 框架代写系统剪贴板。
                        // 候选场景（result.candidates 非空）由用户后续选中决定，不在此 autoCopy
                        // （避免列候选时污染剪贴板）。
                        // 修 snip bug：选中片段候选 → 复制内容（不再删除），此 autoCopy 是复制生效的关键。
                        if manifest.autoCopyToClipboard && result.candidates == nil {
                            await MainActor.run {
                                CopyService.shared.copy(result.stdout)
                            }
                            await MainActor.run {
                                MarketHUD.shared.show(text: "已复制")
                            }
                        }
                    }
                    if let imageData = result.image {
                        continuation.yield(.image(imageData))
                    }
                    if let candidates = result.candidates {
                        continuation.yield(.candidates(candidates))
                    }
                    // exitCode != 0 且无任何产物 → stderr 作为用户可见文本（对称静态短路）
                    if result.exitCode != 0 && result.stdout.isEmpty
                        && result.image == nil && result.candidates == nil {
                        continuation.yield(.text(result.stderr.isEmpty ? "执行失败" : result.stderr))
                    }
                    continuation.yield(.done(reason: "end_turn"))
                } catch let err as LauncherError {
                    BuddyLogger.shared.error("submitWithCandidate: execute failed (LauncherError)", subsystem: "launcher", meta: ["plugin": manifest.name, "error": "\(err)"])
                    continuation.yield(.error(err))
                } catch {
                    BuddyLogger.shared.error("submitWithCandidate: execute failed (generic)", subsystem: "launcher", meta: ["plugin": manifest.name, "error": "\(error)"])
                    continuation.yield(.error(.networkFailure(error)))
                }
                await MainActor.run {
                    LauncherManager.shared.stage = .idle
                    LauncherManager.shared.isSubmitting = false
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// command 短路直接执行入口（C11 / D4 C-ENTER-EXEC）。
    ///
    /// `guard case .command`（非 command → errorStream(.pluginCrash)）→ prologue（stage=.calling +
    /// lastRoutePluginName）→ detached: trust checkAndPrompt
    /// → `PluginDispatcher(stdinExecutor: stdinExecutorOverride ?? .shared).execute` →
    /// yield `.text`/`.image`/`.candidates`/`.done` → stage streaming→idle。
    ///
    /// **零 provider / 零 LLM**（与 submitWithPlugin 区别：后者强制 provider + LLM agent loop，见 B1）。
    ///
    /// 用途（D4）：统一列表中选中 command 插件行 Enter → 经此入口直接执行（不经 AI 流），
    /// 子进程经 BUDDY_OUTPUT_CANDIDATES 回吐子候选 → pluginCandidates 通道。
    func submitCommandDirect(_ manifest: PluginManifest, query: String) -> AsyncStream<AgentEvent> {
        // C11：guard case .command（非 command → errorStream）
        guard case .command = manifest.modeConfig else {
            BuddyLogger.shared.error("submitCommandDirect: not command mode", subsystem: "launcher", meta: ["plugin": manifest.name])
            return Self.errorStream(.pluginCrash(-1, "submitCommandDirect 仅支持 command mode 插件"))
        }

        // prologue（MainActor 同步段）
        lastRoutePluginName = manifest.name
        // C5 回调查找：填 lastRouteCandidates，让"选中子候选（如关闭监控）"时 submit() 能按 name 找到 manifest。
        // 镜像 submit() command 短路 L350 的赋值；不填则回调路径 manifest=nil → 落 AI 流 → 执行失败。
        lastRouteCandidates = [manifest]
        stage = .calling
        // 在 MainActor 上捕获 spy seam，避免 detached 跨 actor 访问
        let executorOverride = stdinExecutorOverride

        return AsyncStream { continuation in
            let task = Task.detached {
                // 解析插件目录（测试缝：pluginManagerOverride 优先）
                let pm = await MainActor.run { LauncherManager.shared.pluginManagerOverride ?? PluginManager.shared }
                let dir: URL
                do {
                    dir = try pm.pluginDir(for: manifest)
                } catch {
                    BuddyLogger.shared.error("submitCommandDirect: pluginDir failed", subsystem: "launcher", meta: ["plugin": manifest.name, "error": "\(error)"])
                    await MainActor.run {
                        LauncherManager.shared.stage = .error
                        LauncherManager.shared.isSubmitting = false
                    }
                    continuation.yield(.error((error as? LauncherError) ?? .networkFailure(error)))
                    continuation.finish()
                    return
                }
                let executablePath = dir.appending(path: manifest.cmd)
                // TOFU 不变（C8）：command trustKey = "command:" + SHA256(cmd+args+exeBytes)
                let trusted = await TrustStore.shared.checkAndPrompt(manifest, executablePath: executablePath)
                guard trusted else {
                    BuddyLogger.shared.warn("submitCommandDirect: trust failed", subsystem: "launcher", meta: ["plugin": manifest.name])
                    continuation.yield(.error(.pluginNotTrusted(manifest.name)))
                    continuation.finish()
                    await MainActor.run {
                        LauncherManager.shared.stage = .idle
                        LauncherManager.shared.isSubmitting = false
                    }
                    return
                }
                // strip 命中 keyword 前缀（如 "qr https://..." → "https://..."）
                let strippedQuery = Self.stripKeywordPrefix(query, manifest: manifest)
                let pluginInput = PluginInput(
                    query: strippedQuery,
                    sessionId: UUID().uuidString,
                    cwd: NSHomeDirectory()
                )
                await MainActor.run { LauncherManager.shared.stage = .streaming }
                // C11/I6 spy seam：stdinExecutorOverride 优先于 .shared
                let dispatcher = PluginDispatcher(stdinExecutor: executorOverride ?? .shared)
                do {
                    let result = try await dispatcher.execute(manifest, pluginDir: dir, input: pluginInput)
                    if let card = result.card {
                        // W3 卡片通道：card 存在时 yield .card **替代** .text（错误契约：card 存在时
                        // 不 yield 文本，防同内容双份展示）。stdout 保留为降级兜底——旧版 app 不认识
                        // BUDDY_OUTPUT_CARD env，读不到 card 文件自然走 .text，天然向后兼容。
                        // autoCopy 挂在文本路径（无 card 才走），card 场景不代写剪贴板。
                        continuation.yield(.card(card))
                    } else if !result.stdout.isEmpty {
                        continuation.yield(.text(result.stdout))
                        // T0 扩展 A（command autoCopy）：command mode + autoCopyToClipboard + stdout 非空
                        // + 无候选产物 → 框架代写系统剪贴板（对称 prompt mode 的 autoCopy）。
                        // 候选场景（result.candidates 非空）由用户后续选中决定，不在此 autoCopy
                        // （避免列候选时污染剪贴板）。
                        if manifest.autoCopyToClipboard && result.candidates == nil {
                            await MainActor.run {
                                CopyService.shared.copy(result.stdout)
                            }
                            // AC-SNIPGUI-20 / 契约 C7：autoCopy 成功后显示 toast「已复制」（修 P0-2 零反馈）
                            // 复用 MarketHUD 右上角 5s 自隐 NSPanel；detached Task 内 MainActor.run 包裹
                            await MainActor.run {
                                MarketHUD.shared.show(text: "已复制")
                            }
                        }
                    }
                    if let imageData = result.image {
                        continuation.yield(.image(imageData))
                    }
                    if let candidates = result.candidates {
                        continuation.yield(.candidates(candidates))
                    }
                    // exitCode != 0 且无任何产物 → stderr 作为用户可见文本（对称静态短路）。
                    // W3 收口：card 存在即视为有产出（补 && card == nil，card 与兜底分支组合语义钉死）。
                    if result.exitCode != 0 && result.stdout.isEmpty
                        && result.image == nil && result.candidates == nil && result.card == nil {
                        continuation.yield(.text(result.stderr.isEmpty ? "执行失败" : result.stderr))
                    }
                    continuation.yield(.done(reason: "end_turn"))
                } catch let err as LauncherError {
                    BuddyLogger.shared.error("submitCommandDirect: execute failed (LauncherError)", subsystem: "launcher", meta: ["plugin": manifest.name, "error": "\(err)"])
                    continuation.yield(.error(err))
                } catch {
                    BuddyLogger.shared.error("submitCommandDirect: execute failed (generic)", subsystem: "launcher", meta: ["plugin": manifest.name, "error": "\(error)"])
                    continuation.yield(.error(.networkFailure(error)))
                }
                await MainActor.run {
                    LauncherManager.shared.stage = .idle
                    LauncherManager.shared.isSubmitting = false
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 同步生成单事件错误流（用于配置错误前置）
    nonisolated private static func errorStream(_ err: LauncherError) -> AsyncStream<AgentEvent> {
        AsyncStream { continuation in
            continuation.yield(.error(err))
            continuation.finish()
        }
    }

    /// Strip 命中 plugin 的 keyword 前缀（含 manifest.name），让 LLM 只看到真实查询内容。
    /// 示例：query="tr buddy", manifest.keywords=["tr","translate","翻译"] → 返回 "buddy"
    /// 长前缀优先匹配（避免 "translator" 被 "tr" 错切）。无前缀命中时返回原 query。
    ///
    /// W2 新增（2026-09-21）：query 是任一 keyword 的**非空真前缀**（如 "gc" ⊂ "gcli"、
    /// "限" ⊂ "限额"）→ 返回 ""。根因：搜索层给「query 是 name 前缀」800 分保证可发现，
    /// 但半截触发词若原样下发会被插件当条目名过滤词 → 误报「没有名称匹配」。
    /// 优先级（契约规约）：1) 既有「完整前缀 + 严格分隔 → 剥离剩余」；2) 新「半截触发词前缀 → ""」；3) 原样。
    nonisolated static func stripKeywordPrefix(_ query: String, manifest: PluginManifest) -> String {
        let candidates = ([manifest.name] + manifest.keywords)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }
        let queryLower = query.lowercased()
        for prefix in candidates {
            let prefixLower = prefix.lowercased()
            guard queryLower.hasPrefix(prefixLower) else { continue }
            // 严格分隔：前缀后必须紧跟空白 / 标点 / 行尾，避免 "trace" 被 "tr" 错切
            let after = query.index(query.startIndex, offsetBy: prefix.count)
            if after == query.endIndex {
                return ""  // query 就是 keyword 本身
            }
            let nextChar = query[after]
            if nextChar.isWhitespace || nextChar.isPunctuation {
                return String(query[after...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // 新分支：query 是某 keyword 的非空真前缀 → 用户只输入了半截触发词，无参数。
        // 放在既有剥离分支之后（优先级 2）；空 query 不命中（hasPrefix("") 恒真，需 !isEmpty 守卫）。
        if !queryLower.isEmpty {
            for prefix in candidates where prefix.lowercased().hasPrefix(queryLower) {
                return ""
            }
        }
        return query
    }
}
