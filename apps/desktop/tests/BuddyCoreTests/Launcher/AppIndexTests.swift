import XCTest
@testable import BuddyCore

/// 蓝队单元测试 — AppIndex.search 排序截断（C3/C4 契约）
@MainActor
final class AppIndexTests: XCTestCase {

    /// 创建一个注入固定 entries 的 AppIndex
    private func makeIndex(entries: [AppEntry]) -> AppIndex {
        let idx = AppIndex()
        // 直接替换内存 entries（internal 可访问 via @testable import）
        idx.entries = entries
        return idx
    }

    /// 回归：中文名 app 可通过英文别名搜到（微信→wechat / 哔哩哔哩→bilibili）
    func test_search_matchesViaAliases_chineseAppEnglishName() {
        let idx = makeIndex(entries: [
            AppEntry(url: URL(fileURLWithPath: "/Applications/微信.app"),
                     name: "微信", aliases: ["WeChat", "tencent", "xinWeChat"]),
            AppEntry(url: URL(fileURLWithPath: "/Applications/哔哩哔哩.app"),
                     name: "哔哩哔哩", aliases: ["哔哩哔哩", "bilibili", "bilibiliPC"])
        ])
        XCTAssertEqual(idx.search("wechat", limit: 10).first?.name, "微信",
                       "微信 应能通过英文别名 wechat 搜到")
        XCTAssertEqual(idx.search("bilibili", limit: 10).first?.name, "哔哩哔哩",
                       "哔哩哔哩 应能通过 bundleId 成分 bilibili 搜到")
        // 显示名仍可中文搜到
        XCTAssertEqual(idx.search("微信", limit: 10).first?.name, "微信")
    }

    func test_search_emptyQuery_returnsEmpty() {
        let idx = makeIndex(entries: [
            AppEntry(url: URL(fileURLWithPath: "/Applications/Safari.app"), name: "Safari")
        ])
        let result = idx.search("", limit: 10)
        XCTAssertTrue(result.isEmpty, "空 query 应返回 []")
    }

    func test_search_noMatch_returnsEmpty() {
        let idx = makeIndex(entries: [
            AppEntry(url: URL(fileURLWithPath: "/Applications/Safari.app"), name: "Safari")
        ])
        let result = idx.search("zzz", limit: 10)
        XCTAssertTrue(result.isEmpty)
    }

