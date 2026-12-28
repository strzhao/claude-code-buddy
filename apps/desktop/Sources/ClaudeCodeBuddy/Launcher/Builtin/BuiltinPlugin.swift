/// 内置插件协议：原生 in-process、直接动作（不走 LLM、不走子进程）。
/// @MainActor：live 管线全程在主线程（搜索是内存级 <5ms），规避 NSImage/闭包跨 actor 的 Sendable 问题。
/// C1 契约：新增内置插件只需实现此协议并注册，零侵入 LauncherManager。
@MainActor
protocol BuiltinPlugin {
    /// 稳定唯一 id（如 "app-launcher"），用于候选来源标记与去重 / UI 分组小节
    var id: String { get }

    /// 跨 plugin 仲裁优先级（高=靠前）。解释器型（确定性命中，如 calculator）给高值，
    /// 搜索型（fuzzy，如 app）给默认值 0。决定「都命中」时的分组顺序（C10）。
    var priority: Int { get }

    /// UI 分组小节标题（≥2 个 plugin 有结果时显示，如 "应用"/"计算"）
    var sectionTitle: String { get }

    /// C2：一句话人话摘要（设置页 / debug registry 首屏展示）。非空、面向用户。
    var summary: String { get }

    /// C2：详细说明（设置页详情展开看）。面向用户的人话描述。
    var description: String { get }

    /// D1（内置插件模糊接入统一混排）：参与 `UnifiedPluginScorer` 模糊命中的关键词。
    /// 非空者在「无具体候选」时于统一列表产聚合行（`builtin:<id>`，见 unifiedCandidates）。
    /// 空 = 不参与（等价未配置）。
    var pluginKeywords: [String] { get }

    /// 本插件已经给出具体候选时，不再显示这个社区插件的通用插件行（填社区插件名；nil = 不影响）。
    /// 用于应用内候选已经覆盖了该插件主要用法的场合：同一个人口只留一行，回车走同一套流程。
    var replacesCommunityPluginRow: String? { get }

    /// 是否作为独立条目出现在设置页「插件」的内置列表里。
    /// 从属于某个社区插件的内置能力返回 false：它跟随那个插件的启用状态，不单独提供开关。
    var isListedInSettings: Bool { get }

    /// 给定 query 返回已按本 plugin 内部 score 降序排序的候选动作。空/无匹配 query 返回 []。
    /// async 仅为未来插件（如剪贴板/网络）预留；AppLauncherPlugin 实现是内存级即时返回。
    func actions(for query: String) async -> [LauncherAction]
}

// MARK: - C2 默认实现（测试 mock 兼容）
//
// 协议声明 `summary`/`description`/`pluginKeywords` 为 required，但通过 extension 提供默认值，
// 避免破坏既有测试 mock（17 处实现 BuiltinPlugin 的测试桩无需逐个补字段）。
// 生产 4 个实现各自覆盖为真实人话文案（pluginKeywords 仅 PastePlugin 配置，D1）。
extension BuiltinPlugin {
    var summary: String { "" }
    var description: String { "" }
    var pluginKeywords: [String] { [] }
    var replacesCommunityPluginRow: String? { nil }
    var isListedInSettings: Bool { true }
}
