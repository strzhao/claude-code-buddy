import XCTest
@testable import BuddyCore

// MARK: - AppIndexChineseAliasAcceptanceTests
//
// 红队验收测试：AppIndex 中文名索引缺口（本地化别名三层并集）
//
// 谓词覆盖对照（仅 [det-machine]；[real-process] 谓词由 QA 阶段用
// `buddy launcher debug candidates` 真机求值，见 state.md ## 验收场景，不进 XCTest）：
//   场景1.P2 → test_scenario1P2_localizedAliasRiliEntry_ranksFirstWithPositiveScore
//   场景2.P1 → test_scenario2P1_fixtureZhCNLproj_aliasUnionKeepsOriginalName
//   场景2.P1 → test_scenario2P1_localizedExtraAliases_fixtureOnlyZhCNLproj_containsChineseName
//   场景2.P2 → test_scenario2P2_unionDedupes_localizedNameAppearsExactlyOnce
//   场景4.P1 → test_scenario4P1_wechatAlias_stillHitsWithPositiveScore
//   场景4.P2 → test_scenario4P2_bilibiliAlias_stillHitsWithPositiveScore
//   场景5.P2 → test_scenario5P2_englishCalendarQuery_stillRanksFixtureFirst
//   场景6.P1 → test_scenario6P1_noLocaleApp_entryBuiltWithOriginalNameFallback
//   场景6.P1 → test_scenario6P1_localizedExtraAliases_emptyAppDir_returnsEmpty
//
// 注入点：仅使用设计文档 `## 契约规约` 已声明的接口名
//   - AppIndexScanner.localizedExtraAliases(for:) / AppIndexScanner.makeEntry(for:)（本次新增 seam）
//   - AppEntry(url:name:aliases:) / AppIndex(fixedEntries:) / AppIndex.search / AppMatcher.score（既有，
//     与既有 AppIndexTests / AppIndexAcceptanceTests 同面）
//
// CONTRACT_AMBIGUOUS: 契约示例只写 `zh_CN.lproj/InfoPlist.strings`，未声明 lproj 探测根路径
//   （`<app>/Contents/Resources/` 标准 bundle 布局 vs `<app>/` 扁平布局）。fixture 在**两个布局各放
//   一份同名同值文件**对冲——无论实现探测哪个根都能命中；断言语义不变（本地化名并入 + 去重）。
//
// 红队红线：不读取 Sources/ 下任何实现代码。实现缺席时本文件无法编译（localizedExtraAliases /
// makeEntry 未定义）= 预期 TDD 红灯。
//
// Mutation-Survival 说明（kill no-op）：
//   - 1.P2 条目 name 取英文「Calendar」（复刻真实 Calendar.app：英文文件名 + 中文别名），
//     query「日历」对 name「calendar」构不成子序列（r 为末字符、其后无 i）——别名缺「日历」时
//     必然 0 分被过滤，断言非空即 kill no-op。
//   - score > 0 的可观测锚 = AppIndex.search 的既有 C4-b 契约（score==0 条目被过滤不出现在
//     结果中，见 AppIndexAcceptanceTests.test_C4b）+ 辅以 AppMatcher.score 对别名的直算 max > 0。

@MainActor
final class AppIndexChineseAliasAcceptanceTests: XCTestCase {

    // MARK: - fixture 基建

    private var fixtureRoots: [URL] = []

    override func tearDown() {
        for root in fixtureRoots {
            try? FileManager.default.removeItem(at: root)
        }
        fixtureRoots = []
        super.tearDown()
    }

