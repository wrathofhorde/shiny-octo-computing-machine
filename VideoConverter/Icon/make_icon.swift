// 앱 아이콘 생성
//   swift Icon/make_icon.swift glyph <출력.png>   : macOS 26 아이콘(.icon)용 전경 레이어 (투명 배경, 1024 전체 사용)
//   swift Icon/make_icon.swift full  <출력.png>   : 미리보기/구형 macOS용 완성 아이콘
import AppKit

// 배경색 (단색) — Icon/AppIcon.icon/icon.json 의 fill 값도 같이 바꿔 주세요
let brand = NSColor(srgbRed: 0.60, green: 0.28, blue: 0.90, alpha: 1)

let mode = CommandLine.arguments[1]
let outPath = CommandLine.arguments[2]
let size: CGFloat = 1024

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// 전경은 1024 캔버스 = 아이콘 모양 전체 기준으로 그림
// full 모드에서는 824px 둥근 사각형 안으로 축소
if mode == "full" {
    let rect = NSRect(x: 100, y: 100, width: 824, height: 824)
    let path = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
    brand.setFill(); path.fill()
    ctx.translateBy(x: 100, y: 100)
    ctx.scaleBy(x: 824 / size, y: 824 / size)
}

// 화면 + 재생 버튼 (재생 삼각형은 투명하게 뚫어서 배경색이 보이게)
let screen = NSBezierPath(roundedRect: NSRect(x: 190, y: 400, width: 644, height: 470), xRadius: 88, yRadius: 88)
let tri = NSBezierPath()
tri.move(to: NSPoint(x: 450, y: 525))
tri.line(to: NSPoint(x: 450, y: 745))
tri.line(to: NSPoint(x: 635, y: 635))
tri.close()
NSColor.white.setFill()
screen.fill()
ctx.saveGState()
ctx.setBlendMode(.clear)
tri.lineJoinStyle = .round
tri.lineWidth = 44
tri.fill(); tri.stroke()
ctx.restoreGState()

// 720p 배지 (글자도 투명하게 뚫음)
let badge = NSRect(x: 263, y: 110, width: 498, height: 200)
NSColor.white.setFill()
NSBezierPath(roundedRect: badge, xRadius: 100, yRadius: 100).fill()
let para = NSMutableParagraphStyle(); para.alignment = .center
ctx.saveGState()
ctx.setBlendMode(.clear)
"720p".draw(in: badge.offsetBy(dx: 0, dy: -16), withAttributes: [
    .font: NSFont.systemFont(ofSize: 140, weight: .heavy),
    .foregroundColor: NSColor.black,
    .paragraphStyle: para,
])
ctx.restoreGState()

if mode == "full" {
    // 투명하게 뚫린 부분을 배경색으로 채움
    ctx.saveGState()
    ctx.setBlendMode(.destinationOver)
    brand.setFill()
    NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: size, height: size), xRadius: 230, yRadius: 230).fill()
    ctx.restoreGState()
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outPath))
