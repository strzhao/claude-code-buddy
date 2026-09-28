import CoreServices
import Foundation

/// App 内存索引（C4 契约）。
/// 持有 [AppEntry] + lastScanAt，扫描三个目录（含一层子目录）。
/// 刷新策略：TTL（60s）到期时后台 Task.detached 扫盘，扫完 hop 回 MainActor 替换。
/// 冷启动扫描不阻塞 UI：首次 setup 触发，搜索在索引就绪前返回空。
@MainActor
final class AppIndex {

    /// 单例（供 AppLauncherPlugin 使用）
    static let shared = AppIndex()

    // 内存条目（扫完后整体替换）；internal 供测试注入使用（@testable import 可访问）
    var entries: [AppEntry] = []

    /// 上次扫描时间（Date.distantPast 表示从未扫描）
    private var lastScanAt: Date = .distantPast

    /// 正在后台扫描中的标志（防重复触发）
    private var isScanning = false

    /// 生产+测试均可用（内部可见性）
    init() {}

    /// 测试用：注入固定 entries（不扫盘）
    init(fixedEntries: [AppEntry]) {
        self.entries = fixedEntries
        self.lastScanAt = .distantFuture  // 永不触发 stale 刷新
    }

    // MARK: - 刷新

    /// TTL 检查 + 按需后台扫描（fire-and-forget，不阻塞本次 search）。
    /// C4 契约：刷新结果应用于下次 search，不阻塞本次。
    func refreshIfStale(ttl: TimeInterval = LauncherConstants.appIndexTTLSec) {
        let now = Date()
        guard !isScanning, now.timeIntervalSince(lastScanAt) > ttl else { return }
        isScanning = true

        Task.detached(priority: .background) {
            let scanned = AppIndexScanner.scan()
            await MainActor.run {
                self.entries = scanned
                self.lastScanAt = Date()
                self.isScanning = false
            }
        }
    }

    // MARK: - 搜索

    /// 纯内存搜索（C4 契约：按分数降序、同分按 name 字典序、过滤分>0、截断到 limit）。
    /// query 为空返回 []。
    /// 带分数检索（C-UNIFIED-SCORE）：返回 alias 最高分，供统一混排直接使用——
    /// 避免「alias 命中（如 wechat→微信）但显示名重打分为 0」导致 app 行 0 分进列表/排序失真。
    func scoredSearch(_ query: String, limit: Int) -> [(entry: AppEntry, score: Int)] {
        guard !query.isEmpty else { return [] }

        // 打分 + 过滤：对每个 entry 取所有别名（显示名 + bundle 英文名/标识符成分）的最高分
        var scored: [(entry: AppEntry, score: Int)] = []
        for entry in entries {
            var best = 0
            for alias in entry.aliases {
                let s = AppMatcher.score(query: query, name: alias)
                if s > best { best = s }
            }
            if best > 0 {
                scored.append((entry, best))
            }
        }

        // C3 tie-break：分数相同时按 name 字典序稳定排序（保证结果可重复）
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.entry.name < rhs.entry.name
        }

        return Array(scored.prefix(limit))
    }

    func search(_ query: String, limit: Int) -> [AppEntry] {
        scoredSearch(query, limit: limit).map(\.entry)
    }
}

// MARK: - 扫描逻辑（Sendable，可在 Task.detached 中运行）

