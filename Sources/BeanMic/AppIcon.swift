// SPDX-License-Identifier: Apache-2.0

import AppKit
@preconcurrency import SceneKit

/// 应用图标：菜单里那颗立体的录音豆，放在一块浅色的圆角方块上。
///
/// 图标不是一张存在仓库里的图片，而是打包时现场渲染的（`BeanMic --render-app-icon 目录.iconset`，
/// 再由 `iconutil` 打成 .icns）：模型改了，图标跟着变。只有录音豆，没有充电盒，所以图标上没有任何商标。
@MainActor
enum AppIcon {
    /// 把各种尺寸写进一个 .iconset 目录。渲染不出来（没有显卡）时返回 false
    static func writeIconset(to directory: URL) -> Bool {
        guard let bean = renderBean(pixels: 2048) else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
                let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
                guard let png = compose(bean, pixels: points * scale) else { return false }
                try png.write(to: directory.appendingPathComponent(name))
            }
            return true
        } catch {
            return false
        }
    }

    /// 录音豆本身：透明底，占满整张图标的画布（和 `compose` 里的 1024 画布对齐）
    private static func renderBean(pixels: Int) -> NSImage? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let scene = BeanScene()
        scene.setDark(false)
        scene.stageForAppIcon(scale: 1.62)
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene.scene
        renderer.pointOfView = scene.cameraNode
        return renderer.snapshot(atTime: 0, with: CGSize(width: pixels, height: pixels), antialiasingMode: .multisampling4X)
    }

    private static func compose(_ bean: NSImage, pixels: Int) -> Data? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        rep.size = NSSize(width: pixels, height: pixels)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.imageInterpolation = .high

        // macOS 图标的标准版式：1024 画布里放一个 824 的圆角方块
        let unit = CGFloat(pixels) / 1024
        let plate = NSRect(x: 100 * unit, y: 100 * unit, width: 824 * unit, height: 824 * unit)
        let shape = NSBezierPath(roundedRect: plate, xRadius: 185 * unit, yRadius: 185 * unit)

        // 方块自己的投影
        NSGraphicsContext.saveGraphicsState()
        let plateShadow = NSShadow()
        plateShadow.shadowColor = NSColor.black.withAlphaComponent(0.26)
        plateShadow.shadowOffset = NSSize(width: 0, height: -10 * unit)
        plateShadow.shadowBlurRadius = 22 * unit
        plateShadow.set()
        NSColor(white: 0.93, alpha: 1).setFill()
        shape.fill()
        NSGraphicsContext.restoreGraphicsState()

        // 浅色的底，略带一点冷色，上亮下暗：深灰的录音豆放在上面最清楚
        NSGradient(starting: NSColor(srgbRed: 0.985, green: 0.987, blue: 0.992, alpha: 1),
                   ending: NSColor(srgbRed: 0.850, green: 0.862, blue: 0.885, alpha: 1))?
            .draw(in: shape, angle: -90)

        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        // 顶边一道高光
        NSColor.white.withAlphaComponent(0.9).setStroke()
        let rim = NSBezierPath(roundedRect: plate.insetBy(dx: 2 * unit, dy: 2 * unit), xRadius: 183 * unit, yRadius: 183 * unit)
        rim.lineWidth = 4 * unit
        rim.stroke()
        // 录音豆，带一片落在底板上的影子（影子的形状就是它自己的轮廓）
        let drop = NSShadow()
        drop.shadowColor = NSColor(srgbRed: 0.10, green: 0.12, blue: 0.18, alpha: 0.42)
        drop.shadowOffset = NSSize(width: 0, height: -26 * unit)
        drop.shadowBlurRadius = 46 * unit
        drop.set()
        bean.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()

        return rep.representation(using: .png, properties: [:])
    }
}