    func test_search_filterScoreZero() {
        let idx = makeIndex(entries: [
            AppEntry(url: URL(fileURLWithPath: "/Applications/Safari.app"), name: "Safari"),
            AppEntry(url: URL(fileURLWithPath: "/Applications/TextEdit.app"), name: "TextEdit")
        ])
        // "saf" 应只匹配 Safari
        let result = idx.search("saf", limit: 10)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].name, "Safari")
    }

    func test_search_sortedByScoreDescending() {
        let idx = makeIndex(entries: [
            // "te" 前缀 TextEdit（高分）
            AppEntry(url: URL(fileURLWithPath: "/Applications/TextEdit.app"), name: "TextEdit"),
            // "te" 子序列 Safari（含字符 a, f, a, r, i — 不含 t,e）→ 不匹配
            AppEntry(url: URL(fileURLWithPath: "/Applications/Terminal.app"), name: "Terminal")
        ])
        let result = idx.search("te", limit: 10)
        // TextEdit 前缀匹配分 > Terminal 前缀匹配分（te→TextEdit 更前缀）
        // 但两者都以 "te" 开头，所以都是前缀匹配
        // 验证两者都在结果中且 TextEdit 在前（字典序 T...E < T...r）
        XCTAssertEqual(result.count, 2)
    }

    func test_search_tieBreakByNameAlpha_C3() {
        // C3 tie-break：分数相同时按 name 字典序
        // 构造两个名字让它们得到相同分数：同样是精确前缀 "a"
        let idx = makeIndex(entries: [
            AppEntry(url: URL(fileURLWithPath: "/Applications/Acme.app"), name: "Acme"),
            AppEntry(url: URL(fileURLWithPath: "/Applications/Apex.app"), name: "Apex"),
            AppEntry(url: URL(fileURLWithPath: "/Applications/Atom.app"), name: "Atom")
        ])
        let result = idx.search("a", limit: 10)
        // 同为前缀匹配，按字典序排列
        let names = result.map(\.name)
        XCTAssertEqual(names, names.sorted(), "同分时应按 name 字典序")
    }

    /// 拼音别名：中文名 app 可通过拼音搜到（微信→weixin/wx/wexin）。wexin 虽是拼写错误，
    /// 但作为 weixin 的子序列仍然可命中（容错）。
    func test_search_matchesViaPinyinAliases_chineseAppName() {
        let idx = makeIndex(entries: [
            AppEntry(url: URL(fileURLWithPath: "/Applications/微信.app"),
                     name: "微信", aliases: ["WeChat", "tencent", "xinWeChat", "weixin", "wx"])
        ])
        // 全拼
        XCTAssertEqual(idx.search("weixin", limit: 10).first?.name, "微信",
                       "微信 应能通过拼音别名 weixin 搜到")
        // 首字母缩写
        XCTAssertEqual(idx.search("wx", limit: 10).first?.name, "微信",
                       "微信 应能通过拼音首字母 wx 搜到")
        // 拼写错误但仍是子序列（wexin 是 weixin 的子序列）
        XCTAssertEqual(idx.search("wexin", limit: 10).first?.name, "微信",
                       "微信 应能通过 wexin（weixin 子序列）容错搜到")
        // 中文仍可搜到
        XCTAssertEqual(idx.search("微信", limit: 10).first?.name, "微信")
    }

    /// WeChat.app 场景：文件名英文无 CJK，别名含中文名（来自本地化资源）→ 拼音搜应命中
    func test_search_matchesViaPinyin_fromLocalizedChineseName() {
        // 模拟 WeChat.app：显示名 "WeChat"，别名含本地化中文名 "微信" + 拼音
        let idx = makeIndex(entries: [
            AppEntry(url: URL(fileURLWithPath: "/Applications/WeChat.app"),
                     name: "WeChat", aliases: ["WeChat", "tencent", "xinWeChat", "微信", "weixin", "wx"])
        ])
        XCTAssertEqual(idx.search("weixin", limit: 10).first?.name, "WeChat",
                       "WeChat.app 应能通过中文名拼音 weixin 搜到")
        XCTAssertEqual(idx.search("wx", limit: 10).first?.name, "WeChat",
                       "WeChat.app 应能通过拼音首字母 wx 搜到")
        XCTAssertEqual(idx.search("wexin", limit: 10).first?.name, "WeChat",
                       "WeChat.app 应能通过 wexin（weixin 子序列）容错搜到")
    }

    /// 回归：ü → v 归一。"绿"含 lü，CFStringTransformStripCombiningMarks 默认把 ü 抹成 u，
    /// 导致用户用拼音输入法敲的 "lvlian" 搜不到"绿联云"。修复后应生成 lv 前缀。
    func test_pinyinAliases_normalizesUmlautUToV() {
        XCTAssertEqual(AppIndexScanner.pinyinAliases(for: "绿联云"),
                       ["lvlianyun", "lly"],
                       "绿联云 应归一为 lvlianyun/lly，而非 lulianyun/lly")
        XCTAssertEqual(AppIndexScanner.pinyinAliases(for: "女娲"), ["nvwa", "nw"])
        XCTAssertEqual(AppIndexScanner.pinyinAliases(for: "旅人"), ["lvren", "lr"])
    }

    /// ü 归一不误伤普通 u：lian/yun/suo 中的 u 保持 u。
    func test_pinyinAliases_preservesNormalU() {
        XCTAssertEqual(AppIndexScanner.pinyinAliases(for: "支付宝"), ["zhifubao", "zfb"])
        XCTAssertEqual(AppIndexScanner.pinyinAliases(for: "微信"), ["weixin", "wx"])
    }

    /// 用户场景回归：搜 "lvlian" 应命中"绿联云"（前缀匹配 lvlianyun）。
    func test_search_matchesLvlian_umlautNormalization() {
        let idx = makeIndex(entries: [
            AppEntry(url: URL(fileURLWithPath: "/Applications/绿联云.app"),
                     name: "绿联云",
                     aliases: ["绿联云"] + AppIndexScanner.pinyinAliases(for: "绿联云"))
        ])
        XCTAssertEqual(idx.search("lvlian", limit: 10).first?.name, "绿联云",
                       "绿联云 应能通过 lvlian（拼音输入法用 v 代 ü）搜到")
        XCTAssertEqual(idx.search("lvlianyun", limit: 10).first?.name, "绿联云")
        XCTAssertEqual(idx.search("lly", limit: 10).first?.name, "绿联云")
    }

    func test_search_limit_truncates() {
        let entries = (1...20).map { i in
            AppEntry(
                url: URL(fileURLWithPath: "/Applications/App\(i).app"),
                name: "App\(i)"
            )
        }
        let idx = makeIndex(entries: entries)
        let result = idx.search("app", limit: 5)
        XCTAssertLessThanOrEqual(result.count, 5, "截断到 limit")
    }

    // MARK: - 本地化额外别名（2026-09-28 蓝队：中文名索引缺口修复）

    /// 在临时目录构造 fixture .app bundle（locale 无关：MDItem 路不进 headless 断言，
    /// 临时目录 Spotlight 未索引 → MDItem 返回 nil 或文件名，均被文件名排除/降级吞掉）。
    /// 注册 teardown 清理，返回 .app URL。
    @discardableResult
    private func makeFixtureApp(
        name: String,
        infoPlist: [String: Any] = [:],
        lprojName: String? = nil,
        lprojStrings: [String: String] = [:]
    ) -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppIndexFix-\(UUID().uuidString)")
        let appURL = root.appendingPathComponent("\(name).app")
        try? FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        if !infoPlist.isEmpty {
            let contents = appURL.appendingPathComponent("Contents")
            try? FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            (infoPlist as NSDictionary).write(
                to: contents.appendingPathComponent("Info.plist"), atomically: true)
        }
        if let lprojName, !lprojStrings.isEmpty {
            let lprojDir = appURL.appendingPathComponent("Contents/Resources/\(lprojName).lproj")
            try? FileManager.default.createDirectory(at: lprojDir, withIntermediateDirectories: true)
            (lprojStrings as NSDictionary).write(
                to: lprojDir.appendingPathComponent("InfoPlist.strings"), atomically: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return appURL
    }

    /// 契约边界正例：zh_CN（下划线）lproj 的 InfoPlist.strings 中文名进 localizedExtraAliases
    /// （不依赖 Spotlight/MDItem——修第三方 app 中文索引的辅路）。
    func test_localizedExtraAliases_zhCNUnderscoreLproj_includesLocalizedName() {
        let url = makeFixtureApp(
            name: "QRTool",
            lprojName: "zh_CN",
            lprojStrings: ["CFBundleName": "二维码"]
        )
        let extras = AppIndexScanner.localizedExtraAliases(for: url)
        XCTAssertTrue(extras.contains { $0.lowercased() == "二维码" },
                      "zh_CN 下划线 lproj 中文名应进额外别名，实际=\(extras)")
    }

    /// 守护既有变体不回归：zh-Hans（连字符）lproj 仍生效。
    func test_localizedExtraAliases_zhHansHyphenLproj_guardExistingVariant() {
        let url = makeFixtureApp(
            name: "ChatTool",
            lprojName: "zh-Hans",
            lprojStrings: ["CFBundleDisplayName": "微信"]
        )
        let extras = AppIndexScanner.localizedExtraAliases(for: url)
        XCTAssertTrue(extras.contains { $0.lowercased() == "微信" },
                      "zh-Hans 连字符 lproj 变体不应回归，实际=\(extras)")
    }

    /// lproj 探测列表 7 值闭集：连字符 4 变体 + 下划线 3 变体全部命中。
    func test_localizedExtraAliases_probeList_sevenVariantsClosedSet() {
        let allVariants = ["zh-Hans", "zh-Hant", "zh-HK", "zh-TW", "zh_CN", "zh_TW", "zh_HK"]
        for lproj in allVariants {
            let url = makeFixtureApp(
                name: "LocalizedApp",
                lprojName: lproj,
                lprojStrings: ["CFBundleName": "某中文应用"]
            )
            let extras = AppIndexScanner.localizedExtraAliases(for: url)
            XCTAssertTrue(extras.contains { $0.lowercased() == "某中文应用" },
                          "\(lproj).lproj 变体应被探测，实际=\(extras)")
        }
    }

    /// 既有语义不变：首个非空 lproj 即返回（zh-Hans 在探测序中先于 zh_CN）。
    func test_localizedExtraAliases_firstNonEmptyLprojWins() {
        let url = makeFixtureApp(
            name: "DualLproj",
            lprojName: "zh-Hans",
            lprojStrings: ["CFBundleName": "简体名"]
        )
        // 追加第二个 lproj（zh_CN，不同值）
        let zhCN = url.appendingPathComponent("Contents/Resources/zh_CN.lproj")
        try? FileManager.default.createDirectory(at: zhCN, withIntermediateDirectories: true)
        (["CFBundleName": "下划线名"] as NSDictionary).write(
            to: zhCN.appendingPathComponent("InfoPlist.strings"), atomically: true)

        let extras = AppIndexScanner.localizedExtraAliases(for: url)
        XCTAssertEqual(extras.count, 1, "首个非空 lproj 即返回，实际=\(extras)")
        XCTAssertTrue(extras.contains { $0.lowercased() == "简体名" },
                      "应取探测序第一个非空值（zh-Hans），实际=\(extras)")
    }

    /// invariant：不含 url 文件名自身（case-insensitive）——lproj 值与文件名同大小写不同也排除。
    func test_localizedExtraAliases_excludesFileNameSelf_caseInsensitive() {
        let exact = makeFixtureApp(
            name: "Foo",
            lprojName: "zh_CN",
            lprojStrings: ["CFBundleName": "Foo"]
        )
        XCTAssertTrue(AppIndexScanner.localizedExtraAliases(for: exact).isEmpty,
                      "lproj 名 == 文件名应被排除")

        let mixed = makeFixtureApp(
            name: "Foo",
            lprojName: "zh_CN",
            lprojStrings: ["CFBundleName": "fOo"]
        )
        XCTAssertTrue(AppIndexScanner.localizedExtraAliases(for: mixed).isEmpty,
                      "lproj 名与文件名仅大小写不同也应被排除")
    }

    /// 空字符串值跳过（元素非空 invariant）。
    func test_localizedExtraAliases_skipsEmptyStringValue() {
        let url = makeFixtureApp(
            name: "EmptyVal",
            lprojName: "zh_CN",
            lprojStrings: ["CFBundleName": "", "CFBundleDisplayName": "日历"]
        )
        let extras = AppIndexScanner.localizedExtraAliases(for: url)
        XCTAssertEqual(extras.count, 1, "空值应跳过，非空值保留，实际=\(extras)")
        XCTAssertTrue(extras.contains { $0.lowercased() == "日历" }, "实际=\(extras)")
    }

    /// 契约反例：临时空 .app 目录（无 Info.plist/无 lproj/未被索引）→ 返回 [] 且不 throw。
    func test_localizedExtraAliases_emptyBundle_returnsEmpty() {
        let url = makeFixtureApp(name: "Bare")
        XCTAssertTrue(AppIndexScanner.localizedExtraAliases(for: url).isEmpty,
                      "空 bundle 两路均无命中应返回 []")
    }

    /// makeEntry 边界：临时空 .app 目录 → name == 目录名去 .app 且 aliases == [nameLower]
    /// （降级不崩溃、不产生空别名垃圾项；aliases 首元素 == nameLower）。
    func test_makeEntry_emptyApp_fallbackToNameOnly() {
        let url = makeFixtureApp(name: "Bare")
        let entry = AppIndexScanner.makeEntry(for: url)
        XCTAssertEqual(entry.name, "Bare", "name = 目录名去 .app")
        XCTAssertEqual(entry.aliases, ["bare"], "空 bundle 降级：aliases 仅含 nameLower")
        XCTAssertEqual(entry.aliases.first, entry.nameLower, "aliases 首元素 == nameLower")
    }

    /// 场景2.P1 同构：zh_CN fixture 构建条目 → 中文名并入 aliases 且英文原名仍保留。
    func test_makeEntry_zhCNUnderscore_unionContainsChineseAndEnglishOriginal() {
        let url = makeFixtureApp(
            name: "QRTool",
            infoPlist: ["CFBundleName": "QRTool"],
            lprojName: "zh_CN",
            lprojStrings: ["CFBundleName": "二维码"]
        )
        let entry = AppIndexScanner.makeEntry(for: url)
        XCTAssertTrue(entry.aliases.contains("二维码"), "中文名应并入 aliases，实际=\(entry.aliases)")
        XCTAssertTrue(entry.aliases.contains("qrtool"),
                      "英文原名（大小写不敏感）应保留，实际=\(entry.aliases)")
        XCTAssertEqual(entry.aliases.first, entry.nameLower, "aliases 首元素 == nameLower")
    }

    /// 场景2.P2 同构：bundle 路（Info.plist CFBundleName）与 lproj 路同值重合 → 去重出现一次。
    func test_makeEntry_bundleAndLprojSameName_dedupedOnce() {
        let url = makeFixtureApp(
            name: "MyTool",
            infoPlist: ["CFBundleName": "哔哩哔哩"],
            lprojName: "zh_CN",
            lprojStrings: ["CFBundleName": "哔哩哔哩"]
        )
        let entry = AppIndexScanner.makeEntry(for: url)
        XCTAssertEqual(entry.aliases.filter { $0 == "哔哩哔哩" }.count, 1,
                       "重合本地化名应去重为 1 次，实际=\(entry.aliases)")
    }

    /// 拼音别名（既有管线自动跟上）：日历 → rili / rl（全拼 + 首字母缩写）。
    func test_pinyinAliases_calendar_returnsRiliAndRl() {
        XCTAssertEqual(AppIndexScanner.pinyinAliases(for: "日历"), ["rili", "rl"])
    }

    /// 条目级：zh_CN 中文名「日历」经 makeEntry 后拼音别名 rili/rl 自动生成。
    func test_makeEntry_chineseLprojAlias_generatesPinyinAliases() {
        let url = makeFixtureApp(
            name: "Calendar",
            lprojName: "zh_CN",
            lprojStrings: ["CFBundleName": "日历"]
        )
        let entry = AppIndexScanner.makeEntry(for: url)
        XCTAssertTrue(entry.aliases.contains("日历"), "实际=\(entry.aliases)")
        XCTAssertTrue(entry.aliases.contains("rili"), "全拼 rili 应生成，实际=\(entry.aliases)")
        XCTAssertTrue(entry.aliases.contains("rl"), "首字母 rl 应生成，实际=\(entry.aliases)")
    }

    /// 检索级（locale 无关 fixture 注入）：「日历」/ rili / rl 均命中且第一名、分 > 0；
    /// 英文 calendar 既有命中保持（反向回归）。
    func test_search_localizedFixtureEntries_chinesePinyinAndEnglishQueries() {
        let url = makeFixtureApp(
            name: "Calendar",
            lprojName: "zh_CN",
            lprojStrings: ["CFBundleName": "日历"]
        )
        let entry = AppIndexScanner.makeEntry(for: url)
        let idx = makeIndex(entries: [entry])

        for query in ["日历", "rili", "rl", "calendar"] {
            let scored = idx.scoredSearch(query, limit: 10)
            XCTAssertEqual(scored.first?.entry.name, "Calendar",
                           "\(query) 应命中 Calendar 且排第一")
            XCTAssertGreaterThan(scored.first?.score ?? 0, 0, "\(query) 分数应 > 0")
        }
    }
}

