import AVFoundation
import SwiftUI
import WebKit

@MainActor
func testAppearance(_ project: Project, _ defaults: UserDefaults) throws {
  let url = project.source
  let manifest = url.appendingPathComponent("project.json")
  let other = url.appendingPathComponent("unplayed.html")
  let original = try Data(contentsOf: manifest)
  var edits = Appearance()
  precondition(edits.colours.filters().isEmpty)
  edits.colours.hue = 95
  edits.colours.saturation = 0.4
  edits.colours.contrast = 1.2
  edits.colours.brightness = 0.1
  edits.colours.gamma = 0.9
  edits.colours.warmth = -0.5
  edits.colours.tint = .init(r: 1, g: 0.7, b: 0.2)
  edits.framing.layout = .stretch
  edits.framing.flipX = true
  edits.motion.colour = .init(r: 0, g: 1, b: 1)
  edits.motion.effects["2:1:water"] = .init(enabled: false)
  let data = try edits.encoded()
  let restored = try Appearance.decode(data)
  precondition(restored == edits && !String(decoding: data, as: UTF8.self).contains(url.path))
  precondition((try? Appearance.decode(data.dropLast())) == nil)
  precondition((try? Appearance.decode(Data(count: Appearance.byteLimit + 1))) == nil)
  var bad = try json(data)
  bad["version"] = 9
  precondition((try? Appearance.decode(JSONSerialization.data(withJSONObject: bad))) == nil)
  var unsafe = edits
  unsafe.framing.zoom = .nan
  precondition((try? unsafe.encoded()) == nil)
  unsafe = edits
  unsafe.motion.effects["1:0:bloom"] = .init(speed: -1)
  precondition(!unsafe.valid)
  unsafe = edits
  unsafe.motion.effects["unexpected/path"] = .init()
  precondition(!unsafe.valid)
  let filters = edits.colours.filters()
  precondition(filters.count == 5)
  let context = CIContext()
  let rect = CGRect(x: 0, y: 0, width: 1, height: 1)
  let red = CIImage(color: .red).cropped(to: rect)
  func pixel(_ colours: Appearance.Colours) -> [UInt8] {
    var image = red
    for filter in colours.filters() {
      filter.setValue(image, forKey: kCIInputImageKey)
      image = filter.outputImage!
    }
    var rgba = [UInt8](repeating: 0, count: 4)
    context.render(
      image, toBitmap: &rgba, rowBytes: 4, bounds: rect, format: .RGBA8,
      colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    return rgba
  }
  let base = pixel(.init())
  let grey = pixel(.init(grayscale: true))
  precondition(base[0] == 255 && base[1] == 0 && grey[0] == grey[1] && grey[1] == grey[2])
  precondition(pixel(edits.colours) != base && pixel(.init(hue: 90)) != base)
  edits.save(manifest, in: defaults)
  precondition(Appearance.load(url, from: defaults) == edits)
  var separate = Appearance()
  separate.framing.zoom = 2
  separate.save(other, in: defaults)
  edits.copyColours(to: [other], in: defaults)
  separate.colours = edits.colours
  precondition(Appearance.load(other, from: defaults) == separate)
  let current = try Data(contentsOf: manifest)
  precondition(current == original)
  var last = Appearance()
  let draft = AppearanceDraft(project: project, defaults: defaults) { last = $0 }
  let editor = NSHostingView(
    rootView: AppearanceEditor(
      draft: draft, library: Library(),
      defaults: defaults, creatorSettings: {}, done: {}))
  editor.frame.size = CGSize(width: 490, height: 590)
  editor.layoutSubtreeIfNeeded()
  precondition(draft.initial == edits && editor.fittingSize.width >= 460)
  draft.effect("2:1:water").wrappedValue = .init()
  precondition(last.motion.effects.isEmpty && last.colours == edits.colours)
  draft.edits = .init()
  precondition(last == .init())
  let desktop = Desktop(NSScreen.main!, project.content, show: false, appearance: edits)
  defer { desktop.close() }
  let canvas = desktop.sceneRoot!
  let view = desktop.window.contentView!
  precondition(view.contentFilters.count == 5 && abs(canvas.frame.width - view.bounds.width) < 0.01)
  let point = canvas.convert(
    CGPoint(x: view.bounds.width * 0.25, y: view.bounds.midY), from: view.layer)
  precondition(abs(point.x / canvas.bounds.width - 0.75) < 0.001)
  var reset = edits
  reset.colours = .init()
  desktop.preview(reset)
  precondition(view.contentFilters.isEmpty)
  Appearance().save(url, in: defaults)
  precondition(defaults.object(forKey: "appearance." + Wallpaper.key(url)) == nil)
  print(
    "Appearance preset validation, filters, copy, reset, editor and flipped scene coordinates passed"
  )
}

@MainActor
func testMediaAppearance(_ video: Desktop, _ web: Desktop) {
  var edits = Appearance()
  edits.framing.layout = .centre
  edits.framing.zoom = 1.5
  edits.framing.flipX = true
  edits.colours.saturation = 0.25
  let queue = video.player
  let browser = web.web!
  video.preview(edits)
  web.preview(edits)
  let layer = video.window.contentView!.layer!.sublayers!.first as! AVPlayerLayer
  precondition(
    layer.bounds.width == 128 && layer.frame.width == 192 && layer.affineTransform().a == -1.5)
  precondition(
    video.window.contentView!.contentFilters.count == 1
      && web.window.contentView!.contentFilters.count == 1)
  func checkScale(_ expected: String) {
    var scale: String?
    browser.evaluateJavaScript("getComputedStyle(document.documentElement).scale") { result, _ in
      scale = result as? String
    }
    let end = Date().addingTimeInterval(3)
    while scale == nil && Date() < end {
      RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    precondition(scale == expected, "Web scale: \(scale ?? "missing")")
  }
  checkScale("-1.5 1.5")
  func evaluate(_ script: String) -> Bool {
    var value: Bool?
    browser.evaluateJavaScript(script) { result, _ in value = result as? Bool ?? false }
    let end = Date().addingTimeInterval(3)
    while value == nil && Date() < end {
      RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    return value == true
  }
  precondition(
    evaluate(
      """
      const probe = document.createElement('div');
      probe.style.cssText = 'position:absolute;inset:0 0 0 50%;z-index:99';
      document.body.append(probe);
      probe.onpointermove = e => { probe.hit = Math.abs(e.clientX / innerWidth - 2/3) < .01; };
      true
      """))
  let frame = web.window.frame
  web.setWebInput(motion: true, clicks: false)
  web.updatePointer(CGPoint(x: frame.minX + frame.width / 4, y: frame.midY))
  web.setWebInput(motion: false, clicks: false)
  precondition(evaluate("probe.remove(); probe.hit === true"))
  web.preview(.init())
  video.preview(.init())
  checkScale("none")
  precondition(
    video.player === queue && web.web === browser && layer.videoGravity == .resizeAspectFill)
  precondition(web.timer == nil && web.window.ignoresMouseEvents)
  print("Live web and movie adjustments, playback continuity and reset passed")
}
