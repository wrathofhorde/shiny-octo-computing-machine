// 앱 아이콘 생성
//   swift Icon/make_icon.swift glyph <출력.png>   : macOS 26 아이콘(.icon)용 전경 레이어 (투명 배경, 1024 전체 사용)
//   swift Icon/make_icon.swift full  <출력.png>   : 미리보기/구형 macOS용 완성 아이콘
import AppKit

// 배경색 (단색) — Icon/AppIcon.icon/icon.json 의 fill 값도 같이 바꿔 주세요
let brand = NSColor(srgbRed: 0.10, green: 0.55, blue: 0.85, alpha: 1)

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
    brand.setFill(); NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185).fill()
    ctx.translateBy(x: 100, y: 100)
    ctx.scaleBy(x: 824 / size, y: 824 / size)
}

// 뒤에 겹친 사진 한 장 (살짝 기울임, 반투명)
ctx.saveGState()
ctx.translateBy(x: 512, y: 512); ctx.rotate(by: 0.16); ctx.translateBy(x: -512, y: -512)
NSColor.white.withAlphaComponent(0.55).setFill()
NSBezierPath(roundedRect: NSRect(x: 230, y: 270, width: 600, height: 470), xRadius: 60, yRadius: 60).fill()
ctx.restoreGState()

// 앞 사진: 흰 액자 + 산과 해는 투명하게 뚫음
let frame = NSRect(x: 170, y: 250, width: 620, height: 480)
NSColor.white.setFill()
NSBezierPath(roundedRect: frame, xRadius: 64, yRadius: 64).fill()
ctx.saveGState()
ctx.setBlendMode(.clear)
let inner = frame.insetBy(dx: 46, dy: 46)
let clip = NSBezierPath(roundedRect: inner, xRadius: 30, yRadius: 30)
clip.addClip()
let m = NSBezierPath()
m.move(to: NSPoint(x: inner.minX - 10, y: inner.minY - 10))
m.line(to: NSPoint(x: inner.minX + 150, y: inner.minY + 200))
m.line(to: NSPoint(x: inner.minX + 250, y: inner.minY + 90))
m.line(to: NSPoint(x: inner.minX + 370, y: inner.minY + 260))
m.line(to: NSPoint(x: inner.maxX + 10, y: inner.minY + 40))
m.line(to: NSPoint(x: inner.maxX + 10, y: inner.minY - 10))
m.close(); m.fill()
NSBezierPath(ovalIn: NSRect(x: inner.maxX - 150, y: inner.maxY - 150, width: 96, height: 96)).fill()
ctx.restoreGState()

// 화살표 (← →)
func arrow(_ x: CGFloat, _ dir: CGFloat) {
    let p = NSBezierPath()
    p.move(to: NSPoint(x: x, y: 175)); p.line(to: NSPoint(x: x + 60 * dir, y: 125)); p.line(to: NSPoint(x: x, y: 75))
    p.lineWidth = 34; p.lineCapStyle = .round; p.lineJoinStyle = .round
    NSColor.white.setStroke(); p.stroke()
}
arrow(420, -1); arrow(604, 1)

if mode == "full" {
    ctx.saveGState()
    ctx.setBlendMode(.destinationOver)
    brand.setFill()
    NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: size, height: size), xRadius: 230, yRadius: 230).fill()
    ctx.restoreGState()
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outPath))
