import AppKit
import Carbon
import CryptoKit
import Foundation
import UniformTypeIdentifiers
import UserNotifications
import WebKit

private func deterministicDataStoreUUID(for accountId: String) -> UUID {
  if let u = UUID(uuidString: accountId) { return u }
  let digest = Array(SHA256.hash(data: Data("muse-account:\(accountId)".utf8)))
  var b = Array(digest.prefix(16))
  b[6] = (b[6] & 0x0f) | 0x50
  b[8] = (b[8] & 0x3f) | 0x80
  return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
}

private func isSafeExternalHttpUrl(_ url: URL) -> Bool {
  guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
  return !(url.host ?? "").isEmpty
}

private let SIDEBAR_WIDTH: CGFloat = 284
private let TOP_BAR_HEIGHT: CGFloat = 44
private let ACCOUNT_SUBBAR_HEIGHT: CGFloat = 78 // 44px main subbar + 34px quick-prompt bar
private let SPLIT_HEADER_HEIGHT: CGFloat = 32
private let SPLIT_DIVIDER_WIDTH: CGFloat = 6
private let MAX_WARM_VIEWS = 8

// PoC (friendfish/muse-switcher#1): dedicated group-chat WKWebView per account.
// Release builds (`npm run build:app`) keep the global switch OFF by default; enable explicitly
// with `MUSE_SWITCHER_POC_GROUP_WEBVIEW=1` (e.g. `open --env MUSE_SWITCHER_POC_GROUP_WEBVIEW=1 "dist/Muse Switcher.app"`).
// Separate Candidate Builds (`-DMUSE_POC_CANDIDATE_BUILD`, `npm run build:app:candidate`) default
// ordinary startup (no mode parameter, no environment variable) to the verified dedicated view,
// while preserving explicit `MUSE_SWITCHER_POC_GROUP_WEBVIEW=0` (`false`/`no`) for baseline comparison.
#if MUSE_POC_CANDIDATE_BUILD
let IS_POC_CANDIDATE_BUILD = true
#else
let IS_POC_CANDIDATE_BUILD = false
#endif

func resolveDefaultPocGroupWebViewEnabled(
  environment: [String: String] = ProcessInfo.processInfo.environment,
  candidateBuildDefault: Bool = IS_POC_CANDIDATE_BUILD
) -> Bool {
  GroupSession.resolveDefaultPocGroupWebViewEnabled(
    environment: environment,
    candidateBuildDefault: candidateBuildDefault
  )
}

// PoC P05b opt-in remote-stop experiment modes (effective only when POC_GROUP_WEBVIEW_ENABLED,
// and authorized strictly per call on explicit stopGroupGeneration):
// - unset / "none": fail-closed default, never clicks page stop button or aborts streams
// - "current_turn": clicks only when a unique generation-specific stop control is inside the pinned turn's tail assistant row
// - "abort_stream": aborts only a unique in-flight generation POST stream independently proven to match thread + current turn
func resolveConfiguredPocStopMode(
  pocEnabled: Bool,
  environment: [String: String] = ProcessInfo.processInfo.environment
) -> GroupSession.StopMode {
  GroupSession.resolveConfiguredPocStopMode(pocEnabled: pocEnabled, environment: environment)
}

enum WarmMuseViewRole {
  case main
  case group
}

@MainActor
final class ShellWebView: WKWebView {
  var lastMouseDownEvent: NSEvent?

  override func mouseDown(with event: NSEvent) {
    lastMouseDownEvent = event
    super.mouseDown(with: event)
  }
}

@MainActor
private final class WeakSpaceBridgeHandler: NSObject, WKScriptMessageHandler {
  weak var controller: AppController?
  init(controller: AppController) { self.controller = controller }
  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    guard message.name == "museSpaceBridge", let body = message.body as? [String: Any] else { return }
    controller?.handleChildSpaceBridgeMessage(body)
  }
}

@MainActor
private final class WeakGroupEvidenceBridgeHandler: NSObject, WKScriptMessageHandler {
  let accountId: String
  weak var controller: AppController?
  init(accountId: String, controller: AppController) {
    self.accountId = accountId
    self.controller = controller
  }
  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    guard message.name == "museGroupEvidence" else { return }
    controller?.handleGroupEvidenceBridgeMessage(accountId: accountId, message: message)
  }
}

@MainActor
final class PocMainWindow: NSWindow {
  var isGroupView: ((NSResponder?) -> Bool)?
  override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
    if let isGroupView, isGroupView(responder) { return false }
    return super.makeFirstResponder(responder)
  }
}

final class WarmMuseView: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
  let accountId: String
  let role: WarmMuseViewRole
  private(set) var sessionObserver: GroupSessionObserver?
  let webView: WKWebView
  let dataStore: WKWebsiteDataStore
  var ready: Bool = false
  var hasPaintedOnce: Bool = false
  var isForeground: Bool = false
  var bgSuspended: Bool = false
  var suspendTask: Task<Void, Never>?
  var lastUsedMs: Int64 = nowMs()
  var failRetryCount: Int = 0
  private var popupWindows: [NSWindow] = []
  private var pendingPopupWindows: Set<ObjectIdentifier> = []
  private var activeDownloads: [ObjectIdentifier: (id: String, url: URL)] = [:]
  weak var controller: AppController?

  init(
    accountId: String,
    account: MuseAccountRecord,
    frame: NSRect,
    controller owningController: AppController,
    role: WarmMuseViewRole = .main,
    websiteDataStoreOverride: WKWebsiteDataStore? = nil,
    preInitUserScriptForTesting: String? = nil
  ) {
    self.accountId = accountId
    self.role = role
    self.controller = owningController
    let POC_GROUP_WEBVIEW_ENABLED = owningController.POC_GROUP_WEBVIEW_ENABLED
    let POC_GROUP_STOP_MODE = owningController.effectivePocStopMode
    let store: WKWebsiteDataStore
    if let overrideStore = websiteDataStoreOverride {
      store = overrideStore
    } else {
      let uuid = deterministicDataStoreUUID(for: accountId)
      store = WKWebsiteDataStore(forIdentifier: uuid)
      if let proxyUrl = account.proxyUrl, let proxyCfg = makeProxyConfiguration(from: proxyUrl) {
        store.proxyConfigurations = [proxyCfg]
      } else {
        store.proxyConfigurations = []
      }
    }
    self.dataStore = store

    let cfg = WKWebViewConfiguration()
    cfg.websiteDataStore = store
    cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
    cfg.preferences.isElementFullscreenEnabled = true
    cfg.mediaTypesRequiringUserActionForPlayback = []
    let ucc = WKUserContentController()
    if let preJs = preInitUserScriptForTesting, !preJs.isEmpty {
      ucc.addUserScript(WKUserScript(source: preJs, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }
    if let tz = account.timezone, !tz.isEmpty {
      ucc.addUserScript(WKUserScript(source: MuseScripts.timezoneOverrideJs(tz), injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }
    ucc.addUserScript(WKUserScript(source: MuseScripts.backgroundRafInitJs, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    ucc.addUserScript(WKUserScript(source: MuseScripts.backgroundSuspendInitJs, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    if POC_GROUP_WEBVIEW_ENABLED {
      ucc.addUserScript(WKUserScript(source: MuseScripts.groupSessionInitJs, injectionTime: .atDocumentStart, forMainFrameOnly: true))
      if role == .group, POC_GROUP_WEBVIEW_ENABLED {
        ucc.addUserScript(WKUserScript(source: MuseScripts.groupSiteEvidenceInitJs, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.add(WeakGroupEvidenceBridgeHandler(accountId: accountId, controller: owningController), name: "museGroupEvidence")
      }
      if role == .group && POC_GROUP_STOP_MODE == .abortStream {
        ucc.addUserScript(WKUserScript(source: MuseScripts.groupStreamTrackerInitJs, injectionTime: .atDocumentStart, forMainFrameOnly: true))
      }
    }
    ucc.addUserScript(WKUserScript(source: MuseScripts.netHookInitJs, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    ucc.addUserScript(WKUserScript(source: MuseScripts.runtimeInitJs, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    if role == .main {
      ucc.addUserScript(WKUserScript(source: MuseScripts.spaceChildFrameBridgeJs(accountId: accountId), injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: .defaultClient))
      ucc.add(WeakSpaceBridgeHandler(controller: owningController), contentWorld: .defaultClient, name: "museSpaceBridge")
    }
    cfg.userContentController = ucc

    self.webView = WKWebView(frame: frame, configuration: cfg)
    super.init()
    if POC_GROUP_WEBVIEW_ENABLED {
      sessionObserver = GroupSessionObserver(view: webView) { [weak owningController] observer in
        owningController?.sessionExpired(accountId, from: observer)
      }
    }
    self.webView.navigationDelegate = self
    self.webView.uiDelegate = self
    self.webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    self.webView.allowsBackForwardNavigationGestures = true
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    if webView === self.webView { sessionObserver?.webView(webView, didCommit: navigation) }
    // Reveal deferred popup window ONLY when it actually commits a real web page (never for download-only popups!)
    if webView !== self.webView,
       let win = popupWindows.first(where: { $0.contentView === webView }),
       pendingPopupWindows.remove(ObjectIdentifier(win)) != nil {
      win.makeKeyAndOrderFront(nil)
    }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    if webView !== self.webView {
      if let win = popupWindows.first(where: { $0.contentView === webView }) {
        if pendingPopupWindows.remove(ObjectIdentifier(win)) != nil {
          win.makeKeyAndOrderFront(nil)
        }
        let title = (webView.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { win.title = "\(title) · Muse" }
      }
      return
    }
    sessionObserver?.webView(webView, didFinish: navigation)
    let finishedDocument = sessionObserver?.document
    let finishedUrl = (webView.url?.absoluteString ?? "").lowercased()
    if finishedUrl.isEmpty || finishedUrl == "about:blank" {
      return
    }
    ready = true
    failRetryCount = 0
    let accId = self.accountId
    controller?.emitSnapshot()
    if role == .group {
      // PoC: the dedicated group view syncs plugins into itself only. It must
      // never probeAccountView (that injects into the main warm-pool view),
      // never schedule background hibernate, and never touch main-view state.
      Task { @MainActor [weak self] in
        guard let self, let ctrl = self.controller else { return }
        await ctrl.syncPluginsToView(self)
        self.hasPaintedOnce = true
        ctrl.layoutWebViews()
      }
      return
    }
    Task { @MainActor [weak self] in
      guard let self, let ctrl = self.controller else { return }
      await ctrl.syncPluginsToView(self)
      guard ctrl.isWarmViewCurrent(accId, view: self), self.sessionObserver?.document == finishedDocument else { return }
      await ctrl.probeAccountView(accId, forceQuota: false)
      // Give WebKit ~1.4s to paint its real first frame behind uiWebView, then mark hasPaintedOnce
      // so background views can safely hide (0% GPU burn in background, instant reveal on switch!)
      try? await Task.sleep(nanoseconds: 1_400_000_000)
      guard ctrl.isWarmViewCurrent(accId, view: self) else { return }
      self.hasPaintedOnce = true
      if !self.isForeground {
        ctrl.layoutWebViews()
      }
      if ctrl.accountMissingQuotaOrEmail(accId) || ctrl.isActiveAccount(accId) {
        await ctrl.probeAccountView(accId, forceQuota: ctrl.accountMissingQuotaOrEmail(accId))
      }
      if ctrl.isWarmViewCurrent(accId, view: self) && !self.isForeground {
        ctrl.scheduleBackgroundHibernate(for: self, delaySeconds: 1.5)
      }
    }
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    handleNavigationError(error)
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    handleNavigationError(error)
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    ready = false
    hasPaintedOnce = false
    guard let ctrl = controller else { return }
    if role == .group {
      // PoC: fail closed. Evict the dedicated view; the running turn observes
      // ready == false / a missing entry and errors out instead of falling
      // back to the main chat. No recovery card in the group view.
      ctrl.evictBrokenGroupView(accountId, view: self)
      return
    }
    if isForeground || ctrl.isActiveAccount(accountId) {
      renderRecoveryCard(reason: "容器渲染进程意外中断，已自动尝试恢复")
      let accId = self.accountId
      Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        guard let self, let c = self.controller, c.isWarmViewCurrent(accId, view: self), !self.ready else { return }
        self.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
      }
    } else {
      ctrl.evictBrokenWarmView(accountId, view: self)
    }
  }

  private func renderRecoveryCard(reason: String) {
    let escaped = reason
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
    let html = """
    <!doctype html><html><head><meta charset="utf-8"><style>
    body{margin:0;height:100vh;display:flex;align-items:center;justify-content:center;font-family:-apple-system,BlinkMacSystemFont,sans-serif;background:#f8fafc;color:#0f172a;}
    .card{max-width:420px;padding:24px 26px;border-radius:14px;background:#fff;border:1px solid #e2e8f0;box-shadow:0 8px 28px rgba(15,23,42,.08);text-align:center;}
    h3{margin:0 0 8px;font-size:16px;}p{margin:0 0 18px;font-size:13px;color:#475569;line-height:1.6;}
    button{background:#2563eb;color:#fff;border:0;border-radius:8px;padding:9px 18px;font-size:13px;font-weight:600;cursor:pointer;}
    button:hover{background:#1d4ed8;}
    </style></head><body><div class="card"><h3>账号容器连接中断</h3><p>\(escaped)</p><button onclick="location.href='https://muse.ai/'">一键自愈重载</button></div></body></html>
    """
    webView.loadHTMLString(html, baseURL: nil)
  }

  private func handleNavigationError(_ error: Error) {
    let nsErr = error as NSError
    if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return }
    ready = false
    hasPaintedOnce = false
    guard let ctrl = controller else { return }
    if role == .group {
      ctrl.evictBrokenGroupView(accountId, view: self)
      return
    }
    if isForeground || ctrl.isActiveAccount(accountId) {
      if failRetryCount < 1 {
        failRetryCount += 1
        let accId = self.accountId
        Task { @MainActor [weak self] in
          try? await Task.sleep(nanoseconds: 1_200_000_000)
          guard let self, let c = self.controller, c.isWarmViewCurrent(accId, view: self), !self.ready else { return }
          self.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
        }
      } else {
        renderRecoveryCard(reason: "页面加载失败（\(nsErr.localizedDescription)）。请检查该账号的代理节点或网络连接后重试。")
      }
    } else {
      ctrl.evictBrokenWarmView(accountId, view: self)
    }
  }

  func webView(
    _ webView: WKWebView,
    requestMediaCapturePermissionFor origin: WKSecurityOrigin,
    initiatedByFrame frame: WKFrameInfo,
    type: WKMediaCaptureType,
    decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
  ) {
    let host = origin.host.lowercased()
    if host == "muse.ai" || host.hasSuffix(".muse.ai") || host == "meta.com" || host.hasSuffix(".meta.com") {
      decisionHandler(.grant)
    } else {
      decisionHandler(.prompt)
    }
  }

  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
    if role == .group { return nil }
    let url = navigationAction.request.url
    let urlStr = url?.absoluteString ?? ""
    let host = (url?.host ?? "").lowercased()
    let scheme = (url?.scheme ?? "").lowercased()
    let hasExplicitPopupFeatures = windowFeatures.width != nil || windowFeatures.height != nil
    let isOAuthFlowUrl = urlStr.range(
      of: #"(?i)(/oauth|/authorize|/auth/|/login|/signin|/connect|[?&](client_id|redirect_uri|response_type|oauth_token|scope)=)"#,
      options: .regularExpression
    ) != nil
    let matchesDomain: (String) -> Bool = { domain in
      host == domain || host.hasSuffix(".\(domain)")
    }
    let oauthDomains = [
      "muse.ai", "meta.com", "facebook.com",
      "google.com", "googleapis.com", "googleusercontent.com",
      "apple.com", "icloud.com",
      "microsoft.com", "microsoftonline.com", "live.com", "onedrive.com", "sharepoint.com",
      "dropbox.com", "box.com", "notion.so", "notion.com",
      "github.com", "gitlab.com", "slack.com", "atlassian.com",
      "linear.app", "figma.com", "zoom.us", "discord.com",
      "x.com", "twitter.com", "spotify.com", "airtable.com",
      "calendly.com", "hubspot.com", "salesforce.com", "stripe.com"
    ]
    let isSafePopupScheme = url == nil || urlStr == "about:blank" || scheme == "https" || scheme == "http"
    let isMuseOrAuth = isSafePopupScheme && (
      url == nil
      || urlStr == "about:blank"
      || hasExplicitPopupFeatures
      || isOAuthFlowUrl
      || oauthDomains.contains(where: matchesDomain)
    )

    if !isMuseOrAuth, let externalUrl = url {
      if isSafeExternalHttpUrl(externalUrl) {
        NSWorkspace.shared.open(externalUrl)
      }
      return nil
    }
    guard isSafePopupScheme else { return nil }

    // Open Muse cloud browser / OAuth / cloud-drive connector / sub-window in a real isolated popup window
    // sharing this account's WKWebsiteDataStore, proxy, and window.opener / postMessage channel.
    configuration.mediaTypesRequiringUserActionForPlayback = []
    configuration.preferences.isElementFullscreenEnabled = true
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
    let w = max(520, CGFloat(windowFeatures.width?.doubleValue ?? 960))
    let h = max(480, CGFloat(windowFeatures.height?.doubleValue ?? 720))
    let popWin = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: w, height: h),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    popWin.title = "Muse · 授权 / 独立窗口"
    popWin.center()
    popWin.isReleasedWhenClosed = false
    let popWv = WKWebView(frame: popWin.contentView?.bounds ?? NSRect(x: 0, y: 0, width: w, height: h), configuration: configuration)
    popWv.autoresizingMask = [.width, .height]
    popWv.customUserAgent = webView.customUserAgent
    popWv.navigationDelegate = self
    popWv.uiDelegate = self
    popWin.contentView = popWv
    popupWindows.removeAll { !$0.isVisible && !pendingPopupWindows.contains(ObjectIdentifier($0)) }
    popupWindows.append(popWin)

    // Explicit JS popups (e.g. Google Drive / OneDrive / Dropbox OAuth window.open with width/height or OAuth URL)
    // reveal immediately so connectors never think popups are blocked or stall on about:blank redirect chains.
    // Plain target="_blank" links stay hidden until didCommit so file downloads never flash a blank white window.
    if hasExplicitPopupFeatures || isOAuthFlowUrl {
      popWin.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
    } else {
      pendingPopupWindows.insert(ObjectIdentifier(popWin))
      if url == nil || urlStr == "about:blank" {
        Task { @MainActor [weak self, weak popWin, weak popWv] in
          try? await Task.sleep(nanoseconds: 450_000_000)
          guard let self, let popWin, let popWv else { return }
          if self.pendingPopupWindows.contains(ObjectIdentifier(popWin)) {
            let cur = popWv.url?.absoluteString ?? ""
            if !cur.isEmpty && cur != "about:blank" {
              self.pendingPopupWindows.remove(ObjectIdentifier(popWin))
              popWin.makeKeyAndOrderFront(nil)
            }
          }
        }
      }
    }
    return popWv
  }

  private func closeDownloadOnlyPopupIfNeeded(_ webView: WKWebView) {
    guard webView !== self.webView,
          let win = popupWindows.first(where: { $0.contentView === webView }) else { return }
    let key = ObjectIdentifier(win)
    if pendingPopupWindows.remove(key) != nil || (webView.url?.absoluteString ?? "").isEmpty || webView.url?.absoluteString == "about:blank" {
      win.orderOut(nil)
      win.close()
      popupWindows.removeAll { $0 === win }
    }
  }

  func webViewDidClose(_ webView: WKWebView) {
    if let win = popupWindows.first(where: { $0.contentView === webView }) {
      pendingPopupWindows.remove(ObjectIdentifier(win))
      win.close()
      popupWindows.removeAll { $0 === win }
    }
  }

  // MARK: - Native File Upload Picker (<input type="file">)

  func webView(
    _ webView: WKWebView,
    runOpenPanelWith parameters: WKOpenPanelParameters,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor ([URL]?) -> Void
  ) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = parameters.allowsDirectories
    panel.allowsMultipleSelection = parameters.allowsMultipleSelection
    panel.resolvesAliases = true

    let finish: @MainActor (NSApplication.ModalResponse) -> Void = { [weak webView] resp in
      let urls = resp == .OK ? panel.urls : nil
      completionHandler(urls)
      guard let webView else { return }
      if let win = webView.window {
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(webView)
      }
      if urls != nil {
        Task { @MainActor [weak webView] in
          try? await Task.sleep(nanoseconds: 120_000_000)
          guard let webView else { return }
          webView.needsLayout = true
          webView.needsDisplay = true
          _ = try? await webView.evaluateJavaScript(MuseScripts.foregroundResumeReflowJs)
        }
      }
    }

    if let win = webView.window ?? controller?.mainWindow {
      panel.beginSheetModal(for: win) { resp in
        Task { @MainActor in finish(resp) }
      }
    } else {
      panel.begin { resp in
        Task { @MainActor in finish(resp) }
      }
    }
  }

  // MARK: - Native File / Media / Image Downloads (Saves to ~/Downloads)

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
  ) {
    if navigationAction.shouldPerformDownload {
      decisionHandler(.download)
      return
    }
    decisionHandler(.allow)
  }

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationResponse: WKNavigationResponse,
    decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
  ) {
    if let http = navigationResponse.response as? HTTPURLResponse,
       let cd = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(),
       cd.contains("attachment") {
      decisionHandler(.download)
      return
    }
    if !navigationResponse.canShowMIMEType {
      decisionHandler(.download)
      return
    }
    decisionHandler(.allow)
  }

  func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
    download.delegate = self
    closeDownloadOnlyPopupIfNeeded(webView)
  }

  func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
    download.delegate = self
    closeDownloadOnlyPopupIfNeeded(webView)
  }

  private func uniqueDownloadsDestination(suggestedFilename: String) -> URL {
    let downloadsDir = controller?.effectiveDownloadsDir()
      ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
      ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    try? FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)

    let raw = URL(fileURLWithPath: suggestedFilename.trimmingCharacters(in: .whitespacesAndNewlines)).lastPathComponent
    var cleaned = raw
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "\\", with: "_")
      .replacingOccurrences(of: ":", with: "_")
      .replacingOccurrences(of: "\0", with: "")
    while cleaned.hasPrefix(".") { cleaned.removeFirst() }
    cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    let safeName = (cleaned.isEmpty || cleaned == "." || cleaned == "..") ? "muse-file-\(nowMs())" : cleaned

    var candidate = downloadsDir.appendingPathComponent(safeName)
    if !FileManager.default.fileExists(atPath: candidate.path) {
      return candidate
    }
    let ext = candidate.pathExtension
    let base = ext.isEmpty ? safeName : String(safeName.dropLast(ext.count + 1))
    var n = 1
    while FileManager.default.fileExists(atPath: candidate.path) && n < 999 {
      let nextName = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
      candidate = downloadsDir.appendingPathComponent(nextName)
      n += 1
    }
    if FileManager.default.fileExists(atPath: candidate.path) {
      let tsName = ext.isEmpty ? "\(base)-\(nowMs())" : "\(base)-\(nowMs()).\(ext)"
      candidate = downloadsDir.appendingPathComponent(tsName)
    }
    return candidate
  }

  func download(
    _ download: WKDownload,
    decideDestinationUsing response: URLResponse,
    suggestedFilename: String,
    completionHandler: @escaping @MainActor (URL?) -> Void
  ) {
    let dest = uniqueDownloadsDestination(suggestedFilename: suggestedFilename)
    let dlId = UUID().uuidString.lowercased()
    activeDownloads[ObjectIdentifier(download)] = (id: dlId, url: dest)
    let expected = max(response.expectedContentLength, download.progress.totalUnitCount)
    controller?.registerDownload(
      id: dlId,
      download: download,
      filename: dest.lastPathComponent,
      path: dest.path,
      totalBytes: expected > 0 ? expected : 0
    )
    completionHandler(dest)
  }

  func downloadDidFinish(_ download: WKDownload) {
    let key = ObjectIdentifier(download)
    guard let info = activeDownloads.removeValue(forKey: key) else { return }
    controller?.completeDownload(id: info.id, url: info.url)
  }

  func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
    let key = ObjectIdentifier(download)
    guard let info = activeDownloads.removeValue(forKey: key) else {
      controller?.handleDownloadFailed(message: error.localizedDescription)
      return
    }
    controller?.failDownload(id: info.id, message: error.localizedDescription)
  }
}

@MainActor
private final class MobileMirrorView: NSObject, WKNavigationDelegate {
  let accountId: String
  let webView: WKWebView
  var ready: Bool = false
  var lastUsedMs: Int64 = nowMs()
  var openedSpacesOnce: Bool = false

  init(accountId: String, account: MuseAccountRecord, frame: NSRect) {
    self.accountId = accountId
    let uuid = deterministicDataStoreUUID(for: accountId)
    let store = WKWebsiteDataStore(forIdentifier: uuid)
    if let proxyUrl = account.proxyUrl, let proxyCfg = makeProxyConfiguration(from: proxyUrl) {
      store.proxyConfigurations = [proxyCfg]
    } else {
      store.proxyConfigurations = []
    }
    let cfg = WKWebViewConfiguration()
    cfg.websiteDataStore = store
    cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
    cfg.mediaTypesRequiringUserActionForPlayback = []
    let ucc = WKUserContentController()
    if let tz = account.timezone, !tz.isEmpty {
      ucc.addUserScript(WKUserScript(source: MuseScripts.timezoneOverrideJs(tz), injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }
    ucc.addUserScript(WKUserScript(source: MuseScripts.backgroundRafInitJs, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    // Inject into isolated .defaultClient world so CSP/sandbox on Muse Space iframes NEVER blocks tap/scroll handlers!
    ucc.addUserScript(WKUserScript(source: MuseScripts.mobileMirrorChildFrameJs, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient))
    cfg.userContentController = ucc

    self.webView = WKWebView(frame: frame, configuration: cfg)
    super.init()
    self.webView.navigationDelegate = self
    self.webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.15.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    self.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    ready = true
  }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate, WKScriptMessageHandlerWithReply, WKNavigationDelegate, WKUIDelegate, UNUserNotificationCenterDelegate {
  private var window: NSWindow!
  var mainWindow: NSWindow? { window }
  private var containerView: NSView!
  private var uiWebView: ShellWebView!
  private var hudToast = NativeHudToastView(frame: .zero)
  private var statusItem: NSStatusItem?

  private let userDataDir: URL
  private let storeUrl: URL
  private let skillsDir: URL
  private var store: MuseStoreFile
  private let usageTracker: UsageTracker
  private let museCodeProxy = MuseCodeProxyServer()
  private let mcpGateway = McpGatewayServer()
  private var globalQuickSendHotKeyRef: EventHotKeyRef?
  private var globalHotKeyHandlerRef: EventHandlerRef?

  private var activeSection: String = "accounts"
  private var activeAccountId: String?
  private var activeGroupId: String?
  private var modalOpen: Bool = false
  private var sidebarCollapsed: Bool = false
  private var miniMode: Bool = false
  private var preMiniFrame: NSRect?
  private var splitSecondaryAccountId: String? = nil
  private var splitRatio: CGFloat = 0.5
  private var notice: String?
  private var updateState: UpdateState = UpdateState.initial(
    currentVersion: (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.1.0"
  )

  private var warmPool: [String: WarmMuseView] = [:]
  // PoC: dedicated group-chat views, parallel to warmPool. They share the
  // account's WKWebsiteDataStore (login state) but are never counted toward
  // MAX_WARM_VIEWS / sameProxyWarmLimit and never evicted by warm-pool logic.
  private var groupPool: [String: WarmMuseView] = [:]
  private var groupPoolIdleTasks: [String: Task<Void, Never>] = [:]
  // PoC: bumped when an account session is cleared/replaced so in-flight
  // group turns from the old session cannot send, write back, bind or stop
  // new work (P08). Captured per turn in runSingleMemberTurn.
  private var groupSessions: [String: GroupSession] = [:]
  private var coldObservers: [String: GroupSessionObserver] = [:]
  private var coldRecoveryQueue = GroupSession.RecoveryQueue()
  private var coldRecoveryWaitTask: Task<Void, Never>?
  private struct PendingInFlightStopIntent {
    let accountId: String
    let entry: WarmMuseView
    let groupId: String
    let messageId: String
    let expectedJobId: String
    let expectedAttemptSeq: Int
    let expectedTopicEpoch: Int
    let expectedAccountGen: Int
    let expectedRunGen: Int
    let expectedMsgGen: Int
    let expectedSource: GroupSession.Source
    let expectedRequestId: String?
    let allowFirstFrameRequestMint: Bool
    let requestedMode: GroupSession.StopMode
    let observeReceipt: Bool
  }

  // PoC: per-message group job identity so skip/reroute/stop revoke only the
  // corresponding job and verify view/session/route before clicking stop.
  private struct GroupJobInfo {
    let jobId: String
    let attemptSeq: Int
    let accountId: String
    let groupId: String
    let topicEpoch: Int
    let expectedPath: String
    let sessionGen: Int
    let msgGen: Int
    var lastFrameLedgerConfirmed: Bool = false
    var pollFrameInFlight: Bool = false
    var pendingStopIntent: PendingInFlightStopIntent? = nil
  }
  private var activeGroupJobByMsg: [String: GroupJobInfo] = [:]
  private var pendingTurnLedger = GroupSession.PendingTurnLedger()
  private let liveSiteEvidenceBook = GroupSession.LiveSiteEvidenceBook()
  var siteEvidenceProvider: GroupSession.SiteEvidenceProvider = .unknown
  var groupWakeSettleDelayNs: UInt64 = 380_000_000
  var groupSendRetryDelayNs: UInt64 = 500_000_000
  var groupPollIntervalNs: UInt64 = 450_000_000
  var groupCreatePollIntervalNs: UInt64 = 350_000_000
  var persistThreadLedgerOverrideForTesting: ((GroupThreadLedgerSnapshot) -> Bool)?
  var pocStopModeOverrideForTesting: GroupSession.StopMode?
  var pollFrameTimeoutOverrideNsForTesting: UInt64?
  var onPollFrameDispatchedForTesting: ((String) -> Void)?
  var makeOfflineGroupViewForTesting: ((String, MuseAccountRecord) -> WarmMuseView)?
  private(set) var ensureAccountViewCallCountForTesting: Int = 0
  private var observedMainChatThreadIds: [String: Set<String>] = [:]
  private var externalAgentGenerations: [String: Int] = [:]
  private var groupMemberEpochs: [String: Int] = [:]
  private var accountErrors: [String: String] = [:]
  private var accountBotStates: [String: String] = [:]
  private var syncingAccountIds: Set<String> = []
  private var typedEmailHints: [String: String] = [:]
  private var busyMembers: Set<String> = []
  private var inFlightGroupCounts: [String: Int] = [:]
  private var activeMemberTurns: Set<String> = []
  private var groupRunGen: [String: Int] = [:]
  private var activeGroupTasks: [String: [UUID: Task<Void, Never>]] = [:]
  private var cooldownUntilMs: [String: Int64] = [:]
  private var videoCooldownUntilMs: [String: Int64] = [:]
  private var messageTurnGen: [String: Int] = [:]
  private var accountAutoApproveCounts: [String: Int] = [:]
  private var lastAssignedMs: [String: Int64] = [:]
  private var stickyChannelAccount: [String: MemberKey] = [:]
  private var groupContextSynced: [String: String] = [:]

  private var probeTimer: Timer?
  private var probeIdleTickCount: Int = 0
  private var silentSyncTimer: Timer?
  private var updateCheckTimer: Timer?
  private var relayVaultTimer: Timer?
  private var downloadProgressTimer: Timer?
  private var relayVaultStatus: RelayVaultStatus = RelayVaultStatus.empty()
  private var relayVaultCooldowns: [String: Int64] = [:]
  private var relayVaultLatchedAccounts: Set<String> = []
  private var dispatchedEmergencyFiles: [String] = []
  private var relayVaultInFlight: Bool = false
  private var relayVaultLastScanMs: Int64 = 0
  private var downloadItems: [DownloadItemRecord] = []
  private var liveDownloads: [String: WKDownload] = [:]
  private var relayService: RelayService?
  private var relayState: RelayState = RelayState.idle()
  private var relayActiveUntilMs: [String: Int64] = [:]
  private var relayCleanupTask: Task<Void, Never>?
  private var childSpaceFrames: [String: [String: [String: Any]]] = [:]
  private var lastOpenedSpaceKey: [String: String] = [:]
  private var mobileMirrorWindow: NSWindow?
  private var mobileMirrorContainer: NSView?
  private var mobileMirrorPool: [String: MobileMirrorView] = [:]
  private var activeMobileMirrorAccountId: String?
  private var metaEmailProbedAtMs: [String: Int64] = [:]
  private var metaEmailProbeInflight: Set<String> = []
  private var coldSyncInflight: Bool = false
  private var prewarmInflight: Bool = false
  private var warmupInflight: Bool = false
  private var mouseDownMonitor: Any?
  private var lastWindowMouseDown: NSEvent?
  private var isQuitting = false

  let POC_GROUP_WEBVIEW_ENABLED: Bool

  var effectivePocStopMode: GroupSession.StopMode {
    pocStopModeOverrideForTesting ?? resolveConfiguredPocStopMode(pocEnabled: POC_GROUP_WEBVIEW_ENABLED)
  }

  convenience override init() {
    let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    self.init(userDataDir: appSupport.appendingPathComponent("MuseSwitcher", isDirectory: true))
  }

  init(
    userDataDir: URL,
    pocGroupWebViewEnabled: Bool = resolveDefaultPocGroupWebViewEnabled()
  ) {
    self.POC_GROUP_WEBVIEW_ENABLED = pocGroupWebViewEnabled
    self.userDataDir = userDataDir
    self.storeUrl = userDataDir.appendingPathComponent("muse-switcher-store.json")
    self.skillsDir = userDataDir.appendingPathComponent("skills", isDirectory: true)
    try? FileManager.default.createDirectory(at: skillsDir, withIntermediateDirectories: true)
    var loadedStore = StorePersistence.load(from: storeUrl)
    let restoredLedger = GroupSession.PendingTurnLedger(
      restoring: loadedStore.groupThreadLedger,
      existingGroups: loadedStore.groupChats
    )
    loadedStore.groupThreadLedger = restoredLedger.snapshot()
    var staleRetired = false
    for g in loadedStore.groupChats.indices {
      for i in loadedStore.groupChats[g].messages.indices {
        let st = loadedStore.groupChats[g].messages[i].status
        if loadedStore.groupChats[g].messages[i].role == "assistant" &&
            ["queued", "sending", "streaming"].contains(st) {
          loadedStore.groupChats[g].messages[i].status = "error"
          loadedStore.groupChats[g].messages[i].error = "应用重启，上一进程未完成的本地采集已终止"
          staleRetired = true
        }
      }
    }
    if staleRetired {
      _ = StorePersistence.saveAtomic(loadedStore, to: storeUrl)
    }
    self.store = loadedStore
    self.pendingTurnLedger = restoredLedger
    self.usageTracker = UsageTracker(userDataDir: userDataDir)
    super.init()
    if POC_GROUP_WEBVIEW_ENABLED {
      self.siteEvidenceProvider = liveSiteEvidenceBook.provider
    }

    if let last = store.lastActiveAccountId, store.accounts.contains(where: { $0.id == last }) {
      self.activeAccountId = last
    } else {
      self.activeAccountId = store.accounts.first?.id
    }
    self.activeGroupId = store.groupChats.first?.id
  }

  // MARK: - Offline Local-HTML WebKit Verification Helpers

  var currentStoreForTesting: MuseStoreFile { store }
  var ledgerSnapshotForTesting: GroupThreadLedgerSnapshot { pendingTurnLedger.snapshot() }

  func resetEnsureAccountViewCallCountForTesting() {
    ensureAccountViewCallCountForTesting = 0
  }

  func configureOfflineTestEnvironment(
    account: MuseAccountRecord,
    group: GroupChatRecord,
    dedicatedView: WarmMuseView? = nil,
    mainView: WarmMuseView? = nil
  ) {
    var dedMap: [String: WarmMuseView] = [:]
    if let dedicatedView { dedMap[account.id] = dedicatedView }
    var mainMap: [String: WarmMuseView] = [:]
    if let mainView { mainMap[account.id] = mainView }
    configureOfflineMultiAccountTestEnvironment(
      accounts: [account],
      group: group,
      dedicatedViews: dedMap,
      mainViews: mainMap
    )
  }

  func configureOfflineMultiAccountTestEnvironment(
    accounts: [MuseAccountRecord],
    group: GroupChatRecord,
    dedicatedViews: [String: WarmMuseView] = [:],
    mainViews: [String: WarmMuseView] = [:]
  ) {
    store.accounts = accounts
    store.groupChats = [group]
    groupSessions.removeAll()
    groupPool.removeAll()
    warmPool.removeAll()
    for (_, task) in groupPoolIdleTasks { task.cancel() }
    groupPoolIdleTasks.removeAll()
    for acc in accounts {
      groupSessions[acc.id] = GroupSession()
      if let ded = dedicatedViews[acc.id] {
        groupPool[acc.id] = ded
      }
      if let main = mainViews[acc.id] {
        warmPool[acc.id] = main
      }
    }
    pendingTurnLedger = GroupSession.PendingTurnLedger(
      restoring: store.groupThreadLedger,
      existingGroups: store.groupChats
    )
    _ = StorePersistence.saveAtomic(store, to: storeUrl)
  }

  func teardownOfflineViewsForTesting() {
    for (_, task) in groupPoolIdleTasks { task.cancel() }
    groupPoolIdleTasks.removeAll()
    for (_, entry) in groupPool {
      entry.sessionObserver?.detach()
      entry.suspendTask?.cancel()
      entry.webView.stopLoading()
      entry.webView.removeFromSuperview()
    }
    groupPool.removeAll()
    for (_, entry) in warmPool {
      entry.sessionObserver?.detach()
      entry.suspendTask?.cancel()
      entry.webView.stopLoading()
      entry.webView.removeFromSuperview()
    }
    warmPool.removeAll()
  }

  @discardableResult
  func sendGroupMessageForTesting(
    groupId: String,
    content: String,
    targetMembers: [MemberKey]? = nil,
    autoChannels: [String]? = nil,
    attachments: [GroupChatAttachment]? = nil,
    quote: GroupQuoteRef? = nil,
    discussionRounds: Int = 1
  ) async throws -> ManagerSnapshot {
    try await sendGroupMessage(
      groupId: groupId,
      content: content,
      targetMembers: targetMembers,
      autoChannels: autoChannels,
      attachments: attachments,
      quote: quote,
      discussionRounds: discussionRounds
    )
  }

  @discardableResult
  func retryGroupMessageForTesting(
    groupId: String,
    messageId: String
  ) async throws -> ManagerSnapshot {
    try await retryGroupMessage(groupId: groupId, messageId: messageId)
  }

  func waitForGroupTasksForTesting(groupId: String, timeoutMs: Int = 30_000) async -> Bool {
    let checks = max(1, timeoutMs / 20)
    for _ in 0..<checks {
      if activeGroupTasks[groupId]?.isEmpty ?? true {
        return true
      }
      try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return activeGroupTasks[groupId]?.isEmpty ?? true
  }

  func attachOfflineViewsForTesting(
    accountId: String,
    dedicatedView: WarmMuseView?,
    mainView: WarmMuseView? = nil
  ) {
    if groupSessions[accountId] == nil {
      groupSessions[accountId] = GroupSession()
    }
    if let dedicatedView {
      groupPool[accountId] = dedicatedView
    } else {
      groupPool.removeValue(forKey: accountId)
    }
    if let mainView {
      warmPool[accountId] = mainView
    } else {
      warmPool.removeValue(forKey: accountId)
    }
  }

  func startGroupNewTopicForTesting(groupId: String, keepSharedContext: Bool = true) async throws {
    _ = try await dispatch(method: "startGroupNewTopic", args: [groupId, keepSharedContext])
  }

  func prepareOfflineTurnRowForTesting(groupId: String, message: GroupChatMessage) {
    guard let gIdx = store.groupChats.firstIndex(where: { $0.id == groupId }) else { return }
    if let mIdx = store.groupChats[gIdx].messages.firstIndex(where: { $0.id == message.id }) {
      store.groupChats[gIdx].messages[mIdx] = message
    } else {
      store.groupChats[gIdx].messages.append(message)
    }
    _ = StorePersistence.saveAtomic(store, to: storeUrl)
  }

  func activeSubmitOperationForTesting(messageId: String) -> GroupSession.SubmitOperationKey? {
    guard let info = activeGroupJobByMsg[messageId] else { return nil }
    return GroupSession.SubmitOperationKey(
      accountId: info.accountId,
      groupId: info.groupId,
      topicEpoch: info.topicEpoch,
      sessionGen: info.sessionGen,
      jobId: info.jobId,
      attemptSeq: info.attemptSeq
    )
  }

  func activeCreateOperationForTesting(accountId: String, groupId: String) -> GroupSession.CreateOperationKey? {
    let slot = GroupSession.PendingTurnLedger.SlotKey(
      accountId: accountId,
      groupId: groupId,
      topicEpoch: pendingTurnLedger.topicEpoch(forGroup: groupId)
    )
    return pendingTurnLedger.activeCreateAction(for: slot)
  }

  func sessionSourceForTesting(accountId: String, webView: WKWebView) -> GroupSession.Source? {
    sessionSource(accountId, for: webView)
  }

  func accountGenerationForTesting(_ accountId: String) -> Int {
    generation(accountId)
  }

  func stopOfflineMessageForTesting(groupId: String, messageId: String) {
    if let op = activeSubmitOperationForTesting(messageId: messageId) {
      pendingTurnLedger.invalidateTargetedStopRequest(forOperation: op, permanent: true)
    }
    guard let gIdx = store.groupChats.firstIndex(where: { $0.id == groupId }),
          let mIdx = store.groupChats[gIdx].messages.firstIndex(where: { $0.id == messageId }) else { return }
    store.groupChats[gIdx].messages[mIdx].status = "stopped"
    messageTurnGen[messageId, default: 0] += 1
    activeGroupJobByMsg.removeValue(forKey: messageId)
    _ = StorePersistence.saveAtomic(store, to: storeUrl)
  }

  func activeTargetedStopRequestForTesting(messageId: String) -> GroupSession.TargetedStopSnapshot? {
    guard let op = activeSubmitOperationForTesting(messageId: messageId) else { return nil }
    return pendingTurnLedger.activeTargetedStopRequest(forOperation: op)
  }

  var currentNoticeForTesting: String? { notice }
  var storeFileUrlForTesting: URL { storeUrl }

  func bumpMessageTurnGenForTesting(messageId: String) -> Int {
    if let op = activeSubmitOperationForTesting(messageId: messageId) {
      pendingTurnLedger.invalidateTargetedStopRequest(forOperation: op, permanent: true)
    }
    messageTurnGen[messageId, default: 0] += 1
    return messageTurnGen[messageId] ?? 0
  }

  @discardableResult
  func stopGroupGenerationForTesting(groupId: String) -> ManagerSnapshot {
    stopGroupGeneration(groupId: groupId)
  }

  func runOfflineSingleMemberTurnForTesting(
    groupId: String,
    member: EligibleMember,
    msgId: String,
    rawContent: String,
    expectedGen: Int? = nil,
    expectedMsgGen: Int? = nil
  ) async -> String? {
    let accGen = generation(member.key.id)
    let effGen = expectedGen ?? (groupRunGen[groupId] ?? 0)
    let effMsgGen = expectedMsgGen ?? (messageTurnGen[msgId] ?? 0)
    return await runSingleMemberTurn(
      groupId: groupId,
      member: member,
      msgId: msgId,
      rawContent: rawContent,
      stageInstr: nil,
      hopDepth: 0,
      attachments: [],
      expectedGen: effGen,
      expectedMsgGen: effMsgGen,
      expectedAccountGen: accGen,
      dispatchAccountGens: [member.key.id: accGen],
      requireGroupMembership: true
    )
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    setupMainMenu()
    setupTray()
    setupNotifications()
    setupMainWindow()
    startTimers()
    setupRelayService()
    setupMuseCodeProxy()

    if let accId = activeAccountId {
      Task { @MainActor in
        _ = try? await ensureAccountView(accId, foreground: true)
        layoutWebViews()
      }
    }

    // Startup: refresh cookie expiry immediately; give the foreground account 4s of full network/CPU priority
    // before gently prewarming eligible peers and syncing any remaining missing cold metadata.
    Task { @MainActor [weak self] in
      guard let self else { return }
      await self.refreshAllCookieExpiries()
      try? await Task.sleep(nanoseconds: 4_000_000_000)
      guard !self.isQuitting else { return }
      await self.prewarmEligibleColdAccounts()
      try? await Task.sleep(nanoseconds: 5_000_000_000)
      guard !self.isQuitting else { return }
      await self.syncMissingColdAccounts()
    }

    if store.settings.autoCheckUpdates {
      Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: 3_500_000_000)
        guard let self, !self.isQuitting else { return }
        await self.performUpdateCheck(silent: true)
      }
    }

    if store.settings.autoWarmupOnStart {
      Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: 4_500_000_000)
        guard let self, !self.isQuitting, self.store.settings.autoWarmupOnStart else { return }
        _ = await self.warmupAccountContainers(requestedIds: nil)
      }
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    !store.settings.minimizeToTray
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag { window.makeKeyAndOrderFront(nil) }
    return true
  }

  func applicationWillTerminate(_ notification: Notification) {
    isQuitting = true
    probeTimer?.invalidate()
    silentSyncTimer?.invalidate()
    updateCheckTimer?.invalidate()
    relayVaultTimer?.invalidate()
    downloadProgressTimer?.invalidate()
    relayService?.stop()
    museCodeProxy.stop()
    mcpGateway.stop()
    if let hk = globalQuickSendHotKeyRef {
      UnregisterEventHotKey(hk)
      globalQuickSendHotKeyRef = nil
    }
    if let hr = globalHotKeyHandlerRef {
      RemoveEventHandler(hr)
      globalHotKeyHandlerRef = nil
    }
    if let mon = mouseDownMonitor {
      NSEvent.removeMonitor(mon)
      mouseDownMonitor = nil
    }
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if !isQuitting && store.settings.minimizeToTray {
      window.orderOut(nil)
      return false
    }
    return true
  }

  func windowDidResize(_ notification: Notification) {
    positionTrafficLights()
    layoutWebViews()
  }

  func windowDidEndLiveResize(_ notification: Notification) {
    positionTrafficLights()
  }

  // MARK: - WKUIDelegate (Native macOS confirm / alert dialogs for UI WebView)

  func webView(
    _ webView: WKWebView,
    runJavaScriptAlertPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor () -> Void
  ) {
    let alert = NSAlert()
    alert.messageText = "Muse Switcher"
    alert.informativeText = message
    alert.alertStyle = .informational
    alert.addButton(withTitle: "确定")
    if let win = window {
      alert.beginSheetModal(for: win) { _ in completionHandler() }
    } else {
      alert.runModal()
      completionHandler()
    }
  }

  func webView(
    _ webView: WKWebView,
    runJavaScriptConfirmPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor (Bool) -> Void
  ) {
    let alert = NSAlert()
    alert.messageText = "请确认"
    alert.informativeText = message
    alert.alertStyle = .warning
    alert.addButton(withTitle: "确定")
    alert.addButton(withTitle: "取消")
    if let win = window {
      alert.beginSheetModal(for: win) { resp in
        completionHandler(resp == .alertFirstButtonReturn)
      }
    } else {
      let resp = alert.runModal()
      completionHandler(resp == .alertFirstButtonReturn)
    }
  }

  private func positionTrafficLights() {
    let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    let xs: [CGFloat] = [16, 36, 56]
    for (idx, kind) in buttons.enumerated() {
      guard let btn = window?.standardWindowButton(kind) else { continue }
      var f = btn.frame
      f.origin.x = xs[idx]
      f.origin.y = 1
      btn.setFrameOrigin(f.origin)
    }
  }

  // MARK: - Window, Menu & Tray

  private func setupMainMenu() {
    let mainMenu = NSMenu()

    let appMenuItem = NSMenuItem()
    let appMenu = NSMenu(title: "Muse Switcher")
    appMenu.addItem(withTitle: "关于 Muse Switcher", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
    let checkUpdItem = NSMenuItem(title: "检查更新…", action: #selector(handleMenuCheckUpdates), keyEquivalent: "")
    checkUpdItem.target = self
    appMenu.addItem(checkUpdItem)
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: "隐藏 Muse Switcher", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    appMenu.addItem(.separator())
    let quitItem = NSMenuItem(title: "退出 Muse Switcher", action: #selector(quitApp), keyEquivalent: "q")
    quitItem.target = self
    appMenu.addItem(quitItem)
    appMenuItem.submenu = appMenu
    mainMenu.addItem(appMenuItem)

    let editMenuItem = NSMenuItem()
    let editMenu = NSMenu(title: "编辑")
    editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
    editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
    editMenu.addItem(.separator())
    editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editMenuItem.submenu = editMenu
    mainMenu.addItem(editMenuItem)

    let switchMenuItem = NSMenuItem()
    let switchMenu = NSMenu(title: "账号")
    for idx in 1...9 {
      let item = NSMenuItem(title: "切换到账号 \(idx)", action: #selector(handleShortcutSwitch(_:)), keyEquivalent: "\(idx)")
      item.tag = idx
      item.target = self
      switchMenu.addItem(item)
    }
    switchMenu.addItem(.separator())
    let prevItem = NSMenuItem(title: "上一个账号", action: #selector(handleShortcutPrev), keyEquivalent: "[")
    prevItem.target = self
    switchMenu.addItem(prevItem)
    let nextItem = NSMenuItem(title: "下一个账号", action: #selector(handleShortcutNext), keyEquivalent: "]")
    nextItem.target = self
    switchMenu.addItem(nextItem)
    switchMenuItem.submenu = switchMenu
    mainMenu.addItem(switchMenuItem)

    NSApp.mainMenu = mainMenu
  }

  @objc private func quitApp() {
    isQuitting = true
    NSApp.terminate(nil)
  }

  @objc private func handleMenuCheckUpdates() {
    Task { @MainActor in
      await performUpdateCheck(silent: false)
    }
  }

  private func currentAppVersion() -> String {
    (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.1.0"
  }

  @discardableResult
  func performUpdateCheck(silent: Bool) async -> ManagerSnapshot {
    if updateState.status == "downloading" || updateState.status == "installing" {
      return makeSnapshot()
    }
    let ver = currentAppVersion()
    updateState.status = "checking"
    updateState.currentVersion = ver
    updateState.message = "正在检查 GitHub 最新版本…"
    emitSnapshot()

    let res = await fetchLatestGithubRelease(currentVersion: ver)
    updateState = res
    if !silent {
      if res.hasUpdate {
        notice = "发现新版本 v\(res.latestVersion ?? "")，点击顶部「更新」即可自动安装"
      } else if res.status == "up_to_date" {
        notice = "当前已是最新版本 v\(ver)"
      } else if let msg = res.message {
        notice = msg
      }
    }
    let snap = makeSnapshot()
    emitSnapshot(snap)
    return snap
  }

  func performAutoInstallUpdate() async throws -> ManagerSnapshot {
    guard updateState.hasUpdate, let dlUrl = updateState.downloadUrl, !dlUrl.isEmpty else {
      throw AppError("当前没有可自动安装的新版本，请先检查更新")
    }
    guard updateState.status != "downloading" && updateState.status != "installing" else {
      return makeSnapshot()
    }

    let ver = currentAppVersion()
    let expectedSize = updateState.assetSize
    let expectedSha = updateState.assetSha256
    updateState.status = "downloading"
    updateState.progress = 0.02
    updateState.message = "准备下载更新包…"
    emitSnapshot()

    do {
      let prepared = try await downloadAndPrepareAutoUpdate(
        downloadUrl: dlUrl,
        expectedSize: expectedSize,
        expectedSha256: expectedSha,
        currentVersion: ver
      ) { [weak self] status, progress, msg in
        Task { @MainActor [weak self] in
          guard let self else { return }
          self.updateState.status = status
          self.updateState.progress = progress
          self.updateState.message = msg
          self.emitSnapshot()
        }
      }

      updateState.status = "installing"
      updateState.progress = 1.0
      updateState.message = "正在替换为新版本并自动重启…"
      notice = "正在更新至 v\(updateState.latestVersion ?? "")，应用将自动重启…"
      let snap = makeSnapshot()
      emitSnapshot(snap)

      try spawnSwapAndRelaunchHelper(scriptArgs: prepared.scriptArgs)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
        self?.quitApp()
      }
      return snap
    } catch {
      updateState.status = "error"
      updateState.progress = 0
      updateState.message = error.localizedDescription
      emitSnapshot()
      throw error
    }
  }

  @objc private func handleShortcutSwitch(_ sender: NSMenuItem) {
    let idx = sender.tag - 1
    guard idx >= 0 && idx < store.accounts.count else { return }
    let accId = store.accounts[idx].id
    Task { @MainActor in _ = try? await selectAccount(accId) }
  }

  @objc private func handleShortcutPrev() { switchByOffset(-1) }
  @objc private func handleShortcutNext() { switchByOffset(1) }

  private func switchByOffset(_ delta: Int) {
    guard !store.accounts.isEmpty else { return }
    let cur = store.accounts.firstIndex(where: { $0.id == activeAccountId }) ?? 0
    let next = (cur + delta + store.accounts.count) % store.accounts.count
    let accId = store.accounts[next].id
    Task { @MainActor in _ = try? await selectAccount(accId) }
  }

  private func makeVectorTrayIcon() -> NSImage {
    let size = NSSize(width: 18, height: 18)
    let img = NSImage(size: size, flipped: false) { rect in
      guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
      ctx.setAllowsAntialiasing(true)
      ctx.setShouldAntialias(true)

      // Option A: Stacked multi-account card silhouette with the official Muse cursive 'm' cut out of the front card.
      // 1) Back card peeking out top-right (AppKit bottom-left origin: high x, high y)
      let backPath = CGMutablePath()
      backPath.move(to: CGPoint(x: 5.8, y: 15.8))
      backPath.addLine(to: CGPoint(x: 13.8, y: 15.8))
      backPath.addArc(
        tangent1End: CGPoint(x: 16.4, y: 15.8),
        tangent2End: CGPoint(x: 16.4, y: 13.2),
        radius: 2.5
      )
      backPath.addLine(to: CGPoint(x: 16.4, y: 5.8))
      ctx.addPath(backPath)
      ctx.setStrokeColor(NSColor.black.cgColor)
      ctx.setLineWidth(1.45)
      ctx.setLineCap(.round)
      ctx.setLineJoin(.round)
      ctx.strokePath()

      // 2) Solid rounded front card
      let cardRect = CGRect(x: 1.5, y: 1.7, width: 12.2, height: 11.8)
      let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 2.8, cornerHeight: 2.8, transform: nil)
      ctx.addPath(cardPath)
      ctx.setFillColor(NSColor.black.cgColor)
      ctx.fillPath()

      // 3) Knock out the official Muse cursive 'm' inside the front card
      let box = CGRect(x: 2.85, y: 4.15, width: 9.5, height: 6.9)
      func pt(_ nx: CGFloat, _ ny: CGFloat) -> CGPoint {
        CGPoint(x: box.minX + nx * box.width, y: box.maxY - ny * box.height)
      }

      let mPath = CGMutablePath()
      mPath.move(to: pt(0.03, 0.42))
      mPath.addCurve(to: pt(0.22, 0.12), control1: pt(0.08, 0.25), control2: pt(0.16, 0.12))
      mPath.addCurve(to: pt(0.16, 0.86), control1: pt(0.26, 0.12), control2: pt(0.17, 0.62))
      mPath.addCurve(to: pt(0.51, 0.17), control1: pt(0.22, 0.66), control2: pt(0.41, 0.17))
      mPath.addCurve(to: pt(0.45, 0.86), control1: pt(0.56, 0.17), control2: pt(0.46, 0.64))
      mPath.addCurve(to: pt(0.79, 0.26), control1: pt(0.51, 0.66), control2: pt(0.70, 0.26))
      mPath.addCurve(to: pt(0.75, 0.84), control1: pt(0.84, 0.26), control2: pt(0.73, 0.68))
      mPath.addCurve(to: pt(0.97, 0.56), control1: pt(0.78, 0.90), control2: pt(0.90, 0.72))

      ctx.saveGState()
      ctx.setBlendMode(.clear)
      ctx.addPath(mPath)
      ctx.setLineWidth(1.38)
      ctx.setLineCap(.round)
      ctx.setLineJoin(.round)
      ctx.strokePath()
      ctx.restoreGState()
      return true
    }
    img.isTemplate = true
    return img
  }

  private func setupTray() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = makeVectorTrayIcon()
    item.button?.imageScaling = .scaleProportionallyDown
    item.button?.toolTip = "Muse Switcher"
    let menu = NSMenu()
    let toggleItem = NSMenuItem(title: "显示 / 隐藏 Muse Switcher", action: #selector(toggleWindow), keyEquivalent: "")
    toggleItem.target = self
    menu.addItem(toggleItem)
    let updateItem = NSMenuItem(title: "检查更新…", action: #selector(handleMenuCheckUpdates), keyEquivalent: "")
    updateItem.target = self
    menu.addItem(updateItem)
    menu.addItem(.separator())
    let quitItem = NSMenuItem(title: "退出 Muse Switcher", action: #selector(quitApp), keyEquivalent: "q")
    quitItem.target = self
    menu.addItem(quitItem)
    item.menu = menu
    self.statusItem = item
  }

  private func setupNotifications() {
    guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else { return }
    let center = UNUserNotificationCenter.current()
    center.delegate = self
    center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
  }

  private func postDesktopNotification(title: String, body: String, accountId: String, force: Bool = false) {
    guard (force || store.settings.desktopNotifications),
          Bundle.main.bundleURL.pathExtension == "app",
          Bundle.main.bundleIdentifier != nil else { return }
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default
    content.userInfo = ["accountId": accountId]
    let req = UNNotificationRequest(identifier: "muse-\(accountId)-\(nowMs())", content: content, trigger: nil)
    UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .sound])
  }

  func defaultDownloadsDir() -> URL {
    FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
      ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
  }

  func validateDownloadDir(_ raw: String) throws -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "" }
    if trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) {
      throw NSError(domain: "MuseSwitcher", code: 400, userInfo: [NSLocalizedDescriptionKey: "下载目录路径包含非法控制字符"])
    }
    let expanded = (trimmed as NSString).expandingTildeInPath
    guard expanded.hasPrefix("/") else {
      throw NSError(domain: "MuseSwitcher", code: 400, userInfo: [NSLocalizedDescriptionKey: "下载目录必须是绝对路径（例如 /Users/name/Downloads）"])
    }
    let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: standardized, isDirectory: &isDir) {
      guard isDir.boolValue else {
        throw NSError(domain: "MuseSwitcher", code: 400, userInfo: [NSLocalizedDescriptionKey: "该路径是一个文件而非文件夹"])
      }
    } else {
      do {
        try FileManager.default.createDirectory(atPath: standardized, withIntermediateDirectories: true)
      } catch {
        throw NSError(domain: "MuseSwitcher", code: 400, userInfo: [NSLocalizedDescriptionKey: "无法创建或访问下载目录：\(error.localizedDescription)"])
      }
    }
    return standardized
  }

  func effectiveDownloadsDir() -> URL {
    let custom = store.settings.downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
    if !custom.isEmpty, let validated = try? validateDownloadDir(custom), !validated.isEmpty {
      return URL(fileURLWithPath: validated, isDirectory: true)
    }
    return defaultDownloadsDir()
  }

  func registerDownload(id: String, download: WKDownload, filename: String, path: String, totalBytes: Int64) {
    liveDownloads[id] = download
    let item = DownloadItemRecord(
      id: id,
      filename: filename,
      path: path,
      receivedBytes: max(0, download.progress.completedUnitCount),
      totalBytes: max(0, totalBytes),
      status: "downloading",
      error: nil,
      updatedAtMs: nowMs()
    )
    downloadItems.insert(item, at: 0)
    if downloadItems.count > 12 {
      downloadItems = Array(downloadItems.prefix(12))
    }
    startDownloadProgressTimerIfNeeded()
    emitSnapshot()
    // When sidebar is visible, the Telegram-style bottom-left pill cleanly shows live progress without
    // overlapping Muse's composer; when sidebar is collapsed, show the floating HUD indicator instead.
    if sidebarCollapsed {
      handleDownloadStarted(filename: filename)
    }
  }

  func completeDownload(id: String, url: URL) {
    liveDownloads.removeValue(forKey: id)
    if liveDownloads.isEmpty {
      downloadProgressTimer?.invalidate()
      downloadProgressTimer = nil
    }
    let finalSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    if let idx = downloadItems.firstIndex(where: { $0.id == id }) {
      let knownTotal = max(downloadItems[idx].totalBytes, finalSize)
      downloadItems[idx].receivedBytes = knownTotal > 0 ? knownTotal : downloadItems[idx].receivedBytes
      downloadItems[idx].totalBytes = knownTotal
      downloadItems[idx].status = "done"
      downloadItems[idx].error = nil
      downloadItems[idx].updatedAtMs = nowMs()
    }
    emitSnapshot()
    handleDownloadSaved(url: url)
  }

  func failDownload(id: String, message: String) {
    liveDownloads.removeValue(forKey: id)
    if liveDownloads.isEmpty {
      downloadProgressTimer?.invalidate()
      downloadProgressTimer = nil
    }
    if let idx = downloadItems.firstIndex(where: { $0.id == id }) {
      if downloadItems[idx].status != "canceled" {
        downloadItems[idx].status = "error"
        downloadItems[idx].error = message
        downloadItems[idx].updatedAtMs = nowMs()
      }
    }
    emitSnapshot()
    handleDownloadFailed(message: message)
  }

  private func startDownloadProgressTimerIfNeeded() {
    guard downloadProgressTimer == nil, !liveDownloads.isEmpty else { return }
    downloadProgressTimer = Timer.scheduledTimer(withTimeInterval: 0.16, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self else { return }
        if self.liveDownloads.isEmpty {
          self.downloadProgressTimer?.invalidate()
          self.downloadProgressTimer = nil
          return
        }
        var changed = false
        for (id, dl) in self.liveDownloads {
          guard let idx = self.downloadItems.firstIndex(where: { $0.id == id }) else { continue }
          var rec = max(0, dl.progress.completedUnitCount)
          let tot = max(self.downloadItems[idx].totalBytes, max(0, dl.progress.totalUnitCount))
          if rec == 0, let attrs = try? FileManager.default.attributesOfItem(atPath: self.downloadItems[idx].path),
             let sz = (attrs[.size] as? NSNumber)?.int64Value, sz > 0 {
            rec = sz
          }
          if tot > 0 && rec > tot { rec = tot }
          if self.downloadItems[idx].receivedBytes != rec || self.downloadItems[idx].totalBytes != tot {
            self.downloadItems[idx].receivedBytes = rec
            self.downloadItems[idx].totalBytes = tot
            self.downloadItems[idx].updatedAtMs = nowMs()
            changed = true
          }
        }
        if changed {
          self.emitSnapshot()
        }
      }
    }
  }

  func handleDownloadStarted(filename: String) {
    guard let containerView else { return }
    hudToast.show(
      kind: .downloading,
      title: "正在下载文件…",
      subtitle: filename,
      revealURL: nil,
      autoDismissSeconds: nil,
      in: containerView
    )
  }

  func handleDownloadSaved(url: URL) {
    let name = url.lastPathComponent
    if let containerView {
      hudToast.show(
        kind: .saved,
        title: "已保存至「下载」文件夹",
        subtitle: name,
        revealURL: url,
        autoDismissSeconds: 6.5,
        in: containerView
      )
    }
    guard Bundle.main.bundleURL.pathExtension == "app",
          Bundle.main.bundleIdentifier != nil else { return }
    let content = UNMutableNotificationContent()
    content.title = "文件已保存"
    content.body = "已保存至「下载」：\(name)（点击在访达中显示）"
    content.sound = .default
    content.userInfo = ["revealFile": url.path]
    let req = UNNotificationRequest(identifier: "muse-dl-\(nowMs())", content: content, trigger: nil)
    UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
  }

  func handleDownloadFailed(message: String) {
    if let containerView {
      hudToast.show(
        kind: .error,
        title: "文件保存失败",
        subtitle: message,
        revealURL: nil,
        autoDismissSeconds: 6.0,
        in: containerView
      )
    }
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let userInfo = response.notification.request.content.userInfo
    let revealPath = userInfo["revealFile"] as? String
    let accId = userInfo["accountId"] as? String
    Task { @MainActor [weak self] in
      if let revealPath, FileManager.default.fileExists(atPath: revealPath) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: revealPath)])
        return
      }
      guard let self else { return }
      NSApp.activate(ignoringOtherApps: true)
      self.window?.makeKeyAndOrderFront(nil)
      if let accId, self.store.accounts.contains(where: { $0.id == accId }) {
        _ = try? await self.selectAccount(accId)
      }
    }
    completionHandler()
  }

  @objc private func toggleWindow() {
    if window.isVisible && window.isKeyWindow {
      window.orderOut(nil)
    } else {
      NSApp.activate(ignoringOtherApps: true)
      window.makeKeyAndOrderFront(nil)
    }
  }

  private func setupMainWindow() {
    let rect = NSRect(x: 0, y: 0, width: 1360, height: 880)
    window = (POC_GROUP_WEBVIEW_ENABLED ? PocMainWindow(
      contentRect: rect,
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    ) : NSWindow(
      contentRect: rect,
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    ))
    if let pocWindow = window as? PocMainWindow {
      pocWindow.isGroupView = { [weak self] responder in
        guard let self, let view = responder as? NSView else { return false }
        return self.groupPool.values.contains { entry in
          view === entry.webView || view.isDescendant(of: entry.webView)
        }
      }
    }
    window.title = "Muse Switcher"
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.minSize = NSSize(width: 980, height: 640)
    if !window.setFrameUsingName("MuseSwitcherMainWindow") {
      window.center()
    }
    window.setFrameAutosaveName("MuseSwitcherMainWindow")
    window.delegate = self

    let initialContentRect = NSRect(
      origin: .zero,
      size: window.contentRect(forFrameRect: window.frame).size
    )
    containerView = NSView(frame: initialContentRect)
    containerView.wantsLayer = true
    containerView.autoresizingMask = [.width, .height]
    window.contentView = containerView

    let cfg = WKWebViewConfiguration()
    let ucc = WKUserContentController()
    ucc.addScriptMessageHandler(self, contentWorld: .page, name: "museBridge")
    cfg.userContentController = ucc
    cfg.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")

    uiWebView = ShellWebView(frame: containerView.bounds, configuration: cfg)
    uiWebView.autoresizingMask = [.width, .height]
    uiWebView.navigationDelegate = self
    uiWebView.uiDelegate = self
    containerView.addSubview(uiWebView)

    if let uiDir = Bundle.main.resourceURL?.appendingPathComponent("ui", isDirectory: true) {
      let indexUrl = uiDir.appendingPathComponent("index.html")
      uiWebView.loadFileURL(indexUrl, allowingReadAccessTo: uiDir)
    }

    window.makeKeyAndOrderFront(nil)
    positionTrafficLights()
    NSApp.activate(ignoringOtherApps: true)

    mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
      if event.window == self?.window {
        self?.lastWindowMouseDown = event
      }
      return event
    }
  }

  private func currentStageFrame() -> NSRect {
    guard let bounds = containerView?.bounds else {
      return NSRect(x: SIDEBAR_WIDTH, y: 0, width: 1000, height: 760)
    }
    let leftW: CGFloat = (sidebarCollapsed || miniMode) ? 0 : SIDEBAR_WIDTH
    let topInset: CGFloat = miniMode ? TOP_BAR_HEIGHT : (TOP_BAR_HEIGHT + ACCOUNT_SUBBAR_HEIGHT)
    let w = max(200, bounds.width - leftW)
    let h = max(200, bounds.height - topInset)
    // AppKit origin is bottom-left: y = 0, height = bounds.height - topInset
    return NSRect(x: leftW, y: 0, width: w, height: h)
  }

  func setBackgroundSuspended(_ entry: WarmMuseView, _ suspended: Bool) {
    if !suspended {
      entry.suspendTask?.cancel()
      entry.suspendTask = nil
    }
    guard entry.bgSuspended != suspended else { return }
    entry.bgSuspended = suspended
    let js = "window.__museSetBgSuspended && window.__museSetBgSuspended(\(suspended ? "true" : "false"));"
    entry.webView.evaluateJavaScript(js, completionHandler: nil)
  }

  func evictBrokenWarmView(_ accountId: String, view: WarmMuseView) {
    guard warmPool[accountId] === view else { return }
    removeWarmEntry(accountId)
    emitSnapshot()
  }

  func scheduleBackgroundHibernate(for entry: WarmMuseView, delaySeconds: Double) {
    entry.suspendTask?.cancel()
    entry.suspendTask = nil
    guard store.settings.pauseBackgroundConnections else {
      setBackgroundSuspended(entry, false)
      return
    }
    let accId = entry.accountId
    let delayNs = UInt64(max(0.2, delaySeconds) * 1_000_000_000)
    entry.suspendTask = Task { @MainActor [weak self, weak entry] in
      try? await Task.sleep(nanoseconds: delayNs)
      guard let self, let entry, !Task.isCancelled, !self.isQuitting else { return }
      entry.suspendTask = nil
      guard self.store.settings.pauseBackgroundConnections,
            self.warmPool[accId] === entry,
            !entry.isForeground,
            (POC_GROUP_WEBVIEW_ENABLED || !self.busyMembers.contains("muse:\(accId)")),
            (self.relayActiveUntilMs[accId] ?? 0) <= nowMs(),
            !self.syncingAccountIds.contains(accId),
            self.accountBotStates[accId] != "working" else { return }
      self.setBackgroundSuspended(entry, true)
    }
  }

  /// Only reloads if a foreground view is genuinely stuck on about:blank or empty after settling (never interrupts active hydration).
  private func verifyForegroundHealth(_ accountId: String, entry: WarmMuseView) {
    Task { @MainActor [weak self, weak entry] in
      try? await Task.sleep(nanoseconds: 4_500_000_000)
      guard let self, let entry, !self.isQuitting,
            self.warmPool[accountId] === entry,
            entry.isForeground,
            !entry.webView.isLoading else { return }
      let urlStr = entry.webView.url?.absoluteString ?? ""
      if urlStr.isEmpty || urlStr == "about:blank" {
        entry.ready = false
        entry.hasPaintedOnce = false
        entry.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
        return
      }
      let len = (try? await entry.webView.evaluateJavaScript("(document.body && document.body.innerText || '').trim().length")) as? Int ?? -1
      if len == 0 {
        entry.ready = false
        entry.hasPaintedOnce = false
        entry.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
      }
    }
  }

  private var isSplitActive: Bool {
    guard !miniMode,
          let secId = splitSecondaryAccountId,
          secId != activeAccountId,
          store.accounts.contains(where: { $0.id == secId }) else {
      return false
    }
    return true
  }

  func layoutWebViews() {
    guard containerView != nil, uiWebView != nil else { return }
    let showStage = activeSection == "accounts" && !modalOpen && activeAccountId != nil
    let baseFrame = currentStageFrame()
    let splitActive = showStage && isSplitActive

    let leftFrame: NSRect
    let rightFrame: NSRect
    if splitActive {
      let paneH = max(160, baseFrame.height - SPLIT_HEADER_HEIGHT)
      let usableW = max(240, baseFrame.width - SPLIT_DIVIDER_WIDTH)
      let leftW = round(usableW * splitRatio)
      let rightW = max(120, usableW - leftW)
      leftFrame = NSRect(x: baseFrame.minX, y: 0, width: leftW, height: paneH)
      rightFrame = NSRect(x: baseFrame.minX + leftW + SPLIT_DIVIDER_WIDTH, y: 0, width: rightW, height: paneH)
    } else {
      leftFrame = baseFrame
      rightFrame = baseFrame
    }

    for (accId, entry) in warmPool {
      let isPrimary = showStage && accId == activeAccountId
      let isSecondary = splitActive && accId == splitSecondaryAccountId
      let shouldShow = isPrimary || isSecondary
      let targetFrame = isSecondary ? rightFrame : leftFrame
      if (shouldShow || !entry.hasPaintedOnce) && entry.webView.frame != targetFrame {
        entry.webView.frame = targetFrame
      }
      let becameForeground = shouldShow && !entry.isForeground
      if shouldShow {
        if entry.webView.isHidden {
          entry.webView.isHidden = false
        }
        if entry.webView.superview == nil || !entry.isForeground {
          containerView.addSubview(entry.webView, positioned: .above, relativeTo: uiWebView)
        }
        entry.isForeground = true
        setBackgroundSuspended(entry, false)
        if becameForeground {
          entry.webView.needsLayout = true
          entry.webView.needsDisplay = true
          if entry.ready {
            entry.webView.evaluateJavaScript(MuseScripts.foregroundResumeReflowJs, completionHandler: nil)
          }
          verifyForegroundHealth(accId, entry: entry)
        }
      } else {
        if entry.webView.superview == nil || entry.isForeground {
          containerView.addSubview(entry.webView, positioned: .below, relativeTo: uiWebView)
        }
        entry.isForeground = false
        // PoC: group work runs in the dedicated view, so it must not keep
        // the (possibly hibernated) main view awake; per-view keepalive.
        let isGroupWorking = !POC_GROUP_WEBVIEW_ENABLED && busyMembers.contains("muse:\(accId)")
        let isRelayActive = (relayActiveUntilMs[accId] ?? 0) > nowMs()
        // Keep isHidden = false ONLY during initial off-screen paint OR while actively executing a group-chat/relay turn
        // behind uiWebView (so macOS WebKit does not throttle JS timers / React DOM / getBoundingClientRect()!).
        // Once idle & painted, hide it to drop background GPU/CPU usage to ~0% (instant reveal on switch!).
        let shouldHide = entry.hasPaintedOnce && !isGroupWorking && !isRelayActive
        if entry.webView.isHidden != shouldHide {
          entry.webView.isHidden = shouldHide
        }
        if isGroupWorking || isRelayActive {
          setBackgroundSuspended(entry, false)
        } else if entry.ready && !entry.bgSuspended && entry.suspendTask == nil && store.settings.pauseBackgroundConnections {
          scheduleBackgroundHibernate(for: entry, delaySeconds: 2.0)
        }
      }
    }
    // PoC: dedicated group views stay mounted behind uiWebView at stage size
    // and unhidden so WebKit does not throttle their JS polling. They never
    // become foreground and do not participate in split-view layout.
    for (accId, entry) in groupPool {
      if busyMembers.contains("muse:\(accId)") {
        setBackgroundSuspended(entry, false)
      }
      if entry.webView.frame != baseFrame {
        entry.webView.frame = baseFrame
      }
      if entry.webView.superview == nil {
        containerView.addSubview(entry.webView, positioned: .below, relativeTo: uiWebView)
      }
      entry.isForeground = false
      if entry.webView.isHidden {
        entry.webView.isHidden = false
      }
    }
    hudToast.reposition(in: containerView)
  }

  // MARK: - Snapshot & Push to UI

  func makeSnapshot() -> ManagerSnapshot {
    let errs = accountErrors.map { AccountPageError(accountId: $0.key, message: $0.value) }
    let allBotAccIds = Set(accountBotStates.keys).union(accountAutoApproveCounts.keys)
    let botStates = allBotAccIds.map { id in
      AccountBotState(accountId: id, status: accountBotStates[id] ?? "idle", autoApproveCount: accountAutoApproveCounts[id])
    }
    let adapters = mergeSiteAdapters(store.siteAdapterOverrides)
    let ovJson: String
    if store.siteAdapterOverrides.isEmpty {
      ovJson = ""
    } else {
      let enc = JSONEncoder()
      enc.outputFormatting = [.prettyPrinted]
      ovJson = String(data: (try? enc.encode(store.siteAdapterOverrides)) ?? Data(), encoding: .utf8) ?? ""
    }
    let ver = currentAppVersion()
    return ManagerSnapshot(
      platform: "darwin",
      appVersion: ver,
      activeSection: activeSection,
      accounts: store.accounts,
      activeAccountId: activeAccountId,
      warmAccountIds: warmPool.filter { $0.value.ready || $0.key == activeAccountId }.map(\.key),
      accountErrors: errs,
      accountBotStates: botStates,
      syncingAccountIds: Array(syncingAccountIds),
      groupChats: store.groupChats,
      activeGroupId: activeGroupId,
      externalAgents: store.externalAgents,
      museCodeProviders: store.museCodeProviders,
      museCodeStatus: MuseCodeManager.readStatus(
        providers: store.museCodeProviders,
        savedActiveId: store.activeMuseCodeProviderId,
        proxyStatus: museCodeProxy.status()
      ),
      usageLedger: usageTracker.snapshot(),
      skills: store.skills,
      plugins: store.plugins,
      quickPrompts: store.quickPrompts,
      siteAdapters: SiteAdaptersSnapshot(adapters: adapters, hasOverrides: !store.siteAdapterOverrides.isEmpty, overrideJson: ovJson),
      settings: store.settings,
      globalShortcutActive: true,
      globalShortcutError: nil,
      notice: notice,
      userDataDir: userDataDir.path,
      skillsDir: skillsDir.path,
      updateState: updateState,
      downloads: downloadItems,
      relayState: relayState,
      relayVaultStatus: relayVaultStatus
    )
  }

  @discardableResult
  func persistAndEmit() -> ManagerSnapshot {
    let snapshot = pendingTurnLedger.snapshot()
    if persistThreadLedger(snapshot) {
      pendingTurnLedger.noteSnapshotPersisted()
    }
    let snap = makeSnapshot()
    emitSnapshot(snap)
    return snap
  }

  private func persistThreadLedger(_ snapshot: GroupThreadLedgerSnapshot) -> Bool {
    if let overridePersist = persistThreadLedgerOverrideForTesting {
      let previous = store.groupThreadLedger
      store.groupThreadLedger = snapshot
      if overridePersist(snapshot) && StorePersistence.saveAtomic(store, to: storeUrl) {
        return true
      }
      store.groupThreadLedger = previous
      return false
    }
    let previous = store.groupThreadLedger
    store.groupThreadLedger = snapshot
    if StorePersistence.saveAtomic(store, to: storeUrl) {
      return true
    }
    store.groupThreadLedger = previous
    return false
  }

  private func knownMainChatThreadIds(for accountId: String) -> Set<String> {
    var ids = observedMainChatThreadIds[accountId] ?? []
    if let urlStr = warmPool[accountId]?.webView.url?.absoluteString,
       let tid = GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: urlStr) {
      ids.insert(tid)
      observedMainChatThreadIds[accountId] = ids
    }
    return ids
  }

  func emitSnapshot(_ snap: ManagerSnapshot? = nil) {
    let s = snap ?? makeSnapshot()
    guard let data = try? JSONEncoder().encode(s),
          let json = String(data: data, encoding: .utf8) else { return }
    let js = "window.__museOnSnapshot && window.__museOnSnapshot(\(json));"
    uiWebView?.evaluateJavaScript(js, completionHandler: nil)
  }

  // MARK: - WKWebView Isolation & Probing

  private func effectiveSameProxyWarmLimit() -> Int {
    if store.settings.isolateSameProxyKeepAlive { return 1 }
    return max(1, min(MAX_WARM_VIEWS, store.settings.sameProxyWarmLimit))
  }

  private func normalizedProxyKey(for account: MuseAccountRecord) -> String {
    (account.proxyUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  private func normalizedProxyKey(forAccountId accountId: String) -> String {
    guard let acc = store.accounts.first(where: { $0.id == accountId }) else { return "" }
    return normalizedProxyKey(for: acc)
  }

  private func removeWarmEntry(_ accountId: String) {
    if let entry = warmPool.removeValue(forKey: accountId) {
      if let urlStr = entry.webView.url?.absoluteString,
         let tid = GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: urlStr) {
        observedMainChatThreadIds[accountId, default: []].insert(tid)
      }
      entry.sessionObserver?.detach()
      entry.suspendTask?.cancel()
      entry.suspendTask = nil
      entry.webView.stopLoading()
      entry.webView.removeFromSuperview()
      if POC_GROUP_WEBVIEW_ENABLED, !isQuitting,
         groupSessions[accountId]?.awaitingRecovery == true,
         groupSessions[accountId]?.pendingLoginVerification == true {
        enqueueColdRecovery(accountId: accountId, generation: generation(accountId))
      }
    }
  }

  // MARK: - PoC dedicated group-chat WebView pool (friendfish/muse-switcher#1)

  /// The view group-chat operations may touch for an account. With the PoC
  /// flag on this is ONLY the dedicated group view (nil when absent — callers
  /// must not fall back to the main chat); with it off, the main warm view.
  private func groupTurnView(forAccountId accountId: String) -> WarmMuseView? {
    POC_GROUP_WEBVIEW_ENABLED ? groupPool[accountId] : warmPool[accountId]
  }

  private func generation(_ accountId: String) -> Int {
    groupSessions[accountId]?.generation ?? 0
  }

  private func currentObserver(_ id: String, for view: WKWebView) -> GroupSessionObserver? {
    if let warm = warmPool[id], warm.webView === view { return warm.sessionObserver }
    if let group = groupPool[id], group.webView === view { return group.sessionObserver }
    if warmPool[id] == nil, let cold = coldObservers[id], cold.view === view { return cold }
    return nil
  }

  /// Only main warm views or cold account probes (never dedicated group views)
  /// may verify and clear an account's awaiting-recovery gate.
  private func recoveryObserver(_ id: String, for view: WKWebView) -> (observer: GroupSessionObserver, customWebView: WKWebView?)? {
    if let warm = warmPool[id], warm.webView === view, let observer = warm.sessionObserver {
      return (observer, nil)
    }
    if warmPool[id] == nil, let cold = coldObservers[id], cold.view === view {
      return (cold, view)
    }
    return nil
  }

  private func sessionSource(_ id: String, for view: WKWebView) -> GroupSession.Source? {
    guard let observer = currentObserver(id, for: view) else { return nil }
    return (groupSessions[id] ?? GroupSession()).source(view: view, document: observer.document)
  }

  func sessionExpired(_ id: String, from observer: GroupSessionObserver) {
    guard POC_GROUP_WEBVIEW_ENABLED, let view = observer.view,
          currentObserver(id, for: view) === observer else { return }
    invalidateAccountSession(id, change: .expiry)
  }

  @discardableResult
  private func checkForRecoveryOutcome(_ id: String, view: WKWebView) async -> GroupSessionObserver.VerificationOutcome {
    guard let target = recoveryObserver(id, for: view),
          let started = sessionSource(id, for: view) else { return .skipped }
    let outcome = await target.observer.verifyRecoveryOutcome()
    guard outcome == .verified else { return outcome }
    let current = recoveryObserver(id, for: view) != nil ? sessionSource(id, for: view) : nil
    guard let idx = store.accounts.firstIndex(where: { $0.id == id }),
          groupSessions[id]?.recover(started: started, current: current, verified: true) == true else {
      return .failed
    }
    discardColdRecovery(accountId: id, throughGeneration: started.generation)
    target.observer.renewBinding()
    store.accounts[idx].authState = "authenticated"
    persistAndEmit()
    // Read current UI errors and account details only from the new binding.
    await probeAccountView(id, forceQuota: target.customWebView != nil, customWebView: target.customWebView)
    return .verified
  }

  private func checkForRecovery(_ id: String, view: WKWebView) async {
    _ = await checkForRecoveryOutcome(id, view: view)
  }

  private func removeGroupEntry(_ accountId: String, through: Int? = nil) {
    groupPoolIdleTasks.removeValue(forKey: accountId)?.cancel()
    pendingTurnLedger.noteViewNavigation(accountId: accountId)
    if let entry = groupPool.removeValue(forKey: accountId) {
      // Revoke pending delayed submits in the page before unmounting: a
      // retained view reference must not let an old job click after removal.
      let gen = through ?? generation(accountId)
      entry.webView.evaluateJavaScript(
        "window.__museInvalidatedThroughGen = Math.max(window.__museInvalidatedThroughGen || 0, \(gen)); if (window.__museCancelGroupJobs) window.__museCancelGroupJobs();",
        completionHandler: nil
      )
      entry.sessionObserver?.detach()
      entry.webView.configuration.userContentController.removeScriptMessageHandler(forName: "museGroupEvidence")
      entry.suspendTask?.cancel()
      entry.suspendTask = nil
      entry.webView.stopLoading()
      entry.webView.removeFromSuperview()
    }
  }

  fileprivate func handleGroupEvidenceBridgeMessage(accountId: String, message: WKScriptMessage) {
    guard POC_GROUP_WEBVIEW_ENABLED,
          let entry = groupPool[accountId],
          message.webView === entry.webView,
          message.frameInfo.isMainFrame,
          groupSessions[accountId]?.awaitingRecovery != true,
          let observer = entry.sessionObserver,
          !observer.sawExpiry else {
      return
    }
    let origin = message.frameInfo.securityOrigin
    let originHost = origin.host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
    guard origin.protocol.lowercased() == "https",
          originHost == "muse.ai" || originHost.hasSuffix(".muse.ai"),
          let body = message.body as? [String: Any],
          let verifiedSource = sessionSource(accountId, for: entry.webView) else {
      return
    }
    _ = liveSiteEvidenceBook.ingestPageMessage(
      body,
      accountId: accountId,
      currentGeneration: generation(accountId),
      verifiedSource: verifiedSource,
      expectedDocumentBinding: observer.document.uuidString
    )
  }

  /// Invalidates the account's current session generation and drops its
  /// dedicated group view. In-flight turns captured the old generation, so
  /// their cancellation check trips before any further send/write/bind/stop.
  private func invalidateAccountSession(_ accountId: String, change: GroupSession.Change = .configuration) {
    let previous = generation(accountId)
    guard groupSessions[accountId, default: GroupSession()].revoke(POC_GROUP_WEBVIEW_ENABLED ? change : .configuration) else {
      if POC_GROUP_WEBVIEW_ENABLED && change == .expiry {
        discardColdRecovery(accountId: accountId, throughGeneration: previous)
      }
      return
    }
    removeGroupEntry(accountId, through: previous)
    if let cold = coldObservers.removeValue(forKey: accountId) { cold.detach() }
    discardColdRecovery(accountId: accountId, throughGeneration: previous)
    pendingTurnLedger.revokeRuntimeExecution(forAccount: accountId)
    // Old in-flight messages must not stay "sending": a later skip/reroute
    // on them must not stop a new task on the same account/group. PoC only:
    // flag off keeps baseline behavior (turn continues in the main view).
    guard POC_GROUP_WEBVIEW_ENABLED else { return }
    warmPool[accountId]?.sessionObserver?.renewBinding()
    var marked = false
    if change != .configuration {
      typedEmailHints.removeValue(forKey: accountId)
      metaEmailProbedAtMs.removeValue(forKey: accountId)
    }
    if change == .expiry {
      discardColdRecovery(accountId: accountId, throughGeneration: generation(accountId))
      if let idx = store.accounts.firstIndex(where: { $0.id == accountId }) {
        store.accounts[idx].authState = "logged_out"
        store.accounts[idx].quotaText = nil
        store.accounts[idx].quotaPercent = nil
        store.accounts[idx].quotaDetail = nil
        store.accounts[idx].cookieExpiresAtMs = nil
        store.accounts[idx].cookieSessionOnly = false
        marked = true
      }
    }
    let retired = GroupSession.retireTurns(for: accountId, in: &store.groupChats, generations: &messageTurnGen)
    for id in retired { activeGroupJobByMsg.removeValue(forKey: id) }
    if marked || !retired.isEmpty { persistAndEmit() }
  }

  /// Builds a targeted stop script for one message's job under PoC, or nil
  /// when the job cannot be identified (old/stale message). Experimental remote
  /// actions are opt-in per call (default `.none` revokes pending submits only).
  private func targetedGroupStopJs(
    groupId: String,
    messageId: String,
    accountId: String,
    entry: WarmMuseView,
    experimentalAction: GroupSession.StopMode = .none
  ) -> String? {
    let host = entry.webView.url?.host ?? "muse.ai"
    let adapter = resolveAdapterForHost(store.siteAdapterOverrides, host: host)
    if !POC_GROUP_WEBVIEW_ENABLED {
      return MuseScripts.buildStopGroupWebViewJs(adapter: adapter)
    }
    guard let info = activeGroupJobByMsg[messageId], info.accountId == accountId,
          info.groupId == groupId,
          info.topicEpoch == pendingTurnLedger.topicEpoch(forGroup: groupId),
          info.sessionGen == generation(accountId), groupPool[accountId] === entry,
          info.msgGen == (messageTurnGen[messageId] ?? 0),
          let g = store.groupChats.first(where: { $0.id == groupId }),
          let m = g.messages.first(where: { $0.id == messageId }),
          m.status == "queued" || m.status == "sending" || m.status == "streaming" else {
      return nil
    }
    let curSrc = sessionSource(accountId, for: entry.webView)
    let formalTid = GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: info.expectedPath) ?? ""
    let stopSlot = GroupSession.PendingTurnLedger.SlotKey(
      accountId: accountId,
      groupId: info.groupId,
      topicEpoch: info.topicEpoch
    )
    let stopOp = GroupSession.SubmitOperationKey(
      accountId: accountId,
      groupId: info.groupId,
      topicEpoch: info.topicEpoch,
      sessionGen: info.sessionGen,
      jobId: info.jobId,
      attemptSeq: info.attemptSeq
    )
    let currentAccGen = generation(accountId)
    let stopAuth: GroupSession.TargetedStopAuthorization
    let allowedAction: GroupSession.StopMode
    if experimentalAction != .none {
      let canExecute = m.status != "queued" &&
        info.lastFrameLedgerConfirmed &&
        !formalTid.isEmpty &&
        pendingTurnLedger.canExecuteTargetedStop(
          slot: stopSlot,
          formalThreadId: formalTid,
          operation: stopOp,
          currentSource: curSrc,
          currentAccountGen: currentAccGen,
          evidenceProvider: siteEvidenceProvider
        )
      let consumedSnapshot: GroupSession.TargetedStopSnapshot?
      if canExecute {
        consumedSnapshot = pendingTurnLedger.consumeTargetedStopRequest(
          slot: stopSlot,
          formalThreadId: formalTid,
          operation: stopOp,
          currentSource: curSrc,
          currentAccountGen: currentAccGen,
          evidenceProvider: siteEvidenceProvider
        )
      } else {
        pendingTurnLedger.invalidateTargetedStopRequest(forOperation: stopOp, permanent: true)
        consumedSnapshot = nil
      }
      stopAuth = GroupSession.TargetedStopAuthorization(
        authorized: consumedSnapshot != nil,
        snapshot: consumedSnapshot
      )
      allowedAction = experimentalAction
    } else {
      pendingTurnLedger.invalidateTargetedStopRequest(forOperation: stopOp, permanent: true)
      stopAuth = GroupSession.TargetedStopAuthorization(authorized: false, snapshot: nil)
      allowedAction = .none
    }
    return MuseScripts.buildStopGroupWebViewJs(
      adapter: adapter, cancelPendingGroupJobs: true,
      cancelJobIds: [info.jobId], expectedPath: info.expectedPath, sessionGen: info.sessionGen,
      clickStopButton: false, experimentalAction: allowedAction.rawValue,
      stopAuthorization: stopAuth
    )
  }

  func evictBrokenGroupView(_ accountId: String, view: WarmMuseView) {
    guard groupPool[accountId] === view else { return }
    removeGroupEntry(accountId)
    emitSnapshot()
  }

  /// Creates (or reuses) the dedicated group view for an account. Shares the
  /// account's data store and proxy via the normal WarmMuseView construction,
  /// so login state is shared with the main view; deliberately does not call
  /// releaseSameProxyPeers / ensureAccountView and is not warm-pool counted.
  private func ensureGroupView(_ accountId: String) throws -> WarmMuseView {
    guard let acc = store.accounts.first(where: { $0.id == accountId }) else { throw AppError("账号不存在") }
    guard groupSessions[accountId]?.awaitingRecovery != true, acc.authState != "logged_out" else {
      throw AppError("账号会话尚未恢复，请先在主视图确认登录")
    }
    groupPoolIdleTasks.removeValue(forKey: accountId)?.cancel()
    if let existing = groupPool[accountId] {
      existing.lastUsedMs = nowMs()
      return existing
    }
    if let factory = makeOfflineGroupViewForTesting {
      let entry = factory(accountId, acc)
      groupPool[accountId] = entry
      return entry
    }
    let entry = WarmMuseView(accountId: accountId, account: acc, frame: currentStageFrame(), controller: self, role: .group)
    groupPool[accountId] = entry
    entry.webView.isHidden = false
    entry.isForeground = false
    containerView.addSubview(entry.webView, positioned: .below, relativeTo: uiWebView)
    entry.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
    layoutWebViews()
    return entry
  }

  /// Releases the dedicated group view after 60s idle. The delay covers the
  /// post-turn attachment-capture window; a new turn reuses the view and
  /// cancels the timer in ensureGroupView.
  private func scheduleGroupViewIdleRelease(accountId: String) {
    groupPoolIdleTasks.removeValue(forKey: accountId)?.cancel()
    groupPoolIdleTasks[accountId] = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 60_000_000_000)
      guard let self, !Task.isCancelled, !self.isQuitting else { return }
      self.groupPoolIdleTasks.removeValue(forKey: accountId)
      guard self.groupPool[accountId] != nil else { return }
      if self.busyMembers.contains("muse:\(accountId)") || self.activeMemberTurns.contains("muse:\(accountId)") {
        // Still busy past the idle window: re-arm instead of dropping the
        // timer, or the view would leak in the pool after release.
        self.scheduleGroupViewIdleRelease(accountId: accountId)
        return
      }
      self.removeGroupEntry(accountId)
    }
  }

  /// Enforces the per-proxy-group warm cap using LRU eviction (always keeping target, active account, and busy group members).
  private func releaseSameProxyPeers(for target: MuseAccountRecord, reservingNewSlot: Bool = false) {
    let limit = effectiveSameProxyWarmLimit()
    let tp = normalizedProxyKey(for: target)
    let targetPresent = warmPool[target.id] != nil
    let extraSlot = (reservingNewSlot && !targetPresent) ? 1 : 0

    while true {
      let groupIds = warmPool.keys.filter { normalizedProxyKey(forAccountId: $0) == tp }
      if groupIds.count + extraSlot <= limit { break }
      let evictable = groupIds
        .filter { $0 != target.id && $0 != activeAccountId && !busyMembers.contains("muse:\($0)") }
        .compactMap { warmPool[$0] }
        .min(by: { $0.lastUsedMs < $1.lastUsedMs })
      guard let victim = evictable else { break }
      removeWarmEntry(victim.accountId)
    }
  }

  func ensureAccountView(
    _ accountId: String,
    foreground: Bool,
    initialCookies: [CookieSpec]? = nil,
    clearBeforeImport: Bool = false
  ) async throws -> WarmMuseView {
    ensureAccountViewCallCountForTesting += 1
    guard let acc = store.accounts.first(where: { $0.id == accountId }) else { throw AppError("账号不存在") }
    if let existing = warmPool[accountId], initialCookies == nil {
      existing.lastUsedMs = nowMs()
      if foreground { releaseSameProxyPeers(for: acc, reservingNewSlot: false) }
      return existing
    }
    removeWarmEntry(accountId)
    releaseSameProxyPeers(for: acc, reservingNewSlot: true)
    if warmPool.count >= MAX_WARM_VIEWS {
      if let oldest = warmPool.values
        .filter({ $0.accountId != accountId && $0.accountId != activeAccountId && $0.accountId != splitSecondaryAccountId && !busyMembers.contains("muse:\($0.accountId)") })
        .min(by: { $0.lastUsedMs < $1.lastUsedMs }) {
        removeWarmEntry(oldest.accountId)
      }
    }
    let entry = WarmMuseView(accountId: accountId, account: acc, frame: currentStageFrame(), controller: self)
    coldObservers.removeValue(forKey: accountId)?.detach()
    discardColdRecovery(accountId: accountId)
    warmPool[accountId] = entry
    entry.webView.isHidden = false
    if foreground {
      entry.isForeground = true
      containerView.addSubview(entry.webView, positioned: .above, relativeTo: uiWebView)
    } else {
      entry.isForeground = false
      containerView.addSubview(entry.webView, positioned: .below, relativeTo: uiWebView)
    }

    if clearBeforeImport {
      await entry.dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }
    if let cookies = initialCookies, !cookies.isEmpty {
      for spec in cookies {
        if let hc = makeHTTPCookie(from: spec) {
          await entry.dataStore.httpCookieStore.setCookie(hc)
        }
      }
    }

    entry.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
    layoutWebViews()
    return entry
  }

  private func hasSameProxyWarmConflict(for account: MuseAccountRecord) -> Bool {
    let limit = effectiveSameProxyWarmLimit()
    let tp = normalizedProxyKey(for: account)
    var count = warmPool.keys.filter { $0 != account.id && normalizedProxyKey(forAccountId: $0) == tp }.count
    if let activeId = activeAccountId,
       activeId != account.id,
       warmPool[activeId] == nil,
       normalizedProxyKey(forAccountId: activeId) == tp {
      count += 1
    }
    return count >= limit
  }

  /// Gently prewarms authenticated cold accounts into `warmPool` only when background hibernation is disabled
  /// (when `pauseBackgroundConnections` is on, accounts load on-demand to keep RAM footprint low).
  private func prewarmEligibleColdAccounts() async {
    guard !prewarmInflight && !isQuitting else { return }
    guard !store.settings.pauseBackgroundConnections else { return }
    prewarmInflight = true
    defer { prewarmInflight = false }

    let candidates = store.accounts.filter { acc in
      acc.authState != "logged_out" && warmPool[acc.id] == nil
    }
    for acc in candidates {
      if isQuitting || warmPool.count >= MAX_WARM_VIEWS { break }
      if warmPool[acc.id] != nil { continue }
      if hasSameProxyWarmConflict(for: acc) { continue }
      _ = try? await ensureAccountView(acc.id, foreground: false)
      emitSnapshot()
      try? await Task.sleep(nanoseconds: 1_200_000_000)
    }
  }

  /// Evicts idle background WKWebViews to release OS WebContent RAM while keeping cookies/session persisted on disk.
  @discardableResult
  private func reclaimIdleBackgroundViews(forceAll: Bool = false) -> Int {
    if !forceAll && !store.settings.pauseBackgroundConnections { return 0 }
    let now = nowMs()
    let idleThresholdMs: Int64 = forceAll ? 0 : 4 * 60 * 1000
    var toEvict: [String] = []
    for (accId, entry) in warmPool {
      if accId == activeAccountId || accId == splitSecondaryAccountId { continue }
      if entry.isForeground { continue }
      if busyMembers.contains("muse:\(accId)") { continue }
      if (relayActiveUntilMs[accId] ?? 0) > now { continue }
      if syncingAccountIds.contains(accId) { continue }
      let bot = accountBotStates[accId] ?? "idle"
      if !forceAll && (bot == "working" || bot == "needs_auth") { continue }
      if forceAll || (now - entry.lastUsedMs >= idleThresholdMs) {
        toEvict.append(accId)
      }
    }
    for id in toEvict {
      removeWarmEntry(id)
    }
    if !toEvict.isEmpty {
      layoutWebViews()
      emitSnapshot()
    }
    return toEvict.count
  }

  func syncPluginsToView(_ entry: WarmMuseView) async {
    let autoPl = store.plugins.first(where: { $0.id == "builtin-auto-approve" })
    let autoEnabled = store.settings.autoApprove || (autoPl?.enabled ?? false)
    let preferSingleAllow = autoPl?.config["preferSingleAllow"]?.boolValue ?? true
    let allowAllPermissions = autoPl?.config["allowAllPermissions"]?.boolValue ?? false
    let cooldownMs = autoPl?.config["cooldownMs"]?.intValue ?? 4000
    let extraDanger = autoPl?.config["extraDangerKeywords"]?.stringValue ?? ""

    let slashPl = store.plugins.first(where: { $0.id == "builtin-quick-skill-palette" })
    let slashEnabled = slashPl?.enabled ?? true
    var slashItems: [PluginSlashCommand] = []
    if slashEnabled {
      for sk in store.skills where sk.enabled && sk.scope != "group_chat" {
        slashItems.append(PluginSlashCommand(command: sk.slug, title: sk.name, description: sk.description, template: sk.content))
      }
      for pl in store.plugins where pl.enabled {
        if let cmds = pl.slashCommands { slashItems.append(contentsOf: cmds) }
      }
    }

    let cssBlocks = store.plugins.filter { $0.enabled && !($0.customCss ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.compactMap(\.customCss).joined(separator: "\n")

    let js = """
    (() => {
      window.__museAutoApprove = \(autoEnabled ? "true" : "false");
      window.__museAutoApprovePreferAlways = \(preferSingleAllow ? "false" : "true");
      window.__museAutoApproveAllPermissions = \(allowAllPermissions ? "true" : "false");
      window.__museAutoApproveCooldownMs = \(cooldownMs);
      window.__museAutoApproveExtraDanger = \(MuseScripts.jsonString(extraDanger));
      window.__museSlashEnabled = \(slashEnabled ? "true" : "false");
      window.__museSlashItems = \(MuseScripts.jsonString(slashItems));
      let st = document.getElementById('__muse_plugin_css__');
      if (!st) { st = document.createElement('style'); st.id = '__muse_plugin_css__'; (document.head || document.documentElement).appendChild(st); }
      st.textContent = \(MuseScripts.jsonString(cssBlocks));
    })();
    """
    _ = try? await entry.webView.evaluateJavaScript(js)
  }

  func syncPluginsToAllViews() async {
    for entry in warmPool.values { await syncPluginsToView(entry) }
    // PoC: plugin toggles (e.g. auto-approve off) must reach already-loaded
    // dedicated group pages too, or they keep clicking with stale config.
    for entry in groupPool.values { await syncPluginsToView(entry) }
  }

  private func writeCookies(_ cookies: [CookieSpec], toAccountId accountId: String) async -> Int {
    let uuid = deterministicDataStoreUUID(for: accountId)
    let dataStore = warmPool[accountId]?.dataStore ?? WKWebsiteDataStore(forIdentifier: uuid)
    var count = 0
    for spec in cookies where isMuseAllowedCookieDomain(spec.domain) {
      if let hc = makeHTTPCookie(from: spec) {
        await dataStore.httpCookieStore.setCookie(hc)
        count += 1
      }
    }
    return count
  }

  private func readCookies(fromAccountId accountId: String) async -> [CookieSpec] {
    let uuid = deterministicDataStoreUUID(for: accountId)
    let dataStore = warmPool[accountId]?.dataStore ?? WKWebsiteDataStore(forIdentifier: uuid)
    let all = await dataStore.httpCookieStore.allCookies()
    return all.filter { isMuseAllowedCookieDomain($0.domain) }.map(cookieSpec(from:))
  }

  func isWarmViewCurrent(_ accountId: String, view: WarmMuseView) -> Bool {
    warmPool[accountId] === view
  }

  func isActiveAccount(_ accountId: String) -> Bool {
    activeAccountId == accountId
  }

  func accountMissingQuotaOrEmail(_ accountId: String) -> Bool {
    guard let acc = store.accounts.first(where: { $0.id == accountId }) else { return false }
    return acc.authState != "logged_out" && (acc.quotaDetail == nil || acc.email == nil || acc.avatarUrl == nil)
  }

  private func refreshAllCookieExpiries() async {
    var changed = false
    for accId in store.accounts.filter({ $0.authState != "logged_out" }).map(\.id) {
      let started = generation(accId)
      let cookies = await readCookies(fromAccountId: accId)
      guard generation(accId) == started, groupSessions[accId]?.awaitingRecovery != true,
            let idx = store.accounts.firstIndex(where: { $0.id == accId && $0.authState != "logged_out" }) else { continue }
      if store.accounts[idx].email == nil, let hint = extractEmailHintFromCookies(cookies) {
        store.accounts[idx].email = hint
        if store.accounts[idx].autoAlias || store.accounts[idx].alias.hasPrefix("待登录账号") || store.accounts[idx].alias.hasPrefix("Muse 账号") {
          store.accounts[idx].alias = hint
        }
        changed = true
      }
      let exp = summarizeCookieExpiry(cookies)
      let expChanged: Bool = {
        switch (store.accounts[idx].cookieExpiresAtMs, exp.expiresAtMs) {
        case (nil, nil): return false
        case let (a?, b?): return abs(a - b) >= 3_600_000
        default: return true
        }
      }()
      if expChanged || store.accounts[idx].cookieSessionOnly != exp.sessionOnly {
        store.accounts[idx].cookieExpiresAtMs = exp.expiresAtMs
        store.accounts[idx].cookieSessionOnly = exp.sessionOnly
        changed = true
      }
    }
    if changed { persistAndEmit() }
  }

  func probeAccountView(_ accountId: String, forceQuota: Bool, customWebView: WKWebView? = nil) async {
    guard let targetWv = customWebView ?? warmPool[accountId]?.webView,
          store.accounts.contains(where: { $0.id == accountId }) else { return }
    let probeGenAtStart = generation(accountId)
    let source = sessionSource(accountId, for: targetWv)
    func isCurrent() -> Bool {
      guard generation(accountId) == probeGenAtStart else { return false }
      if customWebView == nil {
        guard warmPool[accountId]?.webView === targetWv else { return false }
      } else if warmPool[accountId] != nil { return false }
      return !POC_GROUP_WEBVIEW_ENABLED || (source != nil && source == sessionSource(accountId, for: targetWv))
    }
    guard isCurrent() else { return }

    let warmEntryForWake = (customWebView == nil && forceQuota) ? warmPool[accountId] : nil
    if let warmEntryForWake, warmEntryForWake.bgSuspended {
      setBackgroundSuspended(warmEntryForWake, false)
    }
    defer {
      if let warmEntryForWake, !warmEntryForWake.isForeground, store.settings.pauseBackgroundConnections {
        scheduleBackgroundHibernate(for: warmEntryForWake, delaySeconds: 2.0)
      }
    }

    if groupSessions[accountId]?.awaitingRecovery == true {
      await checkForRecovery(accountId, view: targetWv)
      return
    }
    if forceQuota {
      let triggerJs = """
      (() => {
        try {
          if (typeof window.__museVerifySession === 'function') window.__museVerifySession(true);
          if (typeof window.__museRefreshIdentity === 'function') window.__museRefreshIdentity();
          if (typeof window.__museRefreshBackendQuota === 'function') window.__museRefreshBackendQuota(true);
        } catch (_) {}
      })();
      """
      _ = try? await targetWv.evaluateJavaScript(triggerJs)
      // Wait up to ~3.6s until backend quota settles (handles proxy latency cleanly)
      for _ in 0..<5 {
        try? await Task.sleep(nanoseconds: 720_000_000)
        guard isCurrent() else { return }
        let ready = (try? await targetWv.evaluateJavaScript("Boolean(window.__museQuotaDetail && !window.__museQuotaInflight)")) as? Bool ?? false
        if ready { break }
      }
    }

    guard isCurrent(), let raw = (try? await targetWv.evaluateJavaScript((POC_GROUP_WEBVIEW_ENABLED ? "window.__musePocGroupWebView = true; " : "") + MuseScripts.identityProbeJs)) as? String,
          let data = raw.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          isCurrent() else { return }
    if POC_GROUP_WEBVIEW_ENABLED, obj["loggedOut"] as? Bool == true,
       let url = targetWv.url, url.scheme == "https", GroupThreadHelper.isMuseHost(url.host ?? "") {
      invalidateAccountSession(accountId, change: .expiry)
      return
    }
    // Keep all account mutations together, after the last suspension point.
    let cookies = await readCookies(fromAccountId: accountId)
    guard isCurrent(), let idx = store.accounts.firstIndex(where: { $0.id == accountId }) else { return }

    var changed = false
    var transientChanged = false
    let pageErr = (obj["pageError"] as? String) ?? ""
    if !pageErr.isEmpty {
      if accountErrors[accountId] != pageErr { accountErrors[accountId] = pageErr; transientChanged = true }
    } else if accountErrors.removeValue(forKey: accountId) != nil {
      transientChanged = true
    }

    if let typed = obj["typed"] as? String, !typed.isEmpty {
      typedEmailHints[accountId] = typed
    }

    let nextBotStatus = (obj["botStatus"] as? String) ?? "idle"
    if updateBotStatus(accountId, nextStatus: nextBotStatus, allowNotify: customWebView == nil) {
      transientChanged = true
    }
    if let cnt = (obj["autoApproveCount"] as? NSNumber)?.intValue, cnt >= 0 {
      if accountAutoApproveCounts[accountId] != cnt {
        accountAutoApproveCounts[accountId] = cnt
        transientChanged = true
      }
    }

    if (obj["loggedOut"] as? Bool) == true {
      if store.accounts[idx].authState != "logged_out" {
        store.accounts[idx].authState = "logged_out"
        store.accounts[idx].quotaText = nil
        store.accounts[idx].quotaPercent = nil
        store.accounts[idx].quotaDetail = nil
        store.accounts[idx].cookieExpiresAtMs = nil
        store.accounts[idx].cookieSessionOnly = false
        changed = true
      }
    } else if (obj["auth"] as? Bool) == true {
      if store.accounts[idx].authState != "authenticated" {
        store.accounts[idx].authState = "authenticated"
        changed = true
      }
      if store.accounts[idx].alias.hasPrefix("待登录账号") {
        let fallback = store.accounts[idx].alias.replacingOccurrences(of: "待登录账号", with: "Muse 账号")
        store.accounts[idx].alias = store.accounts[idx].email ?? typedEmailHints[accountId] ?? store.accounts[idx].displayName ?? fallback
        store.accounts[idx].autoAlias = true
        changed = true
      }
    }

    let emailAuthoritative = (obj["emailAuthoritative"] as? Bool) == true
    let typedEmail = ((obj["auth"] as? Bool) == true) ? typedEmailHints[accountId] : nil
    let detectedEmail = (obj["email"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? typedEmail
    let isAuthoritative = emailAuthoritative || (typedEmail != nil && detectedEmail == typedEmail)
    if let email = detectedEmail {
      // Never let a non-authoritative scrape from muse.ai overwrite an already-known account email!
      // Only fill when email is missing, OR when the source is truly authoritative (Meta Accounts Center / login form)
      // and the user has not manually locked a custom email in account settings.
      let canUpdate = (store.accounts[idx].email == nil) || (isAuthoritative && !store.accounts[idx].emailLocked)
      if canUpdate && store.accounts[idx].email != email {
        store.accounts[idx].email = email
        if store.accounts[idx].autoAlias || store.accounts[idx].alias.hasPrefix("待登录账号") || store.accounts[idx].alias.hasPrefix("Muse 账号") {
          store.accounts[idx].alias = email
          store.accounts[idx].autoAlias = true
        }
        changed = true
      }
    }
    if let dn = obj["displayName"] as? String, !dn.isEmpty, store.accounts[idx].displayName != dn {
      store.accounts[idx].displayName = dn
      if (store.accounts[idx].autoAlias || store.accounts[idx].alias.hasPrefix("待登录账号")) && store.accounts[idx].email == nil {
        store.accounts[idx].alias = dn
      }
      changed = true
    }
    if let av = obj["avatar"] as? String, !av.isEmpty, store.accounts[idx].avatarUrl != av {
      store.accounts[idx].avatarUrl = av
      changed = true
    }
    if let qdObj = obj["quotaDetail"], !(qdObj is NSNull),
       let qdData = try? JSONSerialization.data(withJSONObject: qdObj),
       let qd = try? JSONDecoder().decode(QuotaDetail.self, from: qdData) {
      if store.accounts[idx].quotaDetail != qd {
        store.accounts[idx].quotaDetail = qd
        store.accounts[idx].quotaText = (obj["quotaText"] as? String) ?? qd.planValue
        store.accounts[idx].quotaPercent = obj["quotaPct"] as? Int
        store.accounts[idx].lastSyncedAtMs = nowMs()
        if let usedPct = qd.planUsedPercent {
          _ = usageTracker.recordMuseQuota(accountId: accountId, alias: store.accounts[idx].alias, usedPercent: usedPct)
        }
        changed = true
        let updatedAcc = store.accounts[idx]
        Task { @MainActor [weak self] in
          await self?.maybeAutoRelayForAccount(updatedAcc)
        }
      }
    } else if let qt = obj["quotaText"] as? String, !qt.isEmpty, qt != "正在同步额度…", store.accounts[idx].quotaDetail == nil {
      if store.accounts[idx].quotaText != qt {
        store.accounts[idx].quotaText = qt
        store.accounts[idx].quotaPercent = obj["quotaPct"] as? Int
        changed = true
      }
    }

    if store.accounts[idx].email == nil, let hint = extractEmailHintFromCookies(cookies) {
      store.accounts[idx].email = hint
      if store.accounts[idx].autoAlias || store.accounts[idx].alias.hasPrefix("待登录账号") || store.accounts[idx].alias.hasPrefix("Muse 账号") {
        store.accounts[idx].alias = hint
      }
      changed = true
    }

    if store.accounts[idx].authState != "logged_out" {
      let exp = summarizeCookieExpiry(cookies)
      let expChanged: Bool = {
        switch (store.accounts[idx].cookieExpiresAtMs, exp.expiresAtMs) {
        case (nil, nil): return false
        case let (a?, b?): return abs(a - b) >= 3_600_000
        default: return true
        }
      }()
      if expChanged || store.accounts[idx].cookieSessionOnly != exp.sessionOnly {
        store.accounts[idx].cookieExpiresAtMs = exp.expiresAtMs
        store.accounts[idx].cookieSessionOnly = exp.sessionOnly
        changed = true
      }
    }
    if changed { persistAndEmit() }
    else if transientChanged { emitSnapshot() }

    if store.accounts[idx].authState == "authenticated" && store.accounts[idx].email == nil {
      scheduleSilentMetaEmailProbe(accountId: accountId, cookies: cookies)
    }
  }

  private func enqueueColdRecovery(accountId: String, generation: Int) {
    guard POC_GROUP_WEBVIEW_ENABLED else { return }
    if coldRecoveryQueue.enqueue(accountId: accountId, generation: generation) {
      coldRecoveryWaitTask?.cancel()
      coldRecoveryWaitTask = nil
      drainColdRecoveryQueue()
    }
  }

  private func discardColdRecovery(accountId: String, throughGeneration: Int? = nil) {
    coldRecoveryQueue.discard(accountId: accountId, throughGeneration: throughGeneration)
    if coldRecoveryQueue.isEmpty {
      coldRecoveryWaitTask?.cancel()
      coldRecoveryWaitTask = nil
    }
  }

  private func drainColdRecoveryQueue() {
    guard POC_GROUP_WEBVIEW_ENABLED, coldRecoveryQueue.beginDrain() else { return }
    Task { @MainActor [weak self] in
      while let self, !self.isQuitting {
        let step = self.coldRecoveryQueue.nextStep(now: .now) { ticket in
          guard self.warmPool[ticket.accountId] == nil,
                self.generation(ticket.accountId) == ticket.generation,
                let acc = self.store.accounts.first(where: { $0.id == ticket.accountId }),
                let session = self.groupSessions[ticket.accountId] else { return false }
          return session.needsColdRecoveryCheck(authState: acc.authState)
        }
        switch step {
        case .empty:
          return
        case .run(let ticket):
          await self.runColdRecoveryTicket(ticket)
          try? await Task.sleep(nanoseconds: 400_000_000)
        case .waitUntil(let deadline):
          let waiter = Task<Void, Never> {
            _ = try? await ContinuousClock().sleep(until: deadline)
          }
          self.coldRecoveryWaitTask = waiter
          await waiter.value
          self.coldRecoveryWaitTask = nil
        }
      }
    }
  }

  /// Verifies newly imported login data for a cold account (even if its prior
  /// record was `logged_out`). Stops immediately on confirmed expiry, warm-view
  /// takeover, or generation change; schedules a bounded retry after the
  /// observer's 15s cooldown on transient failures instead of spinning against the lock.
  private func runColdRecoveryTicket(_ ticket: GroupSession.RecoveryQueue.Ticket) async {
    defer { coldRecoveryQueue.finishInFlight(ticket) }
    let accountId = ticket.accountId
    guard POC_GROUP_WEBVIEW_ENABLED, !isQuitting,
          warmPool[accountId] == nil,
          generation(accountId) == ticket.generation,
          let acc = store.accounts.first(where: { $0.id == accountId }),
          groupSessions[accountId]?.needsColdRecoveryCheck(authState: acc.authState) == true else { return }

    syncingAccountIds.insert(accountId)
    emitSnapshot()
    defer {
      syncingAccountIds.remove(accountId)
      emitSnapshot()
    }

    let uuid = deterministicDataStoreUUID(for: accountId)
    let ds = WKWebsiteDataStore(forIdentifier: uuid)
    if let proxyUrl = acc.proxyUrl, let proxyCfg = makeProxyConfiguration(from: proxyUrl) {
      ds.proxyConfigurations = [proxyCfg]
    } else {
      ds.proxyConfigurations = []
    }
    let cfg = WKWebViewConfiguration()
    cfg.websiteDataStore = ds
    let ucc = WKUserContentController()
    if let tz = acc.timezone, !tz.isEmpty {
      ucc.addUserScript(WKUserScript(source: MuseScripts.timezoneOverrideJs(tz), injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }
    ucc.addUserScript(WKUserScript(source: MuseScripts.groupSessionInitJs, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    ucc.addUserScript(WKUserScript(source: MuseScripts.runtimeInitJs, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    cfg.userContentController = ucc

    let tempWv = WKWebView(frame: NSRect(x: -2400, y: -2400, width: 1024, height: 768), configuration: cfg)
    let observer = GroupSessionObserver(view: tempWv) { [weak self] source in
      self?.sessionExpired(accountId, from: source)
    }
    coldObservers[accountId] = observer
    tempWv.navigationDelegate = observer
    tempWv.isHidden = true
    tempWv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    containerView.addSubview(tempWv)
    defer {
      if coldObservers[accountId]?.view === tempWv { coldObservers.removeValue(forKey: accountId)?.detach() }
      tempWv.stopLoading()
      tempWv.removeFromSuperview()
    }

    tempWv.load(URLRequest(url: URL(string: "https://muse.ai/")!))

    var retryDeadline: ContinuousClock.Instant? = nil
    for poll in 0..<10 {
      try? await Task.sleep(nanoseconds: poll == 0 ? 1_600_000_000 : 1_000_000_000)
      if isQuitting || warmPool[accountId] != nil || generation(accountId) != ticket.generation { return }
      if coldObservers[accountId]?.view !== tempWv { return }
      if observer.sawExpiry {
        groupSessions[accountId]?.clearPendingLoginVerification()
        if let idx = store.accounts.firstIndex(where: { $0.id == accountId }),
           store.accounts[idx].authState != "logged_out" {
          store.accounts[idx].authState = "logged_out"
          persistAndEmit()
        }
        return
      }
      let outcome = await checkForRecoveryOutcome(accountId, view: tempWv)
      if isQuitting || warmPool[accountId] != nil || generation(accountId) != ticket.generation { return }
      if groupSessions[accountId]?.awaitingRecovery != true || outcome == .verified {
        return
      }
      if observer.sawExpiry {
        groupSessions[accountId]?.clearPendingLoginVerification()
        if let idx = store.accounts.firstIndex(where: { $0.id == accountId }),
           store.accounts[idx].authState != "logged_out" {
          store.accounts[idx].authState = "logged_out"
          persistAndEmit()
        }
        return
      }
      if outcome == .unbound {
        continue
      }
      // A bound check ran and failed without confirmed logout: observer.nextCheck
      // now holds the 15s cooldown deadline. Release tempWv immediately and
      // schedule a bounded retry when the cooldown expires.
      retryDeadline = max(observer.nextCheck, ContinuousClock.now.advanced(by: .seconds(15)))
      break
    }

    let deadline = retryDeadline ?? ContinuousClock.now.advanced(by: .seconds(15))
    _ = coldRecoveryQueue.scheduleRetry(
      for: ticket,
      retryAt: deadline,
      currentGeneration: generation(accountId),
      stillAwaitingRecovery: groupSessions[accountId]?.awaitingRecovery == true,
      hasWarmView: warmPool[accountId] != nil
    )
  }

  /// Syncs a cold (not in warmPool) Muse account via a short-lived off-screen hidden WKWebView
  /// sharing that account's isolated WKWebsiteDataStore + proxy, so ALL accounts show live quota/email/avatar!
  private func syncColdAccountInBackground(_ accountId: String) async {
    guard warmPool[accountId] == nil,
          groupSessions[accountId]?.awaitingRecovery != true,
          let acc = store.accounts.first(where: { $0.id == accountId }),
          acc.authState != "logged_out" else { return }

    syncingAccountIds.insert(accountId)
    emitSnapshot()
    defer {
      syncingAccountIds.remove(accountId)
      emitSnapshot()
    }

    let uuid = deterministicDataStoreUUID(for: accountId)
    let ds = WKWebsiteDataStore(forIdentifier: uuid)
    if let proxyUrl = acc.proxyUrl, let proxyCfg = makeProxyConfiguration(from: proxyUrl) {
      ds.proxyConfigurations = [proxyCfg]
    } else {
      ds.proxyConfigurations = []
    }
    let cfg = WKWebViewConfiguration()
    cfg.websiteDataStore = ds
    let ucc = WKUserContentController()
    if let tz = acc.timezone, !tz.isEmpty {
      ucc.addUserScript(WKUserScript(source: MuseScripts.timezoneOverrideJs(tz), injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }
    if POC_GROUP_WEBVIEW_ENABLED {
      ucc.addUserScript(WKUserScript(source: MuseScripts.groupSessionInitJs, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }
    ucc.addUserScript(WKUserScript(source: MuseScripts.runtimeInitJs, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    cfg.userContentController = ucc

    let tempWv = WKWebView(frame: NSRect(x: -2400, y: -2400, width: 1024, height: 768), configuration: cfg)
    let coldGeneration = generation(accountId)
    if POC_GROUP_WEBVIEW_ENABLED {
      let observer = GroupSessionObserver(view: tempWv) { [weak self] source in
        self?.sessionExpired(accountId, from: source)
      }
      coldObservers[accountId] = observer
      tempWv.navigationDelegate = observer
    }
    tempWv.isHidden = true
    tempWv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    containerView.addSubview(tempWv)
    defer {
      if coldObservers[accountId]?.view === tempWv { coldObservers.removeValue(forKey: accountId)?.detach() }
      tempWv.stopLoading()
      tempWv.removeFromSuperview()
    }

    tempWv.load(URLRequest(url: URL(string: "https://muse.ai/")!))

    // Wait for page hydration & Turbopack quota fetch (up to ~14s max, exits immediately once quotaDetail arrives)
    for attempt in 0..<10 {
      try? await Task.sleep(nanoseconds: attempt == 0 ? 2_200_000_000 : 1_300_000_000)
      if isQuitting || warmPool[accountId] != nil || generation(accountId) != coldGeneration { break }
      if POC_GROUP_WEBVIEW_ENABLED && coldObservers[accountId]?.view !== tempWv { break }
      let shouldForce = (attempt == 1 || attempt == 4)
      await probeAccountView(accountId, forceQuota: shouldForce, customWebView: tempWv)
      guard let cur = store.accounts.first(where: { $0.id == accountId }) else { break }
      if cur.authState == "logged_out" || groupSessions[accountId]?.awaitingRecovery == true { break }
      if cur.quotaDetail != nil && cur.avatarUrl != nil { break }
    }
  }

  private func syncMissingColdAccounts() async {
    guard !coldSyncInflight else { return }
    coldSyncInflight = true
    defer { coldSyncInflight = false }

    let targets = store.accounts
      .filter { $0.authState != "logged_out" && warmPool[$0.id] == nil && groupSessions[$0.id]?.awaitingRecovery != true && ($0.quotaDetail == nil || $0.avatarUrl == nil || $0.email == nil) }
      .map(\.id)
    for id in targets {
      if isQuitting { break }
      await syncColdAccountInBackground(id)
      try? await Task.sleep(nanoseconds: 800_000_000)
    }
  }

  private func refreshAllAccounts(includeCold: Bool) async {
    await refreshAllCookieExpiries()
    for id in Array(warmPool.keys) {
      if isQuitting { break }
      syncingAccountIds.insert(id)
      emitSnapshot()
      await probeAccountView(id, forceQuota: true)
      syncingAccountIds.remove(id)
      emitSnapshot()
      try? await Task.sleep(nanoseconds: 600_000_000)
    }
    if includeCold && POC_GROUP_WEBVIEW_ENABLED {
      for acc in store.accounts where warmPool[acc.id] == nil
          && groupSessions[acc.id]?.needsColdRecoveryCheck(authState: acc.authState) == true {
        enqueueColdRecovery(accountId: acc.id, generation: generation(acc.id))
      }
    }
    if includeCold && !coldSyncInflight {
      coldSyncInflight = true
      defer { coldSyncInflight = false }
      let coldAccounts = store.accounts.filter {
        $0.authState != "logged_out" && warmPool[$0.id] == nil && groupSessions[$0.id]?.awaitingRecovery != true
      }
      for acc in coldAccounts {
        if isQuitting { break }
        if !hasSameProxyWarmConflict(for: acc) && warmPool.count < MAX_WARM_VIEWS {
          syncingAccountIds.insert(acc.id)
          emitSnapshot()
          _ = try? await ensureAccountView(acc.id, foreground: false)
          try? await Task.sleep(nanoseconds: 2_200_000_000)
          if !isQuitting {
            await probeAccountView(acc.id, forceQuota: true)
          }
          syncingAccountIds.remove(acc.id)
          emitSnapshot()
        } else {
          await syncColdAccountInBackground(acc.id)
        }
        try? await Task.sleep(nanoseconds: 600_000_000)
      }
    }
  }

  private func scheduleSilentMetaEmailProbe(accountId: String, cookies: [CookieSpec]) {
    guard !metaEmailProbeInflight.contains(accountId) else { return }
    let now = nowMs()
    if let prev = metaEmailProbedAtMs[accountId], now - prev < 180_000 { return }
    let hasMetaCookies = cookies.contains { hostMatchesDomain($0.domain, "meta.com") }
    guard hasMetaCookies else { return }
    guard let acc = store.accounts.first(where: { $0.id == accountId }) else { return }

    let started = generation(accountId)
    guard groupSessions[accountId]?.awaitingRecovery != true else { return }
    metaEmailProbeInflight.insert(accountId)
    metaEmailProbedAtMs[accountId] = now

    Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.metaEmailProbeInflight.remove(accountId) }
      guard self.generation(accountId) == started else { return }

      let uuid = deterministicDataStoreUUID(for: accountId)
      let ds = self.warmPool[accountId]?.dataStore ?? WKWebsiteDataStore(forIdentifier: uuid)
      if let proxyUrl = acc.proxyUrl, let proxyCfg = makeProxyConfiguration(from: proxyUrl) {
        ds.proxyConfigurations = [proxyCfg]
      }
      let cfg = WKWebViewConfiguration()
      cfg.websiteDataStore = ds
      let tempWv = WKWebView(frame: NSRect(x: -2000, y: -2000, width: 800, height: 600), configuration: cfg)
      tempWv.isHidden = true
      tempWv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
      self.containerView.addSubview(tempWv)
      defer {
        tempWv.stopLoading()
        tempWv.removeFromSuperview()
      }

      tempWv.load(URLRequest(url: URL(string: "https://accountscenter.meta.com/")!))

      for attempt in 0..<15 {
        try? await Task.sleep(nanoseconds: attempt == 0 ? 1_000_000_000 : 700_000_000)
        guard self.generation(accountId) == started else { break }
        guard let raw = (try? await tempWv.evaluateJavaScript(MuseScripts.identityProbeJs)) as? String,
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
        guard self.generation(accountId) == started,
              let curIdx = self.store.accounts.firstIndex(where: { $0.id == accountId }),
              self.store.accounts[curIdx].email == nil else { break }
        if (obj["loggedOut"] as? Bool) == true { break }
        if let email = obj["email"] as? String, !email.isEmpty {
          self.store.accounts[curIdx].email = email
          if self.store.accounts[curIdx].autoAlias || self.store.accounts[curIdx].alias.hasPrefix("待登录账号") || self.store.accounts[curIdx].alias.hasPrefix("Muse 账号") {
            self.store.accounts[curIdx].alias = email
            self.store.accounts[curIdx].autoAlias = true
          }
          self.persistAndEmit()
          break
        }
      }
    }
  }

  private func updateBotStatus(_ accountId: String, nextStatus: String, allowNotify: Bool) -> Bool {
    let prev = accountBotStates[accountId] ?? "idle"
    guard prev != nextStatus else { return false }
    accountBotStates[accountId] = nextStatus
    updateTrayTooltip()
    if prev == "working" && nextStatus == "idle",
       // PoC: main and group generations are independent; a main-chat
       // completion records its usage even while a group turn is active.
       // (Flag off, the guard prevents double-counting the group turn that
       // ran in the main view.)
       (POC_GROUP_WEBVIEW_ENABLED || !activeMemberTurns.contains("muse:\(accountId)")),
       let alias = store.accounts.first(where: { $0.id == accountId })?.alias,
       let entry = warmPool[accountId], entry.ready {
      Task { @MainActor [weak self] in
        guard let self else { return }
        if let raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayReadChatJs)) as? String,
           let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
           let msgs = obj["messages"] as? [[String: Any]] {
          let lastAssistant = (msgs.last(where: { ($0["role"] as? String) == "assistant" })?["content"] as? String) ?? ""
          let lastUser = (msgs.last(where: { ($0["role"] as? String) == "user" })?["content"] as? String) ?? ""
          if !lastAssistant.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.usageTracker.recordMuseTurn(accountId: accountId, alias: alias, inputText: lastUser, outputText: lastAssistant)
            self.emitSnapshot()
          }
        }
      }
    }
    if allowNotify {
      let isBackgroundOrHidden = (accountId != activeAccountId) || !NSApp.isActive || !(window?.isVisible ?? true)
      if isBackgroundOrHidden, let alias = store.accounts.first(where: { $0.id == accountId })?.alias {
        if prev == "working" && nextStatus == "idle" {
          postDesktopNotification(title: "Muse 任务已完成", body: "「\(alias)」已完成回复，点击前往查看", accountId: accountId)
        } else if nextStatus == "needs_auth" {
          postDesktopNotification(title: "Muse 等待确认 / 批准", body: "「\(alias)」正在等待确认执行，点击前往处理", accountId: accountId)
        }
      }
    }
    return true
  }

  private func updateTrayTooltip() {
    let pendingCount = accountBotStates.values.filter { $0 == "needs_auth" }.count
    statusItem?.button?.toolTip = pendingCount > 0 ? "Muse Switcher · \(pendingCount) 个账号等待确认" : "Muse Switcher"
  }

  private func probeBackgroundBotStatus(_ accountId: String) async {
    guard let entry = warmPool[accountId], entry.ready else { return }
    let source = sessionSource(accountId, for: entry.webView)
    let started = generation(accountId)
    func isCurrent() -> Bool {
      guard warmPool[accountId] === entry, started == generation(accountId) else { return false }
      return !POC_GROUP_WEBVIEW_ENABLED || (source != nil && source == sessionSource(accountId, for: entry.webView))
    }
    if POC_GROUP_WEBVIEW_ENABLED {
      if let url = entry.webView.url, GroupSessionObserver.isLogin(url) {
        invalidateAccountSession(accountId, change: .expiry)
        return
      }
      if groupSessions[accountId]?.awaitingRecovery == true {
        await checkForRecovery(accountId, view: entry.webView)
        return
      }
      let check = """
        Boolean(window.__museGroupSession && (window.__museGroupSession.blocked ||
          (window.__museAuthCheck?.status === 'invalid' && window.__museAuthCheck.failCount >= 2)))
        """
      let invalid = (try? await entry.webView.evaluateJavaScript(check)) as? Bool
      guard isCurrent() else { return }
      if invalid == true {
        invalidateAccountSession(accountId, change: .expiry)
        return
      }
    }
    guard let raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.lightBotStatusProbeJs)) as? String,
          isCurrent() else { return }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    var st = ""
    var cnt: Int? = nil
    if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      if let s = obj["status"] as? String { st = s }
      if let n = (obj["autoApproveCount"] as? NSNumber)?.intValue, n >= 0 { cnt = n }
    } else {
      st = trimmed
    }
    let validStatuses: Set<String> = ["idle", "working", "needs_auth"]
    var changed = false
    if validStatuses.contains(st) {
      changed = updateBotStatus(accountId, nextStatus: st, allowNotify: true)
    }
    if let cnt, accountAutoApproveCounts[accountId] != cnt {
      accountAutoApproveCounts[accountId] = cnt
      changed = true
    }
    if changed {
      emitSnapshot()
    }
  }

  private func startTimers() {
    probeTimer?.invalidate()
    probeIdleTickCount = 0
    probeTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self else { return }
        let windowHidden = (self.window == nil) || !self.window.isVisible || self.window.isMiniaturized
        let autoApproveActive = self.store.settings.autoApprove
          || self.store.plugins.contains(where: { $0.id == "builtin-auto-approve" && $0.enabled })
        let hasActiveWork = autoApproveActive
          || !self.activeGroupTasks.isEmpty
          || self.accountBotStates.values.contains(where: { $0 == "working" || $0 == "needs_auth" })
        if windowHidden && !hasActiveWork {
          self.probeIdleTickCount += 1
          if self.probeIdleTickCount % 4 != 0 {
            return
          }
        } else {
          self.probeIdleTickCount = 0
        }
        if let id = self.activeAccountId, self.warmPool[id] != nil {
          await self.probeAccountView(id, forceQuota: false)
        }
        // Background status reads are local except for rate-limited verification after a PoC expiry.
        for (bgId, entry) in self.warmPool where bgId != self.activeAccountId && entry.ready {
          await self.probeBackgroundBotStatus(bgId)
        }
        self.reclaimIdleBackgroundViews(forceAll: false)
      }
    }
    restartSilentSyncTimer()
    restartUpdateCheckTimer()
    restartRelayVaultTimer()
  }

  private func restartRelayVaultTimer() {
    relayVaultTimer?.invalidate()
    relayVaultTimer = nil
    relayVaultTimer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, !self.isQuitting else { return }
        await self.tickRelayVaultAutomation()
      }
    }
  }

  private func restartUpdateCheckTimer() {
    updateCheckTimer?.invalidate()
    updateCheckTimer = nil
    guard store.settings.autoCheckUpdates else { return }
    // Poll silently every 30 minutes so long-running sessions notice new releases within half an hour
    updateCheckTimer = Timer.scheduledTimer(withTimeInterval: 1800.0, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, !self.isQuitting, self.store.settings.autoCheckUpdates else { return }
        await self.performUpdateCheck(silent: true)
      }
    }
  }

  /// Picks the authenticated Muse account with the most remaining quota (base quota preferred, extra quota fallback).
  private func bestQuotaAccount(excluding excludedId: String?) -> MuseAccountRecord? {
    let candidates = store.accounts.filter { acc in
      acc.id != excludedId && acc.authState != "logged_out" && accountErrors[acc.id] == nil
    }
    guard !candidates.isEmpty else { return nil }
    func score(_ acc: MuseAccountRecord) -> (Int, Int, Int) {
      // Lower tuple is better: (tier: 0=base available, 1=extra fallback, 2=unknown/depleted, pct, extraPct)
      if let d = acc.quotaDetail {
        if d.planValue.contains("无限") { return (0, 0, 0) }
        if let p = d.planUsedPercent {
          if p < 100 { return (0, p, d.extraUsedPercent ?? 50) }
          if let e = d.extraUsedPercent, e < 100 { return (1, e, 100) }
          return (2, 100, 100)
        }
        return (0, 45, 50)
      }
      if let pct = acc.quotaPercent {
        // quotaPercent is remaining%
        let used = max(0, min(100, 100 - pct))
        return (used < 100 ? 0 : 2, used, 50)
      }
      return (1, 50, 50)
    }
    return candidates.min { a, b in score(a) < score(b) }
  }

  private func normalizeTags(_ raw: Any?) -> [String] {
    var list: [String] = []
    if let arr = raw as? [String] {
      list = arr
    } else if let str = raw as? String {
      list = str.components(separatedBy: CharacterSet(charactersIn: ",，、;；"))
    }
    var out: [String] = []
    var seen: Set<String> = []
    for item in list {
      let clean = String(item.trimmingCharacters(in: .whitespacesAndNewlines).prefix(16))
      if !clean.isEmpty && !seen.contains(clean.lowercased()) {
        seen.insert(clean.lowercased())
        out.append(clean)
        if out.count >= 6 { break }
      }
    }
    return out
  }

  private func restartSilentSyncTimer() {
    silentSyncTimer?.invalidate()
    silentSyncTimer = nil
    let mins = store.settings.silentSyncIntervalMins
    let keepPl = store.plugins.first(where: { $0.id == "builtin-quota-keepalive" })
    guard mins > 0 && (keepPl?.enabled ?? true) else { return }
    silentSyncTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(mins * 60), repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self else { return }
        await self.refreshAllAccounts(includeCold: true)
      }
    }
  }

  // MARK: - Account Operations

  func selectAccount(_ accountId: String) async throws -> ManagerSnapshot {
    guard let acc = store.accounts.first(where: { $0.id == accountId }) else { throw AppError("账号不存在") }
    let prevActive = activeAccountId
    if splitSecondaryAccountId == accountId {
      splitSecondaryAccountId = (prevActive != nil && prevActive != accountId) ? prevActive : nil
    }
    activeAccountId = accountId
    store.lastActiveAccountId = accountId
    activeSection = "accounts"
    notice = nil

    // Instant warm-hit path: flip visibility & resume media synchronously (<50ms, zero page reload!)
    if let existing = warmPool[accountId] {
      existing.lastUsedMs = nowMs()
      releaseSameProxyPeers(for: acc)
      layoutWebViews()
      let snap = makeSnapshot()
      emitSnapshot(snap)
      StorePersistence.saveAtomic(store, to: storeUrl)
      Task { @MainActor [weak self] in
        guard let self, !self.isQuitting else { return }
        await self.probeAccountView(accountId, forceQuota: false)
      }
      return snap
    }

    // Cold miss path: spin up account view and immediately update UI, then gently prewarm peers in background
    _ = try await ensureAccountView(accountId, foreground: true)
    layoutWebViews()
    let snap = persistAndEmit()
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 1_500_000_000)
      guard let self, !self.isQuitting else { return }
      await self.prewarmEligibleColdAccounts()
    }
    return snap
  }

  // MARK: - Shell WebView Navigation & Bridge Origin Guard

  private func isBundledUiUrl(_ url: URL?) -> Bool {
    guard let url, url.isFileURL,
          let uiDir = Bundle.main.resourceURL?.appendingPathComponent("ui", isDirectory: true).standardizedFileURL.resolvingSymlinksInPath() else {
      return false
    }
    let targetPath = url.standardizedFileURL.resolvingSymlinksInPath().path
    let basePath = uiDir.path.hasSuffix("/") ? uiDir.path : uiDir.path + "/"
    return targetPath.hasPrefix(basePath)
  }

  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
    if webView === uiWebView {
      if isBundledUiUrl(navigationAction.request.url) {
        decisionHandler(.allow)
      } else {
        if let u = navigationAction.request.url, isSafeExternalHttpUrl(u) {
          NSWorkspace.shared.open(u)
        }
        decisionHandler(.cancel)
      }
      return
    }
    decisionHandler(.allow)
  }

  // MARK: - Bridge Router (WKScriptMessageHandlerWithReply)

  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
    guard message.webView === uiWebView,
          message.frameInfo.isMainFrame,
          isBundledUiUrl(message.frameInfo.request.url) else {
      return (nil, "拒绝非受信任来源的桥接调用")
    }
    guard let body = message.body as? [String: Any],
          let method = body["method"] as? String else {
      return (nil, "无效的桥接请求")
    }
    let args = (body["args"] as? [Any]) ?? []
    do {
      let result = try await dispatch(method: method, args: args)
      return (result, nil)
    } catch {
      return (nil, error.localizedDescription)
    }
  }

  private func toJsonObj<T: Encodable>(_ value: T) throws -> Any {
    let data = try JSONEncoder().encode(value)
    return try JSONSerialization.jsonObject(with: data)
  }

  private func decodeArg<T: Decodable>(_ raw: Any?, as type: T.Type) throws -> T {
    guard let raw, !(raw is NSNull) else { throw AppError("缺少必要参数") }
    let data = try JSONSerialization.data(withJSONObject: raw)
    return try JSONDecoder().decode(type, from: data)
  }

  private func dispatch(method: String, args: [Any]) async throws -> Any {
    switch method {
    case "getSnapshot":
      return try toJsonObj(makeSnapshot())

    case "setSection":
      activeSection = (args.first as? String) ?? "accounts"
      notice = nil
      layoutWebViews()
      let snap = makeSnapshot()
      emitSnapshot(snap)
      return try toJsonObj(snap)

    case "setModalOpen":
      modalOpen = (args.first as? Bool) ?? false
      layoutWebViews()
      return true

    case "setSidebarCollapsed":
      sidebarCollapsed = (args.first as? Bool) ?? false
      layoutWebViews()
      return true

    case "reportStageLayout":
      // WKWebView layout already follows the window; nothing to reconcile.
      return true

    case "startWindowDrag":
      let ev = lastWindowMouseDown ?? uiWebView.lastMouseDownEvent ?? NSApp.currentEvent
      if let ev, (NSEvent.pressedMouseButtons & 1) != 0 {
        DispatchQueue.main.async { [weak self] in
          guard let self, (NSEvent.pressedMouseButtons & 1) != 0 else { return }
          self.window.performDrag(with: ev)
        }
      }
      return true

    case "toggleWindowZoom":
      window.performZoom(nil)
      return true

    case "setMiniMode":
      let next = (args.first as? Bool) ?? !miniMode
      if next != miniMode {
        miniMode = next
        if miniMode {
          window.saveFrame(usingName: "MuseSwitcherMainWindow")
          window.setFrameAutosaveName("")
          preMiniFrame = window.frame
          window.minSize = NSSize(width: 360, height: 500)
          window.level = .floating
          let screenFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
          let w: CGFloat = 420
          let h: CGFloat = min(680, screenFrame.height - 40)
          let x = screenFrame.maxX - w - 20
          let y = screenFrame.maxY - h - 20
          window.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true, animate: true)
        } else {
          window.level = .normal
          window.minSize = NSSize(width: 980, height: 640)
          if let saved = preMiniFrame {
            window.setFrame(saved, display: true, animate: true)
          }
          window.setFrameAutosaveName("MuseSwitcherMainWindow")
        }
        positionTrafficLights()
        layoutWebViews()
      }
      return ["mini": miniMode]

    case "setSplitView":
      let rawId = ((args.first as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let rawRatio = (args.count > 1 ? (args[1] as? NSNumber)?.doubleValue : nil) ?? -1
      if rawRatio > 0 {
        splitRatio = CGFloat(max(0.28, min(0.72, rawRatio)))
      }
      if rawId.isEmpty {
        splitSecondaryAccountId = nil
      } else if store.accounts.contains(where: { $0.id == rawId }), rawId != activeAccountId {
        splitSecondaryAccountId = rawId
        _ = try? await ensureAccountView(rawId, foreground: true)
      }
      layoutWebViews()
      return [
        "secondaryAccountId": splitSecondaryAccountId as Any,
        "ratio": Double(splitRatio),
      ]

    case "setActiveMuseZoom":
      let delta = (args.first as? NSNumber)?.doubleValue ?? 0
      guard let id = activeAccountId, let entry = warmPool[id] else {
        return ["zoomPercent": 100]
      }
      let nextZoom: CGFloat = delta == 0 ? 1.0 : max(0.6, min(1.8, entry.webView.pageZoom + CGFloat(delta)))
      entry.webView.pageZoom = nextZoom
      return ["zoomPercent": Int(round(nextZoom * 100))]

    case "freeBackgroundMemory":
      let freed = reclaimIdleBackgroundViews(forceAll: true)
      return ["freed": freed, "warmCount": warmPool.count]

    case "sendTestNotification":
      guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else {
        return ["ok": false, "error": "仅在 .app 安装包运行时支持 macOS 系统通知"]
      }
      postDesktopNotification(
        title: "Muse Switcher 测试通知",
        body: "系统桌面通知已正常工作，后台任务完成或等待授权时会在这里提醒你。",
        accountId: activeAccountId ?? "test",
        force: true
      )
      return ["ok": true]

    case "scanScheduledTasks":
      var results: [[String: Any]] = []
      var retryAccounts: [(MuseAccountRecord, WKWebView)] = []
      var seenAccounts: Set<String> = []
      for acc in store.accounts {
        guard let entry = warmPool[acc.id], (entry.ready || acc.id == activeAccountId) else { continue }
        let raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.scanScheduledTasksJs)) as? String ?? "{}"
        let obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any]
        let list = (obj?["tasks"] as? [[String: Any]]) ?? []
        let hasRefreshable = (obj?["hasRefreshableActions"] as? Bool) ?? false
        if list.isEmpty && hasRefreshable {
          retryAccounts.append((acc, entry.webView))
          continue
        }
        seenAccounts.insert(acc.id)
        for (idx, item) in list.enumerated() {
          results.append([
            "id": "\(acc.id)_\(idx)",
            "accountId": acc.id,
            "accountAlias": acc.alias,
            "title": (item["title"] as? String) ?? "",
            "schedule": (item["schedule"] as? String) ?? "",
            "status": (item["status"] as? String) ?? "",
            "nextRun": (item["nextRun"] as? String) ?? "",
            "source": (item["source"] as? String) ?? "dom",
          ])
        }
      }
      if !retryAccounts.isEmpty {
        try? await Task.sleep(nanoseconds: 650_000_000)
        for (acc, webView) in retryAccounts where !seenAccounts.contains(acc.id) {
          let raw = (try? await webView.evaluateJavaScript(MuseScripts.scanScheduledTasksRetryJs)) as? String ?? "{}"
          guard let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                let list = obj["tasks"] as? [[String: Any]] else { continue }
          for (idx, item) in list.enumerated() {
            results.append([
              "id": "\(acc.id)_\(idx)",
              "accountId": acc.id,
              "accountAlias": acc.alias,
              "title": (item["title"] as? String) ?? "",
              "schedule": (item["schedule"] as? String) ?? "",
              "status": (item["status"] as? String) ?? "",
              "nextRun": (item["nextRun"] as? String) ?? "",
              "source": (item["source"] as? String) ?? "action",
            ])
          }
        }
      }
      return results

    case "createAccount":
      let p = (args.first as? [String: Any]) ?? [:]
      let proxy = try normalizeAccountProxy(p["proxyUrl"] as? String)
      let tz = ((p["timezone"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let cookieText = ((p["cookieText"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let cookies = cookieText.isEmpty ? [] : try parseCookieInput(cookieText)
      let emailHint = cookies.isEmpty ? nil : extractEmailHintFromCookies(cookies)
      let id = UUID().uuidString.lowercased()
      let rawAlias = ((p["alias"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let autoAlias = rawAlias.isEmpty
      let alias = !rawAlias.isEmpty ? rawAlias : (emailHint ?? (cookies.isEmpty ? "待登录账号 \(store.accounts.count + 1)" : "Muse 账号 \(store.accounts.count + 1)"))
      let exp = cookies.isEmpty ? CookieExpirySummary(expiresAtMs: nil, sessionOnly: false) : summarizeCookieExpiry(cookies)
      let tags = normalizeTags(p["tags"])
      let pinned = (p["pinned"] as? Bool) ?? false
      let rec = MuseAccountRecord(
        id: id, alias: alias, email: emailHint, displayName: nil,
        note: String(((p["note"] as? String) ?? "").prefix(120)),
        createdAtMs: nowMs(), autoAlias: autoAlias, proxyUrl: proxy,
        timezone: tz.isEmpty ? nil : tz, avatarUrl: nil, quotaText: nil, quotaPercent: nil, quotaDetail: nil,
        authState: cookies.isEmpty ? "unknown" : "authenticated",
        cookieExpiresAtMs: exp.expiresAtMs, cookieSessionOnly: exp.sessionOnly, lastSyncedAtMs: nil,
        pinned: pinned, tags: tags
      )
      store.accounts.append(rec)
      if POC_GROUP_WEBVIEW_ENABLED && !cookies.isEmpty {
        _ = groupSessions[id, default: GroupSession()].revoke(.replacement)
        groupSessions[id]?.noteLoginDataWritten()
      }
      activeAccountId = id
      store.lastActiveAccountId = id
      activeSection = "accounts"
      notice = cookies.isEmpty ? "已创建「\(alias)」，请在右侧完成登录" : "已创建「\(alias)」并导入 \(cookies.count) 条 Cookie"
      let snap = persistAndEmit()
      _ = try await ensureAccountView(id, foreground: true, initialCookies: cookies.isEmpty ? nil : cookies, clearBeforeImport: false)
      if !cookies.isEmpty && emailHint == nil {
        scheduleSilentMetaEmailProbe(accountId: id, cookies: cookies)
      }
      layoutWebViews()
      return try toJsonObj(snap)

    case "selectAccount":
      guard let id = args.first as? String else { throw AppError("缺少账号 ID") }
      return try toJsonObj(try await selectAccount(id))

    case "updateAccount":
      let p = (args.first as? [String: Any]) ?? [:]
      guard let id = p["accountId"] as? String,
            let idx = store.accounts.firstIndex(where: { $0.id == id }) else { throw AppError("账号不存在") }
      var needsRecreate = false
      if let a = (p["alias"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty {
        let nextAlias = String(a.prefix(48))
        if nextAlias != store.accounts[idx].alias && !nextAlias.hasPrefix("待登录账号") {
          store.accounts[idx].alias = nextAlias
          store.accounts[idx].autoAlias = false
        }
      }
      if let n = p["note"] as? String { store.accounts[idx].note = String(n.prefix(120)) }
      if p.keys.contains("email") {
        let rawEmail = ((p["email"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if rawEmail.isEmpty {
          store.accounts[idx].email = nil
          store.accounts[idx].emailLocked = false
          metaEmailProbedAtMs.removeValue(forKey: id)
        } else if rawEmail != store.accounts[idx].email {
          store.accounts[idx].email = String(rawEmail.prefix(120))
          store.accounts[idx].emailLocked = true
        }
      }
      if p.keys.contains("tags") { store.accounts[idx].tags = normalizeTags(p["tags"]) }
      if let pin = p["pinned"] as? Bool { store.accounts[idx].pinned = pin }
      if p.keys.contains("proxyUrl") {
        let np = try normalizeAccountProxy(p["proxyUrl"] as? String)
        if store.accounts[idx].proxyUrl != np { store.accounts[idx].proxyUrl = np; needsRecreate = true }
      }
      if p.keys.contains("timezone") {
        let ntz = ((p["timezone"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTz = ntz.isEmpty ? nil : ntz
        if store.accounts[idx].timezone != cleanTz { store.accounts[idx].timezone = cleanTz; needsRecreate = true }
      }
      var importedCookies: [CookieSpec]? = nil
      if let ck = (p["cookieText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !ck.isEmpty {
        let parsed = try parseCookieInput(ck)
        importedCookies = parsed
        let eh = extractEmailHintFromCookies(parsed)
        store.accounts[idx].email = eh
        store.accounts[idx].displayName = nil
        store.accounts[idx].avatarUrl = nil
        store.accounts[idx].quotaText = nil
        store.accounts[idx].quotaPercent = nil
        store.accounts[idx].quotaDetail = nil
        if store.accounts[idx].autoAlias || store.accounts[idx].alias.hasPrefix("待登录账号") {
          let fallback = store.accounts[idx].alias.replacingOccurrences(of: "待登录账号", with: "Muse 账号")
          store.accounts[idx].alias = eh ?? fallback
          store.accounts[idx].autoAlias = true
        }
        let exp = summarizeCookieExpiry(parsed)
        store.accounts[idx].cookieExpiresAtMs = exp.expiresAtMs
        store.accounts[idx].cookieSessionOnly = exp.sessionOnly
        store.accounts[idx].authState = "authenticated"
        accountErrors.removeValue(forKey: id)
        notice = "已清空旧会话并为「\(store.accounts[idx].alias)」导入 \(parsed.count) 条 Cookie"
        needsRecreate = true
      }
      if needsRecreate {
        // Proxy/timezone/cookie replacement: invalidate old-session group
        // work even when only a dedicated view exists (no warm entry).
        invalidateAccountSession(id, change: importedCookies == nil ? .configuration : .replacement)
      }
      if let importedCookies {
        if POC_GROUP_WEBVIEW_ENABLED {
          groupSessions[id]?.noteLoginDataWritten()
        }
        metaEmailProbedAtMs.removeValue(forKey: id)
        _ = try await ensureAccountView(id, foreground: activeAccountId == id, initialCookies: importedCookies, clearBeforeImport: true)
        if store.accounts.first(where: { $0.id == id })?.email == nil {
          scheduleSilentMetaEmailProbe(accountId: id, cookies: importedCookies)
        }
      } else if needsRecreate {
        if let old = warmPool.removeValue(forKey: id) {
          old.sessionObserver?.detach()
          old.suspendTask?.cancel()
          old.suspendTask = nil
          old.webView.stopLoading()
          old.webView.removeFromSuperview()
        }
        if activeAccountId == id || splitSecondaryAccountId == id {
          _ = try await ensureAccountView(id, foreground: true)
        } else if POC_GROUP_WEBVIEW_ENABLED,
                  warmPool[id] == nil,
                  groupSessions[id]?.pendingLoginVerification == true {
          // Proxy/timezone change took effect on store.accounts[idx]: migrate
          // unverified imported login data onto the new generation immediately.
          enqueueColdRecovery(accountId: id, generation: generation(id))
        }
      }
      return try toJsonObj(persistAndEmit())

    case "deleteAccount":
      guard let id = args.first as? String,
            let idx = store.accounts.firstIndex(where: { $0.id == id }) else { throw AppError("账号不存在") }
      let removed = store.accounts.remove(at: idx)
      if let entry = warmPool.removeValue(forKey: id) {
        entry.sessionObserver?.detach()
        entry.webView.removeFromSuperview()
      }
      invalidateAccountSession(id)
      discardColdRecovery(accountId: id)
      pendingTurnLedger.discardAccount(id)
      liveSiteEvidenceBook.purgeAccount(id)
      observedMainChatThreadIds.removeValue(forKey: id)
      groupSessions[id]?.clearRecoveryForDeletion()
      typedEmailHints.removeValue(forKey: id)
      metaEmailProbedAtMs.removeValue(forKey: id)
      if let mv = mobileMirrorPool.removeValue(forKey: id) { mv.webView.stopLoading(); mv.webView.removeFromSuperview() }
      accountBotStates.removeValue(forKey: id)
      accountAutoApproveCounts.removeValue(forKey: id)
      videoCooldownUntilMs.removeValue(forKey: id)
      let uuid = deterministicDataStoreUUID(for: id)
      try? await WKWebsiteDataStore.remove(forIdentifier: uuid)
      accountErrors.removeValue(forKey: id)
      let key = MemberKey(kind: "muse", id: id)
      let retiredAccTurns = GroupSession.retireMemberTurns(
        for: [key],
        inGroupId: nil,
        reason: "账号已删除，已停止本轮输出",
        in: &store.groupChats,
        generations: &messageTurnGen
      )
      for ref in retiredAccTurns { activeGroupJobByMsg.removeValue(forKey: ref.messageId) }
      stickyChannelAccount = stickyChannelAccount.filter { $0.value != key }
      for i in store.groupChats.indices {
        let gid = store.groupChats[i].id
        if store.groupChats[i].members.contains(key) {
          groupMemberEpochs["\(gid)|\(key.keyId)", default: 0] += 1
        }
        store.groupChats[i].members.removeAll { $0 == key }
        store.groupChats[i].memberRoles.removeAll { $0.member == key }
        store.groupChats[i].threadBindings.removeAll { $0.member == key }
      }
      store.settings.relayVault.relayChainAccountIds.removeAll { $0 == id }
      store.settings.relayVault.peerRules.removeAll { $0.readerAccountId == id || $0.sourceAccountId == id }
      store.settings.relayVault.accountProfiles.removeAll { $0.accountId == id }
      relayVaultCooldowns.removeValue(forKey: id)
      relayVaultLatchedAccounts.remove(id)
      if splitSecondaryAccountId == id {
        splitSecondaryAccountId = nil
      }
      if activeAccountId == id {
        activeAccountId = store.accounts.first?.id
        store.lastActiveAccountId = activeAccountId
        if let nextId = activeAccountId { _ = try? await ensureAccountView(nextId, foreground: true) }
      }
      notice = "已删除账号「\(removed.alias)」"
      layoutWebViews()
      return try toJsonObj(persistAndEmit())

    case "clearAccountSession":
      guard let id = args.first as? String,
            store.accounts.contains(where: { $0.id == id }) else { throw AppError("账号不存在") }
      let uuid = deterministicDataStoreUUID(for: id)
      let ds = warmPool[id]?.dataStore ?? WKWebsiteDataStore(forIdentifier: uuid)
      invalidateAccountSession(id, change: .replacement)
      discardColdRecovery(accountId: id)
      let clearing = generation(id)
      if POC_GROUP_WEBVIEW_ENABLED { removeWarmEntry(id) }
      await ds.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
      guard clearing == generation(id), let idx = store.accounts.firstIndex(where: { $0.id == id }) else {
        return try toJsonObj(makeSnapshot())
      }
      accountAutoApproveCounts.removeValue(forKey: id)
      store.accounts[idx].authState = "logged_out"
      store.accounts[idx].email = nil
      store.accounts[idx].emailLocked = false
      store.accounts[idx].displayName = nil
      store.accounts[idx].avatarUrl = nil
      store.accounts[idx].quotaText = nil
      store.accounts[idx].quotaPercent = nil
      store.accounts[idx].quotaDetail = nil
      store.accounts[idx].cookieExpiresAtMs = nil
      store.accounts[idx].cookieSessionOnly = false
      accountErrors.removeValue(forKey: id)
      if POC_GROUP_WEBVIEW_ENABLED {
        if activeAccountId == id || splitSecondaryAccountId == id {
          _ = try await ensureAccountView(id, foreground: true)
        }
      } else {
        warmPool[id]?.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
      }
      if let mv = mobileMirrorPool.removeValue(forKey: id) { mv.webView.stopLoading(); mv.webView.removeFromSuperview() }
      notice = "已清理「\(store.accounts[idx].alias)」会话数据，请重新登录"
      return try toJsonObj(persistAndEmit())

    case "reorderAccounts":
      let orderedIds = (args.first as? [String]) ?? []
      guard !orderedIds.isEmpty else { return try toJsonObj(makeSnapshot()) }
      var byId: [String: MuseAccountRecord] = [:]
      for acc in store.accounts { byId[acc.id] = acc }
      var next: [MuseAccountRecord] = []
      var seen: Set<String> = []
      for id in orderedIds {
        if let acc = byId[id], !seen.contains(id) {
          next.append(acc)
          seen.insert(id)
        }
      }
      for acc in store.accounts where !seen.contains(acc.id) {
        next.append(acc)
      }
      store.accounts = next
      return try toJsonObj(persistAndEmit())

    case "refreshAccountQuota":
      if let id = args.first as? String, !id.isEmpty {
        syncingAccountIds.insert(id)
        emitSnapshot()
        _ = try await ensureAccountView(id, foreground: id == activeAccountId)
        await probeAccountView(id, forceQuota: true)
        syncingAccountIds.remove(id)
        notice = "已同步当前账号额度、头像与状态"
        return try toJsonObj(persistAndEmit())
      } else {
        notice = "正在逐个同步所有账号的额度、邮箱与状态…"
        let snap = makeSnapshot()
        emitSnapshot(snap)
        Task { @MainActor [weak self] in
          guard let self else { return }
          await self.refreshAllAccounts(includeCold: true)
          self.notice = "已完成全部 \(self.store.accounts.count) 个账号的额度与状态同步"
          self.persistAndEmit()
        }
        return try toJsonObj(snap)
      }

    case "copyAccountCookies":
      guard let id = args.first as? String else { throw AppError("缺少账号 ID") }
      let fmt = (args.count > 1 ? args[1] as? String : nil) ?? "netscape"
      let cookies = await readCookies(fromAccountId: id)
      guard !cookies.isEmpty else { throw AppError("该账号隔离容器内暂无 Muse/Meta Cookie") }
      let text: String
      if fmt == "json" {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
        text = String(data: try enc.encode(cookies), encoding: .utf8) ?? "[]"
      } else if fmt == "header" {
        text = formatCookiesAsHeader(cookies)
      } else {
        text = formatCookiesAsNetscape(cookies)
      }
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(text, forType: .string)
      notice = "已复制 \(cookies.count) 条 Cookie（\(fmt.uppercased())）"
      emitSnapshot()
      return ["count": cookies.count, "format": fmt]

    case "testProxy":
      let res = try await testAccountProxy(args.first as? String)
      return try toJsonObj(res)

    case "togglePinAccount":
      guard let id = args.first as? String,
            let idx = store.accounts.firstIndex(where: { $0.id == id }) else { throw AppError("账号不存在") }
      store.accounts[idx].pinned.toggle()
      notice = store.accounts[idx].pinned ? "已置顶账号「\(store.accounts[idx].alias)」" : "已取消置顶「\(store.accounts[idx].alias)」"
      return try toJsonObj(persistAndEmit())

    case "reloadActiveMuse":
      if let id = activeAccountId { warmPool[id]?.webView.reloadFromOrigin() }
      return true

    case "navigateActiveMuse":
      let action = (args.first as? String) ?? "home"
      guard let id = activeAccountId, let wv = warmPool[id]?.webView else { return false }
      if action == "back" {
        if wv.canGoBack { wv.goBack() }
      } else if action == "forward" {
        if wv.canGoForward { wv.goForward() }
      } else {
        wv.load(URLRequest(url: URL(string: "https://muse.ai/")!))
      }
      return true

    case "copyActiveMuseUrl":
      guard let id = activeAccountId, let wv = warmPool[id]?.webView else { throw AppError("请先选中一个 Muse 账号") }
      let url = wv.url?.absoluteString ?? "https://muse.ai/"
      let writeClipboard = (args.first as? Bool) ?? true
      if writeClipboard {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
        notice = "已复制当前 Muse 页面链接"
        emitSnapshot()
      }
      return ["url": url]

    case "switchToBestQuotaAccount":
      guard let best = bestQuotaAccount(excluding: activeAccountId) else {
        throw AppError("暂无其他可用的已登录账号")
      }
      _ = try await selectAccount(best.id)
      notice = "已切换至额度最充裕的「\(best.alias)」"
      return try toJsonObj(persistAndEmit())

    case "continueConversationOnBestAccount":
      guard let curId = activeAccountId, let curEntry = warmPool[curId] else {
        throw AppError("请先打开正在聊天的 Muse 账号")
      }
      guard let best = bestQuotaAccount(excluding: curId) else {
        throw AppError("暂无其他可用的已登录账号可接力续聊")
      }
      var raw = (try? await curEntry.webView.evaluateJavaScript(MuseScripts.relayReadChatJs)) as? String ?? "{}"
      var obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
      var msgs = (obj["messages"] as? [[String: Any]]) ?? []
      if msgs.isEmpty {
        raw = (try? await curEntry.webView.evaluateJavaScript(MuseScripts.exportConversationJs)) as? String ?? "{}"
        obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
        msgs = (obj["messages"] as? [[String: Any]]) ?? []
      }
      guard !msgs.isEmpty else {
        throw AppError("当前页面未提取到对话记录，请先在对话页使用续聊")
      }
      let recent = msgs.suffix(8)
      var chunks: [String] = []
      for m in recent {
        let role = ((m["role"] as? String) ?? "message").uppercased()
        let content = ((m["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if content.isEmpty { continue }
        chunks.append("[\(role)]: \(String(content.prefix(900)))")
      }
      let joined = String(chunks.joined(separator: "\n\n").prefix(3600))
      let handoff = """
      以下是我在上一个会话中正在进行的上下文，请直接承接并继续协助（无需重复总结背景）：

      \(joined)

      ---
      请确认已了解以上背景，接下来我继续提问：
      """
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(handoff, forType: .string)

      _ = try await selectAccount(best.id)
      if let targetEntry = warmPool[best.id] {
        for _ in 0..<24 where !targetEntry.ready {
          try? await Task.sleep(nanoseconds: 250_000_000)
        }
        try? await Task.sleep(nanoseconds: 350_000_000)
        let injectJs = MuseScripts.buildInjectComposerJs(text: handoff, autoSubmit: false)
        for _ in 0..<8 {
          if let resRaw = (try? await targetEntry.webView.evaluateJavaScript(injectJs)) as? String,
             let resObj = (try? JSONSerialization.jsonObject(with: Data(resRaw.utf8)) as? [String: Any]),
             (resObj["ok"] as? Bool) == true {
            break
          }
          try? await Task.sleep(nanoseconds: 350_000_000)
        }
      }
      notice = "已切至「\(best.alias)」并将最近对话上下文填入输入框（同时已备份到剪贴板）"
      return try toJsonObj(persistAndEmit())

    case "upsertQuickPrompt":
      let p = (args.first as? [String: Any]) ?? [:]
      let label = ((p["label"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let content = ((p["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !label.isEmpty, !content.isEmpty else { throw AppError("指令名称与内容不能为空") }
      if let eid = p["id"] as? String, !eid.isEmpty, let idx = store.quickPrompts.firstIndex(where: { $0.id == eid }) {
        store.quickPrompts[idx].label = String(label.prefix(20))
        store.quickPrompts[idx].content = String(content.prefix(2000))
      } else {
        store.quickPrompts.append(QuickPromptRecord(id: "qp-\(UUID().uuidString.prefix(8).lowercased())", label: String(label.prefix(20)), content: String(content.prefix(2000))))
      }
      notice = "已保存常用指令「\(label)」"
      return try toJsonObj(persistAndEmit())

    case "deleteQuickPrompt":
      guard let id = args.first as? String else { throw AppError("缺少指令 ID") }
      store.quickPrompts.removeAll { $0.id == id }
      notice = "已删除常用指令"
      return try toJsonObj(persistAndEmit())

    case "openMetaAccountCenter":
      guard let id = args.first as? String else { throw AppError("缺少账号 ID") }
      if let idx = store.accounts.firstIndex(where: { $0.id == id }) {
        store.accounts[idx].emailLocked = false
      }
      activeAccountId = id
      activeSection = "accounts"
      let entry = try await ensureAccountView(id, foreground: true)
      entry.webView.load(URLRequest(url: URL(string: "https://accountscenter.meta.com/")!))
      layoutWebViews()
      notice = "已打开 Meta 账户中心（将自动同步真实登录邮箱）"
      return try toJsonObj(persistAndEmit())

    case "openMuseSpaces":
      guard let id = args.first as? String else { throw AppError("缺少账号 ID") }
      activeAccountId = id
      activeSection = "accounts"
      let entry = try await ensureAccountView(id, foreground: true)
      entry.webView.load(URLRequest(url: URL(string: "https://muse.ai/spaces")!))
      layoutWebViews()
      return try toJsonObj(persistAndEmit())

    case "openAccountUrl":
      guard let id = args.first as? String,
            let rawUrl = (args.count > 1 ? args[1] as? String : nil)?.trimmingCharacters(in: .whitespacesAndNewlines),
            let u = URL(string: rawUrl),
            let scheme = u.scheme?.lowercased(), scheme == "https",
            let host = u.host?.lowercased(),
            host == "muse.ai" || host.hasSuffix(".muse.ai")
      else {
        throw AppError("仅支持在账号容器内打开 https://muse.ai 域名的 Shared Space 或页面链接")
      }
      activeAccountId = id
      activeSection = "accounts"
      let entry = try await ensureAccountView(id, foreground: true)
      entry.webView.load(URLRequest(url: u))
      layoutWebViews()
      return try toJsonObj(persistAndEmit())

    case "openExternalUrl":
      if let s = args.first as? String, let u = URL(string: s), isSafeExternalHttpUrl(u) {
        NSWorkspace.shared.open(u)
      }
      return true

    case "revealDownload":
      let p = ((args.first as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if !p.isEmpty && FileManager.default.fileExists(atPath: p) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
      } else {
        NSWorkspace.shared.open(effectiveDownloadsDir())
      }
      return true

    case "openDataDir":
      NSWorkspace.shared.open(userDataDir)
      return true

    case "pickDownloadDir":
      let panel = NSOpenPanel()
      panel.canChooseFiles = false
      panel.canChooseDirectories = true
      panel.allowsMultipleSelection = false
      panel.canCreateDirectories = true
      panel.directoryURL = effectiveDownloadsDir()
      panel.prompt = "选择下载目录"
      if panel.runModal() == .OK, let dir = panel.url {
        return dir.path
      }
      return NSNull()

    case "cancelDownload":
      guard let id = args.first as? String else { return try toJsonObj(makeSnapshot()) }
      if let idx = downloadItems.firstIndex(where: { $0.id == id }) {
        downloadItems[idx].status = "canceled"
        downloadItems[idx].updatedAtMs = nowMs()
      }
      if let dl = liveDownloads.removeValue(forKey: id) {
        _ = await dl.cancel()
      }
      if liveDownloads.isEmpty {
        downloadProgressTimer?.invalidate()
        downloadProgressTimer = nil
      }
      return try toJsonObj(makeSnapshot())

    case "clearFinishedDownloads":
      downloadItems.removeAll { $0.status != "downloading" }
      return try toJsonObj(makeSnapshot())

    case "updateRelayConfig":
      let p = (args.first as? [String: Any]) ?? [:]
      if let en = p["enabled"] as? Bool { store.settings.relay.enabled = en }
      if let port = p["port"] as? Int, port >= 1024 && port <= 65535 { store.settings.relay.port = port }
      if let rUrl = p["relayUrl"] as? String {
        let trimmed = rUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
          store.settings.relay.relayUrl = ""
        } else if let norm = RelayService.normalizeRelayBaseUrl(trimmed) {
          store.settings.relay.relayUrl = norm.wsBase
        } else {
          store.settings.relay.relayUrl = trimmed
        }
      }
      if let mBase = p["mobileBaseUrl"] as? String {
        let trimmed = mBase.trimmingCharacters(in: .whitespacesAndNewlines)
        store.settings.relay.mobileBaseUrl = trimmed.isEmpty ? "https://museswitcher.org/mobile/" : trimmed
      }
      relayService?.applyConfig(store.settings.relay)
      notice = store.settings.relay.enabled ? "已开启手机互联（Muse Relay）" : "已关闭手机互联"
      return try toJsonObj(persistAndEmit())

    case "testRelayEndpoint":
      let rawUrl = ((args.first as? String) ?? store.settings.relay.relayUrl).trimmingCharacters(in: .whitespacesAndNewlines)
      return await RelayService.testRelayEndpoint(rawUrl: rawUrl)

    case "resetRelaySecrets":
      store.settings.relay.token = generateRandomHex(16)
      store.settings.relay.roomId = generateRandomHex(12)
      store.settings.relay.e2eeKey = generateRelayE2EEKey()
      relayService?.applyConfig(store.settings.relay)
      notice = "已重置配对密钥，旧设备需重新扫码配对"
      return try toJsonObj(persistAndEmit())

    case "saveRelayVaultConfig":
      guard let raw = args.first else { throw AppError("缺少共享接力库配置") }
      let data = try JSONSerialization.data(withJSONObject: raw)
      var decoded = try JSONDecoder().decode(RelayVaultConfig.self, from: data)
      let prev = store.settings.relayVault
      let prevTargetKey = relayVaultStorageKey(prev)
      let nextTargetKey = relayVaultStorageKey(decoded)
      decoded.lastDailyBackupDate = (prevTargetKey == nextTargetKey) ? prev.lastDailyBackupDate : ""
      let prevBackupMap = Dictionary(
        prev.accountProfiles.compactMap { p -> (String, Int64)? in
          guard let ts = p.lastBackupAtMs else { return nil }
          return (p.accountId, ts)
        },
        uniquingKeysWith: { max($0, $1) }
      )
      for i in decoded.accountProfiles.indices {
        let aid = decoded.accountProfiles[i].accountId
        if let prevTs = prevBackupMap[aid] {
          let curTs = decoded.accountProfiles[i].lastBackupAtMs ?? 0
          decoded.accountProfiles[i].lastBackupAtMs = max(prevTs, curTs)
        }
      }
      if prevTargetKey != nextTargetKey || prev.relayThresholdRemainingPct != decoded.relayThresholdRemainingPct {
        relayVaultLatchedAccounts.removeAll()
      }
      store.settings.relayVault = decoded
      notice = decoded.enabled ? "已保存共享记忆库与自动接力配置" : "已保存共享记忆库配置（当前未启用自动任务）"
      return try toJsonObj(persistAndEmit())

    case "pickRelayVaultFolder":
      let panel = NSOpenPanel()
      panel.canChooseFiles = false
      panel.canChooseDirectories = true
      panel.canCreateDirectories = true
      panel.allowsMultipleSelection = false
      panel.prompt = "选择共享目录"
      if panel.runModal() == .OK, let url = panel.url {
        _ = try RelayVaultService.resolveSafeLocalVaultRoot(url.path, createIfMissing: false)
        return ["path": url.path]
      }
      return ["path": NSNull()]

    case "backupRelayVaultNow":
      guard !relayVaultInFlight else { throw AppError("共享接力库正忙，请稍后再试") }
      relayVaultInFlight = true
      defer { relayVaultInFlight = false }
      let targetAccId = ((args.first as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let res = try await runRelayVaultBackup(onlyAccountId: targetAccId.isEmpty ? nil : targetAccId)
      return [
        "snapshot": try toJsonObj(persistAndEmit()),
        "backedUpCount": res.count,
        "targetLabel": res.targetLabel,
        "message": res.message,
      ]

    case "readPeerVaultAndInject":
      let ruleId = ((args.first as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let autoSub = (args.count > 1 ? args[1] as? Bool : nil) ?? false
      guard let rule = store.settings.relayVault.peerRules.first(where: { $0.id == ruleId }) else {
        throw AppError("未找到对应的账号互读规则")
      }
      guard let reader = store.accounts.first(where: { $0.id == rule.readerAccountId }),
            let source = store.accounts.first(where: { $0.id == rule.sourceAccountId }) else {
        throw AppError("互读规则中的账号已不存在，请先更新规则")
      }
      let slug = RelayVaultService.sanitizeVaultSlug(alias: source.alias, accountId: source.id)
      let docs = try await RelayVaultService.readAccountDocuments(
        slug: slug,
        cfg: store.settings.relayVault,
        webdav: store.settings.webdav
      )
      guard docs.soul != nil || docs.skills != nil || docs.agents != nil || docs.tasks != nil else {
        throw AppError("共享库中尚未找到「\(source.alias)」的备份档案，请先执行一次立即备份")
      }
      let prompt = RelayVaultService.buildPeerSharePrompt(
        sourceAlias: source.alias,
        rule: rule,
        soulMd: docs.soul,
        skillsMd: docs.skills,
        agentsMd: docs.agents,
        tasksMd: docs.tasks
      )
      activeAccountId = reader.id
      store.lastActiveAccountId = reader.id
      activeSection = "accounts"
      _ = try await ensureAccountView(reader.id, foreground: true)
      layoutWebViews()
      let ok = await injectTextWithWait(accountId: reader.id, foreground: true, text: prompt, autoSubmit: autoSub, maxWaitMs: 12_000)
      let msg = ok
        ? "已将「\(source.alias)」共享记忆注入「\(reader.alias)」\(autoSub ? "并自动发送" : "输入框")"
        : "已切换到「\(reader.alias)」，但等待页面就绪超时，请确认已登录后重试"
      relayVaultStatus.lastMessage = msg
      notice = msg
      return [
        "snapshot": try toJsonObj(persistAndEmit()),
        "injected": ok,
        "message": msg,
      ]

    case "triggerEmergencyRelay":
      guard !relayVaultInFlight else { throw AppError("共享接力库正忙，请稍后再试") }
      relayVaultInFlight = true
      defer { relayVaultInFlight = false }
      let sourceId = ((args.first as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let explicitTarget = (args.count > 1 ? (args[1] as? String) : nil)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let reason = (args.count > 2 ? (args[2] as? String) : nil)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "手动触发任务接力"
      let res = try await runEmergencyHandoff(
        sourceAccountId: sourceId,
        explicitTargetId: explicitTarget.isEmpty ? nil : explicitTarget,
        reason: reason.isEmpty ? "手动触发任务接力" : reason
      )
      return [
        "snapshot": try toJsonObj(persistAndEmit()),
        "dispatched": res.dispatched,
        "targetAlias": res.targetAlias ?? NSNull(),
        "fileName": res.fileName ?? NSNull(),
        "message": res.message,
      ]

    case "scanEmergencyHandoffNow":
      guard !relayVaultInFlight else { throw AppError("共享接力库正忙，请稍后再试") }
      relayVaultInFlight = true
      defer { relayVaultInFlight = false }
      let autoDispatch = (args.first as? Bool) ?? true
      let res = try await runEmergencyScan(autoDispatch: autoDispatch)
      return [
        "snapshot": try toJsonObj(persistAndEmit()),
        "pendingCount": res.pendingCount,
        "dispatchedCount": res.dispatchedCount,
        "status": try toJsonObj(relayVaultStatus),
        "message": res.message,
      ]

    case "injectTextToActiveMuse":
      guard let id = activeAccountId else { return ["ok": false, "error": "未选中 Muse 账号"] }
      let text = (args.first as? String) ?? ""
      let autoSub = (args.count > 1 ? args[1] as? Bool : nil) ?? false
      let entry = try await ensureAccountView(id, foreground: true)
      let raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.buildInjectComposerJs(text: text, autoSubmit: false))) as? String ?? "{\"ok\":false,\"error\":\"注入失败\"}"
      var activeRes = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? ["ok": false]
      if autoSub, (activeRes["ok"] as? Bool) == true {
        let injectedUrl = ((activeRes["pageUrl"] as? String) ?? entry.webView.url?.absoluteString ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        try? await Task.sleep(nanoseconds: 120_000_000)
        let subRaw = (try? await entry.webView.evaluateJavaScript(MuseScripts.buildSubmitComposerJs(expectedUrl: injectedUrl))) as? String ?? "{\"ok\":false,\"error\":\"提交失败\"}"
        activeRes = (try? JSONSerialization.jsonObject(with: Data(subRaw.utf8)) as? [String: Any]) ?? ["ok": false]
      }
      if autoSub, (activeRes["ok"] as? Bool) == true, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
         let acc = store.accounts.first(where: { $0.id == id }) {
        usageTracker.recordMuseTurn(accountId: id, alias: acc.alias, inputText: text, outputText: "")
      }
      return activeRes

    case "injectTextToAccount":
      let id = ((args.first as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !id.isEmpty, store.accounts.contains(where: { $0.id == id }) else {
        return ["ok": false, "error": "账号不存在"]
      }
      let text = (args.count > 1 ? args[1] as? String : nil) ?? ""
      let autoSub = (args.count > 2 ? args[2] as? Bool : nil) ?? false
      let expectedUrl = ((args.count > 3 ? args[3] as? String : nil) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let isFg = id == activeAccountId || id == splitSecondaryAccountId
      let entry = try await ensureAccountView(id, foreground: isFg)
      setBackgroundSuspended(entry, false)
      let currentUrl = (entry.webView.url?.absoluteString ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if !expectedUrl.isEmpty && (currentUrl.isEmpty ||
         Self.normalizeThreadUrl(expectedUrl) != Self.normalizeThreadUrl(currentUrl)) {
        return [
          "ok": false,
          "error": "SESSION_MISMATCH",
          "currentUrl": currentUrl
        ]
      }
      let rawPre = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayReadChatJs)) as? String ?? "{}"
      let preObj = (try? JSONSerialization.jsonObject(with: Data(rawPre.utf8)) as? [String: Any]) ?? [:]
      let preMsgs = (preObj["messages"] as? [[String: Any]]) ?? []
      let preUserCount = (preObj["totalUserMessages"] as? Int)
        ?? (preObj["totalUserMessages"] as? NSNumber)?.intValue
        ?? preMsgs.filter { ($0["role"] as? String) == "user" }.count
      let raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.buildInjectComposerJs(text: text, autoSubmit: false, expectedUrl: expectedUrl))) as? String ?? "{\"ok\":false,\"error\":\"注入失败\"}"
      var resultObj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? ["ok": false]
      if autoSub, (resultObj["ok"] as? Bool) == true {
        try? await Task.sleep(nanoseconds: 120_000_000)
        let subRaw = (try? await entry.webView.evaluateJavaScript(MuseScripts.buildSubmitComposerJs(expectedUrl: expectedUrl))) as? String ?? "{\"ok\":false,\"error\":\"提交失败\"}"
        resultObj = (try? JSONSerialization.jsonObject(with: Data(subRaw.utf8)) as? [String: Any]) ?? ["ok": false]
        // If submitted from a generic new-thread URL, briefly wait for SPA router to assign concrete thread URL
        if (resultObj["ok"] as? Bool) == true {
          let isGeneric: (String) -> Bool = { u in
            let p = (URL(string: u)?.path ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            return p.isEmpty || p == "chat" || p == "new" || p == "thread/new"
          }
          var resolvedUrl = (resultObj["pageUrl"] as? String) ?? currentUrl
          if isGeneric(resolvedUrl) {
            for _ in 0..<12 {
              try? await Task.sleep(nanoseconds: 200_000_000)
              let liveUrl = (entry.webView.url?.absoluteString ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
              if !liveUrl.isEmpty && !isGeneric(liveUrl) {
                resolvedUrl = liveUrl
                resultObj["pageUrl"] = liveUrl
                break
              }
            }
          }
        }
      }
      if autoSub, (resultObj["ok"] as? Bool) == true, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
         let acc = store.accounts.first(where: { $0.id == id }) {
        usageTracker.recordMuseTurn(accountId: id, alias: acc.alias, inputText: text, outputText: "")
      }
      if (resultObj["ok"] as? Bool) == true {
        resultObj["userTurnIndex"] = preUserCount
      }
      if (resultObj["pageUrl"] as? String)?.isEmpty ?? true, !currentUrl.isEmpty {
        resultObj["pageUrl"] = currentUrl
      }
      return resultObj

    case "readActiveMuseLatestReply":
      guard let id = activeAccountId else { return ["ok": false, "text": "", "error": "未选中 Muse 账号"] }
      let entry = try await ensureAccountView(id, foreground: false)
      let raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayReadChatJs)) as? String ?? "{}"
      let obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
      let msgs = (obj["messages"] as? [[String: Any]]) ?? []
      let latest = msgs.last(where: { ($0["role"] as? String) == "assistant" }) ?? msgs.last
      let text = ((latest?["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      return ["ok": !text.isEmpty, "text": text, "accountId": id]

    case "readAccountLatestMedia":
      let id = ((args.first as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let matchPrompt = ((args.count > 1 ? args[1] as? String : nil) ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let reqTurnIndex = (args.count > 2 ? (args[2] as? Int ?? (args[2] as? NSNumber)?.intValue) : nil) ?? -1
      guard !id.isEmpty, let entry = warmPool[id] else {
        return ["ok": false, "error": "账号容器尚未启动"]
      }
      let raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayReadChatJs)) as? String ?? "{}"
      let obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
      let msgs = (obj["messages"] as? [[String: Any]]) ?? []
      let pageUrl = ((obj["url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let userIndices = msgs.indices.filter { (msgs[$0]["role"] as? String) == "user" }
      let normText: (String) -> String = { s in
        s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
          .trimmingCharacters(in: .whitespacesAndNewlines)
          .lowercased()
      }
      var startIdx = 0
      var endIdx = msgs.count
      var matchedTurn = true
      if reqTurnIndex >= 0 {
        let ordinalHit = userIndices.first(where: { idx in
          let ord = (msgs[idx]["userOrdinal"] as? Int) ?? (msgs[idx]["userOrdinal"] as? NSNumber)?.intValue
          return ord == reqTurnIndex
        })
        let hasOrdinals = userIndices.contains(where: { msgs[$0]["userOrdinal"] != nil })
        let resolvedHitIdx: Int? = hasOrdinals
          ? ordinalHit
          : (reqTurnIndex < userIndices.count ? userIndices[reqTurnIndex] : nil)
        if let hitIdx = resolvedHitIdx {
          let okPrompt: Bool
          if !matchPrompt.isEmpty {
            let expectedNorm = normText(matchPrompt)
            let actualNorm = normText((msgs[hitIdx]["content"] as? String) ?? "")
            okPrompt = actualNorm == expectedNorm || actualNorm.contains(expectedNorm.prefix(60)) || expectedNorm.contains(actualNorm.prefix(60))
          } else {
            okPrompt = true
          }
          if okPrompt {
            startIdx = hitIdx + 1
            if let nextUser = userIndices.first(where: { $0 > hitIdx }) {
              endIdx = nextUser
            }
          } else {
            matchedTurn = false
            startIdx = msgs.count
          }
        } else {
          matchedTurn = false
          startIdx = msgs.count
        }
      } else if !matchPrompt.isEmpty {
        let needle = String(normText(matchPrompt).prefix(60))
        if let hitIdx = userIndices.last(where: { idx in
          let norm = normText((msgs[idx]["content"] as? String) ?? "")
          return !needle.isEmpty && (norm.contains(needle) || needle.contains(norm.prefix(60)))
        }) {
          startIdx = hitIdx + 1
          if let nextUser = userIndices.first(where: { $0 > hitIdx }) {
            endIdx = nextUser
          }
        } else {
          matchedTurn = false
          startIdx = msgs.count
        }
      } else if let lastUserIdx = userIndices.last {
        startIdx = lastUserIdx + 1
      } else if let lastAsstIdx = msgs.lastIndex(where: { ($0["role"] as? String) == "assistant" }) {
        startIdx = lastAsstIdx
      }
      var textParts: [String] = []
      var images: [String] = []
      var videos: [[String: Any]] = []
      if startIdx < endIdx {
        for msg in msgs[startIdx..<endIdx] {
          if let c = msg["content"] as? String {
            let t = c.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { textParts.append(t) }
          }
          if let imgs = msg["images"] as? [String] {
            for img in imgs where !img.isEmpty && !images.contains(img) {
              images.append(img)
              if images.count >= 6 { break }
            }
          }
          if let vids = msg["videos"] as? [[String: Any]] {
            for v in vids {
              videos.append(v)
              if videos.count >= 4 { break }
            }
          }
        }
      }
      let combinedText = textParts.joined(separator: "\n")
      return [
        "ok": true,
        "accountId": id,
        "pageUrl": pageUrl,
        "matchedTurn": matchedTurn,
        "text": combinedText,
        "images": images,
        "videos": videos
      ]

    case "triggerAccountMediaDownload":
      let id = ((args.first as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let mediaUrl = ((args.count > 1 ? args[1] as? String : nil) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let suggestedName = ((args.count > 2 ? args[2] as? String : nil) ?? "muse-output").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !id.isEmpty, let entry = warmPool[id] else {
        return ["ok": false, "error": "账号容器尚未启动"]
      }
      let lower = mediaUrl.lowercased()
      guard lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("data:image/") else {
        return ["ok": false, "error": "不支持的媒体链接协议"]
      }
      let urlJson = String(data: (try? JSONSerialization.data(withJSONObject: [mediaUrl])) ?? Data("[\"\"]".utf8), encoding: .utf8) ?? "[\"\"]"
      let nameJson = String(data: (try? JSONSerialization.data(withJSONObject: [suggestedName.isEmpty ? "muse-output" : suggestedName])) ?? Data("[\"muse-output\"]".utf8), encoding: .utf8) ?? "[\"muse-output\"]"
      let js = """
      (() => {
        try {
          const url = (\(urlJson))[0];
          const name = (\(nameJson))[0];
          if (!url) return JSON.stringify({ ok: false, error: 'empty url' });
          const a = document.createElement('a');
          a.href = url;
          a.download = name;
          a.rel = 'noopener';
          a.style.display = 'none';
          document.body.appendChild(a);
          a.click();
          setTimeout(() => a.remove(), 1200);
          return JSON.stringify({ ok: true });
        } catch (err) {
          return JSON.stringify({ ok: false, error: String(err && (err.message || err)) });
        }
      })();
      """
      let raw = (try? await entry.webView.evaluateJavaScript(js)) as? String ?? "{\"ok\":false,\"error\":\"触发下载失败\"}"
      return (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) ?? ["ok": false]

    case "getMcpGatewayStatus":
      return mcpGateway.status()

    case "updateMcpGatewayConfig":
      let p = (args.first as? [String: Any]) ?? [:]
      let enabled = (p["enabled"] as? Bool) ?? store.mcpGatewayEnabled
      let port = (p["port"] as? Int) ?? store.mcpGatewayPort
      store.mcpGatewayEnabled = enabled
      if (1024...65535).contains(port) { store.mcpGatewayPort = port }
      if store.mcpGatewayToken.trimmingCharacters(in: .whitespacesAndNewlines).count < 12 {
        store.mcpGatewayToken = mcpGateway.currentToken()
      }
      if mcpGateway.onToolCall == nil {
        mcpGateway.onToolCall = { [weak self] name, toolArgs in
          guard let self else { return ["ok": false, "error": "app unavailable"] }
          return await self.handleMcpGatewayToolCall(name: name, arguments: toolArgs)
        }
      }
      mcpGateway.configure(enabled: store.mcpGatewayEnabled, port: store.mcpGatewayPort, token: store.mcpGatewayToken)
      _ = persistAndEmit()
      try? await Task.sleep(nanoseconds: 120_000_000)
      return mcpGateway.status()

    case "rotateMcpGatewayToken":
      let nextTok = mcpGateway.rotateToken()
      store.mcpGatewayToken = nextTok
      _ = persistAndEmit()
      return mcpGateway.status()

    case "warmupAccounts":
      let ids = args.first as? [String]
      return await warmupAccountContainers(requestedIds: ids)

    case "detectMuseLink":
      return await detectMuseLinkStatus()

    case "captureScreenRegion":
      return await captureScreenRegionToDataUrl()

    case "pickLocalBridgeDir":
      let panel = NSOpenPanel()
      panel.canChooseFiles = false
      panel.canChooseDirectories = true
      panel.allowsMultipleSelection = false
      panel.prompt = "授权该目录"
      panel.message = "选择允许 Muse 本机电脑桥接访问的白名单目录"
      let resp = panel.runModal()
      if resp == .OK, let url = panel.url {
        return ["path": url.path]
      }
      return ["path": NSNull()]

    case "executeLocalBridgeTool":
      let toolName = ((args.first as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let toolArgs = (args.count > 1 ? args[1] as? [String: Any] : nil) ?? [:]
      return await LocalBridgeService.execute(tool: toolName, args: toolArgs, config: store.settings.localBridge)

    case "exportActiveConversation":
      if let expPl = store.plugins.first(where: { $0.id == "builtin-conversation-exporter" }), !expPl.enabled {
        throw AppError("请先在「技能插件」中启用「Muse 对话导出 Markdown」插件")
      }
      guard let id = activeAccountId, let entry = warmPool[id] else { throw AppError("请先打开一个 Muse 账号") }
      var raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayReadChatJs)) as? String ?? "{}"
      var obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
      var msgs = (obj["messages"] as? [[String: Any]]) ?? []
      if msgs.isEmpty {
        raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.exportConversationJs)) as? String ?? "{}"
        obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
        msgs = (obj["messages"] as? [[String: Any]]) ?? []
      }
      guard !msgs.isEmpty else {
        throw AppError("当前页面没有可导出的对话内容")
      }
      let accName = store.accounts.first(where: { $0.id == id })?.alias ?? "Muse"
      var lines = ["# \((obj["title"] as? String) ?? "Muse Conversation")", "", "- 账号：\(accName)", "- 页面：\((obj["url"] as? String) ?? "https://muse.ai/")", "", "---", ""]
      for m in msgs {
        lines.append("### \((m["role"] as? String ?? "MESSAGE").uppercased())")
        lines.append("")
        lines.append((m["content"] as? String) ?? "")
        lines.append("")
      }
      let panel = NSSavePanel()
      panel.nameFieldStringValue = "muse-chat.md"
      panel.allowedContentTypes = [.plainText]
      if panel.runModal() == .OK, let url = panel.url {
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        notice = "已导出 \(msgs.count) 段对话至 \(url.lastPathComponent)"
        emitSnapshot()
        return ["savedPath": url.path, "messageCount": msgs.count]
      }
      return ["messageCount": msgs.count]

    // MARK: Group Chat
    case "selectGroupChat":
      activeSection = "groups"
      if let gid = args.first as? String, store.groupChats.contains(where: { $0.id == gid }) { activeGroupId = gid }
      else { activeGroupId = store.groupChats.first?.id }
      layoutWebViews()
      let snap = makeSnapshot()
      emitSnapshot(snap)
      return try toJsonObj(snap)

    case "createGroupChat":
      let name = ((args.first as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { throw AppError("群聊名称不能为空") }
      let members = try decodeArg(args.count > 1 ? args[1] : nil, as: [MemberKey].self)
      guard !members.isEmpty else { throw AppError("请至少选择 1 位群成员") }
      let gid = UUID().uuidString.lowercased()
      store.groupChats.append(GroupChatRecord(
        id: gid, name: String(name.prefix(32)), members: members, createdAtMs: nowMs(),
        messages: [], sharedContext: "", sharedSkills: [], memberRoles: [],
        workflowMode: "commander", maxRelayHops: 2, threadBindings: []
      ))
      activeGroupId = gid
      activeSection = "groups"
      layoutWebViews()
      return try toJsonObj(persistAndEmit())

    case "updateGroupChat":
      guard let gid = args.first as? String, args.count >= 3, let idx = store.groupChats.firstIndex(where: { $0.id == gid }) else { throw AppError("群聊不存在或参数缺失") }
      let name = ((args[1] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let members = try decodeArg(args[2], as: [MemberKey].self)
      guard !name.isEmpty, !members.isEmpty else { throw AppError("名称与成员均不能为空") }
      let oldMembers = Set(store.groupChats[idx].members)
      let removedMembers = oldMembers.subtracting(Set(members))
      var pendingRevokeEvals: [(WarmMuseView, String)] = []
      if !removedMembers.isEmpty {
        for m in store.groupChats[idx].messages where m.role == "assistant" && (m.status == "queued" || m.status == "sending" || m.status == "streaming") {
          guard let sender = m.sender, removedMembers.contains(sender), sender.kind == "muse",
                let entry = groupTurnView(forAccountId: sender.id),
                let stopJs = targetedGroupStopJs(groupId: gid, messageId: m.id, accountId: sender.id, entry: entry, experimentalAction: .none) else { continue }
          pendingRevokeEvals.append((entry, stopJs))
        }
      }
      store.groupChats[idx].name = String(name.prefix(32))
      store.groupChats[idx].members = members
      if !removedMembers.isEmpty {
        for rm in removedMembers {
          groupMemberEpochs["\(gid)|\(rm.keyId)", default: 0] += 1
          if stickyChannelAccount["\(gid):\(rm.kind)"] == rm {
            stickyChannelAccount.removeValue(forKey: "\(gid):\(rm.kind)")
          }
        }
        let retired = GroupSession.retireMemberTurns(
          for: removedMembers,
          inGroupId: gid,
          reason: "成员已移出当前群聊，已终止本轮调度",
          in: &store.groupChats,
          generations: &messageTurnGen
        )
        for ref in retired { activeGroupJobByMsg.removeValue(forKey: ref.messageId) }
      }
      let updatedSnap = persistAndEmit()
      for (entry, stopJs) in pendingRevokeEvals {
        entry.webView.evaluateJavaScript(stopJs, completionHandler: nil)
      }
      return try toJsonObj(updatedSnap)

    case "deleteGroupChat":
      guard let gid = args.first as? String, let idx = store.groupChats.firstIndex(where: { $0.id == gid }) else { throw AppError("群聊不存在") }
      let hadActiveGroupTurn = store.groupChats[idx].messages.contains {
        $0.role == "assistant" && $0.sender?.kind == "muse" && ($0.status == "sending" || $0.status == "streaming")
      }
      cancelGroupTasksOnly(groupId: gid)
      if POC_GROUP_WEBVIEW_ENABLED && hadActiveGroupTurn {
        notice = "群聊已删除并停止本地采集；未触发远端停止，远端旁聊可能仍在生成"
      }
      for m in store.groupChats[idx].messages {
        messageTurnGen.removeValue(forKey: m.id)
        activeGroupJobByMsg.removeValue(forKey: m.id)
      }
      groupMemberEpochs = groupMemberEpochs.filter { !$0.key.hasPrefix("\(gid)|") }
      pendingTurnLedger.retireGroup(gid)
      store.groupChats.remove(at: idx)
      if activeGroupId == gid { activeGroupId = store.groupChats.first?.id }
      return try toJsonObj(persistAndEmit())

    case "updateGroupKnowledge":
      let p = (args.first as? [String: Any]) ?? [:]
      guard let gid = p["groupId"] as? String, let idx = store.groupChats.firstIndex(where: { $0.id == gid }) else { throw AppError("群聊不存在") }
      store.groupChats[idx].sharedContext = String(((p["sharedContext"] as? String) ?? "").prefix(8000))
      if let skRaw = p["sharedSkills"] { store.groupChats[idx].sharedSkills = try decodeArg(skRaw, as: [GroupSharedSkill].self) }
      if let rlRaw = p["memberRoles"] { store.groupChats[idx].memberRoles = try decodeArg(rlRaw, as: [GroupMemberRole].self) }
      groupContextSynced = groupContextSynced.filter { !$0.key.hasPrefix("\(gid)|") }
      return try toJsonObj(persistAndEmit())

    case "appendGroupSharedContext":
      guard let gid = args.first as? String, let idx = store.groupChats.firstIndex(where: { $0.id == gid }) else { throw AppError("群聊不存在") }
      let snippet = ((args.count > 1 ? args[1] as? String : nil) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !snippet.isEmpty else { throw AppError("沉淀内容不能为空") }
      let prev = store.groupChats[idx].sharedContext.trimmingCharacters(in: .whitespacesAndNewlines)
      store.groupChats[idx].sharedContext = String((prev.isEmpty ? snippet : "\(prev)\n\n\(snippet)").suffix(8000))
      groupContextSynced = groupContextSynced.filter { !$0.key.hasPrefix("\(gid)|") }
      notice = "已沉淀到共享上下文"
      return try toJsonObj(persistAndEmit())

    case "pinLatestRoundConclusion":
      guard let gid = args.first as? String, let g = store.groupChats.first(where: { $0.id == gid }) else { throw AppError("群聊不存在") }
      guard let sum = summarizeLatestRound(g) else { throw AppError("最近一轮暂无已完成回复可沉淀") }
      return try await dispatch(method: "appendGroupSharedContext", args: [gid, sum])

    case "updateGroupWorkflow":
      guard let gid = args.first as? String, let idx = store.groupChats.firstIndex(where: { $0.id == gid }) else { throw AppError("群聊不存在") }
      let rawMode = (args.count > 1 ? args[1] as? String : nil) ?? "parallel"
      let validModes = Set(["parallel", "review", "a2a_relay", "commander"])
      store.groupChats[idx].workflowMode = validModes.contains(rawMode) ? rawMode : "parallel"
      store.groupChats[idx].maxRelayHops = max(1, min(3, (args.count > 2 ? args[2] as? Int : nil) ?? 2))
      return try toJsonObj(persistAndEmit())

    case "startGroupNewTopic":
      guard let gid = args.first as? String, let idx = store.groupChats.firstIndex(where: { $0.id == gid }) else { throw AppError("群聊不存在") }
      let keep = (args.count > 1 ? args[1] as? Bool : nil) ?? true
      let hadActiveGroupTurn = store.groupChats[idx].messages.contains {
        $0.role == "assistant" && $0.sender?.kind == "muse" && ($0.status == "sending" || $0.status == "streaming")
      }
      cancelGroupTasksOnly(groupId: gid)
      for m in store.groupChats[idx].messages {
        messageTurnGen.removeValue(forKey: m.id)
        activeGroupJobByMsg.removeValue(forKey: m.id)
      }
      _ = pendingTurnLedger.advanceTopicEpoch(forGroup: gid)
      store.groupChats[idx].messages = []
      store.groupChats[idx].threadBindings = []
      if !keep { store.groupChats[idx].sharedContext = "" }
      groupContextSynced = groupContextSynced.filter { !$0.key.hasPrefix("\(gid)|") }
      notice = POC_GROUP_WEBVIEW_ENABLED && hadActiveGroupTurn
        ? "已开启新话题并停止本地采集；未触发远端停止，远端旁聊可能仍在生成"
        : (keep ? "已开启新话题（保留共享上下文）" : "已开启新话题")
      return try toJsonObj(persistAndEmit())

    case "sendGroupMessage":
      let p = (args.first as? [String: Any]) ?? [:]
      guard let gid = p["groupId"] as? String else { throw AppError("缺少群聊 ID") }
      let content = ((p["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let targets = p["targetMembers"] != nil ? (try? decodeArg(p["targetMembers"], as: [MemberKey].self)) : nil
      let channels = p["autoChannels"] as? [String]
      let rawAttachments = p["attachments"] != nil ? (try? decodeArg(p["attachments"], as: [GroupChatAttachment].self)) : nil
      let quote = p["quote"] != nil ? (try? decodeArg(p["quote"], as: GroupQuoteRef.self)) : nil
      let discussionRounds = (p["discussionRounds"] as? NSNumber)?.intValue ?? 1
      if let rawCds = p["cooldownAccountIds"] as? [Any] {
        let now = nowMs()
        let ttl: Int64 = 15 * 60 * 1000
        let incoming = Set(rawCds.compactMap { $0 as? String })
        videoCooldownUntilMs = Dictionary(uniqueKeysWithValues: incoming.map { ($0, now + ttl) })
      }
      return try toJsonObj(try await sendGroupMessage(
        groupId: gid,
        content: content,
        targetMembers: targets,
        autoChannels: channels,
        attachments: rawAttachments,
        quote: quote,
        discussionRounds: discussionRounds
      ))

    case "stopGroupGeneration":
      guard let gid = args.first as? String else { throw AppError("缺少群聊 ID") }
      return try toJsonObj(stopGroupGeneration(groupId: gid))

    case "saveGroupShareImage":
      guard let dataUrl = args.first as? String else { throw AppError("缺少图片数据") }
      let suggestedRaw = (args.count > 1 ? args[1] as? String : nil) ?? "muse-group-share.png"
      return try saveGroupShareImage(dataUrl: dataUrl, suggestedName: suggestedRaw)

    case "saveGroupMarkdown":
      guard let mdContent = args.first as? String else { throw AppError("缺少 Markdown 内容") }
      let suggestedRaw = (args.count > 1 ? args[1] as? String : nil) ?? "muse-group-chat.md"
      return try saveGroupMarkdown(content: mdContent, suggestedName: suggestedRaw)

    case "retryGroupMessage":
      guard let gid = args.first as? String, args.count > 1, let mid = args[1] as? String else { throw AppError("缺少参数") }
      return try toJsonObj(try await retryGroupMessage(groupId: gid, messageId: mid))

    case "skipGroupMessage":
      guard let gid = args.first as? String, args.count > 1, let mid = args[1] as? String else { throw AppError("缺少参数") }
      return try toJsonObj(try skipGroupMessage(groupId: gid, messageId: mid))

    case "rerouteGroupMessage":
      guard let gid = args.first as? String, args.count > 2, let mid = args[1] as? String, let targetAccId = args[2] as? String else { throw AppError("缺少参数") }
      return try toJsonObj(try await rerouteGroupMessage(groupId: gid, messageId: mid, targetAccountId: targetAccId))

    // MARK: External Agents
    case "upsertExternalAgent":
      let p = (args.first as? [String: Any]) ?? [:]
      let kind = (p["kind"] as? String) ?? "openai_api"
      let name = ((p["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { throw AppError("外部成员名称不能为空") }
      let id = (p["id"] as? String) ?? UUID().uuidString.lowercased()
      let rec: ExternalAgentRecord
      if kind == "openai_api" {
        let baseUrl = ((p["baseUrl"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let model = ((p["model"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !baseUrl.isEmpty, !model.isEmpty else { throw AppError("Base URL 和 Model 不能为空") }
        rec = ExternalAgentRecord(id: id, kind: kind, name: name, baseUrl: baseUrl, apiKey: (p["apiKey"] as? String) ?? "", model: model, command: "", args: [], workdir: nil, createdAtMs: nowMs())
      } else {
        let cmd = ((p["command"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { throw AppError("CLI 命令不能为空") }
        rec = ExternalAgentRecord(id: id, kind: kind, name: name, baseUrl: "", apiKey: "", model: "", command: cmd, args: (p["args"] as? [String]) ?? [], workdir: p["workdir"] as? String, createdAtMs: nowMs())
      }
      if let idx = store.externalAgents.firstIndex(where: { $0.id == id }) { store.externalAgents[idx] = rec }
      else { store.externalAgents.append(rec) }
      return try toJsonObj(persistAndEmit())

    case "deleteExternalAgent":
      guard let id = args.first as? String, let idx = store.externalAgents.firstIndex(where: { $0.id == id }) else { throw AppError("外部成员不存在") }
      _ = store.externalAgents.remove(at: idx)
      externalAgentGenerations[id, default: 0] += 1
      let extKeys: Set<MemberKey> = [MemberKey(kind: "api", id: id), MemberKey(kind: "cli", id: id)]
      for i in store.groupChats.indices {
        let gid = store.groupChats[i].id
        for ek in extKeys where store.groupChats[i].members.contains(ek) {
          groupMemberEpochs["\(gid)|\(ek.keyId)", default: 0] += 1
        }
        store.groupChats[i].members.removeAll { extKeys.contains($0) }
        store.groupChats[i].memberRoles.removeAll { extKeys.contains($0.member) }
      }
      stickyChannelAccount = stickyChannelAccount.filter { !extKeys.contains($0.value) }
      _ = GroupSession.retireMemberTurns(
        for: extKeys,
        inGroupId: nil,
        reason: "外部成员已删除，已停止本轮输出",
        in: &store.groupChats,
        generations: &messageTurnGen
      )
      return try toJsonObj(persistAndEmit())

    // MARK: Muse Code Providers
    case "getMuseCodeStatus":
      let status = MuseCodeManager.readStatus(
        providers: store.museCodeProviders,
        savedActiveId: store.activeMuseCodeProviderId,
        proxyStatus: museCodeProxy.status()
      )
      return try toJsonObj(status)

    case "upsertMuseCodeProvider":
      let p = (args.first as? [String: Any]) ?? [:]
      let name = ((p["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let baseUrl = MuseCodeManager.normalizeBaseUrl((p["baseUrl"] as? String) ?? "")
      guard !name.isEmpty else { throw AppError("供应商名称不能为空") }
      guard !baseUrl.isEmpty else { throw AppError("Base URL 不能为空") }
      let id = ((p["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? UUID().uuidString.lowercased()
        : (p["id"] as! String)
      let preset = (p["preset"] as? String) ?? "custom"
      let apiKey = (p["apiKey"] as? String) ?? ""
      let model = ((p["model"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let authMode = ((p["authMode"] as? String) == "none") ? "none" : "bearer"
      let latency = p["lastLatencyMs"] as? Int
      let models = (p["availableModels"] as? [String]) ?? []
      let existing = store.museCodeProviders.first(where: { $0.id == id })
      let rec = MuseCodeProviderRecord(
        id: id,
        name: String(name.prefix(48)),
        preset: preset,
        baseUrl: baseUrl,
        apiKey: apiKey,
        model: model,
        authMode: authMode,
        lastLatencyMs: latency ?? existing?.lastLatencyMs,
        availableModels: models.isEmpty ? (existing?.availableModels ?? []) : models,
        updatedAtMs: nowMs()
      )
      if let idx = store.museCodeProviders.firstIndex(where: { $0.id == id }) {
        store.museCodeProviders[idx] = rec
      } else {
        store.museCodeProviders.append(rec)
      }
      if store.activeMuseCodeProviderId == id {
        museCodeProxy.setActiveProvider(rec)
        let proxyUrl = store.museCodeProxyEnabled ? museCodeProxy.status().baseUrl : nil
        try? MuseCodeManager.applyProvider(rec, proxyBaseUrl: proxyUrl)
      }
      return try toJsonObj(persistAndEmit())

    case "deleteMuseCodeProvider":
      guard let id = args.first as? String,
            let idx = store.museCodeProviders.firstIndex(where: { $0.id == id }) else {
        throw AppError("供应商不存在")
      }
      store.museCodeProviders.remove(at: idx)
      if store.activeMuseCodeProviderId == id {
        store.activeMuseCodeProviderId = "official"
        museCodeProxy.setActiveProvider(nil)
        try? MuseCodeManager.applyProvider(nil)
      }
      return try toJsonObj(persistAndEmit())

    case "applyMuseCodeProvider":
      let id = ((args.first as? String) ?? "official").trimmingCharacters(in: .whitespacesAndNewlines)
      if id.isEmpty || id == "official" {
        try MuseCodeManager.applyProvider(nil)
        store.activeMuseCodeProviderId = "official"
        museCodeProxy.setActiveProvider(nil)
        notice = "已切回 Muse Code 官方默认模式"
      } else {
        guard let rec = store.museCodeProviders.first(where: { $0.id == id }) else {
          throw AppError("供应商不存在")
        }
        museCodeProxy.setActiveProvider(rec)
        if store.museCodeProxyEnabled {
          museCodeProxy.configure(enabled: true, port: store.museCodeProxyPort, activeProvider: rec)
          try MuseCodeManager.applyProvider(rec, proxyBaseUrl: museCodeProxy.status().baseUrl)
          notice = "Muse Code 已通过本机回环热切到 \(rec.name)（Key 不落盘 + 精确用量统计）"
        } else {
          try MuseCodeManager.applyProvider(rec, proxyBaseUrl: nil)
          notice = "Muse Code 已直连切换到 \(rec.name)"
        }
        store.activeMuseCodeProviderId = rec.id
      }
      return try toJsonObj(persistAndEmit())

    case "setMuseCodeProxyConfig":
      let p = (args.first as? [String: Any]) ?? [:]
      let enabled = (p["enabled"] as? Bool) ?? store.museCodeProxyEnabled
      let port = (p["port"] as? Int) ?? store.museCodeProxyPort
      store.museCodeProxyEnabled = enabled
      if (1024...65535).contains(port) { store.museCodeProxyPort = port }
      let activeRec = store.museCodeProviders.first(where: { $0.id == store.activeMuseCodeProviderId })
      museCodeProxy.configure(enabled: store.museCodeProxyEnabled, port: store.museCodeProxyPort, activeProvider: activeRec)
      if let activeRec {
        let proxyUrl = store.museCodeProxyEnabled ? museCodeProxy.status().baseUrl : nil
        try? MuseCodeManager.applyProvider(activeRec, proxyBaseUrl: proxyUrl)
      }
      notice = store.museCodeProxyEnabled
        ? "已开启 Muse Code 本机回环转发（127.0.0.1:\(store.museCodeProxyPort)）"
        : "已关闭本机回环转发，切回直连配置模式"
      return try toJsonObj(persistAndEmit())

    case "resetUsageStats":
      let scope = (args.first as? String) ?? "all"
      usageTracker.reset(scope: scope)
      notice = scope == "muse" ? "已清空 Muse 账号统计" : scope == "byok" ? "已清空站外 BYOK 统计" : "已清空全部用量统计"
      return try toJsonObj(persistAndEmit())

    case "testMuseCodeProvider":
      let p = (args.first as? [String: Any]) ?? [:]
      let baseUrl = (p["baseUrl"] as? String) ?? ""
      let apiKey = (p["apiKey"] as? String) ?? ""
      let authMode = ((p["authMode"] as? String) == "none") ? "none" : "bearer"
      let res = await MuseCodeManager.testProvider(baseUrl: baseUrl, apiKey: apiKey, authMode: authMode)
      if let pid = p["id"] as? String,
         let idx = store.museCodeProviders.firstIndex(where: { $0.id == pid }) {
        if res.ok {
          store.museCodeProviders[idx].lastLatencyMs = res.latencyMs
          if !res.models.isEmpty {
            store.museCodeProviders[idx].availableModels = res.models
          }
          store.museCodeProviders[idx].updatedAtMs = nowMs()
          _ = persistAndEmit()
        }
      }
      return try toJsonObj(res)

    case "restoreMuseCodeBackup":
      try MuseCodeManager.restoreBackup()
      store.activeMuseCodeProviderId = nil
      notice = "已从自动备份恢复 Muse Code 原始 settings.json"
      return try toJsonObj(persistAndEmit())

    case "openMuseCodeSettingsFile":
      let (ok, path) = MuseCodeManager.openSettingsFile()
      return ["ok": ok, "path": path]

    // MARK: Skills & Plugins
    case "upsertSkill":
      let p = (args.first as? [String: Any]) ?? [:]
      let name = ((p["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let content = ((p["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty, !content.isEmpty else { throw AppError("技能名称与内容均不能为空") }
      let slug = slugifySkillName(((p["slug"] as? String) ?? "").isEmpty ? name : (p["slug"] as! String))
      if let eid = p["id"] as? String, let idx = store.skills.firstIndex(where: { $0.id == eid }) {
        store.skills[idx].name = String(name.prefix(48))
        store.skills[idx].slug = slug
        store.skills[idx].description = String(((p["description"] as? String) ?? "").prefix(160))
        store.skills[idx].category = String(((p["category"] as? String) ?? "自定义").prefix(24))
        store.skills[idx].scope = (p["scope"] as? String) ?? store.skills[idx].scope
        store.skills[idx].content = String(content.prefix(6000))
        store.skills[idx].updatedAtMs = nowMs()
      } else {
        store.skills.insert(SkillRecord(
          id: UUID().uuidString.lowercased(), name: String(name.prefix(48)), slug: slug,
          description: String(((p["description"] as? String) ?? "").prefix(160)),
          category: String(((p["category"] as? String) ?? "自定义").prefix(24)),
          content: String(content.prefix(6000)), enabled: (p["enabled"] as? Bool) ?? true,
          scope: (p["scope"] as? String) ?? "global", sourcePath: nil, pluginId: nil, updatedAtMs: nowMs()
        ), at: 0)
      }
      await syncPluginsToAllViews()
      return try toJsonObj(persistAndEmit())

    case "toggleSkill":
      guard let id = args.first as? String, let idx = store.skills.firstIndex(where: { $0.id == id }) else { throw AppError("技能不存在") }
      store.skills[idx].enabled = (args.count > 1 ? args[1] as? Bool : nil) ?? true
      await syncPluginsToAllViews()
      return try toJsonObj(persistAndEmit())

    case "deleteSkill":
      guard let id = args.first as? String else { throw AppError("技能不存在") }
      store.skills.removeAll { $0.id == id }
      await syncPluginsToAllViews()
      return try toJsonObj(persistAndEmit())

    case "importSkillMarkdownFiles":
      let panel = NSOpenPanel()
      panel.allowsMultipleSelection = true
      panel.canChooseFiles = true
      panel.allowedContentTypes = [.plainText]
      var imported = 0
      if panel.runModal() == .OK {
        for url in panel.urls {
          if let raw = try? String(contentsOf: url, encoding: .utf8),
             let rec = try? parseSkillMarkdown(raw, fallbackName: url.deletingPathExtension().lastPathComponent, sourcePath: url.path) {
            if let idx = store.skills.firstIndex(where: { $0.slug == rec.slug }) { store.skills[idx] = rec }
            else { store.skills.insert(rec, at: 0) }
            imported += 1
          }
        }
        await syncPluginsToAllViews()
        notice = "已导入 \(imported) 个 SKILL.md"
      }
      return ["snapshot": try toJsonObj(persistAndEmit()), "imported": imported]

    case "scanLocalSkillsFolder":
      var targetUrl: URL? = nil
      if let p = args.first as? String, !p.isEmpty { targetUrl = URL(fileURLWithPath: p) }
      else {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK { targetUrl = panel.url }
      }
      guard let dir = targetUrl else { return ["snapshot": try toJsonObj(makeSnapshot()), "imported": 0, "dirPath": NSNull()] }
      let found = scanLocalSkillsDirectory(dir)
      for rec in found {
        if let idx = store.skills.firstIndex(where: { $0.slug == rec.slug }) { store.skills[idx] = rec }
        else { store.skills.insert(rec, at: 0) }
      }
      store.settings.skillsWatchDir = dir.path
      await syncPluginsToAllViews()
      notice = found.isEmpty ? "目录中未发现 .md / SKILL.md" : "从 \(dir.lastPathComponent) 扫描导入 \(found.count) 个 Skill"
      return ["snapshot": try toJsonObj(persistAndEmit()), "imported": found.count, "dirPath": dir.path]

    case "exportSkillMarkdown":
      guard let id = args.first as? String, let sk = store.skills.first(where: { $0.id == id }) else { throw AppError("技能不存在") }
      let panel = NSSavePanel()
      panel.nameFieldStringValue = "\(sk.slug)-SKILL.md"
      if panel.runModal() == .OK, let url = panel.url {
        try serializeSkillMarkdown(sk).write(to: url, atomically: true, encoding: .utf8)
        notice = "已导出 \(url.lastPathComponent)"
        emitSnapshot()
        return ["savedPath": url.path]
      }
      return ["savedPath": NSNull()]

    case "attachSkillToGroup":
      guard let sid = args.first as? String, args.count > 1, let gid = args[1] as? String,
            let sk = store.skills.first(where: { $0.id == sid }),
            let idx = store.groupChats.firstIndex(where: { $0.id == gid }) else { throw AppError("技能或群聊不存在") }
      if let sIdx = store.groupChats[idx].sharedSkills.firstIndex(where: { $0.name == sk.name }) {
        store.groupChats[idx].sharedSkills[sIdx].content = sk.content
        store.groupChats[idx].sharedSkills[sIdx].enabled = true
      } else {
        store.groupChats[idx].sharedSkills.append(GroupSharedSkill(id: UUID().uuidString.lowercased(), name: sk.name, description: sk.description, content: sk.content, enabled: true, globalSkillId: sk.id))
      }
      notice = "已将「\(sk.name)」挂载到群聊「\(store.groupChats[idx].name)」"
      return try toJsonObj(persistAndEmit())

    case "togglePlugin":
      guard let pid = args.first as? String, let idx = store.plugins.firstIndex(where: { $0.id == pid }) else { throw AppError("插件不存在") }
      let enabled = (args.count > 1 ? args[1] as? Bool : nil) ?? true
      store.plugins[idx].enabled = enabled
      if pid == "builtin-auto-approve" { store.settings.autoApprove = enabled }
      if pid == "builtin-quota-keepalive" { restartSilentSyncTimer() }
      for i in store.skills.indices where store.skills[i].pluginId == pid { store.skills[i].enabled = enabled }
      await syncPluginsToAllViews()
      return try toJsonObj(persistAndEmit())

    case "updatePluginConfig":
      guard let pid = args.first as? String, let idx = store.plugins.firstIndex(where: { $0.id == pid }) else { throw AppError("插件不存在") }
      if args.count > 1, let cfgRaw = args[1] as? [String: Any] {
        for (k, v) in cfgRaw {
          if let b = v as? Bool { store.plugins[idx].config[k] = .bool(b) }
          else if let i = v as? Int { store.plugins[idx].config[k] = .int(i) }
          else if let d = v as? Double { store.plugins[idx].config[k] = .double(d) }
          else if let s = v as? String { store.plugins[idx].config[k] = .string(s) }
        }
      }
      if args.count > 2, let css = args[2] as? String { store.plugins[idx].customCss = css }
      if pid == "builtin-quota-keepalive" {
        if let iv = store.plugins[idx].config["intervalMins"]?.intValue {
          store.settings.silentSyncIntervalMins = max(0, min(120, iv))
          restartSilentSyncTimer()
        }
        if let iso = store.plugins[idx].config["isolateSameProxy"]?.boolValue {
          let prev = store.settings.isolateSameProxyKeepAlive
          store.settings.isolateSameProxyKeepAlive = iso
          if iso && !prev, let activeId = activeAccountId, let activeAcc = store.accounts.first(where: { $0.id == activeId }) {
            releaseSameProxyPeers(for: activeAcc)
          } else if !iso && prev {
            Task { @MainActor [weak self] in
              guard let self, !self.isQuitting else { return }
              await self.prewarmEligibleColdAccounts()
            }
          }
        }
      }
      await syncPluginsToAllViews()
      notice = "已保存插件「\(store.plugins[idx].name)」配置"
      return try toJsonObj(persistAndEmit())

    case "installCustomPlugin":
      let raw = (args.first as? String) ?? ""
      let pl = try validateCustomPluginManifest(raw)
      if let idx = store.plugins.firstIndex(where: { $0.id == pl.id }) { store.plugins[idx] = pl }
      else { store.plugins.append(pl) }
      if let bundled = pl.bundledSkills {
        store.skills.removeAll { $0.pluginId == pl.id }
        for bs in bundled {
          store.skills.insert(SkillRecord(
            id: UUID().uuidString.lowercased(), name: bs.name, slug: bs.slug ?? slugifySkillName(bs.name),
            description: bs.description, category: bs.category ?? pl.name, content: bs.content,
            enabled: pl.enabled, scope: "global", sourcePath: nil, pluginId: pl.id, updatedAtMs: nowMs()
          ), at: 0)
        }
      }
      await syncPluginsToAllViews()
      notice = "已安装插件「\(pl.name) v\(pl.version)」"
      return try toJsonObj(persistAndEmit())

    case "importPluginJsonFile":
      let panel = NSOpenPanel()
      panel.allowedContentTypes = [.json]
      if panel.runModal() == .OK, let url = panel.url, let raw = try? String(contentsOf: url, encoding: .utf8) {
        let pl = try validateCustomPluginManifest(raw)
        let snap = try await dispatch(method: "installCustomPlugin", args: [raw])
        return ["snapshot": snap, "pluginName": pl.name]
      }
      return ["snapshot": try toJsonObj(makeSnapshot()), "pluginName": NSNull()]

    case "exportPluginJson":
      guard let pid = args.first as? String, let pl = store.plugins.first(where: { $0.id == pid }) else { throw AppError("插件不存在") }
      let panel = NSSavePanel()
      panel.nameFieldStringValue = "\(pl.id).muse-plugin.json"
      if panel.runModal() == .OK, let url = panel.url {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
        try enc.encode(pl).write(to: url)
        notice = "已导出插件「\(pl.name)」"
        emitSnapshot()
        return ["savedPath": url.path]
      }
      return ["savedPath": NSNull()]

    case "deletePlugin":
      guard let pid = args.first as? String, let idx = store.plugins.firstIndex(where: { $0.id == pid }) else { throw AppError("插件不存在") }
      if store.plugins[idx].builtin { throw AppError("内置插件不支持删除") }
      let name = store.plugins.remove(at: idx).name
      store.skills.removeAll { $0.pluginId == pid }
      await syncPluginsToAllViews()
      notice = "已卸载插件「\(name)」"
      return try toJsonObj(persistAndEmit())

    case "runPluginWebhook":
      guard let pid = args.first as? String, args.count > 1, let wid = args[1] as? String,
            let pl = store.plugins.first(where: { $0.id == pid && $0.enabled }),
            let action = pl.webhooks?.first(where: { $0.id == wid }) else { throw AppError("Webhook 动作不可用") }
      let input = (args.count > 2 ? args[2] as? String : nil) ?? ""
      let accName = store.accounts.first(where: { $0.id == activeAccountId })?.alias ?? ""
      let curUrl = activeAccountId.flatMap { warmPool[$0]?.webView.url?.absoluteString } ?? "https://muse.ai/"
      let out = try await executePluginWebhook(action: action, input: input, account: accName, url: curUrl)
      if action.insertMode == "copy" {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(out, forType: .string)
        notice = "Webhook 结果已复制"
      } else if action.insertMode == "append_composer", activeAccountId != nil {
        _ = try? await dispatch(method: "injectTextToActiveMuse", args: [out, false])
        notice = "Webhook 结果已填入 Muse 输入框"
      } else {
        notice = "Webhook「\(action.name)」执行成功"
      }
      emitSnapshot()
      return ["output": out]

    // MARK: Settings & Adapters
    case "saveSiteAdapterOverrides":
      let raw = ((args.first as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if raw.isEmpty {
        store.siteAdapterOverrides = []
      } else {
        guard let d = raw.data(using: .utf8), let arr = try? JSONDecoder().decode([SiteAdapterConfig].self, from: d) else {
          throw AppError("站点适配 JSON 格式无效，请填写 SiteAdapterConfig 数组")
        }
        store.siteAdapterOverrides = arr
      }
      notice = "已更新站点适配规则"
      return try toJsonObj(persistAndEmit())

    case "resetSiteAdapterOverrides":
      store.siteAdapterOverrides = []
      notice = "已恢复默认 Muse 站点适配规则"
      return try toJsonObj(persistAndEmit())

    case "updateSettings":
      let p = (args.first as? [String: Any]) ?? [:]
      if let t = p["theme"] as? String { store.settings.theme = t }
      if let m = p["minimizeToTray"] as? Bool { store.settings.minimizeToTray = m }
      if let g = p["globalShortcut"] as? String { store.settings.globalShortcut = g }
      if let qh = p["quickSendHotkey"] as? String {
        let trimmed = qh.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && trimmed != store.settings.quickSendHotkey {
          let prev = store.settings.quickSendHotkey
          store.settings.quickSendHotkey = trimmed
          if !registerGlobalQuickSendHotKey() {
            store.settings.quickSendHotkey = prev
            _ = registerGlobalQuickSendHotKey()
            throw NSError(domain: "MuseSwitcher", code: 409, userInfo: [NSLocalizedDescriptionKey: "全局快捷键 \(trimmed) 已被系统或其他应用占用，已恢复原绑定"])
          }
        }
      }
      if let lb = p["localBridge"] as? [String: Any] {
        if let en = lb["enabled"] as? Bool { store.settings.localBridge.enabled = en }
        if let dirs = lb["allowedDirs"] as? [String] {
          store.settings.localBridge.allowedDirs = Array(NSOrderedSet(array: dirs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })) as? [String] ?? []
        }
        if let ar = lb["autoApproveReads"] as? Bool { store.settings.localBridge.autoApproveReads = ar }
        if let sh = lb["allowShell"] as? Bool { store.settings.localBridge.allowShell = sh }
      }
      if let a = p["autoApprove"] as? Bool {
        store.settings.autoApprove = a
        if let i = store.plugins.firstIndex(where: { $0.id == "builtin-auto-approve" }) { store.plugins[i].enabled = a }
      }
      var warmLimitChanged = false
      if let lim = p["sameProxyWarmLimit"] as? Int {
        let clamped = max(1, min(MAX_WARM_VIEWS, lim))
        if store.settings.sameProxyWarmLimit != clamped {
          store.settings.sameProxyWarmLimit = clamped
          store.settings.isolateSameProxyKeepAlive = (clamped <= 1)
          warmLimitChanged = true
        }
      } else if let iso = p["isolateSameProxyKeepAlive"] as? Bool {
        if store.settings.isolateSameProxyKeepAlive != iso {
          store.settings.isolateSameProxyKeepAlive = iso
          store.settings.sameProxyWarmLimit = iso ? 1 : max(2, store.settings.sameProxyWarmLimit)
          warmLimitChanged = true
        }
      }
      if warmLimitChanged {
        if let kIdx = store.plugins.firstIndex(where: { $0.id == "builtin-quota-keepalive" }) {
          store.plugins[kIdx].config["isolateSameProxy"] = .bool(store.settings.isolateSameProxyKeepAlive)
        }
        // Enforce new cap across all warm proxy groups
        for acc in store.accounts where warmPool[acc.id] != nil {
          releaseSameProxyPeers(for: acc, reservingNewSlot: false)
        }
        if effectiveSameProxyWarmLimit() > 1 {
          Task { @MainActor [weak self] in
            guard let self, !self.isQuitting else { return }
            await self.prewarmEligibleColdAccounts()
          }
        }
      }
      if let pbg = p["pauseBackgroundConnections"] as? Bool {
        store.settings.pauseBackgroundConnections = pbg
        for (_, entry) in warmPool {
          if !pbg {
            setBackgroundSuspended(entry, false)
          } else if !entry.isForeground && entry.ready {
            scheduleBackgroundHibernate(for: entry, delaySeconds: 0.5)
          }
        }
      }
      if let dn = p["desktopNotifications"] as? Bool { store.settings.desktopNotifications = dn }
      if let iv = p["silentSyncIntervalMins"] as? Int { store.settings.silentSyncIntervalMins = max(0, min(120, iv)) }
      if let dl = p["downloadDir"] as? String {
        store.settings.downloadDir = try validateDownloadDir(dl)
      }
      if let acu = p["autoCheckUpdates"] as? Bool { store.settings.autoCheckUpdates = acu }
      if let aw = p["autoWarmupOnStart"] as? Bool { store.settings.autoWarmupOnStart = aw }
      restartSilentSyncTimer()
      restartUpdateCheckTimer()
      await syncPluginsToAllViews()
      return try toJsonObj(persistAndEmit())

    case "checkForUpdates":
      let silent = (args.first as? Bool) ?? false
      return try toJsonObj(await performUpdateCheck(silent: silent))

    case "installUpdate":
      return try toJsonObj(try await performAutoInstallUpdate())

    // MARK: Sync & Backup
    case "exportEncryptedBackup":
      let pass = (args.first as? String) ?? ""
      let payload = await buildBackupPayload()
      let env = try encryptBackupPayload(payload, passphrase: pass)
      let panel = NSSavePanel()
      panel.nameFieldStringValue = "muse-switcher-backup.musebackup"
      if panel.runModal() == .OK, let url = panel.url {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
        try enc.encode(env).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        notice = "已加密导出 \(env.summary.accountCount) 个账号"
        emitSnapshot()
        return ["savedPath": url.path, "accountCount": env.summary.accountCount, "cookieAccountCount": env.summary.cookieAccountCount]
      }
      return ["savedPath": NSNull(), "accountCount": env.summary.accountCount, "cookieAccountCount": env.summary.cookieAccountCount]

    case "importEncryptedBackup":
      let pass = (args.first as? String) ?? ""
      let panel = NSOpenPanel()
      if panel.runModal() == .OK, let url = panel.url {
        let raw = try Data(contentsOf: url)
        let payload = try decryptBackupEnvelope(raw, passphrase: pass)
        let summary = await mergeBackupPayload(payload)
        notice = "增量导入完成：新增 \(summary.addedAccounts) 个账号、\(summary.mergedSkills) 个技能"
        let snap = persistAndEmit()
        Task { @MainActor [weak self] in
          try? await Task.sleep(nanoseconds: 1_000_000_000)
          await self?.prewarmEligibleColdAccounts()
        }
        return ["snapshot": try toJsonObj(snap), "summary": try toJsonObj(summary)]
      }
      return ["snapshot": try toJsonObj(makeSnapshot()), "summary": NSNull()]

    case "importLegacyChromeExport":
      let panel = NSOpenPanel()
      panel.allowedContentTypes = [.json]
      if panel.runModal() == .OK, let url = panel.url {
        let raw = try Data(contentsOf: url)
        let accounts = try parseLegacyChromeExtensionExport(raw)
        for item in accounts {
          let id = UUID().uuidString.lowercased()
          let exp = summarizeCookieExpiry(item.cookies)
          store.accounts.append(MuseAccountRecord(
            id: id, alias: item.alias, email: extractEmailHintFromCookies(item.cookies), displayName: nil,
            note: item.note, createdAtMs: item.savedAt, autoAlias: false, proxyUrl: nil, timezone: nil,
            avatarUrl: nil, quotaText: nil, quotaPercent: nil, quotaDetail: nil,
            authState: item.cookies.isEmpty ? "unknown" : "authenticated",
            cookieExpiresAtMs: exp.expiresAtMs, cookieSessionOnly: exp.sessionOnly, lastSyncedAtMs: nil
          ))
          if !item.cookies.isEmpty {
            if POC_GROUP_WEBVIEW_ENABLED {
              _ = groupSessions[id, default: GroupSession()].revoke(.replacement)
            }
            let n = await writeCookies(item.cookies, toAccountId: id)
            if POC_GROUP_WEBVIEW_ENABLED && n > 0 {
              groupSessions[id]?.noteLoginDataWritten()
              if warmPool[id] == nil {
                enqueueColdRecovery(accountId: id, generation: generation(id))
              }
            }
          }
        }
        if activeAccountId == nil { activeAccountId = store.accounts.first?.id }
        notice = "已从旧版 Chrome 扩展迁移 \(accounts.count) 个 Muse 账号"
        let snap = persistAndEmit()
        Task { @MainActor [weak self] in
          try? await Task.sleep(nanoseconds: 1_000_000_000)
          await self?.prewarmEligibleColdAccounts()
        }
        return ["snapshot": try toJsonObj(snap), "imported": accounts.count]
      }
      return ["snapshot": try toJsonObj(makeSnapshot()), "imported": 0]

    case "testWebDav":
      let cfg = try decodeArg(args.first, as: WebDavConfig.self)
      store.settings.webdav = cfg
      StorePersistence.saveAtomic(store, to: storeUrl)
      return try toJsonObj(try await testWebDavConnection(cfg))

    case "pushWebDav":
      let cfg = try decodeArg(args.first, as: WebDavConfig.self)
      let pass = (args.count > 1 ? args[1] as? String : nil) ?? ""
      store.settings.webdav = cfg
      StorePersistence.saveAtomic(store, to: storeUrl)
      let res = try await pushEncryptedWebDav(cfg, payload: await buildBackupPayload(), passphrase: pass)
      notice = "已加密上传 \(res.accountCount) 个账号至 WebDAV"
      emitSnapshot()
      return try toJsonObj(res)

    case "pullWebDav":
      let cfg = try decodeArg(args.first, as: WebDavConfig.self)
      let pass = (args.count > 1 ? args[1] as? String : nil) ?? ""
      store.settings.webdav = cfg
      StorePersistence.saveAtomic(store, to: storeUrl)
      let payload = try await pullEncryptedWebDav(cfg, passphrase: pass)
      let summary = await mergeBackupPayload(payload)
      notice = "WebDAV 拉取合并完成：新增 \(summary.addedAccounts) 账号"
      return ["snapshot": try toJsonObj(persistAndEmit()), "summary": try toJsonObj(summary)]

    default:
      throw AppError("未知方法: \(method)")
    }
  }

  // MARK: - Group Chat Execution

  private func eligibleMembers(for group: GroupChatRecord) -> [EligibleMember] {
    var out: [EligibleMember] = []
    for m in group.members {
      if m.kind == "muse" {
        if let acc = store.accounts.first(where: { $0.id == m.id }),
           (groupSessions[acc.id] ?? GroupSession()).isAccountEligible(
             authState: acc.authState,
             hasPageError: accountErrors[acc.id] != nil
           ) {
          out.append(EligibleMember(key: m, alias: acc.alias))
        }
      } else if let ext = store.externalAgents.first(where: { $0.id == m.id }) {
        out.append(EligibleMember(key: m, alias: ext.name))
      }
    }
    return out
  }

  private func pickAutoChannel(group: GroupChatRecord, channel: String, eligible: [EligibleMember], excluded: [MemberKey]) throws -> EligibleMember {
    let now = nowMs()
    let cands = eligible.filter { $0.key.kind == channel && !excluded.contains($0.key) }
    guard !cands.isEmpty else { throw AppError("渠道「\(channel)」下暂无可用成员") }
    var usable: [(member: EligibleMember, cooldown: Bool, busy: Bool, eval: AccountQuotaEval, last: Int64)] = []
    for m in cands {
      var ev = AccountQuotaEval(depleted: false, stickyOk: true, tier: 3, effectiveUsedPercent: 50)
      if m.key.kind == "muse" {
        guard let acc = store.accounts.first(where: { $0.id == m.key.id }), acc.authState != "logged_out" else { continue }
        ev = evaluateAccountQuota(acc)
      }
      if ev.depleted { continue }
      let k = m.key.keyId
      let inCd = (cooldownUntilMs[k] ?? 0) > now || (m.key.kind == "muse" && (videoCooldownUntilMs[m.key.id] ?? 0) > now)
      usable.append((m, inCd, busyMembers.contains(k), ev, lastAssignedMs[k] ?? 0))
    }
    guard !usable.isEmpty else { throw AppError("渠道「\(channel)」下所有账号额度已耗尽") }
    if let sticky = stickyChannelAccount["\(group.id):\(channel)"],
       let hit = usable.first(where: { $0.member.key == sticky && !$0.busy && !$0.cooldown && $0.eval.stickyOk }) {
      return hit.member
    }
    usable.sort {
      if $0.cooldown != $1.cooldown { return !$0.cooldown }
      if $0.busy != $1.busy { return !$0.busy }
      if $0.eval.tier != $1.eval.tier { return $0.eval.tier < $1.eval.tier }
      if $0.eval.effectiveUsedPercent != $1.eval.effectiveUsedPercent { return $0.eval.effectiveUsedPercent < $1.eval.effectiveUsedPercent }
      return $0.last < $1.last
    }
    return usable[0].member
  }

  private func isGroupRunCancelled(_ groupId: String, expectedGen: Int) -> Bool {
    Task.isCancelled || (groupRunGen[groupId] ?? 0) != expectedGen
  }

  private func isMessageTurnCancelled(_ groupId: String, msgId: String, expectedGen: Int, expectedMsgGen: Int) -> Bool {
    isGroupRunCancelled(groupId, expectedGen: expectedGen) || (messageTurnGen[msgId] ?? 0) != expectedMsgGen
  }

  private func trackGroupTask(groupId: String, _ work: @escaping @MainActor () async -> Void) {
    let token = UUID()
    let task = Task { @MainActor [weak self] in
      defer {
        if let self {
          self.activeGroupTasks[groupId]?.removeValue(forKey: token)
          if self.activeGroupTasks[groupId]?.isEmpty == true {
            self.activeGroupTasks.removeValue(forKey: groupId)
          }
        }
      }
      await work()
    }
    var bucket = activeGroupTasks[groupId] ?? [:]
    bucket[token] = task
    activeGroupTasks[groupId] = bucket
  }

  // A UI association is diagnostic only by default. Never log page content, identifiers,
  // or raw JavaScript errors, and never authorize experimental stop actions outside explicit stopGroupGeneration.
  @MainActor
  private final class PollEvalContinuationBox {
    private var continuation: CheckedContinuation<(raw: String?, timedOut: Bool), Never>?

    init(_ continuation: CheckedContinuation<(raw: String?, timedOut: Bool), Never>) {
      self.continuation = continuation
    }

    func finish(raw: String?, timedOut: Bool) {
      guard let cont = continuation else { return }
      continuation = nil
      cont.resume(returning: (raw, timedOut))
    }
  }

  private struct PendingStopEval {
    let accountId: String
    let entry: WarmMuseView
    let messageId: String
    let stopJs: String
    let requestedMode: GroupSession.StopMode
    let observeReceipt: Bool
    let expectedRunGen: Int
    let expectedMsgGen: Int
    let expectedSource: GroupSession.Source?
  }

  private func prepareGroupCancellation(groupId: String, allowExperimentalStop: Bool = false) -> [PendingStopEval] {
    groupRunGen[groupId, default: 0] += 1
    let run = groupRunGen[groupId] ?? 0
    if let tasks = activeGroupTasks.removeValue(forKey: groupId) {
      for (_, t) in tasks { t.cancel() }
    }
    var pending: [PendingStopEval] = []
    if POC_GROUP_WEBVIEW_ENABLED && !allowExperimentalStop {
      for (mid, info) in Array(activeGroupJobByMsg) where info.groupId == groupId {
        let op = GroupSession.SubmitOperationKey(
          accountId: info.accountId,
          groupId: info.groupId,
          topicEpoch: info.topicEpoch,
          sessionGen: info.sessionGen,
          jobId: info.jobId,
          attemptSeq: info.attemptSeq
        )
        pendingTurnLedger.invalidateTargetedStopRequest(forOperation: op, permanent: true)
        if info.pendingStopIntent != nil {
          activeGroupJobByMsg.removeValue(forKey: mid)
        }
      }
    }
    if let g = store.groupChats.first(where: { $0.id == groupId }) {
      let activeMsgs = g.messages.filter {
        $0.role == "assistant" && ($0.status == "sending" || $0.status == "streaming") && $0.sender?.kind == "muse"
      }
      let diagEnabled = ProcessInfo.processInfo.environment["MUSE_SWITCHER_POC_STOP_DIAGNOSTICS"] == "1"
      let configuredStopMode = effectivePocStopMode
      let requestedMode: GroupSession.StopMode = allowExperimentalStop ? configuredStopMode : .none
      for accId in Set(activeMsgs.compactMap { $0.sender?.id }) {
        guard let entry = groupTurnView(forAccountId: accId) else { continue }
        if POC_GROUP_WEBVIEW_ENABLED {
          // One targeted stop per active message/job on this account.
          // Non-stop entry points always pass `.none` (revoke pending jobs only);
          // only explicit `stopGroupGeneration` authorizes `POC_GROUP_STOP_MODE`.
          for m in activeMsgs where m.sender?.id == accId {
            let source = sessionSource(accId, for: entry.webView)
            let effectiveMode: GroupSession.StopMode = source != nil ? requestedMode : .none
            if allowExperimentalStop,
               effectiveMode != .none,
               let curSrc = source,
               var info = activeGroupJobByMsg[m.id],
               info.pollFrameInFlight,
               info.accountId == accId,
               info.groupId == groupId,
               info.topicEpoch == pendingTurnLedger.topicEpoch(forGroup: groupId),
               info.sessionGen == generation(accId),
               groupPool[accId] === entry,
               info.msgGen == (messageTurnGen[m.id] ?? 0) {
              // Unified single-task poll-and-stop state transition:
              // Current frame is actively being read; record one-time stop intent without prematurely
              // invalidating the turn's stop request, and settle strictly upon this single in-flight poll return.
              let stopOp = GroupSession.SubmitOperationKey(
                accountId: accId,
                groupId: info.groupId,
                topicEpoch: info.topicEpoch,
                sessionGen: info.sessionGen,
                jobId: info.jobId,
                attemptSeq: info.attemptSeq
              )
              let existingReqId = pendingTurnLedger.activeTargetedStopRequest(forOperation: stopOp)?.requestId
              let allowFirstFrameMint = existingReqId == nil &&
                pendingTurnLedger.canSettleFirstFrameTargetedStop(forOperation: stopOp)
              let shouldObserve = diagEnabled || effectiveMode != .none
              info.pendingStopIntent = PendingInFlightStopIntent(
                accountId: accId,
                entry: entry,
                groupId: groupId,
                messageId: m.id,
                expectedJobId: info.jobId,
                expectedAttemptSeq: info.attemptSeq,
                expectedTopicEpoch: info.topicEpoch,
                expectedAccountGen: info.sessionGen,
                expectedRunGen: run,
                expectedMsgGen: info.msgGen,
                expectedSource: curSrc,
                expectedRequestId: existingReqId,
                allowFirstFrameRequestMint: allowFirstFrameMint,
                requestedMode: effectiveMode,
                observeReceipt: shouldObserve
              )
              activeGroupJobByMsg[m.id] = info
              continue
            }
            if let stopJs = targetedGroupStopJs(
              groupId: groupId,
              messageId: m.id,
              accountId: accId,
              entry: entry,
              experimentalAction: effectiveMode
            ) {
              let info = activeGroupJobByMsg.removeValue(forKey: m.id)
              let shouldObserve = allowExperimentalStop
                && (diagEnabled || effectiveMode != .none)
                && source != nil
                && info != nil
              pending.append(PendingStopEval(
                accountId: accId,
                entry: entry,
                messageId: m.id,
                stopJs: stopJs,
                requestedMode: effectiveMode,
                observeReceipt: shouldObserve,
                expectedRunGen: run,
                expectedMsgGen: info?.msgGen ?? (messageTurnGen[m.id] ?? 0),
                expectedSource: source
              ))
            }
          }
        } else {
          let host = entry.webView.url?.host ?? "muse.ai"
          let adapter = resolveAdapterForHost(store.siteAdapterOverrides, host: host)
          let stopJs = MuseScripts.buildStopGroupWebViewJs(adapter: adapter)
          pending.append(PendingStopEval(
            accountId: accId,
            entry: entry,
            messageId: "",
            stopJs: stopJs,
            requestedMode: .none,
            observeReceipt: false,
            expectedRunGen: run,
            expectedMsgGen: 0,
            expectedSource: nil
          ))
        }
      }
    }
    return pending
  }

  private func settleInFlightStopIntent(
    intent: PendingInFlightStopIntent,
    pollObj: [String: Any]?,
    pollTimedOut: Bool,
    turnSlot: GroupSession.PendingTurnLedger.SlotKey,
    currentSubmitOp: GroupSession.SubmitOperationKey,
    boundFormalTid: String?,
    boundThreadUrl: String?,
    expectedSendPath: String,
    stopBaselineIds: [String],
    pollSubEvidence: GroupSession.SubmissionEvidence,
    adapter: SiteAdapterConfig,
    savePromotedBinding: ((String) -> Void)? = nil
  ) {
    defer {
      pendingTurnLedger.invalidateTargetedStopRequest(forOperation: currentSubmitOp, permanent: true)
    }
    let diag = pollObj?["diag"] as? [String: Any]
    if (diag?["authInvalid"] as? Bool) == true {
      invalidateAccountSession(intent.accountId, change: .expiry)
      return
    }
    let curGen = generation(intent.accountId)
    let requestContinuityOk: Bool = {
      if let expId = intent.expectedRequestId, !expId.isEmpty {
        return pendingTurnLedger.activeTargetedStopRequest(forOperation: currentSubmitOp)?.requestId == expId
      }
      return intent.allowFirstFrameRequestMint &&
        pendingTurnLedger.canSettleFirstFrameTargetedStop(forOperation: currentSubmitOp)
    }()
    guard intent.requestedMode != .none,
          intent.expectedJobId == currentSubmitOp.jobId,
          intent.expectedAttemptSeq == currentSubmitOp.attemptSeq,
          intent.expectedTopicEpoch == turnSlot.topicEpoch,
          pendingTurnLedger.topicEpoch(forGroup: intent.groupId) == intent.expectedTopicEpoch,
          groupRunGen[intent.groupId] == intent.expectedRunGen,
          (messageTurnGen[intent.messageId] ?? 0) == intent.expectedMsgGen,
          curGen == intent.expectedAccountGen,
          curGen == currentSubmitOp.sessionGen,
          groupPool[intent.accountId] === intent.entry,
          let curSrc = sessionSource(intent.accountId, for: intent.entry.webView),
          curSrc == intent.expectedSource,
          let g = store.groupChats.first(where: { $0.id == intent.groupId }),
          let mIdx = g.messages.firstIndex(where: { $0.id == intent.messageId }),
          g.messages[mIdx].status == "stopped",
          !g.messages[(mIdx + 1)...].contains(where: { $0.role == "assistant" && $0.sender?.id == intent.accountId }),
          requestContinuityOk else {
      return
    }
    guard !pollTimedOut else {
      return
    }

    var resolvedExpectedPath = expectedSendPath
    let consumedSnapshot: GroupSession.TargetedStopSnapshot? = {
      guard let pObj = pollObj,
            (pObj["jobMissing"] as? Bool) != true else {
        return nil
      }
      let state = (pObj["state"] as? String) ?? "streaming"
      guard state == "streaming" else {
        return nil
      }
      let stopEpisodeInvalidatedOnPage = (diag?["stopEpisodeInvalidated"] as? Bool) == true
      let composerStopEligibleOnPage = (diag?["composerStopEligible"] as? Bool) == true
      guard !stopEpisodeInvalidatedOnPage,
            (diag?["tailVerifyFailed"] as? Bool) != true,
            (diag?["tailMissingInDom"] as? Bool) != true,
            (diag?["urlMatch"] as? Bool) != false else {
        return nil
      }
      guard case .verified = pollSubEvidence else {
        return nil
      }
      let pinnedId = ((diag?["pinnedRowId"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !pinnedId.isEmpty else {
        return nil
      }
      let firstAssistantId = diag?["firstAssistantId"] as? String
      let tailId = (diag?["tailRowId"] as? String) ?? pinnedId
      let tailRole = (diag?["tailRowRole"] as? String) ?? "user"
      let turnAssistantIds = diag?["turnAssistantIds"] as? [String]
      let jsLocationHref = diag?["locationHref"] as? String
      let jsThreadIdRaw = diag?["jsThreadId"] as? String
      let jsThreadId = (jsThreadIdRaw?.isEmpty == false) ? jsThreadIdRaw : nil
      let wvUrlStr = intent.entry.webView.url?.absoluteString ?? ""

      let resolvedFormalTid: String
      if let existingTid = boundFormalTid, !existingTid.isEmpty {
        let boundIdNow = boundThreadUrl.flatMap { GroupThreadHelper.threadIdFromUrl($0) }
        let managerMismatch = GroupThreadHelper.boundThreadUrlMismatch(currentUrl: wvUrlStr, boundThreadUrl: boundThreadUrl)
        let managerMatch = boundThreadUrl != nil && !managerMismatch
        let anchorConfirmed = (diag?["anchorConfirmed"] as? Bool) ?? false
        let diffFormal = boundIdNow != nil && jsThreadId != nil && boundIdNow != jsThreadId
        let mismatchBlocked = GroupThreadHelper.urlMismatchBlocked(
          managerUrlMismatch: managerMismatch,
          managerUrlMatch: managerMatch,
          jsUrlMismatch: (diag?["jsUrlMismatch"] as? Bool) ?? false,
          jsUrlMatch: (diag?["urlMatch"] as? Bool) == true,
          anchorTrusted: anchorConfirmed && !diffFormal,
          boundThreadId: boundIdNow,
          currentThreadId: jsThreadId,
          staleBoundRecovery: false
        )
        guard !mismatchBlocked else {
          return nil
        }
        let accepted = pendingTurnLedger.notePollConfirmed(
          slot: turnSlot,
          formalThreadId: existingTid,
          operation: currentSubmitOp,
          currentSource: curSrc,
          currentAccountGen: curGen,
          pinnedUserId: pinnedId,
          firstAssistantId: firstAssistantId,
          tailRowId: tailId,
          tailRowRole: tailRole,
          turnAssistantIds: turnAssistantIds,
          evidenceProvider: siteEvidenceProvider,
          persist: persistThreadLedger
        )
        guard accepted else {
          return nil
        }
        resolvedFormalTid = existingTid
      } else if let newFormalTid = jsThreadId, !newFormalTid.isEmpty {
        let mainIds = knownMainChatThreadIds(for: intent.accountId)
        let claimed = pendingTurnLedger.claimFormalThreadFromPlaceholder(
          slot: turnSlot,
          jobId: currentSubmitOp.jobId,
          formalThreadId: newFormalTid,
          currentSource: curSrc,
          currentAccountGen: curGen,
          mainChatThreadIds: mainIds,
          pinnedUserId: pinnedId,
          firstAssistantId: firstAssistantId,
          tailRowId: tailId,
          tailRowRole: tailRole,
          turnAssistantIds: turnAssistantIds,
          evidenceProvider: siteEvidenceProvider,
          persist: persistThreadLedger
        )
        guard claimed else {
          return nil
        }
        let capturedUrl = GroupThreadHelper.captureThreadUrl(
          wvUrl: wvUrlStr,
          jsLocationHref: jsLocationHref,
          anchored: true,
          patterns: adapter.threadUrlPatterns
        ) ?? "https://muse.ai/thread/\(newFormalTid)"
        resolvedExpectedPath = URL(string: capturedUrl)?.path ?? "/thread/\(newFormalTid)"
        savePromotedBinding?(capturedUrl)
        resolvedFormalTid = newFormalTid
      } else {
        return nil
      }

      guard let refreshed = pendingTurnLedger.refreshTargetedStopRequest(
        slot: turnSlot,
        formalThreadId: resolvedFormalTid,
        operation: currentSubmitOp,
        currentSource: curSrc,
        currentAccountGen: curGen,
        baselineIds: stopBaselineIds,
        composerStopEligibleOnPage: composerStopEligibleOnPage,
        evidenceProvider: siteEvidenceProvider
      ) else {
        return nil
      }
      if let expId = intent.expectedRequestId, !expId.isEmpty, refreshed.requestId != expId {
        return nil
      }
      guard pendingTurnLedger.canExecuteTargetedStop(
        slot: turnSlot,
        formalThreadId: resolvedFormalTid,
        operation: currentSubmitOp,
        currentSource: curSrc,
        currentAccountGen: curGen,
        evidenceProvider: siteEvidenceProvider
      ) else {
        return nil
      }
      guard let consumed = pendingTurnLedger.consumeTargetedStopRequest(
        slot: turnSlot,
        formalThreadId: resolvedFormalTid,
        operation: currentSubmitOp,
        currentSource: curSrc,
        currentAccountGen: curGen,
        evidenceProvider: siteEvidenceProvider
      ) else {
        return nil
      }
      if let expId = intent.expectedRequestId, !expId.isEmpty, consumed.requestId != expId {
        return nil
      }
      return consumed
    }()

    let stopAuth = GroupSession.TargetedStopAuthorization(
      authorized: consumedSnapshot != nil,
      snapshot: consumedSnapshot
    )
    let stopJs = MuseScripts.buildStopGroupWebViewJs(
      adapter: adapter,
      cancelPendingGroupJobs: true,
      cancelJobIds: [currentSubmitOp.jobId],
      expectedPath: resolvedExpectedPath,
      sessionGen: currentSubmitOp.sessionGen,
      clickStopButton: false,
      experimentalAction: intent.requestedMode.rawValue,
      stopAuthorization: stopAuth
    )
    dispatchPendingStopEvals([
      PendingStopEval(
        accountId: intent.accountId,
        entry: intent.entry,
        messageId: intent.messageId,
        stopJs: stopJs,
        requestedMode: intent.requestedMode,
        observeReceipt: intent.observeReceipt,
        expectedRunGen: intent.expectedRunGen,
        expectedMsgGen: intent.expectedMsgGen,
        expectedSource: curSrc
      )
    ], groupId: intent.groupId)
  }

  private func dispatchPendingStopEvals(_ evals: [PendingStopEval], groupId: String) {
    let diagEnabled = ProcessInfo.processInfo.environment["MUSE_SWITCHER_POC_STOP_DIAGNOSTICS"] == "1"
    for item in evals {
      guard item.observeReceipt, let expectedSource = item.expectedSource else {
        item.entry.webView.evaluateJavaScript(item.stopJs, completionHandler: nil)
        continue
      }
      let accId = item.accountId
      let messageId = item.messageId
      let requestedMode = item.requestedMode
      let expectedRunGen = item.expectedRunGen
      let expectedMsgGen = item.expectedMsgGen
      guard groupPool[accId] === item.entry,
            sessionSource(accId, for: item.entry.webView) == expectedSource,
            groupRunGen[groupId] == expectedRunGen,
            (messageTurnGen[messageId] ?? 0) == expectedMsgGen else {
        continue
      }
      item.entry.webView.evaluateJavaScript(item.stopJs) { [weak self, weak entry = item.entry] value, _ in
        guard let self, let entry, self.groupPool[accId] === entry,
              let raw = value as? String, raw.utf8.count <= 320,
              let receipt = try? JSONDecoder().decode(GroupSession.StopReceipt.self, from: Data(raw.utf8)),
              let updatedNotice = GroupSession.applyStopReceipt(
                receipt,
                requestedMode: requestedMode,
                groupId: groupId,
                messageId: messageId,
                expectedRunGen: expectedRunGen,
                currentRunGen: self.groupRunGen[groupId],
                expectedMsgGen: expectedMsgGen,
                generations: self.messageTurnGen,
                expectedSource: expectedSource,
                currentSource: self.sessionSource(accId, for: entry.webView),
                in: &self.store.groupChats
              ) else { return }
        if diagEnabled {
          NSLog(
            "Group stop UI mode=%@ target=%@ clicked=%d abortedStreams=%ld pendingCancelled=%ld",
            requestedMode.rawValue,
            receipt.target.rawValue,
            receipt.clicked ? 1 : 0,
            receipt.abortedStreams ?? 0,
            receipt.cancelledJobs
          )
        }
        if !updatedNotice.isEmpty {
          self.notice = updatedNotice
          _ = self.persistAndEmit()
        }
      }
    }
  }

  private func cancelGroupTasksOnly(groupId: String) {
    let evals = prepareGroupCancellation(groupId: groupId, allowExperimentalStop: false)
    dispatchPendingStopEvals(evals, groupId: groupId)
  }

  private func stopGroupGeneration(groupId: String) -> ManagerSnapshot {
    if POC_GROUP_WEBVIEW_ENABLED,
       let g = store.groupChats.first(where: { $0.id == groupId }) {
      let hasActiveOrQueuedRow = g.messages.contains {
        $0.role == "assistant" && ($0.status == "queued" || $0.status == "sending" || $0.status == "streaming")
      }
      let hasLiveTasks = !(activeGroupTasks[groupId]?.isEmpty ?? true)
      let hasUnstoppedInFlightJobs = activeGroupJobByMsg.values.contains {
        $0.groupId == groupId && $0.pendingStopIntent == nil
      }
      let lastAssistantStopped = g.messages.last(where: { $0.role == "assistant" })?.status == "stopped"
      if lastAssistantStopped && !hasActiveOrQueuedRow && !hasLiveTasks && !hasUnstoppedInFlightJobs {
        return makeSnapshot()
      }
    }
    let evals = prepareGroupCancellation(groupId: groupId, allowExperimentalStop: true)
    notice = GroupSession.beginStop(groupId: groupId, pocEnabled: POC_GROUP_WEBVIEW_ENABLED, in: &store.groupChats)
    let snap = persistAndEmit()
    dispatchPendingStopEvals(evals, groupId: groupId)
    return snap
  }

  private func saveGroupShareImage(dataUrl: String, suggestedName: String) throws -> [String: Any] {
    let trimmed = dataUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.lowercased().hasPrefix("data:image/png;base64,"),
          let comma = trimmed.firstIndex(of: ",") else {
      throw AppError("仅支持保存 PNG 图片")
    }
    let b64 = String(trimmed[trimmed.index(after: comma)...])
    let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    guard b64.count <= 34_000_000,
          let pngData = Data(base64Encoded: b64),
          pngData.count >= 8,
          pngData.starts(with: pngMagic) else {
      throw AppError("图片数据无效、非 PNG 格式或超出大小限制")
    }
    let cleanBase = String(
      suggestedName
        .replacingOccurrences(of: #"[^a-zA-Z0-9_\-\u4e00-\u9fa5\.]+"#, with: "-", options: .regularExpression)
        .replacingOccurrences(of: #"\.{2,}"#, with: ".", options: .regularExpression)
        .trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        .prefix(80)
    )
    let fileName = cleanBase.isEmpty ? "muse-group-share.png" : (cleanBase.lowercased().hasSuffix(".png") ? cleanBase : "\(cleanBase).png")
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.png]
    panel.nameFieldStringValue = fileName
    panel.canCreateDirectories = true
    if panel.runModal() == .OK, let url = panel.url {
      try pngData.write(to: url, options: .atomic)
      notice = "长图已保存至 \(url.lastPathComponent)"
      emitSnapshot()
      return ["savedPath": url.path]
    }
    return ["canceled": true]
  }

  private func saveGroupMarkdown(content: String, suggestedName: String) throws -> [String: Any] {
    let cleanBase = String(
      suggestedName
        .replacingOccurrences(of: #"[^a-zA-Z0-9_\-\u4e00-\u9fa5\.]+"#, with: "-", options: .regularExpression)
        .replacingOccurrences(of: #"\.{2,}"#, with: ".", options: .regularExpression)
        .trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        .prefix(80)
    )
    let fileName = cleanBase.isEmpty ? "muse-group-chat.md" : (cleanBase.lowercased().hasSuffix(".md") ? cleanBase : "\(cleanBase).md")
    let panel = NSSavePanel()
    panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
    panel.allowsOtherFileTypes = true
    panel.nameFieldStringValue = fileName
    panel.canCreateDirectories = true
    if panel.runModal() == .OK, let url = panel.url {
      try Data(content.utf8).write(to: url, options: .atomic)
      notice = "Markdown 已保存至 \(url.lastPathComponent)"
      emitSnapshot()
      return ["savedPath": url.path]
    }
    return ["canceled": true]
  }

  private func validateGroupAttachments(_ raw: [GroupChatAttachment]?) -> [GroupChatAttachment] {
    guard let raw, !raw.isEmpty else { return [] }
    var out: [GroupChatAttachment] = []
    for item in raw.prefix(4) {
      guard isValidGroupImageDataUrl(item.dataUrl) else { continue }
      let mime = item.mimeType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let safeMime = ["image/png", "image/jpeg", "image/jpg", "image/webp", "image/gif"].contains(mime) ? mime : "image/png"
      let safeName = String(item.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
      out.append(GroupChatAttachment(
        id: item.id.isEmpty ? UUID().uuidString.lowercased() : String(item.id.prefix(64)),
        name: safeName.isEmpty ? "image-\(out.count + 1).png" : safeName,
        mimeType: safeMime,
        dataUrl: item.dataUrl.trimmingCharacters(in: .whitespacesAndNewlines),
        sizeBytes: item.sizeBytes
      ))
    }
    return out
  }

  private func effectiveGroupPrompt(content: String, quote: GroupQuoteRef?, hasAttachments: Bool) -> String {
    let base = content.trimmingCharacters(in: .whitespacesAndNewlines)
    let text = base.isEmpty && hasAttachments ? "请查看并分析附图内容。" : base
    guard let quote else { return text }
    let who = quote.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
    let snip = String(quote.snippet.trimmingCharacters(in: .whitespacesAndNewlines).prefix(320))
    guard !snip.isEmpty else { return text }
    return "[引用「\(who.isEmpty ? "历史消息" : who)」的发言]\n\(snip)\n\n\(text)"
  }

  private func captureDispatchAccountGenerations() -> [String: Int] {
    var gens = Dictionary(uniqueKeysWithValues: store.accounts.map { ($0.id, generation($0.id)) })
    for ext in store.externalAgents {
      gens["ext:\(ext.id)"] = externalAgentGenerations[ext.id] ?? 0
    }
    for g in store.groupChats {
      for m in g.members {
        gens["member:\(g.id)|\(m.keyId)"] = groupMemberEpochs["\(g.id)|\(m.keyId)"] ?? 0
      }
    }
    return gens
  }

  private func isMemberValidForDispatch(_ key: MemberKey, dispatchAccountGens: [String: Int]) -> Bool {
    if key.kind == "muse" {
      guard let acc = store.accounts.first(where: { $0.id == key.id }) else { return false }
      guard POC_GROUP_WEBVIEW_ENABLED else { return acc.authState != "logged_out" }
      return GroupSession.isMuseDispatchValid(
        accountId: key.id,
        dispatchGenerations: dispatchAccountGens,
        sessions: groupSessions,
        authState: acc.authState,
        hasPageError: accountErrors[key.id] != nil
      )
    }
    guard store.externalAgents.contains(where: { $0.id == key.id }) else { return false }
    if let expectedExt = dispatchAccountGens["ext:\(key.id)"] {
      return (externalAgentGenerations[key.id] ?? 0) == expectedExt
    }
    return true
  }

  private func isMemberValidForGroupContinuation(
    groupId: String,
    key: MemberKey,
    dispatchAccountGens: [String: Int]
  ) -> Bool {
    guard let g = store.groupChats.first(where: { $0.id == groupId }) else { return false }
    if let expectedMemberEpoch = dispatchAccountGens["member:\(groupId)|\(key.keyId)"],
       (groupMemberEpochs["\(groupId)|\(key.keyId)"] ?? 0) != expectedMemberEpoch {
      return false
    }
    let extDispatch: [String: Int] = Dictionary(uniqueKeysWithValues: dispatchAccountGens.compactMap { k, v in
      k.hasPrefix("ext:") ? (String(k.dropFirst(4)), v) : nil
    })
    return GroupSession.isContinuationMemberValid(
      memberKey: key,
      groupMembers: g.members,
      pocEnabled: POC_GROUP_WEBVIEW_ENABLED,
      accounts: store.accounts,
      accountErrors: accountErrors,
      sessions: groupSessions,
      dispatchMuseGenerations: dispatchAccountGens,
      externalAgentIds: Set(store.externalAgents.map(\.id)),
      currentExternalGenerations: externalAgentGenerations,
      dispatchExternalGenerations: extDispatch
    )
  }

  private func isDispatchQualified(
    groupId: String,
    key: MemberKey,
    dispatchAccountGens: [String: Int],
    requireGroupMembership: Bool = true
  ) -> Bool {
    if requireGroupMembership {
      return isMemberValidForGroupContinuation(groupId: groupId, key: key, dispatchAccountGens: dispatchAccountGens)
    }
    guard store.groupChats.contains(where: { $0.id == groupId }) else { return false }
    return isMemberValidForDispatch(key, dispatchAccountGens: dispatchAccountGens)
  }

  private func retireDisqualifiedRowIfNeeded(
    groupId: String,
    msgId: String,
    expectedMsgGen: Int,
    reason: String = "成员已移出群聊或会话已变更，已终止本轮调度"
  ) {
    guard (messageTurnGen[msgId] ?? 0) == expectedMsgGen,
          let gIdx = store.groupChats.firstIndex(where: { $0.id == groupId }),
          let mIdx = store.groupChats[gIdx].messages.firstIndex(where: { $0.id == msgId }) else { return }
    let cur = store.groupChats[gIdx].messages[mIdx]
    guard cur.role == "assistant", ["queued", "sending", "streaming"].contains(cur.status) else { return }
    store.groupChats[gIdx].messages[mIdx].status = "error"
    store.groupChats[gIdx].messages[mIdx].error = reason
    messageTurnGen[msgId, default: 0] += 1
    activeGroupJobByMsg.removeValue(forKey: msgId)
    persistAndEmit()
  }

  private func sendGroupMessage(
    groupId: String,
    content: String,
    targetMembers: [MemberKey]?,
    autoChannels: [String]?,
    attachments rawAttachments: [GroupChatAttachment]? = nil,
    quote rawQuote: GroupQuoteRef? = nil,
    discussionRounds rawRounds: Int = 1
  ) async throws -> ManagerSnapshot {
    guard let gIdx = store.groupChats.firstIndex(where: { $0.id == groupId }) else { throw AppError("未找到群聊") }
    let attachments = validateGroupAttachments(rawAttachments)
    guard !content.isEmpty || !attachments.isEmpty else { throw AppError("发送内容不能为空") }
    let g = store.groupChats[gIdx]
    let eligible = eligibleMembers(for: g)
    if eligible.isEmpty {
      let awaiting = POC_GROUP_WEBVIEW_ENABLED && g.members.contains { m in
        m.kind == "muse" && groupSessions[m.id]?.awaitingRecovery == true
      }
      throw AppError(awaiting ? "当前群聊账号正在校验新会话或等待登录恢复，请稍候或在主视图确认登录" : "当前群聊没有可用的在线成员")
    }
    let dispatchAccountGens = captureDispatchAccountGenerations()
    let totalRounds = g.workflowMode == "a2a_relay" ? 1 : max(1, min(5, rawRounds))
    let cleanQuote: GroupQuoteRef? = rawQuote.flatMap { q in
      let snip = String(q.snippet.trimmingCharacters(in: .whitespacesAndNewlines).prefix(320))
      guard !snip.isEmpty else { return nil }
      return GroupQuoteRef(
        messageId: String(q.messageId.prefix(64)),
        senderName: String(q.senderName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48)),
        snippet: snip
      )
    }

    let parsed = parseAtMentions(content, eligible: eligible)
    var dispatchList: [(member: EligibleMember, autoChannel: String?)] = []
    if parsed.mentionAll {
      dispatchList = eligible.map { ($0, nil) }
    } else {
      let explicit = !parsed.keys.isEmpty ? parsed.keys : (targetMembers ?? [])
      for k in explicit {
        if let hit = eligible.first(where: { $0.key == k }), !dispatchList.contains(where: { $0.member.key == k }) {
          dispatchList.append((hit, nil))
        }
      }
      let allChannels = Array(Set((autoChannels ?? []) + parsed.channels))
      for ch in allChannels where !dispatchList.contains(where: { $0.member.key.kind == ch }) {
        let picked = try pickAutoChannel(group: g, channel: ch, eligible: eligible, excluded: dispatchList.map(\.member.key))
        lastAssignedMs[picked.key.keyId] = nowMs()
        dispatchList.append((picked, ch))
      }
      if dispatchList.isEmpty { dispatchList = eligible.map { ($0, nil) } }
    }

    let ts = nowMs()
    store.groupChats[gIdx].messages.append(GroupChatMessage(
      id: UUID().uuidString.lowercased(), role: "user", sender: nil, senderName: "我",
      content: content, createdAtMs: ts, status: "done", targets: dispatchList.map(\.member.key),
      error: nil, stageLabel: totalRounds >= 2 ? "托管讨论 \(totalRounds) 轮" : nil, hopDepth: 0, autoRoutedChannel: nil,
      attachments: attachments.isEmpty ? nil : attachments, quote: cleanQuote
    ))

    var jobs: [(member: EligibleMember, msgId: String, autoCh: String?, msgGen: Int)] = []
    let total = dispatchList.count
    for (idx, item) in dispatchList.enumerated() {
      var stage: String? = nil
      if g.workflowMode == "commander" && total >= 2 {
        stage = idx == 0 ? "指挥官派活" : "专家执行"
      } else if g.workflowMode == "review" && total >= 2 {
        if idx == 0 { stage = "方案初稿" }
        else if idx == total - 1 && total >= 3 { stage = "综合定稿" }
        else { stage = "交叉评审" }
      } else if totalRounds >= 2 {
        stage = "托管讨论 1/\(totalRounds)"
      }
      let mid = UUID().uuidString.lowercased()
      store.groupChats[gIdx].messages.append(GroupChatMessage(
        id: mid, role: "assistant", sender: item.member.key, senderName: item.member.alias,
        content: "", createdAtMs: ts + Int64(idx + 1), status: "queued", targets: [],
        error: nil, stageLabel: stage, hopDepth: 0, autoRoutedChannel: item.autoChannel
      ))
      jobs.append((item.member, mid, item.autoChannel, messageTurnGen[mid] ?? 0))
    }
    let snap = persistAndEmit()
    let runGen = groupRunGen[groupId] ?? 0
    let promptText = effectiveGroupPrompt(content: content, quote: cleanQuote, hasAttachments: !attachments.isEmpty)

    if g.workflowMode == "commander" && jobs.count >= 2 {
      trackGroupTask(groupId: groupId) { [weak self] in
        guard let self else { return }
        let round1Replies = await self.runCommanderPipeline(groupId: groupId, rawContent: promptText, jobs: jobs, attachments: attachments, expectedGen: runGen, dispatchAccountGens: dispatchAccountGens)
        if totalRounds >= 2 && !round1Replies.isEmpty && !self.isGroupRunCancelled(groupId, expectedGen: runGen) {
          await self.runExtraDiscussionRounds(groupId: groupId, rawContent: promptText, participants: jobs.map { ($0.member, $0.autoCh) }, initialReplies: round1Replies, totalRounds: totalRounds, expectedGen: runGen, dispatchAccountGens: dispatchAccountGens)
        }
      }
    } else if g.workflowMode == "review" && jobs.count >= 2 {
      trackGroupTask(groupId: groupId) { [weak self] in
        guard let self else { return }
        let round1Replies = await self.runReviewPipeline(groupId: groupId, rawContent: promptText, jobs: jobs, attachments: attachments, expectedGen: runGen, dispatchAccountGens: dispatchAccountGens)
        if totalRounds >= 2 && !round1Replies.isEmpty && !self.isGroupRunCancelled(groupId, expectedGen: runGen) {
          await self.runExtraDiscussionRounds(groupId: groupId, rawContent: promptText, participants: jobs.map { ($0.member, $0.autoCh) }, initialReplies: round1Replies, totalRounds: totalRounds, expectedGen: runGen, dispatchAccountGens: dispatchAccountGens)
        }
      }
    } else if g.workflowMode == "a2a_relay" {
      let visited = jobs.map(\.member.key)
      for job in jobs where job.member.key.kind == "muse" {
        retainGroupMember(job.member.key.keyId)
      }
      layoutWebViews()
      for job in jobs {
        trackGroupTask(groupId: groupId) { [weak self] in
          guard let self else { return }
          defer { if job.member.key.kind == "muse" { self.releaseGroupMember(job.member.key.keyId) } }
          await self.runA2aChain(groupId: groupId, member: job.member, msgId: job.msgId, rawContent: promptText, hopDepth: 0, visited: visited, autoCh: job.autoCh, attachments: attachments, expectedGen: runGen, expectedMsgGen: job.msgGen, dispatchAccountGens: dispatchAccountGens)
        }
      }
    } else {
      // Reserve all parallel Muse members upfront so sameProxyWarmLimit never evicts a peer mid-flight
      for job in jobs where job.member.key.kind == "muse" {
        retainGroupMember(job.member.key.keyId)
      }
      layoutWebViews()
      trackGroupTask(groupId: groupId) { [weak self] in
        guard let self else { return }
        defer {
          for job in jobs where job.member.key.kind == "muse" {
            self.releaseGroupMember(job.member.key.keyId)
          }
        }
        var round1Replies: [(String, String)] = []
        var coldIdx = 0
        let staggeredJobs: [(member: EligibleMember, msgId: String, autoCh: String?, msgGen: Int, delayMs: UInt64)] = jobs.map { job in
          let isColdMuse = job.member.key.kind == "muse" && (self.groupTurnView(forAccountId: job.member.key.id)?.ready != true)
          let delayMs: UInt64 = isColdMuse ? UInt64(min(coldIdx * 450, 4500)) : 0
          if isColdMuse { coldIdx += 1 }
          return (job.member, job.msgId, job.autoCh, job.msgGen, delayMs)
        }
        await withTaskGroup(of: (String, String)?.self) { tg in
          for job in staggeredJobs {
            tg.addTask { @MainActor in
              if job.delayMs > 0 {
                try? await Task.sleep(nanoseconds: job.delayMs * 1_000_000)
                if self.isGroupRunCancelled(groupId, expectedGen: runGen) { return nil }
                if self.isMessageTurnCancelled(groupId, msgId: job.msgId, expectedGen: runGen, expectedMsgGen: job.msgGen) { return nil }
                guard self.isDispatchQualified(groupId: groupId, key: job.member.key, dispatchAccountGens: dispatchAccountGens) else {
                  self.retireDisqualifiedRowIfNeeded(groupId: groupId, msgId: job.msgId, expectedMsgGen: job.msgGen)
                  return nil
                }
              }
              if let res = await self.runMemberTurnWithFailover(groupId: groupId, member: job.member, msgId: job.msgId, rawContent: promptText, stageInstr: nil, hopDepth: 0, autoCh: job.autoCh, attachments: attachments, expectedGen: runGen, expectedMsgGen: job.msgGen, dispatchAccountGens: dispatchAccountGens) {
                return (res.member.alias, res.reply)
              }
              return nil
            }
          }
          for await item in tg {
            if let item { round1Replies.append(item) }
          }
        }
        if totalRounds >= 2 && !round1Replies.isEmpty && !self.isGroupRunCancelled(groupId, expectedGen: runGen) {
          await self.runExtraDiscussionRounds(groupId: groupId, rawContent: promptText, participants: jobs.map { ($0.member, $0.autoCh) }, initialReplies: round1Replies, totalRounds: totalRounds, expectedGen: runGen, dispatchAccountGens: dispatchAccountGens)
        }
      }
    }
    return snap
  }

  private func retryGroupMessage(groupId: String, messageId: String) async throws -> ManagerSnapshot {
    guard let gIdx = store.groupChats.firstIndex(where: { $0.id == groupId }),
          let mIdx = store.groupChats[gIdx].messages.firstIndex(where: { $0.id == messageId && $0.role == "assistant" }),
          let sender = store.groupChats[gIdx].messages[mIdx].sender else { throw AppError("未找到可重试消息") }
    let origUser = store.groupChats[gIdx].messages[..<mIdx].last(where: { $0.role == "user" })
    let userContent = origUser?.content ?? ""
    let attachments = origUser?.attachments ?? []
    guard !userContent.isEmpty || !attachments.isEmpty else { throw AppError("缺少原始提问") }
    let promptText = effectiveGroupPrompt(content: userContent, quote: origUser?.quote, hasAttachments: !attachments.isEmpty)
    let alias = store.groupChats[gIdx].messages[mIdx].senderName
    let autoCh = store.groupChats[gIdx].messages[mIdx].autoRoutedChannel
    let prevStatus = store.groupChats[gIdx].messages[mIdx].status
    let wasActiveMuseTurn = sender.kind == "muse" && (prevStatus == "sending" || prevStatus == "streaming")
    if POC_GROUP_WEBVIEW_ENABLED, sender.kind == "muse", let entry = groupTurnView(forAccountId: sender.id),
       let stopJs = targetedGroupStopJs(groupId: groupId, messageId: messageId, accountId: sender.id, entry: entry) {
      entry.webView.evaluateJavaScript(stopJs, completionHandler: nil)
    }
    let nextMsgGen = (messageTurnGen[messageId] ?? 0) + 1
    messageTurnGen[messageId] = nextMsgGen
    activeGroupJobByMsg.removeValue(forKey: messageId)
    store.groupChats[gIdx].messages[mIdx].status = "queued"
    store.groupChats[gIdx].messages[mIdx].content = ""
    store.groupChats[gIdx].messages[mIdx].error = nil
    if POC_GROUP_WEBVIEW_ENABLED && wasActiveMuseTurn {
      notice = "已停止本地采集并重试；未触发远端停止，旧旁聊远端可能仍在生成"
    }
    let snap = persistAndEmit()
    let runGen = groupRunGen[groupId] ?? 0
    let dispatchAccountGens = captureDispatchAccountGenerations()
    trackGroupTask(groupId: groupId) { [weak self] in
      guard let self else { return }
      _ = await self.runMemberTurnWithFailover(groupId: groupId, member: EligibleMember(key: sender, alias: alias), msgId: messageId, rawContent: promptText, stageInstr: nil, hopDepth: 0, autoCh: autoCh, attachments: attachments, expectedGen: runGen, expectedMsgGen: nextMsgGen, dispatchAccountGens: dispatchAccountGens)
    }
    return snap
  }

  private func skipGroupMessage(groupId: String, messageId: String) throws -> ManagerSnapshot {
    guard let gIdx = store.groupChats.firstIndex(where: { $0.id == groupId }),
          let mIdx = store.groupChats[gIdx].messages.firstIndex(where: { $0.id == messageId && $0.role == "assistant" }) else {
      throw AppError("未找到该消息")
    }
    if let sender = store.groupChats[gIdx].messages[mIdx].sender, sender.kind == "muse", let entry = groupTurnView(forAccountId: sender.id),
       let stopJs = targetedGroupStopJs(groupId: groupId, messageId: messageId, accountId: sender.id, entry: entry) {
      entry.webView.evaluateJavaScript(stopJs, completionHandler: nil)
    }
    let wasActiveMuseTurn = store.groupChats[gIdx].messages[mIdx].sender?.kind == "muse"
      && store.groupChats[gIdx].messages[mIdx].status != "queued"
    messageTurnGen[messageId, default: 0] += 1
    activeGroupJobByMsg.removeValue(forKey: messageId)
    store.groupChats[gIdx].messages[mIdx].status = "stopped"
    store.groupChats[gIdx].messages[mIdx].error = POC_GROUP_WEBVIEW_ENABLED && wasActiveMuseTurn
      ? "已跳过该成员并停止本地采集；未触发远端停止，远端旁聊可能仍在生成" : "已跳过该成员"
    return persistAndEmit()
  }

  private func rerouteGroupMessage(groupId: String, messageId: String, targetAccountId: String) async throws -> ManagerSnapshot {
    guard let gIdx = store.groupChats.firstIndex(where: { $0.id == groupId }),
          let mIdx = store.groupChats[gIdx].messages.firstIndex(where: { $0.id == messageId && $0.role == "assistant" }) else {
      throw AppError("未找到可换号补发的消息")
    }
    guard let targetAcc = store.accounts.first(where: { $0.id == targetAccountId }) else {
      throw AppError("目标 Muse 账号不存在")
    }
    let origUser = store.groupChats[gIdx].messages[..<mIdx].last(where: { $0.role == "user" })
    let userContent = origUser?.content ?? ""
    let attachments = origUser?.attachments ?? []
    guard !userContent.isEmpty || !attachments.isEmpty else { throw AppError("缺少原始提问") }
    let promptText = effectiveGroupPrompt(content: userContent, quote: origUser?.quote, hasAttachments: !attachments.isEmpty)
    let prevStatus = store.groupChats[gIdx].messages[mIdx].status
    let wasActivePrevMuseTurn = store.groupChats[gIdx].messages[mIdx].sender?.kind == "muse"
      && (prevStatus == "sending" || prevStatus == "streaming")
    let prevStopTarget: (WarmMuseView, String)? = {
      guard let prevSender = store.groupChats[gIdx].messages[mIdx].sender,
            prevSender.kind == "muse",
            let prevEntry = groupTurnView(forAccountId: prevSender.id),
            let stopJs = targetedGroupStopJs(groupId: groupId, messageId: messageId, accountId: prevSender.id, entry: prevEntry) else { return nil }
      return (prevEntry, stopJs)
    }()
    let nextMsgGen = (messageTurnGen[messageId] ?? 0) + 1
    messageTurnGen[messageId] = nextMsgGen
    activeGroupJobByMsg.removeValue(forKey: messageId)
    let newKey = MemberKey(kind: "muse", id: targetAcc.id)
    store.groupChats[gIdx].messages[mIdx].sender = newKey
    store.groupChats[gIdx].messages[mIdx].senderName = targetAcc.alias
    store.groupChats[gIdx].messages[mIdx].status = "queued"
    store.groupChats[gIdx].messages[mIdx].content = ""
    store.groupChats[gIdx].messages[mIdx].error = nil
    if POC_GROUP_WEBVIEW_ENABLED && wasActivePrevMuseTurn && prevStopTarget != nil {
      notice = "已改派并停止本地采集；未触发远端停止，旧旁聊远端可能仍在生成"
    }
    let snap = persistAndEmit()
    if let (prevEntry, stopJs) = prevStopTarget {
      prevEntry.webView.evaluateJavaScript(stopJs, completionHandler: nil)
    }
    let runGen = groupRunGen[groupId] ?? 0
    let dispatchAccountGens = captureDispatchAccountGenerations()
    trackGroupTask(groupId: groupId) { [weak self] in
      guard let self else { return }
      _ = await self.runMemberTurnWithFailover(groupId: groupId, member: EligibleMember(key: newKey, alias: targetAcc.alias), msgId: messageId, rawContent: promptText, stageInstr: nil, hopDepth: 0, autoCh: "muse", attachments: attachments, expectedGen: runGen, expectedMsgGen: nextMsgGen, dispatchAccountGens: dispatchAccountGens, requireGroupMembership: false)
    }
    return snap
  }

  private func updateMsg(groupId: String, msgId: String, status: String? = nil, content: String? = nil, error: String?? = nil, sender: MemberKey? = nil, senderName: String? = nil, persist: Bool = false, expectedMsgGen: Int? = nil) {
    if let expectedMsgGen, (messageTurnGen[msgId] ?? 0) != expectedMsgGen { return }
    guard let gIdx = store.groupChats.firstIndex(where: { $0.id == groupId }),
          let mIdx = store.groupChats[gIdx].messages.firstIndex(where: { $0.id == msgId }) else { return }
    if let status { store.groupChats[gIdx].messages[mIdx].status = status }
    if let content { store.groupChats[gIdx].messages[mIdx].content = content }
    if let error { store.groupChats[gIdx].messages[mIdx].error = error }
    if let sender { store.groupChats[gIdx].messages[mIdx].sender = sender }
    if let senderName { store.groupChats[gIdx].messages[mIdx].senderName = senderName }
    if persist { persistAndEmit() } else { emitSnapshot() }
  }

  private func runCommanderPipeline(
    groupId: String,
    rawContent: String,
    jobs: [(member: EligibleMember, msgId: String, autoCh: String?, msgGen: Int)],
    attachments: [GroupChatAttachment],
    expectedGen: Int,
    dispatchAccountGens: [String: Int]
  ) async -> [(String, String)] {
    let commanderJob = jobs[0]
    let workerJobs = Array(jobs.dropFirst())
    let rolesMap: [String: String] = {
      guard let g = store.groupChats.first(where: { $0.id == groupId }) else { return [:] }
      return Dictionary(
        g.memberRoles.map { ($0.member.keyId, $0.role.trimmingCharacters(in: .whitespacesAndNewlines)) },
        uniquingKeysWith: { _, new in new }
      )
    }()
    let peers = workerJobs.map { (alias: $0.member.alias, role: rolesMap[$0.member.key.keyId] ?? "") }

    guard let planRes = await runMemberTurnWithFailover(
      groupId: groupId,
      member: commanderJob.member,
      msgId: commanderJob.msgId,
      rawContent: rawContent,
      stageInstr: buildCommanderStageInstruction(stage: "dispatch", commanderAlias: commanderJob.member.alias, peers: peers),
      hopDepth: 0,
      autoCh: commanderJob.autoCh,
      attachments: attachments,
      expectedGen: expectedGen,
      expectedMsgGen: commanderJob.msgGen,
      dispatchAccountGens: dispatchAccountGens
    ) else {
      if !isGroupRunCancelled(groupId, expectedGen: expectedGen) {
        for rest in workerJobs {
          updateMsg(groupId: groupId, msgId: rest.msgId, status: "error",
                    error: .some("指挥官派活失败，专家任务已跳过"), persist: true, expectedMsgGen: rest.msgGen)
        }
      }
      return []
    }
    guard !isGroupRunCancelled(groupId, expectedGen: expectedGen) else { return [(planRes.member.alias, planRes.reply)] }

    for wj in workerJobs where wj.member.key.kind == "muse" {
      retainGroupMember(wj.member.key.keyId)
    }
    layoutWebViews()
    let cmdMedia = await captureRelayAttachments(from: planRes.member, expectedMsgId: commanderJob.msgId)
    let workerAttachments: [GroupChatAttachment] = Array((attachments + cmdMedia).prefix(2))
    var workerResults: [(String, String)] = []
    var synthAttachments: [GroupChatAttachment] = []
    var workerColdIdx = 0
    await withTaskGroup(of: (String, String, [GroupChatAttachment])?.self) { tg in
      for wj in workerJobs {
        let wRole = rolesMap[wj.member.key.keyId] ?? ""
        let execInstr = buildCommanderStageInstruction(
          stage: "execute",
          commanderAlias: planRes.member.alias,
          peers: peers,
          planText: planRes.reply,
          workerAlias: wj.member.alias,
          workerRole: wRole
        )
        let isColdMuse = wj.member.key.kind == "muse" && (self.groupTurnView(forAccountId: wj.member.key.id)?.ready != true)
        let staggerMs: UInt64 = isColdMuse ? UInt64(min(workerColdIdx * 450, 4500)) : 0
        if isColdMuse { workerColdIdx += 1 }
        tg.addTask { @MainActor in
          if staggerMs > 0 {
            try? await Task.sleep(nanoseconds: staggerMs * 1_000_000)
            if self.isGroupRunCancelled(groupId, expectedGen: expectedGen) { return nil }
          }
          if self.isMessageTurnCancelled(groupId, msgId: wj.msgId, expectedGen: expectedGen, expectedMsgGen: wj.msgGen) { return nil }
          guard self.isDispatchQualified(groupId: groupId, key: wj.member.key, dispatchAccountGens: dispatchAccountGens) else {
            self.retireDisqualifiedRowIfNeeded(groupId: groupId, msgId: wj.msgId, expectedMsgGen: wj.msgGen, reason: "成员已移出群聊或会话已变更，专家任务已跳过")
            return nil
          }
          if let res = await self.runMemberTurnWithFailover(groupId: groupId, member: wj.member, msgId: wj.msgId, rawContent: rawContent, stageInstr: execInstr, hopDepth: 0, autoCh: wj.autoCh, attachments: workerAttachments, expectedGen: expectedGen, expectedMsgGen: wj.msgGen, dispatchAccountGens: dispatchAccountGens) {
            let genMedia = await self.captureRelayAttachments(from: res.member, expectedMsgId: wj.msgId)
            return (res.member.alias, res.reply, genMedia)
          }
          return nil
        }
      }
      for await item in tg {
        if let item {
          workerResults.append((item.0, item.1))
          for att in item.2 where synthAttachments.count < 2 {
            synthAttachments.append(att)
          }
        }
      }
    }
    for wj in workerJobs where wj.member.key.kind == "muse" {
      releaseGroupMember(wj.member.key.keyId)
    }

    var allReplies = [(planRes.member.alias, planRes.reply)] + workerResults
    guard !workerResults.isEmpty, !isGroupRunCancelled(groupId, expectedGen: expectedGen),
          isDispatchQualified(groupId: groupId, key: planRes.member.key, dispatchAccountGens: dispatchAccountGens),
          let gIdx = store.groupChats.firstIndex(where: { $0.id == groupId }) else {
      return allReplies
    }

    let synthMsgId = UUID().uuidString.lowercased()
    store.groupChats[gIdx].messages.append(GroupChatMessage(
      id: synthMsgId, role: "assistant", sender: planRes.member.key, senderName: planRes.member.alias,
      content: "", createdAtMs: nowMs(), status: "queued", targets: [], error: nil,
      stageLabel: "指挥官拍板", hopDepth: 0, autoRoutedChannel: commanderJob.autoCh
    ))
    let synthMsgGen = messageTurnGen[synthMsgId] ?? 0
    persistAndEmit()
    let synthInstr = buildCommanderStageInstruction(
      stage: "synthesize",
      commanderAlias: planRes.member.alias,
      peers: peers,
      planText: planRes.reply,
      workerResults: workerResults
    )
    if let synthRes = await runMemberTurnWithFailover(groupId: groupId, member: planRes.member, msgId: synthMsgId, rawContent: rawContent, stageInstr: synthInstr, hopDepth: 0, autoCh: commanderJob.autoCh, attachments: synthAttachments, expectedGen: expectedGen, expectedMsgGen: synthMsgGen, dispatchAccountGens: dispatchAccountGens) {
      allReplies.append((synthRes.member.alias, synthRes.reply))
    }
    return allReplies
  }

  private func runExtraDiscussionRounds(
    groupId: String,
    rawContent: String,
    participants: [(member: EligibleMember, autoCh: String?)],
    initialReplies: [(String, String)],
    totalRounds: Int,
    expectedGen: Int,
    dispatchAccountGens: [String: Int]
  ) async {
    var prevReplies = initialReplies
    guard totalRounds >= 2, !participants.isEmpty else { return }
    for roundIdx in 2...totalRounds {
      guard !isGroupRunCancelled(groupId, expectedGen: expectedGen), !prevReplies.isEmpty else { break }
      let activeParticipants = participants.filter {
        isDispatchQualified(groupId: groupId, key: $0.member.key, dispatchAccountGens: dispatchAccountGens)
      }
      guard !activeParticipants.isEmpty else { break }
      guard let gIdx = store.groupChats.firstIndex(where: { $0.id == groupId }) else { break }
      var roundJobs: [(member: EligibleMember, msgId: String, autoCh: String?, msgGen: Int)] = []
      let baseTs = nowMs()
      for (i, p) in activeParticipants.enumerated() {
        let mid = UUID().uuidString.lowercased()
        store.groupChats[gIdx].messages.append(GroupChatMessage(
          id: mid, role: "assistant", sender: p.member.key, senderName: p.member.alias,
          content: "", createdAtMs: baseTs + Int64(i), status: "queued", targets: [], error: nil,
          stageLabel: "托管讨论 \(roundIdx)/\(totalRounds)", hopDepth: 0, autoRoutedChannel: p.autoCh
        ))
        roundJobs.append((p.member, mid, p.autoCh, messageTurnGen[mid] ?? 0))
      }
      persistAndEmit()

      for job in roundJobs where job.member.key.kind == "muse" {
        retainGroupMember(job.member.key.keyId)
      }
      layoutWebViews()
      var nextReplies: [(String, String)] = []
      await withTaskGroup(of: (String, String)?.self) { tg in
        for job in roundJobs {
          let instr = buildDiscussionRoundInstruction(roundIndex: roundIdx, totalRounds: totalRounds, memberAlias: job.member.alias, prevRoundReplies: prevReplies)
          tg.addTask { @MainActor in
            if self.isMessageTurnCancelled(groupId, msgId: job.msgId, expectedGen: expectedGen, expectedMsgGen: job.msgGen) { return nil }
            guard self.isDispatchQualified(groupId: groupId, key: job.member.key, dispatchAccountGens: dispatchAccountGens) else {
              self.retireDisqualifiedRowIfNeeded(groupId: groupId, msgId: job.msgId, expectedMsgGen: job.msgGen)
              return nil
            }
            if let res = await self.runMemberTurnWithFailover(groupId: groupId, member: job.member, msgId: job.msgId, rawContent: rawContent, stageInstr: instr, hopDepth: 0, autoCh: job.autoCh, attachments: [], expectedGen: expectedGen, expectedMsgGen: job.msgGen, dispatchAccountGens: dispatchAccountGens) {
              return (res.member.alias, res.reply)
            }
            return nil
          }
        }
        for await item in tg {
          if let item { nextReplies.append(item) }
        }
      }
      for job in roundJobs where job.member.key.kind == "muse" {
        releaseGroupMember(job.member.key.keyId)
      }
      prevReplies = nextReplies
    }
  }

  private func runReviewPipeline(
    groupId: String,
    rawContent: String,
    jobs: [(member: EligibleMember, msgId: String, autoCh: String?, msgGen: Int)],
    attachments: [GroupChatAttachment],
    expectedGen: Int,
    dispatchAccountGens: [String: Int]
  ) async -> [(String, String)] {
    let draftJob = jobs[0]
    guard let draftRes = await runMemberTurnWithFailover(
      groupId: groupId, member: draftJob.member, msgId: draftJob.msgId, rawContent: rawContent,
      stageInstr: buildReviewStageInstruction(stage: "draft", draftText: "", draftAuthor: draftJob.member.alias),
      hopDepth: 0, autoCh: draftJob.autoCh, attachments: attachments, expectedGen: expectedGen, expectedMsgGen: draftJob.msgGen,
      dispatchAccountGens: dispatchAccountGens
    ) else {
      if !isGroupRunCancelled(groupId, expectedGen: expectedGen) {
        for rest in jobs.dropFirst() { updateMsg(groupId: groupId, msgId: rest.msgId, status: "error", error: .some("初稿失败，评审已跳过"), persist: true, expectedMsgGen: rest.msgGen) }
      }
      return []
    }
    var collected = [(draftRes.member.alias, draftRes.reply)]
    guard !isGroupRunCancelled(groupId, expectedGen: expectedGen) else { return collected }
    let hasSynth = jobs.count >= 3
    let critiqueJobs = hasSynth ? Array(jobs[1..<(jobs.count - 1)]) : Array(jobs[1...])
    let critInstr = buildReviewStageInstruction(stage: "critique", draftText: draftRes.reply, draftAuthor: draftRes.member.alias)
    var critiques: [(String, String)] = []
    for cj in critiqueJobs {
      if isGroupRunCancelled(groupId, expectedGen: expectedGen) { return collected }
      if isMessageTurnCancelled(groupId, msgId: cj.msgId, expectedGen: expectedGen, expectedMsgGen: cj.msgGen) { continue }
      guard isDispatchQualified(groupId: groupId, key: cj.member.key, dispatchAccountGens: dispatchAccountGens) else {
        retireDisqualifiedRowIfNeeded(groupId: groupId, msgId: cj.msgId, expectedMsgGen: cj.msgGen, reason: "成员已移出群聊或会话已变更，评审已跳过")
        continue
      }
      if let res = await runMemberTurnWithFailover(groupId: groupId, member: cj.member, msgId: cj.msgId, rawContent: rawContent, stageInstr: critInstr, hopDepth: 0, autoCh: cj.autoCh, attachments: attachments, expectedGen: expectedGen, expectedMsgGen: cj.msgGen, dispatchAccountGens: dispatchAccountGens) {
        critiques.append((res.member.alias, res.reply))
        collected.append((res.member.alias, res.reply))
      }
    }
    if hasSynth, !isGroupRunCancelled(groupId, expectedGen: expectedGen), let synthJob = jobs.last {
      if isMessageTurnCancelled(groupId, msgId: synthJob.msgId, expectedGen: expectedGen, expectedMsgGen: synthJob.msgGen) { return collected }
      guard isDispatchQualified(groupId: groupId, key: synthJob.member.key, dispatchAccountGens: dispatchAccountGens) else {
        retireDisqualifiedRowIfNeeded(groupId: groupId, msgId: synthJob.msgId, expectedMsgGen: synthJob.msgGen, reason: "成员已移出群聊或会话已变更，综合定稿已跳过")
        return collected
      }
      let synthInstr = buildReviewStageInstruction(stage: "synthesis", draftText: draftRes.reply, draftAuthor: draftRes.member.alias, critiques: critiques)
      if let synthRes = await runMemberTurnWithFailover(groupId: groupId, member: synthJob.member, msgId: synthJob.msgId, rawContent: rawContent, stageInstr: synthInstr, hopDepth: 0, autoCh: synthJob.autoCh, attachments: [], expectedGen: expectedGen, expectedMsgGen: synthJob.msgGen, dispatchAccountGens: dispatchAccountGens) {
        collected.append((synthRes.member.alias, synthRes.reply))
      }
    }
    return collected
  }

  private func captureRelayAttachments(from member: EligibleMember, expectedMsgId: String? = nil) async -> [GroupChatAttachment] {
    guard member.key.kind == "muse", let wv = groupTurnView(forAccountId: member.key.id)?.webView else { return [] }
    if POC_GROUP_WEBVIEW_ENABLED {
      // Capture only this turn's images: job identity must match and no
      // other turn may be running on the same account/view meanwhile.
      guard let expectedMsgId,
            activeGroupJobByMsg[expectedMsgId]?.accountId == member.key.id,
            activeGroupJobByMsg[expectedMsgId]?.msgGen == (messageTurnGen[expectedMsgId] ?? 0),
            !activeMemberTurns.contains(member.key.keyId) else { return [] }
    }
    if POC_GROUP_WEBVIEW_ENABLED {
      // Capture runs after the turn; keep the dedicated view alive past it.
      scheduleGroupViewIdleRelease(accountId: member.key.id)
    }
    guard let raw = (try? await wv.evaluateJavaScript(MuseScripts.extractLatestAssistantImagesDataUrlsJs)) as? String,
          let data = raw.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          (obj["ok"] as? Bool) == true,
          let list = obj["images"] as? [[String: Any]] else {
      return []
    }
    var out: [GroupChatAttachment] = []
    for item in list.prefix(2) {
      guard let dataUrl = item["dataUrl"] as? String, dataUrl.hasPrefix("data:image/") else { continue }
      let name = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let mime = (item["mimeType"] as? String) ?? "image/jpeg"
      let sz = item["size"] as? Int
      out.append(GroupChatAttachment(
        name: (name?.isEmpty == false) ? name! : "relay-output-\(out.count + 1).jpg",
        mimeType: mime,
        dataUrl: dataUrl,
        sizeBytes: sz
      ))
    }
    return out
  }

  private func runA2aChain(
    groupId: String,
    member: EligibleMember,
    msgId: String,
    rawContent: String,
    hopDepth: Int,
    visited: [MemberKey],
    autoCh: String?,
    attachments: [GroupChatAttachment],
    expectedGen: Int,
    expectedMsgGen: Int,
    dispatchAccountGens: [String: Int]
  ) async {
    guard !isGroupRunCancelled(groupId, expectedGen: expectedGen),
          let res = await runMemberTurnWithFailover(groupId: groupId, member: member, msgId: msgId, rawContent: rawContent, stageInstr: nil, hopDepth: hopDepth, autoCh: autoCh, attachments: attachments, expectedGen: expectedGen, expectedMsgGen: expectedMsgGen, dispatchAccountGens: dispatchAccountGens),
          !isGroupRunCancelled(groupId, expectedGen: expectedGen),
          let gIdx = store.groupChats.first(where: { $0.id == groupId }).flatMap({ _ in store.groupChats.firstIndex(where: { $0.id == groupId }) }),
          hopDepth < store.groupChats[gIdx].maxRelayHops else { return }
    let eligible = eligibleMembers(for: store.groupChats[gIdx]).filter {
      isDispatchQualified(groupId: groupId, key: $0.key, dispatchAccountGens: dispatchAccountGens)
    }
    let parsed = parseAtMentions(res.reply, eligible: eligible)
    let nextKeys = parsed.keys.filter { !visited.contains($0) }.prefix(2)
    guard !nextKeys.isEmpty else { return }
    let relayedMedia = await captureRelayAttachments(from: res.member, expectedMsgId: msgId)
    for nk in nextKeys {
      guard !isGroupRunCancelled(groupId, expectedGen: expectedGen) else { return }
      guard isDispatchQualified(groupId: groupId, key: nk, dispatchAccountGens: dispatchAccountGens) else { continue }
      guard let curIdx = store.groupChats.firstIndex(where: { $0.id == groupId }) else { return }
      guard let nextM = eligible.first(where: { $0.key == nk }) else { continue }
      let nextMsgId = UUID().uuidString.lowercased()
      store.groupChats[curIdx].messages.append(GroupChatMessage(
        id: nextMsgId, role: "assistant", sender: nextM.key, senderName: nextM.alias,
        content: "", createdAtMs: nowMs(), status: "queued", targets: [], error: nil,
        stageLabel: relayedMedia.isEmpty ? "A2A 接力 #\(hopDepth + 1)" : "A2A 媒体接力 #\(hopDepth + 1)",
        hopDepth: hopDepth + 1, autoRoutedChannel: nil
      ))
      let nextMsgGen = messageTurnGen[nextMsgId] ?? 0
      persistAndEmit()
      let mediaNote = relayedMedia.isEmpty ? "" : "\n[已自动附带前序成员生成的 \(relayedMedia.count) 张图片]"
      let handoff = "前序成员「\(res.member.alias)」向你接力：\(mediaNote)\n---\n\(res.reply.prefix(3200))\n---\n原始问题：\(rawContent)"
      await runA2aChain(groupId: groupId, member: nextM, msgId: nextMsgId, rawContent: handoff, hopDepth: hopDepth + 1, visited: visited + [nk], autoCh: nil, attachments: relayedMedia, expectedGen: expectedGen, expectedMsgGen: nextMsgGen, dispatchAccountGens: dispatchAccountGens)
    }
  }

  private func runMemberTurnWithFailover(
    groupId: String,
    member: EligibleMember,
    msgId: String,
    rawContent: String,
    stageInstr: String?,
    hopDepth: Int,
    autoCh: String?,
    attachments: [GroupChatAttachment],
    expectedGen: Int,
    expectedMsgGen: Int,
    dispatchAccountGens: [String: Int],
    requireGroupMembership: Bool = true
  ) async -> (member: EligibleMember, reply: String)? {
    let msgGen = expectedMsgGen
    if isMessageTurnCancelled(groupId, msgId: msgId, expectedGen: expectedGen, expectedMsgGen: msgGen) { return nil }
    guard isDispatchQualified(groupId: groupId, key: member.key, dispatchAccountGens: dispatchAccountGens, requireGroupMembership: requireGroupMembership) else {
      let stillMember = !requireGroupMembership || (store.groupChats.first(where: { $0.id == groupId })?.members.contains(member.key) == true)
      if POC_GROUP_WEBVIEW_ENABLED && member.key.kind == "muse" && stillMember &&
          dispatchAccountGens[member.key.id] == generation(member.key.id) {
        updateMsg(groupId: groupId, msgId: msgId, status: "error", error: .some("账号当前不可用，已阻止发送"), persist: true, expectedMsgGen: msgGen)
      } else {
        retireDisqualifiedRowIfNeeded(groupId: groupId, msgId: msgId, expectedMsgGen: msgGen)
      }
      return nil
    }
    let expectedAccGen = member.key.kind == "muse" ? dispatchAccountGens[member.key.id] : dispatchAccountGens["ext:\(member.key.id)"]
    if let reply = await runSingleMemberTurn(
      groupId: groupId,
      member: member,
      msgId: msgId,
      rawContent: rawContent,
      stageInstr: stageInstr,
      hopDepth: hopDepth,
      attachments: attachments,
      expectedGen: expectedGen,
      expectedMsgGen: msgGen,
      expectedAccountGen: expectedAccGen,
      dispatchAccountGens: dispatchAccountGens,
      requireGroupMembership: requireGroupMembership
    ) {
      if isMessageTurnCancelled(groupId, msgId: msgId, expectedGen: expectedGen, expectedMsgGen: msgGen) { return nil }
      guard isDispatchQualified(groupId: groupId, key: member.key, dispatchAccountGens: dispatchAccountGens, requireGroupMembership: requireGroupMembership) else {
        retireDisqualifiedRowIfNeeded(groupId: groupId, msgId: msgId, expectedMsgGen: msgGen)
        return nil
      }
      stickyChannelAccount["\(groupId):\(member.key.kind)"] = member.key
      cooldownUntilMs.removeValue(forKey: member.key.keyId)
      return (member, reply)
    }
    // Checkpoint 4 (转派前): revocation / member removal / deletion ends directly without failover.
    if isMessageTurnCancelled(groupId, msgId: msgId, expectedGen: expectedGen, expectedMsgGen: msgGen) { return nil }
    guard isDispatchQualified(groupId: groupId, key: member.key, dispatchAccountGens: dispatchAccountGens, requireGroupMembership: requireGroupMembership) else {
      retireDisqualifiedRowIfNeeded(groupId: groupId, msgId: msgId, expectedMsgGen: msgGen)
      return nil
    }
    if POC_GROUP_WEBVIEW_ENABLED && member.key.kind == "muse" {
      // PoC: no automatic failover for Muse members. A failed turn may already have been
      // delivered in the dedicated view; resending via another account could
      // duplicate it. The error status set by runSingleMemberTurn stands.
      return nil
    }
    cooldownUntilMs[member.key.keyId] = nowMs() + AUTO_ROUTE_COOLDOWN_MS
    guard let ch = autoCh, let g = store.groupChats.first(where: { $0.id == groupId }) else { return nil }
    let failoverEligible = eligibleMembers(for: g).filter {
      isDispatchQualified(groupId: groupId, key: $0.key, dispatchAccountGens: dispatchAccountGens)
    }
    guard let nextM = try? pickAutoChannel(group: g, channel: ch, eligible: failoverEligible, excluded: [member.key]) else { return nil }
    if isMessageTurnCancelled(groupId, msgId: msgId, expectedGen: expectedGen, expectedMsgGen: msgGen) { return nil }
    lastAssignedMs[nextM.key.keyId] = nowMs()
    updateMsg(groupId: groupId, msgId: msgId, status: "queued", content: "", error: .some(nil), sender: nextM.key, senderName: nextM.alias, persist: true, expectedMsgGen: msgGen)
    let nextExpectedAccGen = nextM.key.kind == "muse" ? dispatchAccountGens[nextM.key.id] : dispatchAccountGens["ext:\(nextM.key.id)"]
    if let reply2 = await runSingleMemberTurn(
      groupId: groupId,
      member: nextM,
      msgId: msgId,
      rawContent: rawContent,
      stageInstr: stageInstr,
      hopDepth: hopDepth,
      attachments: attachments,
      expectedGen: expectedGen,
      expectedMsgGen: msgGen,
      expectedAccountGen: nextExpectedAccGen,
      dispatchAccountGens: dispatchAccountGens,
      requireGroupMembership: true
    ) {
      if isMessageTurnCancelled(groupId, msgId: msgId, expectedGen: expectedGen, expectedMsgGen: msgGen) { return nil }
      guard isDispatchQualified(groupId: groupId, key: nextM.key, dispatchAccountGens: dispatchAccountGens) else {
        retireDisqualifiedRowIfNeeded(groupId: groupId, msgId: msgId, expectedMsgGen: msgGen)
        return nil
      }
      stickyChannelAccount["\(groupId):\(nextM.key.kind)"] = nextM.key
      return (nextM, reply2)
    }
    return nil
  }

  private func retainGroupMember(_ busyKey: String) {
    inFlightGroupCounts[busyKey, default: 0] += 1
    busyMembers.insert(busyKey)
  }

  private func releaseGroupMember(_ busyKey: String) {
    let next = (inFlightGroupCounts[busyKey] ?? 1) - 1
    if next <= 0 {
      inFlightGroupCounts.removeValue(forKey: busyKey)
      busyMembers.remove(busyKey)
      if POC_GROUP_WEBVIEW_ENABLED && busyKey.hasPrefix("muse:") {
        // Final release re-arms idle release even if the turn-end timer fired
        // (and was deferred) while the account was still busy.
        scheduleGroupViewIdleRelease(accountId: String(busyKey.dropFirst("muse:".count)))
      }
    } else {
      inFlightGroupCounts[busyKey] = next
    }
    layoutWebViews()
  }

  private func wakeAndSettleGroupWebView(_ entry: WarmMuseView) async {
    let evalWake: () async -> Bool = {
      guard let raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.wakeGroupWebViewJs)) as? String,
            let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { return false }
      return (obj["connecting"] as? Bool) == true
    }
    let connecting = await evalWake()
    try? await Task.sleep(nanoseconds: groupWakeSettleDelayNs)
    if connecting {
      for _ in 0..<7 {
        if Task.isCancelled { return }
        try? await Task.sleep(nanoseconds: groupPollIntervalNs)
        if !(await evalWake()) { break }
      }
    }
  }

  private func runSingleMemberTurn(
    groupId: String,
    member: EligibleMember,
    msgId: String,
    rawContent: String,
    stageInstr: String?,
    hopDepth: Int,
    attachments: [GroupChatAttachment],
    expectedGen: Int,
    expectedMsgGen: Int = 0,
    expectedAccountGen: Int? = nil,
    dispatchAccountGens: [String: Int] = [:],
    requireGroupMembership: Bool = true
  ) async -> String? {
    if POC_GROUP_WEBVIEW_ENABLED && member.key.kind == "muse" && expectedAccountGen == nil {
      return nil
    }
    let sessionGenAtStart = expectedAccountGen ?? (member.key.kind == "muse" ? generation(member.key.id) : (externalAgentGenerations[member.key.id] ?? 0))
    let topicEpochAtStart = pendingTurnLedger.topicEpoch(forGroup: groupId)
    let effectiveDispatchGens: [String: Int] = dispatchAccountGens.isEmpty
      ? [member.key.id: sessionGenAtStart, "ext:\(member.key.id)": sessionGenAtStart]
      : dispatchAccountGens

    let isCancelled = { [weak self] () -> Bool in
      guard let self else { return true }
      if self.pendingTurnLedger.topicEpoch(forGroup: groupId) != topicEpochAtStart {
        return true
      }
      if member.key.kind == "muse" {
        if POC_GROUP_WEBVIEW_ENABLED && self.generation(member.key.id) != sessionGenAtStart {
          return true
        }
      } else if (self.externalAgentGenerations[member.key.id] ?? 0) != sessionGenAtStart {
        return true
      }
      if self.isMessageTurnCancelled(groupId, msgId: msgId, expectedGen: expectedGen, expectedMsgGen: expectedMsgGen) {
        return true
      }
      return !self.isDispatchQualified(
        groupId: groupId,
        key: member.key,
        dispatchAccountGens: effectiveDispatchGens,
        requireGroupMembership: requireGroupMembership
      )
    }

    let abortIfCancelledOrDisqualified = { [weak self] (flushFn: (() -> Void)?) -> Bool in
      guard let self else { return true }
      if self.isMessageTurnCancelled(groupId, msgId: msgId, expectedGen: expectedGen, expectedMsgGen: expectedMsgGen) ||
         self.pendingTurnLedger.topicEpoch(forGroup: groupId) != topicEpochAtStart {
        flushFn?()
        return true
      }
      if member.key.kind == "muse" {
        if POC_GROUP_WEBVIEW_ENABLED && self.generation(member.key.id) != sessionGenAtStart {
          flushFn?()
          return true
        }
      } else if (self.externalAgentGenerations[member.key.id] ?? 0) != sessionGenAtStart {
        self.retireDisqualifiedRowIfNeeded(groupId: groupId, msgId: msgId, expectedMsgGen: expectedMsgGen)
        return true
      }
      if !self.isDispatchQualified(
        groupId: groupId,
        key: member.key,
        dispatchAccountGens: effectiveDispatchGens,
        requireGroupMembership: requireGroupMembership
      ) {
        let stillMember = !requireGroupMembership || (self.store.groupChats.first(where: { $0.id == groupId })?.members.contains(member.key) == true)
        if POC_GROUP_WEBVIEW_ENABLED && member.key.kind == "muse" && stillMember && self.generation(member.key.id) == sessionGenAtStart {
          self.updateMsg(groupId: groupId, msgId: msgId, status: "error", error: .some("账号当前不可用，已阻止发送"), persist: true, expectedMsgGen: expectedMsgGen)
        } else {
          self.retireDisqualifiedRowIfNeeded(groupId: groupId, msgId: msgId, expectedMsgGen: expectedMsgGen)
        }
        return true
      }
      return false
    }

    guard !abortIfCancelledOrDisqualified(nil),
          store.groupChats.contains(where: { $0.id == groupId }) else { return nil }
    let busyKey = member.key.keyId
    retainGroupMember(busyKey)
    layoutWebViews()
    defer { releaseGroupMember(busyKey) }

    // Serialize turns targeting the exact same account so two prompts never collide in one tab
    while activeMemberTurns.contains(busyKey) {
      if abortIfCancelledOrDisqualified(nil) { return nil }
      try? await Task.sleep(nanoseconds: 250_000_000)
    }
    // Checkpoint 1 (等待后): re-verify original dispatch qualification before acquiring turn slot or view.
    if abortIfCancelledOrDisqualified(nil) { return nil }
    guard let g = store.groupChats.first(where: { $0.id == groupId }) else { return nil }

    activeMemberTurns.insert(busyKey)
    defer { activeMemberTurns.remove(busyKey) }
    if POC_GROUP_WEBVIEW_ENABLED && member.key.kind == "muse" {
      pendingTurnLedger.noteDedicatedViewAcquired(
        accountId: member.key.id,
        groupId: groupId,
        topicEpoch: topicEpochAtStart
      )
    }

    let eligible = eligibleMembers(for: g)
    let fp = "\(g.sharedContext)|\(g.sharedSkills.filter(\.enabled).map(\.name).joined(separator: ","))|\(g.memberRoles.first(where: { $0.member == member.key })?.role ?? "")"
    let syncKey = "\(groupId)|\(busyKey)"
    let includeK = member.key.kind != "muse" || groupContextSynced[syncKey] != fp
    let prompts = buildGroupMemberPrompt(group: g, memberKey: member.key, memberAlias: member.alias, eligible: eligible, rawUserContent: rawContent, stageInstruction: stageInstr, includeKnowledge: includeK, hopDepth: hopDepth)

    // Checkpoint 2 (发送前 - 传输/建视图前): verify qualification before transitioning to sending or calling transport/ensureGroupView.
    if abortIfCancelledOrDisqualified(nil) { return nil }
    updateMsg(groupId: groupId, msgId: msgId, status: "sending", error: .some(nil), expectedMsgGen: expectedMsgGen)

    do {
      if member.key.kind == "api" || member.key.kind == "cli" {
        if abortIfCancelledOrDisqualified(nil) { return nil }
        guard let ext = store.externalAgents.first(where: { $0.id == member.key.id }) else {
          retireDisqualifiedRowIfNeeded(groupId: groupId, msgId: msgId, expectedMsgGen: expectedMsgGen, reason: "外部成员已被删除")
          return nil
        }
        let memberKind = member.key.kind
        let memberId = member.key.id
        let extId = ext.id
        let extName = ext.name
        let extModel = ext.model
        let reply: String
        if ext.kind == "openai_api" {
          reply = try await executeOpenAiApiTurn(agent: ext, systemPrompt: prompts.systemPrompt, userPrompt: prompts.userPrompt, attachments: attachments, onProgress: { [weak self] partial in
            Task { @MainActor in
              // Checkpoint 3 (回调写入): drop late progress immediately if cancelled or disqualified.
              guard let self,
                    self.pendingTurnLedger.topicEpoch(forGroup: groupId) == topicEpochAtStart,
                    (self.externalAgentGenerations[memberId] ?? 0) == sessionGenAtStart,
                    !self.isMessageTurnCancelled(groupId, msgId: msgId, expectedGen: expectedGen, expectedMsgGen: expectedMsgGen),
                    self.isDispatchQualified(
                      groupId: groupId,
                      key: MemberKey(kind: memberKind, id: memberId),
                      dispatchAccountGens: effectiveDispatchGens,
                      requireGroupMembership: requireGroupMembership
                    ) else { return }
              self.updateMsg(groupId: groupId, msgId: msgId, status: "streaming", content: partial, expectedMsgGen: expectedMsgGen)
            }
          }, onUsage: { [weak self] usage in
            Task { @MainActor in
              guard let self,
                    self.pendingTurnLedger.topicEpoch(forGroup: groupId) == topicEpochAtStart,
                    (self.externalAgentGenerations[memberId] ?? 0) == sessionGenAtStart,
                    !self.isMessageTurnCancelled(groupId, msgId: msgId, expectedGen: expectedGen, expectedMsgGen: expectedMsgGen),
                    self.isDispatchQualified(
                      groupId: groupId,
                      key: MemberKey(kind: memberKind, id: memberId),
                      dispatchAccountGens: effectiveDispatchGens,
                      requireGroupMembership: requireGroupMembership
                    ) else { return }
              self.usageTracker.recordByok(
                source: "group_chat",
                providerId: extId,
                providerName: extName,
                model: extModel,
                inputTokens: usage.inputTokens,
                outputTokens: usage.outputTokens,
                totalTokens: usage.totalTokens,
                exact: usage.exact
              )
              self.emitSnapshot()
            }
          })
        } else {
          reply = try await executeLocalCliTurn(agent: ext, fullPrompt: prompts.combinedWebPrompt) { [weak self] partial in
            Task { @MainActor in
              // Checkpoint 3 (回调写入): drop late progress immediately if cancelled or disqualified.
              guard let self,
                    self.pendingTurnLedger.topicEpoch(forGroup: groupId) == topicEpochAtStart,
                    (self.externalAgentGenerations[memberId] ?? 0) == sessionGenAtStart,
                    !self.isMessageTurnCancelled(groupId, msgId: msgId, expectedGen: expectedGen, expectedMsgGen: expectedMsgGen),
                    self.isDispatchQualified(
                      groupId: groupId,
                      key: MemberKey(kind: memberKind, id: memberId),
                      dispatchAccountGens: effectiveDispatchGens,
                      requireGroupMembership: requireGroupMembership
                    ) else { return }
              self.updateMsg(groupId: groupId, msgId: msgId, status: "streaming", content: partial, expectedMsgGen: expectedMsgGen)
            }
          }
        }
        if abortIfCancelledOrDisqualified(nil) { return nil }
        updateMsg(groupId: groupId, msgId: msgId, status: "done", content: reply, error: .some(nil), persist: true, expectedMsgGen: expectedMsgGen)
        return reply
      }

      if abortIfCancelledOrDisqualified(nil) { return nil }
      let entry: WarmMuseView
      if POC_GROUP_WEBVIEW_ENABLED {
        // PoC: group turns run only in the dedicated view. If it cannot be
        // created or never becomes ready, fail closed below — never fall
        // back to the account's main chat view.
        entry = try ensureGroupView(member.key.id)
      } else {
        entry = try await ensureAccountView(member.key.id, foreground: false)
      }
      setBackgroundSuspended(entry, false)
      layoutWebViews() // Keep active group-chat WKWebView unhidden behind uiWebView so macOS WebKit does not throttle JS/DOM!
      defer {
        entry.lastUsedMs = nowMs()
        if POC_GROUP_WEBVIEW_ENABLED {
          scheduleGroupViewIdleRelease(accountId: member.key.id)
        } else if !entry.isForeground && store.settings.pauseBackgroundConnections {
          scheduleBackgroundHibernate(for: entry, delaySeconds: 2.5)
        }
      }
      for _ in 0..<60 where !entry.ready {
        if abortIfCancelledOrDisqualified(nil) { return nil }
        if POC_GROUP_WEBVIEW_ENABLED && groupPool[member.key.id] !== entry { break }
        try? await Task.sleep(nanoseconds: 350_000_000)
      }
      if POC_GROUP_WEBVIEW_ENABLED && !entry.ready {
        if abortIfCancelledOrDisqualified(nil) { return nil }
        updateMsg(groupId: groupId, msgId: msgId, status: "error", error: .some("群聊专用视图未就绪（PoC），已阻止发送以免污染主聊天，请重试"), persist: true, expectedMsgGen: expectedMsgGen)
        return nil
      }

      await wakeAndSettleGroupWebView(entry)
      if abortIfCancelledOrDisqualified(nil) { return nil }
      let host = entry.webView.url?.host ?? "muse.ai"
      let adapter = resolveAdapterForHost(store.siteAdapterOverrides, host: host)

      let pocMuseMember = POC_GROUP_WEBVIEW_ENABLED && member.key.kind == "muse"
      let turnSlot = GroupSession.PendingTurnLedger.SlotKey(
        accountId: member.key.id,
        groupId: groupId,
        topicEpoch: topicEpochAtStart
      )

      func evalJsonObj(_ js: String) async -> [String: Any]? {
        let source = sessionSource(member.key.id, for: entry.webView)
        guard !pocMuseMember || source != nil, !isCancelled(),
              let raw = (try? await entry.webView.evaluateJavaScript(js)) as? String,
              !pocMuseMember || source == sessionSource(member.key.id, for: entry.webView),
              let parsed = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { return nil }
        return parsed
      }

      // Evaluates sendJs while distinguishing "never called WKWebView" from
      // "called WKWebView and received an explicit pre-submit rejection even if cancelled mid-await".
      func evalSendAttemptJs(_ js: String) async -> (calledPage: Bool, receipt: [String: Any]?) {
        let source = sessionSource(member.key.id, for: entry.webView)
        guard (!pocMuseMember || source != nil), !isCancelled() else {
          return (false, nil)
        }
        guard let raw = (try? await entry.webView.evaluateJavaScript(js)) as? String,
              (!pocMuseMember || source == sessionSource(member.key.id, for: entry.webView)),
              let parsed = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
          return (true, nil)
        }
        return (true, parsed)
      }

      func saveThreadBinding(_ url: String) {
        if isCancelled() { return }
        guard let gIdx = store.groupChats.firstIndex(where: { $0.id == groupId }) else { return }
        if let bIdx = store.groupChats[gIdx].threadBindings.firstIndex(where: { $0.member == member.key }) {
          if store.groupChats[gIdx].threadBindings[bIdx].threadUrl == url { return }
          store.groupChats[gIdx].threadBindings[bIdx] = GroupThreadBinding(member: member.key, threadUrl: url, updatedAtMs: nowMs())
        } else {
          store.groupChats[gIdx].threadBindings.append(GroupThreadBinding(member: member.key, threadUrl: url, updatedAtMs: nowMs()))
        }
        _ = persistAndEmit()
      }

      func reconcilePlaceholderIfNeeded(_ ph: GroupSession.PendingTurnLedger.PlaceholderCreate) async -> GroupSession.PendingTurnLedger.PreSendDecision {
        let curSrc = sessionSource(member.key.id, for: entry.webView)
        let curGen = generation(member.key.id)
        let mainIds = knownMainChatThreadIds(for: member.key.id)
        if ph.awaitingUnsubmittedCleanup {
          return pendingTurnLedger.applyPlaceholderReconciliation(
            slot: turnSlot,
            jobId: ph.jobId,
            observation: .unsettled,
            currentSource: curSrc,
            currentAccountGen: curGen,
            mainChatThreadIds: mainIds,
            evidenceProvider: siteEvidenceProvider,
            persist: persistThreadLedger
          )
        }
        let leaseIntact = pendingTurnLedger.isExclusiveLeaseIntact(
          jobId: ph.jobId,
          attemptSeq: ph.attemptSeq,
          currentSource: curSrc,
          currentAccountGen: curGen,
          expectedSessionGen: ph.sessionGen
        )
        var observation: GroupSession.PendingTurnLedger.PageObservation = .unsettled
        if leaseIntact && ph.observedUserId == nil {
          let recJs = MuseScripts.buildReconcilePendingGroupJobJs(
            jobId: ph.jobId,
            expectedPath: "",
            sessionGen: sessionGenAtStart,
            baselineMessageIds: [],
            knownEmptyThread: true,
            sameDocumentSource: true,
            exclusiveLeaseIntact: true
          )
          if let obj = await evalJsonObj(recJs),
             (obj["ok"] as? Bool) == true,
             (obj["status"] as? String) == "revoked_before_submit" {
            observation = .revokedBeforeSubmit
          }
        }
        if observation == .unsettled, let actionId = ph.createActionId, !actionId.isEmpty {
          let phOp = GroupSession.SubmitOperationKey(
            accountId: turnSlot.accountId,
            groupId: turnSlot.groupId,
            topicEpoch: turnSlot.topicEpoch,
            sessionGen: ph.sessionGen,
            jobId: ph.jobId,
            attemptSeq: ph.attemptSeq
          )
          let subEv = pendingTurnLedger.evaluateSubmissionEvidence(
            operation: phOp,
            expectedFormalThreadId: nil,
            expectedCreateActionId: actionId,
            provider: siteEvidenceProvider
          )
          if case .verified(let verifiedSub) = subEv {
            let recJs = MuseScripts.buildReconcilePendingGroupJobJs(
              jobId: ph.jobId,
              expectedPath: "/thread/\(verifiedSub.formalThreadId)",
              sessionGen: sessionGenAtStart,
              baselineMessageIds: [],
              knownEmptyThread: true,
              sameDocumentSource: leaseIntact,
              exclusiveLeaseIntact: leaseIntact,
              verifiedUserId: verifiedSub.userId
            )
            if let obj = await evalJsonObj(recJs),
               (obj["ok"] as? Bool) == true,
               (obj["status"] as? String) == "confirmed_in_dom" {
              observation = .confirmedUserTurn(
                userId: (obj["confirmedUserId"] as? String) ?? "",
                firstAssistantId: obj["firstAssistantId"] as? String,
                tailRowId: (obj["tailRowId"] as? String) ?? "",
                tailRowRole: (obj["tailRowRole"] as? String) ?? "",
                threadId: obj["currentThreadId"] as? String,
                turnAssistantIds: obj["turnAssistantIds"] as? [String],
                observedUserText: obj["observedUserText"] as? String
              )
            }
          }
        }
        return pendingTurnLedger.applyPlaceholderReconciliation(
          slot: turnSlot,
          jobId: ph.jobId,
          observation: observation,
          currentSource: sessionSource(member.key.id, for: entry.webView),
          currentAccountGen: generation(member.key.id),
          mainChatThreadIds: mainIds,
          evidenceProvider: siteEvidenceProvider,
          persist: persistThreadLedger
        )
      }

      func reconcileFormalIfNeeded(
        formalThreadId: String,
        pending: GroupSession.PendingTurnLedger.PendingAttempt,
        expectedPath: String
      ) async -> GroupSession.PendingTurnLedger.PreSendDecision {
        if pending.awaitingUnsubmittedCleanup {
          return pendingTurnLedger.applyFormalReconciliation(
            slot: turnSlot,
            formalThreadId: formalThreadId,
            jobId: pending.jobId,
            observation: .unsettled,
            currentSource: sessionSource(member.key.id, for: entry.webView),
            currentAccountGen: generation(member.key.id),
            evidenceProvider: siteEvidenceProvider,
            persist: persistThreadLedger
          )
        }
        let pendingOp = GroupSession.SubmitOperationKey(
          accountId: turnSlot.accountId,
          groupId: turnSlot.groupId,
          topicEpoch: turnSlot.topicEpoch,
          sessionGen: pending.sessionGen,
          jobId: pending.jobId,
          attemptSeq: pending.attemptSeq
        )
        for tick in 0..<8 {
          if isCancelled() { return .blockedUnsettled }
          let curSrc = sessionSource(member.key.id, for: entry.webView)
          let leaseIntact = pendingTurnLedger.isExclusiveLeaseIntact(
            jobId: pending.jobId,
            attemptSeq: pending.attemptSeq,
            currentSource: curSrc,
            currentAccountGen: generation(member.key.id),
            expectedSessionGen: pending.sessionGen
          )
          let subEv = pendingTurnLedger.evaluateSubmissionEvidence(
            operation: pendingOp,
            expectedFormalThreadId: formalThreadId,
            expectedCreateActionId: nil,
            provider: siteEvidenceProvider
          )
          let verifiedUid: String = {
            if case .verified(let rec) = subEv { return rec.userId }
            return ""
          }()
          let recJs = MuseScripts.buildReconcilePendingGroupJobJs(
            jobId: pending.jobId,
            expectedPath: expectedPath,
            sessionGen: sessionGenAtStart,
            baselineMessageIds: pending.baselineIds,
            knownEmptyThread: pending.knownEmptyThread,
            sameDocumentSource: leaseIntact,
            exclusiveLeaseIntact: leaseIntact,
            verifiedUserId: verifiedUid
          )
          guard let obj = await evalJsonObj(recJs), (obj["ok"] as? Bool) == true else {
            return pendingTurnLedger.applyFormalReconciliation(
              slot: turnSlot,
              formalThreadId: formalThreadId,
              jobId: pending.jobId,
              observation: .unsettled,
              currentSource: sessionSource(member.key.id, for: entry.webView),
              currentAccountGen: generation(member.key.id),
              evidenceProvider: siteEvidenceProvider,
              persist: persistThreadLedger
            )
          }
          let st = (obj["status"] as? String) ?? "unsettled"
          if st == "hydrating_baseline" && tick < 7 {
            try? await Task.sleep(nanoseconds: 350_000_000)
            continue
          }
          let observation: GroupSession.PendingTurnLedger.PageObservation
          if st == "revoked_before_submit" {
            observation = .revokedBeforeSubmit
          } else if st == "confirmed_in_dom" {
            observation = .confirmedUserTurn(
              userId: (obj["confirmedUserId"] as? String) ?? "",
              firstAssistantId: obj["firstAssistantId"] as? String,
              tailRowId: (obj["tailRowId"] as? String) ?? "",
              tailRowRole: (obj["tailRowRole"] as? String) ?? "",
              threadId: obj["currentThreadId"] as? String,
              turnAssistantIds: obj["turnAssistantIds"] as? [String],
              observedUserText: obj["observedUserText"] as? String
            )
          } else {
            observation = .unsettled
          }
          return pendingTurnLedger.applyFormalReconciliation(
            slot: turnSlot,
            formalThreadId: formalThreadId,
            jobId: pending.jobId,
            observation: observation,
            currentSource: sessionSource(member.key.id, for: entry.webView),
            currentAccountGen: generation(member.key.id),
            evidenceProvider: siteEvidenceProvider,
            persist: persistThreadLedger
          )
        }
        return pendingTurnLedger.applyFormalReconciliation(
          slot: turnSlot,
          formalThreadId: formalThreadId,
          jobId: pending.jobId,
          observation: .unsettled,
          currentSource: sessionSource(member.key.id, for: entry.webView),
          currentAccountGen: generation(member.key.id),
          evidenceProvider: siteEvidenceProvider,
          persist: persistThreadLedger
        )
      }

      var boundThreadUrl: String? = store.groupChats
        .first(where: { $0.id == groupId })?
        .threadBindings
        .first(where: { $0.member == member.key })
        .flatMap { GroupThreadHelper.normalizeGroupThreadUrl($0.threadUrl, patterns: adapter.threadUrlPatterns) }
      var boundFormalTid: String? = boundThreadUrl.flatMap { GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: $0) }
      var beforeFormalTid: String? = nil
      var activeCreateActionId: String? = nil
      var preSendProbedMessageIds: [String] = []
      var expectedNewThread = false
      var confirmedNewThreadPath = ""
      // PoC: a Muse member always requires target-site + side-chat
      // confirmation; a non-Muse landing page must not skip the gate.
      let isMuseTarget = pocMuseMember || GroupThreadHelper.isMuseHost(host)
      var sideChatConfirmed = !isMuseTarget
      var sideChatFailReason = ""
      if pocMuseMember && !GroupThreadHelper.isMuseHost(host) && boundThreadUrl == nil {
        sideChatFailReason = "专用视图不在 Muse 站点（\(host)），已阻止发送以免污染主聊天"
      }
      let probeJs = MuseScripts.buildGroupThreadProbeJs(adapter: adapter)

      if pocMuseMember {
        let preNavDecision = pendingTurnLedger.checkBeforeSend(
          slot: turnSlot,
          boundFormalThreadId: boundFormalTid,
          mainChatThreadIds: knownMainChatThreadIds(for: member.key.id),
          currentSource: sessionSource(member.key.id, for: entry.webView),
          currentAccountGen: generation(member.key.id)
        )
        switch preNavDecision {
        case .blockedOwnershipConflict(let reason):
          updateMsg(groupId: groupId, msgId: msgId, status: "error", content: "", error: .some(reason), persist: true, expectedMsgGen: expectedMsgGen)
          return nil
        case .needsPlaceholderReconciliation(let ph):
          let resolved = await reconcilePlaceholderIfNeeded(ph)
          if abortIfCancelledOrDisqualified(nil) { return nil }
          guard case .allow(let promotedTid, _, _, _) = resolved else {
            let phErr = pendingTurnLedger.hasPendingUnsubmittedCleanup(slot: turnSlot, formalThreadId: nil)
              ? "上一轮明确未发送记录清理写盘失败（PoC），写盘恢复前已阻止新发送尝试"
              : "上一轮新建旁聊归属与回执尚未独立确认（PoC），已阻止跨群绑定或再次提交，请检查专属旁聊"
            updateMsg(groupId: groupId, msgId: msgId, status: "error", content: "", error: .some(phErr), persist: true, expectedMsgGen: expectedMsgGen)
            return nil
          }
          if let tid = promotedTid, !tid.isEmpty {
            let ownedUrl = "https://muse.ai/thread/\(tid)"
            boundThreadUrl = ownedUrl
            boundFormalTid = tid
            saveThreadBinding(ownedUrl)
          }
        case .allow(let ownedTid, _, _, _):
          if boundThreadUrl == nil, let tid = ownedTid, !tid.isEmpty {
            let ownedUrl = "https://muse.ai/thread/\(tid)"
            boundThreadUrl = ownedUrl
            boundFormalTid = tid
            saveThreadBinding(ownedUrl)
          }
        case .needsFormalReconciliation(let ownedTid, _, _):
          if boundThreadUrl == nil, !ownedTid.isEmpty {
            let ownedUrl = "https://muse.ai/thread/\(ownedTid)"
            boundThreadUrl = ownedUrl
            boundFormalTid = ownedTid
            saveThreadBinding(ownedUrl)
          }
        case .blockedUnsettled:
          updateMsg(groupId: groupId, msgId: msgId, status: "error", content: "", error: .some("上一轮发送回执未确认（PoC），已阻止再次注入或自动补发，请待专属旁聊加载确认后手动重试"), persist: true, expectedMsgGen: expectedMsgGen)
          return nil
        }
      }

      if let existingBound = boundThreadUrl {
        let probe = (await evalJsonObj(probeJs)) ?? [:]
        let wvUrlStr = entry.webView.url?.absoluteString ?? ""
        let curUrl = GroupThreadHelper.captureThreadUrl(
          wvUrl: wvUrlStr,
          jsLocationHref: probe["url"] as? String,
          anchored: true,
          patterns: adapter.threadUrlPatterns
        ) ?? GroupThreadHelper.probeThreadUrl(probe: probe, patterns: adapter.threadUrlPatterns)
          ?? (probe["url"] as? String)
          ?? wvUrlStr
        if !GroupThreadHelper.boundThreadUrlMismatch(currentUrl: curUrl, boundThreadUrl: existingBound) {
          sideChatConfirmed = true
          preSendProbedMessageIds = (probe["messageIds"] as? [String]) ?? []
          if pocMuseMember,
             let formalTid = boundFormalTid,
             pendingTurnLedger.hasValidFirstSendPermit(
               slot: turnSlot,
               target: .directFormalThread(formalTid),
               currentSource: sessionSource(member.key.id, for: entry.webView),
               currentAccountGen: generation(member.key.id)
             ) {
            confirmedNewThreadPath = URL(string: existingBound)?.path ?? "/thread/\(formalTid)"
          }
        } else {
          if pocMuseMember { pendingTurnLedger.noteViewNavigation(accountId: member.key.id) }
          let retJs = MuseScripts.buildGroupReturnToThreadJs(boundThreadUrl: existingBound)
          var arrived = false
          for _ in 0..<2 {
            if abortIfCancelledOrDisqualified(nil) { return nil }
            _ = await evalJsonObj(retJs)
            try? await Task.sleep(nanoseconds: 650_000_000)
            let p2 = (await evalJsonObj(probeJs)) ?? [:]
            let u2 = GroupThreadHelper.captureThreadUrl(
              wvUrl: entry.webView.url?.absoluteString ?? "",
              jsLocationHref: p2["url"] as? String,
              anchored: true,
              patterns: adapter.threadUrlPatterns
            ) ?? GroupThreadHelper.probeThreadUrl(probe: p2, patterns: adapter.threadUrlPatterns)
              ?? (p2["url"] as? String)
              ?? ""
            if !GroupThreadHelper.boundThreadUrlMismatch(currentUrl: u2, boundThreadUrl: existingBound) {
              arrived = true
              preSendProbedMessageIds = (p2["messageIds"] as? [String]) ?? []
              break
            }
          }
          if !arrived, let targetUrl = URL(string: existingBound) {
            if pocMuseMember { pendingTurnLedger.noteViewNavigation(accountId: member.key.id) }
            entry.ready = false
            entry.webView.load(URLRequest(url: targetUrl))
            for _ in 0..<35 where !entry.ready {
              if abortIfCancelledOrDisqualified(nil) { return nil }
              try? await Task.sleep(nanoseconds: 350_000_000)
            }
            if abortIfCancelledOrDisqualified(nil) { return nil }
            try? await Task.sleep(nanoseconds: 400_000_000)
            let pFinal = (await evalJsonObj(probeJs)) ?? [:]
            let uFinal = GroupThreadHelper.captureThreadUrl(
              wvUrl: entry.webView.url?.absoluteString ?? "",
              jsLocationHref: pFinal["url"] as? String,
              anchored: true,
              patterns: adapter.threadUrlPatterns
            ) ?? GroupThreadHelper.probeThreadUrl(probe: pFinal, patterns: adapter.threadUrlPatterns)
              ?? (pFinal["url"] as? String)
              ?? ""
            if !GroupThreadHelper.boundThreadUrlMismatch(currentUrl: uFinal, boundThreadUrl: existingBound) {
              arrived = true
              preSendProbedMessageIds = (pFinal["messageIds"] as? [String]) ?? []
            }
          }
          if arrived {
            sideChatConfirmed = true
          } else {
            sideChatFailReason = "未能切回已绑定的专属副聊天室，已阻止发送以免污染主聊天"
          }
        }
      } else if isMuseTarget && GroupThreadHelper.isMuseHost(host) {
        // Wait for React SPA hydration during concurrent cold starts before locating side-chat controls.
        var probe: [String: Any] = [:]
        for _ in 0..<20 {
          if abortIfCancelledOrDisqualified(nil) { return nil }
          probe = (await evalJsonObj(probeJs)) ?? [:]
          if (probe["loggedOut"] as? Bool) == true {
            sideChatFailReason = "该账号登录态已失效，请前往工作台重新登录"
            break
          }
          if (probe["hasComposer"] as? Bool) == true {
            break
          }
          try? await Task.sleep(nanoseconds: groupSendRetryDelayNs)
        }
        if abortIfCancelledOrDisqualified(nil) { return nil }
        if sideChatFailReason.isEmpty {
          let initialPath = ((probe["pathname"] as? String) ?? entry.webView.url?.path ?? "").lowercased()
          if pocMuseMember,
             initialPath.range(of: #"^/(thread|c|chat|s)/(new|new-chat|new_chat|create|draft)(/|$)"#, options: .regularExpression) != nil,
             let retainedPhPermit = pendingTurnLedger.validPlaceholderFirstSendPermit(
               slot: turnSlot,
               currentSource: sessionSource(member.key.id, for: entry.webView),
               currentAccountGen: generation(member.key.id)
             ) {
            // Reuse unconsumed same-document placeholder first-send permit retained after explicit pre-submit revocation.
            activeCreateActionId = retainedPhPermit.operation.createActionId
            beforeFormalTid = retainedPhPermit.beforeThreadId
            expectedNewThread = true
            sideChatConfirmed = true
          } else if !pocMuseMember, let adopted = GroupThreadHelper.canAdoptCurrentEmptyThread(probe: probe, patterns: adapter.threadUrlPatterns) {
            boundThreadUrl = adopted
            boundFormalTid = GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: adopted)
            confirmedNewThreadPath = URL(string: adopted)?.path ?? ""
            saveThreadBinding(adopted)
            sideChatConfirmed = true
          } else {
            let beforeFormal = GroupThreadHelper.probeThreadUrl(probe: probe, patterns: adapter.threadUrlPatterns)
            let beforePath = (probe["pathname"] as? String) ?? ""
            beforeFormalTid = GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: beforeFormal)
              ?? GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: beforePath)
              ?? GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: entry.webView.url?.absoluteString)
            confirmedNewThreadPath = ""
            let newClickJs = MuseScripts.buildGroupNewThreadClickJs(adapter: adapter)

            if pocMuseMember {
              // Pre-register creation action and initial document source BEFORE clicking new-chat.
              if let initialCreateSrc = sessionSource(member.key.id, for: entry.webView),
                 initialCreateSrc.generation == sessionGenAtStart {
                let createActionId = "create_\(UUID().uuidString.prefix(8))"
                let createOp = GroupSession.CreateOperationKey(
                  accountId: member.key.id,
                  groupId: groupId,
                  topicEpoch: topicEpochAtStart,
                  sessionGen: sessionGenAtStart,
                  createActionId: createActionId,
                  source: initialCreateSrc
                )
                let pocNewClickJs = MuseScripts.buildGroupNewThreadClickJs(
                  adapter: adapter,
                  createAccountId: member.key.id,
                  createGroupId: groupId,
                  createTopicEpoch: topicEpochAtStart,
                  createSessionGen: sessionGenAtStart,
                  createActionId: createActionId,
                  createDocumentBinding: initialCreateSrc.document.uuidString,
                  beforeThreadId: beforeFormalTid ?? ""
                )
                func retireInPageCreateAction() {
                  entry.webView.evaluateJavaScript(
                    "window.__museGroupEvidence?.retireCreation?.(\(MuseScripts.jsonString(createActionId)));",
                    completionHandler: nil
                  )
                }
                if !pendingTurnLedger.beginCreateAction(
                  slot: turnSlot,
                  operation: createOp,
                  currentAccountGen: generation(member.key.id)
                ) {
                  sideChatFailReason = "当前槽位已存在绑定或未决创建（PoC），已阻止重复点击新建"
                }

                if sideChatFailReason.isEmpty {
                  var clickTriggered = false
                  // Review #6587823773: category/count-only wait diagnostics (no text, ids or URLs).
                  var createDiag = GroupSession.CreationWaitDiagnostics()
                  for attempt in 0..<4 {
                    if abortIfCancelledOrDisqualified(nil) {
                      pendingTurnLedger.clearCreateAction(slot: turnSlot, matching: createOp)
                      retireInPageCreateAction()
                      return nil
                    }
                    guard sessionSource(member.key.id, for: entry.webView) == initialCreateSrc,
                          generation(member.key.id) == sessionGenAtStart else {
                      pendingTurnLedger.clearCreateAction(slot: turnSlot, matching: createOp)
                      retireInPageCreateAction()
                      sideChatFailReason = "点击新建前页面文档来源或代次已变化（PoC），已停止新建"
                      break
                    }
                    if attempt > 0 {
                      _ = await evalJsonObj(MuseScripts.relayOpenSideChatsJs)
                      try? await Task.sleep(nanoseconds: 650_000_000)
                      if abortIfCancelledOrDisqualified(nil) {
                        pendingTurnLedger.clearCreateAction(slot: turnSlot, matching: createOp)
                        retireInPageCreateAction()
                        return nil
                      }
                      guard sessionSource(member.key.id, for: entry.webView) == initialCreateSrc,
                            generation(member.key.id) == sessionGenAtStart else {
                        pendingTurnLedger.clearCreateAction(slot: turnSlot, matching: createOp)
                        retireInPageCreateAction()
                        sideChatFailReason = "展开侧栏期间页面文档来源或代次已变化（PoC），已停止新建"
                        break
                      }
                    }

                    var clickRes = await evalJsonObj(pocNewClickJs)
                    createDiag.clickAttempts += 1
                    if (clickRes?["armRejected"] as? Bool) == true {
                      // The page refused to arm this creation and returned BEFORE dispatching any click:
                      // definitively not clicked. Stop here (no re-click, no wait) with an explicit stage.
                      createDiag.clickResult = .armRejected
                      break
                    }
                    var explicitlyUntriggered = (clickRes?["ok"] as? Bool) == true && (clickRes?["clicked"] as? Bool) == false
                    if explicitlyUntriggered {
                      _ = await evalJsonObj(MuseScripts.relayOpenSideChatsJs)
                      try? await Task.sleep(nanoseconds: 550_000_000)
                      if abortIfCancelledOrDisqualified(nil) {
                        pendingTurnLedger.clearCreateAction(slot: turnSlot, matching: createOp)
                        retireInPageCreateAction()
                        return nil
                      }
                      guard sessionSource(member.key.id, for: entry.webView) == initialCreateSrc,
                            generation(member.key.id) == sessionGenAtStart else {
                        pendingTurnLedger.clearCreateAction(slot: turnSlot, matching: createOp)
                        retireInPageCreateAction()
                        sideChatFailReason = "展开侧栏期间页面文档来源或代次已变化（PoC），已停止新建"
                        break
                      }
                      clickRes = await evalJsonObj(pocNewClickJs)
                      createDiag.clickAttempts += 1
                      if (clickRes?["armRejected"] as? Bool) == true {
                        createDiag.clickResult = .armRejected
                        break
                      }
                      explicitlyUntriggered = (clickRes?["ok"] as? Bool) == true && (clickRes?["clicked"] as? Bool) == false
                    }

                    if !explicitlyUntriggered {
                      // Once triggered (or indeterminate return), NEVER re-click new-chat; only wait read-only on this single action.
                      createDiag.clickResult = (clickRes?["clicked"] as? Bool) == true ? .clicked : .indeterminate
                      clickTriggered = true
                      expectedNewThread = true
                      break
                    }
                    createDiag.clickResult = .notFound
                    try? await Task.sleep(nanoseconds: 700_000_000)
                  }

                  if clickTriggered {
                    for _ in 0..<12 {
                      if abortIfCancelledOrDisqualified(nil) {
                        pendingTurnLedger.clearCreateAction(slot: turnSlot, matching: createOp)
                        retireInPageCreateAction()
                        return nil
                      }
                      try? await Task.sleep(nanoseconds: groupCreatePollIntervalNs)
                      if abortIfCancelledOrDisqualified(nil) {
                        pendingTurnLedger.clearCreateAction(slot: turnSlot, matching: createOp)
                        retireInPageCreateAction()
                        return nil
                      }
                      let curGen = generation(member.key.id)
                      guard let curSrc = sessionSource(member.key.id, for: entry.webView),
                            curSrc == initialCreateSrc,
                            curGen == sessionGenAtStart else {
                        pendingTurnLedger.clearCreateAction(slot: turnSlot, matching: createOp)
                        retireInPageCreateAction()
                        sideChatFailReason = "等待新建旁聊凭据期间页面文档来源或会话代次已变化（PoC），已停止绑定与发送"
                        break
                      }
                      createDiag.polls += 1
                      guard let p2 = await evalJsonObj(probeJs), (p2["ok"] as? Bool) == true else {
                        createDiag.probeFail += 1
                        if sessionSource(member.key.id, for: entry.webView) != initialCreateSrc ||
                           generation(member.key.id) != sessionGenAtStart {
                          pendingTurnLedger.clearCreateAction(slot: turnSlot, matching: createOp)
                          retireInPageCreateAction()
                          sideChatFailReason = "探测新建旁聊期间页面文档来源或会话代次已变化（PoC），已停止绑定与发送"
                          break
                        }
                        continue
                      }
                      createDiag.probeOk += 1
                      let afterFormal = GroupThreadHelper.probeThreadUrl(probe: p2, patterns: adapter.threadUrlPatterns)
                      let curPath = ((p2["pathname"] as? String) ?? "").lowercased()
                      let rawCandidateTid = afterFormal.flatMap { GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: $0) }
                        ?? GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: curPath)
                      // Ignore pre-transition `beforeFormalTid` while SPA route is still updating.
                      let candidateTid = (rawCandidateTid != nil && rawCandidateTid == beforeFormalTid) ? nil : rawCandidateTid
                      if GroupSession.PendingTurnLedger.isPlaceholderRoutePath(curPath) { createDiag.placeholderPathReads += 1 }
                      if candidateTid != nil { createDiag.formalCandidateReads += 1 }

                      let gateDecision = pendingTurnLedger.evaluateCreationGate(
                        slot: turnSlot,
                        operation: createOp,
                        currentSource: curSrc,
                        currentAccountGen: curGen,
                        currentPathname: curPath,
                        candidateFormalThreadId: candidateTid,
                        beforeThreadId: beforeFormalTid,
                        mainChatThreadIds: knownMainChatThreadIds(for: member.key.id),
                        evidenceProvider: siteEvidenceProvider,
                        persist: persistThreadLedger
                      )
                      createDiag.recordGate(gateDecision)
                      var abortedCreationWait = false
                      switch gateDecision {
                      case .boundDirectFormalThread(let tid):
                        let newU = afterFormal ?? "https://muse.ai/thread/\(tid)"
                        boundThreadUrl = newU
                        boundFormalTid = tid
                        activeCreateActionId = createActionId
                        confirmedNewThreadPath = URL(string: newU)?.path ?? "/thread/\(tid)"
                        saveThreadBinding(newU)
                        sideChatConfirmed = true
                      case .permittedDedicatedPlaceholder(let actionId):
                        activeCreateActionId = actionId
                        sideChatConfirmed = true
                      case .waitReadOnly:
                        break
                      case .rejected(let reason):
                        pendingTurnLedger.clearCreateAction(slot: turnSlot, matching: createOp)
                        sideChatFailReason = reason
                        abortedCreationWait = true
                      }
                      if sideChatConfirmed || abortedCreationWait { break }
                    }
                  }
                  if !sideChatConfirmed {
                    pendingTurnLedger.clearCreateAction(slot: turnSlot, matching: createOp)
                    // Read-only, category/count-only snapshot; never confirms or relaxes the creation.
                    createDiag.site = GroupSession.CreationWaitDiagnostics.SiteCreationDiag(
                      json: await evalJsonObj(MuseScripts.buildGroupCreationDiagJs(createActionId: createActionId))
                    )
                    let hasExplicitReason = !sideChatFailReason.isEmpty
                    if let stageReason = createDiag.failureReason(hasExplicitReason: hasExplicitReason) {
                      sideChatFailReason = stageReason
                    }
                    NSLog("%@", createDiag.logLine(hasExplicitReason: hasExplicitReason) as NSString)
                  }
                  retireInPageCreateAction()
                }
              } else {
                sideChatFailReason = "专用视图初始会话来源未绑定或代次已变化（PoC），已阻止新建旁聊"
              }
            } else {
              for attempt in 0..<4 {
                if abortIfCancelledOrDisqualified(nil) { return nil }
                if attempt > 0 {
                  _ = await evalJsonObj(MuseScripts.relayOpenSideChatsJs)
                  try? await Task.sleep(nanoseconds: 650_000_000)
                }
                var clickRes = (await evalJsonObj(newClickJs)) ?? [:]
                if (clickRes["clicked"] as? Bool) != true {
                  _ = await evalJsonObj(MuseScripts.relayOpenSideChatsJs)
                  try? await Task.sleep(nanoseconds: 550_000_000)
                  clickRes = (await evalJsonObj(newClickJs)) ?? [:]
                }
                if (clickRes["clicked"] as? Bool) == true {
                  expectedNewThread = true
                  for _ in 0..<10 {
                    if abortIfCancelledOrDisqualified(nil) { return nil }
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    let p2 = (await evalJsonObj(probeJs)) ?? [:]
                    let afterFormal = GroupThreadHelper.probeThreadUrl(probe: p2, patterns: adapter.threadUrlPatterns)
                    let hasComp = (p2["hasComposer"] as? Bool) ?? false
                    let curPath = ((p2["pathname"] as? String) ?? "").lowercased()
                    let isPlaceholderPath = curPath.range(of: #"^/(thread|c|chat|s)/(new|new-chat|new_chat|create|draft)(/|$)"#, options: .regularExpression) != nil
                    let candidateTid = afterFormal.flatMap { GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: $0) }
                    let beforeWasFormal = beforeFormalTid != nil
                    if let newU = afterFormal,
                       let newTid = candidateTid,
                       (!beforeWasFormal || newTid != beforeFormalTid) {
                      boundThreadUrl = newU
                      boundFormalTid = newTid
                      confirmedNewThreadPath = ((p2["messageNodeCount"] as? Int) ?? -1) == 0 ? (URL(string: newU)?.path ?? "") : ""
                      saveThreadBinding(newU)
                      sideChatConfirmed = true
                      break
                    }
                    if hasComp && isPlaceholderPath {
                      sideChatConfirmed = true
                      break
                    }
                  }
                }
                if sideChatConfirmed { break }
                try? await Task.sleep(nanoseconds: 700_000_000)
              }
            }
            if !sideChatConfirmed && sideChatFailReason.isEmpty {
              sideChatFailReason = "专属副聊天室创建凭据未确认（PoC 需独立创建证据，空白首帧或占位路径不放行），已阻止绑定与发送以免污染主聊天"
            }
          }
        }
      }

      if abortIfCancelledOrDisqualified(nil) { return nil }
      if isMuseTarget && !sideChatConfirmed {
        let errText = sideChatFailReason.isEmpty
          ? "专属副聊天室隔离校验未通过，已阻止发送以免污染主聊天"
          : sideChatFailReason
        updateMsg(groupId: groupId, msgId: msgId, status: "error", error: .some(errText), persist: true, expectedMsgGen: expectedMsgGen)
        return nil
      }
      var expectedSendPath: String = {
        if let bu = boundThreadUrl, let u = URL(string: bu) { return u.path }
        return entry.webView.url?.path ?? ""
      }()
      var priorRowId = ""
      var priorRowRole = ""
      var requiredBaselineIds: [String] = []
      if pocMuseMember {
        var decision = pendingTurnLedger.checkBeforeSend(
          slot: turnSlot,
          boundFormalThreadId: boundFormalTid,
          mainChatThreadIds: knownMainChatThreadIds(for: member.key.id),
          currentSource: sessionSource(member.key.id, for: entry.webView),
          currentAccountGen: generation(member.key.id)
        )
        if case .needsPlaceholderReconciliation(let ph) = decision {
          decision = await reconcilePlaceholderIfNeeded(ph)
        } else if case .needsFormalReconciliation(let formalTid, let pending, _) = decision {
          decision = await reconcileFormalIfNeeded(formalThreadId: formalTid, pending: pending, expectedPath: expectedSendPath)
        }
        if abortIfCancelledOrDisqualified(nil) { return nil }
        switch decision {
        case .allow(let ownedTid, let pId, let pRole, let reqIds):
          if let tid = ownedTid, !tid.isEmpty {
            boundFormalTid = tid
            if boundThreadUrl == nil {
              let ownedUrl = "https://muse.ai/thread/\(tid)"
              boundThreadUrl = ownedUrl
              expectedSendPath = "/thread/\(tid)"
              saveThreadBinding(ownedUrl)
            }
          }
          priorRowId = pId
          priorRowRole = pRole
          requiredBaselineIds = reqIds
        case .blockedOwnershipConflict(let reason):
          updateMsg(groupId: groupId, msgId: msgId, status: "error", content: "", error: .some(reason), persist: true, expectedMsgGen: expectedMsgGen)
          return nil
        case .needsFormalReconciliation, .needsPlaceholderReconciliation, .blockedUnsettled:
          let unsettledReason = pendingTurnLedger.hasPendingUnsubmittedCleanup(slot: turnSlot, formalThreadId: boundFormalTid)
            ? "上一轮明确未发送记录清理写盘失败（PoC），写盘恢复前已阻止新发送尝试"
            : "上一轮发送回执未确认（PoC），已阻止再次注入或自动补发，请待专属旁聊加载确认后手动重试"
          updateMsg(groupId: groupId, msgId: msgId, status: "error", content: "", error: .some(unsettledReason), persist: true, expectedMsgGen: expectedMsgGen)
          return nil
        }
      }

      let jobId = "job_\(UUID().uuidString.prefix(8))"
      var sendJs = MuseScripts.buildGroupSendJs(
        adapter: adapter, jobId: jobId, promptText: prompts.combinedWebPrompt, attachments: attachments,
        strictGuard: pocMuseMember,
        expectedPath: expectedSendPath,
        sessionGen: sessionGenAtStart,
        confirmedNewThreadPath: confirmedNewThreadPath,
        priorRowId: priorRowId,
        priorRowRole: priorRowRole,
        requiredBaselineIds: requiredBaselineIds
      )

      var sendObj: [String: Any] = [:]
      var submittedAttemptSeq = 0
      for attempt in 0..<20 {
        // Checkpoint 2 (发送前 - 每次尝试前): re-verify qualification, unconditionally re-probe current source,
        // mutually verify ordered `(id, role)` sequence, and persist exact page-order snapshot before touching DOM.
        if abortIfCancelledOrDisqualified(nil) { return nil }
        if pocMuseMember {
          // If a previous attempt in this turn was explicitly unsubmitted (`no_composer` / `retry_soon`)
          // and its cleanup disk write failed, ONLY retry cleanup persistence and forbid new attempts until saved.
          if pendingTurnLedger.hasPendingUnsubmittedCleanup(slot: turnSlot, formalThreadId: boundFormalTid) {
            let cleaned = pendingTurnLedger.retryPendingUnsubmittedCleanup(
              slot: turnSlot,
              formalThreadId: boundFormalTid,
              persist: persistThreadLedger
            )
            if !cleaned {
              sendObj = ["ok": false, "status": "cleanup_persist_failed", "error": "明确未发送记录清理写盘失败（PoC），写盘恢复前已阻止新发送尝试"]
              if attempt == 19 { break }
              try? await Task.sleep(nanoseconds: groupSendRetryDelayNs)
              continue
            }
          }

          guard let sendSrc = sessionSource(member.key.id, for: entry.webView),
                sendSrc.generation == sessionGenAtStart else {
            updateMsg(groupId: groupId, msgId: msgId, status: "error", content: "", error: .some("专用视图会话来源未绑定或代次已变化（PoC），已停止发送"), persist: true, expectedMsgGen: expectedMsgGen)
            return nil
          }
          // Rule 3: re-probe the current page on EVERY actual attempt; strictly distinguish probe failure from verified empty thread.
          let attemptProbeOpt = await evalJsonObj(probeJs)
          if abortIfCancelledOrDisqualified(nil) { return nil }
          guard sessionSource(member.key.id, for: entry.webView) == sendSrc else {
            updateMsg(groupId: groupId, msgId: msgId, status: "error", content: "", error: .some("发送前页面文档来源已变化（PoC），已停止发送"), persist: true, expectedMsgGen: expectedMsgGen)
            return nil
          }
          guard let attemptProbe = attemptProbeOpt,
                (attemptProbe["ok"] as? Bool) == true,
                let rawRows = attemptProbe["messageRows"] as? [[String: Any]] else {
            sendObj = ["ok": false, "status": "retry_soon", "error": "发送前页面消息探测未成功（PoC），等待重新读取后再发送"]
            if attempt == 19 { break }
            try? await Task.sleep(nanoseconds: groupSendRetryDelayNs)
            continue
          }
          if (attemptProbe["loggedOut"] as? Bool) == true {
            sendObj = ["ok": false, "status": "logged_out", "error": "该账号登录态已失效，请前往重新登录"]
            break
          }
          let probePath = (attemptProbe["pathname"] as? String) ?? ""
          let probeUrl = (attemptProbe["url"] as? String) ?? ""
          if let formalTid = boundFormalTid {
            let probedTid = GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: probePath)
              ?? GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: probeUrl)
            if probedTid != formalTid {
              sendObj = ["ok": false, "status": "retry_soon", "error": "发送前页面路由尚未对齐专属旁聊（PoC），等待重新读取后再发送"]
              if attempt == 19 { break }
              try? await Task.sleep(nanoseconds: groupSendRetryDelayNs)
              continue
            }
          } else if !GroupSession.PendingTurnLedger.isPlaceholderRoutePath(probePath) {
            sendObj = ["ok": false, "status": "retry_soon", "error": "新建旁聊发送前路由不在占位页（PoC），等待重新读取后再发送"]
            if attempt == 19 { break }
            try? await Task.sleep(nanoseconds: groupSendRetryDelayNs)
            continue
          }

          var probedDomRows: [GroupSession.PendingTurnLedger.DomRow] = []
          var expectedBaselineRowsPayload: [[String: String]] = []
          var malformedRow = (attemptProbe["hasDuplicateMessageIds"] as? Bool) == true
          for item in rawRows {
            let rid = ((item["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rrole = ((item["role"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if rid.isEmpty || (rrole != "user" && rrole != "assistant") {
              malformedRow = true
              break
            }
            probedDomRows.append(GroupSession.PendingTurnLedger.DomRow(id: rid, role: rrole))
            expectedBaselineRowsPayload.append(["id": rid, "role": rrole])
          }

          let preSendHistoryValid: Bool
          if malformedRow {
            preSendHistoryValid = false
          } else if let formalTid = boundFormalTid {
            let permitValid = pendingTurnLedger.hasValidFirstSendPermit(
              slot: turnSlot,
              target: .directFormalThread(formalTid),
              currentSource: sendSrc,
              currentAccountGen: sessionGenAtStart
            )
            confirmedNewThreadPath = permitValid
              ? (expectedSendPath.isEmpty ? "/thread/\(formalTid)" : expectedSendPath)
              : ""
            let reqBoundary = pendingTurnLedger.confirmedBoundary(forSlot: turnSlot, formalThreadId: formalTid)
            preSendHistoryValid = GroupSession.PendingTurnLedger.validatePreSendDomHistory(
              rows: probedDomRows,
              requiredBoundary: reqBoundary,
              allowKnownEmpty: permitValid
            )
          } else {
            confirmedNewThreadPath = ""
            let phPermitValid = pendingTurnLedger.validPlaceholderFirstSendPermit(
              slot: turnSlot,
              currentSource: sendSrc,
              currentAccountGen: sessionGenAtStart
            ) != nil
            preSendHistoryValid = phPermitValid && probedDomRows.isEmpty
          }

          guard preSendHistoryValid else {
            sendObj = ["ok": false, "status": "retry_soon", "error": "上次已确认消息链尚未完整就绪或存在重复行（PoC），等待完整恢复后再发送"]
            if attempt == 19 { break }
            try? await Task.sleep(nanoseconds: groupSendRetryDelayNs)
            continue
          }

          preSendProbedMessageIds = probedDomRows.map(\.id)
          sendJs = MuseScripts.buildGroupSendJs(
            adapter: adapter, jobId: jobId, promptText: prompts.combinedWebPrompt, attachments: attachments,
            strictGuard: pocMuseMember,
            expectedPath: expectedSendPath,
            sessionGen: sessionGenAtStart,
            expectedBaselineRows: expectedBaselineRowsPayload,
            confirmedNewThreadPath: confirmedNewThreadPath,
            priorRowId: priorRowId,
            priorRowRole: priorRowRole,
            requiredBaselineIds: requiredBaselineIds,
            submitAccountId: member.key.id,
            submitGroupId: groupId,
            submitTopicEpoch: topicEpochAtStart,
            submitAttemptSeq: attempt,
            submitDocumentBinding: sendSrc.document.uuidString,
            submitExpectedThreadId: boundFormalTid ?? "",
            submitCreateActionId: boundFormalTid == nil ? (activeCreateActionId ?? "") : ""
          )

          let attemptPersisted: Bool
          if let formalTid = boundFormalTid {
            attemptPersisted = pendingTurnLedger.beginFormalSendAttempt(
              slot: turnSlot,
              formalThreadId: formalTid,
              jobId: jobId,
              attemptSeq: attempt,
              sessionGen: sessionGenAtStart,
              baselineIds: preSendProbedMessageIds,
              knownEmptyThread: !confirmedNewThreadPath.isEmpty,
              sendSource: sendSrc,
              mainChatThreadIds: knownMainChatThreadIds(for: member.key.id),
              inMemorySentPrompt: prompts.combinedWebPrompt,
              persist: persistThreadLedger
            )
          } else {
            attemptPersisted = pendingTurnLedger.beginPlaceholderSendAttempt(
              slot: turnSlot,
              createActionId: activeCreateActionId,
              jobId: jobId,
              attemptSeq: attempt,
              sessionGen: sessionGenAtStart,
              beforeThreadId: beforeFormalTid,
              sendSource: sendSrc,
              inMemorySentPrompt: prompts.combinedWebPrompt,
              persist: persistThreadLedger
            )
          }
          guard attemptPersisted else {
            activeGroupJobByMsg.removeValue(forKey: msgId)
            updateMsg(groupId: groupId, msgId: msgId, status: "error", content: "", error: .some("未决发送账本保存失败或旁聊归属校验未通过（PoC），已停止发送"), persist: false, expectedMsgGen: expectedMsgGen)
            return nil
          }
        }
        submittedAttemptSeq = attempt
        activeGroupJobByMsg[msgId] = GroupJobInfo(
          jobId: jobId,
          attemptSeq: attempt,
          accountId: member.key.id,
          groupId: groupId,
          topicEpoch: topicEpochAtStart,
          expectedPath: expectedSendPath,
          sessionGen: sessionGenAtStart,
          msgGen: expectedMsgGen,
          lastFrameLedgerConfirmed: false
        )

        let (calledPage, parsedReceipt) = await evalSendAttemptJs(sendJs)
        if !calledPage {
          if pocMuseMember {
            _ = pendingTurnLedger.revokeExplicitlyUnsubmitted(
              slot: turnSlot,
              formalThreadId: boundFormalTid,
              jobId: jobId,
              attemptSeq: attempt,
              persist: persistThreadLedger
            )
            activeGroupJobByMsg.removeValue(forKey: msgId)
          }
          _ = abortIfCancelledOrDisqualified(nil)
          return nil
        }
        if let parsed = parsedReceipt {
          sendObj = parsed
          let ok = (parsed["ok"] as? Bool) == true
          let st = (parsed["status"] as? String) ?? "error"
          if ok {
            if pocMuseMember {
              pendingTurnLedger.consumeFirstSendPermit(slot: turnSlot)
              if let formalTid = boundFormalTid {
                let receiptSaved = pendingTurnLedger.updateFormalSubmittedBaseline(
                  slot: turnSlot,
                  formalThreadId: formalTid,
                  jobId: jobId,
                  attemptSeq: attempt,
                  baselineIds: (parsed["baselineMessageIds"] as? [String]) ?? [],
                  persist: persistThreadLedger
                )
                if !receiptSaved {
                  // Rule 3: post-submit receipt save failure must still treat the turn as unsettled without resending.
                  pendingTurnLedger.markAttemptDeliveryUnknown(slot: turnSlot, jobId: jobId, attemptSeq: attempt)
                  activeGroupJobByMsg.removeValue(forKey: msgId)
                  sendObj = ["ok": false, "status": "delivery_unknown", "error": "发送后回执保存失败（PoC），仍按未决处理并已停止自动补发"]
                }
              }
            }
            break
          }
          if st != "delivery_unknown" {
            // Compute retry eligibility strictly from the original pre-submit status BEFORE cleanup persistence:
            // terminal statuses (`route_changed`, `needs_auth`, `logged_out`, `cancelled`, etc.) must exit immediately
            // and never continue into another send attempt even if cleanup persistence failed or later recovers.
            let canRetrySend = (st == "no_composer" || st == "retry_soon")
            var cleanupPersisted = true
            if pocMuseMember {
              if !canRetrySend {
                pendingTurnLedger.consumeFirstSendPermit(slot: turnSlot)
              }
              cleanupPersisted = pendingTurnLedger.revokeExplicitlyUnsubmitted(
                slot: turnSlot,
                formalThreadId: boundFormalTid,
                jobId: jobId,
                attemptSeq: attempt,
                persist: persistThreadLedger
              )
              activeGroupJobByMsg.removeValue(forKey: msgId)
              if !cleanupPersisted && canRetrySend {
                sendObj = ["ok": false, "status": "cleanup_persist_failed", "error": "明确未发送记录清理写盘失败（PoC），写盘恢复前已阻止新发送尝试"]
              }
            }
            if abortIfCancelledOrDisqualified(nil) { return nil }
            if !canRetrySend || attempt == 19 {
              break
            }
            if !cleanupPersisted {
              try? await Task.sleep(nanoseconds: groupSendRetryDelayNs)
              continue
            }
          } else {
            if pocMuseMember {
              pendingTurnLedger.markAttemptDeliveryUnknown(slot: turnSlot, jobId: jobId, attemptSeq: attempt)
              activeGroupJobByMsg.removeValue(forKey: msgId)
            }
            break
          }
        } else if POC_GROUP_WEBVIEW_ENABLED {
          // No parseable receipt after calling evaluateJavaScript: consume first-send permit,
          // keep unsettled pending marker (with exact page-order pre-send snapshot), and never re-run sendJs automatically.
          if pocMuseMember {
            pendingTurnLedger.markAttemptDeliveryUnknown(slot: turnSlot, jobId: jobId, attemptSeq: attempt)
            activeGroupJobByMsg.removeValue(forKey: msgId)
          }
          sendObj = ["ok": false, "status": "delivery_unknown", "error": "发送回执不明（PoC），已停止自动重试以免重复发送，请检查专属旁聊后手动重试"]
          break
        }
        try? await Task.sleep(nanoseconds: groupSendRetryDelayNs)
      }

      if abortIfCancelledOrDisqualified(nil) { return nil }
      // Swift-side "may have submitted" state survives page reload, where the
      // in-page job registry is rebuilt: after this point only read-only
      // verification is allowed, never another automatic submit.
      let maybeSubmitted = (sendObj["ok"] as? Bool) == true
      guard maybeSubmitted else {
        let st = (sendObj["status"] as? String) ?? "error"
        if pocMuseMember && !sendObj.isEmpty && st != "delivery_unknown" {
          activeGroupJobByMsg.removeValue(forKey: msgId)
        }
        let finalStatus = (st == "needs_auth" || st == "logged_out") ? "needs_auth" : "error"
        updateMsg(groupId: groupId, msgId: msgId, status: finalStatus, error: .some((sendObj["error"] as? String) ?? "发送失败"), persist: true, expectedMsgGen: expectedMsgGen)
        return nil
      }

      let sentBaselineMessageIds = sendObj["baselineMessageIds"] as? [String]
      let stopBaselineIds: [String] = {
        if let sent = sentBaselineMessageIds, !sent.isEmpty { return sent }
        return preSendProbedMessageIds
      }()
      let currentSubmitOp = GroupSession.SubmitOperationKey(
        accountId: member.key.id,
        groupId: groupId,
        topicEpoch: topicEpochAtStart,
        sessionGen: sessionGenAtStart,
        jobId: jobId,
        attemptSeq: submittedAttemptSeq
      )
      defer {
        if pocMuseMember {
          pendingTurnLedger.invalidateTargetedStopRequest(forOperation: currentSubmitOp, permanent: true)
        }
        if let info = activeGroupJobByMsg[msgId], info.jobId == jobId {
          activeGroupJobByMsg.removeValue(forKey: msgId)
        }
      }
      groupContextSynced[syncKey] = fp
      updateMsg(groupId: groupId, msgId: msgId, status: "streaming", content: "", error: .some(nil), expectedMsgGen: expectedMsgGen)

      var lastRealText = ""
      var lastDisplayed = ""
      var boundLockedOrSampled = false
      var mismatchSinceMs: Int64? = nil
      var returnAttempts = 0
      var lastReturnAttemptMs: Int64 = 0
      var navigateRecoveryDone = false
      var sendRetries = 0
      var sendingStallReconcileDone = false
      var awaitingReloadRecovery = false

      func flushStoppedSampleIfNeeded() {
        if GroupSession.preserveStoppedContent(
          groupId: groupId,
          messageId: msgId,
          content: lastRealText,
          expectedMsgGen: expectedMsgGen,
          generations: messageTurnGen,
          in: &store.groupChats
        ) {
          _ = persistAndEmit()
        }
      }

      func evalPollJsonObj(_ js: String) async -> (parsed: [String: Any]?, timedOut: Bool) {
        let sourceAtDispatch = sessionSource(member.key.id, for: entry.webView)
        guard !pocMuseMember || sourceAtDispatch != nil else {
          return (nil, false)
        }
        let timeoutNs = pollFrameTimeoutOverrideNsForTesting ?? 2_000_000_000
        let outcome: (raw: String?, timedOut: Bool) = await withCheckedContinuation { cont in
          let box = PollEvalContinuationBox(cont)
          let timeoutTask = Task { @MainActor in
            do {
              try await Task.sleep(nanoseconds: timeoutNs)
              box.finish(raw: nil, timedOut: true)
            } catch {}
          }
          entry.webView.evaluateJavaScript(js) { value, _ in
            timeoutTask.cancel()
            box.finish(raw: value as? String, timedOut: false)
          }
          self.onPollFrameDispatchedForTesting?(msgId)
        }
        if outcome.timedOut {
          return (nil, true)
        }
        guard let raw = outcome.raw,
              !pocMuseMember || sourceAtDispatch == sessionSource(member.key.id, for: entry.webView),
              let parsed = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
          return (nil, false)
        }
        return (parsed, false)
      }

      func tryRecoverJobAfterReload() async -> String {
        let targetPath = boundThreadUrl.flatMap { URL(string: $0)?.path } ?? expectedSendPath
        let formalTid = boundFormalTid
          ?? boundThreadUrl.flatMap { GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: $0) }
          ?? GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: targetPath)
        if pocMuseMember && formalTid == nil {
          return "placeholder_unrecoverable"
        }
        let confirmed = (pocMuseMember && formalTid != nil)
          ? pendingTurnLedger.confirmedTurn(forSlot: turnSlot, formalThreadId: formalTid!, jobId: jobId)
          : nil
        var verifiedRecoverUserId = confirmed?.userId ?? ""
        if pocMuseMember, let tid = formalTid {
          let subEv = pendingTurnLedger.evaluateSubmissionEvidence(
            operation: currentSubmitOp,
            expectedFormalThreadId: tid,
            expectedCreateActionId: nil,
            provider: siteEvidenceProvider
          )
          switch subEv {
          case .verified(let rec):
            if let confirmed, confirmed.userId != rec.userId {
              return "recover_id_mismatch"
            }
            verifiedRecoverUserId = rec.userId
          case .unknown:
            return "recover_hydrating"
          case .mismatch:
            return "recover_id_mismatch"
          }
        }
        // Preserve actual page order strictly: prefer sent receipt snapshot, else pre-send snapshot (never requiredBaselineIds).
        let baselineForRecover: [String]? = {
          if let sent = sentBaselineMessageIds, !sent.isEmpty { return sent }
          if !preSendProbedMessageIds.isEmpty { return preSendProbedMessageIds }
          return sentBaselineMessageIds
        }()
        let recJs = MuseScripts.buildGroupSendJs(
          adapter: adapter,
          jobId: jobId,
          promptText: prompts.combinedWebPrompt,
          attachments: attachments,
          recoverOnly: true,
          recoverLastText: lastRealText,
          strictGuard: pocMuseMember,
          expectedPath: targetPath,
          sessionGen: sessionGenAtStart,
          baselineMessageIdsOverride: baselineForRecover,
          recoverPinnedUserId: verifiedRecoverUserId,
          recoverFirstAssistantId: confirmed?.firstAssistantId ?? "",
          recoverTailRowId: confirmed?.tailId ?? "",
          recoverTailRowRole: confirmed?.tailRole ?? "",
          recoverAssistantIds: confirmed?.assistantChainIds ?? []
        )
        guard let recRes = await evalJsonObj(recJs) else {
          return "recover_hydrating"
        }
        if (recRes["ok"] as? Bool) == true {
          if pocMuseMember, let tid = formalTid,
             let pinned = recRes["pinnedRowId"] as? String, !pinned.isEmpty {
            let accepted = pendingTurnLedger.notePollConfirmed(
              slot: turnSlot,
              formalThreadId: tid,
              operation: currentSubmitOp,
              currentSource: sessionSource(member.key.id, for: entry.webView),
              currentAccountGen: generation(member.key.id),
              pinnedUserId: pinned,
              firstAssistantId: recRes["firstAssistantId"] as? String,
              tailRowId: (recRes["tailRowId"] as? String) ?? pinned,
              tailRowRole: (recRes["tailRowRole"] as? String) ?? "user",
              turnAssistantIds: recRes["turnAssistantIds"] as? [String],
              evidenceProvider: siteEvidenceProvider,
              persist: persistThreadLedger
            )
            if !accepted {
              let clearJs = MuseScripts.buildStopGroupWebViewJs(
                adapter: adapter,
                cancelPendingGroupJobs: true,
                cancelJobIds: [jobId],
                expectedPath: targetPath,
                sessionGen: sessionGenAtStart,
                clickStopButton: false,
                experimentalAction: "none"
              )
              _ = await evalJsonObj(clearJs)
              return "recover_id_mismatch"
            }
          }
          return "recovered"
        }
        return (recRes["status"] as? String) ?? "recover_failed"
      }

      for _ in 0..<700 {
        try? await Task.sleep(nanoseconds: groupPollIntervalNs)
        if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) {
          return nil
        }

        if pocMuseMember {
          // Verify session validity & bound source before any page-side script evaluation.
          guard let prePollSrc = sessionSource(member.key.id, for: entry.webView),
                prePollSrc.generation == sessionGenAtStart,
                generation(member.key.id) == sessionGenAtStart else {
            if var info = activeGroupJobByMsg[msgId], info.jobId == jobId {
              info.lastFrameLedgerConfirmed = false
              info.pollFrameInFlight = false
              activeGroupJobByMsg[msgId] = info
            }
            _ = abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded)
            return nil
          }
          // Rule 2: check SubmissionEvidence BEFORE running buildGroupPollJs so `.unknown` / `.mismatch`
          // can NEVER learn or pin an old same-text user row, cache old prose, or clean up page jobs.
          let prePollEvidence = pendingTurnLedger.evaluateSubmissionEvidence(
            operation: currentSubmitOp,
            expectedFormalThreadId: boundFormalTid,
            expectedCreateActionId: boundFormalTid == nil ? activeCreateActionId : nil,
            provider: siteEvidenceProvider
          )
          switch prePollEvidence {
          case .mismatch:
            activeGroupJobByMsg.removeValue(forKey: msgId)
            updateMsg(groupId: groupId, msgId: msgId, status: "error", content: lastRealText, error: .some("站点提交凭据与当前操作不匹配（PoC），保留未决并停止采集以免串写或误停"), persist: true, expectedMsgGen: expectedMsgGen)
            return nil
          case .unknown:
            if var info = activeGroupJobByMsg[msgId], info.jobId == jobId {
              info.lastFrameLedgerConfirmed = false
              info.pollFrameInFlight = false
              activeGroupJobByMsg[msgId] = info
            }
            let livenessJs = MuseScripts.buildGroupUnknownEvidenceCheckJs(jobId: jobId, sessionGen: sessionGenAtStart)
            let liveness = await evalJsonObj(livenessJs)
            if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) { return nil }
            if sessionSource(member.key.id, for: entry.webView) != prePollSrc {
              pendingTurnLedger.noteViewNavigation(accountId: member.key.id)
              awaitingReloadRecovery = true
              continue
            }
            if (liveness?["authInvalid"] as? Bool) == true {
              invalidateAccountSession(member.key.id, change: .expiry)
              return nil
            }
            if (liveness?["ok"] as? Bool) == true && (liveness?["jobPresent"] as? Bool) == false {
              pendingTurnLedger.noteViewNavigation(accountId: member.key.id)
              awaitingReloadRecovery = true
            }
            continue
          case .verified:
            break
          }
        }

        if awaitingReloadRecovery {
          if pocMuseMember, var info = activeGroupJobByMsg[msgId], info.jobId == jobId {
            info.lastFrameLedgerConfirmed = false
            info.pollFrameInFlight = false
            activeGroupJobByMsg[msgId] = info
          }
          let recSt = await tryRecoverJobAfterReload()
          if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) { return nil }
          if recSt == "recovered" {
            awaitingReloadRecovery = false
          } else if ["recover_hydrating", "recover_id_mismatch", "recover_id_conflict", "route_changed"].contains(recSt) {
            continue
          } else {
            if pocMuseMember && recSt == "logged_out" {
              invalidateAccountSession(member.key.id, change: .expiry)
              return nil
            }
            updateMsg(groupId: groupId, msgId: msgId, status: "error", content: lastRealText, error: .some("重载后未确认本轮消息锚点（PoC），已停止自动补发，请检查专属旁聊"), persist: true, expectedMsgGen: expectedMsgGen)
            return nil
          }
        }

        let pollSubEvidence: GroupSession.SubmissionEvidence = pocMuseMember
          ? pendingTurnLedger.evaluateSubmissionEvidence(
              operation: currentSubmitOp,
              expectedFormalThreadId: boundFormalTid,
              expectedCreateActionId: boundFormalTid == nil ? activeCreateActionId : nil,
              provider: siteEvidenceProvider
            )
          : .unknown
        let pollVerifiedUid: String = {
          if case .verified(let rec) = pollSubEvidence { return rec.userId }
          return ""
        }()
        if pocMuseMember && pollVerifiedUid.isEmpty {
          if var info = activeGroupJobByMsg[msgId], info.jobId == jobId {
            info.lastFrameLedgerConfirmed = false
            info.pollFrameInFlight = false
            activeGroupJobByMsg[msgId] = info
          }
          continue
        }

        let pollJs = MuseScripts.buildGroupPollJs(
          adapter: adapter,
          jobId: jobId,
          memberAlias: member.alias,
          boundThreadUrl: boundThreadUrl,
          expectedNewThread: expectedNewThread,
          verifiedUserId: pollVerifiedUid
        )
        if pocMuseMember {
          if var info = activeGroupJobByMsg[msgId], info.jobId == jobId {
            info.lastFrameLedgerConfirmed = false
            info.pollFrameInFlight = true
            activeGroupJobByMsg[msgId] = info
          }
        }
        let (pollResOpt, pollTimedOut) = await evalPollJsonObj(pollJs)
        if pocMuseMember,
           let currentInfo = activeGroupJobByMsg[msgId],
           currentInfo.jobId == jobId,
           let intent = currentInfo.pendingStopIntent {
          activeGroupJobByMsg.removeValue(forKey: msgId)
          flushStoppedSampleIfNeeded()
          settleInFlightStopIntent(
            intent: intent,
            pollObj: pollResOpt,
            pollTimedOut: pollTimedOut,
            turnSlot: turnSlot,
            currentSubmitOp: currentSubmitOp,
            boundFormalTid: boundFormalTid,
            boundThreadUrl: boundThreadUrl,
            expectedSendPath: expectedSendPath,
            stopBaselineIds: stopBaselineIds,
            pollSubEvidence: pollSubEvidence,
            adapter: adapter,
            savePromotedBinding: saveThreadBinding
          )
          return nil
        }
        if pocMuseMember {
          if var info = activeGroupJobByMsg[msgId], info.jobId == jobId {
            info.pollFrameInFlight = false
            activeGroupJobByMsg[msgId] = info
          }
        }
        guard var pObj = pollResOpt else {
          if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) {
            return nil
          }
          continue
        }
        if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) {
          return nil
        }

        if pocMuseMember && (pObj["jobMissing"] as? Bool) == true {
          pendingTurnLedger.noteViewNavigation(accountId: member.key.id)
          awaitingReloadRecovery = true
          let recSt = await tryRecoverJobAfterReload()
          if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) { return nil }
          if recSt == "recovered" {
            awaitingReloadRecovery = false
            guard let repolled = await evalJsonObj(pollJs) else { continue }
            if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) { return nil }
            pObj = repolled
          } else if ["recover_hydrating", "recover_id_mismatch", "recover_id_conflict", "route_changed"].contains(recSt) {
            continue
          } else {
            if recSt == "logged_out" {
              invalidateAccountSession(member.key.id, change: .expiry)
              return nil
            }
            updateMsg(groupId: groupId, msgId: msgId, status: "error", content: lastRealText, error: .some("重载后未确认本轮消息锚点（PoC），已停止自动补发，请检查专属旁聊"), persist: true, expectedMsgGen: expectedMsgGen)
            return nil
          }
        }

        let state = (pObj["state"] as? String) ?? "streaming"
        let isTransient = (pObj["transient"] as? Bool) ?? false
        let txt = ((pObj["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let diag = pObj["diag"] as? [String: Any]
        if pocMuseMember, (diag?["authInvalid"] as? Bool) == true {
          invalidateAccountSession(member.key.id, change: .expiry)
          return nil
        }
        let stopEpisodeInvalidatedOnPage = (diag?["stopEpisodeInvalidated"] as? Bool) == true
        let composerStopEligibleOnPage = (diag?["composerStopEligible"] as? Bool) == true
        if pocMuseMember, stopEpisodeInvalidatedOnPage {
          pendingTurnLedger.invalidateTargetedStopRequest(forOperation: currentSubmitOp, permanent: true)
        }
        if pocMuseMember,
           (diag?["tailVerifyFailed"] as? Bool) == true || (diag?["tailMissingInDom"] as? Bool) == true {
          pendingTurnLedger.invalidateTargetedStopRequest(forOperation: currentSubmitOp, permanent: true)
          continue
        }

        let jsLocationHref = diag?["locationHref"] as? String
        let jsThreadIdRaw = diag?["jsThreadId"] as? String
        let jsThreadId = (jsThreadIdRaw?.isEmpty == false) ? jsThreadIdRaw : nil
        let pinnedId = ((diag?["pinnedRowId"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let firstAssistantId = diag?["firstAssistantId"] as? String
        let tailId = (diag?["tailRowId"] as? String) ?? pinnedId
        let tailRole = (diag?["tailRowRole"] as? String) ?? "user"
        let turnAssistantIds = diag?["turnAssistantIds"] as? [String]
        let wvUrlStr = entry.webView.url?.absoluteString ?? ""
        var currentFrameLedgerConfirmed = !pocMuseMember

        if pocMuseMember {
          switch pollSubEvidence {
          case .mismatch:
            pendingTurnLedger.invalidateTargetedStopRequest(forOperation: currentSubmitOp, permanent: true)
            activeGroupJobByMsg.removeValue(forKey: msgId)
            updateMsg(groupId: groupId, msgId: msgId, status: "error", content: lastRealText, error: .some("站点提交凭据与当前操作不匹配（PoC），保留未决并停止采集以免串写或误停"), persist: true, expectedMsgGen: expectedMsgGen)
            return nil
          case .unknown:
            continue
          case .verified:
            break
          }

          let curSrc = sessionSource(member.key.id, for: entry.webView)
          let curGen = generation(member.key.id)
          if let formalTid = boundFormalTid {
            if (diag?["urlMatch"] as? Bool) != false {
              if !pinnedId.isEmpty {
                let accepted = pendingTurnLedger.notePollConfirmed(
                  slot: turnSlot,
                  formalThreadId: formalTid,
                  operation: currentSubmitOp,
                  currentSource: curSrc,
                  currentAccountGen: curGen,
                  pinnedUserId: pinnedId,
                  firstAssistantId: firstAssistantId,
                  tailRowId: tailId,
                  tailRowRole: tailRole,
                  turnAssistantIds: turnAssistantIds,
                  evidenceProvider: siteEvidenceProvider,
                  persist: persistThreadLedger
                )
                if !accepted {
                  // Swift ledger rejected user-row swap, assistant-row swap, or multi-row assistant tail regression: invalidate stop request and skip frame.
                  pendingTurnLedger.invalidateTargetedStopRequest(forOperation: currentSubmitOp, permanent: true)
                  continue
                }
                currentFrameLedgerConfirmed = true
              } else if pendingTurnLedger.confirmedTurn(forSlot: turnSlot, formalThreadId: formalTid, jobId: jobId) != nil {
                // Previously confirmed user row is missing or replaced in DOM: invalidate stop request and wait without consuming stale text.
                pendingTurnLedger.invalidateTargetedStopRequest(forOperation: currentSubmitOp, permanent: true)
                continue
              }
            } else {
              // Leaving the locked formal thread ("换页") permanently invalidates the turn's stop request even if it later returns.
              pendingTurnLedger.invalidateTargetedStopRequest(forOperation: currentSubmitOp, permanent: true)
            }
          } else {
            // Unbound placeholder creation turn (`/c/new`):
            let mainIds = knownMainChatThreadIds(for: member.key.id)
            if let newFormalTid = jsThreadId {
              if !pinnedId.isEmpty {
                let claimed = pendingTurnLedger.claimFormalThreadFromPlaceholder(
                  slot: turnSlot,
                  jobId: jobId,
                  formalThreadId: newFormalTid,
                  currentSource: curSrc,
                  currentAccountGen: curGen,
                  mainChatThreadIds: mainIds,
                  pinnedUserId: pinnedId,
                  firstAssistantId: firstAssistantId,
                  tailRowId: tailId,
                  tailRowRole: tailRole,
                  turnAssistantIds: turnAssistantIds,
                  evidenceProvider: siteEvidenceProvider,
                  persist: persistThreadLedger
                )
                guard claimed else {
                  pendingTurnLedger.invalidateTargetedStopRequest(forOperation: currentSubmitOp, permanent: true)
                  activeGroupJobByMsg.removeValue(forKey: msgId)
                  updateMsg(groupId: groupId, msgId: msgId, status: "error", content: lastRealText, error: .some("未能证明新旁聊创建与提交归属（目标线程不匹配或属于主聊/其他群聊/旧话题），已停止采集以免串绑"), persist: true, expectedMsgGen: expectedMsgGen)
                  return nil
                }
                currentFrameLedgerConfirmed = true
                let capturedUrl = GroupThreadHelper.captureThreadUrl(
                  wvUrl: wvUrlStr,
                  jsLocationHref: jsLocationHref,
                  anchored: true,
                  patterns: adapter.threadUrlPatterns
                ) ?? "https://muse.ai/thread/\(newFormalTid)"
                boundThreadUrl = capturedUrl
                boundFormalTid = newFormalTid
                expectedSendPath = URL(string: capturedUrl)?.path ?? "/thread/\(newFormalTid)"
                saveThreadBinding(capturedUrl)
                if let info = activeGroupJobByMsg[msgId], info.jobId == jobId, info.sessionGen == sessionGenAtStart, info.msgGen == expectedMsgGen {
                  activeGroupJobByMsg[msgId] = GroupJobInfo(
                    jobId: jobId,
                    attemptSeq: info.attemptSeq,
                    accountId: info.accountId,
                    groupId: info.groupId,
                    topicEpoch: info.topicEpoch,
                    expectedPath: expectedSendPath,
                    sessionGen: info.sessionGen,
                    msgGen: info.msgGen,
                    lastFrameLedgerConfirmed: true
                  )
                }
              } else {
                let ph = pendingTurnLedger.placeholder(for: turnSlot)
                let leaseOk = ph.map {
                  pendingTurnLedger.isExclusiveLeaseIntact(
                    jobId: $0.jobId,
                    attemptSeq: $0.attemptSeq,
                    currentSource: curSrc,
                    currentAccountGen: curGen,
                    expectedSessionGen: $0.sessionGen
                  )
                } ?? false
                let canClaim = pendingTurnLedger.canClaimNewFormalThread(
                  slot: turnSlot,
                  threadId: newFormalTid,
                  beforeThreadId: ph?.beforeThreadId,
                  mainChatThreadIds: mainIds
                )
                guard leaseOk && canClaim else {
                  activeGroupJobByMsg.removeValue(forKey: msgId)
                  updateMsg(groupId: groupId, msgId: msgId, status: "error", content: lastRealText, error: .some("新建旁聊跳转到了非本轮创建的会话（PoC），已停止采集以免串绑"), persist: true, expectedMsgGen: expectedMsgGen)
                  return nil
                }
                continue
              }
            } else if !pinnedId.isEmpty {
              let accepted = pendingTurnLedger.notePlaceholderPollObserved(
                slot: turnSlot,
                jobId: jobId,
                currentSource: curSrc,
                currentAccountGen: curGen,
                pinnedUserId: pinnedId,
                firstAssistantId: firstAssistantId,
                tailRowId: tailId,
                tailRowRole: tailRole,
                turnAssistantIds: turnAssistantIds,
                evidenceProvider: siteEvidenceProvider,
                persist: persistThreadLedger
              )
              if !accepted {
                continue
              }
              currentFrameLedgerConfirmed = true
            } else if pendingTurnLedger.placeholder(for: turnSlot)?.observedUserId != nil {
              continue
            }
          }
          if currentFrameLedgerConfirmed,
             let formalTid = boundFormalTid,
             !stopEpisodeInvalidatedOnPage {
            pendingTurnLedger.refreshTargetedStopRequest(
              slot: turnSlot,
              formalThreadId: formalTid,
              operation: currentSubmitOp,
              currentSource: curSrc,
              currentAccountGen: curGen,
              baselineIds: stopBaselineIds,
              composerStopEligibleOnPage: composerStopEligibleOnPage,
              evidenceProvider: siteEvidenceProvider
            )
          }
          if var info = activeGroupJobByMsg[msgId], info.jobId == jobId, info.sessionGen == sessionGenAtStart, info.msgGen == expectedMsgGen {
            info.lastFrameLedgerConfirmed = currentFrameLedgerConfirmed
            activeGroupJobByMsg[msgId] = info
          }
        }

        let anchorConfirmed = (diag?["anchorConfirmed"] as? Bool) ?? false
        let anchorEvidence = diag?["anchorEvidence"] as? String
        let jsUrlMismatch = (diag?["jsUrlMismatch"] as? Bool) ?? false
        let jsUrlMatch = (diag?["urlMatch"] as? Bool) == true
        let deliveryEv = (diag?["deliveryEvidence"] as? String) ?? ""
        let strongDelivery = deliveryEv == "user_turn_formal_thread" || deliveryEv == "strong_placeholder"
        let statusSending = (diag?["statusTextKind"] as? String) == "sending"
        let sendingStatusMs = (diag?["sendingStatusMs"] as? Int) ?? 0
        let candidateLength = (diag?["candidateLength"] as? Int) ?? 0
        let assistantTurnPresent = (diag?["assistantTurnPresent"] as? Bool) ?? false
        let stillUnsent = diag?["stillUnsent"] as? Bool
        let composerHasPrompt = diag?["composerHasPrompt"] as? Bool
        let newThreadCreated = (diag?["newThreadCreated"] as? Bool) ?? false
        let signals = (diag?["signals"] as? [String]) ?? []
        let strongGenerating = signals.contains("stop_selector") || signals.contains("stop_label") || signals.contains("composer_stop_icon")
        let networkActive = signals.contains("network")

        let boundId = boundThreadUrl.flatMap { GroupThreadHelper.threadIdFromUrl($0) }
        let staleRecovery = pocMuseMember ? false : GroupThreadHelper.staleBoundRecovery(
          expectedNewThread: expectedNewThread,
          boundThreadId: boundId,
          currentThreadId: jsThreadId,
          anchorConfirmed: anchorConfirmed,
          anchorEvidence: anchorEvidence,
          boundLockedOrSampled: boundLockedOrSampled
        )

        if !pocMuseMember && (boundThreadUrl == nil || staleRecovery) {
          if let captured = GroupThreadHelper.captureThreadUrl(
            wvUrl: wvUrlStr,
            jsLocationHref: jsLocationHref,
            anchored: anchorConfirmed || staleRecovery,
            patterns: adapter.threadUrlPatterns
          ), captured != boundThreadUrl {
            boundThreadUrl = captured
            boundFormalTid = GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: captured)
            saveThreadBinding(captured)
          }
        }

        let boundIdNow = boundThreadUrl.flatMap { GroupThreadHelper.threadIdFromUrl($0) }
        let managerMismatch = GroupThreadHelper.boundThreadUrlMismatch(currentUrl: wvUrlStr, boundThreadUrl: boundThreadUrl)
        let managerMatch = boundThreadUrl != nil && !managerMismatch
        let diffFormal = boundIdNow != nil && jsThreadId != nil && boundIdNow != jsThreadId
        let anchorTrusted = anchorConfirmed && !diffFormal
        if anchorTrusted && boundIdNow != nil {
          boundLockedOrSampled = true
        }

        let mismatchBlocked = GroupThreadHelper.urlMismatchBlocked(
          managerUrlMismatch: managerMismatch,
          managerUrlMatch: managerMatch,
          jsUrlMismatch: jsUrlMismatch,
          jsUrlMatch: jsUrlMatch,
          anchorTrusted: anchorTrusted,
          boundThreadId: boundIdNow,
          currentThreadId: jsThreadId,
          staleBoundRecovery: staleRecovery
        )

        if mismatchBlocked && state != "done" {
          if pocMuseMember && boundFormalTid != nil {
            pendingTurnLedger.invalidateTargetedStopRequest(forOperation: currentSubmitOp, permanent: true)
          }
          let nowTs = nowMs()
          if mismatchSinceMs == nil { mismatchSinceMs = nowTs }
          let mismatchMs = Int(max(0, nowTs - (mismatchSinceMs ?? nowTs)))
          if !pocMuseMember && GroupThreadHelper.mismatchPreservedDone(mismatchMs: mismatchMs, candidateLen: lastRealText.count) {
            if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) { return nil }
            usageTracker.recordMuseTurn(accountId: member.key.id, alias: member.alias, inputText: prompts.combinedWebPrompt, outputText: lastRealText)
            updateMsg(groupId: groupId, msgId: msgId, status: "done", content: lastRealText, error: .some(nil), persist: true, expectedMsgGen: expectedMsgGen)
            return lastRealText
          }
          let action = GroupThreadHelper.mismatchAction(
            isForeground: entry.isForeground,
            mismatchMs: mismatchMs,
            returnAttempts: returnAttempts,
            navigateRecoveryDone: navigateRecoveryDone,
            hasCandidate: !lastRealText.isEmpty
          )
          if action == "return", let bu = boundThreadUrl {
            if nowTs - lastReturnAttemptMs >= 5_000 {
              returnAttempts += 1
              lastReturnAttemptMs = nowTs
              if pocMuseMember { pendingTurnLedger.noteViewNavigation(accountId: member.key.id) }
              _ = await evalJsonObj(MuseScripts.buildGroupReturnToThreadJs(boundThreadUrl: bu))
            }
          } else if action == "navigate_recover", let bu = boundThreadUrl, let targetUrl = URL(string: bu) {
            navigateRecoveryDone = true
            if pocMuseMember { pendingTurnLedger.noteViewNavigation(accountId: member.key.id) }
            awaitingReloadRecovery = true
            entry.ready = false
            entry.webView.load(URLRequest(url: targetUrl))
            for _ in 0..<35 where !entry.ready {
              if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) { return nil }
              try? await Task.sleep(nanoseconds: 350_000_000)
            }
            let navRecSt = await tryRecoverJobAfterReload()
            if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) { return nil }
            if navRecSt == "recovered" {
              awaitingReloadRecovery = false
            } else if !["recover_hydrating", "recover_id_mismatch", "recover_id_conflict", "route_changed"].contains(navRecSt) {
              if pocMuseMember {
                if navRecSt == "logged_out" {
                  invalidateAccountSession(member.key.id, change: .expiry)
                  return nil
                }
                updateMsg(groupId: groupId, msgId: msgId, status: "error", content: lastRealText, error: .some("重载后未确认本轮消息锚点（PoC），回执不明，已停止自动补发，请检查专属旁聊"), persist: true, expectedMsgGen: expectedMsgGen)
                return nil
              }
            }
          } else if action == "error_foreground" || action == "error_background" {
            updateMsg(groupId: groupId, msgId: msgId, status: "error", content: lastRealText, error: .some("成员页面已切离专属聊天室，请切回原聊天室后重试"), persist: true, expectedMsgGen: expectedMsgGen)
            return nil
          }
          continue
        } else {
          mismatchSinceMs = nil
        }

        let stallAct = GroupThreadHelper.sendingStallAction(
          strongDelivery: strongDelivery,
          statusSending: statusSending,
          sendingStatusMs: sendingStatusMs,
          candidateLength: candidateLength,
          assistantTurnPresent: assistantTurnPresent,
          networkActive: networkActive,
          reconcileDone: sendingStallReconcileDone
        )
        if state == "sending_stall_reconcile" || stallAct != "wait_generating" {
          if stallAct == "reconcile_reload" {
            sendingStallReconcileDone = true
            updateMsg(groupId: groupId, msgId: msgId, status: "streaming", content: "疑似卡在传送中，正在重载确认…", expectedMsgGen: expectedMsgGen)
            if pocMuseMember { pendingTurnLedger.noteViewNavigation(accountId: member.key.id) }
            awaitingReloadRecovery = true
            entry.ready = false
            if let bu = boundThreadUrl, let targetUrl = URL(string: bu) {
              entry.webView.load(URLRequest(url: targetUrl))
            } else {
              entry.webView.reload()
            }
            for _ in 0..<35 where !entry.ready {
              if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) { return nil }
              try? await Task.sleep(nanoseconds: 350_000_000)
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            let recSt = await tryRecoverJobAfterReload()
            if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) { return nil }
            if recSt == "recovered" {
              awaitingReloadRecovery = false
            } else if !["recover_hydrating", "recover_id_mismatch", "recover_id_conflict", "route_changed"].contains(recSt) {
              if POC_GROUP_WEBVIEW_ENABLED {
                if recSt == "logged_out" {
                  invalidateAccountSession(member.key.id, change: .expiry)
                  return nil
                }
                updateMsg(groupId: groupId, msgId: msgId, status: "error", content: lastRealText, error: .some("重载后未确认本轮消息锚点（PoC），已停止自动补发，请检查专属旁聊"), persist: true, expectedMsgGen: expectedMsgGen)
                return nil
              }
              awaitingReloadRecovery = false
              _ = await evalJsonObj(sendJs)
            }
            continue
          } else if stallAct == "error_sending_stall" {
            updateMsg(groupId: groupId, msgId: msgId, status: "error", content: lastRealText, error: .some("消息持续卡在「仍在传送中」（sending_stall_confirmed），请前往该账号页面检查网络后重试"), persist: true, expectedMsgGen: expectedMsgGen)
            return nil
          } else if state == "sending_stall_reconcile" {
            continue
          }
        }

        if state == "stalled_retry" {
          let retryAct = GroupThreadHelper.stalledRetryAction(
            strongDelivery: strongDelivery,
            anchorConfirmed: anchorConfirmed,
            strongGenerating: strongGenerating,
            stillUnsent: stillUnsent,
            composerHasPrompt: composerHasPrompt,
            candidateLength: candidateLength,
            sendRetries: sendRetries,
            expectedNewThread: expectedNewThread,
            newThreadCreated: newThreadCreated,
            statusSending: statusSending
          )
          if retryAct == "retry_send" {
            if pocMuseMember && maybeSubmitted {
              // A submit may already have happened (possibly before a
              // reload restored the draft into the composer): read-only
              // verification only, report receipt-unknown instead of resending.
              if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) { return nil }
              updateMsg(groupId: groupId, msgId: msgId, status: "error", content: lastRealText, error: .some("本轮可能已提交但回执不明（PoC），已停止自动补发，请检查专属旁聊"), persist: true, expectedMsgGen: expectedMsgGen)
              return nil
            }
            sendRetries += 1
            _ = await evalJsonObj(sendJs)
            continue
          } else if retryAct == "error_still_unsent" {
            updateMsg(groupId: groupId, msgId: msgId, status: "error", content: lastRealText, error: .some("消息未能自动触发发送，请前往该账号页面检查输入框或网络后重试"), persist: true, expectedMsgGen: expectedMsgGen)
            return nil
          }
          continue
        } else if state == "streaming" {
          // Checkpoint 3 (回调写入): re-verify qualification and current-frame ledger confirmation before any transient or real display.
          if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) { return nil }
          if pocMuseMember && !currentFrameLedgerConfirmed {
            continue
          }
          if !isTransient && !txt.isEmpty {
            boundLockedOrSampled = true
            lastRealText = txt
            if txt != lastDisplayed {
              lastDisplayed = txt
              updateMsg(groupId: groupId, msgId: msgId, status: "streaming", content: txt, expectedMsgGen: expectedMsgGen)
            }
          } else if isTransient && lastRealText.isEmpty && !txt.isEmpty && txt != lastDisplayed {
            lastDisplayed = txt
            updateMsg(groupId: groupId, msgId: msgId, status: "streaming", content: txt, expectedMsgGen: expectedMsgGen)
          }
        } else if state == "done" {
          if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) { return nil }
          if pocMuseMember && !currentFrameLedgerConfirmed {
            continue
          }
          let finalReply = !txt.isEmpty ? txt : lastRealText
          usageTracker.recordMuseTurn(accountId: member.key.id, alias: member.alias, inputText: prompts.combinedWebPrompt, outputText: finalReply)
          updateMsg(groupId: groupId, msgId: msgId, status: "done", content: finalReply, error: .some(nil), persist: true, expectedMsgGen: expectedMsgGen)
          return finalReply
        } else {
          let finalSt = state == "needs_auth" ? "needs_auth" : "error"
          updateMsg(groupId: groupId, msgId: msgId, status: finalSt, content: lastRealText, error: .some((pObj["error"] as? String) ?? "回复异常"), persist: true, expectedMsgGen: expectedMsgGen)
          return nil
        }
      }

      if abortIfCancelledOrDisqualified(flushStoppedSampleIfNeeded) { return nil }
      if !lastRealText.isEmpty {
        updateMsg(groupId: groupId, msgId: msgId, status: "done", content: lastRealText, error: .some(nil), persist: true, expectedMsgGen: expectedMsgGen)
        return lastRealText
      }
      updateMsg(groupId: groupId, msgId: msgId, status: "error", content: "", error: .some("等待回复超时"), persist: true, expectedMsgGen: expectedMsgGen)
      return nil
    } catch is CancellationError {
      return nil
    } catch {
      if abortIfCancelledOrDisqualified(nil) { return nil }
      updateMsg(groupId: groupId, msgId: msgId, status: "error", error: .some(error.localizedDescription), persist: true, expectedMsgGen: expectedMsgGen)
      return nil
    }
  }

  // MARK: - Backup Helpers

  private func buildBackupPayload() async -> BackupPayload {
    var ckMap: [String: [CookieSpec]] = [:]
    for acc in store.accounts { ckMap[acc.id] = await readCookies(fromAccountId: acc.id) }
    return BackupPayload(
      version: 1, exportedAtMs: nowMs(), accounts: store.accounts, accountCookies: ckMap,
      groupChats: store.groupChats, externalAgents: store.externalAgents,
      museCodeProviders: store.museCodeProviders,
      quickPrompts: store.quickPrompts,
      skills: store.skills, plugins: store.plugins, siteAdapterOverrides: store.siteAdapterOverrides
    )
  }

  private func mergeBackupPayload(_ payload: BackupPayload) async -> SyncImportSummary {
    var s = SyncImportSummary(addedAccounts: 0, updatedAccounts: 0, importedCookieAccounts: 0, mergedGroups: 0, mergedExternalAgents: 0, mergedSkills: 0, mergedPlugins: 0)
    for acc in payload.accounts {
      let hasPayloadCookies = payload.accountCookies[acc.id]?.isEmpty == false
      var configChanged = false
      var restoreView = false
      if let idx = store.accounts.firstIndex(where: { $0.id == acc.id }) {
        configChanged = (acc.proxyUrl != nil && acc.proxyUrl != store.accounts[idx].proxyUrl)
          || (acc.timezone != nil && acc.timezone != store.accounts[idx].timezone)
        store.accounts[idx].email = acc.email ?? store.accounts[idx].email
        store.accounts[idx].proxyUrl = acc.proxyUrl ?? store.accounts[idx].proxyUrl
        store.accounts[idx].timezone = acc.timezone ?? store.accounts[idx].timezone
        s.updatedAccounts += 1
        if configChanged || hasPayloadCookies {
          invalidateAccountSession(acc.id, change: hasPayloadCookies ? .replacement : .configuration)
          if POC_GROUP_WEBVIEW_ENABLED, let old = warmPool.removeValue(forKey: acc.id) {
            restoreView = true
            old.sessionObserver?.detach()
            old.suspendTask?.cancel()
            old.suspendTask = nil
            old.webView.stopLoading()
            old.webView.removeFromSuperview()
          }
        }
      } else {
        store.accounts.append(acc)
        s.addedAccounts += 1
        if POC_GROUP_WEBVIEW_ENABLED && (hasPayloadCookies || acc.authState != "unknown" || groupSessions[acc.id] != nil) {
          _ = groupSessions[acc.id, default: GroupSession()].revoke(.replacement)
        }
      }
      var wroteLoginData = false
      if let cookies = payload.accountCookies[acc.id], !cookies.isEmpty {
        let n = await writeCookies(cookies, toAccountId: acc.id)
        if n > 0 {
          s.importedCookieAccounts += 1
          wroteLoginData = true
          let exp = summarizeCookieExpiry(cookies)
          if let idx = store.accounts.firstIndex(where: { $0.id == acc.id }) {
            store.accounts[idx].cookieExpiresAtMs = exp.expiresAtMs
            store.accounts[idx].cookieSessionOnly = exp.sessionOnly
          }
        }
      }
      if POC_GROUP_WEBVIEW_ENABLED && wroteLoginData {
        accountErrors.removeValue(forKey: acc.id)
        groupSessions[acc.id]?.noteLoginDataWritten()
      }
      if restoreView {
        _ = try? await ensureAccountView(acc.id, foreground: activeAccountId == acc.id || splitSecondaryAccountId == acc.id)
      } else if POC_GROUP_WEBVIEW_ENABLED,
                warmPool[acc.id] == nil,
                (wroteLoginData || (configChanged && groupSessions[acc.id]?.pendingLoginVerification == true)) {
        enqueueColdRecovery(accountId: acc.id, generation: generation(acc.id))
      }
    }
    for e in payload.externalAgents where !store.externalAgents.contains(where: { $0.id == e.id }) {
      if externalAgentGenerations[e.id] != nil {
        externalAgentGenerations[e.id, default: 0] += 1
      }
      store.externalAgents.append(e); s.mergedExternalAgents += 1
    }
    for mp in payload.museCodeProviders ?? [] where !store.museCodeProviders.contains(where: { $0.id == mp.id }) {
      store.museCodeProviders.append(mp)
    }
    for qp in payload.quickPrompts ?? [] where !store.quickPrompts.contains(where: { $0.id == qp.id }) {
      store.quickPrompts.append(qp)
    }
    for g in payload.groupChats where !store.groupChats.contains(where: { $0.id == g.id }) {
      store.groupChats.append(g); s.mergedGroups += 1
    }
    for sk in payload.skills where !store.skills.contains(where: { $0.slug == sk.slug }) {
      store.skills.append(sk); s.mergedSkills += 1
    }
    for pl in payload.plugins where !pl.builtin && !store.plugins.contains(where: { $0.id == pl.id }) {
      store.plugins.append(pl); s.mergedPlugins += 1
    }
    store.plugins = ensureBuiltinPlugins(store.plugins)
    if activeAccountId == nil { activeAccountId = store.accounts.first?.id }
    await syncPluginsToAllViews()
    return s
  }

  // MARK: - Mobile Relay (LAN HTTP + Remote E2EE WebSocket)

  private func resolveMobileDistDir() -> URL {
    if let resDir = Bundle.main.resourceURL?.appendingPathComponent("mobile", isDirectory: true),
       FileManager.default.fileExists(atPath: resDir.appendingPathComponent("index.html").path) {
      return resDir
    }
    let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let devDir = cwd.appendingPathComponent("dist-mobile", isDirectory: true)
    if FileManager.default.fileExists(atPath: devDir.appendingPathComponent("index.html").path) {
      return devDir
    }
    return cwd.appendingPathComponent("docs/mobile", isDirectory: true)
  }

  private func setupMuseCodeProxy() {
    museCodeProxy.onUsageRecorded = { [weak self] provider, model, usage in
      guard let self else { return }
      self.usageTracker.recordByok(
        source: "muse_code",
        providerId: provider.id,
        providerName: provider.name,
        model: model,
        inputTokens: usage.inputTokens,
        outputTokens: usage.outputTokens,
        totalTokens: usage.totalTokens,
        exact: usage.exact
      )
      Task { @MainActor in
        self.emitSnapshot()
      }
    }
    museCodeProxy.onStatusChanged = { [weak self] in
      Task { @MainActor in
        self?.emitSnapshot()
      }
    }
    let activeRec = store.museCodeProviders.first(where: { $0.id == store.activeMuseCodeProviderId })
    museCodeProxy.configure(
      enabled: store.museCodeProxyEnabled,
      port: store.museCodeProxyPort,
      activeProvider: activeRec
    )
    setupMcpGateway()
    registerGlobalQuickSendHotKey()
  }

  private func setupMcpGateway() {
    if store.mcpGatewayToken.trimmingCharacters(in: .whitespacesAndNewlines).count >= 12 {
      mcpGateway.configure(enabled: false, port: store.mcpGatewayPort, token: store.mcpGatewayToken)
    } else if store.mcpGatewayEnabled {
      store.mcpGatewayToken = mcpGateway.currentToken()
      _ = persistAndEmit()
    }
    mcpGateway.onToolCall = { [weak self] name, toolArgs in
      guard let self else { return ["ok": false, "error": "app unavailable"] }
      return await self.handleMcpGatewayToolCall(name: name, arguments: toolArgs)
    }
    if store.mcpGatewayEnabled {
      mcpGateway.configure(enabled: true, port: store.mcpGatewayPort, token: store.mcpGatewayToken)
    }
  }

  private func parseCarbonHotkey(_ raw: String) -> (keyCode: UInt32, modifiers: UInt32)? {
    var mods: UInt32 = 0
    var keyCode: UInt32? = nil
    let letterMap: [String: UInt32] = [
      "A": UInt32(kVK_ANSI_A), "B": UInt32(kVK_ANSI_B), "C": UInt32(kVK_ANSI_C), "D": UInt32(kVK_ANSI_D),
      "E": UInt32(kVK_ANSI_E), "F": UInt32(kVK_ANSI_F), "G": UInt32(kVK_ANSI_G), "H": UInt32(kVK_ANSI_H),
      "I": UInt32(kVK_ANSI_I), "J": UInt32(kVK_ANSI_J), "K": UInt32(kVK_ANSI_K), "L": UInt32(kVK_ANSI_L),
      "M": UInt32(kVK_ANSI_M), "N": UInt32(kVK_ANSI_N), "O": UInt32(kVK_ANSI_O), "P": UInt32(kVK_ANSI_P),
      "Q": UInt32(kVK_ANSI_Q), "R": UInt32(kVK_ANSI_R), "S": UInt32(kVK_ANSI_S), "T": UInt32(kVK_ANSI_T),
      "U": UInt32(kVK_ANSI_U), "V": UInt32(kVK_ANSI_V), "W": UInt32(kVK_ANSI_W), "X": UInt32(kVK_ANSI_X),
      "Y": UInt32(kVK_ANSI_Y), "Z": UInt32(kVK_ANSI_Z),
      "0": UInt32(kVK_ANSI_0), "1": UInt32(kVK_ANSI_1), "2": UInt32(kVK_ANSI_2), "3": UInt32(kVK_ANSI_3),
      "4": UInt32(kVK_ANSI_4), "5": UInt32(kVK_ANSI_5), "6": UInt32(kVK_ANSI_6), "7": UInt32(kVK_ANSI_7),
      "8": UInt32(kVK_ANSI_8), "9": UInt32(kVK_ANSI_9),
      "SPACE": UInt32(kVK_Space),
      "F1": UInt32(kVK_F1), "F2": UInt32(kVK_F2), "F3": UInt32(kVK_F3), "F4": UInt32(kVK_F4),
      "F5": UInt32(kVK_F5), "F6": UInt32(kVK_F6), "F7": UInt32(kVK_F7), "F8": UInt32(kVK_F8),
      "F9": UInt32(kVK_F9), "F10": UInt32(kVK_F10), "F11": UInt32(kVK_F11), "F12": UInt32(kVK_F12)
    ]
    for rawPart in raw.split(separator: "+") {
      let part = rawPart.trimmingCharacters(in: .whitespaces).uppercased()
      switch part {
      case "CTRL", "CONTROL": mods |= UInt32(controlKey)
      case "ALT", "OPTION", "OPT": mods |= UInt32(optionKey)
      case "SHIFT": mods |= UInt32(shiftKey)
      case "META", "CMD", "COMMAND", "SUPER", "WIN": mods |= UInt32(cmdKey)
      default:
        if let code = letterMap[part] { keyCode = code }
      }
    }
    guard let code = keyCode, (mods & UInt32(controlKey | optionKey | cmdKey)) != 0 else { return nil }
    return (code, mods)
  }

  private static func normalizeThreadUrl(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let comps = URLComponents(string: trimmed) else {
      return trimmed.lowercased()
    }
    let scheme = (comps.scheme ?? "https").lowercased()
    let host = (comps.host ?? "").lowercased()
    var path = comps.path
    while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
    let query = comps.percentEncodedQuery.map { "?\($0)" } ?? ""
    return "\(scheme)://\(host)\(path)\(query)".lowercased()
  }

  @discardableResult
  private func registerGlobalQuickSendHotKey() -> Bool {
    if let old = globalQuickSendHotKeyRef {
      UnregisterEventHotKey(old)
      globalQuickSendHotKeyRef = nil
    }
    if globalHotKeyHandlerRef == nil {
      var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
      let selfPtr = Unmanaged.passUnretained(self).toOpaque()
      var handlerRef: EventHandlerRef?
      let status = InstallEventHandler(
        GetApplicationEventTarget(),
        { _, _, userData -> OSStatus in
          guard let userData else { return noErr }
          let ctrl = Unmanaged<AppController>.fromOpaque(userData).takeUnretainedValue()
          Task { @MainActor in
            ctrl.triggerGlobalQuickSend()
          }
          return noErr
        },
        1,
        &eventType,
        selfPtr,
        &handlerRef
      )
      if status == noErr {
        globalHotKeyHandlerRef = handlerRef
      }
    }
    guard globalHotKeyHandlerRef != nil else { return false }
    guard let parsed = parseCarbonHotkey(store.settings.quickSendHotkey) else { return false }
    let hotKeyID = EventHotKeyID(signature: OSType(0x4D535153), id: 1) // 'MSQS'
    var hkRef: EventHotKeyRef?
    if RegisterEventHotKey(parsed.keyCode, parsed.modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hkRef) == noErr {
      globalQuickSendHotKeyRef = hkRef
      return true
    }
    return false
  }

  private func triggerGlobalQuickSend() {
    NSApp.activate(ignoringOtherApps: true)
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
    uiWebView?.evaluateJavaScript("window.__museOpenQuickSend && window.__museOpenQuickSend();", completionHandler: nil)
  }

  private func setupRelayService() {
    let dir = resolveMobileDistDir()
    let svc = RelayService(
      mobileDistDir: dir,
      rpcHandler: { [weak self] method, params in
        guard let self else { return (false, nil, "桌面端正在关闭") }
        return await self.handleRelayRpc(method: method, params: params)
      },
      onStateChange: { [weak self] newState in
        guard let self else { return }
        self.relayState = newState
        self.emitSnapshot()
      }
    )
    self.relayService = svc
    svc.applyConfig(store.settings.relay)

    let wsNc = NSWorkspace.shared.notificationCenter
    wsNc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak svc] _ in
      svc?.handleSystemSleep()
    }
    wsNc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak svc] _ in
      svc?.handleSystemWake()
    }
    wsNc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak svc] _ in
      svc?.ensureConnectedOnScreenWake()
    }
  }

  private func resolveMemberDisplayName(_ key: MemberKey) -> String {
    if key.kind == "muse" {
      return store.accounts.first(where: { $0.id == key.id })?.alias ?? "Muse"
    }
    return store.externalAgents.first(where: { $0.id == key.id })?.name ?? key.id
  }

  private func markAccountRelayActive(_ accId: String, ttlMs: Int64 = 18_000) {
    relayActiveUntilMs[accId] = max(relayActiveUntilMs[accId] ?? 0, nowMs() + ttlMs)
    relayCleanupTask?.cancel()
    relayCleanupTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(max(1, ttlMs + 800)) * 1_000_000)
      guard let self, !Task.isCancelled, !self.isQuitting else { return }
      let now = nowMs()
      self.relayActiveUntilMs = self.relayActiveUntilMs.filter { $0.value > now }
      self.layoutWebViews()
    }
  }

  private func prepareAccountViewForRelay(_ accId: String) async throws -> WarmMuseView {
    markAccountRelayActive(accId)
    let existed = warmPool[accId] != nil
    let entry = try await ensureAccountView(accId, foreground: false)
    let wasHidden = entry.webView.isHidden
    setBackgroundSuspended(entry, false)
    layoutWebViews()
    if !entry.ready {
      for _ in 0..<24 where !entry.ready {
        try? await Task.sleep(nanoseconds: 250_000_000)
      }
    }
    if wasHidden || !existed {
      _ = try? await entry.webView.evaluateJavaScript(MuseScripts.wakeGroupWebViewJs)
      _ = try? await entry.webView.evaluateJavaScript(MuseScripts.foregroundResumeReflowJs)
      try? await Task.sleep(nanoseconds: 260_000_000)
    } else {
      _ = try? await entry.webView.evaluateJavaScript(MuseScripts.wakeGroupWebViewJs)
    }
    return entry
  }

  func handleChildSpaceBridgeMessage(_ payload: [String: Any]) {
    guard let accId = payload["accountId"] as? String, !accId.isEmpty else { return }
    let w = (payload["frameW"] as? Int) ?? (payload["frameW"] as? NSNumber)?.intValue ?? 0
    let h = (payload["frameH"] as? Int) ?? (payload["frameH"] as? NSNumber)?.intValue ?? 0
    if w > 0 && h > 0 && (w < 180 || h < 140) { return }
    let frameKey = ((payload["frameKey"] as? String) ?? (payload["url"] as? String) ?? "frame").trimmingCharacters(in: .whitespacesAndNewlines)
    var enriched = payload
    enriched["receivedAtMs"] = nowMs()
    var bucket = childSpaceFrames[accId] ?? [:]
    bucket[frameKey.isEmpty ? "frame" : frameKey] = enriched
    if bucket.count > 12 {
      let oldest = bucket.min { (($0.value["receivedAtMs"] as? Int64) ?? 0) < (($1.value["receivedAtMs"] as? Int64) ?? 0) }
      if let k = oldest?.key { bucket.removeValue(forKey: k) }
    }
    childSpaceFrames[accId] = bucket
  }

  private func bestChildSpaceFrame(accId: String, minReceivedAtMs: Int64) -> [String: Any]? {
    guard let bucket = childSpaceFrames[accId], !bucket.isEmpty else { return nil }
    var best: [String: Any]? = nil
    var bestScore: Double = -1
    for (_, item) in bucket {
      let recAt = (item["receivedAtMs"] as? Int64) ?? 0
      if recAt < minReceivedAtMs { continue }
      let htmlLen = ((item["html"] as? String) ?? "").count
      let textLen = (item["visibleTextLen"] as? Int) ?? (item["textLen"] as? Int) ?? 0
      let hasVisual = (item["hasVisual"] as? Bool) ?? false
      if textLen < 6 && !hasVisual && htmlLen < 140 { continue }
      let fw = Double((item["frameW"] as? Int) ?? (item["frameW"] as? NSNumber)?.intValue ?? 400)
      let fh = Double((item["frameH"] as? Int) ?? (item["frameH"] as? NSNumber)?.intValue ?? 400)
      let areaScore = min(fw * fh, 1_500_000) / 10_000.0
      let contentScore = Double(min(textLen, 4000)) * 0.25 + (hasVisual ? 80.0 : 0.0) + Double(min(htmlLen, 40000)) * 0.004
      let score = areaScore + contentScore
      if score > bestScore {
        bestScore = score
        best = item
      }
    }
    return best
  }

  private func collectSpaceDetailPayload(
    accId: String,
    entry: WarmMuseView,
    fallbackTitle: String?,
    startedAtMs: Int64,
    wantSnapshot: Bool,
    maxWaitAttempts: Int
  ) async -> [String: Any] {
    var htmlObj: [String: Any] = [:]
    var chosenChild: [String: Any]? = nil
    let tries = max(1, maxWaitAttempts)
    let minRecAt = startedAtMs - 2500

    for attempt in 0..<tries {
      let raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayCaptureSpaceHtmlJs)) as? String ?? "{}"
      htmlObj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
      if let child = bestChildSpaceFrame(accId: accId, minReceivedAtMs: minRecAt) {
        chosenChild = child
        break
      }
      let srcdocHtml = (htmlObj["srcdocHtml"] as? String) ?? ""
      if srcdocHtml.count >= 120 && attempt >= 1 {
        break
      }
      let mainVisLen = (htmlObj["visibleTextLen"] as? Int) ?? (htmlObj["textLen"] as? Int) ?? 0
      let mainHasVisual = (htmlObj["hasVisual"] as? Bool) ?? false
      let mainIsChatLike = (htmlObj["isChatLike"] as? Bool) ?? false
      let mainSource = (htmlObj["sourceKind"] as? String) ?? "main"
      let iframeCount = (htmlObj["iframeCount"] as? Int) ?? 0
      if mainSource == "child_iframe" && (mainVisLen >= 10 || mainHasVisual) {
        break
      }
      if iframeCount == 0 && !mainIsChatLike && (mainVisLen >= 40 || (mainVisLen >= 12 && mainHasVisual)) && attempt >= 2 {
        break
      }
      if attempt == 2 || attempt == 5 {
        _ = try? await entry.webView.evaluateJavaScript(MuseScripts.foregroundResumeReflowJs)
      }
      if attempt < tries - 1 {
        try? await Task.sleep(nanoseconds: 480_000_000)
      }
    }

    // Re-check child frame one last time (including slightly older cached frame if same Space didn't reload)
    if chosenChild == nil {
      chosenChild = bestChildSpaceFrame(accId: accId, minReceivedAtMs: startedAtMs - 15_000)
    }

    let viewRaw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayReadSectionViewJs)) as? String ?? "{}"
    let viewObj = (try? JSONSerialization.jsonObject(with: Data(viewRaw.utf8)) as? [String: Any]) ?? [:]
    let chatObj = await readChatWithHydrationRetry(entry, maxAttempts: 1)

    let mainHtml = (htmlObj["html"] as? String) ?? ""
    let mainCss = (htmlObj["css"] as? String) ?? ""
    let mainLinks = (htmlObj["links"] as? [String]) ?? []
    let mainBaseUrl = (htmlObj["baseUrl"] as? String) ?? (viewObj["url"] as? String) ?? (entry.webView.url?.absoluteString ?? "https://muse.ai/")
    let mainHtmlClass = (htmlObj["htmlClass"] as? String) ?? ""
    let mainHtmlTheme = (htmlObj["htmlTheme"] as? String) ?? ""
    let mainHtmlStyle = (htmlObj["htmlStyle"] as? String) ?? ""
    let mainVisTextLen = (htmlObj["visibleTextLen"] as? Int) ?? (htmlObj["textLen"] as? Int) ?? 0
    let mainIsChatLike = (htmlObj["isChatLike"] as? Bool) ?? false
    let mainSummary = (htmlObj["summaryText"] as? String) ?? ""
    let srcdocHtml = (htmlObj["srcdocHtml"] as? String) ?? ""

    let childHtml = (chosenChild?["html"] as? String) ?? ""
    let childCss = (chosenChild?["css"] as? String) ?? ""
    let childLinks = (chosenChild?["links"] as? [String]) ?? []
    let childBaseUrl = (chosenChild?["baseUrl"] as? String) ?? (chosenChild?["url"] as? String) ?? mainBaseUrl
    let childHtmlClass = (chosenChild?["htmlClass"] as? String) ?? ""
    let childHtmlTheme = (chosenChild?["htmlTheme"] as? String) ?? ""
    let childHtmlStyle = (chosenChild?["htmlStyle"] as? String) ?? ""
    let childVisTextLen = (chosenChild?["visibleTextLen"] as? Int) ?? (chosenChild?["textLen"] as? Int) ?? 0
    let childSummary = (chosenChild?["summaryText"] as? String) ?? ""

    let useChild = !childHtml.isEmpty
    let useSrcdoc = !useChild && srcdocHtml.count >= 120
    let finalHtml = useChild ? childHtml : (useSrcdoc ? srcdocHtml : (mainIsChatLike ? "" : mainHtml))
    let finalCss = useChild ? childCss : (useSrcdoc ? "" : mainCss)
    let finalLinks = useChild ? childLinks : (useSrcdoc ? [] : mainLinks)
    let finalBaseUrl = useChild ? childBaseUrl : mainBaseUrl
    let finalHtmlClass = useChild ? childHtmlClass : (useSrcdoc ? "" : mainHtmlClass)
    let finalHtmlTheme = useChild ? childHtmlTheme : (useSrcdoc ? "" : mainHtmlTheme)
    let finalHtmlStyle = useChild ? childHtmlStyle : (useSrcdoc ? "" : mainHtmlStyle)
    let finalVisTextLen = useChild ? childVisTextLen : (useSrcdoc ? srcdocHtml.count : (mainIsChatLike ? 0 : mainVisTextLen))
    let finalBg = useChild ? ((chosenChild?["bodyBg"] as? String) ?? "") : ((htmlObj["bodyBg"] as? String) ?? "")
    let finalColor = useChild ? ((chosenChild?["bodyColor"] as? String) ?? "") : ((htmlObj["bodyColor"] as? String) ?? "")
    let finalSummary = !childSummary.isEmpty ? childSummary : (!mainSummary.isEmpty ? mainSummary : ((viewObj["summaryText"] as? String) ?? ""))
    let cropDict = (htmlObj["cropRect"] as? [String: Any]) ?? (viewObj["cropRect"] as? [String: Any])

    var payload: [String: Any] = [
      "accountId": accId,
      "title": (fallbackTitle?.isEmpty == false ? fallbackTitle! : ((chosenChild?["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (viewObj["title"] as? String) ?? "空间")),
      "url": (viewObj["url"] as? String) ?? (entry.webView.url?.absoluteString ?? "https://muse.ai/"),
      "tabs": (viewObj["tabs"] as? [[String: Any]]) ?? [],
      "items": (viewObj["items"] as? [[String: Any]]) ?? [],
      "actions": (viewObj["actions"] as? [[String: Any]]) ?? [],
      "summaryText": finalSummary,
      "spaceHtml": finalHtml,
      "spaceCss": finalCss,
      "spaceLinks": finalLinks,
      "spaceBaseUrl": finalBaseUrl,
      "spaceHtmlClass": finalHtmlClass,
      "spaceHtmlTheme": finalHtmlTheme,
      "spaceHtmlStyle": finalHtmlStyle,
      "spaceIsFullDoc": useSrcdoc,
      "visibleTextLen": finalVisTextLen,
      "spaceBg": finalBg,
      "spaceColor": finalColor,
      "spaceSource": useChild ? "child_iframe" : (useSrcdoc ? "srcdoc_iframe" : ((htmlObj["sourceKind"] as? String) ?? "main")),
      "hasIframe": ((htmlObj["iframeCount"] as? Int) ?? 0) > 0 || ((viewObj["hasIframe"] as? Bool) ?? false),
      "hasCrossOriginIframe": (viewObj["hasCrossOriginIframe"] as? Bool) ?? false,
      "hasComposer": (chatObj["hasComposer"] as? Bool) ?? false,
      "isGenerating": (chatObj["isGenerating"] as? Bool) ?? false,
      "messages": (chatObj["messages"] as? [[String: Any]]) ?? [],
      "diag": [
        "iframeCount": (htmlObj["iframeCount"] as? Int) ?? 0,
        "childFrames": childSpaceFrames[accId]?.count ?? 0,
        "hasSrcdoc": useSrcdoc,
        "mainIsChatLike": mainIsChatLike,
        "source": useChild ? "child_iframe" : (useSrcdoc ? "srcdoc_iframe" : ((htmlObj["sourceKind"] as? String) ?? "main")),
      ],
    ]
    if let cropDict {
      payload["cropRect"] = cropDict
    }
    if wantSnapshot || finalHtml.count < 80 {
      if let snap = await captureSpaceSnapshot(entry.webView, cropRectDict: cropDict) {
        payload["snapshotDataUrl"] = snap.dataUrl
        payload["cropRect"] = snap.crop
      }
    }
    return payload
  }

  private func captureSpaceSnapshot(_ webView: WKWebView, cropRectDict: [String: Any]?) async -> (dataUrl: String, crop: [String: Double])? {
    let bounds = webView.bounds
    guard bounds.width >= 100, bounds.height >= 100 else { return nil }
    var cx: CGFloat = 0
    var cy: CGFloat = 0
    var cw: CGFloat = bounds.width
    var ch: CGFloat = bounds.height
    if let dict = cropRectDict {
      let rx = CGFloat((dict["x"] as? NSNumber)?.doubleValue ?? 0)
      let ry = CGFloat((dict["y"] as? NSNumber)?.doubleValue ?? 0)
      let rw = CGFloat((dict["w"] as? NSNumber)?.doubleValue ?? Double(bounds.width))
      let rh = CGFloat((dict["h"] as? NSNumber)?.doubleValue ?? Double(bounds.height))
      if rw >= 160 && rh >= 140 {
        cx = max(0, min(bounds.width - 120, rx))
        cy = max(0, min(bounds.height - 120, ry))
        cw = max(120, min(bounds.width - cx, rw))
        ch = max(120, min(bounds.height - cy, rh))
      }
    }

    let makeSnap = { (targetWidth: Int, quality: CGFloat) async -> Data? in
      let cfg = WKSnapshotConfiguration()
      cfg.rect = CGRect(x: cx, y: cy, width: cw, height: ch)
      cfg.snapshotWidth = NSNumber(value: targetWidth)
      cfg.afterScreenUpdates = true
      guard let img = try? await webView.takeSnapshot(configuration: cfg),
            let cgImg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        return nil
      }
      let rep = NSBitmapImageRep(cgImage: cgImg)
      return rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
    }

    webView.isHidden = false
    webView.needsLayout = true
    webView.needsDisplay = true
    webView.layoutSubtreeIfNeeded()
    _ = try? await webView.evaluateJavaScript(MuseScripts.foregroundResumeReflowJs)
    try? await Task.sleep(nanoseconds: 140_000_000)

    let idealW = Int(min(max(cw, 380), 760))
    var jpegData = await makeSnap(idealW, 0.72)
    // Detect near-blank white snapshot (< 10KB for a full pane) and retry once after reflow
    if let d = jpegData, d.count < 10_000, cw >= 320, ch >= 320 {
      _ = try? await webView.evaluateJavaScript(MuseScripts.foregroundResumeReflowJs)
      try? await Task.sleep(nanoseconds: 720_000_000)
      if let retried = await makeSnap(idealW, 0.72), retried.count > d.count {
        jpegData = retried
      }
    }
    if let d = jpegData, d.count > 145_000 {
      if let smaller = await makeSnap(min(idealW, 640), 0.54) { jpegData = smaller }
    }
    if let d = jpegData, d.count > 195_000 {
      if let smaller = await makeSnap(min(idealW, 520), 0.44) { jpegData = smaller }
    }
    guard let finalData = jpegData, !finalData.isEmpty else { return nil }
    let b64 = finalData.base64EncodedString()
    return ("data:image/jpeg;base64,\(b64)", ["x": Double(cx), "y": Double(cy), "w": Double(cw), "h": Double(ch)])
  }

  private func dispatchNativeWebViewClick(_ webView: WKWebView, vx: Double, vy: Double) {
    guard let win = webView.window else { return }
    let localY = webView.isFlipped ? CGFloat(vy) : (webView.bounds.height - CGFloat(vy))
    let localPt = NSPoint(x: CGFloat(vx), y: localY)
    let winPt = webView.convert(localPt, to: nil)
    let ts = ProcessInfo.processInfo.systemUptime
    if let down = NSEvent.mouseEvent(
      with: .leftMouseDown,
      location: winPt,
      modifierFlags: [],
      timestamp: ts,
      windowNumber: win.windowNumber,
      context: nil,
      eventNumber: 0,
      clickCount: 1,
      pressure: 1.0
    ) {
      webView.mouseDown(with: down)
    }
    if let up = NSEvent.mouseEvent(
      with: .leftMouseUp,
      location: winPt,
      modifierFlags: [],
      timestamp: ts + 0.03,
      windowNumber: win.windowNumber,
      context: nil,
      eventNumber: 0,
      clickCount: 1,
      pressure: 0.0
    ) {
      webView.mouseUp(with: up)
    }
  }

  private func dispatchNativeWebViewScroll(_ webView: WKWebView, vx: Double, vy: Double, deltaY: Double) {
    guard let win = webView.window else { return }
    // Convert DOM deltaY (positive = scroll down) into macOS wheel delta (negative = scroll down)
    let wheelPixels = Int32(max(-600, min(600, -deltaY)))
    guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: wheelPixels, wheel2: 0, wheel3: 0) else { return }
    let localY = webView.isFlipped ? CGFloat(vy) : (webView.bounds.height - CGFloat(vy))
    let winPt = webView.convert(NSPoint(x: CGFloat(vx), y: localY), to: nil)
    let screenPt = win.convertPoint(toScreen: winPt)
    if let mainH = NSScreen.screens.first?.frame.height {
      cg.location = CGPoint(x: screenPt.x, y: mainH - screenPt.y)
    }
    if let ev = NSEvent(cgEvent: cg) {
      webView.scrollWheel(with: ev)
    }
  }

  private func ensureMobileMirrorView(_ accId: String) async throws -> MobileMirrorView {
    guard let acc = store.accounts.first(where: { $0.id == accId }) else {
      throw AppError("账号不存在")
    }
    let mirrorW: CGFloat = 390
    let mirrorH: CGFloat = 680
    if mobileMirrorWindow == nil {
      let win = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: mirrorW, height: mirrorH),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
      )
      win.isOpaque = false
      win.backgroundColor = .white
      win.alphaValue = 0.01
      win.ignoresMouseEvents = true
      win.isExcludedFromWindowsMenu = true
      win.hasShadow = false
      win.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle, .stationary]
      let cv = NSView(frame: NSRect(x: 0, y: 0, width: mirrorW, height: mirrorH))
      cv.wantsLayer = true
      win.contentView = cv
      win.orderBack(nil)
      mobileMirrorWindow = win
      mobileMirrorContainer = cv
    }

    let entry: MobileMirrorView
    if let existing = mobileMirrorPool[accId] {
      existing.lastUsedMs = nowMs()
      entry = existing
    } else {
      if mobileMirrorPool.count >= 3,
         let victim = mobileMirrorPool.values.filter({ $0.accountId != accId }).min(by: { $0.lastUsedMs < $1.lastUsedMs }) {
        victim.webView.stopLoading()
        victim.webView.removeFromSuperview()
        mobileMirrorPool.removeValue(forKey: victim.accountId)
      }
      entry = MobileMirrorView(accountId: accId, account: acc, frame: NSRect(x: 0, y: 0, width: mirrorW, height: mirrorH))
      mobileMirrorPool[accId] = entry
      mobileMirrorContainer?.addSubview(entry.webView)
    }

    activeMobileMirrorAccountId = accId
    for (id, mv) in mobileMirrorPool {
      mv.webView.isHidden = (id != accId)
    }
    mobileMirrorWindow?.orderBack(nil)

    if !entry.ready {
      for _ in 0..<24 where !entry.ready {
        try? await Task.sleep(nanoseconds: 220_000_000)
      }
      try? await Task.sleep(nanoseconds: 350_000_000)
    }
    return entry
  }

  private func fastFrameHash(_ data: Data) -> String {
    var h: UInt64 = 14695981039346656037
    let step = max(1, data.count / 512)
    var i = 0
    data.withUnsafeBytes { raw in
      guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
      while i < data.count {
        h ^= UInt64(ptr[i])
        h &*= 1099511628211
        i += step
      }
    }
    h ^= UInt64(data.count)
    h &*= 1099511628211
    return String(h, radix: 16)
  }

  private func captureMobileMirrorFrame(_ webView: WKWebView) async -> (dataUrl: String, hash: String)? {
    let bounds = webView.bounds
    guard bounds.width >= 100, bounds.height >= 100 else { return nil }
    webView.isHidden = false
    webView.needsLayout = true
    webView.needsDisplay = true
    webView.layoutSubtreeIfNeeded()

    let cfg = WKSnapshotConfiguration()
    cfg.rect = bounds
    cfg.snapshotWidth = NSNumber(value: 520)
    // afterScreenUpdates = false prevents WebKit from stalling for seconds on occluded/orderBack windows!
    cfg.afterScreenUpdates = false
    guard let img = try? await webView.takeSnapshot(configuration: cfg),
          let cgImg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
      return nil
    }
    let rep = NSBitmapImageRep(cgImage: cgImg)
    var jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.58])
    if let d = jpegData, d.count > 85_000 {
      if let smaller = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.42]) {
        jpegData = smaller
      }
    }
    if let d = jpegData, d.count > 130_000 {
      if let smaller = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.32]) {
        jpegData = smaller
      }
    }
    guard let finalData = jpegData, !finalData.isEmpty else { return nil }
    let hash = fastFrameHash(finalData)
    return ("data:image/jpeg;base64,\(finalData.base64EncodedString())", hash)
  }

  private func readChatWithHydrationRetry(_ entry: WarmMuseView, maxAttempts: Int = 6) async -> [String: Any] {
    var lastObj: [String: Any] = [:]
    let tries = max(1, maxAttempts)
    for attempt in 0..<tries {
      let raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayReadChatJs)) as? String ?? "{}"
      let obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
      lastObj = obj
      let msgs = (obj["messages"] as? [[String: Any]]) ?? []
      let hasComposer = (obj["hasComposer"] as? Bool) ?? false
      let bodyLen = (obj["bodyLen"] as? Int) ?? 0
      if !msgs.isEmpty { break }
      // If composer is ready and page body has settled after 1 extra pass, accept empty conversation
      if hasComposer && bodyLen >= 80 && attempt >= 2 { break }
      if attempt < tries - 1 {
        try? await Task.sleep(nanoseconds: 450_000_000)
      }
    }
    return lastObj
  }

  private func handleRelayRpc(method: String, params: [String: Any]) async -> (ok: Bool, data: Any?, error: String?) {
    do {
      switch method {
      case "relay.snapshot":
        let accList: [[String: Any]] = store.accounts.map { acc in
          var item: [String: Any] = [
            "id": acc.id,
            "alias": acc.alias,
            "authState": acc.authState,
            "botState": accountBotStates[acc.id] ?? "idle",
            "pinned": acc.pinned,
            "tags": acc.tags,
            "warm": warmPool[acc.id]?.ready ?? false,
          ]
          if let email = acc.email { item["email"] = email }
          if let av = acc.avatarUrl { item["avatarUrl"] = av }
          if let qt = acc.quotaText { item["quotaText"] = qt }
          if let qp = acc.quotaPercent { item["quotaPercent"] = qp }
          if let qd = acc.quotaDetail, let qdObj = try? toJsonObj(qd) { item["quotaDetail"] = qdObj }
          return item
        }
        let grpList: [[String: Any]] = store.groupChats.map { g in
          let members: [[String: Any]] = g.members.map { m in
            ["kind": m.kind, "id": m.id, "name": resolveMemberDisplayName(m)]
          }
          let lastPreview = g.messages.last?.content.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80) ?? ""
          return [
            "id": g.id,
            "name": g.name,
            "workflowMode": g.workflowMode,
            "members": members,
            "messageCount": g.messages.count,
            "lastPreview": String(lastPreview),
          ]
        }
        let qpList: [[String: Any]] = store.quickPrompts.map { qp in
          ["id": qp.id, "label": qp.label, "content": qp.content]
        }
        let hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let data: [String: Any] = [
          "hostName": hostName,
          "platform": "darwin",
          "appVersion": currentAppVersion(),
          "activeAccountId": activeAccountId as Any,
          "accounts": accList,
          "groups": grpList,
          "quickPrompts": qpList,
          "ts": nowMs(),
        ]
        return (true, data, nil)

      case "relay.getChat":
        guard let accId = params["accountId"] as? String,
              store.accounts.contains(where: { $0.id == accId }) else {
          return (false, nil, "账号不存在")
        }
        let entry = try await prepareAccountViewForRelay(accId)
        let obj = await readChatWithHydrationRetry(entry)
        let data: [String: Any] = [
          "accountId": accId,
          "title": (obj["title"] as? String) ?? "Muse",
          "url": (obj["url"] as? String) ?? (entry.webView.url?.absoluteString ?? "https://muse.ai/"),
          "isGenerating": (obj["isGenerating"] as? Bool) ?? (accountBotStates[accId] == "working"),
          "hasPendingApproval": (obj["hasPendingApproval"] as? Bool) ?? (accountBotStates[accId] == "needs_auth"),
          "approvalDetail": (obj["approvalDetail"] as? String) ?? "",
          "messages": (obj["messages"] as? [[String: Any]]) ?? [],
        ]
        return (true, data, nil)

      case "relay.loadEarlierChat":
        guard let accId = params["accountId"] as? String,
              store.accounts.contains(where: { $0.id == accId }) else {
          return (false, nil, "账号不存在")
        }
        let entry = try await prepareAccountViewForRelay(accId)
        _ = try? await entry.webView.evaluateJavaScript(MuseScripts.relayScrollEarlierJs)
        try? await Task.sleep(nanoseconds: 700_000_000)
        let obj = await readChatWithHydrationRetry(entry)
        let data: [String: Any] = [
          "accountId": accId,
          "title": (obj["title"] as? String) ?? "Muse",
          "url": (obj["url"] as? String) ?? (entry.webView.url?.absoluteString ?? "https://muse.ai/"),
          "isGenerating": (obj["isGenerating"] as? Bool) ?? (accountBotStates[accId] == "working"),
          "hasPendingApproval": (obj["hasPendingApproval"] as? Bool) ?? (accountBotStates[accId] == "needs_auth"),
          "approvalDetail": (obj["approvalDetail"] as? String) ?? "",
          "messages": (obj["messages"] as? [[String: Any]]) ?? [],
        ]
        return (true, data, nil)

      case "relay.sendChat":
        guard let accId = params["accountId"] as? String,
              store.accounts.contains(where: { $0.id == accId }) else {
          return (false, nil, "账号不存在")
        }
        let text = ((params["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAtts = params["attachments"] != nil ? (try? decodeArg(params["attachments"], as: [GroupChatAttachment].self)) : nil
        let attachments = validateGroupAttachments(rawAtts)
        guard !text.isEmpty || !attachments.isEmpty else { return (false, nil, "消息内容不能为空") }
        let entry = try await prepareAccountViewForRelay(accId)
        let host = entry.webView.url?.host ?? "muse.ai"
        let adapter = resolveAdapterForHost(store.siteAdapterOverrides, host: host)
        let jobId = "relay_\(UUID().uuidString.prefix(8))"
        let promptToSend = text.isEmpty ? "请查看这张图片。" : text
        let sendJs = MuseScripts.buildGroupSendJs(adapter: adapter, jobId: jobId, promptText: promptToSend, attachments: attachments)
        var okSent = false
        var lastErr = "发送失败，请确认账号已登录且页面加载完成"
        for attempt in 0..<8 {
          if let raw = (try? await entry.webView.evaluateJavaScript(sendJs)) as? String,
             let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] {
            if (obj["ok"] as? Bool) == true {
              okSent = true
              break
            }
            let st = (obj["status"] as? String) ?? ""
            lastErr = (obj["error"] as? String) ?? lastErr
            if st != "no_composer" && st != "retry_soon" { break }
          }
          if attempt < 7 { try? await Task.sleep(nanoseconds: 450_000_000) }
        }
        if !okSent { return (false, nil, lastErr) }
        accountBotStates[accId] = "working"
        emitSnapshot()
        return (true, ["sent": true, "accountId": accId], nil)

      case "relay.newChat":
        guard let accId = params["accountId"] as? String,
              store.accounts.contains(where: { $0.id == accId }) else {
          return (false, nil, "账号不存在")
        }
        let entry = try await prepareAccountViewForRelay(accId)
        entry.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
        return (true, ["ok": true], nil)

      case "relay.listThreads":
        guard let accId = params["accountId"] as? String,
              store.accounts.contains(where: { $0.id == accId }) else {
          return (false, nil, "账号不存在")
        }
        let entry = try await prepareAccountViewForRelay(accId)
        var raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayListThreadsJs)) as? String ?? "{}"
        var obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
        var threads = (obj["threads"] as? [[String: Any]]) ?? []
        if threads.isEmpty || (threads.count == 1 && ((threads.first?["isSideChat"] as? Bool) != true)) {
          let openRaw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayOpenSideChatsJs)) as? String ?? "{}"
          let openObj = (try? JSONSerialization.jsonObject(with: Data(openRaw.utf8)) as? [String: Any]) ?? [:]
          if (openObj["clicked"] as? Bool) == true {
            try? await Task.sleep(nanoseconds: 550_000_000)
            raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayListThreadsJs)) as? String ?? "{}"
            obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
            threads = (obj["threads"] as? [[String: Any]]) ?? []
            if threads.isEmpty {
              try? await Task.sleep(nanoseconds: 500_000_000)
              raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayListThreadsJs)) as? String ?? "{}"
              obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
              threads = (obj["threads"] as? [[String: Any]]) ?? []
            }
          }
        }
        return (true, [
          "accountId": accId,
          "url": (obj["url"] as? String) ?? (entry.webView.url?.absoluteString ?? "https://muse.ai/"),
          "title": (obj["title"] as? String) ?? "Muse",
          "threads": threads,
          "sideChats": (obj["sideChats"] as? [[String: Any]]) ?? [],
          "spaces": (obj["spaces"] as? [[String: Any]]) ?? [],
          "navTabs": (obj["navTabs"] as? [[String: Any]]) ?? [],
          "newSideChatLabel": (obj["newSideChatLabel"] as? String) ?? "",
          "newSpaceLabel": (obj["newSpaceLabel"] as? String) ?? "",
        ], nil)

      case "relay.listSpaces":
        guard let accId = params["accountId"] as? String,
              store.accounts.contains(where: { $0.id == accId }) else {
          return (false, nil, "账号不存在")
        }
        let entry = try await prepareAccountViewForRelay(accId)
        var raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayListThreadsJs)) as? String ?? "{}"
        var obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
        var spaces = (obj["spaces"] as? [[String: Any]]) ?? []
        if spaces.isEmpty {
          let openSpRaw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayOpenSpacesJs)) as? String ?? "{}"
          let openSpObj = (try? JSONSerialization.jsonObject(with: Data(openSpRaw.utf8)) as? [String: Any]) ?? [:]
          if (openSpObj["clicked"] as? Bool) == true {
            try? await Task.sleep(nanoseconds: 550_000_000)
            raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayListThreadsJs)) as? String ?? "{}"
            obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
            spaces = (obj["spaces"] as? [[String: Any]]) ?? []
          }
        }
        if spaces.isEmpty {
          let openSideRaw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayOpenSideChatsJs)) as? String ?? "{}"
          let openSideObj = (try? JSONSerialization.jsonObject(with: Data(openSideRaw.utf8)) as? [String: Any]) ?? [:]
          if (openSideObj["clicked"] as? Bool) == true {
            try? await Task.sleep(nanoseconds: 550_000_000)
            raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayListThreadsJs)) as? String ?? "{}"
            obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
            spaces = (obj["spaces"] as? [[String: Any]]) ?? []
          }
        }
        let viewRaw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayReadSectionViewJs)) as? String ?? "{}"
        let viewObj = (try? JSONSerialization.jsonObject(with: Data(viewRaw.utf8)) as? [String: Any]) ?? [:]
        return (true, [
          "accountId": accId,
          "title": (obj["title"] as? String) ?? "空间",
          "url": (obj["url"] as? String) ?? (entry.webView.url?.absoluteString ?? "https://muse.ai/"),
          "spaces": spaces,
          "items": (viewObj["items"] as? [[String: Any]]) ?? [],
          "actions": (viewObj["actions"] as? [[String: Any]]) ?? [],
          "navTabs": (obj["navTabs"] as? [[String: Any]]) ?? (viewObj["navTabs"] as? [[String: Any]]) ?? [],
          "newSpaceLabel": (obj["newSpaceLabel"] as? String) ?? "",
          "summaryText": (viewObj["summaryText"] as? String) ?? "",
          "hasIframe": (viewObj["hasIframe"] as? Bool) ?? false,
        ], nil)

      case "relay.openSpace":
        guard let accId = params["accountId"] as? String,
              store.accounts.contains(where: { $0.id == accId }) else {
          return (false, nil, "账号不存在")
        }
        let href = (params["href"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (params["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let wantSnap = (params["wantSnapshot"] as? Bool) ?? false
        let entry = try await prepareAccountViewForRelay(accId)
        let hasTarget = (href?.isEmpty == false) || (label?.isEmpty == false)
        let startedAt = nowMs()
        if hasTarget {
          let targetKey = "\(href ?? "")|\(label ?? "")"
          if lastOpenedSpaceKey[accId] != targetKey {
            childSpaceFrames.removeValue(forKey: accId)
            lastOpenedSpaceKey[accId] = targetKey
            _ = try? await entry.webView.evaluateJavaScript("window.__museClearChildSpaces && window.__museClearChildSpaces();")
          }
          let clickJs = MuseScripts.buildRelayClickItemJs(href: href, label: label)
          var raw = (try? await entry.webView.evaluateJavaScript(clickJs)) as? String ?? "{}"
          var res = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
          if (res["ok"] as? Bool) != true {
            let openSpRaw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayOpenSpacesJs)) as? String ?? "{}"
            let openSpObj = (try? JSONSerialization.jsonObject(with: Data(openSpRaw.utf8)) as? [String: Any]) ?? [:]
            if (openSpObj["clicked"] as? Bool) != true {
              _ = try? await entry.webView.evaluateJavaScript(MuseScripts.relayOpenSideChatsJs)
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            raw = (try? await entry.webView.evaluateJavaScript(clickJs)) as? String ?? "{}"
            res = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
          }
          if (res["ok"] as? Bool) != true, let h = href, let u = URL(string: h),
             let host = u.host?.lowercased(), host == "muse.ai" || host.hasSuffix(".muse.ai") {
            entry.webView.load(URLRequest(url: u))
          }
          try? await Task.sleep(nanoseconds: 650_000_000)
        } else {
          try? await Task.sleep(nanoseconds: 200_000_000)
        }
        let payload = await collectSpaceDetailPayload(
          accId: accId,
          entry: entry,
          fallbackTitle: label,
          startedAtMs: startedAt,
          wantSnapshot: wantSnap,
          maxWaitAttempts: hasTarget ? 12 : 4
        )
        return (true, payload, nil)

      case "relay.interactSpace":
        guard let accId = params["accountId"] as? String,
              store.accounts.contains(where: { $0.id == accId }) else {
          return (false, nil, "账号不存在")
        }
        let action = ((params["action"] as? String) ?? "refresh").lowercased()
        let wantSnap = (params["wantSnapshot"] as? Bool) ?? (action == "tap" || action == "scroll" || action == "snapshot")
        let entry = try await prepareAccountViewForRelay(accId)
        let cropDict = params["cropRect"] as? [String: Any]
        let cx = (cropDict?["x"] as? NSNumber)?.doubleValue ?? 0
        let cy = (cropDict?["y"] as? NSNumber)?.doubleValue ?? 0
        let cw = (cropDict?["w"] as? NSNumber)?.doubleValue ?? Double(entry.webView.bounds.width)
        let ch = (cropDict?["h"] as? NSNumber)?.doubleValue ?? Double(entry.webView.bounds.height)
        let startedAt = nowMs()

        if action == "clickact" {
          let actId = (params["actId"] as? String) ?? ""
          let actLabel = (params["label"] as? String) ?? ""
          _ = try? await entry.webView.evaluateJavaScript(MuseScripts.buildRelayClickActJs(actId: actId, label: actLabel))
          try? await Task.sleep(nanoseconds: 600_000_000)
        } else if action == "tap" {
          let rx = max(0, min(1, (params["rx"] as? NSNumber)?.doubleValue ?? 0.5))
          let ry = max(0, min(1, (params["ry"] as? NSNumber)?.doubleValue ?? 0.5))
          let vx = cx + rx * cw
          let vy = cy + ry * ch
          let tapRaw = (try? await entry.webView.evaluateJavaScript(MuseScripts.buildRelayTapPointJs(x: vx, y: vy))) as? String ?? "{}"
          let tapObj = (try? JSONSerialization.jsonObject(with: Data(tapRaw.utf8)) as? [String: Any]) ?? [:]
          if (tapObj["hitCrossOriginIframe"] as? Bool) == true {
            dispatchNativeWebViewClick(entry.webView, vx: vx, vy: vy)
          }
          try? await Task.sleep(nanoseconds: 550_000_000)
        } else if action == "scroll" {
          let dy = (params["deltaY"] as? NSNumber)?.doubleValue ?? 420
          let vx = cx + cw * 0.5
          let vy = cy + ch * 0.5
          _ = try? await entry.webView.evaluateJavaScript(MuseScripts.buildRelayScrollSpaceJs(x: vx, y: vy, deltaY: dy))
          try? await Task.sleep(nanoseconds: 350_000_000)
        } else {
          try? await Task.sleep(nanoseconds: 250_000_000)
        }

        let prevTitle = (params["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = await collectSpaceDetailPayload(
          accId: accId,
          entry: entry,
          fallbackTitle: prevTitle,
          startedAtMs: startedAt,
          wantSnapshot: wantSnap,
          maxWaitAttempts: action == "clickact" ? 5 : 3
        )
        return (true, payload, nil)

      case "relay.selectThread":
        guard let accId = params["accountId"] as? String,
              store.accounts.contains(where: { $0.id == accId }) else {
          return (false, nil, "账号不存在")
        }
        let href = (params["href"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (params["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = try await prepareAccountViewForRelay(accId)
        let prevUrl = entry.webView.url?.absoluteString ?? ""
        let clickJs = MuseScripts.buildRelayClickItemJs(href: href, label: label)
        var raw = (try? await entry.webView.evaluateJavaScript(clickJs)) as? String ?? "{}"
        var res = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
        if (res["ok"] as? Bool) != true {
          let openRaw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayOpenSideChatsJs)) as? String ?? "{}"
          let openObj = (try? JSONSerialization.jsonObject(with: Data(openRaw.utf8)) as? [String: Any]) ?? [:]
          if (openObj["clicked"] as? Bool) == true {
            try? await Task.sleep(nanoseconds: 220_000_000)
            raw = (try? await entry.webView.evaluateJavaScript(clickJs)) as? String ?? "{}"
            res = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
          }
        }
        if (res["ok"] as? Bool) != true, let h = href, let u = URL(string: h),
           let host = u.host?.lowercased(), host == "muse.ai" || host.hasSuffix(".muse.ai") {
          entry.webView.load(URLRequest(url: u))
        }
        // Adaptive fast settle: return as soon as SPA route changes (~180-300ms instead of fixed 850ms)
        try? await Task.sleep(nanoseconds: 180_000_000)
        for _ in 0..<5 {
          let curUrl = entry.webView.url?.absoluteString ?? ""
          if !curUrl.isEmpty && curUrl != prevUrl { break }
          try? await Task.sleep(nanoseconds: 120_000_000)
        }
        let chatObj = await readChatWithHydrationRetry(entry)
        return (true, [
          "accountId": accId,
          "title": (chatObj["title"] as? String) ?? "Muse",
          "url": (chatObj["url"] as? String) ?? (entry.webView.url?.absoluteString ?? "https://muse.ai/"),
          "isGenerating": (chatObj["isGenerating"] as? Bool) ?? (accountBotStates[accId] == "working"),
          "hasPendingApproval": (chatObj["hasPendingApproval"] as? Bool) ?? (accountBotStates[accId] == "needs_auth"),
          "approvalDetail": (chatObj["approvalDetail"] as? String) ?? "",
          "messages": (chatObj["messages"] as? [[String: Any]]) ?? [],
        ], nil)

      case "relay.navigateSection":
        guard let accId = params["accountId"] as? String,
              store.accounts.contains(where: { $0.id == accId }) else {
          return (false, nil, "账号不存在")
        }
        let section = ((params["section"] as? String) ?? "spaces").lowercased()
        let customUrl = (params["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let clickLabel = (params["clickLabel"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        if section == "focusdesktop" {
          activeAccountId = accId
          activeSection = "accounts"
          _ = try await ensureAccountView(accId, foreground: true)
          layoutWebViews()
          emitSnapshot()
          return (true, ["ok": true, "section": section], nil)
        }

        let entry = try await prepareAccountViewForRelay(accId)
        switch section {
        case "reload":
          entry.webView.reload()
          try? await Task.sleep(nanoseconds: 900_000_000)
        case "chat":
          _ = try? await entry.webView.evaluateJavaScript(MuseScripts.relayCloseOverlayJs)
          let curUrl = entry.webView.url?.absoluteString ?? ""
          if curUrl.contains("/spaces") || curUrl.contains("/settings") {
            entry.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
            try? await Task.sleep(nanoseconds: 850_000_000)
          }
        case "spaces":
          _ = try? await entry.webView.evaluateJavaScript(MuseScripts.relayCloseOverlayJs)
          let curPath = entry.webView.url?.path ?? ""
          if !curPath.hasPrefix("/spaces") {
            let js = MuseScripts.buildRelayClickItemJs(href: "https://muse.ai/spaces", label: "Spaces")
            _ = try? await entry.webView.evaluateJavaScript(js)
            try? await Task.sleep(nanoseconds: 900_000_000)
          }
        case "settings":
          let openRaw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayOpenMuseSettingsJs)) as? String ?? "{}"
          let openObj = (try? JSONSerialization.jsonObject(with: Data(openRaw.utf8)) as? [String: Any]) ?? [:]
          if (openObj["needsSecondClick"] as? Bool) == true {
            try? await Task.sleep(nanoseconds: 420_000_000)
            let r1 = (try? await entry.webView.evaluateJavaScript(MuseScripts.buildRelayClickItemJs(href: nil, label: "设置"))) as? String ?? "{}"
            let o1 = (try? JSONSerialization.jsonObject(with: Data(r1.utf8)) as? [String: Any]) ?? [:]
            if (o1["ok"] as? Bool) != true {
              _ = try? await entry.webView.evaluateJavaScript(MuseScripts.buildRelayClickItemJs(href: nil, label: "Settings"))
            }
          }
          try? await Task.sleep(nanoseconds: 750_000_000)
        case "openitem":
          let js = MuseScripts.buildRelayClickItemJs(href: customUrl, label: clickLabel)
          _ = try? await entry.webView.evaluateJavaScript(js)
          try? await Task.sleep(nanoseconds: 700_000_000)
        default:
          if let uStr = customUrl, let u = URL(string: uStr),
             let host = u.host?.lowercased(), host == "muse.ai" || host.hasSuffix(".muse.ai") {
            entry.webView.load(URLRequest(url: u))
            try? await Task.sleep(nanoseconds: 850_000_000)
          }
        }
        let viewRaw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayReadSectionViewJs)) as? String ?? "{}"
        let viewObj = (try? JSONSerialization.jsonObject(with: Data(viewRaw.utf8)) as? [String: Any]) ?? [:]
        return (true, [
          "accountId": accId,
          "section": section,
          "isDialog": (viewObj["isDialog"] as? Bool) ?? false,
          "title": (viewObj["title"] as? String) ?? "Muse",
          "url": (viewObj["url"] as? String) ?? (entry.webView.url?.absoluteString ?? "https://muse.ai/"),
          "tabs": (viewObj["tabs"] as? [[String: Any]]) ?? [],
          "items": (viewObj["items"] as? [[String: Any]]) ?? [],
          "actions": (viewObj["actions"] as? [[String: Any]]) ?? [],
          "navTabs": (viewObj["navTabs"] as? [[String: Any]]) ?? [],
          "summaryText": (viewObj["summaryText"] as? String) ?? "",
        ], nil)

      case "relay.approvePending":
        guard let accId = params["accountId"] as? String,
              store.accounts.contains(where: { $0.id == accId }) else {
          return (false, nil, "账号不存在")
        }
        let decision = ((params["decision"] as? String) ?? "allow").lowercased() == "deny" ? "deny" : "allow"
        let entry = try await prepareAccountViewForRelay(accId)
        let js = MuseScripts.buildRelayApprovePendingJs(decision: decision)
        let raw = (try? await entry.webView.evaluateJavaScript(js)) as? String ?? "{}"
        let obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
        if (obj["approved"] as? Bool) == true {
          accountBotStates[accId] = "working"
          emitSnapshot()
        } else if (obj["denied"] as? Bool) == true {
          accountBotStates[accId] = "idle"
          emitSnapshot()
        }
        return (true, obj, nil)

      case "relay.stopGeneration":
        guard let accId = params["accountId"] as? String,
              store.accounts.contains(where: { $0.id == accId }) else {
          return (false, nil, "账号不存在")
        }
        if let entry = warmPool[accId] {
          let host = entry.webView.url?.host ?? "muse.ai"
          let adapter = resolveAdapterForHost(store.siteAdapterOverrides, host: host)
          let stopJs = MuseScripts.buildStopGroupWebViewJs(adapter: adapter)
          _ = try? await entry.webView.evaluateJavaScript(stopJs)
        }
        accountBotStates[accId] = "idle"
        emitSnapshot()
        return (true, ["stopped": true, "accountId": accId], nil)

      case "relay.switchBest":
        let currentId = params["currentAccountId"] as? String
        let handoff = (params["handoff"] as? Bool) ?? false
        let candidates = store.accounts.filter { $0.authState != "logged_out" && (!handoff || $0.id != currentId) }
        let ranked = candidates.sorted { (a: MuseAccountRecord, b: MuseAccountRecord) -> Bool in
          let qa = evaluateAccountQuota(a)
          let qb = evaluateAccountQuota(b)
          if qa.depleted != qb.depleted { return !qa.depleted && qb.depleted }
          if qa.tier != qb.tier { return qa.tier < qb.tier }
          return qa.effectiveUsedPercent < qb.effectiveUsedPercent
        }
        guard let best = ranked.first ?? store.accounts.first else {
          return (false, nil, "暂无可用账号")
        }
        if handoff, let srcId = currentId, let srcEntry = warmPool[srcId] {
          let raw = (try? await srcEntry.webView.evaluateJavaScript(MuseScripts.relayReadChatJs)) as? String ?? "{}"
          if let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
             let msgs = obj["messages"] as? [[String: Any]], !msgs.isEmpty {
            let tail = msgs.suffix(6).map { m -> String in
              let role = (m["role"] as? String) == "user" ? "用户" : "Muse"
              let txt = String(((m["content"] as? String) ?? "").prefix(600))
              return "[\(role)] \(txt)"
            }.joined(separator: "\n")
            let prompt = "以下是我在上一个账号刚聊到一半的对话背景，请直接衔接继续：\n\n\(tail)\n\n请先确认已理解上下文，准备继续下一步。"
            let destEntry = try await ensureAccountView(best.id, foreground: false)
            _ = try? await destEntry.webView.evaluateJavaScript(MuseScripts.buildInjectComposerJs(text: prompt, autoSubmit: false))
          }
        } else {
          _ = try? await ensureAccountView(best.id, foreground: false)
        }
        return (true, ["accountId": best.id, "alias": best.alias], nil)

      case "relay.getGroup":
        guard let gid = params["groupId"] as? String,
              let g = store.groupChats.first(where: { $0.id == gid }) else {
          return (false, nil, "群聊不存在")
        }
        let members: [[String: Any]] = g.members.map { ["kind": $0.kind, "id": $0.id, "name": resolveMemberDisplayName($0)] }
        let msgs: [[String: Any]] = g.messages.suffix(80).map { m in
          var item: [String: Any] = [
            "id": m.id,
            "role": m.role,
            "senderName": m.senderName,
            "content": m.content,
            "status": m.status,
            "createdAtMs": m.createdAtMs,
          ]
          if let err = m.error { item["error"] = err }
          return item
        }
        return (true, [
          "id": g.id,
          "name": g.name,
          "workflowMode": g.workflowMode,
          "members": members,
          "messageCount": g.messages.count,
          "lastPreview": "",
          "messages": msgs,
        ], nil)

      case "relay.sendGroup":
        guard let gid = params["groupId"] as? String else { return (false, nil, "缺少 groupId") }
        let text = ((params["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return (false, nil, "消息不能为空") }
        _ = try await sendGroupMessage(groupId: gid, content: text, targetMembers: nil, autoChannels: nil)
        return (true, ["ok": true], nil)

      case "relay.mobileMirror":
        guard let accId = params["accountId"] as? String,
              store.accounts.contains(where: { $0.id == accId }) else {
          return (false, nil, "账号不存在")
        }
        let action = ((params["action"] as? String) ?? "refresh").lowercased()
        let entry = try await ensureMobileMirrorView(accId)
        let mw = Double(entry.webView.bounds.width)
        let mh = Double(entry.webView.bounds.height)

        switch action {
        case "openspaces":
          if !entry.openedSpacesOnce {
            let clickRes = (try? await entry.webView.evaluateJavaScript(MuseScripts.mobileWebOpenSpacesTabJs)) as? String ?? "{}"
            let obj = (try? JSONSerialization.jsonObject(with: Data(clickRes.utf8)) as? [String: Any]) ?? [:]
            if (obj["ok"] as? Bool) == true {
              entry.openedSpacesOnce = true
              try? await Task.sleep(nanoseconds: 380_000_000)
            } else {
              try? await Task.sleep(nanoseconds: 450_000_000)
              let retryRes = (try? await entry.webView.evaluateJavaScript(MuseScripts.mobileWebOpenSpacesTabJs)) as? String ?? "{}"
              let retryObj = (try? JSONSerialization.jsonObject(with: Data(retryRes.utf8)) as? [String: Any]) ?? [:]
              if (retryObj["ok"] as? Bool) == true {
                entry.openedSpacesOnce = true
                try? await Task.sleep(nanoseconds: 380_000_000)
              }
            }
          }
        case "tap":
          let rx = max(0, min(1, (params["rx"] as? NSNumber)?.doubleValue ?? 0.5))
          let ry = max(0, min(1, (params["ry"] as? NSNumber)?.doubleValue ?? 0.5))
          let vx = rx * mw
          let vy = ry * mh
          let tapRaw = (try? await entry.webView.evaluateJavaScript(MuseScripts.buildRelayTapPointJs(x: vx, y: vy))) as? String ?? "{}"
          let tapObj = (try? JSONSerialization.jsonObject(with: Data(tapRaw.utf8)) as? [String: Any]) ?? [:]
          if (tapObj["ok"] as? Bool) != true {
            dispatchNativeWebViewClick(entry.webView, vx: vx, vy: vy)
          }
          try? await Task.sleep(nanoseconds: 260_000_000)
        case "scroll":
          let rx = max(0, min(1, (params["rx"] as? NSNumber)?.doubleValue ?? 0.5))
          let ry = max(0, min(1, (params["ry"] as? NSNumber)?.doubleValue ?? 0.5))
          let dy = (params["deltaY"] as? NSNumber)?.doubleValue ?? 360
          let vx = rx * mw
          let vy = ry * mh
          let scrRaw = (try? await entry.webView.evaluateJavaScript(MuseScripts.buildRelayScrollSpaceJs(x: vx, y: vy, deltaY: dy))) as? String ?? "{}"
          let scrObj = (try? JSONSerialization.jsonObject(with: Data(scrRaw.utf8)) as? [String: Any]) ?? [:]
          if (scrObj["ok"] as? Bool) != true {
            dispatchNativeWebViewScroll(entry.webView, vx: vx, vy: vy, deltaY: dy)
          }
          try? await Task.sleep(nanoseconds: 220_000_000)
        case "back":
          if entry.webView.canGoBack {
            entry.webView.goBack()
            try? await Task.sleep(nanoseconds: 320_000_000)
          } else {
            _ = try? await entry.webView.evaluateJavaScript(MuseScripts.mobileWebOpenSpacesTabJs)
            try? await Task.sleep(nanoseconds: 320_000_000)
          }
        case "reload":
          entry.openedSpacesOnce = false
          entry.webView.reload()
          try? await Task.sleep(nanoseconds: 900_000_000)
          _ = try? await entry.webView.evaluateJavaScript(MuseScripts.mobileWebOpenSpacesTabJs)
          entry.openedSpacesOnce = true
          try? await Task.sleep(nanoseconds: 400_000_000)
        default:
          break
        }

        let lastHash = (params["lastHash"] as? String) ?? ""
        let snap = await captureMobileMirrorFrame(entry.webView)
        let title = (entry.webView.title ?? "Muse 空间").replacingOccurrences(of: " - Muse", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        var data: [String: Any] = [
          "accountId": accId,
          "title": title.isEmpty ? "Muse 空间" : title,
          "url": entry.webView.url?.absoluteString ?? "https://muse.ai/",
          "width": Int(mw),
          "height": Int(mh),
        ]
        if let snap {
          data["frameHash"] = snap.hash
          if action == "refresh" && !lastHash.isEmpty && lastHash == snap.hash {
            data["unchanged"] = true
          } else {
            data["snapshotDataUrl"] = snap.dataUrl
          }
        }
        return (true, data, nil)

      case "relay.refreshQuota":
        for acc in store.accounts where warmPool[acc.id] != nil {
          await probeAccountView(acc.id, forceQuota: true)
        }
        return (true, ["ok": true], nil)

      default:
        return (false, nil, "未知 Relay 指令：\(method)")
      }
    } catch {
      return (false, nil, error.localizedDescription)
    }
  }

  // MARK: - Multi-Account Shared Relay Vault & Auto-Handoff

  private func relayVaultStorageKey(_ cfg: RelayVaultConfig) -> String {
    switch cfg.storageMode {
    case "webdav": return "webdav:\(store.settings.webdav.url):\(cfg.webdavSubdir)"
    case "google_drive": return "gdrive:\(cfg.googleDriveFolderId):\(cfg.googleDriveFolderName)"
    default: return "local:\(cfg.localFolderPath)"
    }
  }

  private func markEmergencyDispatched(_ fileName: String) {
    if !dispatchedEmergencyFiles.contains(fileName) {
      dispatchedEmergencyFiles.append(fileName)
      if dispatchedEmergencyFiles.count > 200 {
        dispatchedEmergencyFiles.removeFirst(dispatchedEmergencyFiles.count - 200)
      }
    }
  }

  private func injectTextWithWait(
    accountId: String,
    foreground: Bool,
    text: String,
    autoSubmit: Bool,
    maxWaitMs: Int64 = 12_000
  ) async -> Bool {
    guard let entry = try? await ensureAccountView(accountId, foreground: foreground) else {
      return false
    }
    let deadline = nowMs() + maxWaitMs
    let injectJs = MuseScripts.buildInjectComposerJs(text: text, autoSubmit: autoSubmit)
    while nowMs() <= deadline {
      if store.accounts.first(where: { $0.id == accountId })?.authState == "logged_out" {
        return false
      }
      if entry.ready {
        let raw = (try? await entry.webView.evaluateJavaScript(injectJs)) as? String ?? "{}"
        let ok = ((try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])?["ok"] as? Bool) ?? false
        if ok { return true }
      }
      try? await Task.sleep(nanoseconds: 400_000_000)
    }
    return false
  }

  private func extractConversationSummaryForAccount(_ accountId: String) async -> String {
    guard let entry = warmPool[accountId] else { return "" }
    var raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayReadChatJs)) as? String ?? "{}"
    var obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
    var msgs = (obj["messages"] as? [[String: Any]]) ?? []
    if msgs.isEmpty {
      raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.exportConversationJs)) as? String ?? "{}"
      obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
      msgs = (obj["messages"] as? [[String: Any]]) ?? []
    }
    guard !msgs.isEmpty else { return "" }
    let recent = msgs.suffix(12)
    var lines: [String] = []
    if let title = obj["title"] as? String, !title.isEmpty {
      lines.append("## \(title)")
    }
    if let url = obj["url"] as? String, !url.isEmpty {
      lines.append("> URL: \(url)")
    }
    lines.append("")
    for m in recent {
      let role = ((m["role"] as? String) ?? "msg").uppercased()
      let content = ((m["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if content.isEmpty { continue }
      lines.append("**\(role)**: \(String(content.prefix(1200)))")
      lines.append("")
    }
    return lines.joined(separator: "\n")
  }

  private func soulMdForAccount(_ accountId: String) -> String {
    store.settings.relayVault.accountProfiles.first(where: { $0.accountId == accountId })?.soulMd ?? ""
  }

  private func upsertProfileBackupTimestamp(_ accountId: String, ts: Int64) {
    if let idx = store.settings.relayVault.accountProfiles.firstIndex(where: { $0.accountId == accountId }) {
      store.settings.relayVault.accountProfiles[idx].lastBackupAtMs = ts
    } else {
      store.settings.relayVault.accountProfiles.append(
        RelayVaultAccountProfile(accountId: accountId, soulMd: "", lastBackupAtMs: ts)
      )
    }
  }

  private func runRelayVaultBackup(onlyAccountId: String?) async throws -> (count: Int, targetLabel: String, message: String) {
    let cfg = store.settings.relayVault
    let targets: [MuseAccountRecord]
    if let oid = onlyAccountId {
      guard let found = store.accounts.first(where: { $0.id == oid }) else {
        throw AppError("未找到指定账号")
      }
      targets = [found]
    } else {
      targets = store.accounts
    }
    guard !targets.isEmpty else {
      throw AppError("当前还没有可备份的 Muse 账号")
    }
    var lastTarget = ""
    let ts = nowMs()
    for acc in targets {
      let conv = await extractConversationSummaryForAccount(acc.id)
      let docs = RelayVaultService.buildAccountVaultDocuments(
        account: acc,
        soulMd: soulMdForAccount(acc.id),
        skills: store.skills,
        agents: store.externalAgents,
        quickPrompts: store.quickPrompts,
        recentConversationMd: conv
      )
      lastTarget = try await RelayVaultService.writeAccountDocuments(docs, cfg: cfg, webdav: store.settings.webdav)
    }
    for acc in targets {
      upsertProfileBackupTimestamp(acc.id, ts: ts)
    }
    relayVaultStatus.lastBackupAtMs = ts
    let msg = "已将 \(targets.count) 个账号的记忆与任务档案备份至共享库（\(lastTarget)）"
    relayVaultStatus.lastMessage = msg
    notice = msg
    return (targets.count, lastTarget, msg)
  }

  private func runEmergencyHandoff(
    sourceAccountId: String,
    explicitTargetId: String?,
    reason: String
  ) async throws -> (dispatched: Bool, targetAlias: String?, fileName: String?, message: String) {
    guard let source = store.accounts.first(where: { $0.id == sourceAccountId }) else {
      throw AppError("未找到源账号")
    }
    let cfg = store.settings.relayVault
    let validChain = cfg.relayChainAccountIds.filter { cid in store.accounts.contains(where: { $0.id == cid }) }
    let chain = validChain.isEmpty ? store.accounts.map(\.id) : validChain
    let nextAcc: MuseAccountRecord? = {
      if let tid = explicitTargetId,
         let found = store.accounts.first(where: { $0.id == tid && $0.id != source.id && $0.authState != "logged_out" }) {
        return found
      }
      return RelayVaultService.pickNextRelayAccount(
        chainIds: chain,
        sourceAccountId: source.id,
        accounts: store.accounts,
        thresholdRemainingPct: cfg.relayThresholdRemainingPct
      )
    }()

    let conv = await extractConversationSummaryForAccount(source.id)
    let skillsSummary = store.skills.filter { $0.enabled }.prefix(12).map { "- \($0.name): \($0.description)" }.joined(separator: "\n")
    let ts = nowMs()
    let shortId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    let slug = RelayVaultService.sanitizeVaultSlug(alias: source.alias, accountId: source.id)
    let fileName = "handoff-\(ts)-\(slug)-\(shortId).md"
    let md = RelayVaultService.buildEmergencyHandoffMarkdown(
      taskId: shortId,
      sourceAccountId: source.id,
      sourceAccountAlias: source.alias,
      targetAccountId: nextAcc?.id,
      reason: reason,
      soulMd: soulMdForAccount(source.id),
      skillsSummary: skillsSummary,
      conversationContext: conv,
      createdAtMs: ts
    )
    try await RelayVaultService.writeEmergencyTask(fileName: fileName, markdown: md, cfg: cfg, webdav: store.settings.webdav)

    guard let target = nextAcc else {
      let msg = "已将「\(source.alias)」的任务接力包写入 emergency-handoff/pending/\(fileName)，暂未找到可用健康接棒账号，待后续扫描自动认领"
      relayVaultStatus.lastMessage = msg
      notice = msg
      return (false, nil, fileName, msg)
    }

    activeAccountId = target.id
    store.lastActiveAccountId = target.id
    activeSection = "accounts"
    _ = try? await ensureAccountView(target.id, foreground: true)
    layoutWebViews()
    let ok = await injectTextWithWait(accountId: target.id, foreground: true, text: md, autoSubmit: true, maxWaitMs: 12_000)
    if ok {
      markEmergencyDispatched(fileName)
      var archiveWarning = ""
      do {
        try await RelayVaultService.archiveEmergencyTask(fileName: fileName, markdown: md, cfg: cfg, webdav: store.settings.webdav)
      } catch {
        archiveWarning = "（归档至 done/ 稍后重试：\(error.localizedDescription)）"
      }
      relayVaultStatus.lastRelayAtMs = ts
      let msg = "已将「\(source.alias)」任务自动接力给「\(target.alias)」\(archiveWarning.isEmpty ? "并归档至 done/" : archiveWarning)"
      relayVaultStatus.lastMessage = msg
      notice = msg
      return (true, target.alias, fileName, msg)
    } else {
      let msg = "已写入紧急接力包 \(fileName) 并切到「\(target.alias)」，页面尚未就绪，下次扫描将继续认领"
      relayVaultStatus.lastMessage = msg
      notice = msg
      return (false, target.alias, fileName, msg)
    }
  }

  private func runEmergencyScan(autoDispatch: Bool) async throws -> (pendingCount: Int, dispatchedCount: Int, message: String) {
    let cfg = store.settings.relayVault
    let ts = nowMs()
    relayVaultLastScanMs = ts
    let tasks = try await RelayVaultService.listPendingEmergencyTasks(cfg: cfg, webdav: store.settings.webdav)
    relayVaultStatus.lastScanAtMs = ts

    var remaining: [RelayVaultEmergencyTask] = []
    var dispatchedCount = 0
    let validChain = cfg.relayChainAccountIds.filter { cid in store.accounts.contains(where: { $0.id == cid }) }
    let chain = validChain.isEmpty ? store.accounts.map(\.id) : validChain

    for item in tasks {
      if dispatchedEmergencyFiles.contains(item.meta.fileName) {
        if (try? await RelayVaultService.archiveEmergencyTask(fileName: item.meta.fileName, markdown: item.rawMarkdown, cfg: cfg, webdav: store.settings.webdav)) == nil {
          remaining.append(item.meta)
        }
        continue
      }
      guard autoDispatch else {
        remaining.append(item.meta)
        continue
      }
      let excludeSet: Set<String> = item.meta.sourceAccountId.isEmpty ? [] : [item.meta.sourceAccountId]
      let target: MuseAccountRecord? = {
        if let tid = item.meta.targetAccountId,
           let explicit = store.accounts.first(where: { $0.id == tid && $0.authState != "logged_out" }) {
          if let rem = RelayVaultService.remainingQuotaPercent(explicit), rem <= cfg.relayThresholdRemainingPct {
            return RelayVaultService.pickNextRelayAccount(
              chainIds: chain,
              sourceAccountId: explicit.id,
              excludingIds: excludeSet,
              accounts: store.accounts,
              thresholdRemainingPct: cfg.relayThresholdRemainingPct
            )
          }
          return explicit
        }
        return RelayVaultService.pickNextRelayAccount(
          chainIds: chain,
          sourceAccountId: item.meta.sourceAccountId.isEmpty ? nil : item.meta.sourceAccountId,
          excludingIds: excludeSet,
          accounts: store.accounts,
          thresholdRemainingPct: cfg.relayThresholdRemainingPct
        )
      }()
      guard let dest = target else {
        remaining.append(item.meta)
        continue
      }
      let isFg = dest.id == activeAccountId
      let ok = await injectTextWithWait(accountId: dest.id, foreground: isFg, text: item.rawMarkdown, autoSubmit: true, maxWaitMs: 12_000)
      if ok {
        markEmergencyDispatched(item.meta.fileName)
        do {
          try await RelayVaultService.archiveEmergencyTask(fileName: item.meta.fileName, markdown: item.rawMarkdown, cfg: cfg, webdav: store.settings.webdav)
        } catch {
          remaining.append(item.meta)
        }
        dispatchedCount += 1
        relayVaultStatus.lastRelayAtMs = nowMs()
      } else {
        remaining.append(item.meta)
      }
    }

    relayVaultStatus.pendingTasks = remaining
    relayVaultStatus.pendingEmergencyCount = remaining.count
    let msg: String
    if dispatchedCount > 0 {
      msg = "扫描紧急文件夹完成：已自动认领并接力 \(dispatchedCount) 个任务，剩余 \(remaining.count) 个待处理"
    } else if remaining.isEmpty {
      msg = "扫描紧急文件夹完成：当前无待接力任务"
    } else {
      msg = "发现 \(remaining.count) 个待接力任务"
    }
    relayVaultStatus.lastMessage = msg
    notice = msg
    return (remaining.count, dispatchedCount, msg)
  }

  private func maybeAutoRelayForAccount(_ acc: MuseAccountRecord) async {
    let cfg = store.settings.relayVault
    if let rem = RelayVaultService.remainingQuotaPercent(acc), rem > cfg.relayThresholdRemainingPct + 5 {
      relayVaultLatchedAccounts.remove(acc.id)
    }
    guard cfg.enabled, cfg.autoRelayEnabled, !relayVaultInFlight else { return }
    guard !relayVaultLatchedAccounts.contains(acc.id) else { return }
    let now = nowMs()
    guard RelayVaultService.shouldTriggerAutoRelay(
      account: acc,
      chainIds: cfg.relayChainAccountIds,
      thresholdRemainingPct: cfg.relayThresholdRemainingPct,
      lastTriggeredAtMs: relayVaultCooldowns[acc.id],
      now: now
    ) else { return }
    relayVaultCooldowns[acc.id] = now
    relayVaultLatchedAccounts.insert(acc.id)
    relayVaultInFlight = true
    defer { relayVaultInFlight = false }
    let rem = RelayVaultService.remainingQuotaPercent(acc) ?? 0
    do {
      _ = try await runEmergencyHandoff(
        sourceAccountId: acc.id,
        explicitTargetId: nil,
        reason: "自动限额监测：剩余额度 \(rem)% ≤ 阈值 \(cfg.relayThresholdRemainingPct)%"
      )
    } catch {
      relayVaultLatchedAccounts.remove(acc.id)
    }
    _ = persistAndEmit()
  }

  private func tickRelayVaultAutomation() async {
    let cfg = store.settings.relayVault
    guard cfg.enabled, !relayVaultInFlight else { return }
    relayVaultInFlight = true
    defer { relayVaultInFlight = false }

    // 1. Daily scheduled backup
    if cfg.dailyBackupEnabled {
      let today = RelayVaultService.localDateString()
      let hour = Calendar.current.component(.hour, from: Date())
      let beforeKey = relayVaultStorageKey(cfg)
      if cfg.lastDailyBackupDate != today && hour >= cfg.dailyBackupHour {
        if (try? await runRelayVaultBackup(onlyAccountId: nil)) != nil {
          if relayVaultStorageKey(store.settings.relayVault) == beforeKey {
            store.settings.relayVault.lastDailyBackupDate = today
          }
          _ = persistAndEmit()
        }
      }
    }

    // 2. Periodic emergency-handoff/pending/ scan
    let intervalMs = Int64(max(5, cfg.emergencyScanIntervalMins)) * 60 * 1000
    let now = nowMs()
    if cfg.autoRelayEnabled && (now - relayVaultLastScanMs >= intervalMs) {
      relayVaultLastScanMs = now
      _ = try? await runEmergencyScan(autoDispatch: true)
      _ = persistAndEmit()
    }
  }

  private func handleMcpGatewayToolCall(name: String, arguments: [String: Any]) async -> [String: Any] {
    switch name {
    case "muse_list_accounts":
      let list: [[String: Any]] = store.accounts.map { acc in
        let remPct: Any = acc.quotaPercent.map { max(0, min(100, 100 - $0)) } ?? NSNull()
        return [
          "id": acc.id,
          "alias": acc.alias,
          "authState": acc.authState,
          "remainingPercent": remPct,
          "botState": accountBotStates[acc.id] ?? "idle",
          "isActive": acc.id == activeAccountId
        ]
      }
      return ["ok": true, "accounts": list]

    case "muse_send_prompt":
      let prompt = ((arguments["prompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !prompt.isEmpty else { return ["ok": false, "error": "prompt is required"] }
      let autoSubmit = (arguments["autoSubmit"] as? Bool) ?? true
      let requestedId = ((arguments["accountId"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let targetAcc: MuseAccountRecord?
      if !requestedId.isEmpty {
        targetAcc = store.accounts.first(where: { $0.id == requestedId })
      } else {
        targetAcc = store.accounts
          .filter { $0.authState != "logged_out" }
          .max { a, b in
            let ra = a.quotaPercent.map { 100 - $0 } ?? 50
            let rb = b.quotaPercent.map { 100 - $0 } ?? 50
            return ra < rb
          }
      }
      guard let acc = targetAcc else { return ["ok": false, "error": "No eligible Muse account found"] }
      let isFg = acc.id == activeAccountId || acc.id == splitSecondaryAccountId
      guard let entry = try? await ensureAccountView(acc.id, foreground: isFg) else {
        return ["ok": false, "error": "Failed to initialize account container"]
      }
      setBackgroundSuspended(entry, false)
      let raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.buildInjectComposerJs(text: prompt, autoSubmit: autoSubmit))) as? String ?? "{\"ok\":false,\"error\":\"注入失败\"}"
      var obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? ["ok": false]
      if (obj["ok"] as? Bool) == true && autoSubmit {
        usageTracker.recordMuseTurn(accountId: acc.id, alias: acc.alias, inputText: prompt, outputText: "")
      }
      obj["accountId"] = acc.id
      obj["accountAlias"] = acc.alias
      return obj

    case "muse_read_latest_output":
      let requestedId = ((arguments["accountId"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let targetId = requestedId.isEmpty ? (activeAccountId ?? "") : requestedId
      guard !targetId.isEmpty, let entry = warmPool[targetId] else {
        return ["ok": false, "error": "Account container is not warm"]
      }
      let raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayReadChatJs)) as? String ?? "{}"
      let obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
      let msgs = (obj["messages"] as? [[String: Any]]) ?? []
      let startIdx = msgs.lastIndex(where: { ($0["role"] as? String) == "user" }).map { $0 + 1 }
        ?? msgs.lastIndex(where: { ($0["role"] as? String) == "assistant" })
        ?? 0
      var textParts: [String] = []
      var images: [String] = []
      var videos: [[String: Any]] = []
      if startIdx < msgs.count {
        for msg in msgs[startIdx...] {
          if let c = msg["content"] as? String {
            let t = c.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { textParts.append(t) }
          }
          if let imgs = msg["images"] as? [String] {
            for img in imgs where !img.isEmpty && !images.contains(img) && images.count < 4 {
              images.append(img)
            }
          }
          if let vids = msg["videos"] as? [[String: Any]] {
            for v in vids where videos.count < 2 { videos.append(v) }
          }
        }
      }
      return [
        "ok": true,
        "accountId": targetId,
        "botState": accountBotStates[targetId] ?? "idle",
        "text": textParts.joined(separator: "\n"),
        "images": images,
        "videos": videos
      ]

    case "muse_switch_account":
      let targetId = ((arguments["accountId"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !targetId.isEmpty, store.accounts.contains(where: { $0.id == targetId }) else {
        return ["ok": false, "error": "Account not found"]
      }
      _ = try? await selectAccount(targetId)
      return ["ok": true, "activeAccountId": targetId]

    case "muse_upload_file":
      let rawPath = ((arguments["filePath"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !rawPath.isEmpty else { return ["ok": false, "error": "filePath is required"] }
      let prompt = ((arguments["prompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let autoSubmit = (arguments["autoSubmit"] as? Bool) ?? !prompt.isEmpty
      let requestedId = ((arguments["accountId"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

      guard store.settings.localBridge.enabled else {
        return ["ok": false, "error": "请先在「Muse Code → 外部连接与自动化」中开启「本机电脑桥接」并配置白名单目录"]
      }
      let allowedDirs = store.settings.localBridge.allowedDirs
      guard !allowedDirs.isEmpty else {
        return ["ok": false, "error": "请先在「本机电脑桥接」中添加至少一个允许访问的白名单目录，以保护本机文件安全"]
      }
      let resolvedUrl: URL
      switch LocalBridgeService.resolveWhitelistedUrl(rawPath: rawPath, allowedDirs: allowedDirs, allowNonExistentLeaf: false) {
      case .failure(let err):
        return ["ok": false, "error": err.message]
      case .success(let u):
        resolvedUrl = u
      }
      let maxUploadBytes = 20 * 1024 * 1024
      let readResult: Result<(String, Int), LocalBridgeService.BridgeError> = await Task.detached(priority: .userInitiated) {
        let vals = try? resolvedUrl.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard vals?.isRegularFile == true else {
          return .failure(LocalBridgeService.BridgeError(message: "目标路径不是普通文件"))
        }
        let sz = vals?.fileSize ?? -1
        guard sz > 0 else {
          return .failure(LocalBridgeService.BridgeError(message: "目标文件为空或无法读取大小"))
        }
        guard sz <= maxUploadBytes else {
          return .failure(LocalBridgeService.BridgeError(message: "文件体积超过 20 MB 上限"))
        }
        do {
          let fh = try FileHandle(forReadingFrom: resolvedUrl)
          defer { try? fh.close() }
          guard let data = try fh.read(upToCount: maxUploadBytes + 1), !data.isEmpty else {
            return .failure(LocalBridgeService.BridgeError(message: "无法读取目标文件或文件为空"))
          }
          if data.count > maxUploadBytes {
            return .failure(LocalBridgeService.BridgeError(message: "文件体积超过 20 MB 上限"))
          }
          return .success((data.base64EncodedString(), data.count))
        } catch {
          return .failure(LocalBridgeService.BridgeError(message: "读取文件失败：\(error.localizedDescription)"))
        }
      }.value
      let base64Data: String
      switch readResult {
      case .failure(let err):
        return ["ok": false, "error": err.message]
      case .success(let pair):
        base64Data = pair.0
      }

      let targetAcc: MuseAccountRecord?
      if !requestedId.isEmpty {
        targetAcc = store.accounts.first(where: { $0.id == requestedId })
      } else if let active = activeAccountId, let a = store.accounts.first(where: { $0.id == active && $0.authState != "logged_out" }) {
        targetAcc = a
      } else {
        targetAcc = store.accounts
          .filter { $0.authState != "logged_out" }
          .max { a, b in (a.quotaPercent.map { 100 - $0 } ?? 50) < (b.quotaPercent.map { 100 - $0 } ?? 50) }
      }
      guard let acc = targetAcc else { return ["ok": false, "error": "No eligible Muse account found"] }
      let isFg = acc.id == activeAccountId || acc.id == splitSecondaryAccountId
      guard let entry = try? await ensureAccountView(acc.id, foreground: isFg) else {
        return ["ok": false, "error": "Failed to initialize account container"]
      }
      setBackgroundSuspended(entry, false)
      // Wait up to 6s if container was cold-started
      if !entry.ready {
        for _ in 0..<15 {
          if isQuitting || entry.ready { break }
          try? await Task.sleep(nanoseconds: 400_000_000)
        }
      }
      let fileName = resolvedUrl.lastPathComponent
      let mime = guessMimeType(for: resolvedUrl.pathExtension)
      let js = MuseScripts.buildUploadLocalFileJs(
        fileName: fileName,
        mimeType: mime,
        base64Data: base64Data,
        prompt: prompt,
        autoSubmit: autoSubmit
      )
      let raw = (try? await entry.webView.evaluateJavaScript(js)) as? String ?? "{\"ok\":false,\"error\":\"上传注入失败\"}"
      var obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? ["ok": false]
      obj["accountId"] = acc.id
      obj["accountAlias"] = acc.alias
      return obj

    case "muse_download_media":
      let requestedId = ((arguments["accountId"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let targetId = requestedId.isEmpty ? (activeAccountId ?? "") : requestedId
      let triggerDownload = (arguments["triggerDownload"] as? Bool) ?? true
      let preferOriginal = (arguments["preferOriginal"] as? Bool) ?? true
      let waitSeconds = max(1, min(30, (arguments["waitSeconds"] as? Int) ?? (arguments["waitSeconds"] as? NSNumber)?.intValue ?? 12))
      let maxItems = max(1, min(8, (arguments["maxItems"] as? Int) ?? (arguments["maxItems"] as? NSNumber)?.intValue ?? 4))
      guard !targetId.isEmpty, let entry = warmPool[targetId] else {
        return ["ok": false, "error": "Account container is not warm"]
      }
      let beforeDownloadIds = Set(downloadItems.map { $0.id })
      let startedAtMs = nowMs()
      let raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.relayReadChatJs)) as? String ?? "{}"
      let obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
      let msgs = (obj["messages"] as? [[String: Any]]) ?? []
      let startIdx = msgs.lastIndex(where: { ($0["role"] as? String) == "user" }).map { $0 + 1 }
        ?? msgs.lastIndex(where: { ($0["role"] as? String) == "assistant" })
        ?? 0
      var images: [String] = []
      var videos: [[String: Any]] = []
      var candidateUrls: [String] = []
      if startIdx < msgs.count {
        for msg in msgs[startIdx...] {
          if let imgs = msg["images"] as? [String] {
            for img in imgs where !img.isEmpty && !images.contains(img) && images.count < maxItems {
              if Self.isSafeMediaDownloadUrl(img) {
                images.append(img)
                if !candidateUrls.contains(img) { candidateUrls.append(img) }
              }
            }
          }
          if let vids = msg["videos"] as? [[String: Any]] {
            for v in vids where videos.count < maxItems {
              if let u = (v["url"] as? String) ?? (v["src"] as? String), !u.isEmpty, Self.isSafeMediaDownloadUrl(u) {
                videos.append(v)
                if !candidateUrls.contains(u) { candidateUrls.append(u) }
              }
            }
          }
        }
      }
      var nativeTriggeredCount = 0
      var nativeActions: [[String: Any]] = []
      var detectedCardCount = 0
      if triggerDownload && preferOriginal {
        for cardIdx in 0..<maxItems {
          let openRaw = (try? await entry.webView.evaluateJavaScript(
            MuseScripts.buildMcpMediaCardActionJs(cardIndex: cardIdx, phase: "open_or_direct")
          )) as? String ?? "{}"
          let openObj = (try? JSONSerialization.jsonObject(with: Data(openRaw.utf8)) as? [String: Any]) ?? [:]
          if let tc = openObj["totalCards"] as? Int { detectedCardCount = tc }
          guard (openObj["hasCard"] as? Bool) == true else { break }
          let kind = (openObj["kind"] as? String) ?? "image"
          if let vSrc = openObj["videoSrc"] as? String, !vSrc.isEmpty, Self.isSafeMediaDownloadUrl(vSrc) {
            if !videos.contains(where: { (($0["url"] as? String) ?? ($0["src"] as? String)) == vSrc }) && videos.count < maxItems {
              videos.append(["url": vSrc, "kind": "video"])
            }
            if !candidateUrls.contains(vSrc) { candidateUrls.append(vSrc) }
          }
          if let iSrc = openObj["imageSrc"] as? String, !iSrc.isEmpty, Self.isSafeMediaDownloadUrl(iSrc) {
            if !images.contains(iSrc) && images.count < maxItems { images.append(iSrc) }
            if !candidateUrls.contains(iSrc) { candidateUrls.append(iSrc) }
          }
          if (openObj["directClicked"] as? Bool) == true {
            nativeTriggeredCount += 1
            nativeActions.append(["cardIndex": cardIdx, "kind": kind, "method": "direct_save_button"])
            try? await Task.sleep(nanoseconds: 250_000_000)
          } else if (openObj["menuOpened"] as? Bool) == true {
            try? await Task.sleep(nanoseconds: 320_000_000)
            let saveRaw = (try? await entry.webView.evaluateJavaScript(
              MuseScripts.buildMcpMediaCardActionJs(cardIndex: cardIdx, phase: "click_menu_save")
            )) as? String ?? "{}"
            let saveObj = (try? JSONSerialization.jsonObject(with: Data(saveRaw.utf8)) as? [String: Any]) ?? [:]
            if (saveObj["clicked"] as? Bool) == true {
              nativeTriggeredCount += 1
              nativeActions.append([
                "cardIndex": cardIdx,
                "kind": kind,
                "method": "more_options_save",
                "label": (saveObj["label"] as? String) ?? ""
              ])
              try? await Task.sleep(nanoseconds: 250_000_000)
            }
          }
        }
      }
      var triggeredUrls: [String] = []
      if triggerDownload && nativeTriggeredCount == 0 {
        for (idx, mediaUrl) in candidateUrls.prefix(maxItems).enumerated() {
          let ext = Self.inferMediaExtension(mediaUrl)
          let urlJson = String(data: (try? JSONSerialization.data(withJSONObject: [mediaUrl])) ?? Data("[\"\"]".utf8), encoding: .utf8) ?? "[\"\"]"
          let nameJson = String(data: (try? JSONSerialization.data(withJSONObject: ["muse-output-\(idx + 1).\(ext)"])) ?? Data("[\"muse-output.bin\"]".utf8), encoding: .utf8) ?? "[\"muse-output.bin\"]"
          let dlJs = """
          (() => {
            try {
              const url = (\(urlJson))[0];
              const name = (\(nameJson))[0];
              if (!url) return JSON.stringify({ ok: false });
              const a = document.createElement('a');
              a.href = url;
              a.download = name;
              a.target = '_blank';
              a.rel = 'noopener noreferrer';
              a.style.display = 'none';
              document.body.appendChild(a);
              a.click();
              setTimeout(() => a.remove(), 1200);
              return JSON.stringify({ ok: true });
            } catch (_) { return JSON.stringify({ ok: false }); }
          })();
          """
          let dlRaw = (try? await entry.webView.evaluateJavaScript(dlJs)) as? String ?? ""
          if dlRaw.contains("\"ok\":true") {
            triggeredUrls.append(mediaUrl)
          }
        }
      }
      let expectedDownloads = nativeTriggeredCount + triggeredUrls.count
      var savedFiles: [[String: Any]] = []
      if triggerDownload && expectedDownloads > 0 {
        let deadlineMs = nowMs() + Int64(waitSeconds * 1000)
        let noStartCutoffMs = nowMs() + 3500
        var lastCount = 0
        var lastArrivalMs = nowMs()
        while nowMs() < deadlineMs {
          try? await Task.sleep(nanoseconds: 350_000_000)
          let fresh = downloadItems.filter { !beforeDownloadIds.contains($0.id) }
          if fresh.count > lastCount {
            lastCount = fresh.count
            lastArrivalMs = nowMs()
          }
          let anyDownloading = fresh.contains(where: { $0.status == "downloading" })
          if fresh.count >= expectedDownloads && !anyDownloading {
            try? await Task.sleep(nanoseconds: 250_000_000)
            break
          }
          if !fresh.isEmpty && !anyDownloading && (nowMs() - lastArrivalMs) >= 2200 {
            break
          }
          if fresh.isEmpty && nowMs() >= noStartCutoffMs {
            break
          }
        }
        _ = startedAtMs
        let finalFresh = downloadItems.filter { !beforeDownloadIds.contains($0.id) }
        savedFiles = finalFresh.map { item in
          [
            "id": item.id,
            "fileName": item.filename,
            "savedPath": item.path,
            "receivedBytes": item.receivedBytes,
            "totalBytes": item.totalBytes,
            "status": item.status
          ]
        }
      }
      let mode = !triggerDownload
        ? "inspect_only"
        : (nativeTriggeredCount > 0 ? "native_save_menu" : "direct_url_fallback")
      return [
        "ok": true,
        "accountId": targetId,
        "mode": mode,
        "detectedCardCount": detectedCardCount,
        "nativeTriggeredCount": nativeTriggeredCount,
        "nativeActions": nativeActions,
        "savedFiles": savedFiles,
        "images": images,
        "videos": videos,
        "triggeredCount": nativeTriggeredCount + triggeredUrls.count,
        "downloadedUrls": triggeredUrls
      ]

    case "muse_warmup_account":
      let requestedId = ((arguments["accountId"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let warmAll = (arguments["all"] as? Bool) ?? requestedId.isEmpty
      let ids: [String]? = (!requestedId.isEmpty && !warmAll) ? [requestedId] : nil
      return await warmupAccountContainers(requestedIds: ids)

    default:
      return ["ok": false, "error": "Unknown tool: \(name)"]
    }
  }

  private static func isSafeMediaDownloadUrl(_ raw: String) -> Bool {
    let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if lower.hasPrefix("data:image/png;base64,")
      || lower.hasPrefix("data:image/jpeg;base64,")
      || lower.hasPrefix("data:image/jpg;base64,")
      || lower.hasPrefix("data:image/webp;base64,")
      || lower.hasPrefix("data:image/gif;base64,") {
      return true
    }
    guard lower.hasPrefix("https://"), let u = URL(string: raw), let rawHost = u.host?.lowercased(), !rawHost.isEmpty else {
      return false
    }
    let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    if host == "localhost"
      || host.hasSuffix(".localhost")
      || host.hasSuffix(".local")
      || host == "0.0.0.0"
      || host == "::1"
      || host == "::"
      || host.hasPrefix("127.")
      || host.hasPrefix("10.")
      || host.hasPrefix("192.168.")
      || host.hasPrefix("169.254.")
      || host.hasPrefix("fc")
      || host.hasPrefix("fd")
      || host.hasPrefix("fe80:") {
      return false
    }
    if host.hasPrefix("172.") {
      let parts = host.split(separator: ".")
      if parts.count == 4, let oct2 = Int(parts[1]), (16...31).contains(oct2) {
        return false
      }
    }
    return true
  }

  private static func inferMediaExtension(_ raw: String) -> String {
    let lower = raw.lowercased()
    if lower.hasPrefix("data:image/png") { return "png" }
    if lower.hasPrefix("data:image/jpeg") || lower.hasPrefix("data:image/jpg") { return "jpg" }
    if lower.hasPrefix("data:image/webp") { return "webp" }
    if lower.hasPrefix("data:image/gif") { return "gif" }
    if let path = URL(string: raw)?.path.lowercased() {
      for ext in ["mp4", "webm", "mov", "png", "jpg", "jpeg", "webp", "gif"] {
        if path.hasSuffix(".\(ext)") { return ext == "jpeg" ? "jpg" : ext }
      }
    }
    return "png"
  }

  private func guessMimeType(for ext: String) -> String {
    switch ext.lowercased() {
    case "png": return "image/png"
    case "jpg", "jpeg": return "image/jpeg"
    case "webp": return "image/webp"
    case "gif": return "image/gif"
    case "mp4": return "video/mp4"
    case "mov": return "video/quicktime"
    case "webm": return "video/webm"
    case "mp3": return "audio/mpeg"
    case "wav": return "audio/wav"
    case "pdf": return "application/pdf"
    case "json": return "application/json"
    case "md", "markdown": return "text/markdown"
    case "csv": return "text/csv"
    case "txt", "log": return "text/plain"
    case "zip": return "application/zip"
    default: return "application/octet-stream"
    }
  }

  private func warmupAccountContainers(requestedIds: [String]?) async -> [String: Any] {
    if warmupInflight {
      return ["ok": true, "warmedCount": warmPool.count, "accounts": [], "inProgress": true]
    }
    warmupInflight = true
    defer { warmupInflight = false }

    let targets: [MuseAccountRecord]
    if let ids = requestedIds, !ids.isEmpty {
      let idSet = Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
      targets = store.accounts.filter { idSet.contains($0.id) }
    } else {
      targets = Array(store.accounts.filter { $0.authState != "logged_out" }.prefix(MAX_WARM_VIEWS))
    }
    var skippedSameProxy: [String] = []
    for (idx, acc) in targets.enumerated() {
      if isQuitting { break }
      if warmPool[acc.id] != nil { continue }
      if warmPool.count >= MAX_WARM_VIEWS { break }
      if hasSameProxyWarmConflict(for: acc) {
        skippedSameProxy.append(acc.alias)
        continue
      }
      let isFg = acc.id == activeAccountId || acc.id == splitSecondaryAccountId
      if let entry = try? await ensureAccountView(acc.id, foreground: isFg) {
        setBackgroundSuspended(entry, false)
      }
      if idx + 1 < targets.count {
        try? await Task.sleep(nanoseconds: 650_000_000)
      }
    }
    let warmed: [[String: Any]] = targets.compactMap { acc -> [String: Any]? in
      guard let entry = warmPool[acc.id] else { return nil }
      return [
        "id": acc.id,
        "alias": acc.alias,
        "ready": entry.ready,
        "botState": accountBotStates[acc.id] ?? "idle"
      ]
    }
    emitSnapshot()
    return [
      "ok": true,
      "warmedCount": warmed.count,
      "accounts": warmed,
      "skippedSameProxy": skippedSameProxy
    ]
  }

  private func detectMuseLinkStatus() async -> [String: Any] {
    return await withCheckedContinuation { cont in
      DispatchQueue.global(qos: .utility).async {
        let fm = FileManager.default
        let homeApps = (NSHomeDirectory() as NSString).appendingPathComponent("Applications/MuseLink.app")
        let candidates = ["/Applications/MuseLink.app", homeApps]
        let appPath = candidates.first(where: { fm.fileExists(atPath: $0) })
        var running = false
        for procName in ["MuseLink", "muse-connector"] {
          let proc = Process()
          proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
          proc.arguments = ["-x", procName]
          proc.standardOutput = Pipe()
          proc.standardError = Pipe()
          if (try? proc.run()) != nil {
            proc.waitUntilExit()
            if proc.terminationStatus == 0 {
              running = true
              break
            }
          }
        }
        var out: [String: Any] = [
          "installed": appPath != nil || running,
          "running": running,
          "repoUrl": "https://github.com/Aenvo/MuseLink"
        ]
        if let appPath { out["appPath"] = appPath }
        cont.resume(returning: out)
      }
    }
  }

  private func captureScreenRegionToDataUrl() async -> [String: Any] {
    let tmpUrl = FileManager.default.temporaryDirectory
      .appendingPathComponent("muse-snip-\(UUID().uuidString).png")
    let path = tmpUrl.path
    return await withCheckedContinuation { cont in
      DispatchQueue.global(qos: .userInitiated).async {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = ["-i", "-x", path]
        do {
          try proc.run()
          proc.waitUntilExit()
          defer { try? FileManager.default.removeItem(at: tmpUrl) }
          guard proc.terminationStatus == 0,
                FileManager.default.fileExists(atPath: path),
                let data = try? Data(contentsOf: tmpUrl),
                !data.isEmpty else {
            cont.resume(returning: ["ok": false, "cancelled": true])
            return
          }
          let b64 = data.base64EncodedString()
          cont.resume(returning: ["ok": true, "dataUrl": "data:image/png;base64,\(b64)"])
        } catch {
          cont.resume(returning: ["ok": false, "error": error.localizedDescription])
        }
      }
    }
  }
}
