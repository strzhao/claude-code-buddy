import AppKit

/// 菜单栏动态像素猫动画控制器。
/// 根据活跃会话数切换动画：0→静止，1-2→走路（8 Hz），3+→跑步（12 Hz）。
class MenuBarAnimator {

    // MARK: - Properties

    private weak var button: NSStatusBarButton?

    /// 走路动画帧（menubar-walk-{1..6}）— 少量活跃时使用
    private var walkFrames: [NSImage] = []
    /// 跑步动画帧（menubar-run-{1..5}）— 大量活跃时使用
    private var runFrames: [NSImage] = []
    /// 静止图标（menubar-idle-1 或降级 SF Symbol）
    private var idleImage: NSImage?

    private var currentFrame: Int = 0
    private var activeCatCount: Int = 0
    /// 当前使用的帧序列（walk 或 run），避免每次 tick 判断
    private var activeFrames: [NSImage] = []

    private var timer: DispatchSourceTimer?
    /// Track suspend state to safely resume before cancel in deinit.
    private var timerSuspended: Bool = true

    /// 跑步动画的活跃猫阈值
    private let runThreshold = 3

    /// 帧率封顶（C-MENUBAR-FPS）：每次改 `NSStatusBarButton.image`，AppKit 都会把整个状态项
    /// 重新光栅化成位图、提交 CA 事务并经 FBSScene 发给菜单栏进程，实测每帧占主线程 8–16 ms。
    /// 旧实现 interval = max(0.04, 0.15/N)，3–4 个活跃会话就到 20–25 Hz、吃掉约 1/3 主线程；
    /// 「越忙越快」只保留走路→跑步两档
    private let walkInterval: TimeInterval = 1.0 / 8.0
    private let runInterval: TimeInterval = 1.0 / 12.0
    /// 当前动画帧间隔（nil = 静止）
    private(set) var activeInterval: TimeInterval?

    // MARK: - Init / Deinit

    init(button: NSStatusBarButton) {
        self.button = button
        // 帧已预烘焙成屏幕原生分辨率，按图像自身点尺寸 1:1 绘制，不再让 cell 缩放
        button.imageScaling = .scaleNone
        loadSprites()
        setupTimer()
        applyIdleImage()
    }

    /// Note: Must be released on the main thread (guaranteed when owned by AppDelegate).
    deinit {
        // GCD requires a suspended source be resumed before cancel + dealloc.
        if timerSuspended {
            timer?.resume()
        }
        timer?.cancel()
    }

    // MARK: - Public Interface

    /// 更新活跃会话数，可在任意线程调用。
    func updateActiveCatCount(_ count: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let wasActive = self.activeCatCount > 0
            let oldCount = self.activeCatCount
            self.activeCatCount = count
            let isActive = count > 0

            if isActive && !wasActive {
                // 从静止切换到动画
                self.switchFrames(for: count)
                self.updateInterval(immediate: true)
                self.timer?.resume()
                self.timerSuspended = false
            } else if !isActive && wasActive {
                // 停止动画，显示静止图标
                self.timer?.suspend()
                self.timerSuspended = true
                self.activeInterval = nil
                self.applyIdleImage()
            } else if isActive {
                // 活跃数变化：检查是否需要切换 walk↔run
                let wasRunning = oldCount >= self.runThreshold
                let shouldRun = count >= self.runThreshold
                if wasRunning != shouldRun {
                    self.switchFrames(for: count)
                }
                self.updateInterval(immediate: false)
            }
        }
    }

    // MARK: - Private Helpers

    private func loadSprites() {
        let skin = SkinPackManager.shared.activeSkin
        let menuBarConfig = skin.manifest.menuBar

        // 菜单栏高度 22pt，图标用满高度，宽度按比例
        let iconHeight: CGFloat = 22
        let iconWidth: CGFloat = 32  // 50:34 ≈ 32:22

        let iconSize = NSSize(width: iconWidth, height: iconHeight)

        // 加载走路帧
        walkFrames = loadFrameSequence(prefix: menuBarConfig.walkPrefix,
                                       count: menuBarConfig.walkFrameCount,
                                       size: iconSize, skin: skin)

        // 加载跑步帧
        runFrames = loadFrameSequence(prefix: menuBarConfig.runPrefix,
                                      count: menuBarConfig.runFrameCount,
                                      size: iconSize, skin: skin)

        // 加载静止图标
        if let url = skin.url(forResource: menuBarConfig.idleFrame,
                              withExtension: "png",
                              subdirectory: menuBarConfig.directory),
           let img = NSImage(contentsOf: url) {
            img.size = iconSize
            idleImage = Self.bake(img, pointSize: iconSize)
        } else {
            idleImage = NSImage(systemSymbolName: "cat.fill",
                                accessibilityDescription: "Claude Code Buddy")
        }
    }

    /// Reload all sprites from the current skin (called during skin hot-swap).
    func reloadSprites() {
        loadSprites()
        if activeCatCount > 0 {
            switchFrames(for: activeCatCount)
        } else {
            applyIdleImage()
        }
    }

    private func loadFrameSequence(prefix: String, count: Int, size: NSSize, skin: SkinPack) -> [NSImage] {
        let menuBarDir = skin.manifest.menuBar.directory
        var frames: [NSImage] = []
        for i in 1...count {
            if let url = skin.url(forResource: "\(prefix)-\(i)",
                                  withExtension: "png",
                                  subdirectory: menuBarDir),
               let img = NSImage(contentsOf: url) {
                img.size = size
                frames.append(Self.bake(img, pointSize: size))
            }
        }
        return frames
    }

    /// 把帧预渲染成屏幕原生分辨率（2x 下 64×44 px）的位图。源图是 50×34 的像素画，只设 size
    /// 的话 AppKit 每帧绘制都要做一次插值缩放；加载时烘一次，之后每帧都是 1:1 拷贝。
    /// 画法沿用默认插值，观感与之前一致
    private static func bake(_ source: NSImage, pointSize: NSSize) -> NSImage {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let pixelsWide = Int((pointSize.width * scale).rounded())
        let pixelsHigh = Int((pointSize.height * scale).rounded())
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: rep) else {
            return source
        }
        rep.size = pointSize
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        source.draw(in: NSRect(origin: .zero, size: pointSize), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        let baked = NSImage(size: pointSize)
        baked.addRepresentation(rep)
        return baked
    }

    private func switchFrames(for count: Int) {
        let newFrames = count >= runThreshold ? runFrames : walkFrames
        if activeFrames.count != newFrames.count || activeFrames.first !== newFrames.first {
            activeFrames = newFrames
            currentFrame = 0
        }
    }

    private func setupTimer() {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.setEventHandler { [weak self] in
            self?.tick()
        }
        timer = t
    }

    private func updateInterval(immediate: Bool = true) {
        guard activeCatCount > 0 else { return }
        let interval = activeCatCount >= runThreshold ? runInterval : walkInterval
        activeInterval = interval
        let deadline: DispatchTime = immediate ? .now() : .now() + interval
        timer?.schedule(deadline: deadline, repeating: .milliseconds(Int(interval * 1000)))
    }

    private func tick() {
        guard !activeFrames.isEmpty else { return }
        currentFrame = (currentFrame + 1) % activeFrames.count
        button?.image = activeFrames[currentFrame]
    }

    private func applyIdleImage() {
        button?.image = idleImage
    }
}
