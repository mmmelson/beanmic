// SPDX-License-Identifier: Apache-2.0

import AppKit
@preconcurrency import SceneKit

/// 菜单最上面的那一块：立体的充电盒和录音豆，下面是现在的状态。
///
/// 样子跟着状态变：没连上时是一色的淡灰，找的时候慢慢转、周围一圈圈往外找；连上的那一刻转一整圈落定、
/// 变成真实的颜色、指示灯亮起；Mac 用它收音时指示灯一呼一吸；你按侧键录音时灯是红的。
/// 菜单收起后一律停下，不在后台白白渲染。
@MainActor
final class BeanHeaderView: NSView {
    struct Content: Equatable {
        var title: String
        var detail: String?
        /// 电量（0–100）和是否在充电；不知道就不显示
        var battery: Int?
        var charging = false
        var look: BeanScene.Look
        /// 录音豆右下角的小标记（SF Symbol 名）和它是不是「要你处理」的那种
        var badge: String?
        var urgent = false
    }

    static let width: CGFloat = 300
    private static let stageHeight: CGFloat = 146
    /// 舞台上方留的一点空，挂带不至于顶着菜单的边
    private static let top: CGFloat = 4
    /// 模型里的一个单位，在舞台上是多少点
    private static let unit = stageHeight / BeanScene.viewHeight
    /// 充电盒的中心在舞台里的位置（从上往下量；挂带伸出盒子上沿，所以盒子略偏下）和它边长的一半
    private static let caseCenter = CGPoint(x: width / 2, y: stageHeight / 2 + (BeanScene.lift - BeanScene.cameraDrop) * unit)
    private static let caseHalf = BeanScene.caseHalf * unit

