import Foundation

struct PluginManifest: Codable, Equatable {
    let name: String
    let version: String
    let description: String
    /// C1：一句话人话摘要（可选）。展示层经 `displaySummary` 降级，永不拿到空值。
    /// 加载层不拒绝无 summary 的插件（向后兼容，不破坏用户现有插件）。
    let summary: String?
    /// C-ICON-FIELD：emoji 图标（可选，约定单字符但不强制）。
    /// 候选行渲染优先级：icon(NSImage) → iconEmoji(Text) → SF Symbol fallback。
    /// decode `decodeIfPresent ?? nil`，旧 plugin.json 缺字段不导致整体 decode 失败（向后兼容铁律）。
    let icon: String?
    let keywords: [String]
    let timeout: Int?
    let modeConfig: PluginModeConfig
    /// 可选 JSON Schema（opt-in）：插件作者声明结构化参数契约（type/properties/required）。
    /// toAgentTool() 优先用 parameters 作为 tool inputSchema（强制顶层 type:object），
    /// 缺失→nil→回退固定 {query} 契约。decodeIfPresent 向后兼容旧 plugin.json。
    let parameters: [String: AnyCodable]?
}

enum PluginModeConfig: Equatable {
    case stdin(StdinConfig)
    case prompt(PromptConfig)
    case command(CommandConfig)
    // 注意：故意不声明 Codable，由 PluginManifest 自定义 init/encode 负责序列化
    // （enum 关联值的 Codable 自动合成会要求特定 case 格式，加上反而引发编译错误）
}

struct StdinConfig: Codable, Equatable {
    let cmd: String
    let args: [String]  // decode 时 decodeIfPresent ?? [] 容旧格式
    let env: [String: String]?
    let requiredPath: [String]?
    /// M1（依赖声明）：作者申明的外部依赖列表。
    /// decode 时 decodeIfPresent ?? []（向后兼容无 deps 字段的 legacy 插件 → 空数组）。
    let deps: [PluginDep]
}

struct PromptConfig: Codable, Equatable {
    let systemPrompt: String
    let maxIterations: Int
    let model: String?
    let autoCopyToClipboard: Bool
}

/// command mode：零 LLM、bypass agent loop，子进程直接产出（含可选图片通道）。
/// 与 StdinConfig 同构（cmd/args/env/requiredPath/deps），复用 cmd 路径校验。
struct CommandConfig: Codable, Equatable {
    let cmd: String
    let args: [String]              // decode 时 decodeIfPresent ?? [] 容旧格式
    let env: [String: String]?
    let requiredPath: [String]?
    /// M1（依赖声明）：作者申明的外部依赖列表。与 StdinConfig.deps 同语义。
    let deps: [PluginDep]
    /// T0 扩展 A（command autoCopy）：command mode 命中后框架自动把 stdout 写系统剪贴板。
    /// 对称 PromptConfig.autoCopyToClipboard。decodeIfPresent ?? false（向后兼容旧 plugin.json → 行为不变）。
    /// trustKey 不含此字段（改 autoCopy 不失效旧 trust，期望行为）。
    let autoCopyToClipboard: Bool
    /// 输出按原文显示（2026-12-25 新增，可选）：stdout 不走 Markdown 渲染，原样用等宽字体显示。
    /// 适合「取出的就是用户要的文本」的插件（如 snip）——Markdown 会把网址变成链接、
    /// 把星号变成斜体，面板里看到的和复制到的内容不一致。decodeIfPresent ?? false（旧 plugin.json 行为不变）。
    let plainOutput: Bool

    /// 显式 init：autoCopyToClipboard / plainOutput 默认 false（向后兼容现有 memberwise 调用点）。
    init(cmd: String, args: [String], env: [String: String]? = nil,
         requiredPath: [String]? = nil, deps: [PluginDep] = [],
         autoCopyToClipboard: Bool = false, plainOutput: Bool = false) {
        self.cmd = cmd
        self.args = args
        self.env = env
        self.requiredPath = requiredPath
        self.deps = deps
        self.autoCopyToClipboard = autoCopyToClipboard
        self.plainOutput = plainOutput
    }
}

