import AppKit
import CoreText

// Interpret the common time-of-day binding from its declared options. Never
// evaluate the script or register a wallpaper's font with the operating system.
struct SceneClock {
  let object: JSON
  let options: JSON
  let font: CGFont?

  static func recognizes(_ object: JSON) -> Bool {
    guard let text = object["text"] as? JSON, let script = text["script"] as? String,
      script.utf8.count <= 8192, let options = text["scriptproperties"] as? JSON,
      options["use24hFormat"] is Bool, options["showSeconds"] is Bool,
      (object["effects"] as? [JSON] ?? []).allSatisfy({ value($0["visible"]) as? Bool == false })
    else { return false }
    return script.contains("new Date(") && script.contains(".getHours(")
      && script.contains(".getMinutes(")
  }

  init?(_ object: JSON, assets: Assets) {
    guard Self.recognizes(object),
      let options = (object["text"] as? JSON)?["scriptproperties"] as? JSON
    else { return nil }
    self.object = object
    self.options = options
    if let path = object["font"] as? String, let data = try? assets.read(path, limit: 4 << 20),
      let provider = CGDataProvider(data: data as CFData)
    {
      font = CGFont(provider)
    } else {
      font = nil
    }
  }

  func string(_ date: Date, calendar: Calendar = .current) -> String {
    let time = calendar.dateComponents([.hour, .minute, .second], from: date)
    let hour = time.hour ?? 0
    let display = options["use24hFormat"] as? Bool == false ? (hour + 11) % 12 + 1 : hour
    var parts = [display, time.minute ?? 0]
    if options["showSeconds"] as? Bool == true { parts.append(time.second ?? 0) }
    let delimiter = String((options["delimiter"] as? String ?? ":").prefix(4))
    return parts.map { String(format: "%02d", $0) }.joined(separator: delimiter)
  }
}

@MainActor
final class ClockLayer {
  let layer = CAShapeLayer()
  private let clock: SceneClock
  var showsSeconds: Bool { clock.options["showSeconds"] as? Bool == true }
  private let font: CTFont
  private var last = ""

  init(_ clock: SceneClock, in root: CALayer, size: CGSize, scale: CGFloat) {
    self.clock = clock
    let obj = clock.object
    let origin = vector(obj["origin"], [size.width / 2, size.height / 2])
    let zoom = vector(obj["scale"], [1, 1])
    let point = number(obj["pointsize"], 32, 1...512)
    let dims = vector(obj["size"], [point * 5, point * 1.4])
    let padding = number(obj["padding"], 0, 0...512)
    let base =
      clock.font.map { CTFontCreateWithGraphicsFont($0, point, nil, nil) }
      ?? CTFontCreateWithName("HelveticaNeue-Bold" as CFString, point, nil)
    let height = max(1, dims[1] - padding)
    font = CTFontCreateCopyWithAttributes(
      base, min(1024, point * height / max(1, CTFontGetCapHeight(base))), nil, nil)
    let color = vector(obj["color"], [1, 1, 1])
    layer.fillColor = CGColor(
      red: color[0], green: color[1], blue: color[2], alpha: number(obj["alpha"], 1, 0...1))
    layer.position = CGPoint(
      x: root.bounds.midX + (origin[0] - size.width / 2) * scale,
      y: root.bounds.midY + (origin[1] - size.height / 2) * scale)
    layer.bounds.size = CGSize(
      width: min(4096, max(1, dims[0])), height: min(1024, height))
    layer.setAffineTransform(
      CGAffineTransform(rotationAngle: vector(obj["angles"], [0, 0, 0])[2])
        .scaledBy(x: zoom[0] * scale, y: zoom[1] * scale))
    root.addSublayer(layer)
    update(Date())
  }

  // Reserve the full transformed box so wider digits never move the clock.
  func keepVisible(in area: CGRect) {
    guard !area.isEmpty, !layer.frame.isEmpty else { return }
    let margin = min(16, area.width * 0.05, area.height * 0.05)
    let safe = area.insetBy(dx: margin, dy: margin)
    let factor = min(safe.width / layer.frame.width, safe.height / layer.frame.height)
    if factor < 1 {
      layer.setAffineTransform(layer.affineTransform().scaledBy(x: factor, y: factor))
    }
    let box = layer.frame
    layer.position.x += max(safe.minX - box.minX, min(0, safe.maxX - box.maxX))
    layer.position.y += max(safe.minY - box.minY, min(0, safe.maxY - box.maxY))
  }

