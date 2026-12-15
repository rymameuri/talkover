// Draws the 1024×1024 Talkover app icon: a screen with a record dot and sound waves on both sides
// (your voice + computer audio). Run: swift make_icon.swift out.png
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"

let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: a)
}

// macOS icon grid: 824pt rounded square centered in the 1024 canvas.
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil)

// Soft drop shadow under the tile.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, 0.35))
ctx.addPath(tilePath)
ctx.setFillColor(color(0x15162A))
ctx.fillPath()
ctx.restoreGState()

// Tile background gradient.
ctx.saveGState()
ctx.addPath(tilePath)
ctx.clip()
let bg = CGGradient(colorsSpace: cs, colors: [color(0x3B3F66), color(0x1B1C33), color(0x101122)] as CFArray,
                    locations: [0, 0.55, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
// Gentle red glow behind the record dot.
let glow = CGGradient(colorsSpace: cs, colors: [color(0xFF3B4A, 0.38), color(0xFF3B4A, 0)] as CFArray,
                      locations: [0, 1])!
let center = CGPoint(x: 512, y: 560)
ctx.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: 330, options: [])
ctx.restoreGState()

// Screen outline + stand.
let screen = CGRect(x: 512 - 290, y: 560 - 200, width: 580, height: 400)
ctx.setStrokeColor(color(0xEDEDF4))
ctx.setLineWidth(26)
ctx.addPath(CGPath(roundedRect: screen, cornerWidth: 56, cornerHeight: 56, transform: nil))
ctx.strokePath()

ctx.setFillColor(color(0xEDEDF4))
ctx.fill(CGRect(x: 512 - 22, y: screen.minY - 78, width: 44, height: 78))
ctx.addPath(CGPath(roundedRect: CGRect(x: 512 - 130, y: screen.minY - 104, width: 260, height: 36),
                   cornerWidth: 18, cornerHeight: 18, transform: nil))
ctx.fillPath()

// Record dot.
ctx.saveGState()
let dotR: CGFloat = 74
ctx.setShadow(offset: .zero, blur: 40, color: color(0xFF2D3A, 0.85))
ctx.addEllipse(in: CGRect(x: center.x - dotR, y: center.y - dotR, width: dotR * 2, height: dotR * 2))
ctx.setFillColor(color(0xFF3B47))
ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addEllipse(in: CGRect(x: center.x - dotR, y: center.y - dotR, width: dotR * 2, height: dotR * 2))
ctx.clip()
let dotShade = CGGradient(colorsSpace: cs, colors: [color(0xFF7A80), color(0xE01E2C)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(dotShade, start: CGPoint(x: center.x, y: center.y + dotR), end: CGPoint(x: center.x, y: center.y - dotR), options: [])
ctx.restoreGState()

// Sound waves on both sides.
ctx.setLineCap(.round)
ctx.setStrokeColor(color(0xFFFFFF, 0.9))
for (i, radius) in [CGFloat(122), 178].enumerated() {
    ctx.setLineWidth(i == 0 ? 22 : 20)
    ctx.setAlpha(i == 0 ? 0.95 : 0.6)
    let spread = CGFloat.pi * 0.2
    // right
    ctx.addArc(center: center, radius: radius, startAngle: -spread, endAngle: spread, clockwise: false)
    ctx.strokePath()
    // left
    ctx.addArc(center: center, radius: radius, startAngle: .pi - spread, endAngle: .pi + spread, clockwise: false)
    ctx.strokePath()
}
ctx.setAlpha(1)

// Subtle top sheen on the tile.
ctx.saveGState()
ctx.addPath(tilePath)
ctx.clip()
let sheen = CGGradient(colorsSpace: cs, colors: [color(0xFFFFFF, 0.10), color(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(sheen, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 640), options: [])
ctx.restoreGState()

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
