import Foundation

// MARK: - SnippetItem
//
// 片段库数据模型（snip GUI 化用，对齐本仓 plugins/snip/lib/snippets.sh C9（2026-09-02 收编））。
//
// 契约 C2（state.md ## 契约规约）：
//   - 顶级 JSON 是 `[SnippetItem]` 数组（非 `{items:[]}` 包装，对齐 snippets.sh）
//   - 时间戳 **ISO8601 字符串**（"YYYY-MM-DDTHH:MM:SSZ"，非 Unix 秒，对齐 snippets.sh `date -u +%Y-%m-%dT%H:%M:%SZ`）
//   - created_at/updated_at `decodeIfPresent`（向后兼容旧版无时间戳，AC-SNIPGUI-24）
//   - name/group `decodeIfPresent`（2026-12-25 新增，可选；旧数据缺字段照常读，nil 时不写出）
//
// Identifiable.id = keyword（唯一键，校验白名单保证不重复）。
struct SnippetItem: Codable, Identifiable, Equatable, Hashable {
    var keyword: String
    var content: String
    /// 名称（可选）：给人看的标题，如「黄军」。列表与启动器候选显示它，缺失时回退显示 keyword。
    var name: String?
    /// 分组（可选）：列表按它聚拢，如「测试账号」。缺失的片段排在有分组的之后。
    var group: String?
    /// ISO8601 字符串（对齐 snippets.sh `date -u +%Y-%m-%dT%H:%M:%SZ`）。decodeIfPresent 向后兼容。
    var created_at: String?
    /// ISO8601 字符串。decodeIfPresent 向后兼容。
    var updated_at: String?

    /// Identifiable 唯一键 = keyword（C2：keyword 唯一，校验保证）。
    var id: String { keyword }

    /// 展示标题：name 非空用 name，否则用 keyword。
    var displayTitle: String {
        if let name, !name.isEmpty { return name }
        return keyword
    }

    enum CodingKeys: String, CodingKey {
        case keyword, content
        case name, group
        case created_at, updated_at
    }

    init(
        keyword: String,
        content: String,
        name: String? = nil,
        group: String? = nil,
        created_at: String? = nil,
        updated_at: String? = nil
    ) {
        self.keyword = keyword
        self.content = content
        self.name = name
        self.group = group
        self.created_at = created_at
        self.updated_at = updated_at
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keyword = try c.decode(String.self, forKey: .keyword)
        content = try c.decode(String.self, forKey: .content)
        // 空白字符串视为未填写（与 SnippetsService.normalizeLabel 的落盘结果一致）
        name = try Self.decodeLabel(c, forKey: .name)
        group = try Self.decodeLabel(c, forKey: .group)
        // 向后兼容旧版无时间戳（AC-SNIPGUI-24）
        created_at = try c.decodeIfPresent(String.self, forKey: .created_at)
        updated_at = try c.decodeIfPresent(String.self, forKey: .updated_at)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(keyword, forKey: .keyword)
        try c.encode(content, forKey: .content)
        // nil 时省略（保持与 legacy 产物一致，对齐 snippets.sh 缺字段场景）
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(group, forKey: .group)
        try c.encodeIfPresent(created_at, forKey: .created_at)
        try c.encodeIfPresent(updated_at, forKey: .updated_at)
    }

    /// 解码可选的名称/分组：字段缺失 → nil；只有空白 → nil；其余原样保留。
    private static func decodeLabel(
        _ container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) throws -> String? {
        guard let raw = try container.decodeIfPresent(String.self, forKey: key) else { return nil }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : raw
    }
}
