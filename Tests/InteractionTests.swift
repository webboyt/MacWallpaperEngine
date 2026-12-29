import SwiftUI
import WebKit

@MainActor
func testInteraction(_ assets: Assets) throws {
  try testOverlays(assets)
  let properties: JSON = [
    "enabled": ["type": "bool", "value": true],
    "mode": ["type": "combo", "value": "1", "options": [["value": "1"], ["value": "2"]]],
    "brightness": ["type": "slider", "min": 0, "max": 1, "step": 0.05, "value": 0.5],
    "tint": ["type": "color", "value": "1 0 0"],
    "caption": ["type": "textinput", "value": "Hello"],
    "file": ["type": "file", "value": "original"],
  ]
  let info: JSON = [
    "type": "scene", "file": "interactive.json", "general": ["properties": properties],
  ]
  let settings = WallpaperSettings(
    info, overrides: ["mode": "2", "brightness": 7, "tint": "-1 0 0", "file": "bad"])
  precondition(settings.fields.count == 5 && settings.values["brightness"] as? Double == 1)
  precondition(settings.overrides.count == 2 && settings.values["tint"] as? String == "1 0 0")
  let editor = NSHostingView(rootView: PropertyEditor(draft: PropertyDraft(settings)))
  precondition(editor.fittingSize.width > 300)
  let image: JSON = [
    "image": "models/test.json", "size": "100 100",
    "alpha": [
      "value": 0.1, "user": "brightness",
      "script": """
      'use strict';
      export function cursorEnter(event) { thisLayer.alpha = 0.25; }
      export function cursorLeave(event) { thisLayer.alpha = engine.userProperties.brightness; }
      """,
    ],
    "origin": [
      "value": "400 300 0",
      "script": """
      export function update(value) { return new Vec3(400 + Math.sin(engine.runtime) * 50, 300, value.z); }
      """,
    ],
    "visible": [
      "value": false,
      "script": """
      export function update(value) { return value; }
      export function applyUserProperties(changedUserProperties) {
        if (engine.userProperties.mode == 2 && engine.userProperties.enabled) {
          thisLayer.visible = true;
        } else { thisLayer.visible = false; }
      }
      """,
    ],
  ]
  let other: JSON = [
    "image": "models/test.json",
    "visible": ["value": false, "user": ["name": "mode", "condition": "1"]],
  ]
  let description: JSON = [
    "general": ["orthogonalprojection": ["width": 800, "height": 600]], "objects": [image, other],
  ]
  let scene = try Scene(settings.resolve(description), assets, properties: settings.values)
  precondition(scene.items.count == 1 && scene.items[0].scripts.count == 3)
  let report = Compatibility.analyze(description, assets, manifest: info)
  precondition(
    report.supported.contains("SceneScript (limited)") && !report.missing.contains("SceneScript"))
  let root = CALayer()
  root.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
  var scripts = [ScriptLayer]()
  var surfaces = [EffectSurface]()
  var trails = [CAEmitterLayer]()
  _ = scene.render(
    in: root, surfaces: &surfaces, trails: &trails, scripts: &scripts, overlays: SceneOverlays())
  let layer = root.sublayers![0]
  scripts[0].update(nil, root: root, time: 0)
  precondition(!layer.isHidden && layer.opacity == 1)
  scripts[0].update(CGPoint(x: 400, y: 300), root: root, time: .pi / 2)
  precondition(layer.position.x == 450 && layer.opacity == 0.25)
  scripts[0].update(nil, root: root, time: .pi)
  precondition(layer.opacity == 1)
  for invalid in [
    "while(true){}", "return fetch('url');", "return value; bad();",
    "return " + String(repeating: "(", count: 40) + "value" + String(repeating: ")", count: 40),
  ] {
    precondition(
      SceneScript(["script": "export function update(value){\(invalid)}"], key: "alpha") == nil)
  }
  let cursor = SceneScript(
    ["script": "export function update(value){return input.cursorWorldPosition;}"], key: "origin")!
  let frame = SceneScript.Frame(
    value: [0, 0, 5], time: 1, delta: 0.03, cursor: CGPoint(x: 20, y: 80), size: scene.size,
    properties: [:])
  precondition(cursor.handlers["update"]!(frame) == [20, 80, 5])

  let rootURL = assets.root.appendingPathComponent("interactive")
  try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
  try fixture(rootURL)
  let manifest = rootURL.appendingPathComponent("project.json")
  try JSONSerialization.data(withJSONObject: info).write(to: manifest)
  try JSONSerialization.data(withJSONObject: description).write(
    to: rootURL.appendingPathComponent("interactive.json"))
  let suite = "SettingsTest.\(UUID())"
  let defaults = UserDefaults(suiteName: suite)!
  let app = App(defaults: defaults, showDesktops: false)
  app.configureMenu()
  defer {
    app.stop()
    NSStatusBar.system.removeStatusItem(app.status)
    defaults.removePersistentDomain(forName: suite)
  }
  func waitForLoad() {
    let deadline = Date().addingTimeInterval(5)
    while app.project == nil && Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    precondition(app.project != nil)
  }
  app.open(rootURL, edits: ["mode": "2", "brightness": 0.8])
  waitForLoad()
  precondition(app.project?.settings.fields.count == 3)
  let fit = app.settingsMenu.indexOfItem(withTitle: "Fit Entire Scene")
  precondition(fit >= 0 && app.settingsMenu.item(at: fit)?.isHidden == false)
  app.settingsMenu.performActionForItem(at: fit)
  let fitted = app.desktops[0].window.contentView!.layer!.sublayers![0]
  precondition(abs(fitted.bounds.width / fitted.bounds.height - 800.0 / 600.0) < 0.001)
  precondition(fitted.masksToBounds && defaults.bool(forKey: "fitEntireScene"))
  precondition(app.settingsMenu.item(withTitle: "Wallpaper Settings…")?.isHidden == false)
  precondition(app.desktops.first?.timer?.isValid == true)
  let customise = app.settingsMenu.item(withTitle: "Customise Wallpaper…")!
  precondition(!customise.isHidden)
  let previous = app.desktops[0]
  var tweaks = Appearance()
  tweaks.colours.hue = 60
  tweaks.framing.flipY = true
  app.applyAppearance(tweaks, to: rootURL)
  precondition(app.desktops[0] === previous && fitted.affineTransform().d == -1)
  precondition(app.desktops.allSatisfy { $0.appearance == tweaks })
  tweaks.framing.layout = .stretch
  app.applyAppearance(tweaks, to: rootURL)
  let until = Date().addingTimeInterval(2)
  while app.desktops[0] === previous && Date() < until {
    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
  }
  precondition(app.desktops[0] !== previous && previous.timer?.isValid == false)
  precondition(app.settingsMenu.item(at: fit)?.isHidden == true)
  app.stop()
  precondition(customise.isHidden)
  app.open(manifest)
  waitForLoad()
  precondition(app.project?.settings.values["mode"] as? String == "2")
  precondition(app.desktops.first?.appearance == tweaks)
  app.applyAppearance(.init(), to: rootURL)
  precondition(app.desktops.first?.appearance == tweaks)
  app.applyAppearance(.init(), to: manifest)
  app.stop()
  app.open(rootURL, edits: [:])
  waitForLoad()
  precondition(app.project?.settings.values["mode"] as? String == "1")
  precondition(app.desktops.first?.appearance == .init())
  precondition(defaults.object(forKey: Project.settingsKey(rootURL)) == nil)
  app.stop()
  let web = assets.root.appendingPathComponent("custom-web")
  try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
  let webInfo: JSON = ["type": "web", "file": "index.html", "general": ["properties": properties]]
  try JSONSerialization.data(withJSONObject: webInfo).write(
    to: web.appendingPathComponent("project.json"))
  let html =
    "<script>window.wallpaperPropertyListener={applyUserProperties:p=>document.title=p.caption.value}</script>"
  try Data(html.utf8).write(to: web.appendingPathComponent("index.html"))
  app.open(web, edits: ["caption": "Updated"])
  waitForLoad()
  let deadline = Date().addingTimeInterval(6)
  while app.desktops.first?.web?.title != "Updated" && Date() < deadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
  }
  precondition(app.desktops.first?.web?.title == "Updated")
  print("SceneScript bounds, hover, time, settings persistence, reset and web properties passed")
}