/// M1（依赖声明 schema）：插件作者在 plugin.json 申明的外部依赖。
///
/// 与 `requiredPath` 关系：requiredPath 是通用命令存在性检查（旧机制，仅校验命令存在）；
/// deps.check 等价但携带安装元数据（brew 映射 + 人话 label），供首次权限弹框展示 + 自动安装。
/// DependencyResolver 合并两者按 check 名去重。
///
/// 字段：
/// - `check`：命令存在性检查名（如 "qrencode"），边界值 count >= 1。
/// - `brew`：Homebrew 包名（如 "qrencode"）；nil = 无 brew 映射（只能手动装）。
/// - `label`：人话描述给用户看（如 "二维码生成库"）；nil = 无描述。
///
/// Codable 向后兼容：PluginManifest decode 时 `deps: decodeIfPresent ?? []`。
struct PluginDep: Codable, Equatable {
    let check: String
    let brew: String?
    let label: String?

    init(check: String, brew: String? = nil, label: String? = nil) {
        self.check = check
        self.brew = brew
        self.label = label
    }

    private enum CodingKeys: String, CodingKey { case check, brew, label }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedCheck = try c.decode(String.self, forKey: .check)
        // 契约边界值 PluginDep.check: count >= 1（空 check 拒绝，防恶意/手误空依赖名）
        guard !decodedCheck.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .check, in: c, debugDescription: "PluginDep.check must be non-empty (count >= 1)")
        }
        check = decodedCheck
        let decodedBrew = try c.decodeIfPresent(String.self, forKey: .brew)
        if let brewValue = decodedBrew, !brewValue.isEmpty {
            // B1 安全：brew 包名字符白名单（brew 走 /bin/sh -c，防 shell 注入）
            // 允许 Homebrew 包名规范：字母数字 . _ + - /（含 tap/name 如 homebrew/cask/foo）
            let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._+-/@")
            guard brewValue.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
                throw DecodingError.dataCorruptedError(forKey: .brew, in: c, debugDescription: "PluginDep.brew 包名含非法字符（仅允许字母数字 . _ + - /，防 shell 注入）")
            }
        }
        brew = decodedBrew
        label = try c.decodeIfPresent(String.self, forKey: .label)
    }
}

// MARK: - Codable

extension PluginManifest {
    enum CodingKeys: String, CodingKey {
        case name, version, description, summary, keywords, timeout, mode
        case cmd, args, env, requiredPath
        case systemPrompt, maxIterations, model, autoCopyToClipboard
        case deps
        case plainOutput
        case parameters
        case icon
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        version = try c.decode(String.self, forKey: .version)
        description = try c.decode(String.self, forKey: .description)
        // C1：summary 可选，缺失返回 nil（向后兼容旧 plugin.json）
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        // C-ICON-FIELD：icon 可选，缺失/null 返回 nil（向后兼容旧 plugin.json，整体 decode 不失败）
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        keywords = try c.decodeIfPresent([String].self, forKey: .keywords) ?? []
        timeout = try c.decodeIfPresent(Int.self, forKey: .timeout)

