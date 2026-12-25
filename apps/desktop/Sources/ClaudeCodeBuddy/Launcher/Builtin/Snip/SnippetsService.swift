import AppKit
import Foundation

// MARK: - SnippetsError
//
// 片段库操作错误（GUI 字段级错误提示用，契约 C4）。
enum SnippetsError: LocalizedError, Equatable {
    /// keyword 不合法：含非 `[A-Za-z0-9_-]` 字符 / 长度不在 [1,64]（防 shell 注入，对齐 snippets.sh C8）
    case invalidKeyword
    /// content 超长：> 10000 字符（C4）
    case contentTooLong
    /// add 时 keyword 已存在（C1）
    case keywordAlreadyExists
    /// edit 时 keyword 不存在（C1）
    case keywordNotFound
    /// 名称或分组不合法：超过 64 字符，或含有换行
    case invalidLabel
    /// 片段文件存在但无法解析。此时拒绝写入，避免把读不出来的数据覆盖掉。
    case storeCorrupted

    var errorDescription: String? {
        switch self {
        case .invalidKeyword:
            return "keyword 仅允许字母、数字、下划线、连字符，长度 1-64"
        case .contentTooLong:
            return "content 长度不能超过 10000 字符"
        case .keywordAlreadyExists:
            return "该 keyword 已存在"
        case .keywordNotFound:
            return "该 keyword 不存在"
        case .invalidLabel:
            return "名称和分组不能超过 64 个字符，且不能换行"
        case .storeCorrupted:
            return "片段文件无法读取，已停止保存以免覆盖原有数据"
        }
    }
}

// MARK: - SnippetMatch

/// 启动器即时候选用的一条匹配结果。
struct SnippetMatch: Equatable {
    let item: SnippetItem
    /// 相关度（越高越靠前）：关键词完全一致 1000、名称完全一致 980、前缀 900/880、
    /// 包含 800/780、分组包含 700、内容包含 600；筛选词为空时全部为 500。
    let score: Int
}

// MARK: - SnippetsService
//
// 片段库数据层（snip GUI 化用，参考 ClipboardHistoryService 范式）。
//
// 职责：
// 1. CRUD（add/edit/delete）+ 查询（search/list/match）片段库
// 2. JSON 持久化 `~/.buddy/snippets.json`（顶级数组，ISO8601 时间戳，对齐 snippets.sh）
// 3. 校验（keyword 白名单 + content 长度 + 名称/分组长度，C4）
// 4. 原子写 .atomic（C5）+ 容错 load（缺失/损坏→[]，不崩）
//
// 与外部写入的一致性：文件是片段库的唯一事实来源，启动器取用（snip.sh）只读它，
// 导入脚本等其他工具也可能直接写它。所以——
//   - 读（search/list/match）先看文件是否变过（修改时间 + 大小），变过就重读；
//   - 写（add/edit/delete）之前先重读，再在最新数据上修改，避免用启动时的旧数据覆盖外部改动；
//   - 文件存在但解析失败时拒绝写入（对应 snippets.sh「损坏拒绝写」的同一条规则）。
//
// @MainActor：GUI 写与启动器即时候选都在主线程串行执行。
@MainActor
final class SnippetsService: ObservableObject {

    // MARK: - 单例（生产用 .shared，测试用 init(snippetsFile:) 注入）

    /// 生产用的共享实例，读写 `~/.buddy/snippets.json`。
    ///
    /// 声明为可写是为了测试隔离：设置面板（SnipPanelVC）和启动器的片段候选都从这个实例取数据，
    /// 测试可以在 setUp 把它换成指向临时文件的实例、tearDown 再换回。
    static var shared: SnippetsService = SnippetsService()

    // MARK: - 配置常量（契约边界值）

    /// keyword 长度上限（C4，对齐 snippets.sh C8）。
    static let keywordMaxLength = 64
    /// content 字符上限（C4）。
    static let contentMaxLength = 10_000
    /// 名称、分组的字符上限。
    static let labelMaxLength = 64
    /// keyword 白名单字符集（C4，防 shell 注入）：`[A-Za-z0-9_-]`。
    static let keywordAllowedChars: CharacterSet = {
        var set = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        return set
    }()

    // MARK: - 依赖（测试 seam）

    /// 片段文件路径。对测试可见：用来确认测试宿主里的共享实例没有指向用户的真实文件。
    let snippetsFile: URL

    /// 内存缓存。@Published：CRUD 后面板（SnipPanelVC 订阅 objectWillChange）自动刷新列表。
    @Published private(set) var items: [SnippetItem] = []

