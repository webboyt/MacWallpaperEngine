import AppKit

// A two-bone, one-triangle rig. The root translates, and the child inherits it.
func puppetFixture() -> Data {
  func text(_ s: String) -> Data { Data(s.utf8) + Data([0]) }
  func floats(_ f: [Float]) -> Data { words(f.map { Int($0.bitPattern) }) }
  var output = text("MDLV0013")
  output += words([0x1800009, 0, 1, 0, 156])
  for p: [Float] in [[-24, -24, 0, 1], [24, -24, 1, 1], [0, 24, 0.5, 0]] {
    output += floats([p[0], p[1], 0])
    output += words([1, 0, 0, 0])
    output += floats([1, 0, 0, 0, p[2], p[3]])
  }
  output += word(6)
  output += Data([0, 0, 1, 0, 2, 0])
  func section(_ name: String, _ body: Data) {
    output += text(name)
    output += word(output.count + 4 + body.count)
    output += body
  }
  var bones = word(2)
  for id in 0...1 {
    bones += text("bone\(id)")
    bones += words([1, id == 0 ? 0xffff_ffff : 0, 64])
    bones += floats([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1])
    bones += text("{}")
  }
  section("MDLS0001", bones)
  var clip = words([1, 7, 0])
  clip += text("test")
  clip += text("mirror")
  clip += floats([1])
  clip += words([1, 0, 2])
  for id in 0...1 {
    clip += words([id, 72])
    for x: Float in [0, 16] { clip += floats([x, 0, 0, 0, 0, 0, 1, 1, 1]) }
  }
  clip += word(0)
  section("MDLA0001", clip)
  output += Data([0])
  return output
}

@MainActor
func testParticles(_ assets: Assets) throws {
  try testParticleBlending(assets)
  try testRain(assets)
  let particle: JSON = [
    "emitter": [["name": "sphererandom", "rate": 30]],
    "controlpoint": [["id": 0, "flags": 1]], "maxcount": 12,
  ]
  try JSONSerialization.data(withJSONObject: particle).write(
    to: assets.root.appendingPathComponent("trail.json"))
  let obj: JSON = ["particle": "trail.json", "image": NSNull()]
  let onlyParticles = try Scene(["objects": [obj]], assets)
  precondition(onlyParticles.items.isEmpty && onlyParticles.particles.count == 1)
  precondition(Compatibility.analyze(["objects": [obj]], assets).status == .partial)
  let description: JSON = [
    // Keep both sizes below the missing-sprite cap, even on a large desktop.
    "general": ["orthogonalprojection": ["width": 4096, "height": 4096]],
    "objects": [["image": "models/test.json"], obj, ["light": "point", "color": "1 0 0"]],
  ]
  let scene = try Scene(description, assets)
  let report = Compatibility.analyze(description, assets)
  precondition(report.status == .partial && report.supported.contains("Cursor trail (approximate)"))
  let screen = NSScreen.main!
  let desktop = Desktop(screen, .scene(scene), show: false)
  precondition(desktop.trails.count == 1 && desktop.trails[0].birthRate == 0)
  let layer = desktop.trails[0]
  precondition(layer.emitterCells?.first?.birthRate == 12)
  desktop.updatePointer(CGPoint(x: screen.frame.midX, y: screen.frame.midY))
  precondition(layer.birthRate == 1 && abs(layer.emitterPosition.x - screen.frame.width / 2) < 1)
  desktop.updatePointer(CGPoint(x: screen.frame.maxX + 10, y: screen.frame.midY))
  precondition(layer.birthRate == 0)
  precondition(desktop.sceneRoot?.sublayers?.last is CAGradientLayer)
  var appearance = Appearance()
  appearance.motion.density = 0.5
  appearance.motion.size = 2
  appearance.framing.flipX = true
  let edited = Desktop(screen, .scene(scene), show: false, appearance: appearance)
  edited.updatePointer(CGPoint(x: screen.frame.minX + screen.frame.width / 4, y: screen.frame.midY))
  let adjusted = edited.trails[0]
  precondition(adjusted.emitterCells?.first?.birthRate == 6)
  precondition(adjusted.emitterCells!.first!.scale == 2 * layer.emitterCells!.first!.scale)
  precondition(abs(adjusted.emitterPosition.x - screen.frame.width * 0.75) < 1)
  appearance.framing.zoom = 0.25
  edited.preview(appearance)
  edited.updatePointer(CGPoint(x: screen.frame.minX + screen.frame.width / 4, y: screen.frame.midY))
  precondition(adjusted.birthRate == 0)
  edited.close()
  desktop.close()
  precondition(layer.superlayer == nil && desktop.timer?.isValid == false)
  print("Particles, mouse-linked emission, radial light and cleanup passed")
}

