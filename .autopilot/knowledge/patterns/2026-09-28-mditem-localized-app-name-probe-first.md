<!-- tags: macos, appindex, mditem, spotlight, displayname, ssv, localization, chinese-alias, pinyin, probe-first, verify-before-assume, cli-json-contract, acceptance-binding, snapshot-drift, stash-attribution, launcher -->

# macOS app 本地化名索引：MDItem 是系统 app 中文名唯一实测有效公开通路 + 探测先于方案采信

## 现象

launcher 搜「日历」搜不到系统 Calendar.app（搜 calendar 可见）。系统 app 的 `zh_CN.lproj` 目录**存在但为空**（sealed system volume 不含 InfoPlist.strings）。

## 实测矩阵（2026-09-28，zh-Hans-CN 系统）

| 通路 | Calendar.app 结果 |
|---|---|
| `FileManager.displayName(atPath:)` | Calendar（英文，证伪） |
| `URL.resourceValues(.localizedNameKey)` | Calendar（证伪） |
| `Bundle.localizedString(forKey:table:)` | Calendar（`preferredLocalizations` 判 en——空 lproj 目录被视为不可用） |
| `MDItemCopyAttribute(kMDItemDisplayName)` | **日历 ✅**（Notes→备忘录 / Calculator→计算器 / Mail→邮件全对；未本地化安全回退原名 Blender；文件名≠本地化名也覆盖：绿联云.app→绿联私有云） |

## Lesson

1. **SSV 时代 bundle 内本地化资源不可信**：lproj 目录存在 ≠ 有内容。任何「读 bundle 文件」方案对系统 app 拿不到本地化名；Spotlight 元数据（MDItem，公开 API）是唯一实测有效通路，未索引时返回 nil → 静默降级到既有别名兜底（不 throw 不产空别名）。
2. **探索报告的修复方向必须运行时 probe 后才进设计**：本次探索 agent 推荐的主方案（displayName + 补 zh_CN 目录变体）看似合理、实测三方案全灭——AI 代码探索报告要区分「事实发现」与「方案建议」，方案级结论按 0 假设原则先跑 5 分钟探针（verify-before-assume 的方案面延伸）。
3. **验收谓词的 observe 字段必须与真实序列化输出逐字段核对**：真机谓词断言「候选含 Calendar.app」，但 debug CLI JSON 实际只有五字段（pluginId/title/subtitle/score/source）无路径——整条谓词必假红。修法 = additive 补 `id`（`LauncherAction.id = url.path`）+ 谓词改绑；冻结场景前对 observe 通道做字段级核对（plan-reviewer R1 抓出，向后兼容面同步补 key 集合断言）。
4. **全量回归失败先 stash 归因再判定**：Tier 4 两失败（快照漂移 + 日志环境）stash 后干净 HEAD 完全复现 → 既有问题不计入本改动。附项目事实：本机已知既有失败两例（LauncherWindowSnapshot/test_LauncherInputView_withOutput、LogCoverage/testPredicate1）；重负载机器上 `make test-launcher`（无看门狗，只有 `make test` 有）曾被后台进程饿死 7h（xctest 99% blocked）——QA 用 test-only 定向 + test-launcher 带超时与 artifact。
