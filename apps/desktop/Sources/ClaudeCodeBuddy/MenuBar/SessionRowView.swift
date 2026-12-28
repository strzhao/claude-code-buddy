import AppKit

class SessionRowView: NSView, NSGestureRecognizerDelegate {

    var onClick: (() -> Void)?
    var onToggleHideCat: (() -> Void)?

    /// C-POPOVER-GROUP：后台任务行标记（测试断言用）
    let isHeadlessRow: Bool
    /// 当前会话猫咪是否处于手动隐藏状态（测试断言用）
    let isCatHidden: Bool

    private let hoverBackground = NSView()
    private var hideCatButton: NSButton?

    init(session: SessionInfo) {
        let isHeadless = session.isHeadless
        self.isHeadlessRow = isHeadless
        self.isCatHidden = session.isCatHidden

        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 76))

        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 76).isActive = true
        wantsLayer = true

        // Hover background (rounded, inset)
        hoverBackground.wantsLayer = true
        hoverBackground.layer?.cornerRadius = 6
        hoverBackground.translatesAutoresizingMaskIntoConstraints = false
        hoverBackground.isHidden = true
        addSubview(hoverBackground)

        // 行首图标：交互行 = 颜色圆点（glow）；后台行 = 灰色 ⚙（C-POPOVER-GROUP）
        let iconWidth: CGFloat = isHeadless ? 14 : 10
        let iconHeight: CGFloat = isHeadless ? 14 : 10
        let leadingIcon: NSView
        if isHeadless {
            let gear = NSTextField(labelWithString: "⚙")
            gear.font = .systemFont(ofSize: 12)
            gear.textColor = .systemGray
            gear.translatesAutoresizingMaskIntoConstraints = false
            addSubview(gear)
            leadingIcon = gear
        } else {
            let dot = NSView(frame: .zero)
            dot.wantsLayer = true  // Must be set before accessing layer properties
            dot.layer?.backgroundColor = session.color.nsColor.cgColor
            dot.layer?.cornerRadius = 5
            dot.layer?.shadowColor = session.color.nsColor.cgColor
            dot.layer?.shadowRadius = 3
            dot.layer?.shadowOpacity = 0.4
            dot.layer?.shadowOffset = .zero
            dot.translatesAutoresizingMaskIntoConstraints = false
            addSubview(dot)
            leadingIcon = dot
        }

        // Label
        let label = NSTextField(labelWithString: session.label)
        label.font = .boldSystemFont(ofSize: 13)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        if session.isCatHidden {
            leadingIcon.alphaValue = 0.45
            label.alphaValue = 0.6
        }
        addSubview(label)

        // State badge with semantic color
        let state = NSTextField(labelWithString: session.state.rawValue)
        state.font = .systemFont(ofSize: 10)
        switch session.state {
        case .idle:              state.textColor = .tertiaryLabelColor
        case .thinking:          state.textColor = .systemBlue
        case .toolUse:           state.textColor = .systemGreen
        case .permissionRequest: state.textColor = .systemOrange
        case .eating:            state.textColor = .systemPurple
        case .taskComplete:      state.textColor = .systemTeal
        }
        state.setContentCompressionResistancePriority(.required, for: .horizontal)
        state.setContentHuggingPriority(.required, for: .horizontal)
        state.translatesAutoresizingMaskIntoConstraints = false
        addSubview(state)

        // Per-session hide/show cat button (interactive rows only)
        if !isHeadless {
            let symbolName = session.isCatHidden ? "eye.slash" : "eye"
            let accessibilityDesc = session.isCatHidden ? "显示小猫咪" : "隐藏小猫咪"
            let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityDesc)
            let button = NSButton(image: img ?? NSImage(), target: self, action: #selector(handleToggleHideCat))
            button.isBordered = false
            button.bezelStyle = .inline
            button.contentTintColor = session.isCatHidden ? .secondaryLabelColor : .tertiaryLabelColor
            button.toolTip = session.isCatHidden ? "显示小猫咪并恢复提醒" : "隐藏小猫咪并静音"
            button.setAccessibilityIdentifier("toggle-hide-cat-\(session.sessionId)")
            button.translatesAutoresizingMaskIntoConstraints = false
            addSubview(button)
            self.hideCatButton = button
        }

        // CWD with smart abbreviation
        let displayCwd: String
        if let cwdPath = session.cwd {
            let home = NSHomeDirectory()
            let components = cwdPath.split(separator: "/", omittingEmptySubsequences: true)
            if components.count > 3, let last = components.last {
                displayCwd = (cwdPath.hasPrefix(home) ? "~" : "") + "/\u{2026}/" + last
            } else {
                displayCwd = cwdPath.replacingOccurrences(of: home, with: "~")
            }
        } else {
            displayCwd = "—"
        }
        let cwd = NSTextField(labelWithString: displayCwd)
        cwd.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        cwd.textColor = .tertiaryLabelColor
        cwd.lineBreakMode = .byTruncatingTail
        cwd.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cwd)

        // Stats line (third line)
        let statsText = Self.buildStatsText(session: session)
        let stats = NSTextField(labelWithString: statsText)
        stats.font = .systemFont(ofSize: 9)
        stats.textColor = .quaternaryLabelColor
        stats.lineBreakMode = .byTruncatingTail
        stats.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stats)

        NSLayoutConstraint.activate([
            // Hover background
            hoverBackground.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            hoverBackground.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            hoverBackground.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            hoverBackground.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),

            // Leading icon (color dot / headless gear)
            leadingIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            leadingIcon.centerYAnchor.constraint(equalTo: centerYAnchor),
            leadingIcon.widthAnchor.constraint(equalToConstant: iconWidth),
            leadingIcon.heightAnchor.constraint(equalToConstant: iconHeight),

            // Label (first line, left)
            label.leadingAnchor.constraint(equalTo: leadingIcon.trailingAnchor, constant: 10),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            label.trailingAnchor.constraint(lessThanOrEqualTo: state.leadingAnchor, constant: -8),

            // State badge (first line, right, baseline-aligned)
            state.firstBaselineAnchor.constraint(equalTo: label.firstBaselineAnchor),

            // CWD (second line)
            cwd.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            cwd.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            cwd.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 3),

            // Stats (third line)
            stats.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            stats.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stats.topAnchor.constraint(equalTo: cwd.bottomAnchor, constant: 2),
        ])

        if let hideBtn = hideCatButton {
            NSLayoutConstraint.activate([
                hideBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
                hideBtn.centerYAnchor.constraint(equalTo: label.centerYAnchor),
                hideBtn.widthAnchor.constraint(equalToConstant: 20),
                hideBtn.heightAnchor.constraint(equalToConstant: 18),
                state.trailingAnchor.constraint(equalTo: hideBtn.leadingAnchor, constant: -6),
            ])
        } else {
            state.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16).isActive = true
        }

        // Click gesture（C-HEADLESS-NO-TERMINAL：后台行无终端可跳，不挂点击手势）
        if !isHeadless {
            let click = NSClickGestureRecognizer(target: self, action: #selector(handleClick))
            click.delegate = self
            addGestureRecognizer(click)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 测试 hook：直接走点击处理链路（NSClickGestureRecognizer 无法编程触发）
    func testHook_handleClick() {
        handleClick()
    }

    /// 测试 hook：直接触发眼睛按钮切换隐藏小猫咪
    func testHook_toggleHideCat() {
        handleToggleHideCat()
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: NSGestureRecognizer) -> Bool {
        if let hideBtn = hideCatButton {
            let loc = gestureRecognizer.location(in: self)
            if hideBtn.frame.insetBy(dx: -4, dy: -4).contains(loc) {
                return false
            }
        }
        return true
    }

    private static func buildStatsText(session: SessionInfo) -> String {
        var parts: [String] = []

        // Model (simplify name)
        if let model = session.model {
            let short = model
                .replacingOccurrences(of: "claude-", with: "")
                .replacingOccurrences(of: "-4-6", with: "-4")
                .replacingOccurrences(of: "-4-5", with: "-4.5")
            parts.append(short)
        }

        // Duration
        if let started = session.startedAt {
            let elapsed = Date().timeIntervalSince(started)
            if elapsed < 3600 {
                parts.append("\(Int(elapsed / 60))m")
            } else if elapsed < 86400 {
                parts.append("\(Int(elapsed / 3600))h")
            } else {
                let days = Int(elapsed / 86400)
                let hours = Int(elapsed.truncatingRemainder(dividingBy: 86400) / 3600)
                parts.append("\(days)d \(hours)h")
            }
        }

        // Tokens (in millions)
        if session.totalTokens > 0 {
            let millions = Double(session.totalTokens) / 1_000_000.0
            if millions >= 1.0 {
                parts.append(String(format: "%.1fM", millions))
            } else {
                parts.append(String(format: "%.1fM", millions))
            }
        }

        // Tool calls
        if session.toolCallCount > 0 {
            parts.append("\(session.toolCallCount) tools")
        }

        return parts.joined(separator: " · ")
    }

    @objc private func handleClick() {
        onClick?()
    }

    @objc private func handleToggleHideCat() {
        onToggleHideCat?()
    }

    // Hover highlight
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        hoverBackground.layer?.backgroundColor = NSColor(white: 0.5, alpha: 0.08).cgColor
        hoverBackground.isHidden = false
    }

    override func mouseExited(with event: NSEvent) {
        hoverBackground.isHidden = true
    }
}
