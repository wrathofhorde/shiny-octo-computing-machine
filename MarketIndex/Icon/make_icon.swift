// 앱 아이콘 생성 — 어두운 바탕 위의 금·은 시세 곡선
//   swift Icon/make_icon.swift back <출력.png>   : macOS 26 아이콘(.icon)용 뒤 레이어 (격자, 금색 면, 은색 선)
//   swift Icon/make_icon.swift gold <출력.png>   : macOS 26 아이콘(.icon)용 앞 레이어 (금색 선)
//   swift Icon/make_icon.swift full <출력.png>   : 미리보기용 완성 아이콘
// 레이어는 투명 배경, 1024 캔버스 전체 사용. 바탕색은 Icon/AppIcon.icon/icon.json 의 fill.
import AppKit

let mode = CommandLine.arguments[1]
let outPath = CommandLine.arguments[2]
let size: CGFloat = 1024

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}

// 바탕 그라데이션 (위 → 아래) — icon.json 과 같은 값
let bgTop = rgb(52, 58, 70), bgBottom = rgb(12, 14, 18)

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

/// 점들을 부드럽게 잇는 곡선 (Catmull-Rom)
func smooth(_ pts: [NSPoint]) -> NSBezierPath {
    let p = NSBezierPath()
    p.move(to: pts[0])
    for i in 0..<(pts.count - 1) {
        let p0 = pts[max(i - 1, 0)], p1 = pts[i], p2 = pts[i + 1], p3 = pts[min(i + 2, pts.count - 1)]
        p.curve(to: p2,
                controlPoint1: NSPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6),
                controlPoint2: NSPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6))
    }
    return p
}

/// 선 모양 안쪽을 세로 그라데이션으로 채움
func strokeGradient(_ path: NSBezierPath, width: CGFloat, top: NSColor, bottom: NSColor) {
    ctx.saveGState()
    ctx.addPath(path.cgPath)
    ctx.setLineWidth(width)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.replacePathWithStrokedPath()
    let box = ctx.boundingBoxOfPath
    ctx.clip()
    NSGradient(starting: bottom, ending: top)!.draw(in: box, angle: 90)
    ctx.restoreGState()
}

// 곡선은 좌우 끝까지 이어져 아이콘 모양에 잘림 (y는 아래가 0)
let goldPts: [NSPoint] = [(-40, 250), (150, 330), (310, 460), (450, 410), (600, 590), (740, 545), (890, 770), (1064, 880)]
    .map { NSPoint(x: $0.0, y: $0.1) }
let silverPts: [NSPoint] = [(-40, 330), (150, 300), (310, 250), (450, 330), (600, 300), (740, 420), (890, 400), (1064, 520)]
    .map { NSPoint(x: $0.0, y: $0.1) }

func drawBack() {
    // 가로 격자선
    rgb(255, 255, 255, 0.07).setFill()
    for y in [256, 512, 768] as [CGFloat] {
        NSRect(x: 0, y: y - 3, width: size, height: 6).fill()
    }
    // 금색 곡선 아래 면
    let area = smooth(goldPts)
    area.line(to: NSPoint(x: 1064, y: -40))
    area.line(to: NSPoint(x: -40, y: -40))
    area.close()
    NSGradient(colors: [rgb(255, 196, 40, 0), rgb(255, 196, 40, 0.10), rgb(255, 205, 60, 0.42)],
               atLocations: [0, 0.35, 1], colorSpace: .sRGB)!.draw(in: area, angle: 90)
    // 은색 곡선
    strokeGradient(smooth(silverPts), width: 30, top: rgb(236, 240, 246), bottom: rgb(150, 160, 174))
}

func drawGold() {
    strokeGradient(smooth(goldPts), width: 60, top: rgb(255, 236, 150), bottom: rgb(240, 160, 0))
}

switch mode {
case "back": drawBack()
case "gold": drawGold()
default:
    // 완성본 미리보기: 824px 둥근 사각형 안에 합성
    let rect = NSRect(x: 100, y: 100, width: 824, height: 824)
    let shape = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
    NSGradient(starting: bgBottom, ending: bgTop)!.draw(in: shape, angle: 90)
    shape.addClip()
    ctx.translateBy(x: 100, y: 100)
    ctx.scaleBy(x: 824 / size, y: 824 / size)
    drawBack()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: NSColor.black.withAlphaComponent(0.5).cgColor)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    drawGold()
    ctx.endTransparencyLayer()
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outPath))
