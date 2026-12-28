import Foundation

struct TranscriptStats: Equatable {
    var model: String?
    var totalTokens: Int

    static let empty = TranscriptStats(model: nil, totalTokens: 0)

    /// 累加：tokens 求和，model 取后出现的 assistant 行的非 nil 值
    static func += (lhs: inout TranscriptStats, rhs: TranscriptStats) {
        lhs = TranscriptStats(model: rhs.model ?? lhs.model, totalTokens: lhs.totalTokens + rhs.totalTokens)
    }

    /// 尾部行（未提交）叠加到累计结果上，用于上报
    static func + (lhs: TranscriptStats, rhs: TranscriptStats) -> TranscriptStats {
        TranscriptStats(model: rhs.model ?? lhs.model, totalTokens: lhs.totalTokens + rhs.totalTokens)
    }
}

/// 增量扫描游标——每个 transcript 文件一份（值类型；主线程持有，扫描时只传快照）。
///
/// - `offset`：已消费到的字节偏移，只跨过**完整行**（以 `\n` 结尾）
/// - `pending`：最后一个 `\n` 之后的尾部字节——那一行可能还没写完。不累计进 `stats`，
///   但每次扫描都重新解析并计入上报结果：文件末尾没有换行的完整行照常上报（兼容旧 `scan` 语义），
///   写了一半的行等补全后也只会计数一次
/// - `stats`：完整行的累计结果（model 取最后一个 assistant 行，tokens 全部求和）
struct TranscriptScanCursor: Equatable {
    var offset: Int = 0
    var pending = Data()
    var stats = TranscriptStats.empty

    /// 本次消费到的文件位置；调用方拿它和新文件大小比较，没长大就不必再读
    var consumedSize: Int { offset + pending.count }
}

enum TranscriptReader {
    /// Claude Code 会话记录的根目录；测试注入临时目录
    static let defaultProjectsRoot = NSHomeDirectory() + "/.claude/projects"

    /// 每次系统读取的字节数，也是读缓冲的初始容量；扩容按倍增，整次扫描只做 O(log n) 次分配。
    /// 内存占用与文件总大小、最长行都无关
    static let chunkSize = 1 << 20

    /// assistant 行的顶层类型标记。Claude Code 用 JSON.stringify 落盘（冒号后无空格），
    /// 顶层 `"type"` 排在 `message` 对象之后，只能整行搜索。命中的行仍做完整 JSON 解析并按
    /// type 二次过滤，所以 tool_result 正文里出现同样字面量只是多解析一行，不影响结果
    private static let assistantMarker: StaticString = "\"type\":\"assistant\""
    /// agy cli transcript 的模型响应行标记（顶层 `"type":"PLANNER_RESPONSE"`）
    private static let plannerResponseMarker: StaticString = "\"type\":\"PLANNER_RESPONSE\""
    private static let newline: UInt8 = 0x0A
    private static let quote: UInt8 = 0x22

    /// JSONL 路径推导：cwd 中所有非字母数字字符替换为 "-"
    static func transcriptPath(
        cwd: String, sessionId: String, projectsRoot: String = defaultProjectsRoot
    ) -> String {
        let encoded = cwd.replacingOccurrences(
            of: "[^a-zA-Z0-9]", with: "-", options: .regularExpression
        )
        return projectsRoot + "/" + encoded + "/" + sessionId + ".jsonl"
    }

