import AVFoundation
import SwiftUI

struct Wallpaper: Identifiable {
  let url: URL
  let title: String
  let type: String
  var preview: URL?
  var movie: URL?
  var tags = ""
  var demo = false
  var workshopID: UInt64?
  var compatibility = Compatibility(status: .unknown, note: "Checking local files…")
  var id: String { url.path }

  static func key(_ url: URL) -> String {
    let path = url.resolvingSymlinksInPath().standardizedFileURL
    return path.lastPathComponent.lowercased() == "project.json"
      ? path.deletingLastPathComponent().path : path.path
  }

  func matches(_ query: String, filter: String, favorites: Set<String>) -> Bool {
    let included =
      filter == "All" || filter == type || (filter == "Favorites" && favorites.contains(id))
    let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return included
      && (text.isEmpty
        || "\(title) \(url.lastPathComponent) \(tags)".localizedCaseInsensitiveContains(text))
  }

  private static func project(_ folder: URL) throws -> Wallpaper {
    let info = try json(Data(contentsOf: localFile("project.json", in: folder)))
    let type = (info["type"] as? String ?? "scene").capitalized
    let name = info["title"] as? String ?? folder.lastPathComponent
    var item = Wallpaper(url: folder, title: name, type: type)
    let manifestID =
      (info["workshopid"] as? String) ?? (info["workshopid"] as? NSNumber)?.stringValue
    item.workshopID =
      Workshop.itemID(folder.lastPathComponent) ?? manifestID.flatMap(Workshop.itemID)
    item.tags = (info["tags"] as? [String] ?? []).joined(separator: " ")
    if type == "Video", let file = info["file"] as? String {
      item.movie = try? localFile(file, in: folder)
    }
    let candidates = [
      info["preview"] as? String, "preview.jpg", "preview.gif", "preview.png", "preview.webp",
    ]
    for name in candidates.compactMap({ $0 }) {
      if let file = try? localFile(name, in: folder),
        FileManager.default.isReadableFile(atPath: file.path)
      {
        item.preview = file
        break
      }
    }
    return item
  }

  // A Workshop directory is flat. Never crawl an entire disk or descend into project assets.
  static func scan(_ folders: [URL]) -> (items: [Wallpaper], issues: [String]) {
    let fm = FileManager.default
    var found: [String: Wallpaper] = [:]
    var issues: [String] = []
    func addProject(_ folder: URL) -> Bool {
      guard fm.fileExists(atPath: folder.appendingPathComponent("project.json").path) else {
        return false
      }
      do { found[folder.path] = try project(folder) } catch {
        issues.append("\(folder.lastPathComponent): \(error.localizedDescription)")
      }
      return true
    }
    for source in folders {
      let folder = source.resolvingSymlinksInPath().standardizedFileURL
      if addProject(folder) { continue }
      do {
        let files = try fm.contentsOfDirectory(
          at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
          options: [.skipsHiddenFiles])
        for child in files {
          guard
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
            values.isSymbolicLink != true
          else { continue }
          let file = child.resolvingSymlinksInPath().standardizedFileURL
          if values.isDirectory == true {
            _ = addProject(file)
          } else if ["mp4", "mov", "m4v"].contains(file.pathExtension.lowercased()) {
            found[file.path] = Wallpaper(
              url: file, title: file.deletingPathExtension().lastPathComponent, type: "Video",
              movie: file)
          }
        }
      } catch { issues.append("\(source.lastPathComponent): \(error.localizedDescription)") }
    }
    return (
      found.values.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending },
      issues
    )
  }
}

private actor Thumbnails {
  static let shared = Thumbnails()

  func image(_ item: Wallpaper) async -> CGImage? {
    if Task.isCancelled { return nil }
    if let preview = item.preview,
      let source = CGImageSourceCreateWithURL(preview as CFURL, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: 640,
        ] as CFDictionary)
    {
      return image
    }
    guard let url = item.movie else { return nil }
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 640, height: 640)
    return try? await generator.image(at: .zero).image
  }
}

@MainActor
final class Library: ObservableObject {
  @Published var items: [Wallpaper] = []
  @Published var active: String?
  @Published var loading = false
  @Published var issues: [String] = []
  @Published var favorites = Set(UserDefaults.standard.stringArray(forKey: "favorites") ?? [])
  @Published var folders = UserDefaults.standard.stringArray(forKey: "libraryFolders") ?? []
  @Published var revision = 0
  @Published private(set) var subscriptions: [Subscription] =
    UserDefaults.standard.data(forKey: "subscriptions").flatMap {
      try? JSONDecoder().decode([Subscription].self, from: $0)
    } ?? []
  @Published private(set) var lastSync =
    UserDefaults.standard.object(forKey: "subscriptionSync") as? Date
  private var scan: Task<Void, Never>?

