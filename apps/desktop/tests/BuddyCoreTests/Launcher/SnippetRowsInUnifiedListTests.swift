import AppKit
import XCTest
@testable import BuddyCore

// MARK: - SnippetRowsInUnifiedListTests
//
// 片段候选在启动器统一候选列表里的表现（2026-12-25）。
//
// 覆盖的行为：
//   - 输入 `snip …` 时片段作为即时候选出现，同一查询下不再显示 snip 社区插件的通用插件行
//   - 没有片段匹配时，通用插件行照常保留（回退到原来的流程）
//   - 在片段行上回车走内置候选的执行路径：复制内容并关闭面板
//   - 在片段行上按 Tab 不会锁定到社区插件 snip
//   - 默认注册表包含片段候选，但设置页不单独列出它
//
// 隔离：片段文件在临时目录；剪贴板用命名粘贴板；候选来源全部通过测试注入替换。
@MainActor
final class SnippetRowsInUnifiedListTests: XCTestCase {

    private var tmpDir: URL!
    private var service: SnippetsService!
    private var pasteboard: NSPasteboard!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SnippetRowsInUnified-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        service = SnippetsService(snippetsFile: tmpDir.appendingPathComponent("snippets.json"))
        pasteboard = NSPasteboard(name: NSPasteboard.Name("ccb-test-sniprows-\(UUID().uuidString)"))

        LauncherManager.shared.resetSubmittingStateForTesting()
        LauncherManager.shared.instantDebounceMsOverride = 0
        LauncherManager.shared.pluginsOverride = [Self.snipManifest()]
        LauncherManager.shared.registryOverride = makeRegistry()
        LauncherManager.shared.clearInstantActions()
        LauncherManager.shared.clearLockedCommand()
    }

    override func tearDown() async throws {
        LauncherManager.shared.pluginsOverride = nil
        LauncherManager.shared.registryOverride = nil
        LauncherManager.shared.instantDebounceMsOverride = nil
        LauncherManager.shared.clearInstantActions()
        LauncherManager.shared.clearLockedCommand()
        service = nil
        try? FileManager.default.removeItem(at: tmpDir)
        try await super.tearDown()
    }

    // MARK: - helpers

    private func makeRegistry() -> BuiltinPluginRegistry {
        BuiltinPluginRegistry(plugins: [
            SnippetInstantPlugin(
                snippetsService: service,
                copyService: CopyService(pasteboard: pasteboard),
                isSnipEnabled: { true }
            )
        ])
    }

    private static func snipManifest() -> PluginManifest {
        let json: [String: Any] = [
            "name": "snip",
            "version": "0.0.1-test",
            "description": "test snip",
            "keywords": ["snip", "片段", "snippet"],
            "mode": "command",
            "cmd": "echo",
            "args": [] as [String]
        ]
        let data = try! JSONSerialization.data(withJSONObject: json)
        return try! JSONDecoder().decode(PluginManifest.self, from: data)
    }

    /// 输入并等即时候选更新落地（debounce 已置 0，但仍要回到主线程跑一轮）。
    private func type(_ query: String, untilNonEmpty: Bool = true) async {
        LauncherManager.shared.updateQuery(query)
        var yields = 0
        while yields < 50 {
            await Task.yield()
            yields += 1
            if !untilNonEmpty || !LauncherManager.shared.instantActions.isEmpty { break }
        }
    }

    // MARK: - 片段行与通用插件行

    func test_snippetRowsAppearWhileTypingAndReplaceGenericPluginRow() async throws {
        try service.add(keyword: "hj", content: "58066", name: "黄军", group: "accounts")

        await type("snip hj")
        let actions = LauncherManager.shared.instantActions

        let snippetRow = try XCTUnwrap(actions.first { $0.id == "snippet.hj" })
        XCTAssertEqual(snippetRow.title, "黄军")
        XCTAssertEqual(snippetRow.pluginId, SnippetInstantPlugin.identifier)
        XCTAssertEqual(actions.first?.id, "snippet.hj", "片段行排在最前，回车直接作用在它上面")
        XCTAssertFalse(actions.contains { $0.id == "plugin:snip" },
                       "已经有片段候选时，不再显示 snip 的通用插件行")
    }

    func test_genericSnipPluginRowStaysWhenNoSnippetMatches() async throws {
        try service.add(keyword: "hj", content: "58066")

        await type("snip zzz", untilNonEmpty: false)
        let actions = LauncherManager.shared.instantActions

        XCTAssertTrue(actions.contains { $0.id == "plugin:snip" },
                      "没有片段匹配时保留通用插件行，回车仍走原来的流程")
        XCTAssertFalse(actions.contains { $0.pluginId == SnippetInstantPlugin.identifier })
    }

    // MARK: - 回车与 Tab

    func test_enterOnSnippetRowCopiesContentAndClosesPanel() async throws {
        try service.add(keyword: "hj", content: "58066")
        await type("snip hj")

        let route = LauncherManager.shared.submitInstantSelection(query: "snip hj")

        guard case .performed = route else {
            return XCTFail("片段行回车应走内置候选的执行路径（复制后关闭面板），实际: \(route)")
        }
        XCTAssertEqual(pasteboard.string(forType: .string), "58066")
        XCTAssertTrue(LauncherManager.shared.instantActions.isEmpty, "执行后候选列表清空")
    }

    func test_tabOnSnippetRowDoesNotLockTheSnipPlugin() async throws {
        try service.add(keyword: "hj", content: "58066")
        await type("snip hj")

        XCTAssertFalse(LauncherManager.shared.handleTabLock(),
                       "片段行上按 Tab 不应锁定到社区插件 snip")
        XCTAssertNil(LauncherManager.shared.lockedCommand)
    }

    // MARK: - 注册与设置页

    func test_defaultRegistryContainsSnippetCandidatesButSettingsListDoesNot() {
        let plugins = BuiltinPluginRegistry.shared.plugins
        XCTAssertTrue(plugins.contains { $0.id == SnippetInstantPlugin.identifier },
                      "片段候选默认注册，启动器才能随输入列出片段")
        XCTAssertFalse(plugins.filter(\.isListedInSettings).contains { $0.id == SnippetInstantPlugin.identifier },
                       "设置页不单独列出片段候选，它跟随 snip 插件的开关")
    }

    func test_snippetCandidatesRankAboveClipboardHistory() {
        XCTAssertGreaterThan(SnippetInstantPlugin.shared.priority, PastePlugin.shared.priority)
    }
}

