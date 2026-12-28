import AppKit
import XCTest
@testable import BuddyCore

// MARK: - SnipPanelFormLayoutTests
//
// 展开表单的布局回归（2026-12-25，用离屏渲染核对界面时发现）：
//   - 展开行的高度按表单实际需要来算，「content」标题和占位符说明不会被挤到看不见
//   - 整张表单（连同底部的「保存」）落在列表的可视区域内
//   - 展开某条片段进行编辑时，滚动到可视区域的是这条片段所在的行，而不是它的下一行
//
// 隔离：NSWindow 只创建、不显示（不调用 orderFront / makeKeyAndOrderFront），屏幕上不会出现窗口；
// 片段文件放在临时目录。
@MainActor
final class SnipPanelFormLayoutTests: XCTestCase {

    private var tmpDir: URL!
    private var service: SnippetsService!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SnipPanelFormLayout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        service = SnippetsService(snippetsFile: tmpDir.appendingPathComponent("snippets.json"))
    }

    override func tearDown() async throws {
        service = nil
        try? FileManager.default.removeItem(at: tmpDir)
        try await super.tearDown()
    }

    private func spinRunLoop(_ seconds: TimeInterval) {
        let until = Date(timeIntervalSinceNow: seconds)
        while Date() < until {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
    }

    /// 在离屏窗口里承载面板，等布局稳定后执行 arrange（展开新建 / 展开编辑），再交给 body 检查。
    private func withPanel(
        _ arrange: @MainActor (SnipPanelVC) -> Void,
        _ body: @MainActor (SnipPanelVC, NSScrollView) throws -> Void
    ) throws {
        let vc = SnipPanelVC(service: service)
        _ = vc.view
        let panelSize = NSSize(width: 760, height: 540)
        var failure: Error?
        withOffscreenWindow(size: panelSize) { window in
            window.contentView = vc.view
            vc.view.frame = NSRect(origin: .zero, size: panelSize)
            vc.view.layoutSubtreeIfNeeded()
            spinRunLoop(0.2)
            arrange(vc)
            vc.view.layoutSubtreeIfNeeded()
            spinRunLoop(0.4)
            vc.view.layoutSubtreeIfNeeded()
            do {
                let scroll = try XCTUnwrap(firstView(ofType: NSScrollView.self, in: vc.view),
                                           "面板里应有列表的滚动视图")
                try body(vc, scroll)
            } catch {
                failure = error
            }
        }
        if let failure {
            throw failure
        }
    }

    private func firstView<T: NSView>(ofType type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for sub in view.subviews {
            if let match = firstView(ofType: type, in: sub) { return match }
        }
        return nil
    }

    /// 找到文字以 prefix 开头的可见控件（文本或按钮），返回它在面板坐标系里的位置。
    private func textField(startingWith prefix: String, in view: NSView, panel: NSView) throws -> NSRect {
        var found: NSRect?
        func walk(_ current: NSView) {
            if let control = current as? NSControl, !control.isHidden {
                // 按钮的文字取 title（NSButton 的 stringValue 不一定等于标题），文本控件取 stringValue
                let text = (control as? NSButton)?.title ?? control.stringValue
                if text.hasPrefix(prefix) {
                    found = panel.convert(control.bounds, from: control)
                }
            }
            for sub in current.subviews { walk(sub) }
        }
        walk(view)
        return try XCTUnwrap(found, "面板里应有以「\(prefix)」开头的文字")
    }

    // MARK: - 表单内容不被挤压

    func test_createFormKeepsContentLabelAndPlaceholderHintReadable() throws {
        try withPanel({ vc in vc.testHook_startCreate() }) { vc, _ in
            let contentLabel = try textField(startingWith: "content", in: vc.view, panel: vc.view)
            XCTAssertGreaterThanOrEqual(contentLabel.height, 14,
                "「content」标题被挤压，高度只有 \(contentLabel.height)pt")
            let hint = try textField(startingWith: "{date}", in: vc.view, panel: vc.view)
            XCTAssertGreaterThanOrEqual(hint.height, 12,
                "占位符说明被挤压，高度只有 \(hint.height)pt")
        }
    }

    func test_createFormFitsInsideVisibleListArea_saveButtonReachable() throws {
        try withPanel({ vc in vc.testHook_startCreate() }) { vc, scroll in
            let visible = scroll.contentView.convert(scroll.contentView.bounds, to: vc.view)
            let save = try textField(startingWith: "保存", in: vc.view, panel: vc.view)
            XCTAssertTrue(visible.contains(save),
                          "「保存」按钮应完整落在列表可视区域内：按钮 \(save)，可视区域 \(visible)")
        }
    }

    func test_expandedRowHeightIsMeasuredNotHardCoded() {
        // 高度按表单实际需要计算；面板高 540 时列表的可视高度是 484，展开行必须放得下
        let height = SnipPanelVC.expandedRowHeight(forListWidth: 736)
        XCTAssertGreaterThan(height, 400)
        XCTAssertLessThan(height, 484, "展开行放不进列表的可视区域时，底部的「保存」会被挤到看不见")
    }

    // MARK: - 编辑时滚动到自己的行

    func test_editingASnippetScrollsItsOwnRowIntoView() throws {
        for keyword in ["a", "b", "c", "d"] {
            try service.add(keyword: keyword, content: "内容 \(keyword)")
        }

        try withPanel({ vc in vc.testHook_selectRow(2) }) { _, scroll in
            let table = try XCTUnwrap(scroll.documentView as? NSTableView)
            let rowRect = table.rect(ofRow: 2)
            XCTAssertTrue(scroll.contentView.bounds.contains(rowRect),
                           "被编辑的那一行应完整滚动到可视区域内：行 \(rowRect)，可视区域 \(scroll.contentView.bounds)")
        }
    }
}
