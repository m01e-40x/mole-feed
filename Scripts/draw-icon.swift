import AppKit

// Draw a 1024×1024 app icon showing a mole in glasses peeking out of a mound above a buried article.
// Usage: xcrun swift draw-icon.swift out.png
let side = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
let ctx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
// Move the origin to the top left with y increasing downward.
ctx.translateBy(x: 0, y: 1024)
ctx.scaleBy(x: 1, y: -1)

func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
func rgb(_ hex: Int, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: a)
}
func gradient(_ colors: [CGColor]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: nil)!
}
// Fill the path with a linear gradient.
func fill(_ path: CGPath, _ top: CGColor, _ bottom: CGColor, from a: CGPoint, to b: CGPoint) {
    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    ctx.drawLinearGradient(gradient([top, bottom]), start: a, end: b,
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}
func fill(_ path: CGPath, _ color: CGColor) { ctx.addPath(path); ctx.setFillColor(color); ctx.fillPath() }
func oval(_ x: CGFloat, _ y: CGFloat, _ rx: CGFloat, _ ry: CGFloat) -> CGPath {
    CGPath(ellipseIn: CGRect(x: x - rx, y: y - ry, width: rx * 2, height: ry * 2), transform: nil)
}
func bar(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil)
}

// Clip to a rounded rectangle and composite as one layer to prevent color bleed at the edges.
ctx.addPath(bar(100, 100, 824, 824, 186)); ctx.clip()
ctx.beginTransparencyLayer(auxiliaryInfo: nil)

// Sky
fill(CGPath(rect: CGRect(x: 90, y: 90, width: 844, height: 844), transform: nil),
     rgb(0x56CC78), rgb(0x27A747), from: p(512, 100), to: p(512, 680))

let cream = rgb(0xFFF4E0)

// The mole faces right, with a rounded back, a long snout, and its lower body underground.
let body = CGMutablePath()
body.move(to: p(150, 800))
body.addCurve(to: p(424, 208), control1: p(142, 470), control2: p(226, 212))
body.addCurve(to: p(812, 346), control1: p(604, 204), control2: p(680, 352))
body.addCurve(to: p(878, 390), control1: p(852, 344), control2: p(880, 358))
body.addCurve(to: p(806, 456), control1: p(876, 428), control2: p(846, 450))
body.addCurve(to: p(596, 800), control1: p(660, 478), control2: p(580, 560))
body.closeSubpath()
fill(body, rgb(0x62557C), rgb(0x2B2240), from: p(420, 208), to: p(480, 660))

// Follow the contour of the snout so the nose blends into it.
let tip = CGMutablePath()
tip.move(to: p(812, 300))
tip.addQuadCurve(to: p(816, 500), control: p(772, 396))
tip.addLine(to: p(920, 500)); tip.addLine(to: p(920, 300)); tip.closeSubpath()
fill(body.intersection(tip), rgb(0xFFB5AA), rgb(0xEF6C6C), from: p(824, 350), to: p(836, 456))

// Draw the arms of the glasses behind the ears and the eyes inside the lenses.
let arm = CGMutablePath()
arm.move(to: p(470, 366)); arm.addQuadCurve(to: p(304, 374), control: p(380, 346))
ctx.addPath(arm); ctx.setStrokeColor(cream); ctx.setLineWidth(28); ctx.setLineCap(.round); ctx.strokePath()
fill(oval(296, 384, 27, 36), rgb(0x6F6189))
fill(oval(548, 374, 110, 110), cream)
fill(oval(548, 374, 78, 78), rgb(0xE9E2F6))
fill(oval(568, 383, 45, 48), rgb(0x1B1328))
fill(oval(586, 363, 15, 15), rgb(0xFFFFFF))

// Give each layer of soil a curved top edge. Deeper layers are flatter and darker.
func soil(_ edge: CGFloat, _ crest: CGFloat, _ top: Int, _ bottom: Int) {
    let path = CGMutablePath()
    path.move(to: p(60, edge))
    path.addCurve(to: p(490, crest), control1: p(210, edge - 6), control2: p(300, crest))
    path.addCurve(to: p(964, edge), control1: p(690, crest), control2: p(800, edge - 6))
    path.addLine(to: p(964, 960)); path.addLine(to: p(60, 960)); path.closeSubpath()
    fill(path, rgb(top), rgb(bottom), from: p(512, crest), to: p(512, crest + 200))
}
soil(712, 628, 0x95593F, 0x7A4735)
soil(890, 868, 0x5F3629, 0x4B2A21)

// Draw the buried article with a thumbnail on the left and a headline and summary on the right.
fill(bar(220, 738, 132, 104, 26), rgb(0x3CC263))
fill(bar(384, 744, 420, 44, 22), cream)
fill(bar(384, 804, 280, 36, 18), rgb(0xE9BF96))

// Draw a broad, spade-shaped front paw with four closely spaced toes and pale claws.
func paw(_ x: CGFloat, _ y: CGFloat, _ angle: CGFloat) {
    var t = CGAffineTransform(translationX: x, y: y).rotated(by: angle)
    let palm = CGMutablePath()
    palm.move(to: p(-104, 30))
    palm.addCurve(to: p(0, -62), control1: p(-104, -30), control2: p(-60, -62))
    palm.addCurve(to: p(104, 30), control1: p(60, -62), control2: p(104, -30))
    palm.closeSubpath()
    var shape: CGPath = palm, claws: CGPath = CGMutablePath()
    for (dx, bottom) in [(-78.0, 58.0), (-27, 76), (27, 76), (78, 58)] {
        shape = shape.union(bar(dx - 27, 0, 54, bottom, 27))
        claws = claws.union(bar(dx - 12, bottom - 32, 24, 26, 12))
    }
    let outline = shape.copy(using: &t)!
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 18, color: rgb(0x2B1520, 0.35))
    fill(outline, rgb(0xEF6C6C))
    ctx.restoreGState()
    fill(outline, rgb(0xFFB5AA), rgb(0xEF6C6C), from: p(x, y - 60), to: p(x, y + 70))
    fill(claws.copy(using: &t)!, rgb(0xFFE3D6, 0.85))
}
paw(352, 616, 0.07)
paw(674, 618, -0.07)

ctx.endTransparencyLayer()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
