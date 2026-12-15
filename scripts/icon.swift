// Draws the app icon: a two-tone smiling file manager in rust. Usage: swift icon.swift out.iconset
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func draw(_ s: CGFloat) {
  func color(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
  }
  let box = NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8)
  let shape = NSBezierPath(roundedRect: box, xRadius: s * 0.18, yRadius: s * 0.18)
  NSGraphicsContext.current?.saveGraphicsState()
  let shadow = NSShadow()
  (shadow.shadowBlurRadius, shadow.shadowOffset, shadow.shadowColor) = (s * 0.02, NSSize(width: 0, height: -s * 0.01), .black.withAlphaComponent(0.35))
  shadow.set()
  color(0xE86A2C).setFill()
  shape.fill()
  NSGraphicsContext.current?.restoreGraphicsState()
  shape.addClip()
  NSGradient(starting: color(0xFFE3D0), ending: color(0xFFC39F))!.draw(in: box, angle: -90)
  // Left half, with a nose where the halves meet.
  let left = NSBezierPath()
  left.move(to: NSPoint(x: box.minX, y: box.minY))
  left.line(to: NSPoint(x: s * 0.535, y: box.minY))
  left.curve(to: NSPoint(x: s * 0.565, y: s * 0.43), controlPoint1: NSPoint(x: s * 0.545, y: s * 0.22), controlPoint2: NSPoint(x: s * 0.55, y: s * 0.33))
  left.line(to: NSPoint(x: s * 0.455, y: s * 0.43))
  left.curve(to: NSPoint(x: s * 0.535, y: box.maxY), controlPoint1: NSPoint(x: s * 0.455, y: s * 0.62), controlPoint2: NSPoint(x: s * 0.485, y: s * 0.78))
  left.line(to: NSPoint(x: box.minX, y: box.maxY))
  left.close()
  NSGradient(starting: color(0xF58B4C), ending: color(0xC74A12))!.draw(in: left, angle: -90)
  color(0x4A1A06).set()
  let face = NSBezierPath()
  face.lineWidth = s * 0.032
  face.lineCapStyle = .round
  for x in [0.315, 0.685] {
    face.move(to: NSPoint(x: s * x, y: s * 0.6))
    face.line(to: NSPoint(x: s * x, y: s * 0.68))
  }
  face.move(to: NSPoint(x: s * 0.25, y: s * 0.36))
  face.curve(to: NSPoint(x: s * 0.75, y: s * 0.36), controlPoint1: NSPoint(x: s * 0.37, y: s * 0.23), controlPoint2: NSPoint(x: s * 0.63, y: s * 0.23))
  face.stroke()
}

for points in [16, 32, 128, 256, 512] {
  for scale in [1, 2] {
    let px = points * scale
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(CGFloat(px))
    try rep.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent("icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
  }
}
