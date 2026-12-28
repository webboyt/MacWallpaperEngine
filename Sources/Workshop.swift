import SwiftUI

enum Workshop {
  static let page = URL(string: "https://steamcommunity.com/app/431960/workshop/")!
  static let downloads = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(
      "Library/Application Support/MacWallpaperEngine/SteamCMD/steamapps/workshop/content/431960")
  static let roots = [Project.workshop, downloads]

  static func itemID(_ input: String) -> UInt64? {
    var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if let url = URLComponents(string: text), let scheme = url.scheme {
      guard ["https", "http"].contains(scheme.lowercased()),
        ["steamcommunity.com", "www.steamcommunity.com"].contains(url.host?.lowercased() ?? ""),
        ["/sharedfiles/filedetails", "/workshop/filedetails"].contains(
          url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path),
        let value = url.queryItems?.first(where: { $0.name == "id" })?.value
      else { return nil }
      text = value
    }
    guard text.utf8.allSatisfy({ (48...57).contains($0) }), let id = UInt64(text), id > 0 else {
      return nil
    }
    return id
  }

  static func executable(_ name: String) -> String? {
    ["/opt/homebrew/bin/", "/usr/local/bin/"].map { $0 + name }
      .first(where: FileManager.default.isExecutableFile(atPath:))
  }

  // Only parsed integers enter the script. SteamCMD owns the interactive
  // terminal throughout sign-in; never redirect or record its input or output.
  static func script(for ids: [UInt64], install: Bool) -> String {
    let setup =
      install ? #"if ! command -v steamcmd >/dev/null; then brew install --cask steamcmd; fi"# : ""
    return """
      #!/bin/bash
      set -eu
      export PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
      /bin/rm -f -- "$0"
      \(setup)
      target="$HOME/Library/Application Support/MacWallpaperEngine/SteamCMD"
      /bin/mkdir -p "$target"
      cd "$target"
      echo "Wallpaper Engine: \(ids.count) Workshop item(s)"
      read -r -p 'Steam account name (not your password): ' account
      if [[ ! "$account" =~ ^[a-zA-Z0-9_]+$ ]]; then
        echo "Expected a Steam account name. Please try again."
        exit 1
      fi
      ids=(\(ids.map(String.init).joined(separator: " ")))
      # Keep command lines short even for a large Workshop library.
      for ((i=0; i<${#ids[@]}; i+=20)); do
        commands=()
        for id in "${ids[@]:i:20}"; do
          commands+=(+workshop_download_item 431960 "$id")
        done
        steamcmd +@sSteamCmdForcePlatformType windows +force_install_dir "$target" +login "$account" "${commands[@]}" +quit
      done
      echo 'Check the SteamCMD result above. After a successful download, return to the wallpaper library.'
      """
  }

  @MainActor static func start(_ ids: [UInt64], install: Bool) throws {
    guard !ids.isEmpty else { return }
    if install && executable("brew") == nil {
      throw Failure("Install Homebrew from brew.sh first.")
    }
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent("Workshop-\(UUID().uuidString).command")
    try Data(script(for: ids, install: install).utf8).write(to: file, options: .withoutOverwriting)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    guard NSWorkspace.shared.open(file) else {
      try? FileManager.default.removeItem(at: file)
      throw Failure("Couldn’t open Terminal to run SteamCMD.")
    }
  }
}

struct WorkshopSheet: View {
  @ObservedObject var library: Library
  @State private var subscriptions = false
  @Environment(\.dismiss) private var dismiss
  @State private var input = ""
  @State private var error = ""
  private let install = Workshop.executable("steamcmd") == nil
  private let brew = Workshop.executable("brew") != nil

  var body: some View {
    if subscriptions {
      SubscriptionView(library: library) { subscriptions = false }
    } else {
      singleItem
    }
  }

  private var singleItem: some View {
    let id = Workshop.itemID(input)
    return VStack(alignment: .leading, spacing: 16) {
      Text("Download from Steam Workshop").font(.title2.bold())
      Button {
        subscriptions = true
      } label: {
        Label("Sync Subscriptions…", systemImage: "arrow.triangle.2.circlepath")
      }
      Divider()
      Link("Browse Wallpaper Engine on Steam ↗", destination: Workshop.page)
      HStack {
        TextField("Wallpaper link or item ID", text: $input)
        Button("Paste") { input = NSPasteboard.general.string(forType: .string) ?? "" }
      }
      if !input.isEmpty && id == nil {
        Text("Enter a Steam Community item link or a positive numeric ID.").foregroundStyle(.red)
      }
      Text(
        "Sign in to SteamCMD in Terminal with an account that owns Wallpaper Engine. Enter passwords and Steam Guard codes only when SteamCMD prompts you."
      )
      if install {
        if brew {
          Text("The first download will install Valve’s SteamCMD using Homebrew.").fontWeight(
            .medium)
        } else {
          Link(
            "Install Homebrew first, then reopen this panel.",
            destination: URL(string: "https://brew.sh/")!)
        }
      }
      Text(
        "After SteamCMD reports success, return to this window to see your wallpaper. Downloads don’t automatically play."
      ).foregroundStyle(.secondary)
      if !error.isEmpty { Text(error).foregroundStyle(.red) }
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button(install ? "Install SteamCMD & Download…" : "Download in Terminal") {
          guard let id else { return }
          do {
            try Workshop.start([id], install: install)
            dismiss()
          } catch { self.error = error.localizedDescription }
        }.keyboardShortcut(.defaultAction).disabled(id == nil || (install && !brew))
      }
    }.padding(24).frame(width: 480).fixedSize(horizontal: false, vertical: true)
  }
}
