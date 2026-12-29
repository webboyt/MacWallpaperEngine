import AVFoundation
import AppKit
import ServiceManagement
import SwiftUI
import WebKit

// Keep large decodes serial without losing cancellation on the queue hop.
private actor ProjectLoader {
  func load(_ url: URL, overrides: JSON) throws -> Project {
    try Task.checkCancellation()
    return try autoreleasepool { try Project(url, overrides: overrides) }
  }
}

private final class WallpaperBrowser: WKWebView, WKNavigationDelegate {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  var framing = Appearance.Framing()

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { applyFraming() }

  // Keep the responsive viewport intact. CSS transforms also map native clicks
  // through WebKit's hit testing. Only bounded numbers cross into the page.
  func applyFraming() {
    let script = """
      globalThis.wallpaperFrameStyle?.remove();
      if (sx !== 1 || sy !== 1 || x !== 0 || y !== 0) {
        const style = document.createElement('style');
        style.textContent = `:root { scale: ${sx} ${sy} !important; translate: ${x}vw ${-y}vh !important; transform-origin: center !important; }`;
        document.documentElement.append(style);
        globalThis.wallpaperFrameStyle = style;
      }
      """
    callAsyncJavaScript(
      script,
      arguments: [
        "sx": framing.scaleX, "sy": framing.scaleY,
        "x": framing.x, "y": framing.y,
      ], in: nil, in: .defaultClient, completionHandler: nil)
  }
}

