// SPDX-License-Identifier: Apache-2.0

import AppKit

/// 菜单栏上的图标：一颗别在衣襟上的录音豆。圆形的机身，挂带是一条宽宽的扁带，从机身正中笔直地朝左伸出去
/// （绕过衣襟别住）；机身正面两条收音孔和挂带垂直，挂带朝左时它们是竖着的。照着实物别在衬衫上的样子画。
/// 和系统图标一样是单色的模板图，深浅菜单栏自动反色。
///
/// 机身一直是实心的（实物就是一颗深色的豆子，画成空心圈就不像了），收音孔是挖出来的两道缝。
/// 连着待命时只有录音豆本身；Mac 正在用它收音时右边多出两道声波；带斜线是用不了；
/// 别的状态在右下角加一个小标记。声波的位置一直留着，所以各种状态一样宽，切换时菜单栏不会左右挪动。
enum BarIcon: Equatable {
    /// 连着，待命
    case ready
    /// Mac 正在用它收音（含开始、结束、用完后的待命）
    case live
    /// 用不了：没启用、没连上、离得太远……
    case off
    /// 还差一步：认领、安装驱动
    case setup
    /// 连着，但有一件事要提醒（比如别的同类应用开着）
    case notice
    /// 你按侧键在录
    case recording
    /// 你的录音暂停着
    case paused
    /// 让给手机了
    case phone
    /// 要你处理：收音没能正常结束
    case alert

    /// 图标的大小（pt）：和菜单栏上的系统图标差不多高；右边留着声波的位置
    static let size = NSSize(width: 25, height: 18)

