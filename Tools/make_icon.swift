// 生成 PinyinX 应用图标（macOS Big Sur 风格圆角方形）
// 用法：swift Tools/make_icon.swift [输出目录，默认 Resources]
// 产物：AppIcon.iconset/、AppIcon.icns、AppIcon-1024.png
import AppKit
import CoreGraphics
import Foundation

let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources")

// MARK: - 基础绘制参数（以 1024 × 1024 为设计坐标）

let canvas: CGFloat = 1024
let tileSize: CGFloat = 824           // macOS 图标网格：1024 画布内 824 的圆角方块
let tileInset: CGFloat = (canvas - tileSize) / 2

/// 超椭圆（squircle）路径，n 越大越接近方形；n≈5 接近 macOS 连续圆角观感。
func squirclePath(rect: CGRect, n: CGFloat = 5.0) -> CGPath {
    let path = CGMutablePath()
    let cx = rect.midX, cy = rect.midY
    let a = rect.width / 2, b = rect.height / 2
    let steps = 720
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * CGFloat.pi
        let ct = cos(t), st = sin(t)
        let x = cx + a * copysign(pow(abs(ct), 2 / n), ct)
        let y = cy + b * copysign(pow(abs(st), 2 / n), st)
        if i == 0 {
            path.move(to: CGPoint(x: x, y: y))
        } else {
            path.addLine(to: CGPoint(x: x, y: y))
        }
    }
    path.closeSubpath()
    return path
}

func drawIcon(ctx: CGContext, pixelSize: CGFloat) {
    ctx.saveGState()
    let scale = pixelSize / canvas
    ctx.scaleBy(x: scale, y: scale)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    let tileRect = CGRect(x: tileInset, y: tileInset, width: tileSize, height: tileSize)
    let tile = squirclePath(rect: tileRect)

    // 1. 底座投影（向下柔和扩散）
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: CGColor(red: 0.03, green: 0.06, blue: 0.20, alpha: 0.36))
    ctx.addPath(tile)
    ctx.setFillColor(CGColor(red: 0.18, green: 0.28, blue: 0.85, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. 底渐变（左上亮蓝 → 右下蓝紫）
    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()

    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let gradient = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.29, green: 0.62, blue: 1.00, alpha: 1.00), // #4A9EFF
            CGColor(red: 0.24, green: 0.42, blue: 0.99, alpha: 1.00), // #3D6BFC
            CGColor(red: 0.40, green: 0.29, blue: 0.95, alpha: 1.00), // #664AF2
        ] as CFArray,
        locations: [0.0, 0.52, 1.0]
    )!
    ctx.drawLinearGradient(
        gradient,
        start: CGPoint(x: tileRect.minX + 80, y: tileRect.maxY - 60),
        end: CGPoint(x: tileRect.maxX - 60, y: tileRect.minY + 70),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // 3. 左上高光（柔和光晕）
    let glow = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.30),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.00),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        glow,
        startCenter: CGPoint(x: tileRect.minX + 200, y: tileRect.maxY - 180),
        startRadius: 0,
        endCenter: CGPoint(x: tileRect.minX + 220, y: tileRect.maxY - 180),
        endRadius: 620,
        options: []
    )

    // 4. 右下暗角，增加体积感
    let vignette = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.10, green: 0.08, blue: 0.45, alpha: 0.00),
            CGColor(red: 0.10, green: 0.08, blue: 0.45, alpha: 0.28),
        ] as CFArray,
        locations: [0.45, 1.0]
    )!
    ctx.drawRadialGradient(
        vignette,
        startCenter: CGPoint(x: tileRect.midX, y: tileRect.midY),
        startRadius: 120,
        endCenter: CGPoint(x: tileRect.midX, y: tileRect.midY),
        endRadius: 640,
        options: [.drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // 5. 内描边：上缘亮、下缘弱，模拟玻璃边
    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()
    ctx.setLineWidth(5)
    let rim = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        colors: [
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.55),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.06),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.addPath(squirclePath(rect: tileRect.insetBy(dx: 4, dy: 4)))
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    ctx.drawLinearGradient(
        rim,
        start: CGPoint(x: tileRect.midX, y: tileRect.maxY),
        end: CGPoint(x: tileRect.midX, y: tileRect.minY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // 6. 中心「中」字
    let font = NSFont(name: "PingFangSC-Semibold", size: 430)
        ?? NSFont(name: "PingFangSC-Medium", size: 430)
        ?? NSFont.systemFont(ofSize: 430, weight: .semibold)
    let glyph = "中" as NSString
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.white,
    ]
    let glyphSize = glyph.size(withAttributes: attrs)
    // 视觉居中：汉字字面略偏下，向上微调
    let origin = CGPoint(
        x: tileRect.midX - glyphSize.width / 2,
        y: tileRect.midY - glyphSize.height / 2 - 6
    )

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)

    // 字下方柔和投影，抬起层次
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 22, color: CGColor(red: 0.06, green: 0.05, blue: 0.35, alpha: 0.38))
    glyph.draw(at: origin, withAttributes: attrs)
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    ctx.restoreGState()
}

func renderPNG(pixelSize: Int) -> Data {
    let size = CGFloat(pixelSize)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.clear(CGRect(x: 0, y: 0, width: size, height: size))
    drawIcon(ctx: ctx, pixelSize: size)
    let image = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: image)
    rep.size = NSSize(width: size, height: size)
    return rep.representation(using: .png, properties: [:])!
}

// MARK: - 输出 iconset

let fm = FileManager.default
let iconset = outDir.appendingPathComponent("AppIcon.iconset")
try? fm.removeItem(at: iconset)
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)

let entries: [(name: String, px: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

var cache: [Int: Data] = [:]
for entry in entries {
    if cache[entry.px] == nil {
        cache[entry.px] = renderPNG(pixelSize: entry.px)
    }
    try cache[entry.px]!.write(to: iconset.appendingPathComponent(entry.name))
}
try cache[1024]!.write(to: outDir.appendingPathComponent("AppIcon-1024.png"))

// MARK: - 合成 icns

let icnsURL = outDir.appendingPathComponent("AppIcon.icns")
try? fm.removeItem(at: icnsURL)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconset.path, "-o", icnsURL.path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else {
    FileHandle.standardError.write("iconutil failed\n".data(using: .utf8)!)
    exit(1)
}
print("Generated \(icnsURL.path) (\((try? fm.attributesOfItem(atPath: icnsURL.path)[.size] as? Int) ?? 0) bytes)")
