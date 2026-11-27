// 앱 아이콘 생성
//   swift Icon/make_icon.swift glyph <출력.png>   : macOS 26 아이콘(.icon)용 전경 레이어 (투명 배경)
//   swift Icon/make_icon.swift full  <출력.png>   : 미리보기용 완성 아이콘
import AppKit

// 배경색 — Icon/AppIcon.icon/icon.json 의 fill 값도 같이 바꿔 주세요
let brand = NSColor(srgbRed: 0.05, green: 0.58, blue: 0.55, alpha: 1)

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

// 화면 (흰색) + 자막 두 줄 (투명하게 뚫음)
NSColor.white.setFill()
NSBezierPath(roundedRect: NSRect(x: 170, y: 330, width: 684, height: 520), xRadius: 90, yRadius: 90).fill()
ctx.saveGState()
ctx.setBlendMode(.clear)
NSBezierPath(roundedRect: NSRect(x: 270, y: 500, width: 484, height: 62), xRadius: 31, yRadius: 31).fill()
NSBezierPath(roundedRect: NSRect(x: 350, y: 410, width: 324, height: 62), xRadius: 31, yRadius: 31).fill()
// 화면 위쪽에 「字」
let para = NSMutableParagraphStyle(); para.alignment = .center
"字".draw(in: NSRect(x: 170, y: 560, width: 684, height: 260), withAttributes: [
    .font: NSFont.systemFont(ofSize: 210, weight: .heavy),
    .foregroundColor: NSColor.black, .paragraphStyle: para,
])
ctx.restoreGState()

// 언어 배지
let badge = NSRect(x: 213, y: 110, width: 598, height: 170)
NSColor.white.setFill()
NSBezierPath(roundedRect: badge, xRadius: 85, yRadius: 85).fill()
ctx.saveGState()
ctx.setBlendMode(.clear)
"JA·EN·KO".draw(in: badge.offsetBy(dx: 0, dy: -22), withAttributes: [
    .font: NSFont.systemFont(ofSize: 108, weight: .heavy),
    .foregroundColor: NSColor.black, .paragraphStyle: para,
])
ctx.restoreGState()

if mode == "full" {
    ctx.saveGState()
    ctx.setBlendMode(.destinationOver)
    brand.setFill()
    NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: size, height: size), xRadius: 230, yRadius: 230).fill()
    ctx.restoreGState()
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outPath))
