// 生成「磁盘监控」App 图标（1024×1024 PNG）
// 用法：swift Icon/make_icon.swift <输出.png>
import AppKit

let S: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}

// ---- 底板：macOS 标准网格（824pt 圆角方块，留出阴影边距）----
let plate = NSRect(x: 100, y: 100, width: 824, height: 824)
let platePath = NSBezierPath(roundedRect: plate, xRadius: 185, yRadius: 185)

ctx.saveGState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
shadow.shadowOffset = NSSize(width: 0, height: -12)
shadow.shadowBlurRadius = 28
shadow.set()
rgb(20, 28, 48).setFill()
platePath.fill()
ctx.restoreGState()

ctx.saveGState()
platePath.addClip()
NSGradient(colors: [rgb(44, 62, 104), rgb(18, 24, 44)])!.draw(in: plate, angle: -90)
// 顶部柔光
NSGradient(colors: [NSColor.white.withAlphaComponent(0.10), NSColor.white.withAlphaComponent(0)])!
    .draw(in: NSRect(x: plate.minX, y: plate.midY, width: plate.width, height: plate.height / 2), angle: -90)
ctx.restoreGState()

// ---- 仪表盘圆弧 ----
let center = CGPoint(x: S / 2, y: 548)
let radius: CGFloat = 268
let lineW: CGFloat = 64
let startDeg: CGFloat = 225          // 左下
let sweep: CGFloat = 270             // 顺时针扫过 270°
let fillFrac: CGFloat = 0.82         // 指示约 82% 占用

func angle(_ frac: CGFloat) -> CGFloat { (startDeg - sweep * frac) * .pi / 180 }
func point(_ frac: CGFloat, _ r: CGFloat) -> CGPoint {
    CGPoint(x: center.x + cos(angle(frac)) * r, y: center.y + sin(angle(frac)) * r)
}

// 轨道
ctx.setLineCap(.round)
ctx.setLineWidth(lineW)
ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.12).cgColor)
ctx.addArc(center: center, radius: radius, startAngle: angle(0), endAngle: angle(1), clockwise: true)
ctx.strokePath()

// 渐变填充：青绿 → 黄 → 橙红（逐段描边实现沿弧渐变）
let stops: [(CGFloat, NSColor)] = [(0, rgb(52, 211, 170)), (0.5, rgb(250, 204, 21)), (0.85, rgb(251, 120, 40)), (1, rgb(239, 68, 68))]
func colorAt(_ t: CGFloat) -> NSColor {
    for i in 0..<(stops.count - 1) where t <= stops[i + 1].0 {
        let (t0, c0) = stops[i], (t1, c1) = stops[i + 1]
        return c0.blended(withFraction: (t - t0) / (t1 - t0), of: c1)!
    }
    return stops.last!.1
}
// 先把「带圆头的弧」变成裁剪区域，再在里面逐段画渐变，两端圆头与渐变自然衔接
ctx.saveGState()
ctx.setLineCap(.round)
ctx.setLineWidth(lineW)
ctx.addArc(center: center, radius: radius, startAngle: angle(0), endAngle: angle(fillFrac), clockwise: true)
ctx.replacePathWithStrokedPath()
ctx.clip()
let steps = 300
let pad: CGFloat = 0.06   // 向两端多画一点，覆盖圆头
ctx.setLineCap(.butt)
ctx.setLineWidth(lineW + 8)
for i in 0..<steps {
    let a = -pad + (fillFrac + 2 * pad) * CGFloat(i) / CGFloat(steps)
    let b = -pad + (fillFrac + 2 * pad) * CGFloat(i + 1) / CGFloat(steps) + 0.002
    ctx.setStrokeColor(colorAt(min(max(a, 0), 1)).cgColor)
    ctx.addArc(center: center, radius: radius, startAngle: angle(a), endAngle: angle(b), clockwise: true)
    ctx.strokePath()
}
ctx.restoreGState()

// 阈值刻度（90% 处的白色短线）
let tf: CGFloat = 0.9
ctx.setLineCap(.round)
ctx.setLineWidth(12)
ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
ctx.move(to: point(tf, radius - lineW / 2 + 8))
ctx.addLine(to: point(tf, radius + lineW / 2 - 8))
ctx.strokePath()

// ---- 中心：硬盘 ----
let drive = NSRect(x: center.x - 150, y: center.y - 92, width: 300, height: 184)
ctx.saveGState()
let ds = NSShadow()
ds.shadowColor = NSColor.black.withAlphaComponent(0.4)
ds.shadowOffset = NSSize(width: 0, height: -8)
ds.shadowBlurRadius = 18
ds.set()
let drivePath = NSBezierPath(roundedRect: drive, xRadius: 40, yRadius: 40)
NSColor.white.setFill()
drivePath.fill()
ctx.restoreGState()
NSGradient(colors: [rgb(248, 250, 255), rgb(205, 214, 232)])!.draw(in: drivePath, angle: -90)
// 分隔线
rgb(150, 162, 190).setFill()
NSBezierPath(roundedRect: NSRect(x: drive.minX + 28, y: drive.midY - 4, width: drive.width - 56, height: 8),
             xRadius: 4, yRadius: 4).fill()
// 指示灯
let led = NSRect(x: drive.maxX - 78, y: drive.minY + 30, width: 34, height: 34)
ctx.saveGState()
let glow = NSShadow()
glow.shadowColor = rgb(52, 211, 170)
glow.shadowBlurRadius = 16
glow.set()
rgb(52, 211, 170).setFill()
NSBezierPath(ovalIn: led).fill()
ctx.restoreGState()
// 左下两条通风槽
rgb(160, 172, 198).setFill()
for i in 0..<2 {
    NSBezierPath(roundedRect: NSRect(x: drive.minX + 40 + CGFloat(i) * 34, y: drive.minY + 30, width: 16, height: 34),
                 xRadius: 8, yRadius: 8).fill()
}

// ---- 底部：百分比字样 ----
let text = "82%" as NSString
let font = NSFont.systemFont(ofSize: 112, weight: .heavy)
let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(0.92), .kern: -2]
let ts = text.size(withAttributes: attrs)
text.draw(at: NSPoint(x: center.x - ts.width / 2, y: 168), withAttributes: attrs)

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