@MainActor
private func testOverlays(_ assets: Assets) throws {
  let binding: JSON = [
    "script": "let t = new Date(); t.getHours(); t.getMinutes();",
    "scriptproperties": ["showSeconds": true, "use24hFormat": false, "delimiter": "-"],
  ]
  let object: JSON = [
    "text": binding, "size": "280 64", "origin": "300 200 0", "font": "missing.ttf",
  ]
  let clock = SceneClock(object, assets: assets)!
  let canvas = CALayer()
  canvas.frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
  let safe = CGRect(x: 60, y: 70, width: 1140, height: 700)
  let overlay = ClockLayer(clock, in: canvas, size: canvas.bounds.size, scale: 1)
  let original = overlay.layer.frame
  overlay.keepVisible(in: safe)
  precondition(overlay.layer.frame == original)
  overlay.layer.position = CGPoint(x: 1240, y: 790)
  overlay.keepVisible(in: safe)
  precondition(safe.insetBy(dx: 16, dy: 16).contains(overlay.layer.frame))
  precondition(overlay.layer.frame.size == original.size)
  let adjusted = overlay.layer.position
  overlay.update(Date(timeIntervalSince1970: 123))
  precondition(overlay.layer.position == adjusted)
  overlay.layer.position = .zero
  overlay.layer.setAffineTransform(CGAffineTransform(rotationAngle: 0.25).scaledBy(x: 7, y: 7))
  overlay.keepVisible(in: safe)
  precondition(safe.contains(overlay.layer.frame))
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = TimeZone(secondsFromGMT: 0)!
  precondition(clock.string(Date(timeIntervalSince1970: 123), calendar: calendar) == "12-02-03")
  precondition(clock.string(Date(timeIntervalSince1970: 46800), calendar: calendar) == "01-00-00")
  let rope: JSON = [
    "renderer": [["name": "rope"]], "controlpoint": [["id": 0, "flags": 1]],
    "emitter": [["name": "sphererandom", "rate": 30]],
    "initializer": [["name": "lifetimerandom", "max": 1]],
  ]
  try JSONSerialization.data(withJSONObject: rope).write(
    to: assets.root.appendingPathComponent("line.json"))
  let description: JSON = ["objects": [object, ["particle": "line.json"]]]
  let scene = try Scene(description, assets)
  let report = Compatibility.analyze(description, assets)
  precondition(report.status == .partial && report.missing.isEmpty && scene.skipped == 0)
  let desktop = Desktop(NSScreen.main!, .scene(scene), show: false)
  defer { desktop.close() }
  let timer = desktop.clockTimer
  precondition(timer?.timeInterval == 1)
  desktop.setPlayback(paused: true, fps: 30)
  precondition(timer?.isValid == false && desktop.timer?.isValid == false)
  desktop.setPlayback(paused: false, fps: 30)
  precondition(desktop.clockTimer?.isValid == true && desktop.timer?.isValid == true)
  precondition(
    desktop.overlays.clocks.count == 1 && desktop.overlays.ribbons.count == 1
      && desktop.trails.isEmpty)
  let fallback = CALayer()
  fallback.frame = desktop.sceneRoot!.bounds
  let line = PointerRope(
    in: fallback, width: 6, lifetime: 1,
    color: CGColor(red: 1, green: 1, blue: 1, alpha: 1), gain: 1, additive: false)
  let clockLayer = desktop.overlays.clocks[0].layer
  let bounds = clockLayer.path!.boundingBoxOfPath
  precondition(
    abs(bounds.midX - clockLayer.bounds.midX) < 0.1
      && abs(bounds.midY - clockLayer.bounds.midY) < 0.1)
  let strokes = fallback.sublayers!.flatMap { $0.sublayers ?? [] }
    .compactMap { $0 as? CAShapeLayer }
  line.update(CGPoint(x: 10, y: 10), time: 0)
  line.update(CGPoint(x: 210, y: 90), time: 0.1)
  precondition(strokes.contains { $0.path?.boundingBox.width == 200 })
  line.update(CGPoint(x: 210, y: 90), time: 1.5)
  precondition(strokes.allSatisfy { $0.path == nil })
  line.update(nil, time: 1.6)
  line.update(CGPoint(x: 400, y: 90), time: 1.7)
  precondition(strokes.allSatisfy { $0.path == nil })
  testSoftTrail()
  try testRibbon()
  print("Clock formatting, soft pointer trail, rounded turns, fade and display exit passed")
}