enum AppIndexScanner {
    /// 扫描目录列表（含一层子目录识别 .app bundle）。
    static func scan() -> [AppEntry] {
        let dirs = LauncherConstants.appScanDirs
        var seen = Set<String>()
        var result: [AppEntry] = []

        let fm = FileManager.default
        for dirPath in dirs {
            let dirURL = URL(fileURLWithPath: dirPath)
            guard fm.fileExists(atPath: dirPath) else { continue }

            // 直接子条目
            let children = (try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: .skipsHiddenFiles
            )) ?? []

            for item in children {
                if item.pathExtension == "app" {
                    addEntry(item, to: &result, seen: &seen)
                } else {
                    // 一层子目录：扫其中的 .app
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: item.path, isDirectory: &isDir), isDir.boolValue {
                        let subs = (try? fm.contentsOfDirectory(
                            at: item,
                            includingPropertiesForKeys: nil,
                            options: .skipsHiddenFiles
                        )) ?? []
                        for sub in subs where sub.pathExtension == "app" {
                            addEntry(sub, to: &result, seen: &seen)
                        }
                    }
                }
            }
        }

        return result
    }

    private static func addEntry(_ url: URL, to result: inout [AppEntry], seen: inout Set<String>) {
        let path = url.path
        guard !seen.contains(path) else { return }
        seen.insert(path)
        result.append(makeEntry(for: url))
    }

    /// 从任意 .app 目录 URL 构建索引条目（internal seam，条目级测试经 @testable 直驱 fixture）。
    /// 不 throw；降级安全：任何来源失败 aliases 至少含 nameLower（AppEntry init 保证）。
    /// addEntry 内部复用（行为同义）。
    static func makeEntry(for url: URL) -> AppEntry {
        // 显示名 = 文件名去 .app（中文 app 即中文名，用户可辨识）
        let name = url.deletingPathExtension().lastPathComponent
        // 匹配别名 = Info.plist 英文名 + bundle id 成分 + 本地化额外别名（MDItem/lproj 两路）+ 拼音别名
        let rawAliases = bundleAliases(for: url) + localizedExtraAliases(for: url)
        var aliases = rawAliases
        // 对所有含 CJK 的原始名（文件名 + bundle 别名 + 本地化名）生成拼音别名
        var seenPinyin = Set<String>()
        for raw in [name] + rawAliases {
            for py in pinyinAliases(for: raw) where seenPinyin.insert(py).inserted {
                aliases.append(py)
            }
        }
        return AppEntry(url: url, name: name, aliases: aliases)
    }

    /// 从 .app/Contents/Info.plist 提取英文匹配别名。
    /// CFBundleDisplayName/CFBundleName/CFBundleExecutable（如 WeChat）+ CFBundleIdentifier
    /// 去掉常见前缀后的成分（如 com.bilibili.bilibiliPC → bilibili / bilibiliPC）。
    private static func bundleAliases(for url: URL) -> [String] {
        let infoURL = url.appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: infoURL) else { return [] }
        var aliases: [String] = []
        for key in ["CFBundleDisplayName", "CFBundleName", "CFBundleExecutable"] {
            if let v = info[key] as? String, !v.isEmpty { aliases.append(v) }
        }
        if let bid = info["CFBundleIdentifier"] as? String {
            // 跳过常见反域名前缀，保留品牌/产品成分作为别名
            let skip: Set<String> = ["com", "org", "net", "io", "co", "app", "www", "cn", "us", "tv", "me"]
            for comp in bid.split(separator: ".") {
                let c = String(comp)
                if !skip.contains(c.lowercased()) { aliases.append(c) }
            }
        }
        return aliases
    }

    /// zh lproj 探测列表（7 值闭集）：连字符变体（zh-Hans 等）+ 下划线变体（zh_CN 等）。
    /// 系统 app（Calendar 等）磁盘目录实测用下划线（zh_CN.lproj）；第三方 app 两种都有。
    private static let chineseLprojVariants = [
        "zh-Hans", "zh-Hant", "zh-HK", "zh-TW", "zh_CN", "zh_TW", "zh_HK",
    ]

    /// 从 zh-Hans.lproj/InfoPlist.strings 等本地化资源读取中文名（如 WeChat.app → "微信"）。
    /// 解决 app 文件名和 Info.plist 为英文但系统本地化资源含中文名的情况。
    /// 首个非空 lproj 即返回（既有语义不变）。
    private static func localizedChineseNames(for url: URL) -> [String] {
        for lproj in chineseLprojVariants {
            let stringsURL = url.appendingPathComponent("Contents/Resources/\(lproj).lproj/InfoPlist.strings")
            guard let dict = NSDictionary(contentsOf: stringsURL) else { continue }
            var result: [String] = []
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let v = dict[key] as? String, !v.isEmpty { result.append(v) }
            }
            if !result.isEmpty { return result }
        }
        return []
    }

    /// 本地化额外别名（internal seam）：MDItem 主路 + lproj 辅路两路合并、去重、去文件名。
    ///
    /// ① MDItem 主路（修系统 app）：Spotlight `kMDItemDisplayName` 返回系统本地化显示名
    ///    （Calendar→日历）。系统 app（sealed system volume）的 zh_CN.lproj 目录为空，
    ///    任何基于 bundle 文件读取的方案都拿不到本地化名，MDItem 是唯一有效来源。
    /// ② lproj 辅路（修第三方 app，不依赖 Spotlight 索引状态）：`localizedChineseNames(for:)`。
    ///
    /// invariant：元素非空、大小写不敏感去重、不含 url 文件名自身（case-insensitive）；
    /// 两路均无命中 → []；不 throw；Spotlight 未索引/读取失败 → 该来源静默跳过。
    static func localizedExtraAliases(for url: URL) -> [String] {
        let displayName = url.deletingPathExtension().lastPathComponent.lowercased()
        var result: [String] = []

        func append(_ raw: String?) {
            guard let value = raw, !value.isEmpty else { return }
            let lower = value.lowercased()
            if lower == displayName || lower == displayName + ".app" { return }
            if result.contains(where: { $0.lowercased() == lower }) { return }
            result.append(value)
        }

        append(mdItemDisplayName(for: url))
        localizedChineseNames(for: url).forEach { append($0) }
        return result
    }

    /// Spotlight 元数据的本地化显示名（如 Calendar.app → "日历"）。
    /// 未索引 / 属性缺失 → nil（静默降级，不打日志噪音）。
    private static func mdItemDisplayName(for url: URL) -> String? {
        guard let item = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) else { return nil }
        return MDItemCopyAttribute(item, kMDItemDisplayName) as? String
    }

    /// 为含 CJK 字符的 app 显示名生成拼音别名（如 "微信" → ["weixin", "wx"]）。
    /// 使用系统 CFStringTransform 转 Latin + 去声调，无 CJK 时返回空。
    /// internal 以便单元测试覆盖 ü→v 归一（见 AppIndexTests）。
    static func pinyinAliases(for name: String) -> [String] {
        let mutable = NSMutableString(string: name)
        // 转 Latin（拼音带声调，如 "lǜ lián yún"）
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        // ü → v 归一（必须在去声调之前）：中文拼音输入法用 v 代替 ü（键盘无 ü 键），
        // 而 CFStringTransformStripCombiningMarks 会把 ü 抹成 u（"绿"→lu 而非 lv），
        // 导致"绿联云"用 "lvlian" 搜不到。ü 系列只出现在 lü/nü，不误伤普通 u（lian/yun 等）。
        var latin = mutable as String
        for c in ["ü", "Ü", "ǖ", "ǘ", "ǚ", "ǜ"] {
            latin = latin.replacingOccurrences(of: c, with: "v")
        }
        // 去声调（→ "lv lian yun"）
        let stripped = NSMutableString(string: latin)
        CFStringTransform(stripped, nil, kCFStringTransformStripCombiningMarks, false)
        let pinyin = (stripped as String).lowercased()

        // 无 CJK 字符则跳过（转换后与原名相同）
        guard pinyin != name.lowercased() else { return [] }

        var result: [String] = []
        // 无空格全拼：weixin
        let noSpaces = pinyin.replacingOccurrences(of: " ", with: "")
        if !noSpaces.isEmpty { result.append(noSpaces) }
        // 首字母缩写：wx
        let initials = pinyin.split(separator: " ").compactMap(\.first).map(String.init).joined()
        if !initials.isEmpty, initials != noSpaces { result.append(initials) }
        return result
    }
}
