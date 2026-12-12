import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
// LinkUp app icon v2 (concept A3, chosen by the human lead): green ringed planet, pink ring,
// green radar orbits behind; minimal glow. Original artwork, no third-party assets.
// Usage: swiftc -O tools/render_app_icon.swift -o /tmp/render && /tmp/render 1024 ios/LinkUp/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png
// Android uses matching vectors in android/app/src/main/res/drawable/ic_launcher_*.xml.
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
func c(_ h: UInt32, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: CGFloat((h>>16)&255)/255, green: CGFloat((h>>8)&255)/255, blue: CGFloat(h&255)/255, alpha: a) }
let G: UInt32 = 0x00FF00, P: UInt32 = 0xFF4FD8, BG: UInt32 = 0x050605
func circle(_ x: CGContext, _ p: CGPoint, _ r: CGFloat, fill: CGColor) { x.setFillColor(fill); x.fillEllipse(in: CGRect(x: p.x-r, y: p.y-r, width: 2*r, height: 2*r)) }
func ring(_ x: CGContext, _ p: CGPoint, _ r: CGFloat, _ w: CGFloat, _ col: CGColor) { x.setStrokeColor(col); x.setLineWidth(w); x.strokeEllipse(in: CGRect(x: p.x-r, y: p.y-r, width: 2*r, height: 2*r)) }
func softGlow(_ x: CGContext, _ col: UInt32, _ a: CGFloat, _ p: CGPoint, _ r: CGFloat) {
  let g = CGGradient(colorsSpace: cs, colors: [c(col,a), c(col,0)] as CFArray, locations: [0,1])!
  x.drawRadialGradient(g, startCenter: p, startRadius: 0, endCenter: p, endRadius: r, options: [])
}
// Tilted ellipse ring split in back/front halves around a planet.
func planetWithRing(_ x: CGContext, center: CGPoint, r: CGFloat, planet: UInt32, ringCol: UInt32, tilt: CGFloat, rx: CGFloat, ry: CGFloat, w: CGFloat, stripes: Bool) {
  func ringPath(_ start: CGFloat, _ end: CGFloat) {
    x.saveGState(); x.translateBy(x: center.x, y: center.y); x.rotate(by: tilt); x.scaleBy(x: 1, y: ry/rx)
    x.addArc(center: .zero, radius: rx, startAngle: start, endAngle: end, clockwise: false)
    x.restoreGState()
  }
  x.setLineCap(.round); x.setStrokeColor(c(ringCol)); x.setLineWidth(w)
  ringPath(.pi, 2 * .pi); x.strokePath()                       // back half (top)
  circle(x, center, r, fill: c(planet))
  if stripes {                                                  // simple flat bands
    x.saveGState(); x.addEllipse(in: CGRect(x: center.x-r, y: center.y-r, width: 2*r, height: 2*r)); x.clip()
    x.setFillColor(c(0x000000, 0.22))
    for k in [-0.45, 0.05, 0.5] as [CGFloat] { x.fill(CGRect(x: center.x-r, y: center.y + k*r, width: 2*r, height: r*0.16)) }
    x.restoreGState()
  }
  x.setStrokeColor(c(ringCol)); x.setLineWidth(w)
  ringPath(0, .pi); x.strokePath()                              // front half (bottom)
}
func ellipseStroke(_ x: CGContext, _ p: CGPoint, _ rx: CGFloat, _ ry: CGFloat, _ tilt: CGFloat, _ w: CGFloat, _ col: CGColor, _ a0: CGFloat = 0, _ a1: CGFloat = 2 * .pi) {
  x.saveGState(); x.translateBy(x: p.x, y: p.y); x.rotate(by: tilt); x.scaleBy(x: 1, y: ry/rx)
  x.addArc(center: .zero, radius: rx, startAngle: a0, endAngle: a1, clockwise: false); x.restoreGState()
  x.setStrokeColor(col); x.setLineWidth(w); x.setLineCap(.round); x.strokePath()
}
func bands(_ x: CGContext, _ p: CGPoint, _ r: CGFloat) {
  x.saveGState(); x.addEllipse(in: CGRect(x: p.x-r, y: p.y-r, width: 2*r, height: 2*r)); x.clip()
  x.setFillColor(c(0x000000, 0.20)); for k in [-0.45, 0.05, 0.5] as [CGFloat] { x.fill(CGRect(x: p.x-r, y: p.y + k*r, width: 2*r, height: r*0.16)) }
  x.restoreGState()
}
func saturn(_ x: CGContext, _ p: CGPoint, _ r: CGFloat, _ planet: UInt32, _ ringC: UInt32, _ tilt: CGFloat, _ rx: CGFloat, _ ry: CGFloat, _ w: CGFloat, stripes: Bool) {
  ellipseStroke(x, p, rx, ry, tilt, w, c(ringC), .pi, 2 * .pi)
  circle(x, p, r, fill: c(planet)); if stripes { bands(x, p, r) }
  ellipseStroke(x, p, rx, ry, tilt, w, c(ringC), 0, .pi)
}
func ringPoint(_ p: CGPoint, _ rx: CGFloat, _ ry: CGFloat, _ tilt: CGFloat, _ a: CGFloat) -> CGPoint {
  let ex = rx * cos(a), ey = ry * sin(a)
  return CGPoint(x: p.x + ex*cos(tilt) - ey*sin(tilt), y: p.y + ex*sin(tilt) + ey*cos(tilt))
}
func peer(_ x: CGContext, _ p: CGPoint, _ r: CGFloat, _ col: UInt32) { circle(x, p, r, fill: c(col)); circle(x, p, r*0.42, fill: c(BG)) }
func draw(_ concept: Int, _ x: CGContext) {
  x.setFillColor(c(BG)); x.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
  let mid = CGPoint(x: 512, y: 512)
  switch concept {
  case 21: // A1: A clean, no bands, ring peers
    saturn(x, mid, 250, G, P, -0.38, 440, 120, 44, stripes: false)
    peer(x, ringPoint(mid, 440, 120, -0.38, .pi*0.92), 54, P); peer(x, ringPoint(mid, 440, 120, -0.38, -0.12), 54, P)
  case 22: // A2: swapped colours, pink planet green ring
    saturn(x, mid, 250, P, G, -0.38, 440, 120, 44, stripes: true)
    peer(x, ringPoint(mid, 440, 120, -0.38, .pi*0.92), 54, G); peer(x, ringPoint(mid, 440, 120, -0.38, -0.12), 54, G)
  case 23: // A3: A + B's radar orbits behind
    ellipseStroke(x, mid, 470, 470, 0, 14, c(G, 0.35)); ellipseStroke(x, mid, 360, 360, 0, 14, c(G, 0.6))
    saturn(x, mid, 210, G, P, -0.38, 400, 105, 40, stripes: true)
  case 24: // A4: A with thinner ring + one bright pink moon
    saturn(x, CGPoint(x: 490, y: 540), 260, G, P, -0.3, 450, 100, 30, stripes: true)
    circle(x, CGPoint(x: 800, y: 230), 70, fill: c(P))
  case 25: // B1: B swapped, green planet pink orbits pink moons
    ellipseStroke(x, mid, 300, 300, 0, 18, c(P, 0.9)); ellipseStroke(x, mid, 400, 400, 0, 18, c(P, 0.45))
    circle(x, mid, 190, fill: c(G))
    circle(x, CGPoint(x: mid.x + 300*cos(-2.4), y: mid.y + 300*sin(-2.4)), 52, fill: c(P))
    circle(x, CGPoint(x: mid.x + 400*cos(0.55), y: mid.y + 400*sin(0.55)), 52, fill: c(P))
  case 26: // B2: B with link line between the two satellites
    let s1 = CGPoint(x: mid.x + 300*cos(-2.4), y: mid.y + 300*sin(-2.4)), s2 = CGPoint(x: mid.x + 400*cos(0.55), y: mid.y + 400*sin(0.55))
    ellipseStroke(x, mid, 300, 300, 0, 16, c(G, 0.85)); ellipseStroke(x, mid, 400, 400, 0, 16, c(G, 0.45))
    x.setStrokeColor(c(0xFFFFFF, 0.9)); x.setLineWidth(18); x.setLineCap(.round); x.move(to: s1); x.addLine(to: s2); x.strokePath()
    circle(x, mid, 190, fill: c(P)); circle(x, s1, 50, fill: c(G)); circle(x, s2, 50, fill: c(G))
  case 27: // B3: tilted 3D orbits around pink planet
    ellipseStroke(x, mid, 430, 150, -0.5, 18, c(G, 0.5), .pi, 2 * .pi); ellipseStroke(x, mid, 430, 150, 0.5, 18, c(G), .pi, 2 * .pi)
    circle(x, mid, 200, fill: c(P))
    ellipseStroke(x, mid, 430, 150, -0.5, 18, c(G, 0.5), 0, .pi); ellipseStroke(x, mid, 430, 150, 0.5, 18, c(G), 0, .pi)
    circle(x, ringPoint(mid, 430, 150, 0.5, 0.35), 50, fill: c(G)); circle(x, ringPoint(mid, 430, 150, -0.5, 2.6), 44, fill: c(G))
  default: // B4: pink saturn + outer green radar ring with one green dot
    ellipseStroke(x, mid, 450, 450, 0, 16, c(G, 0.8))
    saturn(x, mid, 200, P, G, -0.38, 360, 95, 34, stripes: false)
    circle(x, CGPoint(x: mid.x + 450*cos(-0.75), y: mid.y + 450*sin(-0.75)), 52, fill: c(G))
  }
}
func makeCtx(_ w: Int, _ h: Int) -> CGContext { CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)! }
func save(_ img: CGImage, _ path: String) { let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!; CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d) }
let size = Int(CommandLine.arguments[1])!, outPath = CommandLine.arguments[2]
let big = makeCtx(1024, 1024); big.translateBy(x: 0, y: 1024); big.scaleBy(x: 1, y: -1); draw(23, big)
let small = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
small.interpolationQuality = .high; small.draw(big.makeImage()!, in: CGRect(x: 0, y: 0, width: size, height: size))
save(small.makeImage()!, outPath)
