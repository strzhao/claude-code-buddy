import XCTest
@testable import BuddyCore

// MARK: - SnippetsServiceLabelsAndReloadTests
//
// SnippetsService 的名称 / 分组字段，以及「读写前先看文件是否变过」（2026-12-25）。
//
// 背景：片段文件 ~/.buddy/snippets.json 是片段库的唯一事实来源，除了设置页，
// 导入脚本等外部工具也会直接写它。此前 App 只在启动时读一次，之后一直用内存里的数据，
// 在设置页里保存一次就会把外部写入的内容覆盖掉。
//
// 覆盖的行为：
//   - name / group 可选：旧数据缺字段照常读；空白视为未填写；未填写时不写出
//   - 名称、分组最长 64 个字符且不能换行
//   - 只改内容（edit(keyword:content:)）时名称与分组保持不变
//   - 搜索范围：名称、keyword、分组、内容；列表按分组、标题排列
//   - 读接口能看到外部改动；写之前先重读，不覆盖外部改动
//   - 文件解析失败时拒绝写入，修好后自动恢复
@MainActor
final class SnippetsServiceLabelsAndReloadTests: XCTestCase {

    private var tmpDir: URL!
    private var snippetsFile: URL!
    private var service: SnippetsService!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SnippetsServiceLabels-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        snippetsFile = tmpDir.appendingPathComponent("snippets.json")
        service = SnippetsService(snippetsFile: snippetsFile)
    }

    override func tearDown() async throws {
        service = nil
        try? FileManager.default.removeItem(at: tmpDir)
        try await super.tearDown()
    }

    private func write(_ json: String) throws {
        try json.write(to: snippetsFile, atomically: true, encoding: .utf8)
    }

    /// 直接把外部数据写进文件（模拟导入脚本）。
    private func writeExternal(_ items: [[String: Any]]) throws {
        let data = try JSONSerialization.data(withJSONObject: items)
        try data.write(to: snippetsFile, options: .atomic)
    }

    private func readItems() throws -> [[String: Any]] {
        let data = try Data(contentsOf: snippetsFile)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    // MARK: - name / group 的读写

    func test_load_itemWithoutLabels_decodesWithNilLabels() throws {
        try write(#"[{"keyword":"sig","content":"张三"}]"#)
        let items = service.load()
        XCTAssertEqual(items, [SnippetItem(keyword: "sig", content: "张三")])
    }

    func test_load_itemWithLabels_decodes() throws {
        try write(#"[{"keyword":"hj","content":"58066","name":"黄军","group":"测试账号"}]"#)
        let item = try XCTUnwrap(service.load().first)
        XCTAssertEqual(item.name, "黄军")
        XCTAssertEqual(item.group, "测试账号")
        XCTAssertEqual(item.displayTitle, "黄军")
    }

    func test_load_blankLabels_treatedAsNil() throws {
        try write(#"[{"keyword":"hj","content":"58066","name":"   ","group":""}]"#)
        let item = try XCTUnwrap(service.load().first)
        XCTAssertNil(item.name)
        XCTAssertNil(item.group)
        XCTAssertEqual(item.displayTitle, "hj")
    }

    func test_add_persistsLabels_andOmitsThemWhenNotGiven() throws {
        try service.add(keyword: "hj", content: "58066", name: " 黄军 ", group: "测试账号")
        try service.add(keyword: "sig", content: "张三", name: "  ", group: "")

        let items = try readItems()
        let named = try XCTUnwrap(items.first { $0["keyword"] as? String == "hj" })
        XCTAssertEqual(named["name"] as? String, "黄军", "名称去掉首尾空白后保存")
        XCTAssertEqual(named["group"] as? String, "测试账号")
        let unnamed = try XCTUnwrap(items.first { $0["keyword"] as? String == "sig" })
        XCTAssertNil(unnamed["name"], "没填名称时不写出 name 字段")
        XCTAssertNil(unnamed["group"], "没填分组时不写出 group 字段")
    }

    func test_add_rejectsTooLongOrMultilineLabels() throws {
        let tooLong = String(repeating: "名", count: SnippetsService.labelMaxLength + 1)
        XCTAssertThrowsError(try service.add(keyword: "a", content: "x", name: tooLong)) { error in
            XCTAssertEqual(error as? SnippetsError, .invalidLabel)
        }
        XCTAssertThrowsError(try service.add(keyword: "b", content: "x", group: "第一行\n第二行")) { error in
            XCTAssertEqual(error as? SnippetsError, .invalidLabel)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: snippetsFile.path), "校验失败不应写文件")
        let maxLength = String(repeating: "名", count: SnippetsService.labelMaxLength)
        XCTAssertNoThrow(try service.add(keyword: "c", content: "x", name: maxLength), "恰好 64 个字符可以保存")
    }

    func test_edit_contentOnly_keepsLabels() throws {
        try service.add(keyword: "hj", content: "58066", name: "黄军", group: "测试账号")
        try service.edit(keyword: "hj", content: "58067")
        let item = try XCTUnwrap(service.list().first)
        XCTAssertEqual(item.content, "58067")
        XCTAssertEqual(item.name, "黄军")
        XCTAssertEqual(item.group, "测试账号")
    }

    func test_edit_updatesLabels() throws {
        try service.add(keyword: "hj", content: "58066", name: "黄军", group: "测试账号")
        try service.edit(keyword: "hj", name: "黄军（线上）", group: nil, content: "58066")
        let item = try XCTUnwrap(service.list().first)
        XCTAssertEqual(item.name, "黄军（线上）")
        XCTAssertNil(item.group, "分组清空后不再保存")
    }

    // MARK: - 搜索与排序

    func test_search_matchesNameGroupAndContent() throws {
        try service.add(keyword: "hj", content: "58066", name: "黄军", group: "accounts")
        try service.add(keyword: "console", content: "orpheus://nm/debug", group: "accounts")
        try service.add(keyword: "sig", content: "张三")

        XCTAssertEqual(service.search("黄军").map(\.keyword), ["hj"], "按名称")
        XCTAssertEqual(service.search("ACCOUNTS").map(\.keyword), ["console", "hj"], "按分组，不区分大小写")
        XCTAssertEqual(service.search("orpheus").map(\.keyword), ["console"], "按内容")
        XCTAssertEqual(service.search("sig").map(\.keyword), ["sig"], "按 keyword")
        XCTAssertEqual(service.search("   ").count, 3, "空查询返回全部")
    }

    func test_list_ordersByGroupThenTitle_ungroupedLast() throws {
        try service.add(keyword: "zeta", content: "1", group: "b-group")
        try service.add(keyword: "alpha", content: "2")
        try service.add(keyword: "mid", content: "3", name: "Ann", group: "a-group")
        try service.add(keyword: "early", content: "4", name: "Bob", group: "a-group")

        XCTAssertEqual(service.list().map(\.keyword), ["mid", "early", "zeta", "alpha"],
                       "先按分组，同组按标题（名称优先于 keyword），没有分组的排在最后")
    }

    func test_match_ranksKeywordPrefixAboveContent_andKeepsListOrderOnTies() throws {
        try service.add(keyword: "sig", content: "张三")
        try service.add(keyword: "console", content: "has s inside")
        try service.add(keyword: "mr", content: "also s here")

        let matches = service.match("s")
        XCTAssertEqual(matches.map(\.item.keyword), ["sig", "console", "mr"],
                       "关键词前缀命中排最前；同为内容命中的两条保持列表顺序")
        XCTAssertEqual(matches.map(\.score), [900, 800, 600], "关键词前缀 900、关键词包含 800、内容包含 600")
        XCTAssertEqual(service.match("").map(\.score), [500, 500, 500], "空筛选词匹配全部")
        XCTAssertTrue(service.match("zzz").isEmpty)
    }

    // MARK: - 与外部写入的一致性

    /// 启动后别的程序往文件里追加了一条：之后在设置页新增，不应把那条覆盖掉。
    func test_add_afterExternalAppend_keepsExternalItem() throws {
        try service.add(keyword: "first", content: "1")
        var items = try readItems()
        items.append(["keyword": "external", "content": "from import script"])
        try writeExternal(items)

        try service.add(keyword: "second", content: "2")

        let keywords = Set(try readItems().compactMap { $0["keyword"] as? String })
        XCTAssertEqual(keywords, ["first", "external", "second"])
    }

    func test_edit_and_delete_afterExternalChange_keepExternalItem() throws {
        try service.add(keyword: "first", content: "1")
        var items = try readItems()
        items.append(["keyword": "external", "content": "keep me"])
        try writeExternal(items)

        try service.edit(keyword: "first", content: "edited")
        XCTAssertEqual(Set(service.list().map(\.keyword)), ["first", "external"], "编辑后外部条目仍在")

        service.delete(keyword: "first")
        XCTAssertEqual(service.list().map(\.keyword), ["external"], "只删掉指定的那条")
        XCTAssertEqual(try readItems().count, 1)
    }

    func test_readsSeeExternalChangesWithoutExplicitLoad() throws {
        try write(#"[{"keyword":"a","content":"1"}]"#)
        XCTAssertEqual(service.list().map(\.keyword), ["a"])
        try write(#"[{"keyword":"a","content":"1"},{"keyword":"b","content":"2"}]"#)
        XCTAssertEqual(service.list().map(\.keyword), ["a", "b"], "文件变了，读接口自动重读")
        XCTAssertEqual(service.search("b").count, 1)
        XCTAssertEqual(service.match("b").count, 1)
    }

    // MARK: - 文件损坏时拒绝写入

    func test_writesAreRefusedWhileStoreIsCorrupted() throws {
        try write("{broken")
        XCTAssertThrowsError(try service.add(keyword: "new", content: "x")) { error in
            XCTAssertEqual(error as? SnippetsError, .storeCorrupted)
        }
        XCTAssertThrowsError(try service.edit(keyword: "new", content: "y")) { error in
            XCTAssertEqual(error as? SnippetsError, .storeCorrupted)
        }
        service.delete(keyword: "new")
        XCTAssertTrue(service.isStoreCorrupted)
        XCTAssertEqual(try String(contentsOf: snippetsFile, encoding: .utf8), "{broken",
                       "文件原样保留，没有被新数据覆盖")
    }

    func test_storeRecoversAfterFileIsFixed() throws {
        try write("{broken")
        XCTAssertThrowsError(try service.add(keyword: "new", content: "x"))
        try write(#"[{"keyword":"fixed","content":"ok"}]"#)
        XCTAssertNoThrow(try service.add(keyword: "new", content: "x"))
        XCTAssertEqual(Set(service.list().map(\.keyword)), ["fixed", "new"])
    }

    // MARK: - 共享实例的测试隔离

    /// 测试宿主里的默认共享实例指向临时文件：经过界面保存片段的测试都走 .shared，
    /// 不能写到用户真实的 ~/.buddy/snippets.json。
    func test_defaultSharedInstanceNeverPointsAtRealSnippetsFile() {
        let realFile = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".buddy", isDirectory: true)
            .appendingPathComponent("snippets.json")
        XCTAssertTrue(RuntimeEnvironment.isRunningTests)
        XCTAssertNotEqual(SnippetsService.shared.snippetsFile.standardizedFileURL,
                          realFile.standardizedFileURL)
    }

    func test_sharedInstanceCanBeReplacedForIsolation() {
        let original = SnippetsService.shared
        defer { SnippetsService.shared = original }
        SnippetsService.shared = SnippetsService(snippetsFile: tmpDir.appendingPathComponent("swap.json"))
        XCTAssertTrue(SnippetsService.shared.list().isEmpty)
        XCTAssertTrue((try? SnippetsService.shared.add(keyword: "swapped", content: "x")) != nil)
        XCTAssertEqual(SnippetsService.shared.list().map(\.keyword), ["swapped"])
    }
}