// MARK: - CommandPlainOutputTests
//
// plugin.json 的 plainOutput（2026-12-25，command mode 可选字段）：
// 声明后插件的 stdout 在面板里按原文显示，不再按 Markdown 渲染。
@MainActor
final class CommandPlainOutputTests: XCTestCase {

    private func decode(_ extra: [String: Any]) throws -> PluginManifest {
        var json: [String: Any] = [
            "name": "plug",
            "version": "0.0.1-test",
            "description": "test",
            "keywords": ["plugkw"],
            "mode": "command",
            "cmd": "echo",
            "args": [] as [String]
        ]
        for (key, value) in extra {
            json[key] = value
        }
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(PluginManifest.self, from: data)
    }

    func test_plainOutputDefaultsToFalseForOldPlugins() throws {
        XCTAssertFalse(try decode([:]).rendersPlainOutput)
        XCTAssertFalse(try decode(["plainOutput": false]).rendersPlainOutput)
    }

    func test_plainOutputTrueIsDecoded() throws {
        XCTAssertTrue(try decode(["plainOutput": true]).rendersPlainOutput)
    }

    func test_plainOutputRoundTripsAndIsOmittedWhenFalse() throws {
        let enabled = try decode(["plainOutput": true, "autoCopyToClipboard": true])
        let encoded = try JSONEncoder().encode(enabled)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["plainOutput"] as? Bool, true)
        XCTAssertEqual(try JSONDecoder().decode(PluginManifest.self, from: encoded), enabled)

        let disabled = try decode([:])
        let plainObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder().encode(disabled)) as? [String: Any]
        )
        XCTAssertNil(plainObject["plainOutput"], "旧插件编码结果不多出字段")
    }

    /// 其他 mode 没有这个概念：输出照常按 Markdown 渲染。
    func test_otherModesNeverRenderPlainOutput() throws {
        let promptJSON: [String: Any] = [
            "name": "promptplug", "version": "0.0.1-test", "description": "test", "keywords": ["p"],
            "mode": "prompt", "systemPrompt": "x", "maxIterations": 1, "autoCopyToClipboard": false
        ]
        let prompt = try JSONDecoder().decode(PluginManifest.self, from: try JSONSerialization.data(withJSONObject: promptJSON))
        XCTAssertFalse(prompt.rendersPlainOutput)
    }

    /// snip 取出的就是用户要的文本：仓库里的 plugins/snip/plugin.json 必须声明 plainOutput。
    func test_snipPluginDeclaresPlainOutput() throws {
        // #file = .../apps/desktop/Tests/BuddyCoreTests/Launcher/SnippetRowsInUnifiedListTests.swift
        let pluginJSON = URL(fileURLWithPath: #file)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("plugins/snip/plugin.json")
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: try Data(contentsOf: pluginJSON))
        XCTAssertTrue(manifest.rendersPlainOutput)
    }
}
