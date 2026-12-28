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
    "objects": [["image": "models/test.json"], obj, ["light": "point", "color": "1 0 0"]]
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
  precondition(desktop.window.contentView?.layer?.sublayers?.last is CAGradientLayer)
  desktop.close()
  precondition(layer.superlayer == nil && desktop.timer?.isValid == false)
  print("Particles, mouse-linked emission, radial light and cleanup passed")
}
