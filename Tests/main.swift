import AVFoundation
import AppKit
import SwiftUI
import WebKit

func word(_ value: Int) -> Data {
  withUnsafeBytes(of: UInt32(value)) { Data($0) }
}
func string(_ s: String) -> Data { word(s.utf8.count) + Data(s.utf8) }
func words(_ values: [Int]) -> Data { values.reduce(Data()) { $0 + word($1) } }

func fixture(_ root: URL) throws {
  let header = Data("TEXV0005\0TEXI0001\0".utf8)
  let tex = header + words([0, 4, 2, 1, 2, 1, 0]) + Data("TEXB0002\0".utf8)
  let pixels = words([1, 1, 2, 1, 1, 8, 9]) + Data([0x80, 255, 0, 0, 255, 0, 255, 0, 255])
  let frames =
    Data("TEXS0001\0".utf8)
    + words([2, 0, 0x3f00_0000, 0, 0, 1, 0, 0, 1, 0, 0x3f00_0000, 1, 0, 1, 0, 0, 1])
  let files = [
    (
      "scene.json",
      Data(
        #"{"general":{"orthogonalprojection":{"width":800,"height":600}},"objects":[{"image":"models/test.json","origin":"400 300 0","size":"800 600"}]}"#
          .utf8)
    ),
    ("models/test.json", Data(#"{"material":"materials/test.json"}"#.utf8)),
    ("materials/test.json", Data(#"{"passes":[{"textures":["test"]}]}"#.utf8)),
    ("materials/test.tex", tex + pixels + frames),
  ]
  var index = string("PKGV0001") + word(files.count)
  var payload = Data()
  for (name, data) in files {
    index += string(name) + words([payload.count, data.count])
    payload += data
  }
  try (index + payload).write(to: root.appendingPathComponent("scene.pkg"))
  try Data(#"{"type":"Scene","file":"scene.json","title":"Test"}"#.utf8).write(
    to: root.appendingPathComponent("project.json"))
  let bc = header + words([7, 0, 4, 4, 4, 4, 0]) + Data("TEXB0001\0".utf8)
  let decoded = try Texture(bc + words([1, 1, 4, 4, 8, 0xf800, 0]))
  let bytes = decoded.images[0].dataProvider!.data!
  precondition(CFDataGetBytePtr(bytes)[0] == 255)
}

func movie(_ url: URL) throws {
  let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
  let input = AVAssetWriterInput(
    mediaType: .video,
    outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 128, AVVideoHeightKey: 128,
    ])
  let adaptor = AVAssetWriterInputPixelBufferAdaptor(
    assetWriterInput: input, sourcePixelBufferAttributes: nil)
  writer.add(input)
  precondition(writer.startWriting())
  writer.startSession(atSourceTime: .zero)
  var buffer: CVPixelBuffer?
  precondition(
    CVPixelBufferCreate(nil, 128, 128, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
  let deadline = Date().addingTimeInterval(10)
  for i in 0..<3 {
    while !input.isReadyForMoreMediaData && writer.status == .writing && Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.005))
    }
    guard input.isReadyForMoreMediaData else {
      writer.cancelWriting()
      throw Failure("H.264 fixture writer did not become ready.")
    }
    precondition(
      adaptor.append(buffer!, withPresentationTime: CMTime(value: Int64(i), timescale: 4)))
  }
  input.markAsFinished()
  let done = DispatchSemaphore(value: 0)
  writer.finishWriting { done.signal() }
  precondition(done.wait(timeout: .now() + 10) == .success && writer.status == .completed)
}

try MainActor.assumeIsolated {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  try fixture(root)
  _ = NSApplication.shared
  let project = try Project(root)
  let assets = try Assets(root)
  try testEffects(assets)
  try testPerformance(assets)
  try testInteraction(assets)
  let packed = try json(assets.read("scene.json"))
  precondition(Compatibility.analyze(packed, assets).status == .compatible)
  let image: JSON = [
    "image": "models/test.json", "parallaxDepth": "2 1",
    "effects": [["file": "effects/water/effect.json"]], "origin": ["script": "unused"],
  ]
  let general: JSON = ["cameraparallax": true, "cameraparallaxmouseinfluence": 0.5]
  let partial = Compatibility.analyze(
    ["general": general, "objects": [image, ["particle": "test"]]], assets)
  precondition(partial.status == .partial && partial.supported.contains("Mouse parallax"))
  precondition(
    partial.missing == ["Particles", "SceneScript"])
  precondition(partial.supported.contains("Metal approximation: water"))
  try Data(#"{"material":"materials/test.json","puppet":"mesh.json"}"#.utf8)
    .write(to: root.appendingPathComponent("puppet.json"))
  let puppet = Compatibility.analyze(["objects": [["image": "puppet.json"]]], assets)
  precondition(puppet.status == .partial && puppet.missing == ["Puppet animation"])
  precondition(
    Compatibility.analyze(["objects": [["text": "test"]]], assets).status == .unsupported)
  precondition(Scene.mouseDepth(image, general: general) == CGPoint(x: 1, y: 0.5))
  let left = CGRect(x: -1200, y: 100, width: 1200, height: 800)
  precondition(Desktop.normalized(CGPoint(x: -900, y: 500), in: left) == CGPoint(x: 0.25, y: 0.5))
  precondition(Desktop.normalized(.zero, in: left) == nil)
  guard case .scene(let scene) = project.content else { fatalError() }
  precondition(scene.items[0].texture.images.count == 2 && scene.items[0].texture.duration == 1)
  precondition((try? localFile("../escape", in: root)) == nil)
  try (string("PKGV0001") + word(1) + string("broken") + words([0, 200])).write(
    to: root.appendingPathComponent("scene.pkg"))
  precondition((try? Project(root)) == nil)
  print("Package, LZ4, sprite, Metal BC1 and malformed input checks passed")

  guard let screen = NSScreen.main else { throw Failure("No display") }
  let desktop = Desktop(screen, project.content, show: false)
  precondition(
    desktop.window.ignoresMouseEvents
      && desktop.window.level.rawValue < Int(CGWindowLevelForKey(.desktopIconWindow)))
  precondition(
    desktop.sceneRoot!.sublayers!.first!.animation(forKey: "sprites") != nil)
  desktop.close()
  let url = root.appendingPathComponent("test.mp4")
  try movie(url)
  let catalog = Wallpaper.scan([root, root])
  precondition(catalog.items.count == 1 && catalog.issues.isEmpty)
  let entry = catalog.items[0]
  var reports: [Compatibility.Status] = []
  Task {
    for item in [entry, Wallpaper(url: url, title: "Test", type: "Video", movie: url)] {
      reports.append(await Compatibility.inspect(item).status)
    }
  }
  let scanEnd = Date().addingTimeInterval(5)
  while reports.count < 2 && Date() < scanEnd {
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
  }
  precondition(reports == [.unknown, .compatible])
  print("Compatibility analysis and multi-display coordinates passed")
  precondition(entry.id == Wallpaper.key(root.appendingPathComponent("project.json")))
  precondition(entry.matches("test", filter: "Scene", favorites: []))
  precondition(!entry.matches("", filter: "Video", favorites: []))
  precondition(entry.matches("", filter: "Favorites", favorites: [entry.id]))
  let workshop = root.appendingPathComponent("431960")
  let good = workshop.appendingPathComponent("12345")
  let broken = workshop.appendingPathComponent("98765")
  try fm.createDirectory(at: good, withIntermediateDirectories: true)
  try fm.createDirectory(at: broken, withIntermediateDirectories: true)
  try Data(#"{"title":"Twilight","type":"web","tags":["Nature"],"preview":"../escape.jpg"}"#.utf8)
    .write(to: good.appendingPathComponent("project.json"))
  try Data("{".utf8).write(to: broken.appendingPathComponent("project.json"))
  try fm.copyItem(at: url, to: workshop.appendingPathComponent("clouds.mp4"))
  let mixed = Wallpaper.scan([workshop, good])
  precondition(
    mixed.items.count == 2 && mixed.issues.count == 1, "\(mixed.items.map(\.id)) \(mixed.issues)")
  precondition(mixed.items[0].movie != nil && mixed.items[1].preview == nil)
  precondition(mixed.items[1].matches("nature", filter: "Web", favorites: []))
  precondition(mixed.items[1].matches("12345", filter: "All", favorites: []))
  let link = "https://steamcommunity.com/sharedfiles/filedetails/?id=12345&searchtext=test"
  precondition(Workshop.itemID(link) == 12345 && Workshop.itemID(" 12345\n") == 12345)
  for invalid in [
    "0", "123;exit", "https://example.com/workshop/filedetails/?id=1",
    "https://steamcommunity.com/sharedfiles/filedetails/?id=123%20abc",
  ] {
    precondition(Workshop.itemID(invalid) == nil)
  }
  let command = root.appendingPathComponent("test.command")
  let mock = """
    steamcmd() {
      [[ "$1" == '+@sSteamCmdForcePlatformType' && "$2" == windows && "$3" == '+force_install_dir' ]]
      [[ "$4" == "$HOME/Library/Application Support/MacWallpaperEngine/SteamCMD" ]]
      [[ "$5" == '+login' && "$6" == tester && "$7" == '+workshop_download_item' ]]
      [[ "$#" == 67 || "$#" == 10 ]]
      shift 6
      while (( $# > 1 )); do
        [[ "$1" == +workshop_download_item && "$2" == 431960 ]]
        folder="steamapps/workshop/content/431960/$3"
        mkdir -p "$folder"
        echo '{"title":"Downloaded","type":"Video"}' > "$folder/project.json"
        shift 3
      done
      [[ "$1" == +quit ]]
    }
    """
  let batch = Array(UInt64(12345)...12365)
  let script = mock + "\n" + Workshop.script(for: batch, install: false)
  try Data(script.utf8).write(to: command)
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/bin/bash")
  process.arguments = [command.path]
  process.environment = ["HOME": root.path]
  let input = Pipe()
  process.standardInput = input
  process.standardOutput = FileHandle.nullDevice
  try process.run()
  input.fileHandleForWriting.write(Data("tester\n".utf8))
  input.fileHandleForWriting.closeFile()
  process.waitUntilExit()
  precondition(process.terminationStatus == 0 && !fm.fileExists(atPath: command.path))
  let downloaded = root.appendingPathComponent(
    "Library/Application Support/MacWallpaperEngine/SteamCMD/steamapps/workshop/content/431960")
  precondition(Wallpaper.scan([downloaded]).items.compactMap(\.workshopID).sorted() == batch)
  print("Workshop links, simulated SteamCMD download and import passed")
  let listing = WKWebView()
  listing.loadHTMLString(
    """
    <div class="workshopItemSubscription " id="Subscription12345">
      <span class="workshopItemTitle">Twilight</span>
    </div>
    <div>Showing 1-1 of 2 entries</div>
    """, baseURL: SubscriptionSync.url)
  let deadline = Date().addingTimeInterval(8)
  while listing.isLoading && Date() < deadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
  }
  var extracted: JSON?
  listing.evaluateJavaScript(SubscriptionSync.extract, in: nil, in: .defaultClient) {
    result in extracted = (try? result.get()) as? JSON
  }
  while extracted == nil && Date() < deadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
  }
  guard let first = extracted else { throw Failure("Missing WebKit subscription fixture.") }
  var sync = SubscriptionSync()
  guard let page2 = try sync.append(first, from: SubscriptionSync.url) else {
    throw Failure("Expected a second page.")
  }
  precondition(page2.absoluteString.contains("p=2"))
  precondition(!SubscriptionSync.isListing(URL(string: "https://steamcommunity.com/login/home/")!))
  var repeated = sync
  do {
    _ = try repeated.append(first, from: page2)
    fatalError("Accepted repeated page")
  } catch {}
  let second: JSON = [
    "page": 2, "end": 2, "total": 2, "next": false,
    "items": [["id": "9007199254740993", "title": "Sunrise"]],
  ]
  let final = try sync.append(second, from: page2)
  precondition(
    final == nil && sync.items.count == 2 && sync.items.last?.id == 9_007_199_254_740_993)
  let installed = Set(mixed.items.compactMap(\.workshopID))
  precondition(sync.items.filter { !installed.contains($0.id) }.map(\.title) == ["Sunrise"])
  print("WebKit subscription extraction, pagination and missing wallpaper matching passed")
  let library = Library()
  library.items = catalog.items + mixed.items
  let suite = "MenuVisibilityTest.\(UUID().uuidString)"
  let preferences = UserDefaults(suiteName: suite)!
  defer { preferences.removePersistentDomain(forName: suite) }
  let controller = App(defaults: preferences, showDesktops: false)
  // The original package was intentionally damaged by a parser check above.
  try testAppearance(project, preferences)
  controller.configureMenu()
  let menu = controller.settingsMenu
  controller.menuNeedsUpdate(menu)
  precondition(controller.status.isVisible)
  let visibilityIndex = menu.indexOfItem(withTitle: "Hide Menu Bar Icon")
  precondition(visibilityIndex >= 0)
  menu.performActionForItem(at: visibilityIndex)
  precondition(!controller.status.isVisible && preferences.bool(forKey: "hideMenuBarIcon"))
  let reopened = App(defaults: preferences)
  precondition(!reopened.status.isVisible)
  controller.menuNeedsUpdate(menu)
  precondition(menu.item(at: visibilityIndex)?.title == "Show Menu Bar Icon")
  menu.performActionForItem(at: visibilityIndex)
  precondition(controller.status.isVisible && !preferences.bool(forKey: "hideMenuBarIcon"))
  NSStatusBar.system.removeStatusItem(controller.status)
  NSStatusBar.system.removeStatusItem(reopened.status)
  print("Menu bar visibility, persistence and restoration passed")
  let gallery = NSHostingView(
    rootView: LibraryView(library: library, settingsMenu: menu, apply: { _ in }, stop: {}))
  gallery.frame = NSRect(x: 0, y: 0, width: 960, height: 660)
  gallery.layoutSubtreeIfNeeded()
  print("Library discovery, filtering and SwiftUI layout passed")
  let wakeCenter = NotificationCenter()
  controller.observeWake(on: wakeCenter)
  controller.project = try Project(url)
  controller.refresh()
  testPause(controller, center: wakeCenter)
  defer { controller.stop() }
  for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
    let previous = controller.desktops[0]
    previous.player?.pause()
    wakeCenter.post(name: name, object: nil)
    let deadline = Date().addingTimeInterval(4)
    while controller.desktops.first === previous && Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    precondition(controller.desktops.count == NSScreen.screens.count)
    precondition(controller.desktops[0] !== previous && previous.looper?.status == .cancelled)
  }
  let video = controller.desktops[0]
  let web = Desktop(screen, try Project(URL(fileURLWithPath: "Aurora.html")).content, show: false)
  defer {
    web.close()
  }
  let end = Date().addingTimeInterval(12)
  while Date() < end && (web.web?.title != "Aurora" || video.looper!.loopCount < 1) {
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
  }
  guard web.web?.title == "Aurora", video.looper!.loopCount >= 1 else {
    throw Failure("Web title: \(web.web?.title ?? "-"); video loops: \(video.looper!.loopCount)")
  }
  print("Hidden desktop window, WebKit and H.264 loop checks passed")
  testMediaAppearance(video, web)
  web.setWebInput(motion: true, clicks: false)
  precondition(web.window.ignoresMouseEvents && web.timer != nil)
  web.updatePointer(CGPoint(x: screen.frame.midX, y: screen.frame.midY))
  var moved = false
  web.web?.evaluateJavaScript(
    "document.querySelector('canvas').style.transform.includes('translate')"
  ) {
    result, _ in moved = result as? Bool == true
  }
  let moveEnd = Date().addingTimeInterval(3)
  while !moved && Date() < moveEnd { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
  precondition(moved)
  web.setWebInput(motion: false, clicks: true)
  precondition(!web.window.ignoresMouseEvents && web.timer == nil)
  web.setWebInput(motion: false, clicks: false)
  precondition(web.window.ignoresMouseEvents && web.timer == nil)
  print("Web mouse movement and click mode switching passed")
  wakeCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
  controller.stop()
  RunLoop.current.run(until: Date().addingTimeInterval(1))
  precondition(controller.desktops.isEmpty)
  print("System and display wake recovery and Stop during wake passed")
  controller.project = try Project(URL(fileURLWithPath: "Aurora.html"))
  controller.refresh()
  let clicks = menu.indexOfItem(withTitle: "Enable Web Clicks for 30 Seconds")
  let motion = menu.indexOfItem(withTitle: "Share Pointer Movement with Web Wallpaper")
  precondition(clicks >= 0 && motion >= 0 && menu.item(at: clicks)?.isHidden == false)
  menu.performActionForItem(at: motion)
  precondition(controller.desktops.allSatisfy { $0.timer != nil && $0.window.ignoresMouseEvents })
  menu.performActionForItem(at: clicks)
  precondition(controller.desktops.allSatisfy { !$0.window.ignoresMouseEvents })
  testWebPause(controller)
  controller.refresh()
  precondition(controller.desktops.allSatisfy { $0.window.ignoresMouseEvents })
  controller.stop()
  precondition(menu.item(at: clicks)?.isHidden == true && menu.item(at: motion)?.state == .off)
  print("Web input menu and reset checks passed")
  try testSwitches(controller, scene: project, movie: url)
}