@MainActor
private func testParticleBlending(_ assets: Assets) throws {
  let folder = assets.root.appendingPathComponent("materials")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  let header = Data("TEXV0005\0TEXI0001\0".utf8) + words([0, 0, 1, 2, 1, 2, 0])
  let body =
    Data("TEXB0001\0".utf8) + words([1, 1, 1, 2, 8]) + Data([0, 0, 0, 255, 255, 128, 0, 255])
  try (header + body).write(to: folder.appendingPathComponent("ray.tex"))
  let particle = #"{"material":"materials/ray.json","emitter":[{"name":"sphererandom"}]}"#
  try Data(particle.utf8).write(to: assets.root.appendingPathComponent("ray.json"))
  for blend in ["additive", "translucent"] {
    let material = #"{"passes":[{"blending":"\#(blend)","textures":["ray"]}]}"#
    try Data(material.utf8).write(to: folder.appendingPathComponent("ray.json"))
    let group = ParticleGroup(["particle": "ray.json"], assets: assets)!
    let bytes = group.sprite!.dataProvider!.data!
    let rgba = CFDataGetBytePtr(bytes)!
    precondition(rgba[3] == (blend == "additive" ? 0 : 255))
    precondition(rgba[4] == 255 && rgba[7] == 255)
    let root = CALayer()
    var trails = [CAEmitterLayer]()
    var remaining = 128
    group.render(
      in: root, size: CGSize(width: 100, height: 100), scale: 1, trails: &trails,
      remaining: &remaining)
    let emitter = root.sublayers!.first as! CAEmitterLayer
    precondition((emitter.renderMode == .additive) == (blend == "additive"))
    precondition((emitter.compositingFilter != nil) == (blend == "additive"))
  }
  print("Additive particle transparency and translucent sprite preservation passed")
}