    /// 文件大小（字节）；文件不存在返回 nil
    static func fileSize(path: String) -> Int? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? NSNumber else { return nil }
        return size.intValue
    }

    /// 全量扫描：流式从头读到 EOF，提取最新 model 和累计 tokens
    static func scan(path: String) -> TranscriptStats {
        scan(path: path, from: TranscriptScanCursor()).stats
    }

    /// 增量扫描：只读 `cursor.offset` 之后新增的字节，返回新游标和上报结果
    /// （完整行累计 + 尾部未终止行的贡献）。
    /// 文件不存在 → 游标与结果原样返回；文件被截断 / 在游标前被改写 → 游标归零从头重扫。
    static func scan(
        path: String, from cursor: TranscriptScanCursor
    ) -> (cursor: TranscriptScanCursor, stats: TranscriptStats) {
        var cursor = cursor
        guard let handle = FileHandle(forReadingAtPath: path) else {
            return (cursor, cursor.stats + parseTail(cursor.pending))
        }
        defer { try? handle.close() }

        // 游标前一个字节必须是换行：不是就说明文件在游标前被改写
        let size = fileSize(path: path)
        if cursor.offset > 0 {
            try? handle.seek(toOffset: UInt64(cursor.offset - 1))
        }
        let byteBeforeCursor = cursor.offset > 0 ? handle.readData(ofLength: 1) : Data([newline])
        if size.map({ $0 < cursor.consumedSize }) ?? true || byteBeforeCursor.first != newline {
            cursor = TranscriptScanCursor()
        }
        try? handle.seek(toOffset: UInt64(cursor.offset))

        // offset 停在尾部行之前，所以 pending 的字节会随新内容一起被重新读到，读缓冲从空开始
        // （预填 pending 会让尾部行拼两遍）。每块只消费到块内最后一个换行，未终止的尾部搬到
        // 缓冲开头，下一块接在它后面。
        //
        // 不用 Data 的 append / subdata 逐块拼接：变长块反复分配释放会让分配器碎片化，
        // 释放的页长期驻留（实测 434 MB 文件扫完驻留近 500 MB 脏页）
        var capacity = chunkSize
        var storage = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer { storage.deallocate() }
        var filled = 0        // 缓冲里的有效字节数（= 尚未终止的尾部）
        var bytesRead = 0
        while true {
            if capacity - filled < chunkSize {
                capacity *= 2
                let grown = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
                grown.copyMemory(from: storage, byteCount: filled)
                storage.deallocate()
                storage = grown
            }
            let n = read(handle.fileDescriptor, storage + filled, chunkSize)
            if n <= 0 { break }
            filled += n
            bytesRead += n
            let consumed = accumulateCompleteLines(
                in: UnsafeRawBufferPointer(start: storage, count: filled), into: &cursor.stats)
            if consumed > 0 {
                memmove(storage, storage + consumed, filled - consumed)
                filled -= consumed
            }
        }
        let tail = UnsafeRawBufferPointer(start: storage, count: filled)
        cursor.offset = cursor.offset + bytesRead - filled
        cursor.pending = dataCopy(tail)
        return (cursor, cursor.stats + parseTail(tail))
    }

    /// 读取 ~/.claude/sessions/<pid>.json 获取 startedAt
    static func readStartedAt(pid: Int) -> Date? {
        let path = NSHomeDirectory() + "/.claude/sessions/\(pid).json"
        guard let data = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ms = json["startedAt"] as? Double else {
            return nil
        }
        return Date(timeIntervalSince1970: ms / 1000.0)
    }

    // MARK: - Line Processing

    /// 字节切片拷成 Data（交给 JSONSerialization / 存进游标的唯一分配点）
    private static func dataCopy(_ bytes: UnsafeRawBufferPointer) -> Data {
        guard let base = bytes.baseAddress else { return Data() }
        return Data(bytes: base, count: bytes.count)
    }

    /// 按换行切出 `bytes` 里所有完整行逐行累计，返回最后一个完整行之后的字节偏移
    /// （其后是尚未终止的尾部，由调用方留作 pending）。
    /// 非 assistant 行全程只在原始字节上搜索，不做任何分配——这些行占记录 95% 以上的字节，
    /// 旧实现逐行拷贝 + 解析后丢弃，释放的内存碎片化后页长期驻留
    private static func accumulateCompleteLines(
        in bytes: UnsafeRawBufferPointer, into stats: inout TranscriptStats
    ) -> Int {
        guard let base = bytes.baseAddress else { return 0 }
        var lineStart = 0
        while lineStart < bytes.count,
              let newlinePtr = memchr(base + lineStart, Int32(newline), bytes.count - lineStart) {
            let newlineOffset = base.distance(to: UnsafeRawPointer(newlinePtr))
            let line = UnsafeRawBufferPointer(rebasing: bytes[lineStart..<newlineOffset])
            if containsRelevantMarker(line) {
                stats += parseRelevantLine(dataCopy(line))
            }
            lineStart = newlineOffset + 1
        }
        return lineStart
    }

    /// 尾部未终止行：有模型响应标记才解析
    private static func parseTail(_ tail: UnsafeRawBufferPointer) -> TranscriptStats {
        guard !tail.isEmpty, containsRelevantMarker(tail) else { return .empty }
        return parseRelevantLine(dataCopy(tail))
    }

    private static func parseTail(_ tail: Data) -> TranscriptStats {
        tail.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> TranscriptStats in
            parseTail(raw)
        }
    }

    /// 把已经命中标记的行交给 JSONSerialization，并按顶层 type 二次过滤：
    /// - Claude Code：`type == "assistant"` + `message.{model, usage}`
    /// - agy cli：`type == "PLANNER_RESPONSE"` + 顶层 `{model, input_tokens, output_tokens, cache_read_tokens}`
    private static func parseRelevantLine(_ line: Data) -> TranscriptStats {
        guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = json["type"] as? String else {
            return .empty
        }
        if type == "assistant", let message = json["message"] as? [String: Any] {
            var stats = TranscriptStats.empty
            if let model = message["model"] as? String {
                stats.model = model
            }
            if let usage = message["usage"] as? [String: Any] {
                let input = usage["input_tokens"] as? Int ?? 0
                let output = usage["output_tokens"] as? Int ?? 0
                let cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
                let cacheCreate = usage["cache_creation_input_tokens"] as? Int ?? 0
                stats.totalTokens = input + output + cacheRead + cacheCreate
            }
            return stats
        }
        if type == "PLANNER_RESPONSE" {
            var stats = TranscriptStats.empty
            if let model = json["model"] as? String, !model.isEmpty {
                stats.model = model
            }
            let input = json["input_tokens"] as? Int ?? 0
            let output = json["output_tokens"] as? Int ?? 0
            let cacheRead = json["cache_read_tokens"] as? Int ?? 0
            stats.totalTokens = input + output + cacheRead
            return stats
        }
        return .empty
    }

    /// 字节级搜索 assistant 标记：memchr 定位首字节 `"` 再比对整段，不经过 Swift 字符串
    static func containsAssistantMarker(_ line: Data) -> Bool {
        line.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            containsMarker(assistantMarker, in: raw)
        }
    }

    private static func containsRelevantMarker(_ line: UnsafeRawBufferPointer) -> Bool {
        containsMarker(assistantMarker, in: line) || containsMarker(plannerResponseMarker, in: line)
    }

    private static func containsMarker(_ marker: StaticString, in line: UnsafeRawBufferPointer) -> Bool {
        let markerLength = marker.utf8CodeUnitCount
        // 标记起点允许出现的最后位置（不含）：之后剩余字节不足以放下整个标记
        let lastStart = line.count - markerLength + 1
        guard let base = line.baseAddress, lastStart > 0 else { return false }
        var searchFrom = 0
        while searchFrom < lastStart,
              let candidate = memchr(base + searchFrom, Int32(quote), lastStart - searchFrom) {
            if memcmp(candidate, marker.utf8Start, markerLength) == 0 {
                return true
            }
            searchFrom = base.distance(to: UnsafeRawPointer(candidate)) + 1
        }
        return false
    }
}
