// Generates the ClipKeep DMG background (Lagoon Light, option A):
// cream canvas, teal Layered-K mark, slogan, drag arrow, Gatekeeper note.
// Usage: swift packaging/make-background.swift <output.png> [version]
// Drawn at 2x for a 660x480pt Finder window (1320x960 px).
import AppKit

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "background.png"
let version = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : ""

let W: CGFloat = 1320, H: CGFloat = 960
let img = NSImage(size: NSSize(width: W, height: H))
img.lockFocus()
guard let ctx = NSGraphicsContext.current?.cgContext else { exit(1) }

// Lagoon Light palette
let cream = NSColor(calibratedRed: 0.976, green: 0.961, blue: 0.918, alpha: 1)   // #F9F5EA
let teal = NSColor(calibratedRed: 0.220, green: 0.478, blue: 0.435, alpha: 1)    // #387A6F
let tealSoft = NSColor(calibratedRed: 0.220, green: 0.478, blue: 0.435, alpha: 0.14)
let mustard = NSColor(calibratedRed: 0.914, green: 0.631, blue: 0.231, alpha: 1) // #E9A13B
let ink = NSColor(calibratedRed: 0.110, green: 0.180, blue: 0.165, alpha: 1)
let muted = NSColor(calibratedRed: 0.110, green: 0.180, blue: 0.165, alpha: 0.62)

cream.setFill()
NSRect(x: 0, y: 0, width: W, height: H).fill()

// Soft teal wash across the top
tealSoft.setFill()
NSRect(x: 0, y: H - 300, width: W, height: 300).fill()
// Mustard hairline under the wash
mustard.setFill()
NSRect(x: 0, y: H - 306, width: W, height: 6).fill()

func drawCentered(_ text: String, y: CGFloat, font: NSFont, color: NSColor) {
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    let size = (text as NSString).size(withAttributes: attrs)
    (text as NSString).draw(at: NSPoint(x: (W - size.width) / 2, y: y), withAttributes: attrs)
}

// Layered-K mark: offset rounded squares + white K
func roundedSquare(_ rect: NSRect, radius: CGFloat, color: NSColor) {
    color.setFill()
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
}
let mark: CGFloat = 150
let mx = W / 2 - mark / 2, my = H - 262
roundedSquare(NSRect(x: mx + 22, y: my - 22, width: mark, height: mark), radius: 36,
              color: NSColor(calibratedRed: 0.220, green: 0.478, blue: 0.435, alpha: 0.35))
roundedSquare(NSRect(x: mx, y: my, width: mark, height: mark), radius: 36, color: teal)
let kAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 104, weight: .bold),
    .foregroundColor: NSColor.white,
]
let kSize = ("K" as NSString).size(withAttributes: kAttrs)
("K" as NSString).draw(at: NSPoint(x: mx + (mark - kSize.width) / 2,
                                   y: my + (mark - kSize.height) / 2 + 4), withAttributes: kAttrs)

drawCentered("ClipKeep" + (version.isEmpty ? "" : "  \(version)"),
             y: H - 372, font: .systemFont(ofSize: 56, weight: .bold), color: ink)
drawCentered("Everything you copy, kept.",
             y: H - 430, font: .systemFont(ofSize: 34, weight: .regular), color: teal)

// Drag arrow between the two icon slots (icons sit at y=250pt in window coords,
// i.e. centre ~340px from bottom in this 2x image; arrow drawn between them).
let arrowY: CGFloat = 410
ctx.setStrokeColor(teal.cgColor)
ctx.setLineWidth(10)
ctx.setLineCap(.round)
ctx.move(to: CGPoint(x: 520, y: arrowY))
ctx.addLine(to: CGPoint(x: 770, y: arrowY))
ctx.strokePath()
ctx.setFillColor(teal.cgColor)
ctx.move(to: CGPoint(x: 812, y: arrowY))
ctx.addLine(to: CGPoint(x: 756, y: arrowY + 30))
ctx.addLine(to: CGPoint(x: 756, y: arrowY - 30))
ctx.closePath()
ctx.fillPath()
drawCentered("Drag ClipKeep into Applications",
             y: 300, font: .systemFont(ofSize: 30, weight: .semibold), color: ink)

// Honest first-launch note + credit
drawCentered("First launch: right-click ClipKeep and choose Open (ad-hoc signed, not notarized).",
             y: 208, font: .systemFont(ofSize: 25, weight: .regular), color: muted)
drawCentered("by StarterDev",
             y: H - 472, font: .systemFont(ofSize: 25, weight: .semibold), color: muted)

img.unlockFocus()
guard let tiff = img.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
try! png.write(to: URL(fileURLWithPath: outPath))
print("Wrote \(outPath)")
