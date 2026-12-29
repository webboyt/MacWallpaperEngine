import AppKit
import CoreImage

// Only numeric adjustments and colours are portable. Creator properties, file
// paths and permissions stay with their project and never enter a preset.
struct Appearance: Codable, Equatable, Sendable {
  struct RGB: Codable, Equatable, Sendable {
    var r: Double
    var g: Double
    var b: Double
    var valid: Bool { [r, g, b].allSatisfy { (0...1).contains($0) } }
    static let white = RGB(r: 1, g: 1, b: 1)
  }

  struct Colours: Codable, Equatable, Sendable {
    var hue = 0.0
    var saturation = 1.0
    var brightness = 0.0
    var contrast = 1.0
    var gamma = 1.0
    var warmth = 0.0
    var grayscale = false
    var tint = RGB.white

    var valid: Bool {
      (-180...180).contains(hue) && (0...2).contains(saturation)
        && (-1...1).contains(brightness) && (0...2).contains(contrast)
        && (0.2...3).contains(gamma) && (-1...1).contains(warmth) && tint.valid
    }

    // Apply only non-neutral filters to the whole desktop view, including
    // video, WebKit and overlays. Leave the default compositing path alone.
    func filters() -> [CIFilter] {
      var result = [CIFilter]()
      func add(_ name: String, _ params: [String: Any]) {
        if let filter = CIFilter(name: name, parameters: params) { result.append(filter) }
      }
      if hue != 0 { add("CIHueAdjust", [kCIInputAngleKey: hue * .pi / 180]) }
      if saturation != 1 || grayscale || brightness != 0 || contrast != 1 {
        add(
          "CIColorControls",
          [
            kCIInputSaturationKey: grayscale ? 0 : saturation,
            kCIInputBrightnessKey: brightness, kCIInputContrastKey: contrast,
          ])
      }
      if gamma != 1 { add("CIGammaAdjust", ["inputPower": gamma]) }
      if warmth != 0 {
        add(
          "CITemperatureAndTint",
          [
            "inputNeutral": CIVector(x: 6500 + warmth * 3000, y: 0),
            "inputTargetNeutral": CIVector(x: 6500, y: 0),
          ])
      }
      if tint != .white {
        add(
          "CIColorMatrix",
          [
            "inputRVector": CIVector(x: tint.r, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: tint.g, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: tint.b, w: 0),
          ])
      }
      return result
    }
  }

  enum Layout: String, Codable, CaseIterable, Sendable {
    case automatic = "Default"
    case fill = "Fill"
    case fit = "Fit"
    case stretch = "Stretch"
    case centre = "Centre"
  }

  struct Framing: Codable, Equatable, Sendable {
    var layout = Layout.automatic
    var zoom = 1.0
    var x = 0.0
    var y = 0.0
    var flipX = false
    var flipY = false
    var valid: Bool {
      (0.25...4).contains(zoom) && (-50...50).contains(x) && (-50...50).contains(y)
    }
    var scaleX: Double { flipX ? -zoom : zoom }
    var scaleY: Double { flipY ? -zoom : zoom }
    // At the original fill position we can render only the visible crop.
    // Panning or zooming out needs the full image behind that crop.
    var needsFullCanvas: Bool { zoom < 1 || x != 0 || y != 0 }

    func place(_ layer: CALayer, in bounds: CGRect, stretch: CGSize = CGSize(width: 1, height: 1)) {
      layer.position = CGPoint(
        x: bounds.midX + x * bounds.width / 100,
        y: bounds.midY + y * bounds.height / 100)
      layer.setAffineTransform(
        CGAffineTransform(
          scaleX: scaleX * stretch.width,
          y: scaleY * stretch.height))
    }
  }

  struct Effect: Codable, Equatable, Sendable {
    var enabled = true
    var strength = 1.0
    var speed = 1.0
    var direction = 0.0
    var size = 1.0
    var decay = 1.0
    var threshold = 0.0
    var valid: Bool {
      [strength, speed, decay].allSatisfy { (0...4).contains($0) }
        && (-180...180).contains(direction) && (0.1...4).contains(size)
        && (-1...1).contains(threshold)
    }
  }

  struct Motion: Codable, Equatable, Sendable {
    var parallax = 1.0
    var sensitivity = 1.0
    var density = 1.0
    var size = 1.0
    var speed = 1.0
    var trails = true
    var thickness = 1.0
    var lifetime = 1.0
    var glow = 1.0
    var colour: RGB?
    var effects = [String: Effect]()
    func requiresRebuild(from previous: Self) -> Bool {
      var updated = previous
      updated.effects = effects
      updated.sensitivity = sensitivity
      return updated != self
    }
    var valid: Bool {
      [parallax, sensitivity, density, speed, glow].allSatisfy { (0...4).contains($0) }
        && [size, thickness, lifetime].allSatisfy { (0.1...4).contains($0) }
        && colour?.valid != false && effects.count <= 512
        && effects.allSatisfy { key, edit in
          guard key.utf8.count <= 96, edit.valid else { return false }
          let parts = key.split(separator: ":", omittingEmptySubsequences: false)
          return parts.count == 3 && (Int(parts[0]) ?? -1) >= 0 && (Int(parts[1]) ?? -2) >= -1
            && !parts[2].isEmpty && parts[2].utf8.allSatisfy { (97...122).contains($0) }
        }
    }
  }

  var colours = Colours()
  var framing = Framing()
  var motion = Motion()
  var valid: Bool { colours.valid && framing.valid && motion.valid }

  private struct Preset: Codable {
    let version: Int
    let appearance: Appearance
  }
  static let byteLimit = 256 << 10
  func encoded() throws -> Data {
    guard valid else { throw Failure("Invalid wallpaper adjustment.") }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(Preset(version: 1, appearance: self))
    guard data.count <= Self.byteLimit else { throw Failure("This preset is too large.") }
    return data
  }
  static func decode(_ data: Data) throws -> Self {
    guard data.count <= byteLimit, let preset = try? JSONDecoder().decode(Preset.self, from: data),
      preset.version == 1, preset.appearance.valid
    else { throw Failure("Choose a valid Mac Wallpaper Engine appearance preset (up to 256 KB).") }
    return preset.appearance
  }

  static func load(_ url: URL, from defaults: UserDefaults) -> Self {
    guard let data = defaults.data(forKey: "appearance." + Wallpaper.key(url)) else {
      return Self()
    }
    return (try? decode(data)) ?? Self()
  }

  func save(_ url: URL, in defaults: UserDefaults) {
    let key = "appearance." + Wallpaper.key(url)
    if self == Self() {
      defaults.removeObject(forKey: key)
    } else if let data = try? encoded() {
      defaults.set(data, forKey: key)
    }
  }

  func copyColours(to urls: [URL], in defaults: UserDefaults) {
    for url in urls {
      var other = Self.load(url, from: defaults)
      other.colours = colours
      other.save(url, in: defaults)
    }
  }
}
