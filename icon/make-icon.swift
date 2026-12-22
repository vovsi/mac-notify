// Draws the app icon. Usage: swift icon/make-icon.swift icon/AppIcon.icns
import AppKit

let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ hex: Int, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: rgb, components: [CGFloat(hex >> 16 & 255) / 255, CGFloat(hex >> 8 & 255) / 255, CGFloat(hex & 255) / 255, a])!
}
func gradient(_ c: CGContext, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
    c.drawLinearGradient(CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: nil)!, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

/// All coordinates are for a 1024 x 1024 canvas, y goes up.
func draw(_ c: CGContext) {
    let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 186, cornerHeight: 186, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, 0.3))
    c.addPath(tile); c.setFillColor(color(0x3A6BF0)); c.fillPath()
    c.restoreGState()

    c.saveGState()
    c.addPath(tile); c.clip()
    gradient(c, [color(0x4CC9FF), color(0x3B7BFA), color(0x5B3FE0)], from: CGPoint(x: 260, y: 924), to: CGPoint(x: 764, y: 100))
    // Soft light from the top.
    c.drawRadialGradient(CGGradient(colorsSpace: rgb, colors: [color(0xFFFFFF, 0.32), color(0xFFFFFF, 0)] as CFArray, locations: nil)!,
                         startCenter: CGPoint(x: 400, y: 900), startRadius: 0, endCenter: CGPoint(x: 400, y: 900), endRadius: 560, options: [])
    c.restoreGState()

    let bell = CGMutablePath()
    bell.move(to: CGPoint(x: 292, y: 398))
    bell.addCurve(to: CGPoint(x: 360, y: 570), control1: CGPoint(x: 340, y: 440), control2: CGPoint(x: 360, y: 490))
    bell.addCurve(to: CGPoint(x: 512, y: 736), control1: CGPoint(x: 360, y: 670), control2: CGPoint(x: 424, y: 736))
    bell.addCurve(to: CGPoint(x: 664, y: 570), control1: CGPoint(x: 600, y: 736), control2: CGPoint(x: 664, y: 670))
    bell.addCurve(to: CGPoint(x: 732, y: 398), control1: CGPoint(x: 664, y: 490), control2: CGPoint(x: 684, y: 440))
    bell.closeSubpath()
    var shape = bell.union(bell.copy(strokingWithWidth: 44, lineCap: .round, lineJoin: .round, miterLimit: 10))
    shape = shape.union(CGPath(ellipseIn: CGRect(x: 472, y: 724, width: 80, height: 80), transform: nil))
    let clapper = CGMutablePath()
    clapper.addArc(center: CGPoint(x: 512, y: 344), radius: 72, startAngle: 0, endAngle: .pi, clockwise: true)
    clapper.closeSubpath()
    shape = shape.union(clapper)
    // Gap around the badge.
    let badge = CGPoint(x: 668, y: 676)
    func circle(_ r: CGFloat) -> CGPath { CGPath(ellipseIn: CGRect(x: badge.x - r, y: badge.y - r, width: 2 * r, height: 2 * r), transform: nil) }
    shape = shape.subtracting(circle(116))

    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -14), blur: 34, color: color(0x1B1464, 0.4))
    c.beginTransparencyLayer(auxiliaryInfo: nil)
    c.addPath(shape); c.clip()
    gradient(c, [color(0xFFFFFF), color(0xDDE8FF)], from: CGPoint(x: 512, y: 800), to: CGPoint(x: 512, y: 280))
    c.endTransparencyLayer()
    c.restoreGState()

    c.saveGState()
    c.addPath(circle(88)); c.clip()
    gradient(c, [color(0xFF8A5C), color(0xFF3B5C)], from: CGPoint(x: badge.x, y: badge.y + 88), to: CGPoint(x: badge.x, y: badge.y - 88))
    c.restoreGState()
}

func png(_ size: Int) -> Data {
    let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: rgb,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.interpolationQuality = .high
    c.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    draw(c)
    return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
}

let set = NSTemporaryDirectory() + "MacNotify-\(getpid()).iconset"
try FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
for s in [16, 32, 128, 256, 512] {
    try png(s).write(to: URL(fileURLWithPath: "\(set)/icon_\(s)x\(s).png"))
    try png(s * 2).write(to: URL(fileURLWithPath: "\(set)/icon_\(s)x\(s)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set, "-o", CommandLine.arguments[1]]
try p.run(); p.waitUntilExit()
try FileManager.default.removeItem(atPath: set)
exit(p.terminationStatus)