    /// 在临时目录构造 fixture `.app`（OS 临时目录默认不在 Spotlight 索引范围，
    /// MDItem 路对 fixture 自然静默——与设计文档「headless 断言不依赖本机 locale/Spotlight」一致）。
    /// - Parameters:
    ///   - infoPlist: 写入 `<app>/Contents/Info.plist` 的键值（nil = 不写 Info.plist）
    ///   - zhCNStrings: 写入 `zh_CN.lproj/InfoPlist.strings` 的键值（nil = 不写 lproj）
    private func makeFixtureApp(named name: String,
                                infoPlist: [String: String]? = nil,
                                zhCNStrings: [String: String]? = nil) throws -> URL {
        let outer = FileManager.default.temporaryDirectory
            .appendingPathComponent("redteam-alias-\(name)-\(UUID().uuidString.prefix(8))")
        let appURL = outer.appendingPathComponent("\(name).app")
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        fixtureRoots.append(outer)

        if let infoPlist = infoPlist {
            let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
            try FileManager.default.createDirectory(
                at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.xmlPlistData(dict: infoPlist).write(to: plistURL)
        }
        if let zhCNStrings = zhCNStrings {
            let data = Self.xmlPlistData(dict: zhCNStrings)
            // 布局 A：标准 bundle 布局（系统/第三方 app 实际布局）
            let standardDir = appURL.appendingPathComponent("Contents/Resources/zh_CN.lproj")
            try FileManager.default.createDirectory(at: standardDir, withIntermediateDirectories: true)
            try data.write(to: standardDir.appendingPathComponent("InfoPlist.strings"))
            // 布局 B：扁平布局（CONTRACT_AMBIGUOUS 对冲，见文件头）
            let flatDir = appURL.appendingPathComponent("zh_CN.lproj")
            try FileManager.default.createDirectory(at: flatDir, withIntermediateDirectories: true)
            try data.write(to: flatDir.appendingPathComponent("InfoPlist.strings"))
        }
        return appURL
    }

    /// 生成 XML plist Data（NSDictionary(contentsOf:) 可读；键值均为 ASCII/CJK 字面量，无需转义）。
    private static func xmlPlistData(dict: [String: String]) -> Data {
        let body = dict.map { key, value in
            "<key>\(key)</key><string>\(value)</string>"
        }.joined()
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
            + "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
            + "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
            + "<plist version=\"1.0\"><dict>\(body)</dict></plist>\n"
        return Data(xml.utf8)
    }

    /// 注入固定条目列表的 AppIndex（不扫盘，与 AppIndexAcceptanceTests 同 seam）。
    private func makeIndex(entries: [AppEntry]) -> AppIndex {
        AppIndex(fixedEntries: entries)
    }

    /// makeEntry 产出条目的公共契约 guard（契约 invariant：aliases 非空且首元素 == nameLower）。
    private func assertEntryContract(_ entry: AppEntry, expectedName: String,
                                     file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(entry.name, expectedName,
                       "makeEntry: 条目 name 应为目录名去 .app", file: file, line: line)
        XCTAssertFalse(entry.aliases.isEmpty,
                       "makeEntry: aliases 不得为空（任何来源失败不得阻断条目构建）", file: file, line: line)
        XCTAssertEqual(entry.aliases.first, entry.nameLower,
                       "makeEntry: aliases 首元素必须 == nameLower", file: file, line: line)
    }

    /// 辅助硬断言：条目别名集合对 query 的 matcher 直算 max 分 > 0
    /// （score > 0 的 matcher 级直证，与 search 过滤锚互为补充）。
    private func assertAliasScorePositive(_ entry: AppEntry, query: String,
                                          file: StaticString = #filePath, line: UInt = #line) {
        let maxScore = entry.aliases.map { AppMatcher.score(query: query, name: $0) }.max() ?? 0
        XCTAssertGreaterThan(maxScore, 0,
                             "query「\(query)」对条目别名的最高 matcher 分必须 > 0，实际 \(maxScore)",
                             file: file, line: line)
    }

    // MARK: - 场景 1.P2：中文别名条目，「日历」查询 rank 1 且分 > 0（headless，locale 无关）

    /// While 索引中存在含本地化别名「日历」的应用条目，When 以「日历」查询匹配打分，
    /// Then 该条目 score > 0 且排名第一。
    /// 条目复刻真实 Calendar.app 形态：英文文件名 + 中文本地化别名（name「Calendar」对 query「日历」
    /// 构不成子序列 → 命中只能来自别名「日历」，蓝队未并入别名时本测试必红）。
    func test_scenario1P2_localizedAliasRiliEntry_ranksFirstWithPositiveScore() {
        let calendarURL = URL(fileURLWithPath: "/Applications/Calendar.app")
        let calendar = AppEntry(
            url: calendarURL,
            name: "Calendar",
            aliases: ["calendar", "日历", "rili", "rl"]
        )
        // 不匹配 decoy：守护 search 过滤语义在场（非全量返回），使 rank==1 是真实排序结论
        let decoy = AppEntry(url: URL(fileURLWithPath: "/Applications/Notifier.app"), name: "Notifier")

        let index = makeIndex(entries: [decoy, calendar])
        let results = index.search("日历", limit: 10)

        XCTAssertFalse(results.isEmpty, "「日历」必须命中含本地化别名「日历」的条目（score>0 才会出现在结果中）")
        XCTAssertEqual(results.first?.url.path, calendarURL.path,
                       "「日历」查询下 Calendar 条目必须排名第一，实际第一为 \(String(describing: results.first?.name))")
        XCTAssertTrue(results.contains { $0.name == "Calendar" }, "Calendar 条目必须在候选中")
        XCTAssertFalse(results.contains { $0.name == "Notifier" },
                       "不匹配 decoy 不得出现（C4-b：score==0 被过滤，锚定 score>0 语义）")
        assertAliasScorePositive(calendar, query: "日历")
    }

    // MARK: - 场景 2.P1：索引层本地化别名并集 + 英文原名保留

    /// When 为含 zh_CN.lproj/InfoPlist.strings{中文名} 的 fixture .app 构建索引条目，
    /// Then aliases 并入本地化中文名且英文原名仍保留（大小写不敏感匹配）。
    func test_scenario2P1_fixtureZhCNLproj_aliasUnionKeepsOriginalName() throws {
        let appURL = try makeFixtureApp(named: "QrFixture",
                                        zhCNStrings: ["CFBundleName": "二维码"])

        let entry = AppIndexScanner.makeEntry(for: appURL)
        assertEntryContract(entry, expectedName: "QrFixture")

        XCTAssertTrue(entry.aliases.contains("二维码"),
                      "索引层必须把 lproj 本地化中文名并入 aliases，实际 \(entry.aliases)")
        XCTAssertTrue(entry.aliases.contains { $0.lowercased() == "qrfixture" },
                      "英文原名（大小写不敏感）必须仍保留在 aliases，实际 \(entry.aliases)")
    }

    /// 契约边界例（seam 直驱）：Given fixture `.app` 仅含 zh_CN.lproj/InfoPlist.strings{CFBundleName:"二维码"}
    /// When localizedExtraAliases(for:) Then 返回含「二维码」（不依赖 Spotlight/MDItem）；
    /// 且不含 url 文件名自身（契约 invariant）。
    func test_scenario2P1_localizedExtraAliases_fixtureOnlyZhCNLproj_containsChineseName() throws {
        let appURL = try makeFixtureApp(named: "QrFixture",
                                        zhCNStrings: ["CFBundleName": "二维码"])

        let aliases = AppIndexScanner.localizedExtraAliases(for: appURL)

        XCTAssertTrue(aliases.contains("二维码"),
                      "lproj 本地化名必须出现在 localizedExtraAliases 结果中，实际 \(aliases)")
        XCTAssertFalse(aliases.contains { $0.lowercased() == "qrfixture" },
                       "结果不得含 url 文件名自身（case-insensitive），实际 \(aliases)")
    }

    // MARK: - 场景 2.P2：两路来源重合 → 并集去重

    /// While 两路来源返回同一本地化名（重合），索引层 shall 对并集结果去重：
    /// fixture 同时含 Info.plist CFBundleName（bundle 路）与 zh_CN.lproj/InfoPlist.strings 同名值
    /// （lproj 路）→ 本地化名在 aliases 中出现次数 == 1。
    /// （MDItem 路重合按场景绑定说明不进 headless，由真机场景 1.P1/3.P1 端到端覆盖。）
    func test_scenario2P2_unionDedupes_localizedNameAppearsExactlyOnce() throws {
        let appURL = try makeFixtureApp(
            named: "QrDupe",
            infoPlist: ["CFBundleName": "二维码"],
            zhCNStrings: ["CFBundleName": "二维码"]
        )

        let entry = AppIndexScanner.makeEntry(for: appURL)
        assertEntryContract(entry, expectedName: "QrDupe")

        XCTAssertTrue(entry.aliases.contains("二维码"),
                      "两路重合的本地化名必须至少出现一次，实际 \(entry.aliases)")
        XCTAssertEqual(entry.aliases.filter { $0 == "二维码" }.count, 1,
                       "两路来源重合的本地化名在并集去重后必须恰好出现 1 次，实际 \(entry.aliases)")
    }

    // MARK: - 场景 4.P1 / 4.P2：既有别名命中回归（wechat / bilibili 不破）

    /// While 索引含别名 wechat 的应用条目，When 以 wechat 查询，Then 命中该条目且分数 > 0。
    /// 形态复刻既有 AppIndexTests 回归面（微信.app：中文名 + 英文别名）。
    func test_scenario4P1_wechatAlias_stillHitsWithPositiveScore() {
        let wechat = AppEntry(
            url: URL(fileURLWithPath: "/Applications/微信.app"),
            name: "微信",
            aliases: ["wechat", "weixin", "微信", "tencent"]
        )
        let decoy = AppEntry(url: URL(fileURLWithPath: "/Applications/Notes.app"), name: "Notes")

        let index = makeIndex(entries: [decoy, wechat])
        let results = index.search("wechat", limit: 10)

        XCTAssertFalse(results.isEmpty, "wechat 查询必须命中条目（回归不破）")
        XCTAssertEqual(results.first?.name, "微信", "wechat 查询的第一名必须是微信条目")
        XCTAssertFalse(results.contains { $0.name == "Notes" }, "不匹配 decoy 不得出现")
        assertAliasScorePositive(wechat, query: "wechat")
    }

    /// While 索引含别名 bilibili 的应用条目，When 以 bilibili 查询，Then 命中该条目且分数 > 0。
    func test_scenario4P2_bilibiliAlias_stillHitsWithPositiveScore() {
        let bilibili = AppEntry(
            url: URL(fileURLWithPath: "/Applications/哔哩哔哩.app"),
            name: "哔哩哔哩",
            aliases: ["哔哩哔哩", "bilibili", "bilibiliPC"]
        )
        let decoy = AppEntry(url: URL(fileURLWithPath: "/Applications/Notes.app"), name: "Notes")

        let index = makeIndex(entries: [decoy, bilibili])
        let results = index.search("bilibili", limit: 10)

        XCTAssertFalse(results.isEmpty, "bilibili 查询必须命中条目（回归不破）")
        XCTAssertEqual(results.first?.name, "哔哩哔哩", "bilibili 查询的第一名必须是哔哩哔哩条目")
        XCTAssertFalse(results.contains { $0.name == "Notes" }, "不匹配 decoy 不得出现")
        assertAliasScorePositive(bilibili, query: "bilibili")
    }

    // MARK: - 场景 5.P2：英文「calendar」既有命中保持（反向回归）

    /// While 新增中文与拼音别名已并入 aliases（经 makeEntry 真实管线），When 以英文 calendar 查询，
    /// Then Calendar 条目 rank 1 且 score > 0。
    /// 反向回归本质：别名扩容不得挤掉英文前缀命中——decoy「MyCalendar」以 contains/子序列弱分在榜，
    /// 守护 rank==1 是真实排序结论而非空场自证。
    func test_scenario5P2_englishCalendarQuery_stillRanksFixtureFirst() throws {
        let appURL = try makeFixtureApp(named: "Calendar",
                                        zhCNStrings: ["CFBundleName": "日历"])

        let entry = AppIndexScanner.makeEntry(for: appURL)
        assertEntryContract(entry, expectedName: "Calendar")
        // 前置：中文与拼音别名确实已并入（本断言使本测试对「未实现」必红，反向回归才有牙齿）
        XCTAssertTrue(entry.aliases.contains("日历"), "中文别名「日历」必须已并入，实际 \(entry.aliases)")
        XCTAssertTrue(entry.aliases.contains("rili"), "拼音全拼别名 rili 必须已并入，实际 \(entry.aliases)")
        XCTAssertTrue(entry.aliases.contains("rl"), "拼音首字母别名 rl 必须已并入，实际 \(entry.aliases)")

        // 弱匹配 decoy：calendar 是 MyCalendar 的子序列（低分），与 fixture 的前缀高分形成排序差
        let decoy = AppEntry(url: URL(fileURLWithPath: "/Applications/MyCalendar.app"), name: "MyCalendar")
        let index = makeIndex(entries: [decoy, entry])
        let results = index.search("calendar", limit: 10)

        XCTAssertFalse(results.isEmpty, "calendar 查询必须有候选")
        XCTAssertEqual(results.first?.url.path, appURL.path,
                       "英文 calendar 查询下 Calendar 条目必须仍排第一，实际第一为 \(String(describing: results.first?.name))")
        XCTAssertTrue(results.contains { $0.name == "MyCalendar" },
                      "弱匹配 decoy 必须在榜（守护排序结论非空场自证）")
        assertAliasScorePositive(entry, query: "calendar")
    }

    // MARK: - 场景 6.P1：无本地化资源的应用降级建索引不崩溃

    /// If 应用路径无本地化资源（MDItem 与 lproj 均不可得），Then 索引层完成条目构建且
    /// aliases 至少含原名（降级不崩溃、不产生空别名垃圾项）。
    /// makeEntry 契约不 throw（签名非 throws，调用本身即证）。
    func test_scenario6P1_noLocaleApp_entryBuiltWithOriginalNameFallback() throws {
        let appURL = try makeFixtureApp(named: "BareFixture")

        let entry = AppIndexScanner.makeEntry(for: appURL)
        assertEntryContract(entry, expectedName: "BareFixture")

        XCTAssertGreaterThanOrEqual(entry.aliases.count, 1,
                                    "降级场景 aliases 至少含原名，实际 \(entry.aliases)")
        XCTAssertTrue(entry.aliases.contains { $0.lowercased() == "barefixture" },
                      "aliases 必须含原名（大小写不敏感），实际 \(entry.aliases)")
    }

    /// 契约反例（seam 直驱）：Given 临时空 `.app` 目录（无 Info.plist/无 lproj/未被索引）
    /// When localizedExtraAliases(for:) Then 返回 [] 且不 throw。
    func test_scenario6P1_localizedExtraAliases_emptyAppDir_returnsEmpty() throws {
        let appURL = try makeFixtureApp(named: "BareFixture")

        let aliases = AppIndexScanner.localizedExtraAliases(for: appURL)

        XCTAssertTrue(aliases.isEmpty,
                      "无任何本地化来源时必须返回空数组（静默降级，不产空别名垃圾），实际 \(aliases)")
    }
}