@MainActor
private func testRain(_ assets: Assets) throws {
  let mask = #"{"passes":[{"combos":{"REFRACT":1},"textures":["ray","normal"]}]}"#
  try Data(mask.utf8).write(to: assets.root.appendingPathComponent("materials/drop.json"))
  let splatter = #"{"material":"materials/drop.json","emitter":[{"name":"boxrandom","rate":100}]}"#
  try Data(splatter.utf8).write(to: assets.root.appendingPathComponent("splash.json"))
  let rain: JSON = [
    "emitter": [["name": "sphererandom", "rate": 400]], "maxcount": 100,
    "renderer": [["name": "spritetrail", "length": 0.005]],
    "initializer": [
      ["name": "velocityrandom", "max": "0 -3000 0"],
      ["name": "alpharandom", "max": 0.3],
    ],
  ]
  try JSONSerialization.data(withJSONObject: rain).write(
    to: assets.root.appendingPathComponent("rain.json"))
  let objects: [JSON] = [
    ["image": "models/test.json"], ["particle": "splash.json"],
    [
      "particle": "rain.json", "scale": "1.808 1 1",
      "instanceoverride": ["count": 0.25, "colorn": "1 0 0.8"],
    ],
  ]
  let description: JSON = ["objects": objects]
  let report = Compatibility.analyze(description, assets)
  precondition(
    report.status == .partial && report.missing.contains("Particle refraction (skipped)"))
  let scene = try Scene(description, assets)
  precondition(scene.skipped == 1 && scene.particles[1]?.count == 1)
  let desktop = Desktop(NSScreen.main!, .scene(scene), show: false)
  defer { desktop.close() }
  let emitter = desktop.sceneRoot!.sublayers!.last as! CAEmitterLayer
  let cell = emitter.emitterCells![0]
  let sprite = cell.contents as! CGImage
  precondition(sprite.height >= 16 * sprite.width && cell.birthRate == 25)
  let scale = max(
    NSScreen.main!.frame.width / scene.size.width, NSScreen.main!.frame.height / scene.size.height)
  precondition(abs(cell.velocity - min(10000, 3000 * scale)) < 0.1)
  precondition(CGFloat(sprite.height) * cell.scale >= min(50 * scale, 64))
  precondition((cell.color?.alpha ?? 0) + CGFloat(cell.alphaSpeed * cell.lifetime) > 0.35)
  precondition(cell.color?.components?[1] == 0)
  let material = #"{"passes":[{"blending":"additive","textures":["missing"]}]}"#
  try Data(material.utf8).write(to: assets.root.appendingPathComponent("materials/shower.json"))
  let shower: JSON = [
    "material": "materials/shower.json",
    "emitter": [
      [
        "name": "sphererandom", "origin": "0 1200 0", "directions": "1 0 0", "distancemax": 800,
        "rate": 100,
      ]
    ],
    "initializer": [
      ["name": "velocityrandom", "max": "-40 -3500 0", "min": "-50 -5000 0"],
      ["name": "lifetimerandom", "max": 0.5],
    ],
    "renderer": [["name": "sprite"]], "maxcount": 64,
  ]
  try JSONSerialization.data(withJSONObject: shower).write(
    to: assets.root.appendingPathComponent("downpour.json"))
  let group = ParticleGroup(
    ["particle": "downpour.json", "scale": "0.714 1 1", "angles": "0 0 -0.174"], assets: assets)!
  let root = CALayer()
  root.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
  var trails = [CAEmitterLayer]()
  var remaining = 128
  group.render(in: root, size: root.bounds.size, scale: 1, trails: &trails, remaining: &remaining)
  precondition(root.sublayers!.first!.affineTransform().b < -0.15 && remaining == 64)
  checkDownpour(root)
  // Refraction masks with arbitrary names must preserve the authored direction.
  for name in ["a", "renamed/b"] {
    let pass = #"{"passes":[{"combos":{"REFRACT":1},"textures":["\#(name)"]}]}"#
    try Data(pass.utf8).write(to: assets.root.appendingPathComponent("materials/shower.json"))
    for angle in [-0.3, 0.0, 0.6] {
      let object: JSON = ["particle": "downpour.json", "angles": "0 0 \(angle)"]
      let group = ParticleGroup(object, assets: assets)!
      precondition(group.downpour && group.sprite == nil)
      precondition(ParticleGroup(object, assets: assets, preview: true)?.downpour == true)
      remaining = 128
      group.render(
        in: root, size: root.bounds.size, scale: 1, trails: &trails, remaining: &remaining)
      let transform = root.sublayers!.last!.affineTransform()
      precondition(abs(atan2(transform.b, transform.a) - angle - atan2(-45.0, 4250.0)) < 0.0001)
    }
  }
  let shaft = #"{"passes":[{"textures":["unknown"]}]}"#
  try Data(shaft.utf8).write(to: assets.root.appendingPathComponent("materials/shower.json"))
  var dust = shower
  dust["initializer"] = [["name": "sizerandom", "max": 500]]
  try JSONSerialization.data(withJSONObject: dust).write(
    to: assets.root.appendingPathComponent("dust.json"))
  let obj: JSON = ["particle": "dust.json"]
  precondition(ParticleGroup(obj, assets: assets) == nil)
  precondition(ParticleGroup(obj, assets: assets, preview: true)?.missingLargeSprite == true)
  let small: JSON = ["particle": "dust.json", "instanceoverride": ["size": 0.04]]
  precondition(ParticleGroup(small, assets: assets)?.missingLargeSprite == false)
  precondition(ParticleGroup(small, assets: assets, preview: true)?.missingLargeSprite == false)
  print("Refractive mask exclusion, rain streaks, tint and count passed")
}

@MainActor
func checkDownpour(_ root: CALayer, fullScreen: Bool = true) {
  let strips = root.sublayers!.map { $0.sublayers!.first!.sublayers!.first! }
  func frame(_ seconds: Double) -> [UInt8] {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    for strip in strips {
      let fall = strip.animation(forKey: "downpour") as! CABasicAnimation
      precondition(fall.repeatCount.isInfinite && fall.duration > 0)
      let from = fall.fromValue as! CGFloat
      let to = fall.toValue as! CGFloat
      precondition(from - to == strip.bounds.height)
      strip.position.y = from + (to - from) * (seconds / fall.duration)
    }
    let ctx = CGContext(
      data: nil, width: 960, height: 540, bitsPerComponent: 8, bytesPerRow: 960 * 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: 960 / root.bounds.width, y: 540 / root.bounds.height)
    root.render(in: ctx)
    let pixels = ctx.data!.assumingMemoryBound(to: UInt8.self)
    return (0..<(960 * 540)).map { pixels[$0 * 4 + 3] }
  }
  let first = frame(0)
  let second = frame(1.0 / 30)
  precondition(first != second, "Rain is missing or stationary")
  for row in 0..<3 {
    let indices = (row * 180 * 960)..<((row + 1) * 180 * 960)
    let changed = indices.filter { abs(Int(first[$0]) - Int(second[$0])) >= 6 }.count
    if fullScreen { precondition(changed > 500, "Rain is missing or stationary") }
    print("Downpour band \(row): \(changed) changed pixels")
  }
}
