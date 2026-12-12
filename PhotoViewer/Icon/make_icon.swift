// 앱 아이콘 레이어 생성 (macOS 26 Icon Composer 형식 .icon 용)
//   swift Icon/make_icon.swift <Assets 폴더>
// 만들어지는 레이어 (1024×1024, 투명 배경, 캔버스 전체 = 아이콘 모양 전체)
//   cards.png : 뒤에 비스듬히 겹친 사진 두 장 (시스템 유리 효과를 받음)
//   photo.png : 앞의 사진 한 장 (노을 지는 산과 호수)
// 배경색은 Icon/AppIcon.icon/icon.json 의 fill 에서 정함
import AppKit

let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
let S: CGFloat = 1024

func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: r, green: g, blue: b, alpha: a)
}

func render(_ name: String, _ draw: (CGContext) -> Void) {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0,
                        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    draw(ctx)
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    try! rep.representation(using: .png, properties: [:])!.write(to: outDir.appendingPathComponent(name))
}

func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// 중심 기준으로 회전시킨 뒤 그림
func rotated(_ ctx: CGContext, _ deg: CGFloat, around c: CGPoint, _ body: () -> Void) {
    ctx.saveGState()
    ctx.translateBy(x: c.x, y: c.y)
    ctx.rotate(by: deg * .pi / 180)
    ctx.translateBy(x: -c.x, y: -c.y)
    body()
    ctx.restoreGState()
}

func linear(_ ctx: CGContext, _ colors: [CGColor], _ locs: [CGFloat], from a: CGPoint, to b: CGPoint) {
    let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: locs)!
    ctx.drawLinearGradient(g, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

// 사진 카드 크기 (가로 사진, 3:2 비슷하게)
let card = CGRect(x: 167, y: 247, width: 690, height: 530)
let center = CGPoint(x: card.midX, y: card.midY)
let border: CGFloat = 30
let cardRadius: CGFloat = 54

// MARK: 뒤 카드 두 장
render("cards.png") { ctx in
    for (deg, dx, dy, alpha) in [(CGFloat(-14), CGFloat(-26), CGFloat(18), CGFloat(0.55)), (9, 30, 30, 0.8)] {
        rotated(ctx, deg, around: CGPoint(x: center.x + dx, y: center.y + dy)) {
            let r = card.offsetBy(dx: dx, dy: dy)
            ctx.addPath(rounded(r, cardRadius))
            ctx.setFillColor(srgb(1, 1, 1, alpha))
            ctx.fillPath()
        }
    }
}

// MARK: 앞 사진
render("photo.png") { ctx in
    rotated(ctx, -3, around: center) {
        // 흰 테두리
        ctx.addPath(rounded(card, cardRadius))
        ctx.setFillColor(srgb(1, 1, 1))
        ctx.fillPath()

        let pic = card.insetBy(dx: border, dy: border)
        ctx.saveGState()
        ctx.addPath(rounded(pic, cardRadius - border + 6))
        ctx.clip()

        // 하늘: 위는 보라빛 파랑 → 아래는 복숭아빛 노을
        linear(ctx, [srgb(0.36, 0.42, 0.93), srgb(0.80, 0.52, 0.86), srgb(1.00, 0.66, 0.55), srgb(1.00, 0.84, 0.58)],
               [0, 0.45, 0.78, 1], from: CGPoint(x: 0, y: pic.maxY), to: CGPoint(x: 0, y: pic.minY + 150))

        // 해 (은은한 빛 + 원)
        let sun = CGPoint(x: pic.minX + pic.width * 0.66, y: pic.minY + 205)
        let glow = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                              colors: [srgb(1, 0.95, 0.75, 0.9), srgb(1, 0.85, 0.6, 0)] as CFArray, locations: [0, 1])!
        ctx.drawRadialGradient(glow, startCenter: sun, startRadius: 0, endCenter: sun, endRadius: 170, options: [])
        ctx.setFillColor(srgb(1.0, 0.97, 0.86))
        ctx.fillEllipse(in: CGRect(x: sun.x - 52, y: sun.y - 52, width: 104, height: 104))

        // 먼 산 (연한 보라)
        func ridge(_ pts: [(CGFloat, CGFloat)], _ top: CGColor, _ bottom: CGColor) {
            let p = CGMutablePath()
            p.move(to: CGPoint(x: pic.minX - 20, y: pic.minY - 20))
            for (x, y) in pts { p.addLine(to: CGPoint(x: pic.minX + x * (pic.width + 20) / 600, y: pic.minY + y)) }
            p.addLine(to: CGPoint(x: pic.maxX + 20, y: pic.minY - 20))
            p.closeSubpath()
            ctx.saveGState()
            ctx.addPath(p); ctx.clip()
            let maxY = pts.map { $0.1 }.max()!
            linear(ctx, [top, bottom], [0, 1], from: CGPoint(x: 0, y: pic.minY + maxY), to: CGPoint(x: 0, y: pic.minY))
            ctx.restoreGState()
        }
        ridge([(-20, 150), (70, 215), (150, 175), (250, 268), (330, 196), (420, 236), (520, 160), (600, 190)],
              srgb(0.62, 0.50, 0.86), srgb(0.55, 0.45, 0.80))
        // 가까운 산 (짙은 남색)
        ridge([(-20, 100), (110, 200), (190, 150), (300, 120), (400, 175), (480, 120), (600, 90)],
              srgb(0.25, 0.27, 0.62), srgb(0.17, 0.20, 0.48))
        // 호수 (하늘빛 반사)
        let lake = CGRect(x: pic.minX, y: pic.minY, width: pic.width, height: 70)
        ctx.saveGState()
        ctx.clip(to: lake)
        linear(ctx, [srgb(0.98, 0.72, 0.62), srgb(0.40, 0.42, 0.82)], [0, 1],
               from: CGPoint(x: 0, y: lake.maxY), to: CGPoint(x: 0, y: lake.minY))
        ctx.setFillColor(srgb(1, 0.95, 0.85, 0.7))
        for (w, y) in [(110.0, 50.0), (70.0, 32.0), (40.0, 16.0)] as [(CGFloat, CGFloat)] {
            ctx.fill(CGRect(x: sun.x - w / 2, y: lake.minY + y, width: w, height: 5))
        }
        ctx.restoreGState()
        ctx.restoreGState()
    }
}
print("레이어 생성: \(outDir.path)")