  func saveSubscriptions(_ items: [Subscription]) {
    subscriptions = items
    lastSync = Date()
    UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: "subscriptions")
    UserDefaults.standard.set(lastSync, forKey: "subscriptionSync")
  }

  func reload() {
    scan?.cancel()
    loading = true
    var sources = folders.map { URL(fileURLWithPath: $0) }
    for root in Workshop.roots where FileManager.default.fileExists(atPath: root.path) {
      sources.append(root)
    }
    scan = Task {
      let result = await Task.detached(priority: .userInitiated) { Wallpaper.scan(sources) }.value
      guard !Task.isCancelled else { return }
      items = result.items
      if let demo = Bundle.main.url(forResource: "Aurora", withExtension: "html") {
        items.append(Wallpaper(url: demo, title: "Aurora", type: "Web", demo: true))
      }
      issues = result.issues
      revision += 1
      loading = false
      var pending: [(Int, Compatibility)] = []
      var lastUpdate = Date()
      for index in items.indices {
        guard !Task.isCancelled else { return }
        let report = await Compatibility.inspect(items[index])
        guard !Task.isCancelled else { return }
        pending.append((index, report))
        if index == items.count - 1 || Date().timeIntervalSince(lastUpdate) >= 0.2 {
          var updated = items
          for (i, result) in pending { updated[i].compatibility = result }
          items = updated
          pending.removeAll()
          lastUpdate = Date()
        }
      }
    }
  }

  func favorite(_ item: Wallpaper) {
    if !favorites.insert(item.id).inserted { favorites.remove(item.id) }
    UserDefaults.standard.set(Array(favorites), forKey: "favorites")
  }

  func addFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = true
    panel.prompt = "Add to Library"
    panel.message = "Choose a Workshop 431960 folder, project folder, or folder of videos."
    guard panel.runModal() == .OK else { return }
    for url in panel.urls where !folders.contains(url.path) { folders.append(url.path) }
    saveFolders()
  }

  func saveFolders() {
    UserDefaults.standard.set(folders, forKey: "libraryFolders")
    reload()
  }
}

private struct Cover: View {
  let item: Wallpaper
  let revision: Int
  @State private var image: CGImage?

  var body: some View {
    Color.clear.aspectRatio(16 / 10, contentMode: .fit)
      .overlay {
        if let image {
          Image(decorative: image, scale: 1).resizable().scaledToFill()
        } else {
          LinearGradient(
            colors: item.demo ? [.indigo, .mint, .black] : [.indigo.opacity(0.5), .black],
            startPoint: .topLeading, endPoint: .bottomTrailing
          )
          .overlay {
            Image(systemName: item.demo ? "sparkles" : item.type == "Video" ? "film" : "photo")
              .font(.largeTitle).foregroundStyle(.white.opacity(0.8))
          }
        }
      }
      .clipped()
      .task(id: revision) {
        let result = await Thumbnails.shared.image(item)
        if !Task.isCancelled { image = result }
      }
  }
}

struct LibraryView: View {
  @ObservedObject var library: Library
  let settingsMenu: NSMenu
  let apply: (URL) -> Void
  let stop: () -> Void
  var customise: (URL) -> Void = { _ in }
  @State private var query = ""
  @State private var filter = "All"
  @State private var compatibility: Compatibility.Status?
  @State private var selection: String?
  @State private var showWorkshop = false

  private var header: some View {
    VStack(spacing: 18) {
      HStack {
        Text("Wallpapers").font(.largeTitle.bold())
        if library.loading { ProgressView().controlSize(.small) }
        Spacer()
        Button {
          library.reload()
        } label: {
          Image(systemName: "arrow.clockwise")
        }
        .help("Refresh library").keyboardShortcut("r")
        Button {
          showWorkshop = true
        } label: {
          Label("Workshop…", systemImage: "arrow.down.circle")
        }
        .sheet(isPresented: $showWorkshop) { WorkshopSheet(library: library) }
        if !library.folders.isEmpty {
          Menu("Folders") {
            ForEach(library.folders, id: \.self) { path in
              Menu(path) {
                Button("Show in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                Button("Remove from Library") {
                  library.folders.removeAll { $0 == path }
                  library.saveFolders()
                }
              }
            }
          }.fixedSize()
        }
        Button {
          library.addFolder()
        } label: {
          Label("Add Folder…", systemImage: "folder.badge.plus")
        }
        Button {
          settingsMenu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        } label: {
          Image(systemName: "gearshape")
        }
        .accessibilityLabel("App Settings")
        .help("App settings and menu bar icon")
      }
      HStack(spacing: 10) {
        Picker("Filter", selection: $filter) {
          ForEach(["All", "Favorites", "Subscribed", "Video", "Scene", "Web"], id: \.self) {
            Text($0)
          }
        }.labelsHidden().pickerStyle(.segmented).fixedSize()
        Picker("Compatibility", selection: $compatibility) {
          Text("Any status").tag(nil as Compatibility.Status?)
          ForEach(Compatibility.Status.allCases, id: \.self) { status in
            Text(status.rawValue).tag(Optional(status))
          }
        }.labelsHidden().fixedSize().help("Filter by compatibility")
        Spacer()
        HStack {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField("Search titles, tags or IDs", text: $query).textFieldStyle(.plain)
          if !query.isEmpty {
            Button {
              query = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
            }.buttonStyle(.plain)
          }
        }.padding(7).background(.quaternary, in: RoundedRectangle(cornerRadius: 8)).frame(
          maxWidth: 280)
      }
    }.padding(22)
  }

