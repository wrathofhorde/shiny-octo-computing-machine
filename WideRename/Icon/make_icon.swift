// 앱 아이콘 생성 (macOS 26 .icon 은 레이어 3장: 뒤 사진 / 앞 사진 / 시계)
//   swift Icon/make_icon.swift layers <폴더>     : back.png, photo.png, clock.png (투명 배경)
//   swift Icon/make_icon.swift full   <출력.png> : 미리보기용 완성 아이콘
import AppKit

let mode = CommandLine.arguments[1]
let outPath = CommandLine.arguments[2]
let size: CGFloat = 1024

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }
// 배경 그라데이션 (위 → 아래) — Icon/AppIcon.icon/icon.json 의 fill 과 맞춰 주세요
let bgTop = rgb(0.36, 0.78, 0.98), bgBottom = rgb(0.05, 0.40, 0.92)

func render(_ draw: (CGContext) -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(NSGraphicsContext.current!.cgContext)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}
func save(_ rep: NSBitmapImageRep, _ path: String) {
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

let card = NSRect(x: 172, y: 318, width: 600, height: 452)

// 뒤 사진: 살짝 기울어진 반투명 카드
func drawBack(_ ctx: CGContext) {
    ctx.saveGState()
    ctx.translateBy(x: card.midX, y: card.midY); ctx.rotate(by: 0.15); ctx.translateBy(x: -card.midX, y: -card.midY)
    rgb(1, 1, 1, 0.55).setFill()
    NSBezierPath(roundedRect: card.offsetBy(dx: 26, dy: 34), xRadius: 64, yRadius: 64).fill()
    ctx.restoreGState()
}

// 앞 사진: 흰 테두리 안에 작은 풍경
func drawPhoto(_ ctx: CGContext) {
    NSColor.white.setFill()
    NSBezierPath(roundedRect: card, xRadius: 64, yRadius: 64).fill()
    let inner = card.insetBy(dx: 34, dy: 34)
    ctx.saveGState()
    NSBezierPath(roundedRect: inner, xRadius: 34, yRadius: 34).addClip()
    NSGradient(colors: [rgb(1.0, 0.86, 0.55), rgb(1.0, 0.62, 0.42), rgb(0.93, 0.42, 0.52)])!.draw(in: inner, angle: 90)
    // 해
    rgb(1, 0.97, 0.80).setFill()
    NSBezierPath(ovalIn: NSRect(x: 560, y: 560, width: 96, height: 96)).fill()
    // 먼 산, 가까운 산
    func hill(_ pts: [NSPoint], _ color: NSColor) {
        let p = NSBezierPath(); p.move(to: NSPoint(x: inner.minX, y: inner.minY))
        p.line(to: pts[0])
        for i in stride(from: 1, to: pts.count, by: 3) { p.curve(to: pts[i + 2], controlPoint1: pts[i], controlPoint2: pts[i + 1]) }
        p.line(to: NSPoint(x: inner.maxX, y: inner.minY)); p.close()
        color.setFill(); p.fill()
    }
    hill([NSPoint(x: 206, y: 470), NSPoint(x: 300, y: 620), NSPoint(x: 360, y: 640), NSPoint(x: 440, y: 520),
          NSPoint(x: 520, y: 440), NSPoint(x: 620, y: 500), NSPoint(x: 738, y: 560)], rgb(0.48, 0.30, 0.62))
    hill([NSPoint(x: 206, y: 400), NSPoint(x: 330, y: 500), NSPoint(x: 420, y: 500), NSPoint(x: 520, y: 430),
          NSPoint(x: 600, y: 380), NSPoint(x: 680, y: 400), NSPoint(x: 738, y: 450)], rgb(0.24, 0.20, 0.48))
    ctx.restoreGState()
}

// 시계: 흰 문자판, 검은 시침·분침, 주황 초침 (시계 앱 느낌)
func drawClock(_ ctx: CGContext) {
    let c = NSPoint(x: 716, y: 318), r: CGFloat = 178
    NSGradient(colors: [rgb(1, 1, 1), rgb(0.90, 0.92, 0.95)])!
        .draw(in: NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)), angle: -90)
    // 눈금 12개
    for i in 0..<12 {
        let a = CGFloat(i) * .pi / 6, long = i % 3 == 0
        let p = NSBezierPath()
        p.move(to: NSPoint(x: c.x + cos(a) * (r - 22), y: c.y + sin(a) * (r - 22)))
        p.line(to: NSPoint(x: c.x + cos(a) * (r - (long ? 50 : 38)), y: c.y + sin(a) * (r - (long ? 50 : 38))))
        p.lineWidth = long ? 12 : 7; p.lineCapStyle = .round
        rgb(0.16, 0.17, 0.20, long ? 0.9 : 0.45).setStroke(); p.stroke()
    }
    func hand(_ angleDeg: CGFloat, _ len: CGFloat, _ width: CGFloat, _ color: NSColor, tail: CGFloat = 0) {
        let a = (90 - angleDeg) * .pi / 180
        let p = NSBezierPath()
        p.move(to: NSPoint(x: c.x - cos(a) * tail, y: c.y - sin(a) * tail))
        p.line(to: NSPoint(x: c.x + cos(a) * len, y: c.y + sin(a) * len))
        p.lineWidth = width; p.lineCapStyle = .round
        color.setStroke(); p.stroke()
    }
    let ink = rgb(0.13, 0.14, 0.17)
    hand(305, 82, 24, ink)        // 시침 (10시쯤)
    hand(60, 122, 18, ink)        // 분침 (10분)
    let orange = rgb(1.0, 0.58, 0.0)
    hand(200, 132, 7, orange, tail: 30)
    orange.setFill(); NSBezierPath(ovalIn: NSRect(x: c.x - 15, y: c.y - 15, width: 30, height: 30)).fill()
    NSColor.white.setFill(); NSBezierPath(ovalIn: NSRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10)).fill()
}

if mode == "layers" {
    save(render(drawBack), outPath + "/back.png")
    save(render(drawPhoto), outPath + "/photo.png")
    save(render(drawClock), outPath + "/clock.png")
} else {
    save(render { ctx in
        let rect = NSRect(x: 100, y: 100, width: 824, height: 824)
        NSGradient(colors: [bgBottom, bgTop])!.draw(in: NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185), angle: 90)
        ctx.translateBy(x: 100, y: 100); ctx.scaleBy(x: 824 / size, y: 824 / size)
        drawBack(ctx)
        for d in [drawPhoto, drawClock] {
            ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 30, color: NSColor.black.withAlphaComponent(0.28).cgColor)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil); d(ctx); ctx.endTransparencyLayer()
        }
    }, outPath)
}