        let mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "stdin"
        switch mode {
        case "stdin":
            modeConfig = .stdin(StdinConfig(
                cmd: try c.decode(String.self, forKey: .cmd),
                args: try c.decodeIfPresent([String].self, forKey: .args) ?? [],
                env: try c.decodeIfPresent([String: String].self, forKey: .env),
                requiredPath: try c.decodeIfPresent([String].self, forKey: .requiredPath),
                // M1：deps 可选（decodeIfPresent ?? []），向后兼容无 deps 字段的 legacy 插件
                deps: try c.decodeIfPresent([PluginDep].self, forKey: .deps) ?? []
            ))
        case "prompt":
            modeConfig = .prompt(PromptConfig(
                systemPrompt: try c.decode(String.self, forKey: .systemPrompt),
                maxIterations: try c.decodeIfPresent(Int.self, forKey: .maxIterations) ?? 1,
                model: try c.decodeIfPresent(String.self, forKey: .model),
                autoCopyToClipboard: try c.decodeIfPresent(Bool.self, forKey: .autoCopyToClipboard) ?? false
            ))
        case "command":
            modeConfig = .command(CommandConfig(
                cmd: try c.decode(String.self, forKey: .cmd),
                args: try c.decodeIfPresent([String].self, forKey: .args) ?? [],
                env: try c.decodeIfPresent([String: String].self, forKey: .env),
                requiredPath: try c.decodeIfPresent([String].self, forKey: .requiredPath),
                // M1：deps 可选（decodeIfPresent ?? []），同 stdin
                deps: try c.decodeIfPresent([PluginDep].self, forKey: .deps) ?? [],
                // T0 扩展 A：autoCopyToClipboard 可选（对称 prompt mode），向后兼容旧 plugin.json
                autoCopyToClipboard: try c.decodeIfPresent(Bool.self, forKey: .autoCopyToClipboard) ?? false,
                // 输出按原文显示：可选，旧 plugin.json 缺字段 = false
                plainOutput: try c.decodeIfPresent(Bool.self, forKey: .plainOutput) ?? false
            ))
        default:
            throw LauncherError.pluginManifestInvalid("unknown mode: \(mode)")
        }
        // P1：parameters 可选 JSON Schema，缺失→nil（向后兼容旧 plugin.json）
        parameters = try c.decodeIfPresent([String: AnyCodable].self, forKey: .parameters)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(version, forKey: .version)
        try c.encode(description, forKey: .description)
        try c.encodeIfPresent(summary, forKey: .summary)
        // C-ICON-FIELD：icon 可选，nil 时不序列化（与 legacy 产物一致）
        try c.encodeIfPresent(icon, forKey: .icon)
        try c.encode(keywords, forKey: .keywords)
        try c.encodeIfPresent(timeout, forKey: .timeout)
        switch modeConfig {
        case .stdin(let cfg):
            try c.encode("stdin", forKey: .mode)
            try c.encode(cfg.cmd, forKey: .cmd)
            try c.encode(cfg.args, forKey: .args)
            try c.encodeIfPresent(cfg.env, forKey: .env)
            try c.encodeIfPresent(cfg.requiredPath, forKey: .requiredPath)
            // M1：deps 非空才 encode（空数组等价于无字段，保持与 legacy 产物一致）
            if !cfg.deps.isEmpty { try c.encode(cfg.deps, forKey: .deps) }
        case .prompt(let cfg):
            try c.encode("prompt", forKey: .mode)
            try c.encode(cfg.systemPrompt, forKey: .systemPrompt)
            try c.encode(cfg.maxIterations, forKey: .maxIterations)
            try c.encodeIfPresent(cfg.model, forKey: .model)
            try c.encode(cfg.autoCopyToClipboard, forKey: .autoCopyToClipboard)
        case .command(let cfg):
            try c.encode("command", forKey: .mode)
            try c.encode(cfg.cmd, forKey: .cmd)
            try c.encode(cfg.args, forKey: .args)
            try c.encodeIfPresent(cfg.env, forKey: .env)
            try c.encodeIfPresent(cfg.requiredPath, forKey: .requiredPath)
            // M1：deps 非空才 encode（同 stdin）
            if !cfg.deps.isEmpty { try c.encode(cfg.deps, forKey: .deps) }
            // T0 扩展 A：autoCopyToClipboard 非 false 才 encode（保持与 legacy 产物一致；false 省略）
            if cfg.autoCopyToClipboard { try c.encode(cfg.autoCopyToClipboard, forKey: .autoCopyToClipboard) }
            // plainOutput 为 true 才写出（与 legacy 产物一致）
            if cfg.plainOutput { try c.encode(cfg.plainOutput, forKey: .plainOutput) }
        }
        // P1：parameters 可选，nil 时不序列化（与 legacy 产物一致）
        try c.encodeIfPresent(parameters, forKey: .parameters)
    }
}

// MARK: - Validation (mode-aware)

