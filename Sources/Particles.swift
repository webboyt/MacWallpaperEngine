import AppKit
import QuartzCore

func number(_ raw: Any?, _ fallback: CGFloat, _ range: ClosedRange<CGFloat> = -10000...10000)
  -> CGFloat
{
  guard let n = value(raw) as? NSNumber, n.doubleValue.isFinite else { return fallback }
  return min(range.upperBound, max(range.lowerBound, CGFloat(n.doubleValue)))
}

private func sceneColor(_ raw: Any?, alpha: CGFloat) -> CGColor {
  let rgb = vector(raw, [1, 1, 1])
  let divisor: CGFloat = rgb.prefix(3).contains { $0 > 1 } ? 255 : 1
  return CGColor(
    red: min(1, max(0, rgb[0] / divisor)), green: min(1, max(0, rgb[1] / divisor)),
    blue: min(1, max(0, rgb[2] / divisor)), alpha: alpha)
}

struct ParticleGroup {
  let object: JSON
  let settings: JSON
  let emitters: [JSON]
  let pointerIDs: Set<Int>
  let sprite: CGImage?
  let additive: Bool
  let rope: Bool
  let ribbon: RibbonMaterial?
  let overbright: CGFloat
  let requiresRefraction: Bool
  let downpour: Bool
  let missingLargeSprite: Bool

