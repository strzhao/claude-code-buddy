import XCTest
import Combine
@testable import BuddyCore

// MARK: - Test Doubles

private final class SpyHeadlessResolver: HeadlessResolving, @unchecked Sendable {
    var callCount = 0
    func resolveEntry(pidFor sessionId: String) async -> HeadlessRegistryEntry? {
        callCount += 1
        return nil
    }
}

private struct StubHeadlessChecker: HeadlessChecking {
    let verdictByPid: [Int: HeadlessArgvVerdict]
    let startTimeByPid: [Int: String]

    init(
        verdictByPid: [Int: HeadlessArgvVerdict] = [:],
        startTimeByPid: [Int: String] = [:]
    ) {
        self.verdictByPid = verdictByPid
        self.startTimeByPid = startTimeByPid
    }

    func check(pid: Int) -> HeadlessArgvVerdict {
        verdictByPid[pid] ?? .interactive
    }

    func processStartTime(pid: Int) -> String? {
        startTimeByPid[pid]
    }
}

// MARK: - AgyAndHideCatTests

final class AgyAndHideCatTests: XCTestCase {

    private var tmpDir: URL!
    private var cancellables: Set<AnyCancellable>!

    override func setUp() {
        super.setUp()
        tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("agy-hide-cat-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        cancellables = []
    }

    override func tearDown() {
        cancellables = nil
        try? FileManager.default.removeItem(at: tmpDir)
        super.tearDown()
    }

    private func settleHeadless(_ manager: SessionManager, timeout: TimeInterval = 2.0) {
        let ok = RedTeamAcceptance.waitUntil(timeout: timeout, interval: 0.01) {
            manager.headlessDetectionsInFlight == 0
        }
        XCTAssertTrue(ok, "headless detection did not settle in time")
    }

    private func settleHeadlessAsync(_ manager: SessionManager, timeout: TimeInterval = 2.0) async {
        let ok = await RedTeamAcceptance.waitUntilAsync(timeout: timeout, interval: 0.01) {
            manager.headlessDetectionsInFlight == 0
        }
        XCTAssertTrue(ok, "headless detection did not settle in time")
    }

    func testHideAndShowCatRemovesAndRestoresFromScene() {
        let scene = MockScene()
        let manager = SessionManager(
            scene: scene,
            headlessResolver: FailFastHeadlessResolver(),
            headlessChecker: StubHeadlessChecker()
        )

        manager.handle(message: HookMessage(
            sessionId: "s-hide-1",
            event: .sessionStart,
            timestamp: Date().timeIntervalSince1970,
            cwd: "/tmp/demo"
        ))
        settleHeadless(manager)
        XCTAssertEqual(scene.activeCatCount, 1)
        XCTAssertFalse(manager.sessionInfo(for: "s-hide-1")?.isCatHidden ?? true)

        // Hide cat: removed from scene, session kept in SessionManager
        XCTAssertTrue(manager.setCatHidden(true, for: "s-hide-1"))
        XCTAssertEqual(scene.activeCatCount, 0)
        XCTAssertNotNil(manager.sessionInfo(for: "s-hide-1"))
        XCTAssertTrue(manager.sessionInfo(for: "s-hide-1")?.isCatHidden ?? false)
        XCTAssertTrue(manager.sessionInfo(for: "s-hide-1")?.isMuted ?? false)

        // Subsequent events update state without re-adding cat to scene
        manager.handle(message: HookMessage(
            sessionId: "s-hide-1",
            event: .thinking,
            timestamp: Date().timeIntervalSince1970
        ))
        XCTAssertEqual(scene.activeCatCount, 0)
        XCTAssertEqual(manager.sessionInfo(for: "s-hide-1")?.state, .thinking)

        // Show cat again: restored to scene with current state
        XCTAssertTrue(manager.setCatHidden(false, for: "s-hide-1"))
        XCTAssertEqual(scene.activeCatCount, 1)
        XCTAssertEqual(scene.updateStateCalls.last?.sessionId, "s-hide-1")
        XCTAssertEqual(scene.updateStateCalls.last?.state, .thinking)
        XCTAssertFalse(manager.sessionInfo(for: "s-hide-1")?.isCatHidden ?? true)
        XCTAssertFalse(manager.sessionInfo(for: "s-hide-1")?.isMuted ?? true)
    }

    func testHiddenCatMutesStateChangeEvents() {
        let scene = MockScene()
        let manager = SessionManager(
            scene: scene,
            headlessResolver: FailFastHeadlessResolver(),
            headlessChecker: StubHeadlessChecker()
        )

        var received: [StateChangeEvent] = []
        EventBus.shared.stateChanged
            .filter { $0.sessionId == "s-mute-1" }
            .sink { received.append($0) }
            .store(in: &cancellables)

        manager.handle(message: HookMessage(
            sessionId: "s-mute-1",
            event: .sessionStart,
            timestamp: Date().timeIntervalSince1970
        ))
        settleHeadless(manager)

        // Before hiding: not muted
        manager.handle(message: HookMessage(
            sessionId: "s-mute-1",
            event: .taskComplete,
            timestamp: Date().timeIntervalSince1970
        ))
        XCTAssertEqual(received.last?.isCatHidden, false)
        XCTAssertEqual(received.last?.isMuted, false)

        // After hiding: muted
        manager.setCatHidden(true, for: "s-mute-1")
        manager.handle(message: HookMessage(
            sessionId: "s-mute-1",
            event: .taskComplete,
            timestamp: Date().timeIntervalSince1970
        ))
        XCTAssertEqual(received.last?.isCatHidden, true)
        XCTAssertEqual(received.last?.isMuted, true)

        // After unhiding: unmuted again
        manager.setCatHidden(false, for: "s-mute-1")
        manager.handle(message: HookMessage(
            sessionId: "s-mute-1",
            event: .permissionRequest,
            timestamp: Date().timeIntervalSince1970
        ))
        XCTAssertEqual(received.last?.isCatHidden, false)
        XCTAssertEqual(received.last?.isMuted, false)
    }

    func testHideCatReturnsFalseForUnknownOrHeadlessSession() {
        let scene = MockScene()
        let manager = SessionManager(
            scene: scene,
            headlessResolver: FailFastHeadlessResolver(),
            headlessChecker: StubHeadlessChecker(verdictByPid: [99999: .headless])
        )

        XCTAssertFalse(manager.setCatHidden(true, for: "nonexistent"))

        manager.handle(message: HookMessage(
            sessionId: "agy-headless",
            event: .sessionStart,
            timestamp: Date().timeIntervalSince1970,
            pid: 99999,
            source: "agy"
        ))
        settleHeadless(manager)
        XCTAssertTrue(manager.sessionInfo(for: "agy-headless")?.isHeadless ?? false)
        XCTAssertFalse(manager.setCatHidden(true, for: "agy-headless"))
    }

    @MainActor
    func testQueryHandlerSetCatHiddenAndInspectFields() async throws {
        let scene = MockScene()
        let manager = SessionManager(
            scene: scene,
            headlessResolver: FailFastHeadlessResolver(),
            headlessChecker: StubHeadlessChecker()
        )
        let handler = QueryHandler(sessionManager: manager, scene: scene, eventStore: manager.eventStore)

        manager.handle(message: HookMessage(
            sessionId: "s-qh-1",
            event: .sessionStart,
            timestamp: Date().timeIntervalSince1970,
            cwd: "/tmp/proj",
            source: "agy"
        ))
        await settleHeadlessAsync(manager)

        let hideData = await handler.handle(query: [
            "action": "set_cat_hidden",
            "session_id": "s-qh-1",
            "hidden": true,
        ])
        let hideResp = try JSONSerialization.jsonObject(with: hideData) as? [String: Any]
        let hidePayload = hideResp?["data"] as? [String: Any]
        XCTAssertEqual(hideResp?["status"] as? String, "ok")
        XCTAssertEqual(hidePayload?["is_cat_hidden"] as? Bool, true)
        XCTAssertEqual(hidePayload?["onscreen"] as? Bool, false)

        let inspectData = await handler.handle(query: [
            "action": "inspect",
            "session_id": "s-qh-1",
        ])
        let inspectResp = try JSONSerialization.jsonObject(with: inspectData) as? [String: Any]
        let sessionDict = (inspectResp?["data"] as? [String: Any])?["session"] as? [String: Any]
        XCTAssertEqual(sessionDict?["is_cat_hidden"] as? Bool, true)
        XCTAssertEqual(sessionDict?["onscreen"] as? Bool, false)
        XCTAssertEqual(sessionDict?["source"] as? String, "agy")
    }

    @MainActor
    func testSessionRowViewToggleHideCatCallback() {
        let info = SessionInfo(
            sessionId: "s-row-1",
            label: "demo",
            color: .coral,
            cwd: "/tmp/demo",
            pid: nil,
            terminalId: nil,
            state: .thinking,
            lastActivity: Date(),
            toolDescription: nil,
            model: "gemini-4-neon-medium",
            startedAt: Date(),
            totalTokens: 1000,
            toolCallCount: 2,
            procStart: nil,
            headlessState: .interactive,
            isCatHidden: false,
            source: "agy"
        )
        let row = SessionRowView(session: info)
        var toggleCount = 0
        var clickCount = 0
        row.onToggleHideCat = { toggleCount += 1 }
        row.onClick = { clickCount += 1 }

        row.testHook_toggleHideCat()
        XCTAssertEqual(toggleCount, 1)
        XCTAssertEqual(clickCount, 0)
    }

    // MARK: - agy CLI Support

    func testAgySessionSkipsClaudeRegistryAndUsesDirectPidCheck() {
        let scene = MockScene()
        let spyResolver = SpyHeadlessResolver()
        let checker = StubHeadlessChecker(
            verdictByPid: [42424: .interactive],
            startTimeByPid: [42424: "Sun Dec 27 21:00:00 2026"]
        )
        let manager = SessionManager(
            scene: scene,
            headlessResolver: spyResolver,
            headlessChecker: checker
        )

        manager.handle(message: HookMessage(
            sessionId: "agy-conv-1",
            event: .sessionStart,
            timestamp: Date().timeIntervalSince1970,
            cwd: "/tmp/home",
            pid: 42424,
            source: "agy",
            transcriptPath: "/tmp/transcript.jsonl",
            model: "gemini-4-neon-medium"
        ))
        settleHeadless(manager)

        XCTAssertEqual(spyResolver.callCount, 0, "agy session should not scan ~/.claude/sessions")
        XCTAssertEqual(scene.activeCatCount, 1)
        let info = manager.sessionInfo(for: "agy-conv-1")
        XCTAssertEqual(info?.source, "agy")
        XCTAssertEqual(info?.model, "gemini-4-neon-medium")
        XCTAssertEqual(info?.transcriptPath, "/tmp/transcript.jsonl")
        XCTAssertEqual(info?.headlessState, .interactive)
    }

    func testAgySessionCleanedUpOnTimeoutWhenProcessExits() {
        let scene = MockScene()
        let deadPid = 999_999_991
        let checker = StubHeadlessChecker(
            verdictByPid: [deadPid: .interactive],
            startTimeByPid: [deadPid: "Sun Dec 27 21:00:00 2026"]
        )
        let manager = SessionManager(
            scene: scene,
            headlessResolver: FailFastHeadlessResolver(),
            headlessChecker: checker
        )

        manager.handle(message: HookMessage(
            sessionId: "agy-exit-1",
            event: .sessionStart,
            timestamp: Date().timeIntervalSince1970,
            pid: deadPid,
            source: "agy"
        ))
        settleHeadless(manager)
        XCTAssertEqual(scene.activeCatCount, 1)

        // Because deadPid does not exist (kill(pid, 0) fails with ESRCH), checkTimeouts removes it immediately
        manager.checkTimeouts()
        XCTAssertNil(manager.sessionInfo(for: "agy-exit-1"))
        XCTAssertEqual(scene.activeCatCount, 0)
    }

    func testTranscriptReaderParsesAgyPlannerResponseIncrementally() throws {
        let file = tmpDir.appendingPathComponent("transcript.jsonl")
        let line1 = #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","content":"hello"}"# + "\n"
        let line2 = #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-neon-medium","input_tokens":1000,"cache_read_tokens":250,"output_tokens":150}"# + "\n"
        try (line1 + line2).write(to: file, atomically: true, encoding: .utf8)

        let first = TranscriptReader.scan(path: file.path, from: TranscriptScanCursor())
        XCTAssertEqual(first.stats.model, "gemini-4-neon-medium")
        XCTAssertEqual(first.stats.totalTokens, 1400)

        // Append second PLANNER_RESPONSE and scan incrementally
        let line3 = #"{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-neon-high","input_tokens":500,"cache_read_tokens":0,"output_tokens":100}"# + "\n"
        let fh = try FileHandle(forWritingTo: file)
        try fh.seekToEnd()
        fh.write(Data(line3.utf8))
        try fh.close()

        let second = TranscriptReader.scan(path: file.path, from: first.cursor)
        XCTAssertEqual(second.stats.model, "gemini-4-neon-high")
        XCTAssertEqual(second.stats.totalTokens, 2000)
    }

    func testSessionManagerScansExplicitAgyTranscriptPath() throws {
        let file = tmpDir.appendingPathComponent("agy-transcript.jsonl")
        let line = #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-neon-medium","input_tokens":3000,"cache_read_tokens":500,"output_tokens":200}"# + "\n"
        try line.write(to: file, atomically: true, encoding: .utf8)

        let scene = MockScene()
        let manager = SessionManager(
            scene: scene,
            headlessResolver: FailFastHeadlessResolver(),
            headlessChecker: StubHeadlessChecker(),
            transcriptScanInterval: 0
        )

        manager.handle(message: HookMessage(
            sessionId: "agy-tr-1",
            event: .thinking,
            timestamp: Date().timeIntervalSince1970,
            cwd: "/tmp/agy-proj",
            source: "agy",
            transcriptPath: file.path
        ))

        let settled = RedTeamAcceptance.waitUntil(timeout: 2.0, interval: 0.02) {
            !manager.transcriptScanInFlight && manager.transcriptFilesRead >= 1
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(manager.sessionInfo(for: "agy-tr-1")?.model, "gemini-4-neon-medium")
        XCTAssertEqual(manager.sessionInfo(for: "agy-tr-1")?.totalTokens, 3700)
    }
}
