import AppKit

/// 片段即时候选内置插件。
///
/// 输入 `snip`（或 `片段` / `snippet`）后继续输入的内容就是筛选词（中间有没有空格都可以）。
/// 这里直接读片段库，按名称、keyword、分组、content 实时匹配并给出候选；回车把片段复制到
/// 剪贴板并关闭面板（内置候选的 perform 执行完面板自动隐藏，见 LauncherManager.performSelectedInstantAction）。
///
/// 为什么放在应用内：候选要跟着每一次按键刷新，必须是进程内的内存级查询，所以属于
/// 「内置保留边界」里的高频能力。snip 插件脚本继续保留，负责 `buddy run snip`、AI 工具调用
/// 和设置页里的片段管理面板，两边读写同一个 `~/.buddy/snippets.json`。
///
/// 与社区插件 snip 的关系：
/// - 只在 snip 插件已安装且启用时生效（停用插件后片段候选一并消失）；
/// - 已经给出片段候选时，不再显示 snip 的通用插件行（`replacesCommunityPluginRow`）；
/// - 设置页不单独列出（`isListedInSettings = false`），跟随 snip 插件的开关。
///
/// @MainActor：候选在主线程生成（片段库读写都在主线程串行，见 SnippetsService）。
@MainActor
final class SnippetInstantPlugin: BuiltinPlugin {

    static let shared = SnippetInstantPlugin()

    /// 对应的社区插件名（plugins/snip）。
    static let snipPluginName = "snip"

    /// 本插件的稳定 id，同时作为候选行的 pluginId。它不与任何社区插件同名，
    /// 所以在片段候选行上按 Tab 不会锁定到社区插件 snip（LauncherManager.handleTabLock 只认得同名的社区插件）。
    static let identifier = "snippets"

    /// 触发词，与 plugins/snip/plugin.json 的 keywords 一致（SnippetInstantPluginTests 守护）。
    static let triggers = ["snip", "片段", "snippet"]

    // MARK: - BuiltinPlugin 契约

    let id = SnippetInstantPlugin.identifier

    /// 高于剪贴板历史（150）：`snip …` 的查询里片段候选要排在最前面。
    let priority: Int = 160

    let sectionTitle = "片段"

    // C2：人话文案（debug registry 展示；设置页不单独列出本插件）
    let summary = "文本片段：输入 snip 后继续输入即可筛选，回车复制"
    let description = "在输入框敲 snip，会列出保存过的文本片段；接着输入名称、关键词或内容的一部分即可筛选，按回车把选中的片段复制到剪贴板。片段在「设置 › 插件 › snip」里管理。"

    /// 不参与模糊聚合行：发现 snip 这件事由社区插件 snip 自己的插件行负责。
    var pluginKeywords: [String] { [] }

    var replacesCommunityPluginRow: String? { Self.snipPluginName }

    var isListedInSettings: Bool { false }

    // MARK: - 依赖（测试 seam）

    /// 测试注入的片段库。为 nil 时不在这里固定引用，每次使用时才取 `SnippetsService.shared`，
    /// 这样测试替换 .shared 之后能立即生效。
    private let injectedService: SnippetsService?
    private let copyService: CopyService
    private let isSnipEnabled: () -> Bool

    private var snippetsService: SnippetsService {
        injectedService ?? .shared
    }

    /// 默认参数不在声明处引用 @MainActor 属性，统一在 init 内取值（参考 pattern 2026-06-19）。
    init(
        snippetsService: SnippetsService? = nil,
        copyService: CopyService? = nil,
        isSnipEnabled: (() -> Bool)? = nil
    ) {
        self.injectedService = snippetsService
        self.copyService = copyService ?? .shared
        self.isSnipEnabled = isSnipEnabled ?? { Self.communitySnipIsEnabled() }
    }

    /// 社区插件 snip 是否已安装且处于启用状态（`PluginManager.find` 会跳过带 `.disabled` 标记的插件）。
    static func communitySnipIsEnabled(manager: PluginManager = .shared) -> Bool {
        do {
            return try manager.find(name: snipPluginName) != nil
        } catch {
            return false
        }
    }

    // MARK: - actions(for:)

    /// query 处理流程：
    /// - 空查询，或 snip 插件未启用 → `[]`
    /// - 不是以触发词开头 → `[]`（与片段无关的查询不产生候选）
    /// - 触发词之后的部分是筛选词（可为空 = 列出全部）→ 匹配的片段各一行，最多 builtinActionsLimit 行
    func actions(for query: String) async -> [LauncherAction] {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // 先判断是不是 snip 查询（纯字符串比较），再去读插件目录：
        // 这个方法每次按键后都会被调用，与片段无关的查询不该多付一次目录扫描。
        guard !normalized.isEmpty, let trigger = Self.trigger(for: normalized) else { return [] }
        guard isSnipEnabled() else { return [] }
        let filter = String(normalized.dropFirst(trigger.count))
        let matches = snippetsService.match(filter)
        return matches.prefix(LauncherConstants.builtinActionsLimit).map { match in
            Self.action(for: match.item, score: match.score, copyService: copyService)
        }
    }

    /// 查询以某个触发词开头（不区分大小写）时返回该触发词。
    /// 多个触发词同时是前缀时取最长的：「snippet …」要按 snippet 切，不能按 snip 切，
    /// 否则筛选词会多出「pet」。
    static func trigger(for query: String) -> String? {
        let lower = query.lowercased()
        return triggers
            .filter { lower.hasPrefix($0) }
            .max { $0.count < $1.count }
    }

    /// 把一条片段变成候选行。perform 复制展开占位符后的内容（`{date}` / `{time}` / `{clipboard}`）。
    static func action(for item: SnippetItem, score: Int, copyService: CopyService) -> LauncherAction {
        let content = item.content
        return LauncherAction(
            id: "snippet.\(item.keyword)",
            title: item.displayTitle,
            subtitle: subtitle(for: item),
            icon: NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "文本片段"),
            iconEmoji: nil,
            pluginId: Self.identifier,
            score: score,
            perform: {
                copyService.copy(SnippetsService.expandPlaceholders(content))
            }
        )
    }

    /// 候选行副标题：有名称时先带 keyword（方便记住触发词），后面是内容的单行预览。
    static func subtitle(for item: SnippetItem) -> String? {
        var parts: [String] = []
        if item.name != nil {
            parts.append(item.keyword)
        }
        let preview = Self.preview(of: item.content)
        if !preview.isEmpty {
            parts.append(preview)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 内容的单行预览：换行和连续空白压成一个空格，超过 60 个字符截断并加省略号。
    static func preview(of content: String) -> String {
        let collapsed = content.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let limit = 60
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }
}
