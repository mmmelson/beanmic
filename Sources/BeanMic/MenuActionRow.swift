// SPDX-License-Identifier: Apache-2.0

import AppKit

/// 菜单里的一行，点了以后菜单不收起（系统自带的菜单项一点就收，没有开关可以改）。
///
/// 样子照着系统的菜单项来：同样的字体和缩进，鼠标移上去同样的高亮。
/// 正在忙的时候字变淡、右边转一个小圈，这时候点了没反应。
@MainActor
final class MenuActionRow: NSView {
    var onClick: (() -> Void)?

    var isBusy = false {
        didSet {
            guard oldValue != isBusy else { return }
            if isBusy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
            spinner.isHidden = !isBusy
            restyle()
        }
    }

    /// 和系统菜单项对齐用的尺寸。是在 macOS 26 上把系统菜单里各个视图的位置读出来量的：
    /// 一行高 24，文字从 22 开始（前面是打勾的那一列），高亮左右各缩进 5、圆角 6.5
    static let height: CGFloat = 24
    private static let textLeading: CGFloat = 22
    private static let highlightInset: CGFloat = 5
    private static let highlightRadius: CGFloat = 6.5

    private let label = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let highlight = NSVisualEffectView()
    private var hovering = false
    private var lastHighlighted = false

    init(title: String, width: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height))
        autoresizingMask = [.width]

        highlight.material = .selection
        highlight.state = .active
        highlight.isEmphasized = true
        highlight.blendingMode = .behindWindow
        highlight.wantsLayer = true
        highlight.layer?.cornerRadius = Self.highlightRadius
        highlight.layer?.masksToBounds = true
        highlight.isHidden = true
        addSubview(highlight)

        label.stringValue = title
        label.font = .menuFont(ofSize: 0)
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        addSubview(spinner)

        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(title)
        restyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) 没有实现") }

    override func layout() {
        super.layout()
        highlight.frame = bounds.insetBy(dx: Self.highlightInset, dy: 0)
        let textHeight = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: Self.textLeading, y: ((bounds.height - textHeight) / 2).rounded(),
                             width: bounds.width - Self.textLeading - 40, height: textHeight)
        spinner.frame = NSRect(x: bounds.width - 16 - 12, y: (bounds.height - 16) / 2, width: 16, height: 16)
    }

    /// 现在该不该高亮：鼠标在上面，或者用键盘选到了这一行
    private var isHighlighted: Bool {
        !isBusy && (hovering || enclosingMenuItem?.isHighlighted == true)
    }

    private func restyle() {
        let highlighted = isHighlighted
        lastHighlighted = highlighted
        highlight.isHidden = !highlighted
        label.textColor = isBusy ? .disabledControlTextColor : highlighted ? .selectedMenuItemTextColor : .labelColor
    }

    /// 用键盘上下选的时候，系统只会让这一行重画，不会另外通知：在这里跟上高亮
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if isHighlighted != lastHighlighted { restyle() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 菜单收起再打开：鼠标早就不在这一行上了
        hovering = false
        restyle()
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        restyle()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        restyle()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 按下去不往上传：传给菜单的话，它会当成「点了一个菜单项」把自己收起来
    override func mouseDown(with event: NSEvent) {}

    /// 松手才算数（按住菜单栏图标一路拖到这一行再松手，也只会收到这一下）。不调用收起菜单的方法，菜单就留着
    override func mouseUp(with event: NSEvent) {
        guard !isBusy, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?()
    }
}
