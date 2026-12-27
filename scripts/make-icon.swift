// SPDX-License-Identifier: Apache-2.0
//
// 生成应用图标（.iconset 目录，再由 iconutil 打成 .icns）。
// 图形全部用系统自带的 SF Symbols 画出来，仓库里不放二进制图片。
//
//   swiftc -O scripts/make-icon.swift -o make-icon && ./make-icon <输出目录.iconset>

import AppKit

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("用法：make-icon <输出目录.iconset>\n".utf8))
    exit(2)
}
let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func render(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high

    // macOS 图标的标准版式：1024 画布里放一个 824 的圆角方块
    let unit = CGFloat(pixels) / 1024
    let plate = NSRect(x: 100 * unit, y: 100 * unit, width: 824 * unit, height: 824 * unit)
    let shape = NSBezierPath(roundedRect: plate, xRadius: 185 * unit, yRadius: 185 * unit)

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    shadow.shadowOffset = NSSize(width: 0, height: -10 * unit)
    shadow.shadowBlurRadius = 22 * unit
    shadow.set()
    NSColor(calibratedWhite: 0.16, alpha: 1).setFill()
    shape.fill()
    NSGraphicsContext.restoreGraphicsState()

    // 深石墨色底，上亮下暗
    NSGradient(starting: NSColor(calibratedRed: 0.29, green: 0.30, blue: 0.33, alpha: 1),
               ending: NSColor(calibratedRed: 0.10, green: 0.10, blue: 0.12, alpha: 1))!
        .draw(in: shape, angle: -90)
    // 顶部一道很淡的高光描边
    NSGraphicsContext.saveGraphicsState()
    shape.addClip()
    NSColor.white.withAlphaComponent(0.10).setStroke()
    let rim = NSBezierPath(roundedRect: plate.insetBy(dx: 3 * unit, dy: 3 * unit),
                           xRadius: 182 * unit, yRadius: 182 * unit)
    rim.lineWidth = 6 * unit
    rim.stroke()
    NSGraphicsContext.restoreGraphicsState()

    // 中间一只白色麦克风
    let config = NSImage.SymbolConfiguration(pointSize: 430 * unit, weight: .medium)
        .applying(NSImage.SymbolConfiguration(paletteColors: [NSColor(calibratedWhite: 0.97, alpha: 1)]))
    if let symbol = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(config) {
        let size = symbol.size
        let origin = NSPoint(x: plate.midX - size.width / 2, y: plate.midY - size.height / 2 - 6 * unit)
        symbol.draw(in: NSRect(origin: origin, size: size), from: .zero, operation: .sourceOver, fraction: 1)
    }
    return rep.representation(using: .png, properties: [:])!
}

for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
    try render(points * scale).write(to: outDir.appendingPathComponent(name))
}