  private func card(_ item: Wallpaper) -> some View {
    let favorite = library.favorites.contains(item.id)
    return VStack(alignment: .leading, spacing: 8) {
      Cover(item: item, revision: library.revision)
        .overlay(alignment: .bottomLeading) {
          if library.active == item.id {
            Label("Playing", systemImage: "waveform").font(.caption.bold()).padding(6)
              .foregroundStyle(.white).background(.black.opacity(0.7), in: Capsule()).padding(8)
          }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
          RoundedRectangle(cornerRadius: 10).stroke(
            selection == item.id ? Color.accentColor : .clear, lineWidth: 3))
      HStack {
        VStack(alignment: .leading, spacing: 3) {
          Text(item.title).font(.headline).lineLimit(1)
          Text(item.demo ? "Web · Built-in demo" : item.type).font(.caption).foregroundStyle(
            .secondary)
        }
        Spacer()
        Button {
          library.favorite(item)
        } label: {
          Image(systemName: favorite ? "heart.fill" : "heart").foregroundColor(
            favorite ? .pink : .secondary)
        }.buttonStyle(.plain).help(favorite ? "Remove from favorites" : "Add to favorites")
      }
      CompatibilityBadge(report: item.compatibility)
    }
    .contentShape(Rectangle())
    .onTapGesture(count: 2) {
      selection = item.id
      apply(item.url)
    }
    .onTapGesture { selection = item.id }
    .contextMenu {
      Button("Set Wallpaper") { apply(item.url) }
      Button(library.active == item.id ? "Customise…" : "Play & Customise…") { customise(item.url) }
      Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
    }
  }

  var body: some View {
    let subscribed = Set(library.subscriptions.map(\.id))
    let visible = library.items.filter { item in
      if let compatibility, item.compatibility.status != compatibility { return false }
      if filter == "Subscribed" && !subscribed.contains(item.workshopID ?? 0) { return false }
      return item.matches(
        query, filter: filter == "Subscribed" ? "All" : filter, favorites: library.favorites)
    }
    let selected = visible.first { $0.id == selection }
    VStack(spacing: 0) {
      header
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          if !library.issues.isEmpty {
            Label(library.issues.joined(separator: "\n"), systemImage: "exclamationmark.triangle")
              .foregroundStyle(.orange).textSelection(.enabled)
          }
          if !library.loading && library.items.allSatisfy(\.demo) {
            Text(
              "Download a wallpaper from Workshop or add a folder of local wallpapers."
            )
            .foregroundStyle(.secondary)
          }
          if !library.loading && visible.isEmpty {
            Text(
              filter == "Subscribed" && query.isEmpty && compatibility == nil
                ? "Choose Workshop → Sync Subscriptions to find and download subscribed wallpapers."
                : filter == "Favorites" && query.isEmpty && compatibility == nil
                  ? "Click a heart to save a favorite." : "No matching wallpapers."
            )
            .frame(maxWidth: .infinity).padding(.vertical, 60)
          }
          LazyVGrid(columns: [GridItem(.adaptive(minimum: 195), spacing: 18)], spacing: 22) {
            ForEach(visible) { item in card(item) }
          }
        }.padding(22)
      }
      Divider()
      HStack(spacing: 14) {
        Text(
          selected?.title ?? (visible.count == 1 ? "1 wallpaper" : "\(visible.count) wallpapers")
        )
        .lineLimit(1).font(.headline)
        Spacer()
        if library.active != nil { Button("Stop Wallpaper", action: stop) }
        if let item = selected ?? library.items.first(where: { $0.id == library.active }) {
          Button {
            customise(item.url)
          } label: {
            Label(
              library.active == item.id ? "Customise…" : "Play & Customise…",
              systemImage: "slider.horizontal.3")
          }
        }
        Button("Set Wallpaper") { if let selected { apply(selected.url) } }
          .buttonStyle(.borderedProminent).disabled(selected == nil)
      }.padding(18)
    }
    .frame(minWidth: 720, minHeight: 460)
  }
}
