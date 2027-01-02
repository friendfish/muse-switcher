import AppKit
import WebKit

// Exercise the production observer without loading a site, account, or app store.
@main struct GroupDocumentTests {
  @MainActor static func main() async throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    let script = "window.__museGroupSession = {binding: '', revision: 0, bind(key){window.observed = key; this.binding = key;}};"
    config.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    let view = WKWebView(frame: .zero, configuration: config)
    var count = 0
    let observer = GroupSessionObserver(view: view) { _ in count += 1 }
    view.navigationDelegate = observer
    var session = GroupSession()
    let original = observer.document
    func localPage(baseURL: URL? = nil) async throws -> UUID {
      let before = observer.document
      view.loadHTMLString("<!doctype html><title>Local page</title><p>test</p>", baseURL: baseURL)
      for _ in 0..<200 {
        try await Task.sleep(nanoseconds: 30_000_000)
        if observer.document != before, !view.isLoading, let text = try? await view.evaluateJavaScript("window.observed") as? String, text == observer.document.uuidString { return observer.document }
      }
      throw NSError(domain: "LocalWebKitDidNotBind", code: 1)
    }
    let first = try await localPage()
    precondition(first != original)
    print("PASS actual first document, local HTML only")
    let address = view.url
    precondition(session.revoke(.expiry))
    let old = session.source(view: view, document: first)
    let second = try await localPage()
    precondition(first != second && view.url == address)
    print("PASS actual same-view, same-address document change")
    let new = session.source(view: view, document: second)
    precondition(!session.recover(started: old, current: new, verified: true))
    print("PASS old observation discarded")
    observer.renewBinding()
    let rebound = try await view.evaluateJavaScript("window.observed") as? String
    precondition(rebound == observer.document.uuidString && second != observer.document && count == 0 && !observer.sawExpiry)
    print("PASS native binding renewal, no unexpected events")

    let originDoc = try await localPage(baseURL: URL(string: "https://muse.ai/"))
    precondition(originDoc == observer.document)
    let preRuntime = await observer.verifyRecoveryOutcome()
    precondition(preRuntime == .unbound && !observer.sawExpiry)
    _ = try await view.evaluateJavaScript("window.__museVerifySession = async () => true; true")
    let verifiedOutcome = await observer.verifyRecoveryOutcome()
    let throttledOutcome = await observer.verifyRecoveryOutcome()
    precondition(verifiedOutcome == .verified && throttledOutcome == .skipped && count == 0)
    print("PASS unbound check preserves cooldown, bound check verifies and rate-limits")
    observer.detach()
  }
}
