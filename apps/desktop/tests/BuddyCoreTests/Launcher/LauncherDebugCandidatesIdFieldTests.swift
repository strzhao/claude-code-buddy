import AppKit
import XCTest
@testable import BuddyCore

// MARK: - LauncherDebugCandidatesIdFieldTests
//
// 蓝队单元测试（2026-09-28）：debug candidates 序列化补 `id` 字段。
// 契约：候选元素 = { id, pluginId, title, subtitle, score, source }（additive 超集），
//       id = LauncherAction.id（app 行 = .app 绝对路径，AppLauncherPlugin.swift 实证）。
// 驱动：QueryHandler.handle(query:) in-process（既有可测入口，红队验收文件同构）。

@MainActor
final class LauncherDebugCandidatesIdFieldTests: XCTestCase {

    private var manager: SessionManager!
    private var scene: MockScene!
    private var eventStore: EventStore!
    private var pasteboard: NSPasteboard!

    override func setUp() async throws {
        try await super.setUp()
        let (m, s) = TestHelpers.makeManager(scene: MockScene())
        manager = m
        scene = s
        eventStore = manager.eventStore
        pasteboard = NSPasteboard(name: NSPasteboard.Name("ccb-id-field-test-\(UUID().uuidString)"))
        // 隔离：排除本机已装社区插件干扰（本测试只关心 mock 行的序列化字段）
        LauncherManager.shared.pluginsOverride = []
    }

    override func tearDown() async throws {
        LauncherManager.shared.pluginsOverride = nil
        try await super.tearDown()
    }

    private final class MockIdFieldPlugin: BuiltinPlugin {
        let id = "id-field-mock"
        let priority = 200
        let sectionTitle = "调试"
        func actions(for query: String) async -> [LauncherAction] {
            guard !query.isEmpty else { return [] }
            return [
                LauncherAction(
                    id: "/Applications/Mock App.app",
                    title: "Mock 行",
                    subtitle: nil,
                    icon: nil,
                    iconEmoji: nil,
                    pluginId: "id-field-mock",
                    score: 1000,
                    perform: {}
                )
            ]
        }
    }

    /// 候选元素含 id 且 == LauncherAction.id；key 集合 ⊇ 六字段超集（既有五字段不回归）。
    func test_candidates_elementsContainIdEqualToActionId_sixFieldSuperset() async throws {
        let registry = BuiltinPluginRegistry(plugins: [MockIdFieldPlugin()])
        let handler = QueryHandler(
            sessionManager: manager,
            scene: scene,
            eventStore: eventStore,
            registry: registry,
            pasteboard: pasteboard
        )

        let data = await handler.handle(query: [
            "action": "launcher_debug_candidates",
            "query": "mock"
        ])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["status"] as? String, "ok", "实际=\(json)")
        let payload = try XCTUnwrap(json["data"] as? [String: Any])
        let candidates = try XCTUnwrap(payload["candidates"] as? [[String: Any]])
        XCTAssertFalse(candidates.isEmpty, "query=mock 应命中 mock 插件候选")

        let first = candidates[0]
        XCTAssertEqual(first["id"] as? String, "/Applications/Mock App.app",
                       "候选元素必须含 id 且 == LauncherAction.id，实际=\(first)")
        let keys = Set(first.keys)
        for key in ["id", "pluginId", "title", "subtitle", "score", "source"] {
            XCTAssertTrue(keys.contains(key), "候选元素 key 集合应含 \(key)，实际=\(keys)")
        }
    }
}