@MainActor
private func testSoftTrail() {
  let root = CALayer()
  root.frame = CGRect(x: 0, y: 0, width: 128, height: 128)
  let rope = PointerRope(
    in: root, width: 8, lifetime: 1, color: CGColor(red: 1, green: 0.5, blue: 0.2, alpha: 1),
    gain: 2, additive: true)
  rope.update(CGPoint(x: 8, y: 64), time: 0)
  rope.update(CGPoint(x: 96, y: 64), time: 0.02)
  rope.update(CGPoint(x: 96, y: 112), time: 0.04)
  let context = CGContext(
    data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 512,
    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  root.render(in: context)
  let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
  func alpha(_ x: Int, _ y: Int) -> Int { Int(bytes[(127 - y) * 512 + x * 4 + 3]) }
  let profile = (0...9).map { alpha(32, 64 + $0) }
  precondition(profile[0] > 180 && profile[9] == 0)
  for (inner, outer) in zip(profile, profile.dropFirst()) {
    precondition(inner >= outer && inner - outer < 100, "Hard trail edge: \(profile)")
  }
  // The curve cuts inside the right-angle turn but still reaches the pointer.
  precondition(alpha(91, 69) > 150 && alpha(96, 64) < 60)
  precondition(alpha(96, 112) > 150)
}