@MainActor
final class Desktop {
  let window: NSWindow
  var player: AVQueuePlayer?
  var looper: AVPlayerLooper?
  var timer: Timer?
  var web: WKWebView?
  private var webPage: (file: URL, folder: URL)?
  private var still: NSImageView?
  private var snapshotTimeout: Task<Void, Never>?
  private var navigation = 0
  private var shareMotion = false
  private(set) var paused = false
  private var closed = false
  private(set) var fps = 30
  let displayID: CGDirectDisplayID
  let maximumFPS: Int
  var moving: [(CALayer, CGPoint, CGPoint)] = []
  private var surfaces = [EffectSurface]()
  var trails = [CAEmitterLayer]()
  private var scripts = [ScriptLayer]()
  let overlays = SceneOverlays()
  private(set) var sceneRoot: CALayer?
  private var reframe: ((Appearance.Framing) -> Void)?
  private var video: AVPlayerLayer?
  private var videoSize: NSKeyValueObservation?
  private(set) var appearance: Appearance
  private(set) var clockTimer: Timer?
  private let startTime = CACurrentMediaTime()
  weak var audio: SceneAudio? {
    didSet {
      if oldValue !== audio && surfaces.contains(where: \.reactive) { scheduleFrames() }
    }
  }
  private var lastPointer: CGPoint?
  private var sendingMove = false
  private let frame: CGRect
  private let visibleFrame: CGRect
  private let backingScale: CGFloat
  private let normalLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)

  init(
    _ screen: NSScreen, _ content: Project.Content, show: Bool = true, fitScene: Bool = false,
    appearance: Appearance = .init(), paused: Bool = false, fps: Int = 30
  ) {
    self.appearance = appearance
    displayID = screen.displayID
    maximumFPS = screen.maximumFramesPerSecond
    self.fps = max(1, fps)
    let rect = screen.frame
    frame = rect
    visibleFrame = screen.visibleFrame
    backingScale = screen.backingScaleFactor
    window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
    window.setFrame(rect, display: false)
    window.level = normalLevel
    window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
    window.ignoresMouseEvents = true
    window.hasShadow = false
    window.backgroundColor = .black
    window.isReleasedWhenClosed = false
    let view = window.contentView!
    view.wantsLayer = true
    let root = view.layer!
    if appearance.colours != .init() { view.contentFilters = appearance.colours.filters() }
    switch content {
    case .video(let file):
      let queue = AVQueuePlayer()
      queue.isMuted = true
      player = queue
      looper = AVPlayerLooper(player: queue, templateItem: AVPlayerItem(url: file))
      let video = AVPlayerLayer(player: queue)
      self.video = video
      root.addSublayer(video)
      layoutVideo()
      videoSize = queue.observe(\.currentItem?.presentationSize, options: [.new]) {
        [weak self] _, _ in
        Task { @MainActor in self?.layoutVideo() }
      }
      if !paused { queue.play() }
    case .web(let file, let folder, let properties):
      let config = WKWebViewConfiguration()
      config.websiteDataStore = .nonPersistent()
      config.mediaTypesRequiringUserActionForPlayback = .audio
      if let data = try? JSONSerialization.data(withJSONObject: properties) {
        let script = """
          window.addEventListener('load', () => {
              const props = JSON.parse(new TextDecoder().decode(
                  Uint8Array.from(atob('\(data.base64EncodedString())'), c => c.charCodeAt(0))));
              window.wallpaperPropertyListener?.applyUserProperties?.(props);
          }, {once:true});
          """
        config.userContentController.addUserScript(
          WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
      }
      let browser = WallpaperBrowser(frame: view.bounds, configuration: config)
      browser.framing = appearance.framing
      browser.navigationDelegate = browser
      browser.autoresizingMask = [.width, .height]
      view.addSubview(browser)
      webPage = (file, folder)
      if !paused { browser.loadFileURL(file, allowingReadAccessTo: folder) }
      web = browser
    case .scene(let scene):
      let canvas = CALayer()
      let framing = appearance.framing
      let layout =
        framing.layout == .automatic ? (fitScene ? Appearance.Layout.fit : .fill) : framing.layout
      let fit = min(rect.width / scene.size.width, rect.height / scene.size.height)
      let size = CGSize(width: scene.size.width * fit, height: scene.size.height * fit)
      canvas.bounds.size =
        layout == .fill && !framing.needsFullCanvas
        ? rect.size : size
      var stretch = CGSize(width: 1, height: 1)
      if layout == .stretch {
        stretch = CGSize(width: rect.width / size.width, height: rect.height / size.height)
      } else if layout == .centre {
        stretch = CGSize(width: 1 / fit, height: 1 / fit)
      } else if layout == .fill && canvas.bounds.size != rect.size {
        let fill = max(rect.width / size.width, rect.height / size.height)
        stretch = CGSize(width: fill, height: fill)
      }
      canvas.masksToBounds = true
      root.addSublayer(canvas)
      sceneRoot = canvas
      moving = scene.render(
        in: canvas, surfaces: &surfaces, trails: &trails, scripts: &scripts, overlays: overlays,
        motion: appearance.motion)
      let visible = screen.visibleFrame.offsetBy(dx: -rect.minX, dy: -rect.minY)
      let insets = screen.safeAreaInsets
      let safe = CGRect(
        x: insets.left, y: insets.bottom,
        width: rect.width - insets.left - insets.right,
        height: rect.height - insets.top - insets.bottom
      ).intersection(visible)
      let clocks = overlays.clocks.map { ($0, $0.layer.position, $0.layer.affineTransform()) }
      reframe = { frame in
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame.place(canvas, in: root.bounds, stretch: stretch)
        let area = canvas.bounds.intersection(canvas.convert(safe, from: root))
        for (clock, position, transform) in clocks {
          clock.layer.position = position
          clock.layer.setAffineTransform(transform)
          clock.keepVisible(in: area)
        }
        CATransaction.commit()
      }
      reframe?(framing)
      if !paused {
        startClocks()
        if !scripts.isEmpty { updatePointer(NSEvent.mouseLocation) }
        if needsFrames { scheduleFrames() }
      }
    }
    if paused { setPlayback(paused: true, fps: fps) }
    if show { window.orderFrontRegardless() }
  }

  func matches(_ screen: NSScreen) -> Bool {
    !closed && displayID == screen.displayID && frame == screen.frame
      && maximumFPS == screen.maximumFramesPerSecond && backingScale == screen.backingScaleFactor
      && (overlays.clocks.isEmpty || visibleFrame == screen.visibleFrame)
  }

  private func updateClocks() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let now = Date()
    for clock in overlays.clocks { clock.update(now) }
    CATransaction.commit()
  }

  private func startClocks() {
    guard !overlays.clocks.isEmpty else { return }
    updateClocks()
    let interval: TimeInterval = overlays.clocks.contains(where: \.showsSeconds) ? 1 : 60
    let now = Date().timeIntervalSinceReferenceDate
    let next = Date(
      timeIntervalSinceReferenceDate: now - now.truncatingRemainder(dividingBy: interval) + interval
    )
    let timer = Timer(fire: next, interval: interval, repeats: true) { [weak self] timer in
      guard let self else {
        timer.invalidate()
        return
      }
      MainActor.assumeIsolated { self.updateClocks() }
    }
    timer.tolerance = 0.05
    RunLoop.main.add(timer, forMode: .default)
    clockTimer = timer
  }

  // Suspending media alone leaves page scripts running. Unload the page
  // behind a still image; never wait indefinitely for a busy web process.
  private func unloadPage(_ revision: Int, image: NSImage?) {
    guard paused, navigation == revision, !closed, let web else { return }
    navigation += 1
    snapshotTimeout?.cancel()
    snapshotTimeout = nil
    if let image, let view = window.contentView {
      let still = NSImageView(frame: view.bounds)
      still.imageScaling = .scaleAxesIndependently
      still.image = image
      view.addSubview(still)
      self.still = still
    }
    web.isHidden = true
    web.loadHTMLString("", baseURL: nil)
  }

  private func pausePage(_ web: WKWebView, revision: Int) {
    web.setAllMediaPlaybackSuspended(true)
    guard web.url != nil, !web.isLoading else {
      unloadPage(revision, image: nil)
      return
    }
    web.takeSnapshot(with: nil) { [weak self] image, _ in
      self?.unloadPage(revision, image: image)
    }
    snapshotTimeout = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
      self?.unloadPage(revision, image: nil)
    }
  }

  func setPlayback(paused next: Bool, fps rate: Int) {
    guard !closed else { return }
    let changed = fps != max(1, rate)
    fps = max(1, rate)
    guard next != paused else {
      if changed && timer?.isValid == true { scheduleFrames() }
      return
    }
    paused = next
    if let root = sceneRoot {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      if next {
        let time = root.convertTime(CACurrentMediaTime(), from: nil)
        root.speed = 0
        root.timeOffset = time
      } else {
        let time = root.timeOffset
        root.speed = 1
        root.timeOffset = 0
        root.beginTime = 0
        root.beginTime = root.convertTime(CACurrentMediaTime(), from: nil) - time
      }
      CATransaction.commit()
    }
    if next {
      timer?.invalidate()
      clockTimer?.invalidate()
      player?.pause()
    } else {
      player?.play()
      startClocks()
      if needsFrames { scheduleFrames() }
    }
    if let web, let webPage {
      navigation += 1
      if next {
        setWebInput(motion: shareMotion, clicks: false)
        pausePage(web, revision: navigation)
      } else {
        snapshotTimeout?.cancel()
        snapshotTimeout = nil
        still?.removeFromSuperview()
        still = nil
        web.isHidden = false
        web.setAllMediaPlaybackSuspended(false)
        web.loadFileURL(webPage.file, allowingReadAccessTo: webPage.folder)
        setWebInput(motion: shareMotion, clicks: false)
      }
    }
  }

  private func layoutVideo() {
    guard let video, let bounds = window.contentView?.bounds else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let framing = appearance.framing
    let size = player?.currentItem?.presentationSize ?? .zero
    let original = size.width > 0 && size.height > 0
    let layout = framing.layout
    video.videoGravity =
      layout == .stretch ? .resize : layout == .fit ? .resizeAspect : .resizeAspectFill
    video.bounds.size = bounds.size
    if original && layout == .centre {
      video.bounds.size = size
    } else if original && (layout == .fill || layout == .automatic) {
      let scale = max(bounds.width / size.width, bounds.height / size.height)
      video.bounds.size = CGSize(width: size.width * scale, height: size.height * scale)
    }
    framing.place(video, in: bounds)
    CATransaction.commit()
  }

  func preview(_ next: Appearance) {
    let previous = appearance
    appearance = next
    if previous.colours != next.colours {
      window.contentView?.contentFilters = next.colours.filters()
    }
    if previous.motion.effects != next.motion.effects {
      for surface in surfaces { surface.update(next.motion, from: previous.motion) }
      if needsFrames && timer?.isValid != true { scheduleFrames() }
    }
    if previous.framing != next.framing {
      reframe?(next.framing)
      layoutVideo()
      if let browser = web as? WallpaperBrowser {
        lastPointer = nil
        browser.framing = next.framing
        browser.applyFraming()
      }
    }
  }

  static func normalized(_ mouse: CGPoint, in rect: CGRect) -> CGPoint? {
    guard rect.contains(mouse) else { return nil }
    return CGPoint(x: (mouse.x - rect.minX) / rect.width, y: (mouse.y - rect.minY) / rect.height)
  }

  private var needsFrames: Bool {
    !moving.isEmpty || !trails.isEmpty || !scripts.isEmpty || overlays.trailCount > 0
      || surfaces.contains { $0.needsFrames(audio: audio != nil) }
  }

  private func scheduleFrames() {
    guard !paused, !closed else { return }
    timer?.invalidate()
    let interval = 1 / Double(fps)
    timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] timer in
      MainActor.assumeIsolated {
        guard let self else {
          timer.invalidate()
          return
        }
        self.updatePointer(NSEvent.mouseLocation)
        if self.web == nil && !self.needsFrames { timer.invalidate() }
      }
    }
    timer?.tolerance = interval * 0.05
  }

  func updatePointer(_ mouse: CGPoint) {
    guard !paused, !closed else { return }
    let area = sceneRoot?.bounds ?? CGRect(origin: .zero, size: frame.size)
    var local =
      frame.contains(mouse) ? CGPoint(x: mouse.x - frame.minX, y: mouse.y - frame.minY) : nil
    if let canvas = sceneRoot {
      local = local.map { canvas.convert($0, from: canvas.superlayer) }
    } else if web != nil {
      let f = appearance.framing
      local = local.map {
        CGPoint(
          x: area.midX + ($0.x - area.midX - f.x * area.width / 100) / f.scaleX,
          y: area.midY + ($0.y - area.midY - f.y * area.height / 100) / f.scaleY)
      }
    }
    let point = local.flatMap { Self.normalized($0, in: area) }
    if let root = sceneRoot {
      let time = root.convertTime(CACurrentMediaTime(), from: nil) - startTime
      let local = point.map { CGPoint(x: $0.x * area.width, y: $0.y * area.height) }
      if !scripts.isEmpty || overlays.trailCount > 0 {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for script in scripts { script.update(local, root: root, time: time) }
        for rope in overlays.ropes { rope.update(local, time: time) }
        for ribbon in overlays.ribbons { ribbon.update(local, time: time) }
        CATransaction.commit()
      }
      var levels = audio?.levels ?? SceneAudio.Levels()
      if audio != nil && appearance.motion.sensitivity != 1 {
        let gain = Float(appearance.motion.sensitivity)
        levels.overall = min(1, levels.overall * gain)
        for i in 0..<16 { levels.bands[i] = min(1, levels.bands[i] * gain) }
      }
      for surface in surfaces {
        surface.draw(mouse: local, root: root, levels: levels, time: Float(time))
      }
    }
    guard point != lastPointer else { return }
    if let web {
      guard timer?.isValid == true, window.ignoresMouseEvents else { return }
      guard let point, let viewport = Self.normalized(mouse, in: frame) else {
        lastPointer = nil
        return
      }
      guard !sendingMove, !web.isLoading, web.url?.isFileURL == true else { return }
      sendingMove = true
      // WebKit hit-tests the transformed page. Canvas listeners still need
      // the corresponding position in the wallpaper's original coordinates.
      let script = """
        const x = \(point.x) * innerWidth, y = Math.min(innerHeight - 1, \(1 - point.y) * innerHeight);
        const target = document.elementFromPoint(\(viewport.x) * innerWidth,
          Math.min(innerHeight - 1, \(1 - viewport.y) * innerHeight)) || document;
        const options = {clientX:x, clientY:y, bubbles:true, view:window, pointerType:"mouse", isPrimary:true};
        target.dispatchEvent(new PointerEvent("pointermove", options));
        target.dispatchEvent(new MouseEvent("mousemove", options));
        """
      web.evaluateJavaScript("(() => { \(script) })()") { [weak self] _, _ in
        self?.sendingMove = false
      }
    } else {
      let dx = (point?.x ?? 0.5) * 2 - 1
      let dy = (point?.y ?? 0.5) * 2 - 1
      if !moving.isEmpty {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.1)
        for (layer, center, depth) in moving {
          layer.position = CGPoint(x: center.x - dx * depth.x * 16, y: center.y - dy * depth.y * 16)
        }
        CATransaction.commit()
      }
      if !trails.isEmpty {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for trail in trails {
          if let point {
            trail.emitterPosition = CGPoint(x: point.x * area.width, y: point.y * area.height)
          }
          trail.birthRate = point == nil ? 0 : 1
        }
        CATransaction.commit()
      }
    }
    lastPointer = point
  }

  func setWebInput(motion: Bool, clicks: Bool) {
    guard web != nil, !closed else { return }
    shareMotion = motion
    let clicks = clicks && !paused
    timer?.invalidate()
    timer = nil
    lastPointer = nil
    window.ignoresMouseEvents = !clicks
    window.acceptsMouseMovedEvents = clicks
    window.level =
      clicks
      ? NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1) : normalLevel
    if motion && !clicks { scheduleFrames() }
  }

  func close() {
    guard !closed else { return }
    closed = true
    snapshotTimeout?.cancel()
    timer?.invalidate()
    clockTimer?.invalidate()
    moving.removeAll()
    overlays.clocks.removeAll()
    for ribbon in overlays.ribbons { ribbon.stop() }
    overlays.ribbons.removeAll()
    overlays.ropes.removeAll()
    sceneRoot?.removeFromSuperlayer()
    sceneRoot = nil
    reframe = nil
    for surface in surfaces { surface.stop() }
    surfaces.removeAll()
    scripts.removeAll()
    for trail in trails { trail.removeFromSuperlayer() }
    trails.removeAll()
    videoSize?.invalidate()
    player?.pause()
    looper?.disableLooping()
    video?.player = nil
    player?.removeAllItems()
    web?.stopLoading()
    web?.removeFromSuperview()
    web = nil
    still?.removeFromSuperview()
    still = nil
    window.close()
  }
}