  // Additive textures often store light intensity in RGB with an opaque black
  // background. Keep premultiplied RGB intact while removing unused coverage.
  private static func lightSprite(_ image: CGImage) -> CGImage? {
    let stride = image.width * 4
    guard
      let context = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
        bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
          | CGImageAlphaInfo.premultipliedLast.rawValue
      ), let data = context.data
    else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let pixels = data.assumingMemoryBound(to: UInt8.self)
    for i in Swift.stride(from: 0, to: stride * image.height, by: 4) {
      pixels[i + 3] = max(pixels[i], pixels[i + 1], pixels[i + 2])
    }
    return context.makeImage()
  }

  init?(_ object: JSON, assets: Assets, preview: Bool = false) {
    guard let file = object["particle"] as? String,
      let data = try? json(assets.read(file, limit: 2 << 20)),
      let definitions = data["emitter"] as? [JSON]
    else { return nil }
    emitters = Array(
      definitions.filter { ["sphererandom", "boxrandom"].contains($0["name"] as? String ?? "") }
        .prefix(8))
    guard !emitters.isEmpty else { return nil }
    pointerIDs = Set(
      (data["controlpoint"] as? [JSON] ?? []).compactMap { point -> Int? in
        guard (point["flags"] as? Int ?? 0) & 1 != 0 || point["locktopointer"] as? Bool == true
        else { return nil }
        return point["id"] as? Int ?? 0
      })
    settings = data
    self.object = object
    let pass = (data["material"] as? String).flatMap { material in
      let definition = try? json(assets.read(material, limit: 1 << 20))
      return (definition?["passes"] as? [JSON])?.first
    }
    additive = (pass?["blending"] as? String)?.lowercased() == "additive"
    let constants = pass?["constantshadervalues"] as? JSON
    overbright = number(
      constants?["ui_editor_properties_overbright"] ?? constants?["overbright"], 1, 0...8)
    // The first texture of a refractive pass is a coverage mask, never a color sprite.
    requiresRefraction = number((pass?["combos"] as? JSON)?["REFRACT"], 0) != 0
    let texture = (pass?["textures"] as? [Any])?.first as? String
    if !preview, !requiresRefraction, let texture,
      let image = try? Texture(assets.read("materials/\(texture).tex", limit: 8 << 20)).images
        .first,
      image.width <= 1024, image.height <= 1024
    {
      sprite = additive ? Self.lightSprite(image) : image
    } else {
      sprite = nil
    }
    let unavailable =
      preview
      ? texture.map { (try? assets.contains("materials/\($0).tex")) != true } ?? true
      : sprite == nil
    let initial = data["initializer"] as? [JSON] ?? []
    let renderers = data["renderer"] as? [JSON] ?? []
    rope = renderers.contains { $0["name"] as? String == "rope" }
    ribbon = rope && !preview ? RibbonMaterial(sprite) : nil
    // Approximate only dense, broad sheets of fast falling sprites. Point
    // splashes, cursor effects and slow drifting particles retain their own paths.
    let velocity = initial.first { $0["name"] as? String == "velocityrandom" }
    let high = vector(velocity?["max"], [0, 0])
    let low = vector(velocity?["min"], high)
    let lifetime = number(
      initial.first { $0["name"] as? String == "lifetimerandom" }?["max"], 1, 0.05...15)
    downpour =
      (requiresRefraction || unavailable) && pointerIDs.isEmpty
      && renderers.first?["name"] as? String == "sprite"
      && high[1] < 0 && low[1] < 0 && -(high[1] + low[1]) > abs(high[0] + low[0])
      && -(high[1] + low[1]) * lifetime / 2 >= 256
      && number(data["maxcount"], 128) >= 16
      && emitters.allSatisfy { spec in
        let extent = Self.extent(spec)
        return abs(extent[0]) >= 128 && number(spec["rate"], 30) * lifetime >= 16
      }
    guard preview || !requiresRefraction || downpour else { return nil }
    let overrides = object["instanceoverride"] as? JSON
    let width =
      number(initial.first { $0["name"] as? String == "sizerandom" }?["max"], 12, 1...4096)
      * number(overrides?["size"], 1, 0...10) * min(10, abs(vector(object["scale"], [1, 1])[0]))
    missingLargeSprite =
      width >= 128 && unavailable && !requiresRefraction && !downpour
      && pointerIDs.isEmpty && !renderers.contains { $0["name"] as? String == "spritetrail" }
    guard preview || !missingLargeSprite else { return nil }
  }

  private static func extent(_ spec: JSON) -> [CGFloat] {
    let spread = vector(spec["directions"], [1, 1])
    let distance = number(spec["distancemax"], 0, 0...8192)
    return vector(spec["distancemax"], [distance * abs(spread[0]), distance * abs(spread[1])])
  }

  func tracks(_ emitter: JSON) -> Bool {
    pointerIDs.contains(emitter["controlpoint"] as? Int ?? 0)
  }

  private static func glow(width: Int) -> CGImage? {
    let space = CGColorSpaceCreateDeviceRGB()
    guard
      let ctx = CGContext(
        data: nil, width: width, height: 32, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
      let gradient = CGGradient(
        colorsSpace: space,
        colors: [
          CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0),
        ] as CFArray, locations: nil)
    else { return nil }
    ctx.scaleBy(x: CGFloat(width) / 32, y: 1)
    ctx.drawRadialGradient(
      gradient, startCenter: CGPoint(x: 16, y: 16), startRadius: 1,
      endCenter: CGPoint(x: 16, y: 16), endRadius: 16, options: [])
    return ctx.makeImage()
  }

  private static let dot = glow(width: 32)
  // A bright leading edge with a continuous fading tail, in top-to-bottom image order.
  private static let streak: CGImage? = {
    let width = 4
    let height = 80
    var pixels = Data()
    for row in 0..<height {
      let t = Double(row) / Double(height - 1)
      let opacity = min(1, t * 1.6, (1 - t) * 16)
      for edge in [0.25, 1.0, 1.0, 0.25] {
        pixels.append(contentsOf: [255, 255, 255, UInt8(255 * opacity * edge)])
      }
    }
    return try? Texture.image(pixels, format: 0, width: width, height: height)
  }()

  // Scroll two copies of a seamless strip. The authored source can be far
  // above the screen, so populate the entire fall path from the first frame.
  @MainActor
  private func rainStrip(
    in root: CALayer, source: CGPoint, width: CGFloat, distance: CGFloat, cell: CAEmitterCell,
    motion: Appearance.Motion
  ) {
    guard distance > 0, width > 0, cell.birthRate > 0, let streak = Self.streak,
      let ctx = CGContext(
        data: nil, width: 768, height: 1536, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return }
    let color = cell.color ?? CGColor(gray: 1, alpha: 1)
    let count = min(1200, Int(cell.birthRate * cell.lifetime * 14))
    for _ in 0..<count {
      let rect = CGRect(
        x: CGFloat.random(in: 0...766), y: CGFloat.random(in: 0..<1536),
        width: CGFloat.random(in: 1.2...2.4) * motion.size,
        height: CGFloat.random(in: 48...140) * motion.size)
      ctx.setAlpha(CGFloat.random(in: 0.4...1))
      ctx.draw(streak, in: rect)
      if rect.maxY > 1536 { ctx.draw(streak, in: rect.offsetBy(dx: 0, dy: -1536)) }
    }
    ctx.setBlendMode(.sourceIn)
    ctx.setAlpha(1)
    ctx.setFillColor(color)
    ctx.fill(CGRect(x: 0, y: 0, width: 768, height: 1536))
    guard let tile = ctx.makeImage() else { return }
    let field = CALayer()
    field.frame = root.bounds
    field.setAffineTransform(CGAffineTransform(rotationAngle: cell.emissionLongitude + .pi / 2))
    let band = CALayer()
    band.frame = CGRect(
      x: source.x - width / 2, y: source.y - distance, width: width, height: distance)
    band.masksToBounds = true
    let strip = CALayer()
    strip.frame = band.bounds
    for i in 0...1 {
      let copy = CALayer()
      copy.frame = band.bounds.offsetBy(dx: 0, dy: CGFloat(i) * distance)
      copy.contents = tile
      strip.addSublayer(copy)
    }
    let fall = CABasicAnimation(keyPath: "position.y")
    fall.fromValue = strip.position.y
    fall.toValue = strip.position.y - distance
    fall.duration = max(0.25, Double(distance / cell.velocity) / max(0.001, motion.speed))
    if motion.speed == 0 { fall.speed = 0 }
    fall.timingFunction = CAMediaTimingFunction(name: .linear)
    fall.repeatCount = .infinity
    strip.add(fall, forKey: "downpour")
    band.addSublayer(strip)
    field.addSublayer(band)
    root.addSublayer(field)
  }

  @MainActor
  func render(
    in root: CALayer, size: CGSize, scale: CGFloat, trails: inout [CAEmitterLayer],
    remaining: inout Int, overlays: SceneOverlays? = nil, general: JSON? = nil,
    motion: Appearance.Motion = .init()
  ) {
    let override = object["instanceoverride"] as? JSON ?? [:]
    let initial = settings["initializer"] as? [JSON] ?? []
    func setting(_ name: String) -> JSON {
      initial.first { $0["name"] as? String == name } ?? [:]
    }
    let origin = vector(object["origin"], [size.width / 2, size.height / 2])
    let zoom = vector(object["scale"], [1, 1])
    let factor = min(10, abs(zoom[0])) * scale
    let movement = (settings["operator"] as? [JSON])?.first { $0["name"] as? String == "movement" }
    let gravity = vector(movement?["gravity"], [0, 0])
    let lifetime = number(setting("lifetimerandom")["max"], 1, 0.05...15)
    let radius = number(setting("sizerandom")["max"], 12, 1...4096)
    let alpha =
      number(setting("alpharandom")["max"], 0.8, 0...1) * number(override["alpha"], 1, 0...1)
    let color = sceneColor(
      override["colorn"] ?? override["color"] ?? setting("colorrandom")["max"], alpha: alpha)
    let trail = (settings["renderer"] as? [JSON])?.first { $0["name"] as? String == "spritetrail" }
    for spec in emitters where remaining > 0 {
      let linked = tracks(spec)
      let isRope = linked && rope
      if isRope ? !motion.trails : motion.density == 0 { continue }
      let layer = CAEmitterLayer()
      layer.frame = root.bounds
      if additive {
        layer.renderMode = .additive
        layer.compositingFilter = "screenBlendMode"
      }
      let offset = vector(spec["origin"], [0, 0])
      let extent = Self.extent(spec)
      layer.emitterPosition = CGPoint(
        x: root.bounds.midX + (origin[0] - size.width / 2 + offset[0] * zoom[0]) * scale,
        y: root.bounds.midY + (origin[1] - size.height / 2 + offset[1] * zoom[1]) * scale)
      layer.emitterShape =
        linked ? .point : spec["name"] as? String == "boxrandom" ? .rectangle : .circle
      layer.emitterSize = CGSize(
        width: min(16384, abs(extent[0]) * 2 * factor),
        height: min(16384, abs(extent[1]) * 2 * factor))
      let cell = CAEmitterCell()
      cell.color = color
      cell.lifetime = Float(lifetime)
      cell.alphaSpeed = -Float(alpha / lifetime)
      let count = min(
        remaining,
        Int(
          number(settings["maxcount"], 128, 1...512)
            * number(override["count"], 1, 0...4)))
      guard count > 0 else { continue }
      let baseRate = min(
        CGFloat(count) / lifetime,
        number(spec["rate"], 30, 0...512) * number(override["rate"], 1, 0...10))
      let rate = isRope ? baseRate : min(CGFloat(remaining) / lifetime, baseRate * motion.density)
      cell.birthRate = Float(rate)
      let budget = max(1, Int(ceil(rate * lifetime)))
      remaining -= budget
      let maximum = vector(setting("velocityrandom")["max"], [0, 0])
      let minimum = vector(setting("velocityrandom")["min"], maximum)
      let vx = (maximum[0] + minimum[0]) / 2
      let vy = (maximum[1] + minimum[1]) / 2
      let falling = sprite == nil && (trail != nil || downpour) && vy < -abs(vx)
      let verticalScale = min(10, abs(zoom[1])) * scale
      let speed =
        (falling ? verticalScale : factor) * number(override["speed"], 1, 0...10)
        * (downpour ? 1 : motion.speed)
      cell.velocity = min(10000, hypot(vx, vy) * speed)
      cell.velocityRange = min(
        5000, hypot(maximum[0] - minimum[0], maximum[1] - minimum[1]) * speed / 2)
      cell.emissionLongitude = atan2(vy, vx) + vector(object["angles"], [0, 0, 0])[2]
      cell.emissionRange = cell.velocity == 0 ? .pi * 2 : 0.1
      cell.xAcceleration = gravity[0] * factor * motion.speed * motion.speed
      cell.yAcceleration = gravity[1] * factor * motion.speed * motion.speed
      let width = min(
        sprite == nil ? 64 : 512,
        radius * factor * number(override["size"], 1, 0...10)
          * (isRope ? motion.thickness : motion.size))
      if linked, rope, let overlays {
        guard rate > 0, width > 0, overlays.trailCount < 8 else {
          continue
        }
        let duration = min(4, lifetime * number(override["lifetime"], 1, 0...10) * motion.lifetime)
        guard duration > 0 else { continue }
        if let ribbon {
          let style = RibbonStyle(
            settings: settings, overrides: override, scale: factor * motion.thickness,
            gain: overbright * motion.glow, count: count, rate: rate, general: general,
            colour: motion.colour)
          overlays.ribbons.append(
            RibbonSurface(
              in: root, material: ribbon, style: style,
              lifetime: duration, additive: additive))
          continue
        }
        overlays.ropes.append(
          PointerRope(
            in: root, width: width * 0.28,
            lifetime: duration,
            color: motion.colour.map { CGColor(red: $0.r, green: $0.g, blue: $0.b, alpha: alpha) }
              ?? color,
            gain: overbright * motion.glow, additive: additive))
        continue
      }
      if downpour && (!falling || cell.velocity == 0 || layer.emitterSize.width == 0) {
        continue
      }
      if falling, downpour, !linked, layer.emitterSize.width > 0, cell.velocity > 0 {
        // Bound the number of strip textures even for low-rate emitters.
        remaining = max(0, remaining - max(0, 64 - budget))
        var source = layer.emitterPosition
        var distance = min(16384, cell.velocity * CGFloat(cell.lifetime))
        // Distributed rain starts throughout the emitter, not just at its center.
        let radius = min(8192, abs(extent[1]) * verticalScale)
        source.y += radius
        distance = max(distance, radius * 2)
        if requiresRefraction {
          cell.color = color.copy(alpha: alpha * 0.22)
        }
        rainStrip(
          in: root, source: source, width: layer.emitterSize.width, distance: distance, cell: cell,
          motion: motion)
        continue
      } else if falling, let trail, let streak = Self.streak {
        // The authored exposure can be much shorter than a display frame.
        let exposure = number(trail["length"], 0.005, 1.0 / 55...1)
        let length = min(
          number(trail["maxlength"], 100, 1...512) * scale, cell.velocity * exposure)
        layer.emitterSize.height = min(16384, abs(extent[1]) * 2 * verticalScale)
        cell.color = color.copy(alpha: min(0.85, alpha * 1.65))
        cell.alphaSpeed = -Float(alpha * 0.4 / lifetime)
        cell.contents = streak
        cell.scale = min(max(width, length), 64) / CGFloat(streak.height)
      } else {
        let image = sprite ?? Self.dot
        cell.contents = image
        let longestEdge = max(image?.width ?? 32, image?.height ?? 32)
        cell.scale = min(width / CGFloat(image?.width ?? 32), 512 / CGFloat(longestEdge))
      }
      cell.scaleRange = cell.scale * 0.25
      layer.emitterCells = [cell]
      if linked {
        layer.birthRate = 0
        trails.append(layer)
      }
      root.addSublayer(layer)
    }
  }
}

@MainActor
func renderLight(_ object: JSON, in root: CALayer, size: CGSize, scale: CGFloat) {
  let settings = object["light"] as? JSON ?? object
  let origin = vector(object["origin"], [size.width / 2, size.height / 2])
  let radius = min(4096, number(settings["radius"] ?? settings["range"], 400, 1...8192) * scale)
  let light = CAGradientLayer()
  light.type = .radial
  light.startPoint = CGPoint(x: 0.5, y: 0.5)
  light.endPoint = CGPoint(x: 1, y: 1)
  light.bounds.size = CGSize(width: 2 * radius, height: 2 * radius)
  light.position = CGPoint(
    x: root.bounds.midX + (origin[0] - size.width / 2) * scale,
    y: root.bounds.midY + (origin[1] - size.height / 2) * scale)
  let color = sceneColor(
    settings["color"] ?? object["color"], alpha: number(settings["intensity"], 1, 0...4) * 0.25)
  light.colors = [color, color.copy(alpha: 0)!]
  light.compositingFilter = "screenBlendMode"
  root.addSublayer(light)
}
