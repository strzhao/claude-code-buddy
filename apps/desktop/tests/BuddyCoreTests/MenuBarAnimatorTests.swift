import XCTest
import AppKit
@testable import BuddyCore

// MARK: - MenuBarAnimatorTests

/// C-MENUBAR-FPS：菜单栏动画帧率封顶——1–2 个活跃会话走路 8 Hz，3+ 跑步 12 Hz，0 静止；
/// 不再随会话数线性升到 25 Hz（每帧 AppKit 都要重新光栅化状态项，实测 8–16 ms 主线程）
final class MenuBarAnimatorTests: XCTestCase {

    private var button: NSStatusBarButton!
    private var animator: MenuBarAnimator!

    override func setUp() {
        super.setUp()
        button = NSStatusBarButton(frame: NSRect(x: 0, y: 0, width: 32, height: 22))
        animator = MenuBarAnimator(button: button)
    }

    override func tearDown() {
        animator.updateActiveCatCount(0)
        animator = nil
        button = nil
        super.tearDown()
    }

    /// updateActiveCatCount 内部派主队列，泵 RunLoop 等它落地
    private func settle(_ condition: @escaping () -> Bool) -> Bool {
        RedTeamAcceptance.waitUntil(timeout: 2, condition)
    }

    func testIdleHasNoInterval() {
        XCTAssertNil(animator.activeInterval)
    }

    func testOneActiveCatWalksAt8Hz() {
        animator.updateActiveCatCount(1)
        XCTAssertTrue(settle { self.animator.activeInterval != nil })
        XCTAssertEqual(animator.activeInterval ?? 0, 1.0 / 8.0, accuracy: 0.001)
    }

    func testTwoActiveCatsStillWalk() {
        animator.updateActiveCatCount(2)
        XCTAssertTrue(settle { self.animator.activeInterval != nil })
        XCTAssertEqual(animator.activeInterval ?? 0, 1.0 / 8.0, accuracy: 0.001)
    }

    func testThreeActiveCatsRunAt12Hz() {
        animator.updateActiveCatCount(3)
        XCTAssertTrue(settle { self.animator.activeInterval != nil })
        XCTAssertEqual(animator.activeInterval ?? 0, 1.0 / 12.0, accuracy: 0.001)
    }

    func testManyActiveCatsStayCappedAt12Hz() {
        animator.updateActiveCatCount(8)
        XCTAssertTrue(settle { self.animator.activeInterval != nil })
        XCTAssertEqual(animator.activeInterval ?? 0, 1.0 / 12.0, accuracy: 0.001, "帧率不随会话数继续上升")
    }

    func testBackToIdleClearsInterval() {
        animator.updateActiveCatCount(1)
        XCTAssertTrue(settle { self.animator.activeInterval != nil })
        animator.updateActiveCatCount(0)
        XCTAssertTrue(settle { self.animator.activeInterval == nil })
    }

    /// 帧在加载时预烘焙成屏幕原生分辨率：位图像素宽 = 点尺寸 × backingScale，
    /// 绘制时不再做插值缩放
    func testIdleFrameIsBakedAtBackingResolution() {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let rep = button.image?.representations.first as? NSBitmapImageRep
        XCTAssertNotNil(rep, "静止图标应是位图（预烘焙产物）")
        XCTAssertEqual(rep?.pixelsWide ?? 0, Int((32 * scale).rounded()))
        XCTAssertEqual(rep?.pixelsHigh ?? 0, Int((22 * scale).rounded()))
        XCTAssertEqual(button.image?.size, NSSize(width: 32, height: 22))
        XCTAssertEqual(button.imageScaling, .scaleNone)

        // 烘出来的不是空图：抽样统计不透明像素占比
        guard let rep else { return }
        var opaque = 0
        let total = rep.pixelsWide * rep.pixelsHigh
        for x in stride(from: 0, to: rep.pixelsWide, by: 2) {
            for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
                if (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 { opaque += 1 }
            }
        }
        XCTAssertGreaterThan(Double(opaque) / Double(total / 4), 0.05, "烘焙帧应有可见内容（静止猫约占 8%）")
    }
}