    func image(description: String) -> NSImage {
        let kind = self
        let image = NSImage(size: Self.size, flipped: false) { _ in
            kind.draw()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }

    // MARK: 画

    /// 机身的圆心和半径：圆心差不多在画布正中，左边是挂带，右边留给声波
    private static let center = CGPoint(x: 12.3, y: 9.0)
    private static let radius: CGFloat = 6.2

    private var badge: Badge? {
        switch self {
        case .setup: return .plus
        case .notice: return .cross
        case .recording: return .dot
        case .paused: return .pause
        case .phone: return .phone
        case .alert: return .exclamation
        case .ready, .live, .off: return nil
        }
    }

    private enum Badge { case plus, cross, dot, pause, phone, exclamation }

    private func draw() {
        guard let g = NSGraphicsContext.current?.cgContext else { return }
        let c = Self.center, r = Self.radius
        g.setFillColor(.black)
        g.setStrokeColor(.black)

        // 挂带：宽是机身直径的四成，中线穿过圆心，从机身背后笔直伸出来，端头是方的、只磨一点圆角。
        // 和机身之间留一道缝，看得出它在机身后面
        let band: CGFloat = 5.6
        let strap = CGRect(x: 0.6, y: c.y - band / 2, width: c.x - 0.6, height: band)
        g.addPath(CGPath(roundedRect: strap, cornerWidth: 1.1, cornerHeight: 1.1, transform: nil))
        g.fillPath()
        Self.clear(g) { $0.fillEllipse(in: Self.circle(c, r + 0.95)) }

        // 机身：一直是实心的
        g.fillEllipse(in: Self.circle(c, r))

        // 两条收音孔，和挂带垂直（竖着），一左一右，从机身上挖出来。
        // 实物上收音孔贴着机身边缘，离圆心太近会像一张脸或者电源插座。
        // 右下角有小标记时右边那条不挖：它会和标记周围那圈空白连在一起，像多出来一根刺
        Self.clear(g) { g in
            for x in badge == nil ? [c.x - 4.1, c.x + 4.1] : [c.x - 4.1] {
                g.addPath(CGPath(roundedRect: CGRect(x: x - 0.6, y: c.y - 1.45, width: 1.2, height: 2.9),
                                 cornerWidth: 0.6, cornerHeight: 0.6, transform: nil))
            }
            g.fillPath()
        }

        // Mac 正在收音：右边两道声波，和机身同圆心
        if self == .live {
            g.setLineWidth(1.3)
            g.setLineCap(.round)
            let half = CGFloat.pi * 40 / 180
            for radius: CGFloat in [8.25, 10.75] {
                g.addArc(center: c, radius: radius, startAngle: -half, endAngle: half, clockwise: false)
                g.strokePath()
            }
        }

        // 用不了：一道斜线，两边各让出一道缝
        if self == .off {
            let a = CGPoint(x: c.x - 7.0, y: 16.9), b = CGPoint(x: c.x + 6.8, y: 1.1)
            Self.clear(g) { g in
                g.setLineWidth(4.2)
                g.setLineCap(.round)
                g.move(to: a); g.addLine(to: b); g.strokePath()
            }
            g.setLineWidth(1.5)
            g.setLineCap(.round)
            g.move(to: a); g.addLine(to: b); g.strokePath()
        }

        if let badge { Self.draw(badge, in: g) }
    }

    /// 右下角的小标记：先在机身上挖出一圈空白，再画一个实心小圆，里面的符号挖空
    private static func draw(_ badge: Badge, in g: CGContext) {
        let p = CGPoint(x: center.x + 4.7, y: 3.85), r: CGFloat = 3.85
        g.setFillColor(.black)
        if badge == .phone {
            // 让给手机：标记本身就是一部竖着的手机
            let phone = CGPath(roundedRect: CGRect(x: p.x - 2.35, y: p.y - 3.7, width: 4.7, height: 7.6),
                               cornerWidth: 1.3, cornerHeight: 1.3, transform: nil)
            clear(g) { g in
                g.addPath(phone); g.setLineWidth(2.5); g.setLineJoin(.round); g.replacePathWithStrokedPath(); g.fillPath()
                g.addPath(phone); g.fillPath()
            }
            g.addPath(phone); g.fillPath()
            clear(g) { $0.fillEllipse(in: circle(CGPoint(x: p.x, y: p.y - 2.35), 0.62)) }
            return
        }
        clear(g) { $0.fillEllipse(in: circle(p, r + 1.25)) }
        if badge == .dot {
            // 录音：一个实心的点，像录音键
            g.fillEllipse(in: circle(p, r - 0.55))
            return
        }
        g.fillEllipse(in: circle(p, r))
        clear(g) { g in
            g.setLineWidth(1.25)
            g.setLineCap(.round)
            switch badge {
            case .plus:
                g.move(to: CGPoint(x: p.x - 1.75, y: p.y)); g.addLine(to: CGPoint(x: p.x + 1.75, y: p.y))
                g.move(to: CGPoint(x: p.x, y: p.y - 1.75)); g.addLine(to: CGPoint(x: p.x, y: p.y + 1.75))
                g.strokePath()
            case .cross:
                let d: CGFloat = 1.3
                g.move(to: CGPoint(x: p.x - d, y: p.y - d)); g.addLine(to: CGPoint(x: p.x + d, y: p.y + d))
                g.move(to: CGPoint(x: p.x - d, y: p.y + d)); g.addLine(to: CGPoint(x: p.x + d, y: p.y - d))
                g.strokePath()
            case .pause:
                g.move(to: CGPoint(x: p.x - 0.95, y: p.y - 1.5)); g.addLine(to: CGPoint(x: p.x - 0.95, y: p.y + 1.5))
                g.move(to: CGPoint(x: p.x + 0.95, y: p.y - 1.5)); g.addLine(to: CGPoint(x: p.x + 0.95, y: p.y + 1.5))
                g.strokePath()
            case .exclamation:
                g.move(to: CGPoint(x: p.x, y: p.y + 1.85)); g.addLine(to: CGPoint(x: p.x, y: p.y - 0.25))
                g.strokePath()
                g.fillEllipse(in: circle(CGPoint(x: p.x, y: p.y - 1.65), 0.7))
            case .dot, .phone:
                break
            }
        }
    }

    private static func circle(_ c: CGPoint, _ r: CGFloat) -> CGRect {
        CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
    }

    /// 在这一步里画的东西变成「挖掉」
    private static func clear(_ g: CGContext, _ body: (CGContext) -> Void) {
        g.saveGState()
        g.setBlendMode(.clear)
        body(g)
        g.restoreGState()
    }

    // MARK: 开发用

    static let all: [BarIcon] = [.ready, .live, .off, .setup, .notice, .recording, .paused, .phone, .alert]

    /// 各种状态排成一行，深浅两种菜单栏各一行；每行先 1 倍再 2 倍。最左边放一个系统的麦克风图标作对照
    static func renderSheet(to url: URL) {
        let scale: CGFloat = 4, cell: CGFloat = 30, rows: [(dark: Bool, zoom: CGFloat)] = [(false, 1), (true, 1), (false, 2), (true, 2)]
        let width = cell * CGFloat(all.count + 1) * 2, height = rows.reduce(0) { $0 + cell * $1.zoom }
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        var top = height
        for row in rows {
            let h = cell * row.zoom
            top -= h
            (row.dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
            NSRect(x: 0, y: top, width: width, height: h).fill()
            let ink = row.dark ? NSColor.white : NSColor.black
            var images: [NSImage] = []
            if let mic = NSImage(systemSymbolName: "mic", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .regular)) { images.append(mic) }
            images += all.map { $0.image(description: "") }
            for (i, image) in images.enumerated() {
                let size = NSSize(width: image.size.width * row.zoom, height: image.size.height * row.zoom)
                let x = cell * row.zoom * CGFloat(i) + (cell * row.zoom - size.width) / 2
                let rect = NSRect(x: x, y: top + (h - size.height) / 2, width: size.width, height: size.height)
                let tinted = NSImage(size: size, flipped: false) { r in
                    image.draw(in: r)
                    ink.set()
                    r.fill(using: .sourceAtop)
                    return true
                }
                tinted.draw(in: rect)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
