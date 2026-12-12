// 앱 아이콘 생성 (macOS 26 아이콘 .icon 용 레이어 — 투명 배경, 1024×1024)
//   swift Icon/make_icon.swift screen   <출력.png>   : 뒤 레이어 — 반투명 유리 화면
//   swift Icon/make_icon.swift captions <출력.png>   : 앞 레이어 — 재생 표시 + 자막 두 줄
//   swift Icon/make_icon.swift full     <출력.png>   : 미리보기용 (평면 합성)
// 배경 그라데이션은 Icon/AppIcon.icon/icon.json 의 fill 에서 지정
import AppKit

let mode = CommandLine.arguments[1]
let outPath = CommandLine.arguments[2]
let size: CGFloat = 1024

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

func pill(_ r: NSRect) -> NSBezierPath {
    NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
}

if mode == "full" {  // 미리보기: 배경 그라데이션 + 아이콘 모양
    let shape = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824),
                             xRadius: 190, yRadius: 190)
    NSGradient(starting: NSColor(srgbRed: 0.24, green: 0.72, blue: 0.98, alpha: 1),
               ending: NSColor(srgbRed: 0.10, green: 0.33, blue: 0.86, alpha: 1))!
        .draw(in: shape, angle: -90)
    ctx.translateBy(x: 100, y: 100)
    ctx.scaleBy(x: 824 / size, y: 824 / size)
}

// 화면: 반투명 흰색 판 (시스템이 유리 질감을 입힘)
let screen = NSRect(x: 172, y: 292, width: 680, height: 470)
if mode != "captions" {
    NSColor(white: 1, alpha: 0.30).setFill()
    NSBezierPath(roundedRect: screen, xRadius: 110, yRadius: 110).fill()
}

if mode != "screen" {
    NSColor.white.setFill()
    // 재생 표시 (모서리를 둥글린 삼각형)
    let c = NSPoint(x: 512 + 14, y: 590), r: CGFloat = 92
    let tri = NSBezierPath()
    let pts = [0, 120, 240].map { a -> NSPoint in
        let t = CGFloat(a) * .pi / 180
        return NSPoint(x: c.x + r * cos(t), y: c.y + r * sin(t))
    }
    tri.move(to: pts[0]); tri.line(to: pts[1]); tri.line(to: pts[2]); tri.close()
    tri.lineJoinStyle = .round; tri.lineWidth = 44
    NSColor.white.setStroke()
    tri.fill(); tri.stroke()
    // 자막 두 줄: 화면 아래쪽에 걸쳐 놓아 화면 밖으로 살짝 나오게
    pill(NSRect(x: 262, y: 356, width: 500, height: 66)).fill()
    pill(NSRect(x: 352, y: 252, width: 320, height: 66)).fill()
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outPath))
