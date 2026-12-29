import Foundation

typealias JSON = [String: Any]
struct Failure: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

func json(_ data: Data) throws -> JSON {
  guard let value = try JSONSerialization.jsonObject(with: data) as? JSON else {
    throw Failure("Expected a JSON object.")
  }
  return value
}

func localFile(_ name: String, in root: URL) throws -> URL {
  let relative = name.replacingOccurrences(of: "\\", with: "/")
  guard !relative.hasPrefix("/"), !relative.contains("\0"),
    !relative.split(separator: "/").contains("..")
  else {
    throw Failure("Invalid asset path: \(name)")
  }
  let base = root.standardizedFileURL.resolvingSymlinksInPath()
  let file = base.appendingPathComponent(relative).standardizedFileURL.resolvingSymlinksInPath()
  guard file.path.hasPrefix(base.path + "/") else {
    throw Failure("Asset outside project: \(name)")
  }
  return file
}

final class Assets {
  let root: URL
  private var entries: [String: (FileHandle, UInt64, Int)] = [:]
  private var current: FileHandle?

  init(_ root: URL) throws {
    self.root = root
    for name in ["scene.pkg", "gifscene.pkg"] {
      let url = try localFile(name, in: root)
      guard FileManager.default.fileExists(atPath: url.path) else { continue }
      current = try FileHandle(forReadingFrom: url)
      let ok = indexPackage(url.path, Unmanaged.passUnretained(self).toOpaque()) {
        context, path, start, size in
        let assets = Unmanaged<Assets>.fromOpaque(context!).takeUnretainedValue()
        let key = String(cString: path!).replacingOccurrences(of: "\\", with: "/").lowercased()
        assets.entries[key] = (assets.current!, start, Int(size))
      }
      current = nil
      if ok == 0 { throw Failure("Invalid or truncated \(name).") }
    }
  }

  func contains(_ name: String) throws -> Bool {
    let url = try localFile(name, in: root)
    let key = name.replacingOccurrences(of: "\\", with: "/").lowercased()
    if let entry = entries[key] { return entry.2 > 0 }
    return FileManager.default.isReadableFile(atPath: url.path)
  }

  // Inspect texture metadata without loading or decoding a full library asset.
  func header(_ name: String, length: Int) throws -> Data {
    let url = try localFile(name, in: root)
    let key = name.replacingOccurrences(of: "\\", with: "/").lowercased()
    if let (file, start, size) = entries[key] {
      guard size >= length else { throw Failure("Truncated header: \(name)") }
      try file.seek(toOffset: start)
      return try file.read(upToCount: length) ?? Data()
    }
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    return try file.read(upToCount: length) ?? Data()
  }

  func read(_ name: String, limit: Int = 512 << 20) throws -> Data {
    let url = try localFile(name, in: root)
    let key = name.replacingOccurrences(of: "\\", with: "/").lowercased()
    if let (file, start, size) = entries[key] {
      guard size <= limit else { throw Failure("Asset too large: \(name)") }
      try file.seek(toOffset: start)
      guard let data = try file.read(upToCount: size), data.count == size else {
        throw Failure("Truncated asset: \(name)")
      }
      return data
    }
    guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= limit else {
      throw Failure("Asset too large: \(name)")
    }
    return try Data(contentsOf: url, options: .mappedIfSafe)
  }
}

struct Project {
  enum Content {
    case video(URL)
    case web(URL, URL, JSON)
    case scene(Scene)
  }
  let content: Content
  let title: String
  let settings: WallpaperSettings
  let source: URL
  static func settingsKey(_ input: URL) -> String {
    let url = input.resolvingSymlinksInPath()
    return "wallpaperSettings."
      + (url.lastPathComponent.lowercased() == "project.json"
      ? url.deletingLastPathComponent() : url).path
  }
  static let workshop = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Steam/steamapps/workshop/content/431960")

  init(_ input: URL, overrides: JSON = [:]) throws {
    source = input
    let url = input.resolvingSymlinksInPath()
    var directory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) else {
      throw Failure("Cannot find \(url.path)")
    }
    let root = directory.boolValue ? url : url.deletingLastPathComponent()
    let manifest = directory.boolValue || url.lastPathComponent.lowercased() == "project.json"
    let info = manifest ? try json(Data(contentsOf: localFile("project.json", in: root))) : [:]
    title = info["title"] as? String ?? url.lastPathComponent
    let ext = url.pathExtension.lowercased()
    let fallback =
      manifest
      ? "scene"
      : ["html", "htm"].contains(ext) ? "web" : (["json", "pkg"].contains(ext) ? "scene" : "video")
    let type = (info["type"] as? String)?.lowercased() ?? fallback
    let name =
      info["file"] as? String ?? (ext == "pkg" || manifest ? "scene.json" : url.lastPathComponent)
    let file = try localFile(name, in: root)
    switch type {
    case "video", "web":
      settings = WallpaperSettings(type == "video" ? [:] : info, overrides: overrides)
      guard FileManager.default.isReadableFile(atPath: file.path) else {
        throw Failure("Missing \(name)")
      }
      if type == "video" {
        content = .video(file)
      } else {
        content = .web(file, root, settings.properties)
      }
    case "scene":
      let assets = try Assets(root)
      let scene = try json(assets.read(name))
      settings = WallpaperSettings(info, overrides: overrides, scene: scene)
      content = .scene(
        try Scene(settings.resolve(scene), assets, properties: settings.values))
    default: throw Failure("Unsupported wallpaper type: \(type)")
    }
  }
}
