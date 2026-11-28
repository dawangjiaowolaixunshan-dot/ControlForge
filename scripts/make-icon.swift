import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: make-icon.swift <output_png_path>\n", stderr)
    exit(1)
}

let outputPath = CommandLine.arguments[1]
let size: CGFloat = 1024

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(size),
    pixelsHigh: Int(size),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
)!
rep.size = NSSize(width: size, height: size)

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// 圆角超椭圆风格底板（macOS 标准留白 100px）
let cardRect = CGRect(x: 96, y: 96, width: size - 192, height: size - 192)
let radius: CGFloat = 186
let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: radius, yRadius: radius)

// 外阴影
ctx.saveGState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
shadow.shadowOffset = NSSize(width: 0, height: -18)
shadow.shadowBlurRadius = 36
shadow.set()
NSColor(srgbRed: 0.12, green: 0.16, blue: 0.28, alpha: 1).setFill()
cardPath.fill()
ctx.restoreGState()

// 深邃现代蓝紫渐变背景
ctx.saveGState()
cardPath.addClip()
let colors = [
    NSColor(srgbRed: 0.11, green: 0.14, blue: 0.25, alpha: 1).cgColor,
    NSColor(srgbRed: 0.16, green: 0.23, blue: 0.42, alpha: 1).cgColor,
    NSColor(srgbRed: 0.23, green: 0.34, blue: 0.58, alpha: 1).cgColor,
] as CFArray
let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.55, 1])!
ctx.drawLinearGradient(
    gradient,
    start: CGPoint(x: cardRect.minX, y: cardRect.minY),
    end: CGPoint(x: cardRect.maxX, y: cardRect.maxY),
    options: []
)

// 顶部柔和玻璃高光
let gloss = NSBezierPath(ovalIn: CGRect(x: cardRect.minX - 60, y: cardRect.midY + 90, width: cardRect.width + 120, height: 420))
NSColor.white.withAlphaComponent(0.11).setFill()
gloss.fill()
ctx.restoreGState()

// 细腻玻璃边框
cardPath.lineWidth = 10
NSColor.white.withAlphaComponent(0.22).setStroke()
cardPath.stroke()

// 两条经典控制中心大滑块轨道
func drawSlider(y: CGFloat, knobX: CGFloat, accent: NSColor) {
    let trackRect = CGRect(x: 240, y: y, width: 544, height: 112)
    let track = NSBezierPath(roundedRect: trackRect, xRadius: 56, yRadius: 56)
    NSColor.white.withAlphaComponent(0.18).setFill()
    track.fill()

    let fillWidth = max(112, knobX - trackRect.minX + 56)
    let fillRect = CGRect(x: trackRect.minX, y: trackRect.minY, width: min(fillWidth, trackRect.width), height: trackRect.height)
    let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: 56, yRadius: 56)
    accent.setFill()
    fillPath.fill()

    // 圆形纯白旋钮
    let knobRect = CGRect(x: knobX - 44, y: y + 12, width: 88, height: 88)
    let knob = NSBezierPath(ovalIn: knobRect)
    ctx.saveGState()
    let kShadow = NSShadow()
    kShadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    kShadow.shadowOffset = NSSize(width: 0, height: -4)
    kShadow.shadowBlurRadius = 14
    kShadow.set()
    NSColor.white.setFill()
    knob.fill()
    ctx.restoreGState()
}

// 上轨道：录屏珊瑚红
drawSlider(
    y: 548,
    knobX: 660,
    accent: NSColor(srgbRed: 0.96, green: 0.30, blue: 0.32, alpha: 0.95)
)
// 下轨道：截屏与控制亮天蓝
drawSlider(
    y: 344,
    knobX: 430,
    accent: NSColor(srgbRed: 0.25, green: 0.68, blue: 0.98, alpha: 0.95)
)

// 右上角精致小红点状态灯
let recDot = NSBezierPath(ovalIn: CGRect(x: 734, y: 742, width: 58, height: 58))
NSColor(srgbRed: 1.0, green: 0.27, blue: 0.27, alpha: 1).setFill()
recDot.fill()
recDot.lineWidth = 8
NSColor.white.withAlphaComponent(0.88).setStroke()
recDot.stroke()

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to encode PNG\n", stderr)
    exit(1)
}
try png.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
