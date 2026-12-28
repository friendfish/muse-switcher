import WebKit

/// One observer per view. A new document, including a reload of the same URL,
/// invalidates outstanding observations. Messages carry only an opaque binding.
@MainActor
final class GroupSessionObserver: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
  private(set) weak var view: WKWebView?
  private(set) var document = UUID()
  private var urlObservation: NSKeyValueObservation?
  private var observation = UUID()
  private var checking: UUID?
  private var nextCheck = ContinuousClock.now
  private let onExpiry: (GroupSessionObserver) -> Void

  init(view: WKWebView, onExpiry: @escaping (GroupSessionObserver) -> Void) {
    self.view = view
    self.onExpiry = onExpiry
    super.init()
    let controller = view.configuration.userContentController
    controller.add(self, name: "museGroupSession")
    urlObservation = view.observe(\.url, options: [.new]) { [weak self] _, change in
      // WKWebView updates its URL on the main thread, including SPA routes.
      MainActor.assumeIsolated {
        guard let self, let url = change.newValue ?? nil, Self.isLogin(url) else { return }
        self.reportExpiry()
      }
    }
  }

  // An intervening login route cancels even an already running recovery
  // check. The account still advances only once per continuous loss.
  private func reportExpiry() {
    observation = UUID()
    onExpiry(self)
  }

  private static func trusted(_ host: String) -> Bool {
    host == "muse.ai" || host.hasSuffix(".muse.ai")
  }

  static func isLogin(_ url: URL) -> Bool {
    guard url.scheme == "https", trusted(url.host?.lowercased() ?? "") else { return false }
    return url.path.lowercased().range(of: #"^/(login|signin|signup|auth)\b"#, options: .regularExpression) != nil
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    guard webView === view else { return }
    renewBinding()
    if let url = webView.url, Self.isLogin(url) { reportExpiry() }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    if webView === view { bind() }
  }

  func renewBinding() {
    document = UUID()
    checking = nil
    nextCheck = .now
    bind()
  }

  private func bind() {
    view?.evaluateJavaScript("window.__museGroupSession?.bind('\(document.uuidString)')", completionHandler: nil)
  }

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    let origin = message.frameInfo.securityOrigin
    guard let view, message.webView === view, message.frameInfo.isMainFrame,
          origin.protocol == "https", Self.trusted(origin.host.lowercased()),
          (message.body as? String) == document.uuidString else { return }
    reportExpiry()
  }

  func detach() {
    urlObservation?.invalidate()
    urlObservation = nil
    checking = nil
    view?.configuration.userContentController.removeScriptMessageHandler(forName: "museGroupSession")
  }

  /// Only the result of a newly started verification can prove recovery.
  /// A busy verifier, a navigation, or an indeterminate result leaves work blocked.
  /// An unbound pre-finish document returns early without burning the 15s rate limit.
  func verifyRecovery() async -> Bool {
    guard let view, let url = view.url, url.scheme == "https", Self.trusted(url.host?.lowercased() ?? ""),
          !Self.isLogin(url), checking == nil, ContinuousClock.now >= nextCheck else { return false }
    let ticket = document
    let started = observation
    checking = ticket
    defer { if checking == ticket { checking = nil } }
    let outcome = (try? await view.callAsyncJavaScript("""
      const page = window.__museGroupSession;
      if (!page || page.binding !== ticket || typeof window.__museVerifySession !== 'function') {
        return 'unbound';
      }
      const before = page.revision;
      const ok = await window.__museVerifySession(true);
      return (ok === true && page.binding === ticket && page.revision === before) ? 'ok' : 'failed';
      """, arguments: ["ticket": ticket.uuidString], in: nil, contentWorld: .page)) as? String
    if outcome != "unbound" && document == ticket {
      nextCheck = .now.advanced(by: .seconds(15))
    }
    guard observation == started, document == ticket, let current = view.url, current.scheme == "https",
          Self.trusted(current.host?.lowercased() ?? ""), !Self.isLogin(current) else { return false }
    return outcome == "ok"
  }
}
