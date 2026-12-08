import AppKit
import Foundation

let iconset = URL(fileURLWithPath: ".build/AppIcon.iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
  for scale in [1, 2] {
    let pixels = size * scale
    let image = NSImage(size: NSSize(width: pixels, height: pixels))
    image.lockFocus()
    let context = NSGraphicsContext.current!.cgContext
    context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    let background = NSBezierPath(roundedRect: NSRect(x: 20, y: 20, width: 984, height: 984), xRadius: 220, yRadius: 220)
    NSGradient(
      starting: NSColor(calibratedRed: 0.05, green: 0.15, blue: 0.22, alpha: 1),
      ending: NSColor(calibratedRed: 0.04, green: 0.31, blue: 0.37, alpha: 1))!.draw(in: background, angle: 45)
    let center = NSPoint(x: 512, y: 512)
    for radius in [150.0, 280, 400] {
      let ring = NSBezierPath(ovalIn: NSRect(x: 512 - radius, y: 512 - radius, width: radius * 2, height: radius * 2))
      NSColor(calibratedRed: 0.27, green: 0.85, blue: 0.77, alpha: 0.3).setStroke()
      ring.lineWidth = 12
      ring.stroke()
    }
    let beam = NSBezierPath()
    beam.move(to: center)
    beam.line(to: NSPoint(x: 780, y: 780))
    NSColor(calibratedRed: 0.4, green: 1, blue: 0.85, alpha: 1).setStroke()
    beam.lineWidth = 24
    beam.lineCapStyle = .round
    beam.stroke()
    for point in [center, NSPoint(x: 332, y: 728), NSPoint(x: 725, y: 338)] {
      NSColor(calibratedRed: 0.65, green: 1, blue: 0.87, alpha: 1).setFill()
      NSBezierPath(ovalIn: NSRect(x: point.x - 28, y: point.y - 28, width: 56, height: 56)).fill()
    }
    image.unlockFocus()
    let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
    let suffix = scale == 2 ? "@2x" : ""
    try bitmap.representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
  }
}
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconset.path, "-o", ".build/AppIcon.icns"]
try process.run()
process.waitUntilExit()
guard process.terminationStatus == 0 else { exit(process.terminationStatus) }
