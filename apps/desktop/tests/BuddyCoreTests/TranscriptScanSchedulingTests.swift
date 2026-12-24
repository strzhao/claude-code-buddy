import XCTest
@testable import BuddyCore

// MARK: - TranscriptScanSchedulingTests

/// C-TRANSCRIPT-INCREMENTAL：SessionManager 侧的调度契约
/// - 增量：transcript 追加后，下一条 hook 消息只补新增行的 tokens（不重复计数）
/// - 没长大不读：文件大小没变的会话不进扫描任务
/// - 节流：间隔内的消息不触发新一轮扫描
/// - 空结果不覆盖：transcript 里没有 assistant 行时，保留 set_tokens 写入的值
/// - 会话移除时游标一并丢弃
final class TranscriptScanSchedulingTests: XCTestCase {

    private var scene: MockScene!
    private var manager: SessionManager!
    private var projectsRoot: URL!
    private let sessionId = "scan-s1"
    private let cwd = "/repos/my-project"
    private var transcriptPath: String {
        TranscriptReader.transcriptPath(cwd: cwd, sessionId: sessionId, projectsRoot: projectsRoot.path)
    }

    override func setUp() {
        super.setUp()
        scene = MockScene()
        projectsRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(
            atPath: (transcriptPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: SessionManager.colorFilePath)
    }

    override func tearDown() {
        TestHelpers.settleHeadlessDetection(manager)
        try? FileManager.default.removeItem(at: projectsRoot)
        try? FileManager.default.removeItem(atPath: SessionManager.colorFilePath)
        super.tearDown()
    }

    // MARK: - Helpers

    /// scanInterval 默认 0：每条消息都可触发一轮，测试自己控制节奏
    private func makeManager(scanInterval: TimeInterval = 0) -> SessionManager {
        SessionManager(
            scene: scene,
            headlessResolver: FailFastHeadlessResolver(),
            transcriptProjectsRoot: projectsRoot.path,
            transcriptScanInterval: scanInterval
        )
    }

    private func assistantLine(_ tokens: Int) -> String {
        #"{"type":"assistant","message":{"model":"opus","usage":{"input_tokens":\#(tokens),"output_tokens":0}}}"#
    }

    private func append(_ line: String) {
        let data = Data((line + "\n").utf8)
        guard let handle = FileHandle(forWritingAtPath: transcriptPath) else {
            FileManager.default.createFile(atPath: transcriptPath, contents: data)
            return
        }
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    }

    private func fire(event: String = "thinking") {
        manager.handle(message: TestHelpers.makeMessage(sessionId: sessionId, event: event, cwd: cwd))
    }

    /// 等扫描落定：handle 同步置 inFlight，完成块回主队列，泵 RunLoop 推进
    @discardableResult
    private func settleScan() -> Bool {
        RedTeamAcceptance.waitUntil(timeout: 3) { !self.manager.transcriptScanInFlight }
    }

    // MARK: - Contracts

    func testTokensFromTranscriptLandOnSession() {
        append(assistantLine(100))
        append(assistantLine(7))
        manager = makeManager()

        fire()
        XCTAssertTrue(settleScan())
        XCTAssertEqual(manager.sessions[sessionId]?.totalTokens, 107)
        XCTAssertEqual(manager.sessions[sessionId]?.model, "opus")
        XCTAssertEqual(manager.transcriptFilesRead, 1)
    }

    func testAppendedLinesAreCountedOnce() {
        append(assistantLine(100))
        manager = makeManager()
        fire()
        XCTAssertTrue(settleScan())
        XCTAssertEqual(manager.sessions[sessionId]?.totalTokens, 100)

        append(assistantLine(7))
        fire()
        XCTAssertTrue(settleScan())
        XCTAssertEqual(manager.sessions[sessionId]?.totalTokens, 107, "只补新增行的 tokens")
        XCTAssertEqual(manager.transcriptFilesRead, 2)
        XCTAssertEqual(
            manager.transcriptCursors[sessionId]?.consumedSize,
            TranscriptReader.fileSize(path: transcriptPath))
    }

    func testUnchangedFileIsNotReadAgain() {
        append(assistantLine(100))
        manager = makeManager()
        fire()
        XCTAssertTrue(settleScan())

        fire()   // 文件没长大
        XCTAssertTrue(settleScan())
        XCTAssertEqual(manager.transcriptFilesRead, 1)
    }

    func testScanIsThrottledWithinInterval() {
        append(assistantLine(100))
        manager = makeManager(scanInterval: 60)
        fire()
        XCTAssertTrue(settleScan())

        append(assistantLine(7))
        fire()
        XCTAssertTrue(settleScan())
        XCTAssertEqual(manager.sessions[sessionId]?.totalTokens, 100, "节流窗口内不扫")
        XCTAssertEqual(manager.transcriptFilesRead, 1)
    }

    func testEmptyTranscriptDoesNotOverwriteSetTokens() {
        append(#"{"type":"user","message":{"content":"no assistant here"}}"#)
        manager = makeManager()
        fire()
        XCTAssertTrue(settleScan())

        manager.handle(message: RedTeamAcceptance.makeHookMessage(
            sessionId: sessionId, event: "set_tokens", cwd: cwd, totalTokens: 5_000))
        XCTAssertEqual(manager.sessions[sessionId]?.totalTokens, 5_000)

        append(#"{"type":"user","message":{"content":"still no assistant"}}"#)
        fire()
        XCTAssertTrue(settleScan())
        XCTAssertEqual(manager.transcriptFilesRead, 2)
        XCTAssertEqual(manager.sessions[sessionId]?.totalTokens, 5_000, "空结果不得覆盖 set_tokens")
    }

    func testSessionEndForgetsCursor() {
        append(assistantLine(100))
        manager = makeManager()
        fire()
        XCTAssertTrue(settleScan())
        XCTAssertNotNil(manager.transcriptCursors[sessionId])

        fire(event: "session_end")
        XCTAssertNil(manager.transcriptCursors[sessionId])
    }

    func testMissingTranscriptLeavesSessionUntouched() {
        manager = makeManager()
        fire()
        XCTAssertTrue(settleScan())
        XCTAssertEqual(manager.transcriptFilesRead, 0)
        XCTAssertEqual(manager.sessions[sessionId]?.totalTokens, 0)
    }
}
