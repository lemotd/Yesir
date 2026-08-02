#!/usr/bin/env swift
//
// 生成 AppIcon.iconset。用法：
//   swift Tools/make-icon.swift <输出目录.iconset>
//
// 画一个 Big Sur 风格的圆角方形底 + 白色竖起的大拇指，避免引入任何图片资源依赖。
//

import AppKit

// 命令行进程里用 AppKit 绘图需要先初始化一次
_ = NSApplication.shared

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write("用法: swift make-icon.swift <输出目录.iconset>\n".data(using: .utf8)!)
    exit(1)
}
let outputDir = URL(fileURLWithPath: args[1])

try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

/// (逻辑尺寸, 缩放倍数)
let variants: [(Int, Int)] = [
    (16, 1), (16, 2),
    (32, 1), (32, 2),
    (128, 1), (128, 2),
    (256, 1), (256, 2),
    (512, 1), (512, 2)
]

func tinted(_ image: NSImage, color: NSColor) -> NSImage {
    let result = NSImage(size: image.size)
    result.lockFocus()
    color.set()
    let rect = NSRect(origin: .zero, size: image.size)
    rect.fill()
    image.draw(in: rect, from: .zero, operation: .destinationIn, fraction: 1.0)
    result.unlockFocus()
    return result
}

func renderIcon(pixelSize: Int) -> Data? {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context

    let side = CGFloat(pixelSize)
    // macOS 图标规范：内容占画布约 80%，四周留白
    let inset = side * 0.098
    let plate = NSRect(x: inset, y: inset, width: side - inset * 2, height: side - inset * 2)
    let radius = plate.width * 0.2237

    let path = NSBezierPath(roundedRect: plate, xRadius: radius, yRadius: radius)

    // 底色渐变：靛蓝 → 青
    let gradient = NSGradient(colors: [
        NSColor(srgbRed: 0.36, green: 0.31, blue: 0.92, alpha: 1.0),
        NSColor(srgbRed: 0.16, green: 0.60, blue: 0.94, alpha: 1.0)
    ])
    gradient?.draw(in: path, angle: -60)

    // 顶部高光
    NSGraphicsContext.current?.saveGraphicsState()
    path.addClip()
    let highlight = NSGradient(colors: [
        NSColor.white.withAlphaComponent(0.22),
        NSColor.white.withAlphaComponent(0.0)
    ])
    highlight?.draw(in: NSRect(x: plate.minX, y: plate.midY, width: plate.width, height: plate.height / 2),
                    angle: -90)
    NSGraphicsContext.current?.restoreGraphicsState()

    // 中间竖起的大拇指
    let symbolPoint = plate.width * 0.50
    let config = NSImage.SymbolConfiguration(pointSize: symbolPoint, weight: .semibold)
    if let symbol = NSImage(systemSymbolName: "hand.thumbsup.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(config) {
        let white = tinted(symbol, color: .white)
        let s = white.size
        let target = NSRect(
            x: plate.midX - s.width / 2,
            y: plate.midY - s.height / 2,
            width: s.width,
            height: s.height
        )
        white.draw(in: target)
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

for (size, scale) in variants {
    let pixels = size * scale
    guard let data = renderIcon(pixelSize: pixels) else {
        FileHandle.standardError.write("渲染 \(pixels)px 失败\n".data(using: .utf8)!)
        exit(1)
    }
    let name = scale == 1 ? "icon_\(size)x\(size).png" : "icon_\(size)x\(size)@2x.png"
    try data.write(to: outputDir.appendingPathComponent(name))
}

print("已生成 \(variants.count) 个尺寸 → \(outputDir.path)")