    /// 文件存在、非空但解析失败。读接口此时返回空列表；写接口拒绝写入。
    private(set) var isStoreCorrupted = false

    /// 最近一次读盘时文件的状态；与当前状态不同就说明文件被改过，需要重读。
    private var lastReadStamp: FileStamp?

    private struct FileStamp: Equatable {
        let exists: Bool
        let modifiedAt: Date?
        let size: Int
    }

    // MARK: - init（生产 / 测试 seam）

    /// 生产 init：`~/.buddy/snippets.json`（NSHomeDirectory，与 ClipboardHistoryService :60 同目录）。
    ///
    /// 在 XCTest 宿主里，这个实例改为指向临时目录下的文件：经过界面保存片段的测试都走 `.shared`，
    /// 以前会直接写用户的真实片段文件再靠清理兜底——用户有了真实片段之后，任何一步失败都会留下
    /// 测试数据或改写文件格式。需要特定文件的测试仍可以用 `init(snippetsFile:)` 自行替换 `.shared`。
    private init() {
        if RuntimeEnvironment.isRunningTests {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("buddy-snippets-tests-\(UUID().uuidString)", isDirectory: true)
            self.snippetsFile = dir.appendingPathComponent("snippets.json", isDirectory: false)
        } else {
            let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".buddy", isDirectory: true)
            self.snippetsFile = dir.appendingPathComponent("snippets.json", isDirectory: false)
        }
        // 启动加载（容错：缺失/损坏→空列表，不抛）
        load()
    }

    /// 测试 seam：注入隔离 snippetsFile URL（参考 ClipboardHistoryService.init(storageDir:) :73）。
    init(snippetsFile: URL) {
        self.snippetsFile = snippetsFile
        // 不在 init 调 load（测试需显式控制 load 时机）
    }

    // MARK: - 加载 / 持久化（C2 + C5）

    /// 从文件重新加载片段库。容错：缺失/空/损坏→[]，不抛。
    /// 返回内存缓存 items（按分组、标题排列，与 list() 同序）。
    @discardableResult
    func load() -> [SnippetItem] {
        // 先记状态再读内容：两者之间若文件被改，下次检查会发现状态不同而再读一遍，不会漏掉
        lastReadStamp = currentStamp()
        guard FileManager.default.fileExists(atPath: snippetsFile.path) else {
            items = []
            isStoreCorrupted = false
            return items
        }
        do {
            let data = try Data(contentsOf: snippetsFile)
            // 空文件视为空数组（防 .write("") 留下的空文件崩）
            if data.isEmpty {
                items = []
                isStoreCorrupted = false
                return items
            }
            // C2：顶级 [SnippetItem] 数组（非 wrapper），decodeIfPresent 兼容旧版
            let decoded = try JSONDecoder().decode([SnippetItem].self, from: data)
            items = Self.sorted(decoded)
            isStoreCorrupted = false
            return items
        } catch {
            BuddyLogger.shared.warn(
                "snippets load failed, starting empty",
                subsystem: "snippets",
                meta: ["error": "\(error)"]
            )
            items = []
            isStoreCorrupted = true
            return items
        }
    }

    /// 文件自上次读取后被改过（修改时间或大小有变化）才重读。返回是否重读了。
    @discardableResult
    func reloadIfChanged() -> Bool {
        guard currentStamp() != lastReadStamp else { return false }
        load()
        return true
    }

    /// 原子写到 snippetsFile（C5）。失败：log + 不崩。
    func save() {
        do {
            try ensureDir()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(items)
            try data.write(to: snippetsFile, options: .atomic)
            lastReadStamp = currentStamp()
        } catch {
            BuddyLogger.shared.error(
                "snippets save failed",
                subsystem: "snippets",
                meta: ["error": "\(error)"]
            )
        }
    }

    /// 写入前的准备：重读文件（合并外部改动）；文件解析失败则拒绝写入。
    private func prepareForWrite() throws {
        reloadIfChanged()
        guard !isStoreCorrupted else {
            throw SnippetsError.storeCorrupted
        }
    }

    private func currentStamp() -> FileStamp {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: snippetsFile.path) else {
            return FileStamp(exists: false, modifiedAt: nil, size: 0)
        }
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        return FileStamp(exists: true, modifiedAt: attrs[.modificationDate] as? Date, size: size)
    }

    // MARK: - CRUD（C1）

    /// 新增片段。校验 keyword + content（C4）；重复 keyword → throw .keywordAlreadyExists。
    /// 名称与分组可选：空白视为未填写，不保存。
    /// 时间戳：created_at == updated_at == 当前 ISO8601（UTC）。
    func add(keyword: String, content: String, name: String? = nil, group: String? = nil) throws {
        try prepareForWrite()
        try validate(keyword: keyword, content: content)
        let cleanName = try Self.normalizeLabel(name)
        let cleanGroup = try Self.normalizeLabel(group)
        if items.contains(where: { $0.keyword == keyword }) {
            throw SnippetsError.keywordAlreadyExists
        }
        let now = Self.nowISO8601()
        items.append(SnippetItem(
            keyword: keyword,
            content: content,
            name: cleanName,
            group: cleanGroup,
            created_at: now,
            updated_at: now
        ))
        items = Self.sorted(items)
        save()
    }

    /// 只改已有片段的 content，名称与分组保持不变。
    /// 不存在 → throw .keywordNotFound；content 校验失败 → throw 对应错误（C4）。
    func edit(keyword: String, content: String) throws {
        try prepareForWrite()
        let existing = items.first { $0.keyword == keyword }
        try applyEdit(keyword: keyword, name: existing?.name, group: existing?.group, content: content)
    }

    /// 改已有片段的名称、分组和 content（keyword 不变，保留 created_at，更新 updated_at）。
    /// 不存在 → throw .keywordNotFound；任一字段校验失败 → throw 对应错误（C4）。
    func edit(keyword: String, name: String?, group: String?, content: String) throws {
        try prepareForWrite()
        try applyEdit(keyword: keyword, name: name, group: group, content: content)
    }

    private func applyEdit(keyword: String, name: String?, group: String?, content: String) throws {
        try validate(keyword: keyword, content: content)
        let cleanName = try Self.normalizeLabel(name)
        let cleanGroup = try Self.normalizeLabel(group)
        guard let idx = items.firstIndex(where: { $0.keyword == keyword }) else {
            throw SnippetsError.keywordNotFound
        }
        items[idx] = SnippetItem(
            keyword: keyword,
            content: content,
            name: cleanName,
            group: cleanGroup,
            created_at: items[idx].created_at,
            updated_at: Self.nowISO8601()
        )
        items = Self.sorted(items)
        save()
    }

    /// 删除片段。幂等（不存在不报错，对齐 C1）。
    func delete(keyword: String) {
        reloadIfChanged()
        guard let idx = items.firstIndex(where: { $0.keyword == keyword }) else { return }
        items.remove(at: idx)
        save()
    }

    // MARK: - 查询（C1）

    /// 模糊搜索：名称、keyword、分组、content 任一包含查询词（大小写不敏感）。
    /// 空查询 → 全部。结果按分组、标题排列。
    func search(_ query: String) -> [SnippetItem] {
        reloadIfChanged()
        let normalized = Self.normalizeFilter(query)
        guard !normalized.isEmpty else { return list() }
        return Self.sorted(items.filter { Self.relevance(of: $0, to: normalized) != nil })
    }

    /// 全部片段，按分组、标题排列（与 load 排序一致）。
    func list() -> [SnippetItem] {
        reloadIfChanged()
        return Self.sorted(items)
    }

    /// 启动器即时候选用：按名称、keyword、分组、content 匹配，并给出相关度。
    /// 筛选词为空 → 匹配全部。结果先按相关度降序，同分保持列表顺序（分组、标题）。
    func match(_ filter: String) -> [SnippetMatch] {
        reloadIfChanged()
        let normalized = Self.normalizeFilter(filter)
        var matches: [(rank: Int, match: SnippetMatch)] = []
        for (rank, item) in Self.sorted(items).enumerated() {
            guard let score = Self.relevance(of: item, to: normalized) else { continue }
            matches.append((rank, SnippetMatch(item: item, score: score)))
        }
        matches.sort { lhs, rhs in
            if lhs.match.score != rhs.match.score {
                return lhs.match.score > rhs.match.score
            }
            return lhs.rank < rhs.rank
        }
        return matches.map(\.match)
    }

    /// 查询词规范化：去首尾空白 + 转小写（relevance(of:to:) 要求筛选词已是这个形式）。
    static func normalizeFilter(_ filter: String) -> String {
        filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// 单条片段与筛选词的相关度；不匹配返回 nil。筛选词须已经过 normalizeFilter。
    static func relevance(of item: SnippetItem, to normalizedFilter: String) -> Int? {
        guard !normalizedFilter.isEmpty else { return 500 }
        let keyword = item.keyword.lowercased()
        let name = item.name?.lowercased() ?? ""
        if keyword == normalizedFilter { return 1000 }
        if name == normalizedFilter { return 980 }
        if keyword.hasPrefix(normalizedFilter) { return 900 }
        if name.hasPrefix(normalizedFilter) { return 880 }
        if keyword.contains(normalizedFilter) { return 800 }
        if name.contains(normalizedFilter) { return 780 }
        if item.group?.lowercased().contains(normalizedFilter) == true { return 700 }
        if item.content.lowercased().contains(normalizedFilter) { return 600 }
        return nil
    }

    /// 列表顺序：先按分组（不区分大小写，没有分组的排在最后），同组按标题，再按 keyword。
    static func sorted(_ items: [SnippetItem]) -> [SnippetItem] {
        items.sorted { lhs, rhs in
            if let groupOrder = compareGroups(lhs.group, rhs.group) {
                return groupOrder
            }
            let lhsTitle = lhs.displayTitle
            let rhsTitle = rhs.displayTitle
            if lhsTitle != rhsTitle { return lhsTitle < rhsTitle }
            return lhs.keyword < rhs.keyword
        }
    }

    /// 分组先后：返回 nil 表示同组（或都没有分组），继续比较后面的键。
    private static func compareGroups(_ lhs: String?, _ rhs: String?) -> Bool? {
        switch (lhs, rhs) {
        case (nil, nil):
            return nil
        case (nil, _):
            return false
        case (_, nil):
            return true
        case (let lhsGroup?, let rhsGroup?):
            if lhsGroup == rhsGroup { return nil }
            return lhsGroup.localizedStandardCompare(rhsGroup) == .orderedAscending
        }
    }

    // MARK: - 校验（C4）

    /// keyword 白名单 `[A-Za-z0-9_-]` 长 1-64 + content ≤ 10000（对齐 snippets.sh C8）。
    /// 违反 → throw SnippetsError（GUI 字段级错误提示，AC-SNIPGUI-17/18）。
    private func validate(keyword: String, content: String) throws {
        let trimmedKw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        // 长度边界（1-64）
        guard !trimmedKw.isEmpty, trimmedKw.count <= Self.keywordMaxLength else {
            throw SnippetsError.invalidKeyword
        }
        // 字符白名单（防 shell 注入）
        guard trimmedKw.unicodeScalars.allSatisfy({ Self.keywordAllowedChars.contains($0) }) else {
            throw SnippetsError.invalidKeyword
        }
        // content 长度上限（按字符数计，对齐 snippets.sh C8 `wc -m`）
        guard content.count <= Self.contentMaxLength else {
            throw SnippetsError.contentTooLong
        }
    }

    /// 名称/分组规范化：去首尾空白；空白串视为未填写（nil，不保存）；
    /// 超过 64 字符或含换行 → throw .invalidLabel。
    static func normalizeLabel(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count <= labelMaxLength,
              !trimmed.contains(where: { $0.isNewline }) else {
            throw SnippetsError.invalidLabel
        }
        return trimmed
    }

    // MARK: - 工具方法

    /// 当前 ISO8601 UTC 字符串（对齐 snippets.sh `date -u +%Y-%m-%dT%H:%M:%SZ`）。
    static func nowISO8601() -> String {
        // 手工格式化（不依赖 ISO8601DateFormatter 各 OS 兼容性差异）
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(identifier: "UTC")
        fmt.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return fmt.string(from: Date())
    }

    /// 占位符展开（AC-SNIPGUI-23，对齐 snippets.sh expand_placeholders，契约同步入口）。
    ///
    /// 支持 {date}/{time}/{clipboard}，未定义占位符原样保留。
    /// GUI 预览 + 启动器候选复制 + shell 取用读同一展开逻辑（C6 一致性）。
    func expandPlaceholders(in text: String) -> String {
        Self.expandPlaceholders(text)
    }

    /// 占位符展开静态方法（对齐 snippets.sh expand_placeholders，无 service 实例依赖）。
    static func expandPlaceholders(_ text: String) -> String {
        var result = text

        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone.current

        // {date} → YYYY-MM-DD
        fmt.dateFormat = "yyyy-MM-dd"
        result = result.replacingOccurrences(of: "{date}", with: fmt.string(from: Date()))

        // {time} → HH:MM
        fmt.dateFormat = "HH:mm"
        result = result.replacingOccurrences(of: "{time}", with: fmt.string(from: Date()))

        // {clipboard} → 当前剪贴板
        if result.contains("{clipboard}") {
            let pb = NSPasteboard.general.string(forType: .string) ?? ""
            result = result.replacingOccurrences(of: "{clipboard}", with: pb)
        }
        return result
    }

    /// 确保 snippetsFile 所在目录存在（幂等，C5）。
    private func ensureDir() throws {
        let dir = snippetsFile.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
}