    private let bean = BeanScene()
    private let sceneView = SCNView()
    private let halo = CAGradientLayer()
    private let floorShadow = CAGradientLayer()
    private let ripples = CAReplicatorLayer()
    private let ripple = CAShapeLayer()
    private let badge = NSImageView()
    private let badgePlate = NSView()
    private let titleField = NSTextField(labelWithString: "")
    private let detailField = NSTextField(wrappingLabelWithString: "")
    /// 里面的东西都放在这块定宽的板上；菜单比它宽时居中
    private let board = FlippedView(frame: NSRect(x: 0, y: 0, width: BeanHeaderView.width, height: 170))
    private var content: Content?
    private var isOpen = false

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 170))
        wantsLayer = true
        autoresizingMask = [.width]

        let backdrop = FlippedView(frame: NSRect(x: 0, y: Self.top, width: Self.width, height: Self.stageHeight))
        backdrop.wantsLayer = true
        addSubview(board)
        board.addSubview(backdrop)
        for layer in [halo, floorShadow] {
            layer.type = .radial
            layer.startPoint = CGPoint(x: 0.5, y: 0.5)
            layer.endPoint = CGPoint(x: 1, y: 1)
            backdrop.layer?.addSublayer(layer)
        }
        let c = Self.caseCenter, half = Self.caseHalf
        halo.frame = CGRect(x: c.x - 118, y: c.y - 118, width: 236, height: 236)
        floorShadow.frame = CGRect(x: c.x - 44, y: c.y + half + 5, width: 88, height: 11)

        // 往外扩散的圈（和盒子一个形状）：找录音豆的时候、收音的时候各用一种节奏
        ripples.frame = backdrop.bounds
        ripples.instanceCount = 3
        ripple.frame = ripples.bounds
        ripple.fillColor = nil
        ripple.lineWidth = 1.25
        ripple.opacity = 0
        let outline = CGMutablePath()
        outline.addLines(between: BeanScene.caseOutline(half: half).map { CGPoint(x: c.x + $0.x, y: c.y + $0.y) })
        outline.closeSubpath()
        ripple.path = outline
        ripple.bounds = CGRect(x: 0, y: 0, width: Self.width, height: Self.stageHeight)
        ripple.anchorPoint = CGPoint(x: c.x / Self.width, y: c.y / Self.stageHeight)
        ripple.position = c
        ripples.addSublayer(ripple)
        backdrop.layer?.addSublayer(ripples)

        sceneView.frame = NSRect(x: 0, y: Self.top, width: Self.width, height: Self.stageHeight)
        sceneView.scene = bean.scene
        sceneView.pointOfView = bean.cameraNode
        sceneView.backgroundColor = .clear
        sceneView.antialiasingMode = .multisampling4X
        sceneView.preferredFramesPerSecond = 60
        sceneView.allowsCameraControl = false
        sceneView.isPlaying = false
        bean.scene.isPaused = true
        board.addSubview(sceneView)

        badgePlate.wantsLayer = true
        badgePlate.frame = NSRect(x: c.x + half - 19, y: Self.top + c.y + half - 19, width: 26, height: 26)
        badgePlate.layer?.cornerRadius = 13
        badgePlate.isHidden = true
        board.addSubview(badgePlate)
        badge.frame = badgePlate.bounds
        badge.imageScaling = .scaleProportionallyDown
        badge.imageAlignment = .alignCenter
        badgePlate.addSubview(badge)

        titleField.font = .systemFont(ofSize: 13, weight: .semibold)
        titleField.textColor = .labelColor
        titleField.alignment = .center
        titleField.lineBreakMode = .byTruncatingTail
        board.addSubview(titleField)

        detailField.font = .systemFont(ofSize: 11.5)
        detailField.textColor = .secondaryLabelColor
        detailField.alignment = .center
        detailField.maximumNumberOfLines = 3
        detailField.isSelectable = false
        board.addSubview(detailField)

        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        restyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) 没有实现") }

    // MARK: 内容

    /// 换成新的状态。返回这块现在需要多高（变了的话菜单要重排）
    @discardableResult
    func show(_ new: Content) -> CGFloat {
        let old = content
        content = new
        titleField.stringValue = new.title
        detailField.attributedStringValue = detailText(new)
        if old?.look != new.look {
            let animated = isOpen && old != nil
            bean.apply(new.look, animated: animated)
            let alpha = BeanScene.opacity(for: new.look)
            if animated {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.45
                    sceneView.animator().alphaValue = alpha
                }
            } else {
                sceneView.alphaValue = alpha
            }
            updateRipples()
            // 背后那团光只给真实颜色的时候用：深色的盒子靠它从深色菜单里托出来；淡灰的时候本身就够亮
            halo.opacity = new.look.isLive ? 1 : 0.35
            floorShadow.opacity = new.look == .off ? 0.5 : 1
        }
        if old?.badge != new.badge || old?.urgent != new.urgent { updateBadge() }
        layoutText()
        return fittingHeight
    }

    var fittingHeight: CGFloat {
        let detail = detailHeight
        return Self.top + Self.stageHeight + 20 + (detail > 0 ? detail + 3 : 0) + 9
    }

    private var detailHeight: CGFloat {
        guard detailField.attributedStringValue.length > 0 else { return 0 }
        return ceil(detailField.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: Self.width - 44, height: 200)).height ?? 0)
    }

    private func layoutText() {
        board.frame = NSRect(x: ((bounds.width - Self.width) / 2).rounded(), y: 0, width: Self.width, height: bounds.height)
        titleField.frame = NSRect(x: 16, y: Self.top + Self.stageHeight + 1, width: Self.width - 32, height: 18)
        detailField.frame = NSRect(x: 22, y: Self.top + Self.stageHeight + 22, width: Self.width - 44, height: detailHeight)
        detailField.isHidden = detailHeight == 0
    }

    override func layout() {
        super.layout()
        layoutText()
    }

    private func detailText(_ c: Content) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph,
        ]
        let text = NSMutableAttributedString()
        if let level = c.battery {
            let step = level >= 88 ? 100 : level >= 63 ? 75 : level >= 38 ? 50 : level >= 13 ? 25 : 0
            let name = c.charging ? "battery.100percent.bolt" : "battery.\(step)percent"
            let tint: NSColor = !c.charging && level <= 10 ? .systemRed : .secondaryLabelColor
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular).applying(.init(paletteColors: [tint]))
            if let symbol = NSImage(systemSymbolName: name, accessibilityDescription: "电量")?.withSymbolConfiguration(config) {
                let attachment = NSTextAttachment()
                attachment.image = symbol
                attachment.bounds = NSRect(x: 0, y: -2.5, width: symbol.size.width, height: symbol.size.height)
                text.append(NSAttributedString(attachment: attachment))
                text.append(NSAttributedString(string: " ", attributes: attributes))
            }
            text.append(NSAttributedString(string: "\(level)%", attributes: attributes))
            if let detail = c.detail, !detail.isEmpty { text.append(NSAttributedString(string: "  ·  ", attributes: attributes)) }
        }
        if let detail = c.detail, !detail.isEmpty { text.append(NSAttributedString(string: detail, attributes: attributes)) }
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        return text
    }

    // MARK: 样子

    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        restyle()
        if let content { detailField.attributedStringValue = detailText(content) }
    }

    private func restyle() {
        let dark = isDark
        bean.setDark(dark)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 深色菜单：机身背后打一团光，把它从背景里托出来。机身是实物那种深灰，和深色菜单很接近，
        // 靠这团光衬出轮廓。浅色菜单：脚下一小片影子
        let glow = NSColor(srgbRed: 0.90, green: 0.94, blue: 1, alpha: 1)
        halo.colors = [glow.withAlphaComponent(dark ? 0.30 : 0).cgColor, glow.withAlphaComponent(dark ? 0.15 : 0).cgColor,
                       glow.withAlphaComponent(0).cgColor]
        halo.locations = [0, 0.52, 1]
        floorShadow.colors = [NSColor.black.withAlphaComponent(dark ? 0.34 : 0.22).cgColor, NSColor.black.withAlphaComponent(0).cgColor]
        badgePlate.layer?.backgroundColor = (dark ? NSColor(white: 0.20, alpha: 1) : NSColor(white: 1, alpha: 1)).cgColor
        badgePlate.layer?.borderWidth = 0.5
        badgePlate.layer?.borderColor = NSColor.separatorColor.cgColor
        CATransaction.commit()
        updateRipples()
        updateBadge()
    }

    private func updateBadge() {
        guard let name = content?.badge else {
            badgePlate.isHidden = true
            return
        }
        let urgent = content?.urgent ?? false
        let config = NSImage.SymbolConfiguration(pointSize: urgent ? 15 : 13, weight: .semibold)
            .applying(.init(paletteColors: urgent ? [.white, .systemOrange] : [.secondaryLabelColor]))
        badge.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        badgePlate.isHidden = false
    }

    /// 往外扩散的圈：只在菜单开着、而且状态用得上时才转
    private func updateRipples() {
        ripple.removeAnimation(forKey: "ripple")
        guard isOpen, let look = content?.look else { return }
        let period: Double, reach: CGFloat, strength: Float, color: NSColor
        switch look {
        case .searching:
            (period, reach, strength, color) = (2.7, 1.34, 0.55, isDark ? .white : .black)
        case .connecting:
            (period, reach, strength, color) = (1.5, 1.27, 0.6, .systemOrange)
        case .capturing:
            (period, reach, strength, color) = (2.1, 1.25, 0.7, .systemOrange)
        case .off, .missing, .ready, .recording, .away, .far:
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ripple.strokeColor = color.cgColor
        ripples.instanceDelay = period / 3
        CATransaction.commit()
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 1.02
        grow.toValue = reach
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, strength * 0.5, 0]
        fade.keyTimes = [0, 0.22, 1]
        let group = CAAnimationGroup()
        group.animations = [grow, fade]
        group.duration = period
        group.repeatCount = .infinity
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ripple.add(group, forKey: "ripple")
    }

    // MARK: 菜单开合

    func menuOpened() {
        guard !isOpen else { return }
        isOpen = true
        bean.scene.isPaused = false
        sceneView.isPlaying = true
        bean.enter()
        updateRipples()
    }

    func menuClosed() {
        guard isOpen else { return }
        isOpen = false
        ripple.removeAnimation(forKey: "ripple")
        bean.tilt(nil)
        sceneView.isPlaying = false
        bean.scene.isPaused = true
    }

    // MARK: 鼠标

    override func mouseMoved(with event: NSEvent) {
        let p = board.convert(event.locationInWindow, from: nil)
        let x = max(-1, min(1, (p.x - Self.width / 2) / (Self.width / 2)))
        let y = max(-1, min(1, (p.y - Self.top - Self.stageHeight / 2) / Self.stageHeight))
        bean.tilt(CGPoint(x: x, y: -y))
    }

    override func mouseExited(with event: NSEvent) { bean.tilt(nil) }

    // MARK: 开发：出图

    /// 把这一块连同三维部分画成一张图（放在不显示的窗口里完成），用来核对样子
    func debugImage(dark: Bool) -> NSImage {
        let size = NSSize(width: Self.width, height: fittingHeight)
        frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView?.addSubview(self)
        layoutSubtreeIfNeeded()
        displayIfNeeded()
        let image = NSImage(size: size)
        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return image }
        rep.size = size
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return image }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        window.appearance?.performAsCurrentDrawingAppearance {
            (dark ? NSColor(white: 0.15, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
            NSRect(origin: .zero, size: size).fill()
            let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
            renderer.scene = bean.scene
            renderer.pointOfView = bean.cameraNode
            let shot = renderer.snapshot(atTime: 0, with: CGSize(width: sceneView.frame.width * scale, height: sceneView.frame.height * scale),
                                         antialiasingMode: .multisampling4X)
            // 三维部分是 Metal 画的，普通的视图快照里没有它：先画其余的（光晕、影子、文字），再把它叠上去
            // 模型上面还压着右下角的小标记：先画模型下面的那些，再叠模型，最后叠小标记
            let badgeShown = !badgePlate.isHidden
            sceneView.isHidden = true
            badgePlate.isHidden = true
            if let rest = bitmapImageRepForCachingDisplay(in: bounds) {
                cacheDisplay(in: bounds, to: rest)
                rest.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .sourceOver, fraction: 1,
                          respectFlipped: true, hints: nil)
            }
            sceneView.isHidden = false
            shot.draw(in: NSRect(x: 0, y: size.height - Self.stageHeight - Self.top, width: Self.width, height: Self.stageHeight),
                      from: .zero, operation: .sourceOver, fraction: sceneView.alphaValue)
            badgePlate.isHidden = !badgeShown
            if badgeShown, let plate = badgePlate.bitmapImageRepForCachingDisplay(in: badgePlate.bounds) {
                badgePlate.cacheDisplay(in: badgePlate.bounds, to: plate)
                let frame = badgePlate.frame
                plate.draw(in: NSRect(x: board.frame.minX + frame.minX, y: size.height - frame.maxY, width: frame.width, height: frame.height),
                           from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        image.addRepresentation(rep)
        removeFromSuperview()
        return image
    }

    private final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }

    /// 开发用：几种状态、深浅两种菜单各画一遍，拼成一张图
    static func renderSheet(to url: URL) {
        let samples: [Content] = [
            Content(title: "已就绪", detail: nil, battery: 100, look: .ready),
            Content(title: "正在收音", detail: "飞书 · 00:42", look: .capturing),
            Content(title: "正在录音（侧键）", detail: "你的录音，Mac 不碰 · 03:18", look: .recording),
            Content(title: "正在搜索…", detail: nil, look: .searching),
            Content(title: "没找到录音豆", detail: "可能不在旁边、没电，或正被手机连着", look: .missing),
            Content(title: "已让给手机", detail: "等飞书同步 2 条录音", look: .away, badge: "iphone"),
            Content(title: "录音豆仍在录音", detail: "21:04 开始的收音没有正常结束，请选择怎么处理", battery: 20, look: .recording,
                    badge: "exclamationmark.circle.fill", urgent: true),
            Content(title: "未启用", detail: nil, look: .off),
            Content(title: "正在连接…", detail: nil, look: .connecting),
            Content(title: "离得太远", detail: "靠近电脑才能当麦克风", look: .far),
        ]
        let columns = 5, cellHeight: CGFloat = 216
        let sheet = NSImage(size: NSSize(width: width * CGFloat(columns), height: cellHeight * 4))
        var cells: [(NSImage, Int, Int)] = []
        for (band, dark) in [true, false].enumerated() {
            for (index, sample) in samples.enumerated() {
                let view = BeanHeaderView()
                view.isOpen = true
                view.show(sample)
                cells.append((view.debugImage(dark: dark), band * 2 + index / columns, index % columns))
            }
        }
        sheet.lockFocus()
        NSColor(white: 0.5, alpha: 1).setFill()
        NSRect(origin: .zero, size: sheet.size).fill()
        for (image, row, column) in cells {
            image.draw(in: NSRect(x: CGFloat(column) * width, y: sheet.size.height - CGFloat(row + 1) * cellHeight + (cellHeight - image.size.height),
                                  width: image.size.width, height: image.size.height))
        }
        sheet.unlockFocus()
        if let tiff = sheet.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
        renderCloseUps(to: url.deletingPathExtension().appendingPathExtension("closeup.png"))
    }

    /// 开发用：只画模型，放大了看细节。第一排是真实的颜色，第二排是淡灰（各有深色菜单、浅色菜单，和两个转过去的角度）；
    /// 第三排是「连上的那一刻」里的四个瞬间：转着圈，颜色从淡灰变成真实的颜色
    private static func renderCloseUps(to url: URL) {
        let cell = CGSize(width: 760, height: 760)
        let shots: [(BeanScene.Look, Bool, CGFloat)] = [
            (.ready, true, 0), (.ready, false, 0), (.ready, true, 1.1), (.ready, false, 3.6),
            (.missing, true, 0), (.missing, false, 0), (.connecting, true, 0.5), (.missing, false, -1.0),
        ]
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(cell.width) * 4, pixelsHigh: Int(cell.height) * 3,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        for (index, shot) in shots.enumerated() {
            let bean = BeanScene()
            bean.setDark(shot.1)
            bean.apply(shot.0, animated: false)
            bean.debugTurn(shot.2)
            let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
            renderer.scene = bean.scene
            renderer.pointOfView = bean.cameraNode
            let image = renderer.snapshot(atTime: 0, with: cell, antialiasingMode: .multisampling4X)
            let frame = NSRect(x: CGFloat(index % 4) * cell.width, y: CGFloat(2 - index / 4) * cell.height, width: cell.width, height: cell.height)
            (shot.1 ? NSColor(white: 0.15, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
            frame.fill()
            image.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1)
        }
        let bean = BeanScene()
        bean.setDark(true)
        bean.apply(.connecting, animated: false)
        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = bean.scene
        renderer.pointOfView = bean.cameraNode
        _ = renderer.snapshot(atTime: 0, with: cell, antialiasingMode: .none)
        bean.apply(.ready, animated: true)
        for (index, time) in [0.2, 0.45, 0.75, 1.5].enumerated() {
            let image = renderer.snapshot(atTime: time, with: cell, antialiasingMode: .multisampling4X)
            let frame = NSRect(x: CGFloat(index) * cell.width, y: 0, width: cell.width, height: cell.height)
            NSColor(white: 0.15, alpha: 1).setFill()
            frame.fill()
            image.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1)
        }
        NSGraphicsContext.restoreGraphicsState()
        if let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: url) }
    }
}
