import XCTest
@testable import BuddyCore

final class TranscriptReaderTests: XCTestCase {

    private var tmpDir: URL!

    override func setUp() {
        super.setUp()
        tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tmpDir)
        super.tearDown()
    }

    // MARK: - transcriptPath

    func testTranscriptPathEncodesSlashes() {
        let result = TranscriptReader.transcriptPath(cwd: "/Users/alice/my-project", sessionId: "abc-123")
        XCTAssertTrue(result.hasSuffix("/abc-123.jsonl"))
        XCTAssertTrue(result.contains("-Users-alice-my-project"))
        XCTAssertFalse(result.contains("/Users/alice"))
    }

    func testTranscriptPathSpecialChars() {
        let result = TranscriptReader.transcriptPath(cwd: "/Users/alice/project name (v2)", sessionId: "s1")
        // Spaces, parens all become dashes
        XCTAssertTrue(result.contains("-Users-alice-project-name--v2-"))
    }

    func testTranscriptPathPreservesAlphanumeric() {
        let result = TranscriptReader.transcriptPath(cwd: "/abc123", sessionId: "s1")
        XCTAssertTrue(result.contains("-abc123"))
    }

    // MARK: - scan

    func testScanMissingFileReturnsZero() {
        let stats = TranscriptReader.scan(path: "/nonexistent/path/file.jsonl")
        XCTAssertNil(stats.model)
        XCTAssertEqual(stats.totalTokens, 0)
    }

    func testScanEmptyFileReturnsZero() {
        let path = tmpDir.appendingPathComponent("empty.jsonl").path
        FileManager.default.createFile(atPath: path, contents: Data())
        let stats = TranscriptReader.scan(path: path)
        XCTAssertNil(stats.model)
        XCTAssertEqual(stats.totalTokens, 0)
    }

    func testScanExtractsModelAndTokens() {
        let line = """
        {"type":"assistant","message":{"model":"claude-3-opus","usage":{"input_tokens":100,"output_tokens":50,"cache_read_input_tokens":20,"cache_creation_input_tokens":10}}}
        """
        let path = tmpDir.appendingPathComponent("transcript.jsonl").path
        try! line.write(toFile: path, atomically: true, encoding: .utf8)

        let stats = TranscriptReader.scan(path: path)
        XCTAssertEqual(stats.model, "claude-3-opus")
        XCTAssertEqual(stats.totalTokens, 180) // 100+50+20+10
    }

    func testScanAccumulatesAcrossLines() {
        let lines = [
            #"{"type":"assistant","message":{"model":"claude-3-opus","usage":{"input_tokens":100,"output_tokens":50}}}"#,
            #"{"type":"assistant","message":{"model":"claude-3-opus","usage":{"input_tokens":200,"output_tokens":30}}}"#,
        ].joined(separator: "\n")
        let path = tmpDir.appendingPathComponent("multi.jsonl").path
        try! lines.write(toFile: path, atomically: true, encoding: .utf8)

        let stats = TranscriptReader.scan(path: path)
        XCTAssertEqual(stats.totalTokens, 380) // (100+50) + (200+30)
    }

    func testScanIgnoresNonAssistantLines() {
        let lines = [
            #"{"type":"user","message":{"content":"hello"}}"#,
            #"{"type":"assistant","message":{"model":"opus","usage":{"input_tokens":10,"output_tokens":5}}}"#,
        ].joined(separator: "\n")
        let path = tmpDir.appendingPathComponent("mixed.jsonl").path
        try! lines.write(toFile: path, atomically: true, encoding: .utf8)

        let stats = TranscriptReader.scan(path: path)
        XCTAssertEqual(stats.totalTokens, 15)
    }

    func testScanPicksLastModel() {
        let lines = [
            #"{"type":"assistant","message":{"model":"claude-3-haiku","usage":{"input_tokens":1,"output_tokens":1}}}"#,
            #"{"type":"assistant","message":{"model":"claude-3-opus","usage":{"input_tokens":1,"output_tokens":1}}}"#,
        ].joined(separator: "\n")
        let path = tmpDir.appendingPathComponent("models.jsonl").path
        try! lines.write(toFile: path, atomically: true, encoding: .utf8)

        let stats = TranscriptReader.scan(path: path)
        XCTAssertEqual(stats.model, "claude-3-opus")
    }

    // MARK: - incremental scan（C-TRANSCRIPT-INCREMENTAL）

    /// 真实 Claude Code 行序：顶层 "type" 排在 message 对象之后
    private func assistantLine(_ model: String = "opus", tokens: Int) -> String {
        #"{"parentUuid":"x","message":{"id":"msg_1","type":"message","role":"assistant","model":"\#(model)","usage":{"input_tokens":\#(tokens),"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}},"type":"assistant"}"#
    }

    private func userLine(_ content: String = "tool result") -> String {
        #"{"type":"user","message":{"content":"\#(content)"}}"#
    }

    private func write(_ text: String, to path: String) {
        try! text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func append(_ text: String, to path: String) {
        guard let handle = FileHandle(forWritingAtPath: path) else {
            write(text, to: path)
            return
        }
        handle.seekToEndOfFile()
        handle.write(Data(text.utf8))
        try? handle.close()
    }

    func testFullScanAndIncrementalScanAgree() {
        let path = tmpDir.appendingPathComponent("agree.jsonl").path
        let text = assistantLine(tokens: 100) + "\n" + userLine() + "\n" + assistantLine("haiku", tokens: 7) + "\n"
        write(text, to: path)

        let output = TranscriptReader.scan(path: path, from: TranscriptScanCursor())
        XCTAssertEqual(output.stats, TranscriptReader.scan(path: path))
        XCTAssertEqual(output.stats, TranscriptStats(model: "haiku", totalTokens: 107))
        XCTAssertEqual(output.cursor.offset, text.utf8.count)
        XCTAssertTrue(output.cursor.pending.isEmpty)
    }

    func testIncrementalScanCountsAppendedLinesOnce() {
        let path = tmpDir.appendingPathComponent("append.jsonl").path
        write(assistantLine(tokens: 100) + "\n", to: path)
        let first = TranscriptReader.scan(path: path, from: TranscriptScanCursor())

        append(userLine() + "\n" + assistantLine(tokens: 7) + "\n", to: path)
        let second = TranscriptReader.scan(path: path, from: first.cursor)
        XCTAssertEqual(second.stats.totalTokens, 107, "只应加上新增 assistant 行的 tokens")
        XCTAssertEqual(second.cursor.offset, TranscriptReader.fileSize(path: path))
        XCTAssertTrue(second.cursor.pending.isEmpty)
    }

    func testTailWithoutTrailingNewlineIsReportedButNotCommitted() {
        let path = tmpDir.appendingPathComponent("tail.jsonl").path
        let first = assistantLine(tokens: 100)
        let second = assistantLine(tokens: 7)
        write(first + "\n" + second, to: path)   // 末行没有换行

        let output = TranscriptReader.scan(path: path, from: TranscriptScanCursor())
        XCTAssertEqual(output.stats.totalTokens, 107, "未终止的末行照常上报")
        XCTAssertEqual(output.cursor.stats.totalTokens, 100, "未终止的末行不累计进游标")
        XCTAssertEqual(output.cursor.offset, first.utf8.count + 1)
        XCTAssertEqual(output.cursor.pending, Data(second.utf8))

        append("\n" + assistantLine(tokens: 3) + "\n", to: path)
        let next = TranscriptReader.scan(path: path, from: output.cursor)
        XCTAssertEqual(next.stats.totalTokens, 110, "补全后的行只计数一次")
        XCTAssertEqual(next.cursor.offset, TranscriptReader.fileSize(path: path))
        XCTAssertTrue(next.cursor.pending.isEmpty)
    }

    func testPartiallyWrittenLineIsNotDoubleCounted() {
        let path = tmpDir.appendingPathComponent("partial.jsonl").path
        let first = assistantLine(tokens: 100)
        let second = assistantLine(tokens: 7)
        write(first + "\n" + String(second.prefix(second.count / 2)), to: path)   // 写到一半

        let output = TranscriptReader.scan(path: path, from: TranscriptScanCursor())
        XCTAssertEqual(output.stats.totalTokens, 100, "半行不是合法 JSON，不贡献 tokens")

        append(String(second.suffix(second.count - second.count / 2)) + "\n", to: path)
        let next = TranscriptReader.scan(path: path, from: output.cursor)
        XCTAssertEqual(next.stats.totalTokens, 107)
    }

    func testTruncatedFileIsRescannedFromStart() {
        let path = tmpDir.appendingPathComponent("truncate.jsonl").path
        write(assistantLine(tokens: 100) + "\n" + assistantLine(tokens: 7) + "\n", to: path)
        let output = TranscriptReader.scan(path: path, from: TranscriptScanCursor())
        XCTAssertEqual(output.stats.totalTokens, 107)

        write(assistantLine("haiku", tokens: 3) + "\n", to: path)   // 更短的新内容
        let next = TranscriptReader.scan(path: path, from: output.cursor)
        XCTAssertEqual(next.stats, TranscriptStats(model: "haiku", totalTokens: 3))
    }

    func testRewrittenFileIsRescannedFromStart() {
        let path = tmpDir.appendingPathComponent("rewrite.jsonl").path
        write(assistantLine(tokens: 100) + "\n", to: path)
        let output = TranscriptReader.scan(path: path, from: TranscriptScanCursor())

        // 新内容更长，但游标前一个字节不再是换行（文件在游标前被改写）
        let rewritten = userLine("x") + "\n" + assistantLine("haiku", tokens: 3) + "\n"
        write(rewritten, to: path)
        XCTAssertGreaterThan(rewritten.utf8.count, output.cursor.consumedSize)
        XCTAssertNotEqual(rewritten.utf8[rewritten.utf8.index(rewritten.utf8.startIndex, offsetBy: output.cursor.offset - 1)], UInt8(ascii: "\n"))

        let next = TranscriptReader.scan(path: path, from: output.cursor)
        XCTAssertEqual(next.stats, TranscriptStats(model: "haiku", totalTokens: 3))
    }

    func testMissingFileReturnsCursorUnchanged() {
        let path = tmpDir.appendingPathComponent("missing.jsonl").path
        let cursor = TranscriptScanCursor(
            offset: 5, pending: Data(), stats: TranscriptStats(model: "opus", totalTokens: 9))

        let output = TranscriptReader.scan(path: path, from: cursor)
        XCTAssertEqual(output.cursor, cursor)
        XCTAssertEqual(output.stats, cursor.stats)
    }

    func testAssistantMarkerNestedInToolResultIsStillFilteredByType() {
        // tool_result 里带一个真的嵌套 {"type":"assistant"} 对象：字节预筛会命中，必须靠解析后的 type 过滤
        let lines = [
            #"{"type":"user","message":{"content":[{"type":"tool_result","content":{"nested":{"type":"assistant"}}}]}}"#,
            #"{"type":"user","message":{"content":"escaped \"type\":\"assistant\" in string"}}"#,
            assistantLine(tokens: 7),
        ].joined(separator: "\n") + "\n"
        let path = tmpDir.appendingPathComponent("marker.jsonl").path
        write(lines, to: path)

        let stats = TranscriptReader.scan(path: path)
        XCTAssertEqual(stats, TranscriptStats(model: "opus", totalTokens: 7))
    }

    func testLinesSpanningChunkBoundaryAreCounted() {
        let path = tmpDir.appendingPathComponent("chunks.jsonl").path
        // user 行跨过 1 MiB 块边界；assistant 行自己也跨过边界
        let padding = userLine(String(repeating: "x", count: TranscriptReader.chunkSize + 123))
        let bigText = String(repeating: "y", count: TranscriptReader.chunkSize / 2)
        let bigAssistant = #"{"type":"assistant","message":{"model":"opus","content":[{"type":"text","text":"\#(bigText)"}],"usage":{"input_tokens":5,"output_tokens":6}}}"#
        let text = assistantLine(tokens: 100) + "\n" + padding + "\n" + bigAssistant + "\n"
            + assistantLine(tokens: 7) + "\n"
        write(text, to: path)

        let output = TranscriptReader.scan(path: path, from: TranscriptScanCursor())
        XCTAssertEqual(output.stats.totalTokens, 118)
        XCTAssertEqual(output.cursor.offset, text.utf8.count)
        XCTAssertTrue(output.cursor.pending.isEmpty)
    }

    // MARK: - readStartedAt

    func testReadStartedAtMissingFileReturnsNil() {
        XCTAssertNil(TranscriptReader.readStartedAt(pid: Int.max))
    }
}
