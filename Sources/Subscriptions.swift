import SwiftUI
import WebKit

struct Subscription: Codable, Identifiable, Equatable {
  let id: UInt64
  let title: String
}

struct SubscriptionSync {
  static let url = URL(
    string:
      "https://steamcommunity.com/my/myworkshopfiles/?appid=431960&browsefilter=mysubscriptions&p=1&numperpage=30&l=english"
  )!

  static func isListing(_ url: URL) -> Bool {
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    return url.scheme == "https" && url.host == "steamcommunity.com"
      && url.lastPathComponent == "myworkshopfiles"
      && query.contains(URLQueryItem(name: "appid", value: "431960"))
      && query.contains(URLQueryItem(name: "browsefilter", value: "mysubscriptions"))
  }

  // Run only on the subscribed-items listing, in an isolated WebKit script world.
  // Keep Steam's 64-bit IDs as decimal strings across the JavaScript bridge.
  static let extract = #"""
    (() => {
      const rows = [...document.querySelectorAll('.workshopItemSubscription, [id^="Subscription"]')]
        .filter(row => row.matches('.workshopItemSubscription') || /^Subscription\d+$/.test(row.id));
      const items = rows.map(row => {
        const link = row.querySelector('a[href*="filedetails"]');
        const id = row.id.match(/^Subscription(\d+)$/)?.[1] ||
          row.dataset.publishedfileid || (link && new URL(link.href).searchParams.get('id'));
        const title = row.querySelector('.workshopItemTitle')?.textContent.trim();
        return {id: id || '', title: title || `Workshop item ${id}`};
      });
      const text = document.body.innerText.replace(/,/g, '');
      const paging = document.querySelector('.workshopBrowsePagingInfo')?.innerText.replace(/,/g, '') || text;
      const range = paging.match(/Showing\s+(\d+)\s*[-–]\s*(\d+)\s+of\s+(\d+)\s+entr/i);
      const empty = /(?:no (?:matching )?(?:items|entries|results) (?:were )?found|not subscribed to any|haven't subscribed to any|no subscribed items|there are no items|showing 0[- ]+0 of 0)/i.test(text);
      const page = Number(new URL(location.href).searchParams.get('p') || 1);
      const next = [...document.querySelectorAll('.workshopBrowsePagingControls a, a.pagelink')]
        .some(a => Number(new URL(a.href).searchParams.get('p')) > page);
      return {items, empty, next, page, end: range ? Number(range[2]) : -1,
              total: range ? Number(range[3]) : -1};
    })()
    """#

  private(set) var items: [Subscription] = []
  private var seen = Set<UInt64>()
  private var page = 1
  private var total: Int?

  // A failed or incomplete read must never replace the last successful snapshot.
  mutating func append(_ result: JSON, from url: URL) throws -> URL? {
    let invalid = Failure(
      "Couldn’t verify the full subscription list. Your previous list is unchanged. Try syncing again."
    )
    guard Self.isListing(url), result["page"] as? Int == page,
      let rows = result["items"] as? [[String: String]],
      let count = result["total"] as? Int, let end = result["end"] as? Int,
      let next = result["next"] as? Bool
    else { throw invalid }
    if rows.isEmpty {
      guard page == 1, !next, count <= 0, result["empty"] as? Bool == true else { throw invalid }
      return nil
    }
    if let total, count != total { throw invalid }
    total = count
    let previous = seen.count
    for row in rows {
      guard let number = row["id"], let id = UInt64(number), id > 0,
        let title = row["title"]
      else { throw invalid }
      if seen.insert(id).inserted { items.append(Subscription(id: id, title: title)) }
    }
    guard seen.count > previous, count < 0 || (end == seen.count && end <= count) else {
      throw invalid
    }
    guard next || end < count else { return nil }
    guard page < 1000, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      throw invalid
    }
    page += 1
    var query = parts.queryItems ?? []
    query.removeAll { $0.name == "p" }
    query.append(URLQueryItem(name: "p", value: String(page)))
    parts.queryItems = query
    guard let nextURL = parts.url else { throw invalid }
    return nextURL
  }
}

@MainActor
final class SteamListing: NSObject, ObservableObject, WKNavigationDelegate {
  let web = WKWebView()
  @Published var status = "Sign in on Steam Community to read your Wallpaper Engine subscriptions."
  @Published var failure: String?
  private var sync = SubscriptionSync()
  private var completion: (([Subscription]) -> Void)?

  func start(_ completion: @escaping ([Subscription]) -> Void) {
    self.completion = completion
    sync = SubscriptionSync()
    failure = nil
    status = "Sign in on Steam Community to read your Wallpaper Engine subscriptions."
    web.navigationDelegate = self
    load(SubscriptionSync.url)
  }

  private func load(_ url: URL) {
    web.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
  }

  func cancel() {
    completion = nil
    web.navigationDelegate = nil
    web.stopLoading()
  }

  func webView(
    _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    if action.targetFrame?.isMainFrame == true {
      guard let url = action.request.url, url.scheme == "https",
        let host = url.host, host == "steamcommunity.com" || host == "login.steampowered.com"
      else {
        decisionHandler(.cancel)
        return
      }
    }
    decisionHandler(.allow)
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard let url = webView.url, SubscriptionSync.isListing(url) else { return }
    webView.evaluateJavaScript(SubscriptionSync.extract, in: nil, in: .defaultClient) {
      [weak self] result in
      guard let self, self.web.url == url, let completion = self.completion else { return }
      do {
        guard let values = try result.get() as? JSON else {
          throw Failure("Steam returned an unreadable list.")
        }
        if let next = try self.sync.append(values, from: url) {
          self.status = "Reading subscriptions… \(self.sync.items.count) found"
          self.load(next)
        } else {
          self.cancel()
          completion(self.sync.items)
        }
      } catch { self.failure = error.localizedDescription }
    }
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    if (error as NSError).code != NSURLErrorCancelled { failure = error.localizedDescription }
  }

  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    self.webView(webView, didFail: navigation, withError: error)
  }
}

private struct SteamPage: NSViewRepresentable {
  let web: WKWebView
  func makeNSView(context: Context) -> WKWebView { web }
  func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct SubscriptionView: View {
  @ObservedObject var library: Library
  @StateObject private var listing = SteamListing()
  @State private var reading = false
  @State private var error = ""
  @Environment(\.dismiss) private var dismiss
  let back: () -> Void

  private func refresh() {
    reading = true
    error = ""
    listing.start { items in
      library.saveSubscriptions(items)
      reading = false
    }
  }

  var body: some View {
    let installed = Set(library.items.compactMap(\.workshopID))
    let missing = library.subscriptions.filter { !installed.contains($0.id) }
    let install = Workshop.executable("steamcmd") == nil
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Steam subscriptions").font(.title.bold())
        Spacer()
        Button(reading ? "Retry" : "Sync from Steam", action: refresh)
      }
      if reading {
        Text(listing.failure ?? listing.status)
        SteamPage(web: listing.web)
        Button("Cancel Sync") {
          listing.cancel()
          reading = false
        }
      } else {
        if let date = library.lastSync {
          Text(
            "\(library.subscriptions.count) subscribed · \(missing.count) missing · Last synced \(date.formatted())"
          )
          List(library.subscriptions) { item in
            HStack {
              Link(
                item.title,
                destination: URL(
                  string: "https://steamcommunity.com/sharedfiles/filedetails/?id=\(item.id)")!
              )
              .lineLimit(1)
              Spacer()
              Text(installed.contains(item.id) ? "In library" : "Missing").foregroundStyle(
                .secondary)
            }
          }
        } else {
          Text(
            "Sync from Steam to compare your Wallpaper Engine subscriptions with this Mac’s library."
          )
          Spacer()
        }
        Text(
          "Sync keeps local files when you unsubscribe. Downloading missing items opens SteamCMD in Terminal and may use substantial disk space."
        ).foregroundStyle(.secondary)
        if !error.isEmpty { Text(error).foregroundStyle(.red) }
        HStack {
          Button("Back", action: back)
          Spacer()
          Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
          if !missing.isEmpty {
            Button(
              install
                ? "Install SteamCMD & Download \(missing.count)…"
                : "Download \(missing.count) Missing…"
            ) {
              do {
                try Workshop.start(missing.map(\.id), install: install)
                dismiss()
              } catch { self.error = error.localizedDescription }
            }.disabled(library.loading)
          }
        }
      }
    }
    .padding(20).frame(width: 700, height: 530)
    .onDisappear { listing.cancel() }
  }
}