extension PluginManifest {
    func validate(againstDirName dirName: String) throws {
        let dirNameLastSegment = dirName.split(separator: "-").last.map(String.init) ?? dirName
        guard name == dirName || name == dirNameLastSegment else {
            throw LauncherError.pluginManifestInvalid("name '\(name)' 与目录名 '\(dirName)' 不一致")
        }
        if let t = timeout {
            guard t >= 1, t <= LauncherConstants.pluginMaxTimeoutSec else {
                throw LauncherError.pluginManifestInvalid("timeout \(t) 必须在 [1, \(LauncherConstants.pluginMaxTimeoutSec)]")
            }
        }
        switch modeConfig {
        case .stdin(let cfg):
            guard !cfg.cmd.hasPrefix("/") else {
                throw LauncherError.pluginManifestInvalid("cmd '\(cfg.cmd)' 不能是绝对路径")
            }
            guard !cfg.cmd.contains("/.."), !cfg.cmd.contains("../") else {
                throw LauncherError.pluginManifestInvalid("cmd '\(cfg.cmd)' 不能包含 ..")
            }
            if let paths = cfg.requiredPath, paths.count > LauncherConstants.pluginRequiredPathMaxCount {
                throw LauncherError.pluginManifestInvalid(
                    "requiredPath 数组长度 \(paths.count) 超过上限 \(LauncherConstants.pluginRequiredPathMaxCount)"
                )
            }
        case .prompt(let cfg):
            guard !cfg.systemPrompt.isEmpty else {
                throw LauncherError.pluginManifestInvalid("prompt mode 的 systemPrompt 不能为空")
            }
            guard cfg.systemPrompt.utf8.count <= LauncherConstants.promptMaxSystemPromptBytes else {
                throw LauncherError.pluginManifestInvalid(
                    "systemPrompt 超过 \(LauncherConstants.promptMaxSystemPromptBytes) 字节"
                )
            }
            guard cfg.maxIterations >= 1, cfg.maxIterations <= LauncherConstants.promptMaxIterations else {
                throw LauncherError.pluginManifestInvalid(
                    "maxIterations 必须在 [1, \(LauncherConstants.promptMaxIterations)]"
                )
            }
        case .command(let cfg):
            // 复用 stdin cmd 校验（禁绝对路径 / ..，参考 patterns/2026-05-26-plugin-manifest-validation-path-traversal）
            guard !cfg.cmd.hasPrefix("/") else {
                throw LauncherError.pluginManifestInvalid("cmd '\(cfg.cmd)' 不能是绝对路径")
            }
            guard !cfg.cmd.contains("/.."), !cfg.cmd.contains("../") else {
                throw LauncherError.pluginManifestInvalid("cmd '\(cfg.cmd)' 不能包含 ..")
            }
            if let paths = cfg.requiredPath, paths.count > LauncherConstants.pluginRequiredPathMaxCount {
                throw LauncherError.pluginManifestInvalid(
                    "requiredPath 数组长度 \(paths.count) 超过上限 \(LauncherConstants.pluginRequiredPathMaxCount)"
                )
            }
        }
    }

    var effectiveTimeout: Int { timeout ?? LauncherConstants.pluginDefaultTimeoutSec }
}

// MARK: - D8.2 有效触发词（单字过滤）
extension PluginManifest {
    /// 有效触发词（D8.2，C-NO-REGRESS ⑥）：长度 ≥2 的 keyword（trim 后）。
    ///
    /// 单字 keyword（如 qr 的「码」）不作为任何 LLM 触发锚点——tool description 的触发词列表
    /// 与路由 system prompt 的 `(keywords: ...)` 拼接一律经此访问器，让「密码」「验证码」
    /// 不再因单字锚点误导 LLM 选中 qr（修 2026-07-01 已知限制的 AI 流通道）。
    /// 多字 keyword（「二维码」等）不受影响。
    var effectiveTriggerKeywords: [String] {
        keywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 }
    }
}

