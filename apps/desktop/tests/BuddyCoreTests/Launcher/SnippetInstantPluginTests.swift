import AppKit
import XCTest
@testable import BuddyCore

// MARK: - SnippetInstantPluginTests
//
// 片段即时候选内置插件（2026-12-25）：输入 snip 后随按键筛选片段，回车复制并关闭面板。
//
// 覆盖的行为：
//   - 触发词与 plugins/snip/plugin.json 的 keywords 保持一致
//   - 只在 snip 社区插件启用时生效；与片段无关的查询不产生候选
//   - 筛选范围：名称、keyword、分组、内容；空格可有可无；大小写不敏感
//   - 相关度排序（关键词前缀 > 内容包含），同分保持分组、标题顺序
//   - 候选行字段：标题显示名称、副标题带 keyword 和单行预览
//   - 回车复制展开占位符后的内容
//   - 最多 8 行；文件被外部修改后无需重启即可看到
//
// 隔离：片段文件在临时目录；剪贴板用 NSPasteboard(name:) 命名粘贴板，不碰系统剪贴板。
@MainActor
final class SnippetInstantPluginTests: XCTestCase {

    private var tmpDir: URL!
    private var service: SnippetsService!
    private var pasteboard: NSPasteboard!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SnippetInstant-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        service = SnippetsService(snippetsFile: tmpDir.appendingPathComponent("snippets.json"))
        pasteboard = NSPasteboard(name: NSPasteboard.Name("ccb-test-snip-\(UUID().uuidString)"))
    }

    override func tearDown() async throws {
        service = nil
        try? FileManager.default.removeItem(at: tmpDir)
        try await super.tearDown()
    }

    // MARK: - helpers

    private func makePlugin(snipEnabled: Bool = true) -> SnippetInstantPlugin {
        let enabled = snipEnabled
        return SnippetInstantPlugin(
            snippetsService: service,
            copyService: CopyService(pasteboard: pasteboard),
            isSnipEnabled: { enabled }
        )
    }

    /// 四条片段：两条同组（其中一条有名称）、一条另一组且内容多行、一条没有分组。
    private func seed() throws {
        try service.add(keyword: "hj", content: "58066", name: "黄军", group: "accounts")
        try service.add(keyword: "console", content: "orpheus://nm/debug/logConsole?enable=1", group: "accounts")
        try service.add(keyword: "mr", content: "{\n  \"object_kind\": \"merge_request\"\n}", name: "合并请求", group: "fixtures")
        try service.add(keyword: "sig", content: "张三 13800138000")
    }

    private func titles(_ actions: [LauncherAction]) -> [String] {
        actions.map(\.title)
    }

    // MARK: - 触发词

    /// 触发词必须与社区插件 snip 的 keywords 一致：两边各写一份，这里守护不会悄悄走样。
    func test_triggersMatchCommunityPluginKeywords() throws {
        // #file = .../apps/desktop/Tests/BuddyCoreTests/Launcher/SnippetInstantPluginTests.swift
        let pluginJSON = URL(fileURLWithPath: #file)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("plugins/snip/plugin.json")
        let data = try Data(contentsOf: pluginJSON)
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
        XCTAssertEqual(Set(SnippetInstantPlugin.triggers), Set(manifest.keywords),
                       "应用内片段候选的触发词应与 plugins/snip/plugin.json 的 keywords 一致")
        XCTAssertEqual(SnippetInstantPlugin.snipPluginName, manifest.name)
    }

    // MARK: - 生效条件

    func test_unrelatedQueriesProduceNoCandidates() async throws {
        try seed()
        let plugin = makePlugin()
        for query in ["", "   ", "hello", "si", "snappy"] {
            let actions = await plugin.actions(for: query)
            XCTAssertTrue(actions.isEmpty, "查询「\(query)」与片段无关，不应产生候选")
        }
    }

    func test_returnsNothingWhenSnipPluginIsDisabled() async throws {
        try seed()
        let actions = await makePlugin(snipEnabled: false).actions(for: "snip hj")
        XCTAssertTrue(actions.isEmpty, "社区插件 snip 停用后，片段候选一并消失")
    }

    /// 设置页不单独列出本插件，它跟随 snip 插件的开关。
    func test_isNotListedInSettingsAndReplacesSnipPluginRow() {
        let plugin = makePlugin()
        XCTAssertFalse(plugin.isListedInSettings)
        XCTAssertEqual(plugin.replacesCommunityPluginRow, "snip")
        XCTAssertEqual(plugin.id, SnippetInstantPlugin.identifier)
        XCTAssertNotEqual(plugin.id, SnippetInstantPlugin.snipPluginName,
                          "id 不能与社区插件 snip 同名，否则在片段行上按 Tab 会锁定到社区插件")
        XCTAssertFalse(plugin.summary.isEmpty)
        XCTAssertFalse(plugin.description.isEmpty)
    }

    /// 「snip 插件是否启用」按真实的插件目录判断：没安装 → 否；装了 → 是；被停用（.disabled）→ 否。
    func test_communitySnipDetectionFollowsInstallAndDisableState() throws {
        let root = tmpDir.appendingPathComponent("plugins", isDirectory: true)
        let manager = PluginManager(rootDir: root)
        XCTAssertFalse(SnippetInstantPlugin.communitySnipIsEnabled(manager: manager), "没有安装 snip")

        let dir = root.appendingPathComponent("snip", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let json = #"{"name":"snip","version":"0.0.1-test","description":"test","keywords":["snip"],"mode":"command","cmd":"echo","args":[]}"#
        try json.write(to: dir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        XCTAssertTrue(SnippetInstantPlugin.communitySnipIsEnabled(manager: manager), "已安装且启用")

        try Data().write(to: dir.appendingPathComponent(".disabled"))
        XCTAssertFalse(SnippetInstantPlugin.communitySnipIsEnabled(manager: manager), "停用后不算启用")
    }

    // MARK: - 筛选

    /// 只输入 snip：列出全部，按分组、标题排列，没有分组的排在最后。
    func test_snipAloneListsAllInGroupOrder() async throws {
        try seed()
        let actions = await makePlugin().actions(for: "snip")
        XCTAssertEqual(titles(actions), ["console", "黄军", "合并请求", "sig"],
                       "accounts 组在前（console 按标题排在黄军前面），然后是 fixtures 组，没有分组的 sig 最后")
    }

    func test_filterMatchesNameKeywordGroupAndContent() async throws {
        try seed()
        let plugin = makePlugin()
        let byName = await plugin.actions(for: "snip 黄军")
        let byKeyword = await plugin.actions(for: "snip hj")
        let byGroup = await plugin.actions(for: "snip accounts")
        let byContent = await plugin.actions(for: "snip 58066")
        let byUrl = await plugin.actions(for: "snip orpheus")
        let noMatch = await plugin.actions(for: "snip zzz")
        XCTAssertEqual(titles(byName), ["黄军"], "按名称")
        XCTAssertEqual(titles(byKeyword), ["黄军"], "按 keyword")
        XCTAssertEqual(titles(byGroup), ["console", "黄军"], "按分组")
        XCTAssertEqual(titles(byContent), ["黄军"], "按内容")
        XCTAssertEqual(titles(byUrl), ["console"], "按内容（网址）")
        XCTAssertTrue(noMatch.isEmpty, "没有匹配 → 不产生候选")
    }

    func test_spaceAfterTriggerIsOptional() async throws {
        try seed()
        let actions = await makePlugin().actions(for: "sniphj")
        XCTAssertEqual(titles(actions), ["黄军"])
    }

    func test_triggerAndFilterAreCaseInsensitive() async throws {
        try seed()
        let upper = await makePlugin().actions(for: "SNIP HJ")
        let mixed = await makePlugin().actions(for: "Snippet SIG")
        XCTAssertEqual(titles(upper), ["黄军"])
        XCTAssertEqual(titles(mixed), ["sig"])
    }

    func test_chineseTriggerWorks() async throws {
        try seed()
        let actions = await makePlugin().actions(for: "片段 hj")
        XCTAssertEqual(titles(actions), ["黄军"])
    }

    /// 关键词前缀命中排在内容命中前面；整体分数降序。
    func test_keywordPrefixRanksAboveContentMatch() async throws {
        try seed()
        let actions = await makePlugin().actions(for: "snip s")
        XCTAssertEqual(actions.first?.title, "sig", "sig 的关键词以 s 开头，应排在最前")
        let scores = actions.map(\.score)
        XCTAssertEqual(scores, scores.sorted(by: >), "候选按分数降序")
        XCTAssertTrue(actions.contains { $0.title == "console" }, "内容里含 s 的片段也应出现")
    }

    func test_atMostEightRows() async throws {
        for index in 0..<10 {
            try service.add(keyword: "k\(index)", content: "value \(index)")
        }
        let actions = await makePlugin().actions(for: "snip")
        XCTAssertEqual(actions.count, LauncherConstants.builtinActionsLimit)
    }

    /// 片段文件被其他程序改过（比如导入脚本）：不用重启，下一次查询就能看到。
    func test_externalFileChangesAreVisibleWithoutReload() async throws {
        let external = """
        [{"keyword":"ext","content":"来自外部写入"}]
        """
        try external.write(to: tmpDir.appendingPathComponent("snippets.json"), atomically: true, encoding: .utf8)
        let actions = await makePlugin().actions(for: "snip 外部")
        XCTAssertEqual(titles(actions), ["ext"])
    }

    // MARK: - 候选行

    func test_rowShowsNameWithKeywordAndPreview() async throws {
        try seed()
        let byKeyword = await makePlugin().actions(for: "snip hj")
        let named = try XCTUnwrap(byKeyword.first)
        XCTAssertEqual(named.id, "snippet.hj")
        XCTAssertEqual(named.title, "黄军")
        XCTAssertEqual(named.subtitle, "hj · 58066")
        XCTAssertEqual(named.pluginId, SnippetInstantPlugin.identifier)
        XCTAssertNotNil(named.icon)
    }

    func test_rowWithoutNameShowsKeywordAndContent() async throws {
        try seed()
        let bySig = await makePlugin().actions(for: "snip sig")
        let plain = try XCTUnwrap(bySig.first)
        XCTAssertEqual(plain.title, "sig")
        XCTAssertEqual(plain.subtitle, "张三 13800138000")
    }

    func test_multiLineContentPreviewIsSingleLine() async throws {
        try seed()
        let byMr = await makePlugin().actions(for: "snip mr")
        let multiLine = try XCTUnwrap(byMr.first)
        let subtitle = try XCTUnwrap(multiLine.subtitle)
        XCTAssertFalse(subtitle.contains("\n"), "预览应压成一行，实际: \(subtitle)")
        XCTAssertTrue(subtitle.hasPrefix("mr · { \"object_kind\": \"merge_request\" }"), "预览里的空白压成单个空格，实际: \(subtitle)")
        XCTAssertFalse(SnippetInstantPlugin.preview(of: "a\n\n  b\t\tc  ").contains("\n"))
        XCTAssertEqual(SnippetInstantPlugin.preview(of: String(repeating: "字", count: 100)).count, 61, "60 个字符加省略号")
    }

    // MARK: - 回车复制

    func test_performCopiesContentToClipboard() async throws {
        try seed()
        let byKeyword = await makePlugin().actions(for: "snip hj")
        let action = try XCTUnwrap(byKeyword.first)
        try action.perform()
        XCTAssertEqual(pasteboard.string(forType: .string), "58066")
    }

    func test_performExpandsPlaceholders() async throws {
        try service.add(keyword: "today", content: "今天 {date}")
        let byKeyword = await makePlugin().actions(for: "snip today")
        let action = try XCTUnwrap(byKeyword.first)
        try action.perform()
        let copied = try XCTUnwrap(pasteboard.string(forType: .string))
        XCTAssertTrue(copied.hasPrefix("今天 20"), "占位符应被展开，实际: \(copied)")
        XCTAssertFalse(copied.contains("{date}"))
    }
}
