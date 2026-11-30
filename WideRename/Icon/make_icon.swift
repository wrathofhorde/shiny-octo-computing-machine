// 앱 아이콘 생성
//   swift Icon/make_icon.swift glyph <출력.png>   : macOS 26 아이콘(.icon)용 전경 레이어
//   swift Icon/make_icon.swift full  <출력.png>   : 미리보기용 완성 아이콘
import AppKit

// 배경색 (청록) — Icon/AppIcon.icon/icon.json 의 fill 값도 같이 바꿔 주세요
let brand = NSColor(srgbRed: 0.10, green: 0.52, blue: 0.62, alpha: 1)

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
    brand.setFill()
    NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185).fill()
    ctx.translateBy(x: 100, y: 100)
    ctx.scaleBy(x: 824 / size, y: 824 / size)
}

// 뒤쪽 사진 (반투명)
ctx.saveGState()
ctx.translateBy(x: 470, y: 560); ctx.rotate(by: 0.16); ctx.translateBy(x: -470, y: -560)
NSColor.white.withAlphaComponent(0.4).setFill()
NSBezierPath(roundedRect: NSRect(x: 190, y: 330, width: 560, height: 430), xRadius: 50, yRadius: 50).fill()
ctx.restoreGState()

// 앞 사진
let photo = NSRect(x: 150, y: 260, width: 580, height: 450)
NSColor.white.setFill()
NSBezierPath(roundedRect: photo, xRadius: 52, yRadius: 52).fill()
// 산과 해
brand.setFill()
let mtn = NSBezierPath()
mtn.move(to: NSPoint(x: 205, y: 320)); mtn.line(to: NSPoint(x: 365, y: 530)); mtn.line(to: NSPoint(x: 460, y: 420))
mtn.line(to: NSPoint(x: 540, y: 490)); mtn.line(to: NSPoint(x: 675, y: 320)); mtn.close()
mtn.fill()
NSBezierPath(ovalIn: NSRect(x: 540, y: 560, width: 90, height: 90)).fill()

// 시계 배지
let c = NSPoint(x: 730, y: 290), r: CGFloat = 175
NSColor.white.setFill()
NSBezierPath(ovalIn: NSRect(x: c.x - r - 22, y: c.y - r - 22, width: (r + 22) * 2, height: (r + 22) * 2)).fill()
brand.setFill()
NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)).fill()
let hands = NSBezierPath()
hands.move(to: NSPoint(x: c.x, y: c.y + 110)); hands.line(to: c); hands.line(to: NSPoint(x: c.x + 80, y: c.y - 50))
hands.lineWidth = 40; hands.lineCapStyle = .round; hands.lineJoinStyle = .round
NSColor.white.setStroke(); hands.stroke()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outPath))
