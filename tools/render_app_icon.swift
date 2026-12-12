import Foundation
// Usage: swiftc -O tools/render_app_icon.swift -o /tmp/render && /tmp/render 1024 ios/LinkUp/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png
// Android uses hand-matched vectors in android/app/src/main/res/drawable/ic_launcher_*.xml (same geometry, scaled to the 66dp safe zone).
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// LinkUp app icon — original artwork (radar rings + mesh link between peers).
// Palette from docs/design/tokens.md: black canvas, neon green, violet, coral.
func rgb(_ h: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((h >> 16) & 0xFF)/255, green: CGFloat((h >> 8) & 0xFF)/255, blue: CGFloat(h & 0xFF)/255, alpha: a)
}
let args = CommandLine.arguments
let size = Int(args[1])!
let out = args[2]
let mono = args.count > 3 && args[3] == "mono"
let s = CGFloat(size) / 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
ctx.translateBy(x: 0, y: CGFloat(size)); ctx.scaleBy(x: s, y: -s)   // 1024 top-left space

// Canvas
ctx.setFillColor(rgb(0x000000)); ctx.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
func glow(_ c: UInt32, _ a: CGFloat, _ p: CGPoint, _ r: CGFloat) {
    let g = CGGradient(colorsSpace: cs, colors: [rgb(c, a), rgb(c, 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(g, startCenter: p, startRadius: 0, endCenter: p, endRadius: r, options: [])
}
if !mono {
    glow(0xDF0BF6, 0.30, CGPoint(x: 860, y: 180), 620)
    glow(0x00FF00, 0.20, CGPoint(x: 170, y: 900), 560)
}
let center = CGPoint(x: 512, y: 540)
// Radar rings
for (r, a) in [(150.0, 0.55), (265.0, 0.32), (380.0, 0.16)] as [(CGFloat, CGFloat)] {
    ctx.setStrokeColor(rgb(0x00FF00, a)); ctx.setLineWidth(12)
    ctx.strokeEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: 2*r, height: 2*r))
}
// Sweep wedge
ctx.saveGState()
ctx.move(to: center)
ctx.addArc(center: center, radius: 380, startAngle: -.pi/2, endAngle: -.pi/2 + 0.9, clockwise: false)
ctx.closePath(); ctx.clip()
let sweep = CGGradient(colorsSpace: cs, colors: [rgb(0x00FF00, 0.38), rgb(0x00FF00, 0.0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(sweep, startCenter: center, startRadius: 0, endCenter: center, endRadius: 380, options: [])
ctx.restoreGState()

// Mesh: green (me) -> violet (friend) -> coral (relay)
let me = CGPoint(x: 372, y: 650), friend = CGPoint(x: 668, y: 392), relay = CGPoint(x: 712, y: 712)
ctx.setLineCap(.round)
// relay link (thin)
ctx.setStrokeColor(rgb(0xFF6A60, 0.85)); ctx.setLineWidth(22)
ctx.move(to: friend); ctx.addLine(to: relay); ctx.strokePath()
// main link with gradient
ctx.saveGState()
ctx.setLineWidth(46); ctx.move(to: me); ctx.addLine(to: friend)
ctx.replacePathWithStrokedPath(); ctx.clip()
let lg = CGGradient(colorsSpace: cs, colors: [rgb(0x00FF00), rgb(0xE24CF8)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(lg, start: me, end: friend, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
ctx.restoreGState()
func node(_ p: CGPoint, _ r: CGFloat, _ c: UInt32) {
    glow(c, 0.45, p, r * 2.1)
    ctx.setFillColor(rgb(c)); ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2*r, height: 2*r))
    ctx.setFillColor(rgb(0x000000)); let i = r * 0.38
    ctx.fillEllipse(in: CGRect(x: p.x - i, y: p.y - i, width: 2*i, height: 2*i))
}
node(relay, 46, 0xFF6A60)
node(friend, 80, 0xE24CF8)
node(me, 92, 0x00FF00)

let img = ctx.makeImage()!
let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: out) as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, img, nil); CGImageDestinationFinalize(dest)
