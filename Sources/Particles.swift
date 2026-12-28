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
  let requiresRefraction: Bool
  let downpour: Bool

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
    // The first texture of a refractive pass is a coverage mask, never a color sprite.
    requiresRefraction = number((pass?["combos"] as? JSON)?["REFRACT"], 0) != 0
    guard preview || !requiresRefraction else { return nil }
    let texture = (pass?["textures"] as? [Any])?.first as? String
    downpour = texture?.lowercased() == "particle/nature/rain1"
    if !preview, let texture,
      let image = try? Texture(assets.read("materials/\(texture).tex", limit: 8 << 20)).images
        .first,
      image.width <= 1024, image.height <= 1024
    {
      sprite = additive ? Self.lightSprite(image) : image
    } else {
      sprite = nil
    }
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

  // The shared downpour sprite represents many drops per particle. Vary their
  // spacing and length without multiplying the emitter's particle budget.
  private static let shower: CGImage? = {
    guard let streak,
      let ctx = CGContext(
        data: nil, width: 320, height: 512, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    var rng = SystemRandomNumberGenerator()
    for i in 0..<28 {
      let height = CGFloat.random(in: 80...210, using: &rng)
      let x = CGFloat(i * 11) + CGFloat.random(in: 2...10, using: &rng)
      let y = CGFloat.random(in: 0...(512 - height), using: &rng)
      ctx.setAlpha(CGFloat.random(in: 0.35...0.9, using: &rng))
      ctx.draw(streak, in: CGRect(x: x, y: y, width: 2, height: height))
    }
    return ctx.makeImage()
  }()

  @MainActor
  func render(
    in root: CALayer, size: CGSize, scale: CGFloat, trails: inout [CAEmitterLayer],
    remaining: inout Int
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
      let layer = CAEmitterLayer()
      layer.frame = root.bounds
      if additive {
        layer.renderMode = .additive
        layer.compositingFilter = "screenBlendMode"
      }
      let offset = vector(spec["origin"], [0, 0])
      let spread = vector(spec["directions"], [1, 1])
      let distance = number(spec["distancemax"], 0, 0...8192)
      let extent = vector(
        spec["distancemax"], [distance * abs(spread[0]), distance * abs(spread[1])])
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
      let rate = min(
        CGFloat(count) / lifetime,
        number(spec["rate"], 30, 0...512) * number(override["rate"], 1, 0...10))
      cell.birthRate = Float(rate)
      remaining -= max(1, Int(ceil(rate * lifetime)))
      let maximum = vector(setting("velocityrandom")["max"], [0, 0])
      let minimum = vector(setting("velocityrandom")["min"], maximum)
      let vx = (maximum[0] + minimum[0]) / 2
      let vy = (maximum[1] + minimum[1]) / 2
      let falling = sprite == nil && (trail != nil || downpour) && vy < -abs(vx)
      let verticalScale = min(10, abs(zoom[1])) * scale
      let speed = (falling ? verticalScale : factor) * number(override["speed"], 1, 0...10)
      cell.velocity = min(10000, hypot(vx, vy) * speed)
      cell.velocityRange = min(
        5000, hypot(maximum[0] - minimum[0], maximum[1] - minimum[1]) * speed / 2)
      cell.emissionLongitude = atan2(vy, vx) + vector(object["angles"], [0, 0, 0])[2]
      cell.emissionRange = cell.velocity == 0 ? .pi * 2 : 0.1
      cell.xAcceleration = gravity[0] * factor
      cell.yAcceleration = gravity[1] * factor
      let width = min(
        sprite == nil ? 64 : 512, radius * factor * number(override["size"], 1, 0...10))
      if falling, downpour, !linked, let shower = Self.shower {
        // Rotate the emission line and drops together so streaks follow their motion.
        layer.setAffineTransform(CGAffineTransform(rotationAngle: cell.emissionLongitude + .pi / 2))
        layer.emitterShape = .line
        cell.emissionLongitude = -.pi / 2
        cell.emissionRange = 0
        cell.contents = shower
        cell.scale = min(1.5, verticalScale * number(override["size"], 1, 0...10))
        cell.alphaSpeed = 0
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