  func update(_ date: Date) {
    let string = clock.string(date)
    guard last != string else { return }
    last = string
    // Align the visible glyphs, avoiding platform-dependent ascender padding
    // and clipping when the digits change width.
    let line = CTLineCreateWithAttributedString(
      NSAttributedString(string: string, attributes: [.font: font]))
    let outline = CGMutablePath()
    for run in CTLineGetGlyphRuns(line) as! [CTRun] {
      let attributes = CTRunGetAttributes(run) as NSDictionary
      let runFont = attributes[kCTFontAttributeName] as! CTFont
      for i in 0..<CTRunGetGlyphCount(run) {
        let range = CFRange(location: i, length: 1)
        var glyph = CGGlyph()
        var position = CGPoint.zero
        CTRunGetGlyphs(run, range, &glyph)
        CTRunGetPositions(run, range, &position)
        if let path = CTFontCreatePathForGlyph(runFont, glyph, nil) {
          outline.addPath(
            path, transform: CGAffineTransform(translationX: position.x, y: position.y))
        }
      }
    }
    let ink = outline.boundingBoxOfPath
    guard !ink.isEmpty else {
      layer.path = nil
      return
    }
    let fit = min(layer.bounds.width / ink.width, layer.bounds.height / ink.height)
    var transform = CGAffineTransform(translationX: layer.bounds.midX, y: layer.bounds.midY)
      .scaledBy(x: fit, y: fit).translatedBy(x: -ink.midX, y: -ink.midY)
    layer.path = outline.copy(using: &transform)
  }
}

// A rope connects successive control-point samples. Group the path by age
// so the oldest part can fade independently of the head.
@MainActor
final class PointerRope {
  private let lifetime: Double
  private let width: CGFloat
  private var samples: [(point: CGPoint, time: Double)] = []
  private let container = CALayer()
  private var strokes = [[CAShapeLayer]]()
  private static let ageSteps = 16
  private static let profile: [(width: CGFloat, alpha: CGFloat)] = [
    (1.8, 0.08), (1.38, 0.18), (1, 0.32), (0.68, 0.44), (0.36, 0.56),
  ]

  init(
    in root: CALayer, width: CGFloat, lifetime: Double, color: CGColor, gain: CGFloat,
    additive: Bool
  ) {
    self.lifetime = min(4, max(0.05, lifetime))
    self.width = min(16, max(0.5, width))
    container.frame = root.bounds
    if additive { container.compositingFilter = "screenBlendMode" }
    let rgb = color.components ?? [1, 1, 1, 1]
    let bright = CGColor(
      red: min(1, rgb[0] * gain), green: min(1, rgb[1] * gain),
      blue: min(1, rgb[2] * gain), alpha: color.alpha)
    // Concentric strokes approximate a soft brush without blurring the desktop.
    for i in 0..<Self.ageSteps {
      let strength = 1 - CGFloat(i) / CGFloat(Self.ageSteps)
      let bands = Self.profile.map { band in
        let stroke = CAShapeLayer()
        stroke.frame = container.bounds
        stroke.fillColor = nil
        let tint = band.width > 1 ? color : bright
        stroke.strokeColor = tint.copy(alpha: color.alpha * band.alpha)
        stroke.lineWidth = self.width * sqrt(strength) * band.width
        stroke.opacity = Float(strength * strength)
        stroke.lineJoin = .round
        container.addSublayer(stroke)
        return stroke
      }
      strokes.append(bands)
    }
    root.addSublayer(container)
  }

  func update(_ point: CGPoint?, time: Double) {
    if point == nil && samples.isEmpty { return }
    samples.removeAll { time - $0.time > lifetime }
    if let point {
      if samples.last?.point == point {
        samples[samples.count - 1].time = time
        if samples.count == 1 && strokes.allSatisfy({ $0.first?.path == nil }) { return }
      } else {
        samples.append((point, time))
      }
      if samples.count > 128 { samples.removeFirst(samples.count - 128) }
    } else {
      samples.removeAll()
    }
    var paths = [Int: CGMutablePath]()
    // Round each turn locally. Stop at half the adjacent segment so short
    // movements cannot overshoot, and always draw to the latest pointer.
    func near(_ corner: CGPoint, toward other: CGPoint) -> CGPoint {
      let dx = other.x - corner.x
      let dy = other.y - corner.y
      let t = min(0.5, width * 2.5 / max(1, hypot(dx, dy)))
      return CGPoint(x: corner.x + dx * t, y: corner.y + dy * t)
    }
    var start = samples.first?.point ?? .zero
    for j in samples.indices.dropFirst() {
      let a = samples[j - 1]
      let b = samples[j].point
      let i = min(
        strokes.count - 1, max(0, Int((time - a.time) / lifetime * Double(strokes.count))))
      let path = paths[i] ?? CGMutablePath()
      if path.isEmpty { path.move(to: start) }
      if j + 1 < samples.count {
        path.addLine(to: near(b, toward: a.point))
        start = near(b, toward: samples[j + 1].point)
        path.addQuadCurve(to: start, control: b)
      } else {
        path.addLine(to: b)
      }
      paths[i] = path
    }
    let head = paths.keys.min()
    for (i, bands) in strokes.enumerated() {
      let path = paths[i]?.copy()
      if path == nil && bands.first?.path == nil { continue }
      // Round caps on every segment would overlap and leave bright dots.
      for stroke in bands {
        stroke.path = path
        stroke.lineCap = i == head ? .round : .butt
      }
    }
  }
}

@MainActor
final class SceneOverlays {
  var ropes = [PointerRope]()
  var ribbons = [RibbonSurface]()
  var trailCount: Int { ropes.count + ribbons.count }
  var clocks = [ClockLayer]()
}
