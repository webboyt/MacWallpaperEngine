import AVFoundation
import SwiftUI
import WebKit

@MainActor
private func waitForPlayback(
  _ condition: () -> Bool, file: StaticString = #file, line: UInt = #line
) {
  let end = Date().addingTimeInterval(5)
  while !condition() && Date() < end {
    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
  }
  precondition(condition(), "Playback timeout", file: file, line: line)
}

@MainActor
func testPerformance(_ assets: Assets) throws {
  let balanced = PlaybackSettings()
  let battery = PowerState(onBattery: true)
  let low = PowerState(onBattery: true, lowPower: true)
  precondition(balanced.profile == .balanced && balanced.fps(on: .init(), maximum: 120) == 30)
  precondition(balanced.fps(on: battery, maximum: 120) == 30)
  precondition(balanced.fps(on: low, maximum: 120) == 15)
  let high = PlaybackSettings.Profile.quality.settings!
  precondition(high.fps(on: .init(), maximum: 120) == 120)
  precondition(high.fps(on: battery, maximum: 50) == 50)
  precondition(high.fps(on: .init(), maximum: 0) == 60)
  var settings = PlaybackSettings.Profile.saver.settings!
  precondition(settings.fps(on: .init(), maximum: 60) == 24)
  precondition(settings.fps(on: battery, maximum: 60) == 15)
  settings.reduceInLowPower = false
  settings.battery = .sixty
  precondition(settings.profile == .custom && settings.fps(on: low, maximum: 120) == 60)
  let suite = "PlaybackTest.\(UUID())"
  let defaults = UserDefaults(suiteName: suite)!
  defer { defaults.removePersistentDomain(forName: suite) }
  settings.save(defaults)
  precondition(PlaybackSettings.load(defaults) == settings)
  defaults.set(Data("{}".utf8), forKey: "playbackSettings")
  precondition(PlaybackSettings.load(defaults) == balanced)
  let editor = NSHostingView(rootView: PerformanceEditor(settings, apply: { _ in }, done: {}))
  editor.frame.size = editor.fittingSize
  editor.layoutSubtreeIfNeeded()
  precondition(editor.fittingSize.width >= 440)
  let left = CGRect(x: -1300, y: -90, width: 1300, height: 800)
  let right = CGRect(x: 0, y: 0, width: 1920, height: 1080)
  let screens: [CGDirectDisplayID: CGRect] = [1: left, 2: right]
  func window(_ pid: Int32, level: Int = 0, alpha: Double = 1) -> NSDictionary {
    [
      kCGWindowOwnerPID: pid, kCGWindowLayer: level, kCGWindowAlpha: alpha,
      kCGWindowBounds: left.dictionaryRepresentation,
    ]
  }
  let other = getpid() + 1
  let bounds = PlaybackPolicy.coveringWindows([
    window(getpid()), window(other, level: 3), window(other, alpha: 0.2), window(other),
  ])
  precondition(bounds == [left])
  let covered = PlaybackPolicy.coveredDisplays(
    screens, windows: [left, right.insetBy(dx: 0, dy: 30)])
  precondition(covered == [1])
  let policy = PlaybackPolicy(settings: settings, covered: covered)
  precondition(policy.paused(1) && !policy.paused(2))

  // A static Metal pass should stop scheduling work after its first frame.
  let model = "static.json"
  try Data(#"{"material":"still.json"}"#.utf8).write(to: assets.root.appendingPathComponent(model))
  try Data(#"{"passes":[{"textures":["still"]}]}"#.utf8).write(
    to: assets.root.appendingPathComponent("still.json"))
  let tex =
    Data("TEXV0005\0TEXI0001\0".utf8) + words([9, 0, 2, 1, 2, 1, 0])
    + Data("TEXB0001\0".utf8) + words([1, 2, 2, 1, 2]) + Data([0, 255]) + words([1, 1, 1])
  precondition((try? Texture(tex)) == nil)
  try (tex + Data([127])).write(to: assets.root.appendingPathComponent("materials/still.tex"))
  let bloom: JSON = ["file": "effects/bloom/effect.json"]
  let swing: JSON = ["file": "effects/swing/effect.json"]
  let layer: JSON = ["image": model, "size": "64 64", "effects": [bloom, swing]]
  let scene = try Scene(
    ["objects": [layer], "general": ["orthogonalprojection": ["width": 2048, "height": 2048]]],
    assets)
  let stack = scene.items[0].effects!
  var edit = Appearance()
  edit.motion.effects[stack.controls[1].id] = .init(enabled: false)
  precondition(!stack.adjusted(edit.motion).animated)
  let desktop = Desktop(NSScreen.main!, .scene(scene), show: false, appearance: edit)
  defer { desktop.close() }
  precondition(desktop.timer?.isValid == true)
  waitForPlayback { desktop.timer?.isValid == false }
  desktop.preview(.init())
  precondition(desktop.timer?.isValid == true)
  let old = desktop.timer
  desktop.setPlayback(paused: false, fps: 15)
  precondition(old?.isValid == false && desktop.timer?.isValid == true && desktop.fps == 15)
  let root = desktop.sceneRoot!
  for _ in 0..<12 {
    desktop.setPlayback(paused: true, fps: 30)
    let frozen = root.convertTime(CACurrentMediaTime(), from: nil)
    precondition(root.speed == 0 && desktop.timer?.isValid == false)
    RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    precondition(root.convertTime(CACurrentMediaTime(), from: nil) == frozen)
    desktop.setPlayback(paused: false, fps: 24)
    precondition(abs(root.convertTime(CACurrentMediaTime(), from: nil) - frozen) < 0.1)
    precondition(root.speed == 1 && desktop.timer?.isValid == true)
  }
  desktop.preview(edit)
  waitForPlayback { desktop.timer?.isValid == false }
  desktop.close()
  desktop.setPlayback(paused: false, fps: 60)
  precondition(desktop.timer?.isValid == false && desktop.sceneRoot == nil)
  let clock: JSON = [
    "text": [
      "script": "let t = new Date(); t.getHours(); t.getMinutes();",
      "scriptproperties": ["showSeconds": false, "use24hFormat": true],
    ] as JSON
  ]
  let time = Desktop(NSScreen.main!, .scene(try Scene(["objects": [clock]], assets)), show: false)
  precondition(time.timer == nil && time.clockTimer?.timeInterval == 60)
  time.close()
  precondition(time.clockTimer?.isValid == false)
  print(
    "Performance profiles, display coverage, idle Metal timer and repeated scene pause/resume passed"
  )
}

@MainActor
func testPause(_ app: App, center: NotificationCenter) {
  let menu = app.settingsMenu
  let pause = menu.indexOfItem(withTitle: "Pause Wallpaper")
  precondition(pause >= 0 && menu.indexOfItem(withTitle: "Performance…") >= 0)
  let first = app.desktops[0]
  let queue = first.player!
  app.applicationDidChangeScreenParameters(
    Notification(name: NSApplication.didChangeScreenParametersNotification))
  precondition(app.desktops[0] === first)
  app.updateCoverage([first.displayID])
  precondition(first.paused && queue.rate == 0)
  app.updateSettings(PlaybackSettings(pauseOnBattery: true, pauseFullscreen: false))
  precondition(!first.paused && first.player === queue)
  app.updatePower(.init(onBattery: true))
  precondition(first.paused && queue.rate == 0)
  menu.performActionForItem(at: pause)
  app.updatePower(.init())
  precondition(first.paused && menu.item(at: pause)?.title == "Resume Wallpaper")
  app.sessionChanged(Notification(name: Notification.Name("com.apple.screenIsLocked")))
  menu.performActionForItem(at: pause)
  precondition(first.paused)
  center.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
  app.sessionChanged(Notification(name: Notification.Name("com.apple.screenIsUnlocked")))
  precondition(first.paused)
  center.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
  precondition(!first.paused && first.player === queue)
  waitForPlayback { queue.rate > 0 }
  center.post(name: NSWorkspace.willSleepNotification, object: nil)
  center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
  precondition(first.paused && queue.rate == 0)
  center.post(name: NSWorkspace.didWakeNotification, object: nil)
  precondition(app.policy.displaysAsleep)
  menu.performActionForItem(at: pause)
  center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
  app.applicationDidChangeScreenParameters(
    Notification(name: NSApplication.didChangeScreenParametersNotification))
  waitForPlayback { app.desktops.first !== first }
  precondition(app.desktops.allSatisfy { $0.paused && $0.player?.rate == 0 })
  menu.performActionForItem(at: pause)
  app.updateSettings(.init())
  precondition(app.desktops.allSatisfy { !$0.paused })
  print("Video pause, overlapping automatic reasons, manual pause across wake and resume passed")
}

@MainActor
func testWebPause(_ app: App) {
  let desktop = app.desktops[0]
  let web = desktop.web!
  let menu = app.settingsMenu
  let pause = menu.indexOfItem(withTitle: "Pause Wallpaper")
  waitForPlayback { web.title == "Aurora" && !web.isLoading }
  menu.performActionForItem(at: pause)
  precondition(desktop.paused && desktop.window.ignoresMouseEvents && desktop.timer == nil)
  waitForPlayback { web.isHidden && web.url?.isFileURL == false && !web.isLoading }
  menu.performActionForItem(at: pause)
  waitForPlayback { web.title == "Aurora" && !web.isLoading && !web.isHidden }
  precondition(desktop.timer?.isValid == true && desktop.window.ignoresMouseEvents)
  app.updatePower(.init(lowPower: true))
  precondition(desktop.fps == 15 && desktop.web === web)
  app.updatePower(.init())
  menu.performActionForItem(at: pause)
  menu.performActionForItem(at: pause)
  RunLoop.current.run(until: Date().addingTimeInterval(0.65))
  precondition(!desktop.paused && !web.isHidden && web.url?.isFileURL == true)
  print("Web unload, resume, click safety and stale snapshot cancellation passed")
}

@MainActor
func testSwitches(_ app: App, scene: Project, movie: URL) throws {
  let video = try Project(movie)
  let web = try Project(URL(fileURLWithPath: "Aurora.html"))
  let released = NSHashTable<Desktop>.weakObjects()
  for i in 0..<24 {
    autoreleasepool {
      app.project = [scene, video, web][i % 3]
      app.refresh()
      for desktop in app.desktops {
        released.add(desktop)
        if i.isMultiple(of: 2) { desktop.setPlayback(paused: true, fps: 15) }
      }
      RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
  }
  app.stop()
  waitForPlayback { released.allObjects.isEmpty }
  // A superseded load must never install its result over a later selection.
  for _ in 0..<12 { app.open(movie) }
  app.open(web.source)
  waitForPlayback { app.project?.source == web.source }
  app.stop()
  precondition(app.desktops.isEmpty && app.project == nil)
  print("24 playback switches, desktop release and superseded load cancellation passed")
}
