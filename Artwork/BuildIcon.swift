import AppKit

let folder = URL(fileURLWithPath: ".build/AppIcon.iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
let logo = NSImage(contentsOfFile: "Artwork/Logo.svg")!

func render(_ pixels: Int, inset: Bool, to url: URL) throws {
  let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
    bytesPerRow: 0, bitsPerPixel: 0)!
  NSGraphicsContext.saveGraphicsState()
  let graphics = NSGraphicsContext(bitmapImageRep: bitmap)!
  NSGraphicsContext.current = graphics
  graphics.imageInterpolation = .high
  let scale = CGFloat(pixels) / 1024
  graphics.cgContext.scaleBy(x: scale, y: scale)
  let bounds = NSRect(x: 0, y: 0, width: 1024, height: 1024)
  let tile = inset ? bounds.insetBy(dx: 100, dy: 100) : bounds
  if inset {
    let mask = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
    graphics.cgContext.saveGState()
    graphics.cgContext.setShadow(offset: CGSize(width: 0, height: -10), blur: 24,
      color: NSColor.black.withAlphaComponent(0.3).cgColor)
    NSColor.black.setFill()
    mask.fill()
    graphics.cgContext.restoreGState()
    mask.addClip()
  }
  logo.draw(in: tile)
  NSGraphicsContext.restoreGraphicsState()
  try bitmap.representation(using: .png, properties: [:])!.write(to: url)
}

try render(1024, inset: false, to: URL(fileURLWithPath: ".build/Logo.png"))
for size in [16, 32, 128, 256, 512] {
  for scale in [1, 2] {
    let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
    try render(size * scale, inset: true, to: folder.appendingPathComponent(name))
  }
}
