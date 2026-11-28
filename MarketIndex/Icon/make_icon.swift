// 앱 아이콘 생성
//   swift Icon/make_icon.swift glyph <출력.png>   : macOS 26 아이콘(.icon)용 전경 레이어 (투명 배경, 1024 전체 사용)
//   swift Icon/make_icon.swift full  <출력.png>   : 미리보기/구형 macOS용 완성 아이콘
import AppKit

// 배경색 (금색) — Icon/AppIcon.icon/icon.json 의 fill 값도 같이 바꿔 주세요
let brand = NSColor(srgbRed: 0.78, green: 0.58, blue: 0.05, alpha: 1)

let mode = CommandLine.arguments[1]
let outPath = CommandLine.arguments[2]
let size: CGFloat = 1024

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

if mode == "full" {
    let rect = NSRect(x: 100, y: 100, width: 824, height: 824)
    brand.setFill()
    NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185).fill()
    ctx.translateBy(x: 100, y: 100)
    ctx.scaleBy(x: 824 / size, y: 824 / size)
}

// 막대 (반투명 흰색)
NSColor.white.withAlphaComponent(0.45).setFill()
let bars: [(CGFloat, CGFloat)] = [(230, 260), (420, 380), (610, 330), (800, 520)]
for (x, h) in bars {
    NSBezierPath(roundedRect: NSRect(x: x - 60, y: 200, width: 120, height: h), xRadius: 28, yRadius: 28).fill()
}

// 상승 꺾은선 (흰색)
let line = NSBezierPath()
let pts: [NSPoint] = [NSPoint(x: 200, y: 520), NSPoint(x: 420, y: 680), NSPoint(x: 600, y: 590), NSPoint(x: 820, y: 830)]
line.move(to: pts[0])
for p in pts.dropFirst() { line.line(to: p) }
line.lineWidth = 64
line.lineCapStyle = .round
line.lineJoinStyle = .round
NSColor.white.setStroke()
line.stroke()
NSColor.white.setFill()
NSBezierPath(ovalIn: NSRect(x: 820 - 62, y: 830 - 62, width: 124, height: 124)).fill()

// 바닥선
NSBezierPath(roundedRect: NSRect(x: 140, y: 150, width: 744, height: 34), xRadius: 17, yRadius: 17).fill()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outPath))