@MainActor
final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
  let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  let settingsMenu = NSMenu()
  private let fitItem = NSMenuItem(
    title: "Fit Entire Scene", action: #selector(toggleSceneFit), keyEquivalent: "")
  private let propertiesItem = NSMenuItem(
    title: "Wallpaper Settings…", action: #selector(editProperties), keyEquivalent: "")
  private let customiseItem = NSMenuItem(
    title: "Customise Wallpaper…", action: #selector(customiseCurrent), keyEquivalent: "")
  private var appearanceWindow: NSWindow?
  private var pendingPreview: Task<Void, Never>?
  private var performanceWindow: NSWindow?
  private var powerMonitor: PowerMonitor?
  private var coverageCheck: Task<Void, Never>?
  private(set) var policy: PlaybackPolicy
  private let pauseItem = NSMenuItem(
    title: "Pause Wallpaper", action: #selector(togglePause), keyEquivalent: "")
  private let pauseStatus = NSMenuItem()
  private let motionItem = NSMenuItem(
    title: "Share Pointer Movement with Web Wallpaper",
    action: #selector(toggleMotion), keyEquivalent: "")
  private let clickItem = NSMenuItem(
    title: "Enable Web Clicks for 30 Seconds",
    action: #selector(toggleClicks), keyEquivalent: "")
  private var motion = false
  private var audio: SceneAudio?
  private var audioEnabled = false {
    didSet { audioItem.state = audioEnabled ? .on : .off }
  }
  private let audioItem = NSMenuItem(
    title: "React to System Audio…", action: #selector(toggleAudio), keyEquivalent: "")
  private var clickTimeout: Task<Void, Never>?
  private let visibilityItem = NSMenuItem(
    title: "Hide Menu Bar Icon", action: #selector(toggleMenuBarIcon), keyEquivalent: "")
  let label = NSMenuItem()
  let library = Library()
  private var libraryWindow: NSWindow?
  private let loginItem = NSMenuItem(
    title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
  var desktops: [Desktop] = []
  var project: Project?
  var loading: Task<Void, Never>?
  private let loader = ProjectLoader()
  let defaults: UserDefaults
  private let showDesktops: Bool
  let demo = Bundle.main.url(forResource: "Aurora", withExtension: "html")

  init(defaults: UserDefaults = .standard, showDesktops: Bool = true) {
    self.defaults = defaults
    self.showDesktops = showDesktops
    policy = PlaybackPolicy(settings: PlaybackSettings.load(defaults))
    super.init()
    status.isVisible = !defaults.bool(forKey: "hideMenuBarIcon")
  }

  func configureMenu() {
    if let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
      let image = NSImage(contentsOf: icon)
    {
      NSApp.applicationIconImage = image
      let menuIcon = image.copy() as! NSImage
      menuIcon.size = NSSize(width: 22, height: 22)
      status.button?.image = menuIcon
    } else {
      status.button?.image = NSImage(
        systemSymbolName: "photo.on.rectangle", accessibilityDescription: nil)
    }
    status.button?.setAccessibilityLabel("Mac Wallpaper Engine")
    let menu = settingsMenu
    menu.delegate = self
    status.menu = menu
    label.title = "No wallpaper"
    menu.addItem(label)
    menu.addItem(.separator())
    func action(_ title: String, _ selector: Selector, _ key: String = "") {
      menu.addItem(withTitle: title, action: selector, keyEquivalent: key).target = self
    }
    action("Browse Wallpapers…", #selector(browse), "b")
    action("Open Wallpaper…", #selector(choose), "o")
    action("Play Aurora Demo", #selector(playDemo))
    for item in [
      customiseItem, propertiesItem, fitItem, motionItem, clickItem, audioItem, pauseStatus,
      pauseItem,
    ] {
      item.target = self
      item.isHidden = true
      menu.addItem(item)
    }
    motionItem.toolTip =
      "Share pointer positions even over other windows until you switch wallpapers."
    clickItem.toolTip =
      "Temporarily place the wallpaper over desktop icons. Other apps stay above it."
    action("Stop Wallpaper", #selector(stop))
    menu.addItem(.separator())
    action("Performance…", #selector(showPerformance))
    loginItem.target = self
    menu.addItem(loginItem)
    visibilityItem.target = self
    menu.addItem(visibilityItem)
    menu.addItem(.separator())
    action("License & Source…", #selector(showLicense))
    action("Quit Mac Wallpaper Engine", #selector(quit), "q")
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    configureMenu()
    observeWake(on: NSWorkspace.shared.notificationCenter)
    observePerformance()
    if let arg = CommandLine.arguments.dropFirst().first, !arg.hasPrefix("-") {
      if arg.allSatisfy(\.isNumber) {
        let paths = Workshop.roots.map { $0.appendingPathComponent(arg) }
        open(paths.first { FileManager.default.fileExists(atPath: $0.path) } ?? paths[0])
      } else {
        open(URL(fileURLWithPath: arg))
      }
    } else if let path = defaults.string(forKey: "lastWallpaper") {
      open(URL(fileURLWithPath: path))
    } else if SMAppService.mainApp.status != .enabled {
      browse()
    }
  }

  @objc private func showLicense() {
    let alert = NSAlert()
    alert.messageText = "Mac Wallpaper Engine · GPL-3.0-only"
    alert.informativeText = """
      Based on linux-wallpaperengine © Almamu and contributors.
      AI-generated macOS port modified 2026-12-29.

      You may modify and redistribute this software under GNU GPL version 3. It comes without warranty to the extent permitted by law.
      """
    alert.addButton(withTitle: "Read License")
    alert.addButton(withTitle: "Show Source on GitHub")
    alert.addButton(withTitle: "Close")
    NSApp.activate(ignoringOtherApps: true)
    let response = alert.runModal()
    if response == .alertSecondButtonReturn {
      NSWorkspace.shared.open(URL(string: "https://github.com/webboyt/MacWallpaperEngine")!)
      return
    }
    if response == .alertFirstButtonReturn,
      let license = Bundle.main.url(forResource: "LICENSE", withExtension: "txt")
    {
      NSWorkspace.shared.open(license)
    }
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    if libraryWindow?.isVisible == true && !library.loading { library.reload() }
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    browse()
    return false
  }

  @objc func browse() {
    if libraryWindow == nil {
      let view = LibraryView(
        library: library, settingsMenu: settingsMenu, apply: { [weak self] in self?.open($0) },
        stop: { [weak self] in self?.stop() },
        customise: { [weak self] url in
          guard let self else { return }
          if self.library.active == Wallpaper.key(url) {
            self.customiseCurrent()
          } else {
            self.open(url, edits: nil, customise: true)
          }
        })
      let window = NSWindow(contentViewController: NSHostingController(rootView: view))
      window.title = "Mac Wallpaper Engine"
      window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
      window.isReleasedWhenClosed = false
      window.setContentSize(NSSize(width: 960, height: 660))
      window.center()
      window.setFrameAutosaveName("WallpaperLibrary")
      libraryWindow = window
    }
    library.reload()
    NSApp.activate(ignoringOtherApps: true)
    if libraryWindow?.isMiniaturized == true { libraryWindow?.deminiaturize(nil) }
    libraryWindow?.makeKeyAndOrderFront(nil)
  }

  @objc private func toggleMenuBarIcon() {
    status.isVisible.toggle()
    defaults.set(!status.isVisible, forKey: "hideMenuBarIcon")
  }

  private func stopAudio(preserveOptIn: Bool = false) {
    audio?.stop()
    audio = nil
    if !preserveOptIn { audioEnabled = false }
    for desktop in desktops { desktop.audio = nil }
  }

  @objc private func toggleAudio() {
    if audioEnabled {
      stopAudio()
      return
    }
    guard let sourceURL = project?.source else { return }
    let alert = NSAlert()
    alert.messageText = "React to system audio?"
    alert.informativeText =
      "macOS may request Screen & System Audio Recording access. Only audio levels are used, locally, until you switch or stop the wallpaper. No microphone or screen frames are read."
    alert.addButton(withTitle: "Enable")
    alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn, project?.source == sourceURL else { return }
    audioEnabled = true
    syncAudio()
  }

  private func syncAudio() {
    guard audioEnabled else { return }
    guard desktops.contains(where: { !$0.paused }) else {
      stopAudio(preserveOptIn: true)
      return
    }
    guard audio == nil else { return }
    let source = SceneAudio()
    audio = source
    for desktop in desktops { desktop.audio = source }
    source.failed = { [weak self, weak source] error in
      guard let self, let source, self.audio === source else { return }
      self.stopAudio()
      NSAlert(error: error).runModal()
    }
    Task {
      do { try await source.start() } catch { source.failed?(error) }
    }
  }

  func applicationWillTerminate(_ notification: Notification) {
    DistributedNotificationCenter.default().removeObserver(self)
    NotificationCenter.default.removeObserver(self)
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    powerMonitor = nil
    coverageCheck?.cancel()
    loading?.cancel()
    pendingPreview?.cancel()
    clickTimeout?.cancel()
    NSObject.cancelPreviousPerformRequests(withTarget: self)
    stopAudio()
    for desktop in desktops { desktop.close() }
    desktops.removeAll()
  }

  @objc private func toggleMotion() {
    motion.toggle()
    updateWebInput()
  }

  @objc private func toggleClicks() {
    if let clickTimeout {
      clickTimeout.cancel()
      self.clickTimeout = nil
    } else {
      clickTimeout = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(30)) } catch { return }
        self?.clickTimeout = nil
        self?.updateWebInput()
      }
    }
    updateWebInput()
  }

  private func updateWebInput() {
    let clicks = clickTimeout != nil
    motionItem.isHidden = desktops.first?.web == nil || desktops.allSatisfy(\.paused)
    clickItem.isHidden = motionItem.isHidden
    motionItem.state = motion ? .on : .off
    clickItem.title = clicks ? "Disable Web Clicks" : "Enable Web Clicks for 30 Seconds"
    for desktop in desktops { desktop.setWebInput(motion: motion, clicks: clicks) }
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    visibilityItem.title = status.isVisible ? "Hide Menu Bar Icon" : "Show Menu Bar Icon"
    visibilityItem.toolTip =
      status.isVisible
      ? "Reopen Mac Wallpaper Engine in Finder and use the library’s gear menu to restore the icon."
      : nil
    let state = SMAppService.mainApp.status
    loginItem.state = state == .enabled ? .on : .off
    loginItem.title =
      state == .requiresApproval
      ? "Launch at Login (Approval Required)…" : "Launch at Login"
  }

  @objc private func toggleLogin() {
    let service = SMAppService.mainApp
    do {
      switch service.status {
      case .enabled:
        try service.unregister()
      case .requiresApproval:
        SMAppService.openSystemSettingsLoginItems()
      default:
        try service.register()
        if service.status == .requiresApproval {
          SMAppService.openSystemSettingsLoginItems()
        }
      }
    } catch {
      let alert = NSAlert()
      alert.messageText = "Couldn’t change Launch at Login"
      alert.informativeText = error.localizedDescription
      alert.addButton(withTitle: "Open Login Items")
      alert.addButton(withTitle: "Cancel")
      NSApp.activate(ignoringOtherApps: true)
      if alert.runModal() == .alertFirstButtonReturn {
        SMAppService.openSystemSettingsLoginItems()
      }
    }
  }

  @objc func choose() {
    let panel = NSOpenPanel()
    panel.title = "Choose a Wallpaper Engine folder, project.json, movie or HTML file"
    panel.canChooseDirectories = true
    panel.canChooseFiles = true
    panel.prompt = "Play"
    if FileManager.default.fileExists(atPath: Project.workshop.path) {
      panel.directoryURL = Project.workshop
    }
    NSApp.activate(ignoringOtherApps: true)
    if panel.runModal() == .OK, let url = panel.url { open(url) }
  }
  @objc func playDemo() { if let demo { open(demo) } }
  @objc func quit() { NSApp.terminate(nil) }
  @objc func stop() {
    closeAppearance()
    stopAudio()
    motion = false
    policy.manual = false
    loading?.cancel()
    project = nil
    library.active = nil
    defaults.removeObject(forKey: "lastWallpaper")
    label.title = "No wallpaper"
    refresh()
  }
  @objc private func editProperties() {
    guard let project, !project.settings.fields.isEmpty else { return }
    let draft = PropertyDraft(project.settings)
    let alert = NSAlert()
    alert.messageText = "Wallpaper Settings"
    alert.informativeText =
      "\(project.title)\nApplying settings reloads this wallpaper. Some controls require unsupported effects."
    alert.addButton(withTitle: "Apply")
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Reset to Defaults")
    let editor = NSHostingView(rootView: PropertyEditor(draft: draft))
    editor.frame.size = editor.fittingSize
    alert.accessoryView = editor
    NSApp.activate(ignoringOtherApps: true)
    let response = alert.runModal()
    guard self.project?.source == project.source else { return }
    if response == .alertFirstButtonReturn { open(project.source, edits: draft.edits) }
    if response == .alertThirdButtonReturn { open(project.source, edits: [:]) }
  }

  func open(_ url: URL) { open(url, edits: nil) }

  private func closeAppearance() {
    pendingPreview?.cancel()
    pendingPreview = nil
    appearanceWindow?.close()
    appearanceWindow = nil
  }

  @objc private func customiseCurrent() {
    guard let project else { return }
    if appearanceWindow?.isVisible != true {
      let draft = AppearanceDraft(project: project, defaults: defaults) { [weak self] appearance in
        self?.applyAppearance(appearance, to: project.source)
      }
      let editor = AppearanceEditor(
        draft: draft, library: library, defaults: defaults,
        creatorSettings: { [weak self] in self?.editProperties() },
        done: { [weak self] in self?.appearanceWindow?.close() })
      let window = NSWindow(contentViewController: NSHostingController(rootView: editor))
      window.title = "Customise Wallpaper"
      window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
      window.isReleasedWhenClosed = false
      window.setContentSize(NSSize(width: 490, height: 590))
      window.center()
      window.setFrameAutosaveName("WallpaperCustomisation")
      appearanceWindow = window
    }
    NSApp.activate(ignoringOtherApps: true)
    appearanceWindow?.deminiaturize(nil)
    appearanceWindow?.makeKeyAndOrderFront(nil)
  }

  func applyAppearance(_ appearance: Appearance, to source: URL) {
    guard let project, project.source == source, appearance.valid else { return }
    appearance.save(source, in: defaults)
    pendingPreview?.cancel()
    pendingPreview = nil
    if case .scene = project.content, let current = desktops.first?.appearance,
      appearance.motion.requiresRebuild(from: current.motion)
        || current.framing.layout != appearance.framing.layout
        || (current.framing.needsFullCanvas != appearance.framing.needsFullCanvas
          && (current.framing.layout == .fill || current.framing.layout == .automatic))
    {
      // Coalesce scene layout and emitter edits. Reuse the decoded project,
      // including its GPU textures, and keep any audio opt-in for this session.
      pendingPreview = Task { [weak self] in
        do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
        guard self?.project?.source == source else { return }
        self?.refresh()
      }
    } else {
      for desktop in desktops { desktop.preview(appearance) }
    }
  }

  @objc private func toggleSceneFit() {
    guard case .scene = project?.content else { return }
    defaults.set(!defaults.bool(forKey: "fitEntireScene"), forKey: "fitEntireScene")
    refresh()
  }

  func open(_ url: URL, edits: JSON?, customise: Bool = false) {
    loading?.cancel()
    let key = Project.settingsKey(url)
    let saved = edits ?? defaults.dictionary(forKey: key) ?? [:]
    loading = Task {
      do {
        let next = try await loader.load(url, overrides: saved)
        try Task.checkCancellation()
        if case .video(let file) = next.content {
          let asset = AVURLAsset(url: file)
          guard try await asset.load(.isPlayable),
            try await !asset.loadTracks(withMediaType: .video).isEmpty
          else { throw Failure("This movie format isn’t playable by AVFoundation. Try H.264 MP4.") }
        }
        guard !Task.isCancelled else { return }
        let reopen = edits != nil && appearanceWindow?.isVisible == true && project?.source == url
        closeAppearance()
        motion = false
        if edits == nil { policy.manual = false }
        stopAudio()
        project = next
        if edits != nil {
          if next.settings.overrides.isEmpty {
            defaults.removeObject(forKey: key)
          } else {
            defaults.set(next.settings.overrides, forKey: key)
          }
        }
        library.active = Wallpaper.key(url)
        label.title = next.title
        if case .scene(let scene) = next.content {
          label.title += " · Basic scene (\(scene.skipped) skipped)"
        }
        defaults.set(url.path, forKey: "lastWallpaper")
        refresh()
        if customise || reopen { customiseCurrent() }
      } catch {
        guard !Task.isCancelled else { return }
        if project == nil { defaults.removeObject(forKey: "lastWallpaper") }
        let alert = NSAlert(error: error)
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
      }
    }
  }
  func observeWake(on center: NotificationCenter) {
    for name in [
      NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
      NSWorkspace.sessionDidResignActiveNotification,
      NSWorkspace.sessionDidBecomeActiveNotification,
    ] {
      center.addObserver(self, selector: #selector(sessionChanged(_:)), name: name, object: nil)
    }
    for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
      center.addObserver(self, selector: #selector(didWake(_:)), name: name, object: nil)
    }
  }

  @objc private func didWake(_ notification: Notification) {
    if notification.name == NSWorkspace.didWakeNotification { policy.sleeping = false }
    if notification.name == NSWorkspace.screensDidWakeNotification { policy.displaysAsleep = false }
    if powerMonitor != nil { policy.power = .current }
    guard project != nil else { return }
    // System and display wake can arrive together while displays are reconnecting.
    NSObject.cancelPreviousPerformRequests(
      withTarget: self, selector: #selector(refresh), object: nil)
    perform(#selector(refresh), with: nil, afterDelay: 0.75)
  }

  private static let lock = Notification.Name("com.apple.screenIsLocked")
  private static let unlock = Notification.Name("com.apple.screenIsUnlocked")

  private func observePerformance() {
    powerMonitor = PowerMonitor()
    policy.power = .current
    for name in [Self.lock, Self.unlock] {
      DistributedNotificationCenter.default().addObserver(
        self, selector: #selector(sessionChanged(_:)),
        name: name, object: nil, suspensionBehavior: .deliverImmediately)
    }
    for name in [PowerMonitor.changed, .NSProcessInfoPowerStateDidChange] {
      NotificationCenter.default.addObserver(
        self, selector: #selector(powerChanged(_:)), name: name, object: nil)
    }
    for name in [
      NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification,
      NSWorkspace.didTerminateApplicationNotification,
    ] {
      NSWorkspace.shared.notificationCenter.addObserver(
        self, selector: #selector(workspaceChanged(_:)), name: name, object: nil)
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(occlusionChanged(_:)),
      name: NSWindow.didChangeOcclusionStateNotification, object: nil)
  }

  @objc func sessionChanged(_ notification: Notification) {
    switch notification.name {
    case NSWorkspace.willSleepNotification: policy.sleeping = true
    case NSWorkspace.screensDidSleepNotification: policy.displaysAsleep = true
    case NSWorkspace.sessionDidResignActiveNotification: policy.inactive = true
    case NSWorkspace.sessionDidBecomeActiveNotification: policy.inactive = false
    case Self.lock: policy.locked = true
    case Self.unlock: policy.locked = false
    default: return
    }
    applyPlayback()
    checkCoverage()
  }

  @objc nonisolated private func powerChanged(_ notification: Notification) {
    Task { @MainActor [weak self] in self?.updatePower(.current) }
  }
  @objc private func workspaceChanged(_ notification: Notification) { checkCoverage() }

  func updatePower(_ power: PowerState) {
    guard policy.power != power else { return }
    policy.power = power
    applyPlayback()
    checkCoverage()
  }

  @objc private func occlusionChanged(_ notification: Notification) {
    if let window = notification.object as? NSWindow,
      desktops.contains(where: { $0.window === window })
    {
      checkCoverage()
    }
  }

  private func checkCoverage() {
    coverageCheck?.cancel()
    guard showDesktops, policy.settings.pauseFullscreen, policy.globalPause == nil,
      !desktops.isEmpty
    else { return }
    // Coalesce Space transitions and window notifications; never poll at frame rate.
    coverageCheck = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
      let windows = await Task.detached(priority: .utility) { PlaybackPolicy.fullscreenBounds() }
        .value
      guard !Task.isCancelled, let self else { return }
      var screens = [CGDirectDisplayID: CGRect]()
      for desktop in desktops { screens[desktop.displayID] = CGDisplayBounds(desktop.displayID) }
      updateCoverage(PlaybackPolicy.coveredDisplays(screens, windows: windows))
    }
  }

  func updateCoverage(_ covered: Set<CGDirectDisplayID>) {
    guard policy.covered != covered else { return }
    policy.covered = covered
    applyPlayback()
  }

  func updateSettings(_ settings: PlaybackSettings) {
    policy.settings = settings
    settings.save(defaults)
    if !settings.pauseFullscreen { policy.covered.removeAll() }
    applyPlayback()
    checkCoverage()
  }

  @objc private func showPerformance() {
    if performanceWindow == nil {
      let editor = PerformanceEditor(
        policy.settings,
        apply: { [weak self] in self?.updateSettings($0) },
        done: { [weak self] in self?.performanceWindow?.close() })
      let window = NSWindow(contentViewController: NSHostingController(rootView: editor))
      window.title = "Performance"
      window.styleMask = [.titled, .closable, .miniaturizable]
      window.isReleasedWhenClosed = false
      window.center()
      performanceWindow = window
    }
    NSApp.activate(ignoringOtherApps: true)
    performanceWindow?.deminiaturize(nil)
    performanceWindow?.makeKeyAndOrderFront(nil)
  }

  @objc private func togglePause() {
    guard project != nil else { return }
    policy.manual.toggle()
    applyPlayback()
    checkCoverage()
  }

  private func applyPlayback() {
    var inputChanged = false
    for desktop in desktops {
      let paused = policy.paused(desktop.displayID)
      if desktop.paused != paused { inputChanged = true }
      let fps = policy.settings.fps(on: policy.power, maximum: desktop.maximumFPS)
      desktop.setPlayback(paused: paused, fps: fps)
    }
    if inputChanged {
      clickTimeout?.cancel()
      clickTimeout = nil
      updateWebInput()
    }
    syncAudio()
    pauseItem.isHidden = project == nil
    pauseItem.title = policy.manual ? "Resume Wallpaper" : "Pause Wallpaper"
    pauseStatus.isHidden = !desktops.contains(where: \.paused)
    pauseStatus.title =
      policy.globalPause.map { "Paused · \($0)" } ?? "Paused on full-screen displays"
  }

  @objc func refresh() { rebuild(reuseDisplays: false) }

  private func rebuild(reuseDisplays: Bool) {
    let canReuse = reuseDisplays && pendingPreview == nil
    pendingPreview?.cancel()
    pendingPreview = nil
    clickTimeout?.cancel()
    clickTimeout = nil
    if !canReuse {
      NSObject.cancelPreviousPerformRequests(
        withTarget: self, selector: #selector(refresh), object: nil)
    }
    let screens = NSScreen.screens
    var retained: [Desktop] = []
    for desktop in desktops {
      if canReuse && project != nil && screens.contains(where: desktop.matches) {
        retained.append(desktop)
      } else {
        desktop.close()
      }
    }
    desktops.removeAll()
    let fit = defaults.bool(forKey: "fitEntireScene")
    fitItem.state = fit ? .on : .off
    fitItem.isHidden = true
    customiseItem.isHidden = project == nil
    if let project {
      let appearance = Appearance.load(project.source, from: defaults)
      desktops = screens.map { screen in
        if let existing = retained.first(where: { $0.matches(screen) }) { return existing }
        return Desktop(
          screen, project.content, show: showDesktops, fitScene: fit, appearance: appearance,
          paused: policy.paused(screen.displayID),
          fps: policy.settings.fps(on: policy.power, maximum: screen.maximumFramesPerSecond))
      }
      fitItem.isHidden = appearance.framing.layout != .automatic
    }
    for desktop in desktops { desktop.audio = audio }
    propertiesItem.isHidden = project?.settings.fields.isEmpty ?? true
    audioItem.isHidden = true
    if case .scene(let scene) = project?.content {
      audioItem.isHidden = !scene.items.contains { $0.effects?.reactive == true }
    } else {
      fitItem.isHidden = true
    }
    updateWebInput()
    applyPlayback()
    checkCoverage()
  }
  func applicationDidChangeScreenParameters(_ notification: Notification) {
    rebuild(reuseDisplays: true)
  }
}
