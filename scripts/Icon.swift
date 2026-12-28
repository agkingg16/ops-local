import AppKit

// Render a resolution-independent local mark. No downloaded artwork or fonts.
let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for base in [16, 32, 128, 256, 512] {
  for scale in 1...2 {
    let side = base * scale
    let bitmap = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(side) / 1024, y: CGFloat(side) / 1024)
    let box = NSBezierPath(
      roundedRect: NSRect(x: 76, y: 76, width: 872, height: 872), xRadius: 195, yRadius: 195)
    NSGradient(
      starting: NSColor(srgbRed: 0.14, green: 0.10, blue: 0.42, alpha: 1),
      ending: NSColor(srgbRed: 0.27, green: 0.41, blue: 0.92, alpha: 1))!.draw(in: box, angle: 65)
    let signal = NSBezierPath()
    signal.lineWidth = 81
    signal.lineCapStyle = .round
    signal.lineJoinStyle = .round
    signal.move(to: NSPoint(x: 225, y: 462))
    for point in [(345, 462), (452, 709), (581, 313), (670, 542), (799, 542)] {
      signal.line(to: NSPoint(x: point.0, y: point.1))
    }
    NSColor(srgbRed: 0.58, green: 1, blue: 0.90, alpha: 1).setStroke()
    signal.stroke()
    NSGraphicsContext.restoreGraphicsState()
    let name = "icon_\(base)x\(base)" + (scale == 2 ? "@2x" : "") + ".png"
    try bitmap.representation(using: .png, properties: [:])!.write(
      to: folder.appendingPathComponent(name))
  }
}