// MARK: - C1 displaySummary 降级（SOURCE OF TRUTH: PluginManifest.displaySummary）
extension PluginManifest {    /// 展示用 summary 取值优先级（C1 契约）：
    /// 1. `summary` 非空（trim 后）→ 用 summary
    /// 2. 否则取 `description` 首句（按中文句号 `。` / 英文句号 `.` / 换行切第一段，trim）
    /// 3. 都空 → 用 `name`
    /// **展示层永远拿到非空 summary**。CLI mirror `cliDisplaySummary`（main.swift）须与此同语义（C5 双绑）。
    var displaySummary: String {
        if let s = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return s
        }
        let descFirst = firstSentence(of: description)
        if !descFirst.isEmpty { return descFirst }
        return name
    }

    /// 取字符串首句：按 `。`/`.`/换行切第一段并 trim。
    /// 与 CLI mirror `cliFirstSentence` 同切分语义（C5）。
    private func firstSentence(of text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // 按首次出现的分隔符切第一段
        var cutIndex: String.Index?
        for sep in ["。", "\n", ". "] {
            if let range = trimmed.range(of: sep) {
                if let existing = cutIndex {
                    if range.lowerBound < existing { cutIndex = range.lowerBound }
                } else {
                    cutIndex = range.lowerBound
                }
            }
        }
        // 单字符句号 "." 仅在它后跟空格/换行/结尾时算句末（避免切 "3.14" 这类小数）；
        // 上面已处理 ". "（带空格），这里处理句末单独 "." 的情况
        if trimmed.hasSuffix(".") {
            let suffixIdx = trimmed.index(before: trimmed.endIndex)
            if let existing = cutIndex {
                if suffixIdx < existing { cutIndex = suffixIdx }
            } else {
                cutIndex = suffixIdx
            }
        }
        if let idx = cutIndex {
            return String(trimmed[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }
}

extension PluginManifest {
    /// 仅 stdin mode 返回非 nil
    var stdinConfig: StdinConfig? {
        if case .stdin(let c) = modeConfig { return c }
        return nil
    }
    /// 仅 prompt mode 返回非 nil
    var promptConfig: PromptConfig? {
        if case .prompt(let c) = modeConfig { return c }
        return nil
    }
    /// 仅 command mode 返回非 nil
    var commandConfig: CommandConfig? {
        if case .command(let c) = modeConfig { return c }
        return nil
    }

    /// 便利访问 autoCopyToClipboard（prompt/command mode 返回声明值；stdin mode 返回 false）。
    /// T0 扩展 A：command mode 也支持 autoCopy（对称 prompt mode）。
    var autoCopyToClipboard: Bool {
        promptConfig?.autoCopyToClipboard ?? commandConfig?.autoCopyToClipboard ?? false
    }

    /// 便利访问 plainOutput（command mode 返回声明值；其他 mode 返回 false，输出照常按 Markdown 渲染）。
    var rendersPlainOutput: Bool {
        commandConfig?.plainOutput ?? false
    }

    // ⚠️ 现有消费者 back-compat（stdin/command 时正常，prompt 时空值兜底）
    // ⚠️ prompt mode 时 .cmd == "" 是已知临时状态（task 003 修复 inspect/trust 路径前）
    // ⚠️ 勿用 accessor 做 mode 判断！应用 `stdinConfig != nil` / `commandConfig != nil` 或 switch `modeConfig`
    // ⚠️ 已知问题：BuddyCLI/main.swift:1167-1168 的 cliComputeTrustKey 会对 prompt mode
    //    的 manifest.cmd="" 计算错误 trust key —— 由 task 003 修复
    var cmd: String { stdinConfig?.cmd ?? commandConfig?.cmd ?? "" }
    var args: [String] { stdinConfig?.args ?? commandConfig?.args ?? [] }
    var env: [String: String]? { stdinConfig?.env ?? commandConfig?.env }
    var requiredPath: [String]? { stdinConfig?.requiredPath ?? commandConfig?.requiredPath }
    /// M1：便利访问 deps（stdin/command 返回声明列表；prompt 返回空数组）。
    /// 非可选（永远返回数组，空数组 = 无声明依赖），与 collectMissing 直接对接。
    var deps: [PluginDep] { stdinConfig?.deps ?? commandConfig?.deps ?? [] }
}

// MARK: - 便利 init（兼容旧调用方式，仅供测试使用）

extension PluginManifest {
    init(
        name: String,
        version: String,
        description: String,
        keywords: [String],
        cmd: String,
        args: [String] = [],
        env: [String: String]? = nil,
        timeout: Int? = nil,
        requiredPath: [String]? = nil,
        summary: String? = nil,
        deps: [PluginDep] = [],
        parameters: [String: AnyCodable]? = nil,
        icon: String? = nil
    ) {
        self.name = name
        self.version = version
        self.description = description
        self.summary = summary
        self.icon = icon
        self.keywords = keywords
        self.timeout = timeout
        self.parameters = parameters
        self.modeConfig = .stdin(StdinConfig(cmd: cmd, args: args, env: env, requiredPath: requiredPath, deps: deps))
    }
}
