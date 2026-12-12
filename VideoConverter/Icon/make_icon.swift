// 앱 아이콘 생성 (macOS 26 .icon 은 레이어 3장: 뒤 카드 / 영상 화면 / 축소 배지)
//   swift Icon/make_icon.swift layers <폴더>     : back.png, screen.png, badge.png (투명 배경)
//   swift Icon/make_icon.swift full   <출력.png> : 미리보기용 완성 아이콘
import AppKit

let mode = CommandLine.arguments[1]
let outPath = CommandLine.arguments[2]
let size: CGFloat = 1024

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }
// 배경 (위 → 아래, 같은 보라 계열의 밝고 어두운 톤) — Icon/AppIcon.icon/icon.json 의 fill 과 맞춰 주세요
let bgTop = rgb(0.74, 0.54, 1.00), bgBottom = rgb(0.42, 0.17, 0.84)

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

let card = NSRect(x: 162, y: 330, width: 620, height: 440)

// 뒤 카드: 살짝 기울어진 반투명 카드 (원본 영상)
func drawBack(_ ctx: CGContext) {
    ctx.saveGState()
    ctx.translateBy(x: card.midX, y: card.midY); ctx.rotate(by: 0.14); ctx.translateBy(x: -card.midX, y: -card.midY)
    rgb(1, 1, 1, 0.55).setFill()
    NSBezierPath(roundedRect: card.offsetBy(dx: 26, dy: 34), xRadius: 70, yRadius: 70).fill()
    ctx.restoreGState()
}

// 영상 화면: 흰 테두리 안에 어두운 화면, 재생 버튼, 진행 막대
func drawScreen(_ ctx: CGContext) {
    NSColor.white.setFill()
    NSBezierPath(roundedRect: card, xRadius: 70, yRadius: 70).fill()
    let inner = card.insetBy(dx: 32, dy: 32)
    ctx.saveGState()
    NSBezierPath(roundedRect: inner, xRadius: 40, yRadius: 40).addClip()
    NSGradient(colors: [rgb(0.13, 0.11, 0.27), rgb(0.33, 0.20, 0.55)])!.draw(in: inner, angle: 60)
    // 은은한 빛
    NSGradient(colors: [rgb(1, 0.55, 0.75, 0.38), rgb(1, 0.55, 0.75, 0)])!
        .draw(in: NSBezierPath(ovalIn: NSRect(x: inner.maxX - 360, y: inner.maxY - 300, width: 480, height: 480)),
              relativeCenterPosition: .zero)
    ctx.restoreGState()

    // 재생 버튼
    let cx = inner.midX + 10, cy = inner.midY + 22
    let tri = NSBezierPath()
    tri.move(to: NSPoint(x: cx - 50, y: cy - 74))
    tri.line(to: NSPoint(x: cx - 50, y: cy + 74))
    tri.line(to: NSPoint(x: cx + 76, y: cy))
    tri.close()
    tri.lineJoinStyle = .round; tri.lineWidth = 34
    NSColor.white.set(); tri.fill(); tri.stroke()

    // 진행 막대
    let bar = NSRect(x: inner.minX + 44, y: inner.minY + 40, width: inner.width - 88, height: 16)
    rgb(1, 1, 1, 0.28).setFill()
    NSBezierPath(roundedRect: bar, xRadius: 8, yRadius: 8).fill()
    rgb(1.0, 0.45, 0.62).setFill()
    NSBezierPath(roundedRect: NSRect(x: bar.minX, y: bar.minY, width: bar.width * 0.42, height: bar.height), xRadius: 8, yRadius: 8).fill()
}

// 축소 배지: 흰 원 안에 서로 마주 보는 화살표 (크기를 줄인다는 뜻)
func drawBadge(_ ctx: CGContext) {
    let c = NSPoint(x: 722, y: 322), r: CGFloat = 172
    NSGradient(colors: [rgb(1, 1, 1), rgb(0.91, 0.90, 0.96)])!
        .draw(in: NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)), angle: -90)
    let ink = rgb(0.46, 0.20, 0.86)
    // 바깥 모서리에서 가운데를 향하는 화살표 두 개 (오른쪽 위 ↙, 왼쪽 아래 ↗)
    func arrow(_ dir: CGFloat) {
        let far: CGFloat = 96, near: CGFloat = 26, head: CGFloat = 62
        let tip = NSPoint(x: c.x + dir * near, y: c.y + dir * near)
        let p = NSBezierPath()
        p.move(to: NSPoint(x: c.x + dir * far, y: c.y + dir * far))
        p.line(to: tip)
        p.move(to: NSPoint(x: tip.x + dir * head, y: tip.y))
        p.line(to: tip)
        p.line(to: NSPoint(x: tip.x, y: tip.y + dir * head))
        p.lineWidth = 26; p.lineCapStyle = .round; p.lineJoinStyle = .round
        ink.setStroke(); p.stroke()
    }
    arrow(1); arrow(-1)
}

if mode == "layers" {
    save(render(drawBack), outPath + "/back.png")
    save(render(drawScreen), outPath + "/screen.png")
    save(render(drawBadge), outPath + "/badge.png")
} else {
    save(render { ctx in
        let rect = NSRect(x: 100, y: 100, width: 824, height: 824)
        NSGradient(colors: [bgBottom, bgTop])!.draw(in: NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185), angle: 90)
        ctx.translateBy(x: 100, y: 100); ctx.scaleBy(x: 824 / size, y: 824 / size)
        drawBack(ctx)
        for d in [drawScreen, drawBadge] {
            ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 30, color: NSColor.black.withAlphaComponent(0.28).cgColor)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil); d(ctx); ctx.endTransparencyLayer()
        }
    }, outPath)
}
