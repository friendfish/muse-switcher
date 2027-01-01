import AppKit
import Foundation
import WebKit

@MainActor
private final class OfflineEventBridge: NSObject, WKScriptMessageHandler {
  var onEvent: (([String: Any]) -> Void)?

  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    guard message.name == "offlineEvent", let body = message.body as? [String: Any] else { return }
    onEvent?(body)
  }
}

/// Drives `AppController.runSingleMemberTurn` (`runOfflineSingleMemberTurnForTesting`) end-to-end
/// against a temporary directory, non-persistent `WKWebView`, and local HTML only (0 real user data,
/// 0 requests to `muse.ai`), holding `MockSiteEvidenceBook` externally and recording receipts strictly
/// from local DOM events rather than query parameters.
@main
struct GroupControllerWebKitTests {
  @MainActor
  static func main() async throws {
    #if MUSE_POC_CANDIDATE_BUILD
    unsetenv("MUSE_SWITCHER_POC_GROUP_WEBVIEW")
    precondition(
      IS_POC_CANDIDATE_BUILD &&
        ProcessInfo.processInfo.environment["MUSE_SWITCHER_POC_GROUP_WEBVIEW"] == nil,
      "Candidate GroupControllerWebKitTests must run with MUSE_SWITCHER_POC_GROUP_WEBVIEW unset"
    )
    #else
    unsetenv("MUSE_SWITCHER_POC_GROUP_WEBVIEW")
    let relVerifyDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("muse-rel-default-\(UUID().uuidString)", isDirectory: true)
    let relVerifyCtrl = AppController(userDataDir: relVerifyDir)
    precondition(
      !IS_POC_CANDIDATE_BUILD && !relVerifyCtrl.POC_GROUP_WEBVIEW_ENABLED,
      "Release build without MUSE_POC_CANDIDATE_BUILD must default POC_GROUP_WEBVIEW_ENABLED to false"
    )
    try? FileManager.default.removeItem(at: relVerifyDir)
    setenv("MUSE_SWITCHER_POC_GROUP_WEBVIEW", "1", 1)
    #endif
    NSApplication.shared.setActivationPolicy(.prohibited)

    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("muse-offline-webkit-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    // 0. Production default adapter invariant: `AppController.siteEvidenceProvider` MUST default to `.unknown`
    //    and ordinary candidate startup (no mode param, no env var) MUST enable POC_GROUP_WEBVIEW_ENABLED.
    let prodCheckController = AppController(userDataDir: tempRoot.appendingPathComponent("prod-default", isDirectory: true))
    precondition(prodCheckController.POC_GROUP_WEBVIEW_ENABLED, "Expected dedicated group WebView enabled on controller startup")
    let dummyView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
    let dummySrc = GroupSession().source(view: dummyView, document: UUID())
    let dummyCreateOp = GroupSession.CreateOperationKey(
      accountId: "acc_prod",
      groupId: "g_prod",
      topicEpoch: 0,
      sessionGen: 0,
      createActionId: "act_prod",
      source: dummySrc
    )
    let dummyCreateEv = prodCheckController.siteEvidenceProvider.readCreation(
      GroupSession.CreationEvidenceQuery(
        operation: dummyCreateOp,
        currentSource: dummySrc,
        currentPathname: "/thread/side_prod",
        candidateFormalThreadId: "side_prod"
      )
    )
    let dummySubEv = prodCheckController.siteEvidenceProvider.readSubmission(
      GroupSession.SubmissionEvidenceQuery(
        operation: GroupSession.SubmitOperationKey(
          accountId: "acc_prod",
          groupId: "g_prod",
          topicEpoch: 0,
          sessionGen: 0,
          jobId: "job_prod",
          attemptSeq: 0
        ),
        expectedFormalThreadId: "side_prod",
        expectedCreateActionId: nil
      )
    )
    precondition(dummyCreateEv == .unknown && dummySubEv == .unknown, "Production siteEvidenceProvider must remain .unknown")
    print("PASS production AppController keeps default .unknown siteEvidenceProvider")

    // 1. Offline local-HTML harness setup (temporary directory + non-persistent WKWebsiteDataStore + offscreen window):
    let controller = AppController(userDataDir: tempRoot.appendingPathComponent("offline-store", isDirectory: true))
    controller.groupWakeSettleDelayNs = 10_000_000
    controller.groupSendRetryDelayNs = 25_000_000
    controller.groupPollIntervalNs = 35_000_000
    controller.groupCreatePollIntervalNs = 25_000_000

    let evidenceBook = GroupSession.MockSiteEvidenceBook()
    var creationUnknownReads = 0
    var submissionUnknownReadsByJobId: [String: Int] = [:]
    let baseProvider = evidenceBook.provider
    controller.siteEvidenceProvider = GroupSession.SiteEvidenceProvider(
      readCreation: { query in
        let res = baseProvider.readCreation(query)
        if case .unknown = res {
          creationUnknownReads += 1
        }
        return res
      },
      readSubmission: { query in
        let res = baseProvider.readSubmission(query)
        if case .unknown = res {
          submissionUnknownReadsByJobId[query.operation.jobId, default: 0] += 1
        }
        return res
      }
    )

    let account = MuseAccountRecord(
      id: "acc_offline",
      alias: "OfflineMuse",
      email: nil,
      displayName: "OfflineMuse",
      note: "",
      createdAtMs: 1_700_000_000_000,
      autoAlias: false,
      proxyUrl: nil,
      timezone: nil,
      avatarUrl: nil,
      quotaText: nil,
      quotaPercent: 80,
      quotaDetail: nil,
      authState: "authenticated",
      cookieExpiresAtMs: nil,
      cookieSessionOnly: true,
      lastSyncedAtMs: nil
    )
    let memberKey = MemberKey(kind: "muse", id: account.id)
    let eligibleMember = EligibleMember(key: memberKey, alias: account.alias)
    let group = GroupChatRecord(
      id: "g_offline",
      name: "Offline Verification Group",
      members: [memberKey],
      createdAtMs: 1_700_000_000_000,
      messages: [],
      sharedContext: "",
      sharedSkills: [],
      memberRoles: [],
      workflowMode: "parallel",
      maxRelayHops: 2,
      threadBindings: []
    )

    let viewFrame = NSRect(x: 0, y: 0, width: 1100, height: 860)
    let hostWindow = NSWindow(
      contentRect: NSRect(x: -12000, y: -12000, width: 1100, height: 860),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    hostWindow.isReleasedWhenClosed = false
    defer { hostWindow.close() }

    let dedicatedView = WarmMuseView(
      accountId: account.id,
      account: account,
      frame: viewFrame,
      controller: controller,
      role: .group,
      websiteDataStoreOverride: .nonPersistent()
    )
    hostWindow.contentView?.addSubview(dedicatedView.webView)

    let bridge = OfflineEventBridge()
    dedicatedView.webView.configuration.userContentController.add(bridge, name: "offlineEvent")
    defer { dedicatedView.webView.configuration.userContentController.removeScriptMessageHandler(forName: "offlineEvent") }

    controller.configureOfflineTestEnvironment(
      account: account,
      group: group,
      dedicatedView: dedicatedView
    )

    let localHtml = #"""
    <!doctype html>
    <html>
    <head>
      <meta charset="utf-8">
      <title>Local Offline Muse Harness</title>
      <style>
        body { margin: 0; padding: 16px; font-family: sans-serif; width: 1040px; min-height: 800px; }
        header { height: 48px; margin-bottom: 12px; }
        #new-chat { width: 160px; height: 36px; display: inline-block; }
        main { width: 1000px; min-height: 700px; display: block; }
        #feed { width: 960px; min-height: 520px; display: block; padding: 8px; }
        article { width: 900px; min-height: 44px; margin: 8px 0; padding: 8px; display: block; }
        form { width: 960px; height: 96px; display: block; margin-top: 12px; }
        #composer { width: 780px; height: 64px; display: inline-block; }
        #send { width: 88px; height: 44px; display: inline-block; }
      </style>
    </head>
    <body>
      <header>
        <button id="new-chat" type="button" aria-label="建立副聊天室">+ 副聊天室</button>
      </header>
      <main role="main">
        <div id="feed" data-testid="message-list"></div>
        <form onsubmit="return false;">
          <textarea id="composer" placeholder="Message Muse"></textarea>
          <button id="send" type="button" aria-label="Send">Send</button>
        </form>
      </main>
      <script>
        (() => {
          let clockOffsetMs = 0;
          const origDateNow = Date.now.bind(Date);
          Date.now = () => origDateNow() + clockOffsetMs;
          window.__testAdvanceClock = (ms) => { clockOffsetMs += Number(ms || 0); };

          window.__testNewChatClicks = 0;
          window.__testComposerFills = 0;
          window.__testRawInputEvents = 0;
          window.__testSendClicks = 0;
          window.__testExpectedPrompt = '';
          window.__testFeedProbeCount = 0;
          window.__testLastProbedIds = '';

          const post = (payload) => {
            try {
              window.webkit.messageHandlers.offlineEvent.postMessage(payload);
            } catch (_) {}
          };

          const feed = document.getElementById('feed');
          const origFeedQsa = feed.querySelectorAll.bind(feed);
          feed.querySelectorAll = (sel) => {
            const nodes = origFeedQsa(sel);
            if (typeof sel === 'string' && sel.includes('data-message-id') && sel.includes('data-message-role')) {
              window.__testFeedProbeCount += 1;
              window.__testLastProbedIds = Array.from(nodes)
                .map((el) => (el.getAttribute('data-message-id') || '').trim())
                .filter(Boolean)
                .join(',');
            }
            return nodes;
          };

          window.__testFeedIds = () => Array.from(origFeedQsa('[data-message-id]'))
            .map((el) => (el.getAttribute('data-message-id') || '').trim())
            .filter(Boolean)
            .join(',');

          window.__testMountRow = (id, role, text) => {
            const art = document.createElement('article');
            art.setAttribute('data-message-id', id);
            art.setAttribute('data-message-role', role);
            art.setAttribute('data-message-author-role', role);
            if (role === 'user') {
              const p = document.createElement('p');
              p.textContent = text;
              art.appendChild(p);
            } else {
              const d = document.createElement('div');
              d.className = 'prose';
              d.textContent = text;
              art.appendChild(d);
            }
            feed.appendChild(art);
          };

          window.__testInsertAssistantBefore = (id, text, beforeId) => {
            const beforeEl = feed.querySelector('[data-message-id="' + beforeId + '"]');
            const art = document.createElement('article');
            art.setAttribute('data-message-id', id);
            art.setAttribute('data-message-role', 'assistant');
            art.setAttribute('data-message-author-role', 'assistant');
            const d = document.createElement('div');
            d.className = 'prose';
            d.textContent = text;
            art.appendChild(d);
            if (beforeEl) feed.insertBefore(art, beforeEl);
            else feed.appendChild(art);
          };

          window.__testRemoveRow = (id) => {
            const el = feed.querySelector('[data-message-id="' + id + '"]');
            if (el) { el.remove(); return true; }
            return false;
          };

          const newBtn = document.getElementById('new-chat');
          const composer = document.getElementById('composer');
          const sendBtn = document.getElementById('send');

          let lastObservedComposerValue = composer.value || '';
          const recordComposerTransition = (nextRaw) => {
            const prevTrim = String(lastObservedComposerValue || '').trim();
            const nextTrim = String(nextRaw || '').trim();
            lastObservedComposerValue = String(nextRaw || '');
            const want = String(window.__testExpectedPrompt || '').trim();
            if (prevTrim.length === 0 && nextTrim.length > 0 && (!want || nextTrim.includes(want))) {
              window.__testComposerFills += 1;
            }
          };

          const taProto = HTMLTextAreaElement.prototype;
          const origValDesc = Object.getOwnPropertyDescriptor(taProto, 'value');
          if (origValDesc && typeof origValDesc.get === 'function' && typeof origValDesc.set === 'function') {
            Object.defineProperty(composer, 'value', {
              configurable: true,
              enumerable: true,
              get() {
                return origValDesc.get.call(this);
              },
              set(v) {
                origValDesc.set.call(this, v);
                recordComposerTransition(v);
              }
            });
            Object.defineProperty(taProto, 'value', {
              configurable: true,
              enumerable: origValDesc.enumerable,
              get() {
                return origValDesc.get.call(this);
              },
              set(v) {
                origValDesc.set.call(this, v);
                if (this === composer) recordComposerTransition(v);
              }
            });
          }

          window.__testResetTurnCounters = (expectedPrompt) => {
            window.__testComposerFills = 0;
            window.__testRawInputEvents = 0;
            window.__testSendClicks = 0;
            window.__testFeedProbeCount = 0;
            window.__testLastProbedIds = '';
            window.__testExpectedPrompt = String(expectedPrompt || '');
            lastObservedComposerValue = composer.value || '';
          };

          newBtn.addEventListener('click', () => {
            window.__testNewChatClicks += 1;
            history.pushState({}, '', '/thread/side_offline');
            post({ type: 'new_chat_clicked', clicks: window.__testNewChatClicks });
          });

          composer.addEventListener('input', () => {
            window.__testRawInputEvents += 1;
            recordComposerTransition(composer.value || '');
          });

          sendBtn.addEventListener('click', () => {
            window.__testSendClicks += 1;
            const text = composer.value || '';
            composer.value = '';
            post({ type: 'send_clicked', clicks: window.__testSendClicks, prompt: text });
          });
        })();
      </script>
    </body>
    </html>
    """#

    dedicatedView.webView.loadHTMLString(localHtml, baseURL: URL(string: "https://muse.ai/thread/main_1")!)
    for _ in 0..<200 {
      if dedicatedView.ready,
         !dedicatedView.webView.isLoading,
         controller.sessionSourceForTesting(accountId: account.id, webView: dedicatedView.webView) != nil {
        break
      }
      try await Task.sleep(nanoseconds: 25_000_000)
    }
    precondition(
      dedicatedView.ready && controller.sessionSourceForTesting(accountId: account.id, webView: dedicatedView.webView) != nil,
      "Local HTML group view failed to bind GroupSessionObserver"
    )

    func evalInt(_ expr: String) async throws -> Int {
      if let n = try await dedicatedView.webView.evaluateJavaScript(expr) as? Int { return n }
      if let num = try await dedicatedView.webView.evaluateJavaScript(expr) as? NSNumber { return num.intValue }
      return -1
    }

    func evalBool(_ expr: String) async throws -> Bool {
      if let b = try await dedicatedView.webView.evaluateJavaScript(expr) as? Bool { return b }
      if let num = try await dedicatedView.webView.evaluateJavaScript(expr) as? NSNumber { return num.boolValue }
      return false
    }

    func evalString(_ expr: String) async throws -> String {
      (try await dedicatedView.webView.evaluateJavaScript(expr) as? String) ?? ""
    }

    func jsQuoted(_ s: String) -> String {
      MuseScripts.jsonString(s)
    }

    // =========================================================================
    // Scenario 1: Pre-click delayed creation evidence (new-chat clicked ONCE)
    //             + 1-frame late submission evidence with same-text old row X
    //             (confirms X & job exist in page and `.unknown` was actually
    //             polled before U arrives, asserts X is NEVER pinned and
    //             OLD_ANSWER NEVER leaks, then learns [u1, a1, a2, a3] and
    //             completes Turn 1 with 1 composer fill & 1 submit).
    // =========================================================================
    var currentPhase = "turn1"
    var observedCreationUnknownBeforeEvidence = false
    var lateFrameCheckedWithoutPinningOldRow = false

    _ = try await dedicatedView.webView.evaluateJavaScript(
      "window.__testResetTurnCounters(\(jsQuoted("首轮离线核验问题"))); true"
    )

    bridge.onEvent = { body in
      let eventType = (body["type"] as? String) ?? ""
      if eventType == "new_chat_clicked" {
        // Pre-click `createActionId` MUST already be registered in `pendingTurnLedger`!
        guard let createOp = controller.activeCreateOperationForTesting(accountId: account.id, groupId: group.id) else {
          fatalError("activeCreateOperation missing when #new-chat was clicked")
        }
        // Deterministically wait until `evaluateCreationGate` has actually queried `.unknown` at least once
        // after `#new-chat` was clicked, proving creation waits read-only without clicking `#new-chat` again:
        Task { @MainActor in
          for _ in 0..<200 {
            if creationUnknownReads >= 1 {
              observedCreationUnknownBeforeEvidence = true
              break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
          }
          evidenceBook.recordDirectCreation(operation: createOp, formalThreadId: "side_offline")
        }
      } else if eventType == "send_clicked" {
        let submittedPrompt = (body["prompt"] as? String) ?? ""
        if currentPhase == "turn1" {
          Task { @MainActor in
            var activeOpOpt: GroupSession.SubmitOperationKey? = nil
            for _ in 0..<100 {
              if let op = controller.activeSubmitOperationForTesting(messageId: "m_turn1") {
                activeOpOpt = op
                break
              }
              try? await Task.sleep(nanoseconds: 5_000_000)
            }
            guard let submitOp1 = activeOpOpt else {
              fatalError("activeSubmitOperation missing after Turn 1 send click")
            }

            // Mount same-text old user row X + OLD_ANSWER BEFORE recording submission evidence,
            // and deterministically confirm BOTH old row X and in-page job entry exist:
            _ = try? await dedicatedView.webView.evaluateJavaScript(
              "window.__testMountRow('X', 'user', \(jsQuoted(submittedPrompt))); window.__testMountRow('X_ans', 'assistant', 'OLD_ANSWER'); true"
            )
            var oldRowAndJobReady = false
            for _ in 0..<100 {
              let ready = (try? await evalBool(
                "Boolean(document.querySelector('#feed [data-message-id=\"X\"]') && document.querySelector('#feed [data-message-id=\"X_ans\"]') && window.__museGroupJobs && window.__museGroupJobs[\(jsQuoted(submitOp1.jobId))])"
              )) ?? false
              if ready {
                oldRowAndJobReady = true
                break
              }
              try? await Task.sleep(nanoseconds: 10_000_000)
            }
            precondition(oldRowAndJobReady, "Old row X / X_ans or in-page job was not present before checking late-evidence frame")

            // Deterministically wait until `readSubmission` has actually been polled in `.unknown` state
            // AFTER old row X and OLD_ANSWER were mounted in DOM:
            let unknownBaseline = submissionUnknownReadsByJobId[submitOp1.jobId] ?? 0
            var observedUnknownAfterOldRow = false
            for _ in 0..<200 {
              if (submissionUnknownReadsByJobId[submitOp1.jobId] ?? 0) >= unknownBaseline + 2 {
                observedUnknownAfterOldRow = true
                break
              }
              try? await Task.sleep(nanoseconds: 10_000_000)
            }
            precondition(observedUnknownAfterOldRow, "Did not observe >=2 .unknown submission polls after mounting old row X")

            let jobStillPresent = (try? await evalBool(
              "Boolean(window.__museGroupJobs && window.__museGroupJobs[\(jsQuoted(submitOp1.jobId))])"
            )) ?? false
            let pinnedOnUnknownFrame = (try? await evalString(
              "(window.__museGroupJobs && window.__museGroupJobs[\(jsQuoted(submitOp1.jobId))] && window.__museGroupJobs[\(jsQuoted(submitOp1.jobId))].pinnedUserId) || ''"
            )) ?? ""
            let msgContentWhileUnknown = controller.currentStoreForTesting.groupChats
              .first(where: { $0.id == group.id })?
              .messages.first(where: { $0.id == "m_turn1" })?.content ?? ""
            precondition(
              jobStillPresent && pinnedOnUnknownFrame.isEmpty && !msgContentWhileUnknown.contains("OLD_ANSWER"),
              "Late-evidence unknown frame lost job (\(jobStillPresent)), pinned old row '\(pinnedOnUnknownFrame)', or leaked OLD_ANSWER ('\(msgContentWhileUnknown)')"
            )
            lateFrameCheckedWithoutPinningOldRow = true

            // Now record independent submission evidence from the local send event and mount [u1, a1, a2, a3]:
            evidenceBook.recordSubmission(operation: submitOp1, formalThreadId: "side_offline", userId: "u1")
            _ = try? await dedicatedView.webView.evaluateJavaScript(
              """
              window.__testMountRow('u1', 'user', \(jsQuoted(submittedPrompt)));
              window.__testMountRow('a1', 'assistant', '第一段内容。');
              window.__testMountRow('a2', 'assistant', '第二段内容。');
              window.__testMountRow('a3', 'assistant', '第三段内容。');
              true
              """
            )
            for _ in 0..<200 {
              let tail = controller.ledgerSnapshotForTesting.threads
                .first(where: { $0.threadId == "side_offline" })?.confirmedBoundary?.tailId
              if tail == "a3" { break }
              try? await Task.sleep(nanoseconds: 10_000_000)
            }
            _ = try? await dedicatedView.webView.evaluateJavaScript("window.__testAdvanceClock(25000); true")
          }
        } else if currentPhase == "turn2_ok" {
          Task { @MainActor in
            var activeOp2Opt: GroupSession.SubmitOperationKey? = nil
            for _ in 0..<100 {
              if let op = controller.activeSubmitOperationForTesting(messageId: "m_turn2_ok") {
                activeOp2Opt = op
                break
              }
              try? await Task.sleep(nanoseconds: 5_000_000)
            }
            guard let submitOp2 = activeOp2Opt else {
              fatalError("activeSubmitOperation missing after Turn 2 send click")
            }
            evidenceBook.recordSubmission(operation: submitOp2, formalThreadId: "side_offline", userId: "u2")
            _ = try? await dedicatedView.webView.evaluateJavaScript(
              """
              window.__testMountRow('u2', 'user', \(jsQuoted(submittedPrompt)));
              window.__testMountRow('b1', 'assistant', '恢复中间段后第二轮正常完成。');
              true
              """
            )
            for _ in 0..<200 {
              let tail = controller.ledgerSnapshotForTesting.threads
                .first(where: { $0.threadId == "side_offline" })?.confirmedBoundary?.tailId
              if tail == "b1" { break }
              try? await Task.sleep(nanoseconds: 10_000_000)
            }
            _ = try? await dedicatedView.webView.evaluateJavaScript("window.__testAdvanceClock(25000); true")
          }
        }
      }
    }

    func prepareIndependentQuestionTurn(
      on targetController: AppController,
      groupId: String,
      userRowId: String,
      prompt: String,
      assistantMessage: GroupChatMessage
    ) {
      targetController.prepareOfflineTurnRowForTesting(
        groupId: groupId,
        message: GroupChatMessage(
          id: userRowId,
          role: "user",
          sender: nil,
          senderName: "我",
          content: prompt,
          createdAtMs: max(0, assistantMessage.createdAtMs - 1),
          status: "done",
          targets: assistantMessage.targets,
          error: nil,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      targetController.prepareOfflineTurnRowForTesting(
        groupId: groupId,
        message: assistantMessage
      )
    }

    prepareIndependentQuestionTurn(
      on: controller,
      groupId: group.id,
      userRowId: "u_local_turn1",
      prompt: "首轮离线核验问题",
      assistantMessage: GroupChatMessage(
        id: "m_turn1",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_000_010,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )

    let reply1 = await controller.runOfflineSingleMemberTurnForTesting(
      groupId: group.id,
      member: eligibleMember,
      msgId: "m_turn1",
      rawContent: "首轮离线核验问题"
    )
    let newChatClicks = try await evalInt("window.__testNewChatClicks")
    let t1Fills = try await evalInt("window.__testComposerFills")
    let t1RawInputs = try await evalInt("window.__testRawInputEvents")
    let t1Sends = try await evalInt("window.__testSendClicks")
    precondition(observedCreationUnknownBeforeEvidence, "Did not observe .unknown creation poll before creation evidence arrived")
    precondition(lateFrameCheckedWithoutPinningOldRow, "Did not verify late-evidence unknown frame before U arrived")
    precondition(newChatClicks == 1, "Expected exactly 1 new-chat click under delayed creation evidence, got \(newChatClicks)")
    precondition(
      t1Fills == 1 && t1Sends == 1 && t1RawInputs > 0,
      "Expected 1 composer fill and 1 send on Turn 1, got fills=\(t1Fills), rawInputEvents=\(t1RawInputs), sends=\(t1Sends)"
    )
    guard let r1 = reply1,
          r1.contains("第一段内容。") && r1.contains("第二段内容。") && r1.contains("第三段内容。"),
          !r1.contains("OLD_ANSWER") else {
      fatalError("Unexpected Turn 1 reply: \(String(describing: reply1))")
    }
    let confirmedAfterT1 = controller.ledgerSnapshotForTesting.threads.first(where: { $0.threadId == "side_offline" })?.confirmedBoundary
    precondition(
      confirmedAfterT1?.userId == "u1" && confirmedAfterT1?.assistantIds == ["a1", "a2", "a3"],
      "Expected confirmed boundary [u1, a1, a2, a3], got \(String(describing: confirmedAfterT1))"
    )
    print("PASS native runSingleMemberTurn: pre-click delayed creation (1 click) + late submission evidence did not pin old row X (fills=1, sends=1)")

    // =========================================================================
    // Scenario 2: Remove middle assistant segment `a2` ([u1, a1, a3]) ->
    //             confirm `a2` removal succeeded, deterministically observe
    //             pre-send probing against `[X,X_ans,u1,a1,a3]`, and assert
    //             composer fills == 0, raw input events == 0, send clicks == 0,
    //             and nil pendingAttempt; then restore `a2` -> assert Turn 2
    //             fills once, sends once, and completes cleanly.
    // =========================================================================
    currentPhase = "turn2_blocked"
    let removedA2 = try await evalBool(
      "window.__testResetTurnCounters(\(jsQuoted("缺中间段时不应发出"))); window.__testRemoveRow('a2')"
    )
    let feedAfterRemove = try await evalString("window.__testFeedIds()")
    precondition(
      removedA2 && feedAfterRemove == "X,X_ans,u1,a1,a3",
      "Expected removing middle segment a2 to succeed with feed X,X_ans,u1,a1,a3, got removed=\(removedA2), feed=\(feedAfterRemove)"
    )

    prepareIndependentQuestionTurn(
      on: controller,
      groupId: group.id,
      userRowId: "u_local_turn2_blocked",
      prompt: "缺中间段时不应发出",
      assistantMessage: GroupChatMessage(
        id: "m_turn2_blocked",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_000_020,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )

    let blockedTask = Task { @MainActor in
      await controller.runOfflineSingleMemberTurnForTesting(
        groupId: group.id,
        member: eligibleMember,
        msgId: "m_turn2_blocked",
        rawContent: "缺中间段时不应发出"
      )
    }
    var observedMissingSegmentProbes = false
    for _ in 0..<200 {
      let probes = try await evalInt("window.__testFeedProbeCount")
      let lastProbed = try await evalString("window.__testLastProbedIds")
      // 1 initial route probe + >= 2 send-loop probes observing missing `a2`
      if probes >= 3 && lastProbed == "X,X_ans,u1,a1,a3" {
        observedMissingSegmentProbes = true
        break
      }
      try await Task.sleep(nanoseconds: 15_000_000)
    }
    precondition(observedMissingSegmentProbes, "Did not observe pre-send probes inspecting missing-middle-segment DOM [X,X_ans,u1,a1,a3]")

    let fillsWhileMissing = try await evalInt("window.__testComposerFills")
    let rawInputsWhileMissing = try await evalInt("window.__testRawInputEvents")
    let sendsWhileMissing = try await evalInt("window.__testSendClicks")
    let pendingWhileMissing = controller.ledgerSnapshotForTesting.threads
      .first(where: { $0.threadId == "side_offline" })?.pendingAttempt
    precondition(
      fillsWhileMissing == 0 && rawInputsWhileMissing == 0 && sendsWhileMissing == 0 && pendingWhileMissing == nil,
      "Missing middle segment a2 must produce 0 fills, 0 raw inputs, 0 submits, and nil pendingAttempt (got fills=\(fillsWhileMissing), rawInputs=\(rawInputsWhileMissing), sends=\(sendsWhileMissing), pending=\(String(describing: pendingWhileMissing)))"
    )

    controller.stopOfflineMessageForTesting(groupId: group.id, messageId: "m_turn2_blocked")
    let blockedResult = await blockedTask.value
    let fillsAfterStop = try await evalInt("window.__testComposerFills")
    let rawInputsAfterStop = try await evalInt("window.__testRawInputEvents")
    let sendsAfterStop = try await evalInt("window.__testSendClicks")
    precondition(blockedResult == nil && fillsAfterStop == 0 && rawInputsAfterStop == 0 && sendsAfterStop == 0)
    print("PASS native runSingleMemberTurn: missing middle segment [u1, a1, a3] observed by probe with 0 fills, 0 raw inputs, and 0 submits")

    // Restore middle segment `a2` in order `[u1, a1, a2, a3]`, exercise a 1-shot transient `no_composer`
    // with cleanup save failure + retry recovery (verifying zero Law-of-Exclusivity conflicts across
    // binding, sending, cleanup retry, and polling), and verify Turn 2 fills once, sends once, and finishes normally:
    currentPhase = "turn2_ok"
    _ = try await dedicatedView.webView.evaluateJavaScript(
      """
      window.__testResetTurnCounters(\(jsQuoted("恢复完整历史后的第二问")));
      window.__testInsertAssistantBefore('a2', '第二段内容。', 'a3');
      document.getElementById('composer').style.display = 'none';
      true
      """
    )
    let feedAfterRestore = try await evalString("window.__testFeedIds()")
    precondition(feedAfterRestore == "X,X_ans,u1,a1,a2,a3", "Expected restored feed X,X_ans,u1,a1,a2,a3, got \(feedAfterRestore)")

    prepareIndependentQuestionTurn(
      on: controller,
      groupId: group.id,
      userRowId: "u_local_turn2_ok",
      prompt: "恢复完整历史后的第二问",
      assistantMessage: GroupChatMessage(
        id: "m_turn2_ok",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_000_030,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )

    var sawAttemptWriteBeforeNoComposer = false
    var injectedOneShotCleanupSaveFailure = false
    controller.persistThreadLedgerOverrideForTesting = { snap in
      let sidePending = snap.threads.first(where: { $0.threadId == "side_offline" })?.pendingAttempt
      if sidePending != nil {
        sawAttemptWriteBeforeNoComposer = true
        return true
      }
      if sawAttemptWriteBeforeNoComposer && !injectedOneShotCleanupSaveFailure {
        injectedOneShotCleanupSaveFailure = true
        controller.persistThreadLedgerOverrideForTesting = nil
        Task { @MainActor in
          _ = try? await dedicatedView.webView.evaluateJavaScript(
            "document.getElementById('composer').style.display = 'inline-block'; true"
          )
        }
        return false
      }
      return true
    }

    let reply2 = await controller.runOfflineSingleMemberTurnForTesting(
      groupId: group.id,
      member: eligibleMember,
      msgId: "m_turn2_ok",
      rawContent: "恢复完整历史后的第二问"
    )
    controller.persistThreadLedgerOverrideForTesting = nil
    let t2Fills = try await evalInt("window.__testComposerFills")
    let t2RawInputs = try await evalInt("window.__testRawInputEvents")
    let t2Sends = try await evalInt("window.__testSendClicks")
    precondition(injectedOneShotCleanupSaveFailure, "Expected 1-shot cleanup save failure + retry recovery to execute on Turn 2")
    precondition(
      reply2 == "恢复中间段后第二轮正常完成。" && t2Fills == 1 && t2Sends == 1 && t2RawInputs > 0,
      "Expected Turn 2 normal completion with 1 fill & 1 submit after restoring a2, got reply=\(String(describing: reply2)), fills=\(t2Fills), rawInputEvents=\(t2RawInputs), sends=\(t2Sends)"
    )
    print("PASS native runSingleMemberTurn: restoring [u1, a1, a2, a3] + cleanup retry recovered without exclusivity conflict, filled once, sent once, and completed Turn 2 cleanly")

    // =========================================================================
    // Scenario 3: Production `AppController.siteEvidenceProvider` end-to-end
    //             verification (NO `MockSiteEvidenceBook` override!):
    //             3A) Bare client `history.pushState('/thread/unverified_blank')`
    //                 with 0 server creation receipts -> 1 click, 0 binds,
    //                 0 composer fills, 0 raw inputs, 0 submits.
    //             3B) Same document after retiring 3A's unconfirmed createAction:
    //                 real `.atDocumentStart` fetch/SSE stack (`POST /api/conversations`
    //                 201 JSON + `POST /api/chat` 200 `text/event-stream`) ->
    //                 `museGroupEvidence` bridge -> `LiveSiteEvidenceBook` ->
    //                 binds `side_live_real`, ignores same-text old row `X`,
    //                 confirms `[u_live_1, a_live_1]`, and completes cleanly.
    // =========================================================================
    let liveController = AppController(userDataDir: tempRoot.appendingPathComponent("live-protocol-store", isDirectory: true))
    liveController.groupWakeSettleDelayNs = 10_000_000
    liveController.groupSendRetryDelayNs = 20_000_000
    liveController.groupPollIntervalNs = 30_000_000
    liveController.groupCreatePollIntervalNs = 15_000_000

    let offlineFetchStubJs = #"""
    (() => {
      window.__mockProtocolMode = 'none';
      window.__mockTurnIndex = 1;
      window.fetch = async function(input, init) {
        const rawUrl = typeof input === 'string' ? input : ((input && input.url) || '');
        const method = String((init && init.method) || (input && input.method) || 'GET').toUpperCase();
        let pathname = '/';
        try { pathname = new URL(rawUrl, location.origin).pathname; } catch (_) {}
        if (pathname === '/api/client-version' || pathname === '/api/auth/check') {
          return new Response('{}', { status: 200, headers: { 'Content-Type': 'application/json' } });
        }
        if (window.__mockProtocolMode === 'official' && method === 'POST' && pathname === '/api/conversations') {
          return new Response(JSON.stringify({ id: 'side_live_real', messages: [] }), {
            status: 201,
            headers: { 'Content-Type': 'application/json' }
          });
        }
        if (window.__mockProtocolMode === 'official' && method === 'POST' && pathname === '/api/chat') {
          const enc = new TextEncoder();
          const turnIdx = Number(window.__mockTurnIndex || 1);
          const stream = new ReadableStream({
            start(ctrl) {
              if (turnIdx === 1) {
                ctrl.enqueue(enc.encode('data: {"thread_id":"side_live_real","user_message":{"id":"u_live_1","role":"user"}}\n\n'));
                ctrl.enqueue(enc.encode('data: {"type":"content_block_delta","assistant_message_id":"a_live_1","delta":"ok"}\n\n'));
              } else {
                ctrl.enqueue(enc.encode('data: {"thread_id":"side_live_real","messages":[{"id":"u_live_1","role":"user"},{"id":"a_live_1","role":"assistant"},{"id":"u_live_2","role":"user"}]}\n\n'));
                ctrl.enqueue(enc.encode('data: {"type":"content_block_delta","assistant_message_id":"a_live_2","delta":"ok2"}\n\n'));
              }
              ctrl.close();
            }
          });
          return new Response(stream, {
            status: 200,
            headers: { 'Content-Type': 'text/event-stream' }
          });
        }
        return new Response('{}', { status: 404, headers: { 'Content-Type': 'application/json' } });
      };
    })();
    """#

    let liveGroup = GroupChatRecord(
      id: "g_live",
      name: "Live Protocol Verification Group",
      members: [memberKey],
      createdAtMs: 1_700_000_001_000,
      messages: [],
      sharedContext: "",
      sharedSkills: [],
      memberRoles: [],
      workflowMode: "parallel",
      maxRelayHops: 2,
      threadBindings: []
    )
    let liveDedicatedView = WarmMuseView(
      accountId: account.id,
      account: account,
      frame: viewFrame,
      controller: liveController,
      role: .group,
      websiteDataStoreOverride: .nonPersistent(),
      preInitUserScriptForTesting: offlineFetchStubJs
    )
    hostWindow.contentView?.addSubview(liveDedicatedView.webView)

    let liveBridge = OfflineEventBridge()
    liveDedicatedView.webView.configuration.userContentController.add(liveBridge, name: "offlineEvent")
    defer { liveDedicatedView.webView.configuration.userContentController.removeScriptMessageHandler(forName: "offlineEvent") }

    liveController.configureOfflineTestEnvironment(
      account: account,
      group: liveGroup,
      dedicatedView: liveDedicatedView
    )

    let liveProtocolHtml = #"""
    <!doctype html>
    <html>
    <head>
      <meta charset="utf-8">
      <title>Live Protocol Offline Harness</title>
      <style>
        body { margin: 0; padding: 16px; font-family: sans-serif; width: 1040px; min-height: 800px; }
        header { height: 48px; margin-bottom: 12px; }
        #new-chat { width: 160px; height: 36px; display: inline-block; }
        main { width: 1000px; min-height: 700px; display: block; }
        #feed { width: 960px; min-height: 520px; display: block; padding: 8px; }
        article { width: 900px; min-height: 44px; margin: 8px 0; padding: 8px; display: block; }
        form { width: 960px; height: 96px; display: block; margin-top: 12px; }
        #composer { width: 780px; height: 64px; display: inline-block; }
        #send { width: 88px; height: 44px; display: inline-block; }
      </style>
    </head>
    <body>
      <header>
        <button id="new-chat" type="button" aria-label="建立副聊天室">+ 副聊天室</button>
      </header>
      <main role="main">
        <div id="feed" data-testid="message-list"></div>
        <form onsubmit="return false;">
          <textarea id="composer" placeholder="Message Muse"></textarea>
          <button id="send" type="button" aria-label="Send">Send</button>
        </form>
      </main>
      <script>
        (() => {
          let clockOffsetMs = 0;
          const origDateNow = Date.now.bind(Date);
          Date.now = () => origDateNow() + clockOffsetMs;
          window.__testAdvanceClock = (ms) => { clockOffsetMs += Number(ms || 0); };

          window.__testNewChatClicks = 0;
          window.__testComposerFills = 0;
          window.__testRawInputEvents = 0;
          window.__testSendClicks = 0;
          window.__testExpectedPrompt = '';

          const feed = document.getElementById('feed');
          const newBtn = document.getElementById('new-chat');
          const composer = document.getElementById('composer');
          const sendBtn = document.getElementById('send');

          const mountRow = (id, role, text) => {
            const art = document.createElement('article');
            art.setAttribute('data-message-id', id);
            art.setAttribute('data-message-author-role', role);
            if (role === 'user') {
              const p = document.createElement('p');
              p.textContent = text;
              art.appendChild(p);
            } else {
              const d = document.createElement('div');
              d.className = 'prose';
              d.textContent = text;
              art.appendChild(d);
            }
            feed.appendChild(art);
          };

          let lastObservedVal = composer.value || '';
          const recordTransition = (nextRaw) => {
            const prevTrim = String(lastObservedVal || '').trim();
            const nextTrim = String(nextRaw || '').trim();
            lastObservedVal = String(nextRaw || '');
            const want = String(window.__testExpectedPrompt || '').trim();
            if (prevTrim.length === 0 && nextTrim.length > 0 && (!want || nextTrim.includes(want))) {
              window.__testComposerFills += 1;
            }
          };
          const taProto = HTMLTextAreaElement.prototype;
          const origDesc = Object.getOwnPropertyDescriptor(taProto, 'value');
          if (origDesc && typeof origDesc.get === 'function' && typeof origDesc.set === 'function') {
            Object.defineProperty(composer, 'value', {
              configurable: true,
              enumerable: true,
              get() { return origDesc.get.call(this); },
              set(v) { origDesc.set.call(this, v); recordTransition(v); }
            });
            Object.defineProperty(taProto, 'value', {
              configurable: true,
              enumerable: origDesc.enumerable,
              get() { return origDesc.get.call(this); },
              set(v) { origDesc.set.call(this, v); if (this === composer) recordTransition(v); }
            });
          }

          window.__testResetLiveTurn = (expectedPrompt, mode, turnIdx) => {
            window.__testNewChatClicks = 0;
            window.__testComposerFills = 0;
            window.__testRawInputEvents = 0;
            window.__testSendClicks = 0;
            window.__testExpectedPrompt = String(expectedPrompt || '');
            window.__mockProtocolMode = String(mode || 'none');
            window.__mockTurnIndex = Number(turnIdx || 1);
            lastObservedVal = composer.value || '';
          };

          newBtn.addEventListener('click', () => {
            window.__testNewChatClicks += 1;
            if (window.__mockProtocolMode === 'official') {
              window.fetch('/api/conversations', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: '{}'
              }).then(() => {
                history.pushState({}, '', '/thread/side_live_real');
              });
            } else {
              history.pushState({}, '', '/thread/unverified_blank');
            }
          });

          composer.addEventListener('input', () => {
            window.__testRawInputEvents += 1;
            recordTransition(composer.value || '');
          });

          sendBtn.addEventListener('click', () => {
            window.__testSendClicks += 1;
            const text = composer.value || '';
            composer.value = '';
            const turnIdx = Number(window.__mockTurnIndex || 1);
            if (turnIdx === 1) {
              // Mount same-text old row X first (using data-message-author-role only!) to verify strict ID isolation:
              mountRow('X', 'user', text);
              mountRow('X_ans', 'assistant', 'OLD_ANSWER');
            }
            window.fetch('/api/chat', {
              method: 'POST',
              headers: { 'Content-Type': 'application/json' },
              body: JSON.stringify({ thread_id: 'side_live_real' })
            }).then(() => {
              if (turnIdx === 1) {
                mountRow('u_live_1', 'user', text);
                mountRow('a_live_1', 'assistant', '官网协议端到端证据闭环成功。');
                try {
                  window.webkit.messageHandlers.offlineEvent.postMessage({ type: 'live_rows_mounted', tailId: 'a_live_1' });
                } catch (_) {}
              } else {
                mountRow('u_live_2', 'user', text);
                mountRow('a_live_2', 'assistant', '同一旁聊连续第二问正常完成。');
                try {
                  window.webkit.messageHandlers.offlineEvent.postMessage({ type: 'live_rows_mounted', tailId: 'a_live_2' });
                } catch (_) {}
              }
            });
          });
        })();
      </script>
    </body>
    </html>
    """#

    liveDedicatedView.webView.loadHTMLString(liveProtocolHtml, baseURL: URL(string: "https://muse.ai/thread/main_1")!)
    for _ in 0..<200 {
      if liveDedicatedView.ready,
         !liveDedicatedView.webView.isLoading,
         liveController.sessionSourceForTesting(accountId: account.id, webView: liveDedicatedView.webView) != nil {
        break
      }
      try await Task.sleep(nanoseconds: 25_000_000)
    }
    precondition(
      liveDedicatedView.ready && liveController.sessionSourceForTesting(accountId: account.id, webView: liveDedicatedView.webView) != nil,
      "Live protocol group view failed to bind GroupSessionObserver"
    )

    func evalLiveInt(_ expr: String) async throws -> Int {
      if let n = try await liveDedicatedView.webView.evaluateJavaScript(expr) as? Int { return n }
      if let num = try await liveDedicatedView.webView.evaluateJavaScript(expr) as? NSNumber { return num.intValue }
      return -1
    }

    // 3A: Bare pushState without server creation receipt MUST fail closed (0 binds, 0 fills, 0 inputs, 0 sends):
    _ = try await liveDedicatedView.webView.evaluateJavaScript(
      "window.__testResetLiveTurn(\(jsQuoted("无服务端回执不应发出")), 'none', 1); true"
    )
    prepareIndependentQuestionTurn(
      on: liveController,
      groupId: liveGroup.id,
      userRowId: "u_local_live_3a",
      prompt: "无服务端回执不应发出",
      assistantMessage: GroupChatMessage(
        id: "m_live_3a_blocked",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_001_010,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )
    let reply3A = await liveController.runOfflineSingleMemberTurnForTesting(
      groupId: liveGroup.id,
      member: eligibleMember,
      msgId: "m_live_3a_blocked",
      rawContent: "无服务端回执不应发出"
    )
    let clicks3A = try await evalLiveInt("window.__testNewChatClicks")
    let fills3A = try await evalLiveInt("window.__testComposerFills")
    let inputs3A = try await evalLiveInt("window.__testRawInputEvents")
    let sends3A = try await evalLiveInt("window.__testSendClicks")
    let bindings3A = liveController.currentStoreForTesting.groupChats
      .first(where: { $0.id == liveGroup.id })?.threadBindings ?? []
    precondition(
      reply3A == nil && clicks3A == 1 && bindings3A.isEmpty && fills3A == 0 && inputs3A == 0 && sends3A == 0,
      "Expected bare pushState without server creation receipt to fail closed (1 click, 0 binds/fills/inputs/sends), got reply=\(String(describing: reply3A)), clicks=\(clicks3A), bindings=\(bindings3A.count), fills=\(fills3A), inputs=\(inputs3A), sends=\(sends3A)"
    )
    print("PASS production siteEvidenceProvider: bare pushState without server creation receipt failed closed (clicks=1, binds=0, fills=0, inputs=0, sends=0)")

    // 3B: Same document after retiring 3A's unconfirmed createAction -> real fetch/SSE protocol correlation (Turn 1, attemptSeq == 0):
    liveBridge.onEvent = { body in
      if (body["type"] as? String) == "live_rows_mounted",
         let expectedTail = body["tailId"] as? String {
        Task { @MainActor in
          for _ in 0..<200 {
            let tail = liveController.ledgerSnapshotForTesting.threads
              .first(where: { $0.threadId == "side_live_real" })?.confirmedBoundary?.tailId
            if tail == expectedTail { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
          }
          _ = try? await liveDedicatedView.webView.evaluateJavaScript("window.__testAdvanceClock(25000); true")
        }
      }
    }
    _ = try await liveDedicatedView.webView.evaluateJavaScript(
      "history.pushState({}, '', '/thread/main_1'); window.__testResetLiveTurn(\(jsQuoted("官网协议端到端核验")), 'official', 1); true"
    )
    prepareIndependentQuestionTurn(
      on: liveController,
      groupId: liveGroup.id,
      userRowId: "u_local_live_3b",
      prompt: "官网协议端到端核验",
      assistantMessage: GroupChatMessage(
        id: "m_live_3b_ok",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_001_020,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )
    let reply3B = await liveController.runOfflineSingleMemberTurnForTesting(
      groupId: liveGroup.id,
      member: eligibleMember,
      msgId: "m_live_3b_ok",
      rawContent: "官网协议端到端核验"
    )
    let clicks3B = try await evalLiveInt("window.__testNewChatClicks")
    let fills3B = try await evalLiveInt("window.__testComposerFills")
    let inputs3B = try await evalLiveInt("window.__testRawInputEvents")
    let sends3B = try await evalLiveInt("window.__testSendClicks")
    let boundUrl3B = liveController.currentStoreForTesting.groupChats
      .first(where: { $0.id == liveGroup.id })?.threadBindings.first?.threadUrl ?? ""
    let boundary3B = liveController.ledgerSnapshotForTesting.threads
      .first(where: { $0.threadId == "side_live_real" })?.confirmedBoundary
    precondition(
      reply3B == "官网协议端到端证据闭环成功。" &&
        clicks3B == 1 && fills3B == 1 && sends3B == 1 && inputs3B > 0 &&
        boundUrl3B == "https://muse.ai/thread/side_live_real" &&
        boundary3B?.userId == "u_live_1" && boundary3B?.assistantIds == ["a_live_1"],
      "Expected production siteEvidenceProvider end-to-end SSE correlation to succeed cleanly, got reply=\(String(describing: reply3B)), clicks=\(clicks3B), fills=\(fills3B), sends=\(sends3B), boundUrl=\(boundUrl3B), boundary=\(String(describing: boundary3B))"
    )
    print("PASS production siteEvidenceProvider: end-to-end fetch/SSE creation & Turn 1 submission correlation succeeded without MockSiteEvidenceBook (clicks=1, fills=1, sends=1, data-message-author-role supported)")

    // 3C: Consecutive Turn 2 on the SAME bound side-chat (`side_live_real`) with first attempt (`attemptSeq == 0`),
    //     zero cache clear, and SSE history `[u_live_1, a_live_1, u_live_2]` -> must NOT conflict with Turn 1's
    //     cached `attemptSeq == 0` record and must complete cleanly (clicks=0, fills=1, sends=1):
    _ = try await liveDedicatedView.webView.evaluateJavaScript(
      "window.__testResetLiveTurn(\(jsQuoted("同一旁聊连续第二问")), 'official', 2); true"
    )
    prepareIndependentQuestionTurn(
      on: liveController,
      groupId: liveGroup.id,
      userRowId: "u_local_live_3c",
      prompt: "同一旁聊连续第二问",
      assistantMessage: GroupChatMessage(
        id: "m_live_3c_turn2",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_001_030,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )
    let reply3C = await liveController.runOfflineSingleMemberTurnForTesting(
      groupId: liveGroup.id,
      member: eligibleMember,
      msgId: "m_live_3c_turn2",
      rawContent: "同一旁聊连续第二问"
    )
    let clicks3C = try await evalLiveInt("window.__testNewChatClicks")
    let fills3C = try await evalLiveInt("window.__testComposerFills")
    let inputs3C = try await evalLiveInt("window.__testRawInputEvents")
    let sends3C = try await evalLiveInt("window.__testSendClicks")
    let boundary3C = liveController.ledgerSnapshotForTesting.threads
      .first(where: { $0.threadId == "side_live_real" })?.confirmedBoundary
    precondition(
      reply3C == "同一旁聊连续第二问正常完成。" &&
        clicks3C == 0 && fills3C == 1 && sends3C == 1 && inputs3C > 0 &&
        boundary3C?.userId == "u_live_2" && boundary3C?.assistantIds == ["a_live_2"],
      "Expected consecutive Turn 2 on same side-chat with attemptSeq 0 to complete cleanly without conflicting with Turn 1, got reply=\(String(describing: reply3C)), clicks=\(clicks3C), fills=\(fills3C), sends=\(sends3C), boundary=\(String(describing: boundary3C))"
    )
    print("PASS production siteEvidenceProvider: consecutive Turn 2 on same side-chat (attemptSeq=0, cached Turn 1 preserved) completed cleanly (clicks=0, fills=1, sends=1)")

    // 4. Review #6569963783 end-to-end WKWebView stop verification (tail_row, proven composer, unscoped composer,
    //    dual candidates, reusable one-time stop request, 6 invalidations, repeated stop, & 本地已停、远端未确认):
    let stopController = AppController(userDataDir: tempRoot.appendingPathComponent("stop-protocol-store", isDirectory: true))
    stopController.groupWakeSettleDelayNs = 10_000_000
    stopController.groupSendRetryDelayNs = 20_000_000
    stopController.groupPollIntervalNs = 25_000_000
    stopController.groupCreatePollIntervalNs = 20_000_000
    stopController.pocStopModeOverrideForTesting = .currentTurn

    let stopFetchStubJs = #"""
    (() => {
      window.__openStopStreams = [];
      window.fetch = async (input, init) => {
        const rawUrl = typeof input === 'string' ? input : ((input && input.url) || '');
        const u = new URL(rawUrl || '/', location.href);
        const method = String((init && init.method) || (input && input.method) || 'GET').toUpperCase();
        if (method === 'POST' && u.pathname === '/api/conversations') {
          return new Response(JSON.stringify({ id: 'side_stop_real', messages: [] }), {
            status: 201,
            headers: { 'Content-Type': 'application/json' }
          });
        }
        if (method === 'POST' && u.pathname === '/api/chat') {
          const enc = new TextEncoder();
          const turnNum = Number(window.__stopTurnNum || 1);
          const uid = 'u_s4_' + turnNum;
          const aid = 'a_s4_' + turnNum + '_1';
          const priorHistory = Array.isArray(window.__canonicalHistoryMeta) ? window.__canonicalHistoryMeta.slice() : [];
          const stream = new ReadableStream({
            start(ctrl) {
              const msgs = priorHistory.concat([{ id: uid, role: 'user' }]);
              ctrl.enqueue(enc.encode('data: ' + JSON.stringify({ thread_id: 'side_stop_real', messages: msgs }) + '\n\n'));
              ctrl.enqueue(enc.encode('data: ' + JSON.stringify({ type: 'content_block_delta', assistant_message_id: aid, delta: 'streaming' }) + '\n\n'));
              if (window.__autoCloseCurrentStream) {
                ctrl.close();
              } else {
                window.__openStopStreams.push(ctrl);
              }
            }
          });
          return new Response(stream, {
            status: 200,
            headers: { 'Content-Type': 'text/event-stream' }
          });
        }
        return new Response('{}', { status: 404, headers: { 'Content-Type': 'application/json' } });
      };
    })();
    """#

    let stopGroup = GroupChatRecord(
      id: "g_stop_wk",
      name: "WKWebView Stop Verification Group",
      members: [memberKey],
      createdAtMs: 1_700_000_002_000,
      messages: [],
      sharedContext: "",
      sharedSkills: [],
      memberRoles: [],
      workflowMode: "parallel",
      maxRelayHops: 2,
      threadBindings: []
    )
    let stopDedicatedView = WarmMuseView(
      accountId: account.id,
      account: account,
      frame: viewFrame,
      controller: stopController,
      role: .group,
      websiteDataStoreOverride: .nonPersistent(),
      preInitUserScriptForTesting: stopFetchStubJs
    )
    hostWindow.contentView?.addSubview(stopDedicatedView.webView)

    let stopBridge = OfflineEventBridge()
    stopDedicatedView.webView.configuration.userContentController.add(stopBridge, name: "offlineEvent")
    defer { stopDedicatedView.webView.configuration.userContentController.removeScriptMessageHandler(forName: "offlineEvent") }

    stopController.configureOfflineTestEnvironment(
      account: account,
      group: stopGroup,
      dedicatedView: stopDedicatedView
    )

    let stopVerificationHtml = #"""
    <!doctype html>
    <html>
    <head>
      <meta charset="utf-8">
      <title>Stop Verification Harness</title>
      <style>
        body { margin: 0; padding: 16px; font-family: sans-serif; width: 1040px; min-height: 800px; }
        header { height: 48px; margin-bottom: 12px; }
        #new-chat { width: 160px; height: 36px; display: inline-block; }
        main { width: 1000px; min-height: 700px; display: block; }
        #feed { width: 960px; min-height: 520px; display: block; padding: 8px; }
        article { width: 900px; min-height: 44px; margin: 8px 0; padding: 8px; display: block; }
        form { width: 960px; height: 96px; display: block; margin-top: 12px; }
        #composer { width: 760px; height: 64px; display: inline-block; }
        #send { width: 88px; height: 44px; display: inline-block; }
        .stop-btn { width: 38px; height: 38px; display: inline-block; margin-left: 6px; }
      </style>
    </head>
    <body>
      <header>
        <button id="new-chat" type="button" aria-label="建立副聊天室">+ 副聊天室</button>
      </header>
      <main role="main">
        <div id="feed" data-testid="message-list"></div>
        <form id="composer-form" onsubmit="return false;">
          <textarea id="composer" placeholder="Message Muse"></textarea>
          <button id="send" type="button" aria-label="Send">Send</button>
        </form>
      </main>
      <script>
        (() => {
          let clockOffsetMs = 0;
          const origNow = Date.now.bind(Date);
          Date.now = () => origNow() + clockOffsetMs;
          window.__testAdvanceClock = (ms) => { clockOffsetMs += Number(ms || 0); };

          const origQsa = Document.prototype.querySelectorAll;
          window.__testBusyDelayNextQueryMs = 0;
          Document.prototype.querySelectorAll = function(...args) {
            if (window.__testBusyDelayNextQueryMs > 0) {
              const delayMs = Number(window.__testBusyDelayNextQueryMs || 0);
              window.__testBusyDelayNextQueryMs = 0;
              const deadline = origNow() + delayMs;
              while (origNow() < deadline) {}
            }
            return origQsa.apply(this, args);
          };

          const feed = document.getElementById('feed');
          const form = document.getElementById('composer-form');
          const newBtn = document.getElementById('new-chat');
          const composer = document.getElementById('composer');
          const sendBtn = document.getElementById('send');

          window.__canonicalHistoryRows = [];
          window.__canonicalHistoryMeta = [];
          window.__testStopClicks = 0;
          window.__stopCaseMode = 'composer_proven';
          window.__stopTurnNum = 1;
          window.__autoCloseCurrentStream = false;

          const makeStopBtn = (cls) => {
            const b = document.createElement('button');
            b.type = 'button';
            b.className = 'stop-btn ' + (cls || '');
            b.setAttribute('aria-label', '停止生成');
            b.addEventListener('click', () => {
              window.__testStopClicks += 1;
            });
            return b;
          };

          const createRowEl = (id, role, text, withTailStop) => {
            const art = document.createElement('article');
            art.setAttribute('data-message-id', id);
            art.setAttribute('data-message-author-role', role);
            if (role === 'user') {
              const p = document.createElement('p');
              p.textContent = text;
              art.appendChild(p);
            } else {
              const d = document.createElement('div');
              d.className = 'prose';
              d.textContent = text;
              art.appendChild(d);
              if (withTailStop) {
                art.appendChild(makeStopBtn('tail-stop'));
              }
            }
            return art;
          };

          window.__testPrepareStopTurn = (mode, turnNum, autoCloseStream) => {
            while (window.__openStopStreams && window.__openStopStreams.length > 0) {
              try { window.__openStopStreams.pop().close(); } catch (_) {}
            }
            for (const b of Array.from(document.querySelectorAll('.stop-btn'))) {
              b.remove();
            }
            sendBtn.style.display = 'inline-block';
            sendBtn.disabled = false;
            composer.value = '';
            feed.innerHTML = '';
            for (const row of window.__canonicalHistoryRows) {
              feed.appendChild(createRowEl(row.id, row.role, row.text, false));
            }
            window.__canonicalHistoryMeta = window.__canonicalHistoryRows.map((r) => ({ id: r.id, role: r.role }));
            window.__testStopClicks = 0;
            window.__stopCaseMode = String(mode || 'composer_proven');
            window.__stopTurnNum = Number(turnNum || 1);
            window.__autoCloseCurrentStream = Boolean(autoCloseStream);
          };

          window.__testCommitTurnToCanonical = (rows) => {
            for (const r of rows) {
              if (!window.__canonicalHistoryRows.some((x) => x.id === r.id)) {
                window.__canonicalHistoryRows.push(r);
              }
            }
          };

          window.__testAppendSecondSegment = (turnNum) => {
            const aid2 = 'a_s4_' + Number(turnNum) + '_2';
            feed.appendChild(createRowEl(aid2, 'assistant', '第 2 段继续输出中', false));
          };

          window.__testTriggerInvalidation = (kind, turnNum) => {
            const uid = 'u_s4_' + Number(turnNum);
            const aid1 = 'a_s4_' + Number(turnNum) + '_1';
            if (kind === 'route_departed') {
              history.pushState({}, '', '/thread/other_chat');
              history.pushState({}, '', '/thread/side_stop_real');
              return;
            }
            if (kind === 'regenerated') {
              const oldArt = feed.querySelector('[data-message-id="' + aid1 + '"]');
              const freshArt = createRowEl(aid1, 'assistant', '同 ID 重新生成的新节点', false);
              if (oldArt && oldArt.parentElement === feed) {
                feed.replaceChild(freshArt, oldArt);
              }
              return;
            }
            if (kind === 'busy_idle_busy_idle') {
              const curStop = form.querySelector('.stop-btn');
              if (curStop) curStop.style.display = 'none';
              sendBtn.style.display = 'inline-block';
              return;
            }
            if (kind === 'busy_idle_busy_rebusy') {
              const curStop = form.querySelector('.stop-btn');
              sendBtn.style.display = 'none';
              if (curStop) curStop.style.display = 'inline-block';
              return;
            }
            if (kind === 'missing_segment') {
              const seg1 = feed.querySelector('[data-message-id="' + aid1 + '"]');
              if (seg1) seg1.remove();
              return;
            }
            if (kind === 'control_replaced') {
              const oldStop = form.querySelector('.stop-btn');
              const replacement = makeStopBtn('comp-stop-replaced');
              form.appendChild(replacement);
              if (oldStop) oldStop.remove();
              return;
            }
            if (kind === 'next_user_turn') {
              feed.appendChild(createRowEl(uid + '_next_user', 'user', '插入的下一轮提问', false));
              return;
            }
          };

          newBtn.addEventListener('click', () => {
            window.fetch('/api/conversations', {
              method: 'POST',
              headers: { 'Content-Type': 'application/json' },
              body: '{}'
            }).then(() => {
              history.pushState({}, '', '/thread/side_stop_real');
            });
          });

          sendBtn.addEventListener('click', () => {
            const text = composer.value || '';
            composer.value = '';
            const mode = window.__stopCaseMode;
            const turnNum = window.__stopTurnNum;
            if (mode === 'composer_proven') {
              sendBtn.style.display = 'none';
              form.appendChild(makeStopBtn('comp-stop'));
            } else if (mode === 'composer_unscoped') {
              // Keep Send button visible & usable while mounting composer stop button (no causal transition!):
              form.appendChild(makeStopBtn('comp-stop-unscoped'));
            } else if (mode === 'dual_tail_and_composer') {
              sendBtn.style.display = 'none';
              form.appendChild(makeStopBtn('comp-stop-dual'));
            } else if (mode === 'dual_two_composer') {
              sendBtn.style.display = 'none';
              form.appendChild(makeStopBtn('comp-stop-1'));
              form.appendChild(makeStopBtn('comp-stop-2'));
            }
            const withTailStop = (mode === 'tail_proven' || mode === 'dual_tail_and_composer');
            window.fetch('/api/chat', {
              method: 'POST',
              headers: { 'Content-Type': 'application/json' },
              body: JSON.stringify({ thread_id: 'side_stop_real' })
            }).then(() => {
              const uid = 'u_s4_' + turnNum;
              const aid1 = 'a_s4_' + turnNum + '_1';
              feed.appendChild(createRowEl(uid, 'user', text, false));
              feed.appendChild(createRowEl(aid1, 'assistant', '本轮第 1 段回复生成中', withTailStop));
            });
          });
        })();
      </script>
    </body>
    </html>
    """#

    stopDedicatedView.webView.loadHTMLString(stopVerificationHtml, baseURL: URL(string: "https://muse.ai/thread/main_stop_base")!)
    for _ in 0..<200 {
      if stopDedicatedView.ready,
         !stopDedicatedView.webView.isLoading,
         stopController.sessionSourceForTesting(accountId: account.id, webView: stopDedicatedView.webView) != nil {
        break
      }
      try await Task.sleep(nanoseconds: 25_000_000)
    }
    precondition(
      stopDedicatedView.ready && stopController.sessionSourceForTesting(accountId: account.id, webView: stopDedicatedView.webView) != nil,
      "Stop verification WKWebView failed to initialize"
    )

    func evalStopInt(_ expr: String) async throws -> Int {
      if let n = try await stopDedicatedView.webView.evaluateJavaScript(expr) as? Int { return n }
      if let num = try await stopDedicatedView.webView.evaluateJavaScript(expr) as? NSNumber { return num.intValue }
      return -1
    }

    func waitForStopRequest(msgId: String, expectedChain: [String]) async throws -> GroupSession.TargetedStopSnapshot {
      for _ in 0..<240 {
        if let snap = stopController.activeTargetedStopRequestForTesting(messageId: msgId),
           snap.assistantIds == expectedChain {
          return snap
        }
        try await Task.sleep(nanoseconds: 15_000_000)
      }
      preconditionFailure("Timed out waiting for TargetedStopSnapshot on \(msgId) with chain \(expectedChain)")
    }

    func waitForMessageError(msgId: String, containing substring: String) async throws -> GroupChatMessage {
      for _ in 0..<200 {
        if let msg = stopController.currentStoreForTesting.groupChats
          .first(where: { $0.id == stopGroup.id })?.messages
          .first(where: { $0.id == msgId }),
           let err = msg.error,
           err.contains(substring) {
          return msg
        }
        try await Task.sleep(nanoseconds: 15_000_000)
      }
      let cur = stopController.currentStoreForTesting.groupChats
        .first(where: { $0.id == stopGroup.id })?.messages
        .first(where: { $0.id == msgId })
      preconditionFailure("Timed out waiting for message \(msgId) error containing '\(substring)'; current=\(String(describing: cur))")
    }

    // 4.0: Real `WKScriptMessage` numeric vs CFBoolean bridging regression (Review #6570844391 Item 1 & Note):
    var wkScriptSamples: [String: Any]? = nil
    stopBridge.onEvent = { payload in
      if (payload["type"] as? String) == "wk_strict_int_samples" {
        wkScriptSamples = payload
      }
    }
    _ = try await stopDedicatedView.webView.evaluateJavaScript("""
      window.webkit.messageHandlers.offlineEvent.postMessage({
        type: 'wk_strict_int_samples',
        zero: 0,
        one: 1,
        two: 2,
        boolTrue: true,
        boolFalse: false,
        frac: 1.5,
        strOne: '1',
        nullVal: null
      });
      true
    """)
    for _ in 0..<100 {
      if wkScriptSamples != nil { break }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    guard let wkSamples = wkScriptSamples else {
      preconditionFailure("Did not receive real WKScriptMessage numeric sample payload")
    }
    precondition(
      GroupSession.LiveSiteEvidenceBook.strictInt(wkSamples["zero"]) == 0 &&
        GroupSession.LiveSiteEvidenceBook.strictInt(wkSamples["one"]) == 1 &&
        GroupSession.LiveSiteEvidenceBook.strictInt(wkSamples["two"]) == 2 &&
        GroupSession.LiveSiteEvidenceBook.strictInt(wkSamples["boolTrue"]) == nil &&
        GroupSession.LiveSiteEvidenceBook.strictInt(wkSamples["boolFalse"]) == nil &&
        GroupSession.LiveSiteEvidenceBook.strictInt(wkSamples["frac"]) == nil &&
        GroupSession.LiveSiteEvidenceBook.strictInt(wkSamples["strOne"]) == nil &&
        GroupSession.LiveSiteEvidenceBook.strictInt(wkSamples["nullVal"]) == nil,
      "Expected real WKScriptMessage values 0/1/2 to pass strictInt and true/false/1.5/string/null to be rejected, got \(wkSamples)"
    )
    let wkSampleBook = GroupSession.LiveSiteEvidenceBook()
    guard let stopViewSrc = stopController.sessionSourceForTesting(accountId: account.id, webView: stopDedicatedView.webView) else {
      preconditionFailure("Missing stopViewSrc for WKScriptMessage ingestPageMessage check")
    }
    precondition(
      wkSampleBook.ingestPageMessage(
        [
          "kind": "creation_verified",
          "accountId": account.id,
          "groupId": "g_wk_num",
          "topicEpoch": wkSamples["zero"] as Any,
          "sessionGen": wkSamples["zero"] as Any,
          "documentBinding": stopViewSrc.document.uuidString,
          "createActionId": "act_wk_0",
          "targetKind": "direct_formal",
          "formalThreadId": "side_wk_0"
        ],
        accountId: account.id,
        currentGeneration: 0,
        verifiedSource: stopViewSrc,
        expectedDocumentBinding: stopViewSrc.document.uuidString
      ),
      "Expected ingestPageMessage to accept real WKScriptMessage numeric 0 fields"
    )
    for badKey in ["boolTrue", "boolFalse", "frac", "strOne", "nullVal"] {
      let acceptedBad = wkSampleBook.ingestPageMessage(
        [
          "kind": "creation_verified",
          "accountId": account.id,
          "groupId": "g_wk_num",
          "topicEpoch": wkSamples[badKey] as Any,
          "sessionGen": wkSamples["zero"] as Any,
          "documentBinding": stopViewSrc.document.uuidString,
          "createActionId": "act_wk_bad_\(badKey)",
          "targetKind": "direct_formal",
          "formalThreadId": "side_wk_bad_\(badKey)"
        ],
        accountId: account.id,
        currentGeneration: 0,
        verifiedSource: stopViewSrc,
        expectedDocumentBinding: stopViewSrc.document.uuidString
      )
      precondition(!acceptedBad, "Expected ingestPageMessage to reject real WKScriptMessage field '\(badKey)'")
    }
    let crossTopicWk = wkSampleBook.ingestPageMessage(
      [
        "kind": "submission_verified",
        "accountId": account.id,
        "groupId": "g_wk_num",
        "topicEpoch": wkSamples["one"] as Any,
        "sessionGen": wkSamples["zero"] as Any,
        "attemptSeq": wkSamples["two"] as Any,
        "documentBinding": stopViewSrc.document.uuidString,
        "jobId": "job_wk_cross_topic",
        "formalThreadId": "side_wk_0",
        "userId": "u_wk_cross"
      ],
      accountId: account.id,
      currentGeneration: 0,
      verifiedSource: stopViewSrc,
      expectedDocumentBinding: stopViewSrc.document.uuidString
    )
    precondition(!crossTopicWk, "Expected cross-topic submission to side_wk_0 under topicEpoch=1 to be rejected")
    let okSubWk = wkSampleBook.ingestPageMessage(
      [
        "kind": "submission_verified",
        "accountId": account.id,
        "groupId": "g_wk_num",
        "topicEpoch": wkSamples["one"] as Any,
        "sessionGen": wkSamples["zero"] as Any,
        "attemptSeq": wkSamples["two"] as Any,
        "documentBinding": stopViewSrc.document.uuidString,
        "jobId": "job_wk_1",
        "formalThreadId": "side_wk_1",
        "userId": "u_wk_1"
      ],
      accountId: account.id,
      currentGeneration: 0,
      verifiedSource: stopViewSrc,
      expectedDocumentBinding: stopViewSrc.document.uuidString
    )
    precondition(okSubWk, "Expected real WKScriptMessage numeric 1/0/2 submission to side_wk_1 to succeed")
    print("PASS WKWebView 4.0: real WKScriptMessage values 0/1/2 accepted (with cross-topic conflict guard verified) and true/false/1.5/string/null rejected")

    let expectedClickedWording = "已停止本地采集；已触发本轮停止控件（current_turn），服务端是否中断仍待刷新确认"

    // 4A (Scheduling Point 1 — post-confirmation writeback): Proven composer stop (`Send -> 停止生成` in `<form>`),
    //     multi-segment `[a1] -> [a1, a2]` reusing `requestId`, immediate double-click before receipt + post-receipt repeat stop:
    _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testPrepareStopTurn('composer_proven', 1, false); true")
    prepareIndependentQuestionTurn(
      on: stopController,
      groupId: stopGroup.id,
      userRowId: "u_local_s4_1",
      prompt: "验证输入栏因果停止第 1 轮",
      assistantMessage: GroupChatMessage(
        id: "m_s4_composer_ok",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_002_010,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )
    let task4A = Task { @MainActor in
      await stopController.runOfflineSingleMemberTurnForTesting(
        groupId: stopGroup.id,
        member: eligibleMember,
        msgId: "m_s4_composer_ok",
        rawContent: "验证输入栏因果停止第 1 轮"
      )
    }
    let snap4A1 = try await waitForStopRequest(msgId: "m_s4_composer_ok", expectedChain: ["a_s4_1_1"])
    precondition(snap4A1.allowComposerStop, "Expected allowComposerStop == true on proven composer transition")
    _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testAppendSecondSegment(1); true")
    let snap4A2 = try await waitForStopRequest(msgId: "m_s4_composer_ok", expectedChain: ["a_s4_1_1", "a_s4_1_2"])
    precondition(
      snap4A2.requestId == snap4A1.requestId && snap4A2.allowComposerStop,
      "Expected reusable one-time stop requestId to stay identical across [a1] -> [a1, a2]"
    )
    // Immediate double-click before first stop receipt returns ("首个回执返回之前连续点两次"):
    _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
    _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
    _ = await task4A.value
    let msg4A = try await waitForMessageError(msgId: "m_s4_composer_ok", containing: "已触发本轮停止控件（current_turn）")
    let clicks4A = try await evalStopInt("window.__testStopClicks")
    precondition(
      stopController.currentNoticeForTesting == expectedClickedWording,
      "Expected immediate double-click before receipt to preserve receipt notice, got \(String(describing: stopController.currentNoticeForTesting))"
    )
    // Post-receipt repeat stop ("回执后再点"): MUST NOT click again AND MUST NOT overwrite notice!
    _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
    try await Task.sleep(nanoseconds: 40_000_000)
    let clicks4AAfterRepeat = try await evalStopInt("window.__testStopClicks")
    precondition(
      clicks4A == 1 && clicks4AAfterRepeat == 1 &&
        msg4A.status == "stopped" &&
        msg4A.error == expectedClickedWording &&
        stopController.currentNoticeForTesting == expectedClickedWording,
      "Expected proven composer stop to click once and preserve unconfirmed remote wording across double-click & repeat stop, got clicks=\(clicks4A)->\(clicks4AAfterRepeat), notice=\(String(describing: stopController.currentNoticeForTesting)), msg=\(msg4A)"
    )
    _ = try await stopDedicatedView.webView.evaluateJavaScript("""
      window.__testCommitTurnToCanonical([
        { id: 'u_s4_1', role: 'user', text: '验证输入栏因果停止第 1 轮' },
        { id: 'a_s4_1_1', role: 'assistant', text: '本轮第 1 段回复生成中' },
        { id: 'a_s4_1_2', role: 'assistant', text: '第 2 段继续输出中' }
      ]); true
    """)
    print("PASS WKWebView 4A: proven composer stop reused single requestId across [a1, a2], clicked once, and preserved accurate notice across immediate double-click & post-receipt repeat stop")

    // 4B: Tail-row stop (`末行`) -> 1 click, preserves `本地已停、远端未确认`, immediate double-click + repeated stop 0 extra clicks:
    _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testPrepareStopTurn('tail_proven', 2, false); true")
    prepareIndependentQuestionTurn(
      on: stopController,
      groupId: stopGroup.id,
      userRowId: "u_local_s4_2",
      prompt: "验证末行停止第 2 轮",
      assistantMessage: GroupChatMessage(
        id: "m_s4_tail_ok",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_002_020,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )
    let task4B = Task { @MainActor in
      await stopController.runOfflineSingleMemberTurnForTesting(
        groupId: stopGroup.id,
        member: eligibleMember,
        msgId: "m_s4_tail_ok",
        rawContent: "验证末行停止第 2 轮"
      )
    }
    let snap4B = try await waitForStopRequest(msgId: "m_s4_tail_ok", expectedChain: ["a_s4_2_1"])
    precondition(!snap4B.allowComposerStop, "Tail-row stop turn without composer transition must keep allowComposerStop == false")
    _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
    _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
    _ = await task4B.value
    let msg4B = try await waitForMessageError(msgId: "m_s4_tail_ok", containing: "已触发本轮停止控件（current_turn）")
    _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
    try await Task.sleep(nanoseconds: 40_000_000)
    let clicks4B = try await evalStopInt("window.__testStopClicks")
    precondition(
      clicks4B == 1 &&
        msg4B.status == "stopped" &&
        msg4B.error == expectedClickedWording &&
        stopController.currentNoticeForTesting == expectedClickedWording,
      "Expected tail-row stop to click once and preserve unconfirmed remote wording, got clicks=\(clicks4B), notice=\(String(describing: stopController.currentNoticeForTesting)), msg=\(msg4B)"
    )
    _ = try await stopDedicatedView.webView.evaluateJavaScript("""
      window.__testCommitTurnToCanonical([
        { id: 'u_s4_2', role: 'user', text: '验证末行停止第 2 轮' },
        { id: 'a_s4_2_1', role: 'assistant', text: '本轮第 1 段回复生成中' }
      ]); true
    """)
    print("PASS WKWebView 4B: tail-row stop clicked once and preserved single-round notice across double-click & post-receipt repeat stop")

    // 4C & 4D: Unattributed composer (`target=unscoped`, 0 clicks) & Dual candidates (`target=ambiguous`, 0 clicks):
    let negativeCases: [(mode: String, turnNum: Int, expectedTarget: String)] = [
      ("composer_unscoped", 3, "unscoped"),
      ("dual_tail_and_composer", 4, "ambiguous"),
      ("dual_two_composer", 5, "ambiguous")
    ]
    for item in negativeCases {
      let mid = "m_s4_neg_\(item.turnNum)"
      let prompt = "负向分类验证_\(item.mode)"
      _ = try await stopDedicatedView.webView.evaluateJavaScript(
        "window.__testPrepareStopTurn(\(jsQuoted(item.mode)), \(item.turnNum), false); true"
      )
      prepareIndependentQuestionTurn(
        on: stopController,
        groupId: stopGroup.id,
        userRowId: "u_local_s4_neg_\(item.turnNum)",
        prompt: prompt,
        assistantMessage: GroupChatMessage(
          id: mid,
          role: "assistant",
          sender: memberKey,
          senderName: account.alias,
          content: "",
          createdAtMs: 1_700_000_002_000 + Int64(item.turnNum * 10),
          status: "queued",
          targets: [memberKey],
          error: nil,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      let tNeg = Task { @MainActor in
        await stopController.runOfflineSingleMemberTurnForTesting(
          groupId: stopGroup.id,
          member: eligibleMember,
          msgId: mid,
          rawContent: prompt
        )
      }
      _ = try await waitForStopRequest(msgId: mid, expectedChain: ["a_s4_\(item.turnNum)_1"])
      _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
      _ = await tNeg.value
      let msgNeg = try await waitForMessageError(msgId: mid, containing: "target=\(item.expectedTarget)")
      let clicksNeg = try await evalStopInt("window.__testStopClicks")
      let expectedUnclickedNeg = "已停止本地采集；未触发停止控件（target=\(item.expectedTarget)），远端旁聊可能仍在生成"
      precondition(
        clicksNeg == 0 &&
          msgNeg.error == expectedUnclickedNeg &&
          stopController.currentNoticeForTesting == expectedUnclickedNeg,
        "Expected \(item.mode) to execute 0 clicks with target=\(item.expectedTarget), got clicks=\(clicksNeg), notice=\(String(describing: stopController.currentNoticeForTesting)), msg=\(msgNeg)"
      )
      _ = try await stopDedicatedView.webView.evaluateJavaScript("""
        window.__testCommitTurnToCanonical([
          { id: 'u_s4_\(item.turnNum)', role: 'user', text: \(jsQuoted(prompt)) },
          { id: 'a_s4_\(item.turnNum)_1', role: 'assistant', text: '本轮第 1 段回复生成中' }
        ]); true
      """)
    }
    print("PASS WKWebView 4C & 4D: unattributed composer (target=unscoped) and dual candidates (target=ambiguous) executed 0 clicks")

    // 4E: All 6 invalidations (`换页再返回`, `同问重新生成`, `忙→闲→忙`, `历史缺段`, `控件替换`, `出现下一问`) -> ALL 0 clicks!
    let invalidationKinds = [
      "route_departed",
      "regenerated",
      "busy_idle_busy",
      "missing_segment",
      "control_replaced",
      "next_user_turn"
    ]
    for (offset, invKind) in invalidationKinds.enumerated() {
      let turnNum = 6 + offset
      let mid = "m_s4_inv_\(invKind)"
      let prompt = "失效验证_\(invKind)"
      _ = try await stopDedicatedView.webView.evaluateJavaScript(
        "window.__testPrepareStopTurn('composer_proven', \(turnNum), false); true"
      )
      prepareIndependentQuestionTurn(
        on: stopController,
        groupId: stopGroup.id,
        userRowId: "u_local_s4_inv_\(invKind)",
        prompt: prompt,
        assistantMessage: GroupChatMessage(
          id: mid,
          role: "assistant",
          sender: memberKey,
          senderName: account.alias,
          content: "",
          createdAtMs: 1_700_000_002_100 + Int64(offset * 10),
          status: "queued",
          targets: [memberKey],
          error: nil,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      let tInv = Task { @MainActor in
        await stopController.runOfflineSingleMemberTurnForTesting(
          groupId: stopGroup.id,
          member: eligibleMember,
          msgId: mid,
          rawContent: prompt
        )
      }
      _ = try await waitForStopRequest(msgId: mid, expectedChain: ["a_s4_\(turnNum)_1"])
      if invKind == "missing_segment" {
        _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testAppendSecondSegment(\(turnNum)); true")
        _ = try await waitForStopRequest(msgId: mid, expectedChain: ["a_s4_\(turnNum)_1", "a_s4_\(turnNum)_2"])
      }
      if invKind == "busy_idle_busy" {
        _ = try await stopDedicatedView.webView.evaluateJavaScript(
          "window.__testTriggerInvalidation('busy_idle_busy_idle', \(turnNum)); true"
        )
        _ = try await stopDedicatedView.webView.evaluateJavaScript(
          "window.__testTriggerInvalidation('busy_idle_busy_rebusy', \(turnNum)); true"
        )
      } else {
        _ = try await stopDedicatedView.webView.evaluateJavaScript(
          "window.__testTriggerInvalidation(\(jsQuoted(invKind)), \(turnNum)); true"
        )
      }
      _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
      _ = await tInv.value
      try await Task.sleep(nanoseconds: 40_000_000)
      let clicksInv = try await evalStopInt("window.__testStopClicks")
      precondition(clicksInv == 0, "Expected invalidation '\(invKind)' to execute 0 stop clicks, got \(clicksInv)")
      if invKind == "missing_segment" {
        _ = try await stopDedicatedView.webView.evaluateJavaScript("""
          window.__testCommitTurnToCanonical([
            { id: 'u_s4_\(turnNum)', role: 'user', text: \(jsQuoted(prompt)) },
            { id: 'a_s4_\(turnNum)_1', role: 'assistant', text: '本轮第 1 段回复生成中' },
            { id: 'a_s4_\(turnNum)_2', role: 'assistant', text: '第 2 段继续输出中' }
          ]); true
        """)
      } else {
        _ = try await stopDedicatedView.webView.evaluateJavaScript("""
          window.__testCommitTurnToCanonical([
            { id: 'u_s4_\(turnNum)', role: 'user', text: \(jsQuoted(prompt)) },
            { id: 'a_s4_\(turnNum)_1', role: 'assistant', text: '本轮第 1 段回复生成中' }
          ]); true
        """)
      }
    }
    print("PASS WKWebView 4E: all 6 invalidations (route_departed, regenerated, busy_idle_busy, missing_segment, control_replaced, next_user_turn) executed 0 clicks")

    // 4F (Review #6570844391 Item 4): Consecutive new turn after prior explicit stop ("旧停止对新轮无效"):
    //     Update Turn 12 row from progress wording to unique complete final reply, wait until native poll reads it,
    //     then advance clock and verify return value, in-memory store, and re-read disk store all match with status=done, error=nil, 0 clicks:
    _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testPrepareStopTurn('composer_proven', 12, true); true")
    prepareIndependentQuestionTurn(
      on: stopController,
      groupId: stopGroup.id,
      userRowId: "u_local_s4_12",
      prompt: "旧停止之后的新一轮正常生成",
      assistantMessage: GroupChatMessage(
        id: "m_s4_fresh_after_stop",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_002_300,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )
    let task4F = Task { @MainActor in
      await stopController.runOfflineSingleMemberTurnForTesting(
        groupId: stopGroup.id,
        member: eligibleMember,
        msgId: "m_s4_fresh_after_stop",
        rawContent: "旧停止之后的新一轮正常生成"
      )
    }
    _ = try await waitForStopRequest(msgId: "m_s4_fresh_after_stop", expectedChain: ["a_s4_12_1"])
    let finalReply4F = "第十二轮停后新问已完整收答且不含任何临时进度提示。"
    _ = try await stopDedicatedView.webView.evaluateJavaScript("""
      (() => {
        const prose = document.querySelector('#feed [data-message-id="a_s4_12_1"] .prose');
        if (prose) prose.textContent = \(jsQuoted(finalReply4F));
        for (const b of Array.from(document.querySelectorAll('.stop-btn'))) b.remove();
        document.getElementById('send').style.display = 'inline-block';
      })();
      true
    """)
    var observedFinal4FInMemory = false
    for _ in 0..<200 {
      if let m = stopController.currentStoreForTesting.groupChats
        .first(where: { $0.id == stopGroup.id })?.messages
        .first(where: { $0.id == "m_s4_fresh_after_stop" }),
         m.content == finalReply4F {
        observedFinal4FInMemory = true
        break
      }
      try await Task.sleep(nanoseconds: 15_000_000)
    }
    precondition(observedFinal4FInMemory, "Timed out waiting for native poll to read finalReply4F before advancing clock")
    _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testAdvanceClock(25000); true")
    let reply4F = await task4F.value
    let clicks4F = try await evalStopInt("window.__testStopClicks")
    let memMsg4F = stopController.currentStoreForTesting.groupChats
      .first(where: { $0.id == stopGroup.id })?.messages
      .first(where: { $0.id == "m_s4_fresh_after_stop" })
    let diskStore4F = try JSONDecoder().decode(MuseStoreFile.self, from: Data(contentsOf: stopController.storeFileUrlForTesting))
    let diskMsg4F = diskStore4F.groupChats
      .first(where: { $0.id == stopGroup.id })?.messages
      .first(where: { $0.id == "m_s4_fresh_after_stop" })
    precondition(
      reply4F == finalReply4F &&
        clicks4F == 0 &&
        memMsg4F?.content == finalReply4F &&
        memMsg4F?.status == "done" &&
        memMsg4F?.error == nil &&
        diskMsg4F?.content == finalReply4F &&
        diskMsg4F?.status == "done" &&
        diskMsg4F?.error == nil,
      "Expected 4F return/memory/disk to match finalReply4F with done/nil/0 clicks, got reply=\(String(describing: reply4F)), clicks=\(clicks4F), mem=\(String(describing: memMsg4F)), disk=\(String(describing: diskMsg4F))"
    )
    _ = try await stopDedicatedView.webView.evaluateJavaScript("""
      window.__testCommitTurnToCanonical([
        { id: 'u_s4_12', role: 'user', text: '旧停止之后的新一轮正常生成' },
        { id: 'a_s4_12_1', role: 'assistant', text: \(jsQuoted(finalReply4F)) }
      ]); true
    """)
    print("PASS WKWebView 4F: fresh turn after prior stops read complete final reply, matched across return/memory/disk (done, error=nil), and had 0 stale clicks")

    // 4G (Review #6570844391 Item 5 & Review #6574009239 Items 2–3): Unified single-task poll-and-stop scheduling matrix
    //     (Scheduling Point 2: stop invoked WHILE next pollJs is already dispatched & in flight before returning,
    //      covering immediate double-click, post-receipt repeat stop, proven composer, tail row, unscoped/ambiguous,
    //      all 6 invalidations, both natural-completion timings 23A & 23B, poll timeout, turn advancement, Frame #1, and post-matrix fresh turn):

    // 4G-1: Proven composer `[a1] -> [a1, a2]` stopped mid-flight during next pollJs + immediate double-click + post-receipt repeat click:
    _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testPrepareStopTurn('composer_proven', 13, false); true")
    prepareIndependentQuestionTurn(
      on: stopController,
      groupId: stopGroup.id,
      userRowId: "u_local_s4_13",
      prompt: "在途轮询调度点输入栏停止第 13 轮",
      assistantMessage: GroupChatMessage(
        id: "m_s4_inflight_comp",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_002_400,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )
    let task4G1 = Task { @MainActor in
      await stopController.runOfflineSingleMemberTurnForTesting(
        groupId: stopGroup.id,
        member: eligibleMember,
        msgId: "m_s4_inflight_comp",
        rawContent: "在途轮询调度点输入栏停止第 13 轮"
      )
    }
    let snap4G1A = try await waitForStopRequest(msgId: "m_s4_inflight_comp", expectedChain: ["a_s4_13_1"])
    _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testAppendSecondSegment(13); true")
    let snap4G1B = try await waitForStopRequest(msgId: "m_s4_inflight_comp", expectedChain: ["a_s4_13_1", "a_s4_13_2"])
    precondition(snap4G1B.requestId == snap4G1A.requestId && snap4G1B.allowComposerStop, "Expected reused requestId on Turn 13")
    var firedMidPoll13 = false
    stopController.onPollFrameDispatchedForTesting = { dispatchedMsgId in
      guard dispatchedMsgId == "m_s4_inflight_comp", !firedMidPoll13 else { return }
      firedMidPoll13 = true
      // Double-click stop while pollJs is genuinely in flight (`lastFrameLedgerConfirmed == false, pollFrameInFlight == true`):
      _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
      _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
    }
    _ = await task4G1.value
    stopController.onPollFrameDispatchedForTesting = nil
    let msg4G1 = try await waitForMessageError(msgId: "m_s4_inflight_comp", containing: "已触发本轮停止控件（current_turn）")
    _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
    try await Task.sleep(nanoseconds: 40_000_000)
    let clicks4G1 = try await evalStopInt("window.__testStopClicks")
    precondition(
      firedMidPoll13 &&
        clicks4G1 == 1 &&
        msg4G1.status == "stopped" &&
        msg4G1.error == expectedClickedWording &&
        stopController.currentNoticeForTesting == expectedClickedWording,
      "Expected in-flight poll composer stop to click exactly once and preserve notice across double-click & repeat stop, got fired=\(firedMidPoll13), clicks=\(clicks4G1), notice=\(String(describing: stopController.currentNoticeForTesting)), msg=\(msg4G1)"
    )
    _ = try await stopDedicatedView.webView.evaluateJavaScript("""
      window.__testCommitTurnToCanonical([
        { id: 'u_s4_13', role: 'user', text: '在途轮询调度点输入栏停止第 13 轮' },
        { id: 'a_s4_13_1', role: 'assistant', text: '本轮第 1 段回复生成中' },
        { id: 'a_s4_13_2', role: 'assistant', text: '第 2 段继续输出中' }
      ]); true
    """)

    // 4G-2: Tail-row stop invoked mid-flight during next pollJs + immediate double-click + post-receipt repeat click:
    _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testPrepareStopTurn('tail_proven', 14, false); true")
    prepareIndependentQuestionTurn(
      on: stopController,
      groupId: stopGroup.id,
      userRowId: "u_local_s4_14",
      prompt: "在途轮询调度点末行停止第 14 轮",
      assistantMessage: GroupChatMessage(
        id: "m_s4_inflight_tail",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_002_410,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )
    let task4G2 = Task { @MainActor in
      await stopController.runOfflineSingleMemberTurnForTesting(
        groupId: stopGroup.id,
        member: eligibleMember,
        msgId: "m_s4_inflight_tail",
        rawContent: "在途轮询调度点末行停止第 14 轮"
      )
    }
    _ = try await waitForStopRequest(msgId: "m_s4_inflight_tail", expectedChain: ["a_s4_14_1"])
    var firedMidPoll14 = false
    stopController.onPollFrameDispatchedForTesting = { dispatchedMsgId in
      guard dispatchedMsgId == "m_s4_inflight_tail", !firedMidPoll14 else { return }
      firedMidPoll14 = true
      _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
      _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
    }
    _ = await task4G2.value
    stopController.onPollFrameDispatchedForTesting = nil
    let msg4G2 = try await waitForMessageError(msgId: "m_s4_inflight_tail", containing: "已触发本轮停止控件（current_turn）")
    _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
    try await Task.sleep(nanoseconds: 40_000_000)
    let clicks4G2 = try await evalStopInt("window.__testStopClicks")
    precondition(
      firedMidPoll14 &&
        clicks4G2 == 1 &&
        msg4G2.status == "stopped" &&
        msg4G2.error == expectedClickedWording &&
        stopController.currentNoticeForTesting == expectedClickedWording,
      "Expected in-flight poll tail-row stop to click once and preserve notice, got fired=\(firedMidPoll14), clicks=\(clicks4G2), notice=\(String(describing: stopController.currentNoticeForTesting)), msg=\(msg4G2)"
    )
    _ = try await stopDedicatedView.webView.evaluateJavaScript("""
      window.__testCommitTurnToCanonical([
        { id: 'u_s4_14', role: 'user', text: '在途轮询调度点末行停止第 14 轮' },
        { id: 'a_s4_14_1', role: 'assistant', text: '本轮第 1 段回复生成中' }
      ]); true
    """)

    // 4G-3: In-flight poll negative counterexamples (unscoped, ambiguous, all 6 invalidations, natural done 23A & 23B, poll timeout, turn swap -> ALL 0 clicks):
    let inFlightNegModes: [(mode: String, turnNum: Int, expectedTarget: String)] = [
      ("composer_unscoped", 15, "unscoped"),
      ("dual_tail_and_composer", 16, "ambiguous")
    ]
    for item in inFlightNegModes {
      let mid = "m_s4_inflight_neg_\(item.turnNum)"
      let prompt = "在途负向_\(item.mode)"
      _ = try await stopDedicatedView.webView.evaluateJavaScript(
        "window.__testPrepareStopTurn(\(jsQuoted(item.mode)), \(item.turnNum), false); true"
      )
      prepareIndependentQuestionTurn(
        on: stopController,
        groupId: stopGroup.id,
        userRowId: "u_local_s4_ifneg_\(item.turnNum)",
        prompt: prompt,
        assistantMessage: GroupChatMessage(
          id: mid,
          role: "assistant",
          sender: memberKey,
          senderName: account.alias,
          content: "",
          createdAtMs: 1_700_000_002_400 + Int64(item.turnNum * 10),
          status: "queued",
          targets: [memberKey],
          error: nil,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      let tIfNeg = Task { @MainActor in
        await stopController.runOfflineSingleMemberTurnForTesting(
          groupId: stopGroup.id,
          member: eligibleMember,
          msgId: mid,
          rawContent: prompt
        )
      }
      _ = try await waitForStopRequest(msgId: mid, expectedChain: ["a_s4_\(item.turnNum)_1"])
      var firedIfNeg = false
      stopController.onPollFrameDispatchedForTesting = { dispatchedMsgId in
        guard dispatchedMsgId == mid, !firedIfNeg else { return }
        firedIfNeg = true
        _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
      }
      _ = await tIfNeg.value
      stopController.onPollFrameDispatchedForTesting = nil
      let msgIfNeg = try await waitForMessageError(msgId: mid, containing: "target=\(item.expectedTarget)")
      let clicksIfNeg = try await evalStopInt("window.__testStopClicks")
      let expectedUnclickedIfNeg = "已停止本地采集；未触发停止控件（target=\(item.expectedTarget)），远端旁聊可能仍在生成"
      precondition(
        firedIfNeg &&
          clicksIfNeg == 0 &&
          msgIfNeg.status == "stopped" &&
          msgIfNeg.error == expectedUnclickedIfNeg &&
          stopController.currentNoticeForTesting == expectedUnclickedIfNeg,
        "Expected 0 clicks for in-flight \(item.mode)"
      )
      _ = try await stopDedicatedView.webView.evaluateJavaScript("""
        window.__testCommitTurnToCanonical([
          { id: 'u_s4_\(item.turnNum)', role: 'user', text: \(jsQuoted(prompt)) },
          { id: 'a_s4_\(item.turnNum)_1', role: 'assistant', text: '本轮第 1 段回复生成中' }
        ]); true
      """)
    }

    for (offset, invKind) in invalidationKinds.enumerated() {
      let turnNum = 17 + offset
      let mid = "m_s4_inflight_inv_\(invKind)"
      let prompt = "在途失效_\(invKind)"
      _ = try await stopDedicatedView.webView.evaluateJavaScript(
        "window.__testPrepareStopTurn('composer_proven', \(turnNum), false); true"
      )
      prepareIndependentQuestionTurn(
        on: stopController,
        groupId: stopGroup.id,
        userRowId: "u_local_s4_ifinv_\(invKind)",
        prompt: prompt,
        assistantMessage: GroupChatMessage(
          id: mid,
          role: "assistant",
          sender: memberKey,
          senderName: account.alias,
          content: "",
          createdAtMs: 1_700_000_002_600 + Int64(offset * 10),
          status: "queued",
          targets: [memberKey],
          error: nil,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      let tIfInv = Task { @MainActor in
        await stopController.runOfflineSingleMemberTurnForTesting(
          groupId: stopGroup.id,
          member: eligibleMember,
          msgId: mid,
          rawContent: prompt
        )
      }
      _ = try await waitForStopRequest(msgId: mid, expectedChain: ["a_s4_\(turnNum)_1"])
      if invKind == "missing_segment" {
        _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testAppendSecondSegment(\(turnNum)); true")
        _ = try await waitForStopRequest(msgId: mid, expectedChain: ["a_s4_\(turnNum)_1", "a_s4_\(turnNum)_2"])
      }
      if invKind == "busy_idle_busy" {
        _ = try await stopDedicatedView.webView.evaluateJavaScript(
          "window.__testTriggerInvalidation('busy_idle_busy_idle', \(turnNum)); true"
        )
        _ = try await stopDedicatedView.webView.evaluateJavaScript(
          "window.__testTriggerInvalidation('busy_idle_busy_rebusy', \(turnNum)); true"
        )
      } else {
        _ = try await stopDedicatedView.webView.evaluateJavaScript(
          "window.__testTriggerInvalidation(\(jsQuoted(invKind)), \(turnNum)); true"
        )
      }
      var firedIfInv = false
      stopController.onPollFrameDispatchedForTesting = { dispatchedMsgId in
        guard dispatchedMsgId == mid, !firedIfInv else { return }
        firedIfInv = true
        _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
      }
      _ = await tIfInv.value
      stopController.onPollFrameDispatchedForTesting = nil
      try await Task.sleep(nanoseconds: 40_000_000)
      let clicksIfInv = try await evalStopInt("window.__testStopClicks")
      precondition(firedIfInv && clicksIfInv == 0, "Expected in-flight invalidation '\(invKind)' to execute 0 clicks, got \(clicksIfInv)")
      if invKind == "missing_segment" {
        _ = try await stopDedicatedView.webView.evaluateJavaScript("""
          window.__testCommitTurnToCanonical([
            { id: 'u_s4_\(turnNum)', role: 'user', text: \(jsQuoted(prompt)) },
            { id: 'a_s4_\(turnNum)_1', role: 'assistant', text: '本轮第 1 段回复生成中' },
            { id: 'a_s4_\(turnNum)_2', role: 'assistant', text: '第 2 段继续输出中' }
          ]); true
        """)
      } else {
        _ = try await stopDedicatedView.webView.evaluateJavaScript("""
          window.__testCommitTurnToCanonical([
            { id: 'u_s4_\(turnNum)', role: 'user', text: \(jsQuoted(prompt)) },
            { id: 'a_s4_\(turnNum)_1', role: 'assistant', text: '本轮第 1 段回复生成中' }
          ]); true
        """)
      }
    }

    // Turn 23A (Review #6574009239 Item 3a): Stop control removed & Send restored on a PRIOR poll frame
    //          (invalidating the turn's stop request before the final `done` frame), then Stop pressed while
    //          the final `done` poll frame is in flight -> request continuity fails, 0 clicks, no receipt sent,
    //          exact `GroupSession.unconfirmedStopMessageError`, prose preserved, request/task released, disk matches:
    _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testPrepareStopTurn('composer_proven', 23, true); true")
    prepareIndependentQuestionTurn(
      on: stopController,
      groupId: stopGroup.id,
      userRowId: "u_local_s4_23a",
      prompt: "在途轮询前控件已移除自然结束第 23A 轮",
      assistantMessage: GroupChatMessage(
        id: "m_s4_inflight_done_prior_invalidated",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_002_800,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )
    let task23A = Task { @MainActor in
      await stopController.runOfflineSingleMemberTurnForTesting(
        groupId: stopGroup.id,
        member: eligibleMember,
        msgId: "m_s4_inflight_done_prior_invalidated",
        rawContent: "在途轮询前控件已移除自然结束第 23A 轮"
      )
    }
    _ = try await waitForStopRequest(msgId: "m_s4_inflight_done_prior_invalidated", expectedChain: ["a_s4_23_1"])
    let doneText23A = "第二十三甲轮在上一帧控件已移除作废请求后自然结束。"
    _ = try await stopDedicatedView.webView.evaluateJavaScript("""
      (() => {
        const prose = document.querySelector('#feed [data-message-id="a_s4_23_1"] .prose');
        if (prose) prose.textContent = \(jsQuoted(doneText23A));
        for (const b of Array.from(document.querySelectorAll('.stop-btn'))) b.remove();
        document.getElementById('send').style.display = 'inline-block';
      })();
      true
    """)
    var observedPriorInvalidated23A = false
    for _ in 0..<200 {
      let curContent = stopController.currentStoreForTesting.groupChats
        .first(where: { $0.id == stopGroup.id })?.messages
        .first(where: { $0.id == "m_s4_inflight_done_prior_invalidated" })?.content
      let curReq = stopController.activeTargetedStopRequestForTesting(messageId: "m_s4_inflight_done_prior_invalidated")
      if curContent == doneText23A && curReq == nil {
        observedPriorInvalidated23A = true
        break
      }
      try await Task.sleep(nanoseconds: 15_000_000)
    }
    precondition(observedPriorInvalidated23A, "Expected Turn 23A prior frame to read doneText23A and invalidate stop request")
    var firedDone23A = false
    stopDedicatedView.webView.evaluateJavaScript("window.__testAdvanceClock(25000); true", completionHandler: nil)
    stopController.onPollFrameDispatchedForTesting = { dispatchedMsgId in
      guard dispatchedMsgId == "m_s4_inflight_done_prior_invalidated", !firedDone23A else { return }
      firedDone23A = true
      _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
    }
    let reply23A = await task23A.value
    stopController.onPollFrameDispatchedForTesting = nil
    try await Task.sleep(nanoseconds: 35_000_000)
    let clicks23A = try await evalStopInt("window.__testStopClicks")
    let memMsg23A = stopController.currentStoreForTesting.groupChats
      .first(where: { $0.id == stopGroup.id })?.messages
      .first(where: { $0.id == "m_s4_inflight_done_prior_invalidated" })
    let diskStore23A = try JSONDecoder().decode(MuseStoreFile.self, from: Data(contentsOf: stopController.storeFileUrlForTesting))
    let diskMsg23A = diskStore23A.groupChats
      .first(where: { $0.id == stopGroup.id })?.messages
      .first(where: { $0.id == "m_s4_inflight_done_prior_invalidated" })
    precondition(
      firedDone23A &&
        reply23A == nil &&
        clicks23A == 0 &&
        stopController.activeTargetedStopRequestForTesting(messageId: "m_s4_inflight_done_prior_invalidated") == nil &&
        stopController.activeSubmitOperationForTesting(messageId: "m_s4_inflight_done_prior_invalidated") == nil &&
        memMsg23A?.status == "stopped" &&
        memMsg23A?.content == doneText23A &&
        memMsg23A?.error == GroupSession.unconfirmedStopMessageError &&
        diskMsg23A?.status == "stopped" &&
        diskMsg23A?.content == doneText23A &&
        diskMsg23A?.error == GroupSession.unconfirmedStopMessageError,
      "Expected Turn 23A prior-invalidated done stop to keep exact unconfirmedStopMessageError, preserve prose, release request/task, and match disk (got mem=\(String(describing: memMsg23A)), disk=\(String(describing: diskMsg23A)))"
    )
    _ = try await stopDedicatedView.webView.evaluateJavaScript("""
      window.__testCommitTurnToCanonical([
        { id: 'u_s4_23', role: 'user', text: '在途轮询前控件已移除自然结束第 23A 轮' },
        { id: 'a_s4_23_1', role: 'assistant', text: \(jsQuoted(doneText23A)) }
      ]); true
    """)

    // Turn 23B (Review #6574009239 Item 3b): Update prose FIRST while keeping stop control active and verifying
    //          original `requestId` remains valid; then remove stop control, restore Send button, and advance clock
    //          right before the in-flight `done` poll frame -> receives `clicked=false, target=unavailable` receipt
    //          ("未触发停止控件"), 0 clicks, `stopped`, prose preserved, request/task released, disk matches:
    _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testPrepareStopTurn('composer_proven', 230, true); true")
    prepareIndependentQuestionTurn(
      on: stopController,
      groupId: stopGroup.id,
      userRowId: "u_local_s4_23b",
      prompt: "在途轮询期间原请求有效时自然结束第 23B 轮",
      assistantMessage: GroupChatMessage(
        id: "m_s4_inflight_done_active_req",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_002_805,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )
    let task23B = Task { @MainActor in
      await stopController.runOfflineSingleMemberTurnForTesting(
        groupId: stopGroup.id,
        member: eligibleMember,
        msgId: "m_s4_inflight_done_active_req",
        rawContent: "在途轮询期间原请求有效时自然结束第 23B 轮"
      )
    }
    let snap23B = try await waitForStopRequest(msgId: "m_s4_inflight_done_active_req", expectedChain: ["a_s4_230_1"])
    let doneText23B = "第二十三乙轮在原停止请求仍有效时于在途轮询自然生成完毕。"
    _ = try await stopDedicatedView.webView.evaluateJavaScript("""
      (() => {
        const prose = document.querySelector('#feed [data-message-id="a_s4_230_1"] .prose');
        if (prose) prose.textContent = \(jsQuoted(doneText23B));
      })();
      true
    """)
    var confirmedTextAndActiveReq23B = false
    for _ in 0..<200 {
      let curContent = stopController.currentStoreForTesting.groupChats
        .first(where: { $0.id == stopGroup.id })?.messages
        .first(where: { $0.id == "m_s4_inflight_done_active_req" })?.content
      let curReq = stopController.activeTargetedStopRequestForTesting(messageId: "m_s4_inflight_done_active_req")
      if curContent == doneText23B && curReq?.requestId == snap23B.requestId {
        confirmedTextAndActiveReq23B = true
        break
      }
      try await Task.sleep(nanoseconds: 15_000_000)
    }
    precondition(confirmedTextAndActiveReq23B, "Expected Turn 23B prose update to preserve active stop requestId \(snap23B.requestId)")
    var firedDone23B = false
    stopDedicatedView.webView.evaluateJavaScript("""
      (() => {
        for (const b of Array.from(document.querySelectorAll('.stop-btn'))) b.remove();
        document.getElementById('send').style.display = 'inline-block';
        window.__testAdvanceClock(25000);
      })();
      true
    """, completionHandler: nil)
    stopController.onPollFrameDispatchedForTesting = { dispatchedMsgId in
      guard dispatchedMsgId == "m_s4_inflight_done_active_req", !firedDone23B else { return }
      firedDone23B = true
      _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
    }
    let reply23B = await task23B.value
    stopController.onPollFrameDispatchedForTesting = nil
    let expectedUnavailable23B = "已停止本地采集；未触发停止控件（target=unavailable），远端旁聊可能仍在生成"
    let memMsg23B = try await waitForMessageError(msgId: "m_s4_inflight_done_active_req", containing: "未触发停止控件")
    let clicks23B = try await evalStopInt("window.__testStopClicks")
    let diskStore23B = try JSONDecoder().decode(MuseStoreFile.self, from: Data(contentsOf: stopController.storeFileUrlForTesting))
    let diskMsg23B = diskStore23B.groupChats
      .first(where: { $0.id == stopGroup.id })?.messages
      .first(where: { $0.id == "m_s4_inflight_done_active_req" })
    precondition(
      firedDone23B &&
        reply23B == nil &&
        clicks23B == 0 &&
        stopController.activeTargetedStopRequestForTesting(messageId: "m_s4_inflight_done_active_req") == nil &&
        stopController.activeSubmitOperationForTesting(messageId: "m_s4_inflight_done_active_req") == nil &&
        memMsg23B.status == "stopped" &&
        memMsg23B.content == doneText23B &&
        memMsg23B.error == expectedUnavailable23B &&
        stopController.currentNoticeForTesting == expectedUnavailable23B &&
        diskMsg23B?.status == "stopped" &&
        diskMsg23B?.content == doneText23B &&
        diskMsg23B?.error == expectedUnavailable23B,
      "Expected Turn 23B active-request done stop to settle target=unavailable receipt, preserve prose, release request/task, and match disk (got mem=\(memMsg23B), disk=\(String(describing: diskMsg23B)))"
    )
    _ = try await stopDedicatedView.webView.evaluateJavaScript("""
      window.__testCommitTurnToCanonical([
        { id: 'u_s4_230', role: 'user', text: '在途轮询期间原请求有效时自然结束第 23B 轮' },
        { id: 'a_s4_230_1', role: 'assistant', text: \(jsQuoted(doneText23B)) }
      ]); true
    """)

    // Turn 24: In-flight poll timeout -> clears intent & executes 0 clicks even though proven composer stop button remains mounted:
    _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testPrepareStopTurn('composer_proven', 24, false); true")
    prepareIndependentQuestionTurn(
      on: stopController,
      groupId: stopGroup.id,
      userRowId: "u_local_s4_24",
      prompt: "在途轮询超时清理意图第 24 轮",
      assistantMessage: GroupChatMessage(
        id: "m_s4_inflight_timeout",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_002_810,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )
    let task24 = Task { @MainActor in
      await stopController.runOfflineSingleMemberTurnForTesting(
        groupId: stopGroup.id,
        member: eligibleMember,
        msgId: "m_s4_inflight_timeout",
        rawContent: "在途轮询超时清理意图第 24 轮"
      )
    }
    _ = try await waitForStopRequest(msgId: "m_s4_inflight_timeout", expectedChain: ["a_s4_24_1"])
    var firedTimeout24 = false
    stopController.pollFrameTimeoutOverrideNsForTesting = 2_000_000
    stopDedicatedView.webView.evaluateJavaScript("window.__testBusyDelayNextQueryMs = 50; true", completionHandler: nil)
    stopController.onPollFrameDispatchedForTesting = { dispatchedMsgId in
      guard dispatchedMsgId == "m_s4_inflight_timeout", !firedTimeout24 else { return }
      firedTimeout24 = true
      _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
    }
    let reply24 = await task24.value
    stopController.onPollFrameDispatchedForTesting = nil
    stopController.pollFrameTimeoutOverrideNsForTesting = nil
    try await Task.sleep(nanoseconds: 70_000_000)
    let clicks24 = try await evalStopInt("window.__testStopClicks")
    let memMsg24 = stopController.currentStoreForTesting.groupChats
      .first(where: { $0.id == stopGroup.id })?.messages
      .first(where: { $0.id == "m_s4_inflight_timeout" })
    let diskStore24 = try JSONDecoder().decode(MuseStoreFile.self, from: Data(contentsOf: stopController.storeFileUrlForTesting))
    let diskMsg24 = diskStore24.groupChats
      .first(where: { $0.id == stopGroup.id })?.messages
      .first(where: { $0.id == "m_s4_inflight_timeout" })
    precondition(
      firedTimeout24 &&
        reply24 == nil &&
        clicks24 == 0 &&
        stopController.activeTargetedStopRequestForTesting(messageId: "m_s4_inflight_timeout") == nil &&
        stopController.activeSubmitOperationForTesting(messageId: "m_s4_inflight_timeout") == nil &&
        memMsg24?.status == "stopped" &&
        memMsg24?.error == GroupSession.unconfirmedStopMessageError &&
        diskMsg24?.status == "stopped" &&
        diskMsg24?.error == GroupSession.unconfirmedStopMessageError,
      "Expected in-flight poll timeout to clear stop intent with 0 clicks and match disk, got \(clicks24)"
    )
    _ = try await stopDedicatedView.webView.evaluateJavaScript("""
      window.__testCommitTurnToCanonical([
        { id: 'u_s4_24', role: 'user', text: '在途轮询超时清理意图第 24 轮' },
        { id: 'a_s4_24_1', role: 'assistant', text: '本轮第 1 段回复生成中' }
      ]); true
    """)

    // Turn 25: Turn advancement ("换轮") while in-flight stop intent is pending -> clears intent & executes 0 clicks:
    _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testPrepareStopTurn('composer_proven', 25, false); true")
    prepareIndependentQuestionTurn(
      on: stopController,
      groupId: stopGroup.id,
      userRowId: "u_local_s4_25",
      prompt: "在途轮询换轮清理意图第 25 轮",
      assistantMessage: GroupChatMessage(
        id: "m_s4_inflight_turnswap",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_002_820,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )
    let task25 = Task { @MainActor in
      await stopController.runOfflineSingleMemberTurnForTesting(
        groupId: stopGroup.id,
        member: eligibleMember,
        msgId: "m_s4_inflight_turnswap",
        rawContent: "在途轮询换轮清理意图第 25 轮"
      )
    }
    _ = try await waitForStopRequest(msgId: "m_s4_inflight_turnswap", expectedChain: ["a_s4_25_1"])
    var firedSwap25 = false
    stopController.onPollFrameDispatchedForTesting = { dispatchedMsgId in
      guard dispatchedMsgId == "m_s4_inflight_turnswap", !firedSwap25 else { return }
      firedSwap25 = true
      _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
      _ = stopController.bumpMessageTurnGenForTesting(messageId: "m_s4_inflight_turnswap")
    }
    let reply25 = await task25.value
    stopController.onPollFrameDispatchedForTesting = nil
    try await Task.sleep(nanoseconds: 40_000_000)
    let clicks25 = try await evalStopInt("window.__testStopClicks")
    precondition(
      firedSwap25 &&
        reply25 == nil &&
        clicks25 == 0 &&
        stopController.activeTargetedStopRequestForTesting(messageId: "m_s4_inflight_turnswap") == nil &&
        stopController.activeSubmitOperationForTesting(messageId: "m_s4_inflight_turnswap") == nil,
      "Expected turn advancement during in-flight stop to execute 0 clicks and release request/task, got \(clicks25)"
    )
    _ = try await stopDedicatedView.webView.evaluateJavaScript("""
      window.__testCommitTurnToCanonical([
        { id: 'u_s4_25', role: 'user', text: '在途轮询换轮清理意图第 25 轮' },
        { id: 'a_s4_25_1', role: 'assistant', text: '本轮第 1 段回复生成中' }
      ]); true
    """)

    // Turn 25b: Stop pressed during Poll Frame #1 (very first poll frame right after send, before any prior snapshot existed) -> mints & consumes once (1 click):
    _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testPrepareStopTurn('composer_proven', 250, false); true")
    prepareIndependentQuestionTurn(
      on: stopController,
      groupId: stopGroup.id,
      userRowId: "u_local_s4_250",
      prompt: "首帧轮询在途按停第 250 轮",
      assistantMessage: GroupChatMessage(
        id: "m_s4_inflight_frame1",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_002_850,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )
    var firedFrame1 = false
    stopController.onPollFrameDispatchedForTesting = { dispatchedMsgId in
      guard dispatchedMsgId == "m_s4_inflight_frame1", !firedFrame1 else { return }
      firedFrame1 = true
      _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
      _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
    }
    let task25b = Task { @MainActor in
      await stopController.runOfflineSingleMemberTurnForTesting(
        groupId: stopGroup.id,
        member: eligibleMember,
        msgId: "m_s4_inflight_frame1",
        rawContent: "首帧轮询在途按停第 250 轮"
      )
    }
    _ = await task25b.value
    stopController.onPollFrameDispatchedForTesting = nil
    let msg25b = try await waitForMessageError(msgId: "m_s4_inflight_frame1", containing: "已触发本轮停止控件（current_turn）")
    _ = stopController.stopGroupGenerationForTesting(groupId: stopGroup.id)
    try await Task.sleep(nanoseconds: 40_000_000)
    let clicks25b = try await evalStopInt("window.__testStopClicks")
    precondition(
      firedFrame1 &&
        clicks25b == 1 &&
        msg25b.status == "stopped" &&
        msg25b.error == expectedClickedWording &&
        stopController.currentNoticeForTesting == expectedClickedWording,
      "Expected Poll Frame #1 in-flight stop to click once and preserve notice, got fired=\(firedFrame1), clicks=\(clicks25b), notice=\(String(describing: stopController.currentNoticeForTesting)), msg=\(msg25b)"
    )
    _ = try await stopDedicatedView.webView.evaluateJavaScript("""
      window.__testCommitTurnToCanonical([
        { id: 'u_s4_250', role: 'user', text: '首帧轮询在途按停第 250 轮' },
        { id: 'a_s4_250_1', role: 'assistant', text: '本轮第 1 段回复生成中' }
      ]); true
    """)

    // Turn 26: Final fresh turn after the entire in-flight scheduling matrix completes cleanly across return, memory, and disk:
    _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testPrepareStopTurn('composer_proven', 26, true); true")
    prepareIndependentQuestionTurn(
      on: stopController,
      groupId: stopGroup.id,
      userRowId: "u_local_s4_26",
      prompt: "全矩阵验证后的最终正常轮次",
      assistantMessage: GroupChatMessage(
        id: "m_s4_post_matrix_done",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_002_900,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )
    let task26 = Task { @MainActor in
      await stopController.runOfflineSingleMemberTurnForTesting(
        groupId: stopGroup.id,
        member: eligibleMember,
        msgId: "m_s4_post_matrix_done",
        rawContent: "全矩阵验证后的最终正常轮次"
      )
    }
    _ = try await waitForStopRequest(msgId: "m_s4_post_matrix_done", expectedChain: ["a_s4_26_1"])
    let finalReply26 = "第二十六轮全矩阵停后新问完整收答落盘。"
    _ = try await stopDedicatedView.webView.evaluateJavaScript("""
      (() => {
        const prose = document.querySelector('#feed [data-message-id="a_s4_26_1"] .prose');
        if (prose) prose.textContent = \(jsQuoted(finalReply26));
        for (const b of Array.from(document.querySelectorAll('.stop-btn'))) b.remove();
        document.getElementById('send').style.display = 'inline-block';
      })();
      true
    """)
    for _ in 0..<200 {
      if stopController.currentStoreForTesting.groupChats
        .first(where: { $0.id == stopGroup.id })?.messages
        .first(where: { $0.id == "m_s4_post_matrix_done" })?.content == finalReply26 {
        break
      }
      try await Task.sleep(nanoseconds: 15_000_000)
    }
    _ = try await stopDedicatedView.webView.evaluateJavaScript("window.__testAdvanceClock(25000); true")
    let reply26 = await task26.value
    let clicks26 = try await evalStopInt("window.__testStopClicks")
    let memMsg26 = stopController.currentStoreForTesting.groupChats
      .first(where: { $0.id == stopGroup.id })?.messages
      .first(where: { $0.id == "m_s4_post_matrix_done" })
    let diskStore26 = try JSONDecoder().decode(MuseStoreFile.self, from: Data(contentsOf: stopController.storeFileUrlForTesting))
    let diskMsg26 = diskStore26.groupChats
      .first(where: { $0.id == stopGroup.id })?.messages
      .first(where: { $0.id == "m_s4_post_matrix_done" })
    precondition(
      reply26 == finalReply26 &&
        clicks26 == 0 &&
        memMsg26?.content == finalReply26 &&
        memMsg26?.status == "done" &&
        memMsg26?.error == nil &&
        diskMsg26?.content == finalReply26 &&
        diskMsg26?.status == "done" &&
        diskMsg26?.error == nil,
      "Expected Turn 26 post-matrix turn to complete cleanly across return/memory/disk with 0 clicks"
    )
    print("PASS WKWebView 4G: unified in-flight poll-and-stop scheduling matrix (both scheduling points, Frame #1, double-click, repeat click, both natural-done timings 23A & 23B, timeout, turn-swap, and all negative cases) verified")

    // =========================================================================
    // Scenario 5 (Review #6583614172 Closure Matrix):
    //   5A) Legacy mode (`pocGroupWebViewEnabled: false`) adopts empty main chat A
    //       (`0` new-chat clicks, `1` group submission on A, `threadBindings=[A]`
    //       written to disk) -> enable dedicated view (`pocGroupWebViewEnabled: true`),
    //       rebuild `AppController` reading Step 1's actual disk file across ALL 3
    //       main-window startup states (`showingMainA`, `notYetCreated`,
    //       `showingOtherSessionB`) with dedicated view loaded on A (existing user +
    //       assistant rows + ready composer, 0 synthetic receipts):
    //       MUST fail closed with `0` inputs on A, `0` fills on A, `0` group submits
    //       on A, `0` new-chat clicks, `0` old-answer writes (`content == ""`),
    //       recoverable `status == "error"`, original `threadBindings` preserved on
    //       disk, and A NEVER written to `groupThreadLedger.threads` on disk.
    //   5B) Four positive & control cases judged by actual landing point & disk JSON:
    //       1. 正常首发 (Normal first send -> 1 click, 1 submit to side chat, 0 main chat)
    //       2. 已确认旁聊重开 (Rebuild controller from disk -> Turn 2 reuses side chat once,
    //          both Turn 1 & Turn 2 answers persisted on disk)
    //       3. 换话题 (`startGroupNewTopic` -> old side chat retired, 0 inputs/submits on
    //          old side chat, 1 click & 1 submit to new side chat)
    //       4. 回执未明不补发 (Unsettled `pendingAttempt` persisted on disk -> rebuild
    //          controller from disk -> enters read-only reconciliation, 0 inputs & 0 resends)
    // =========================================================================
    let s5PageHtml = #"""
    <!doctype html>
    <html>
    <head>
      <meta charset="utf-8">
      <title>Review 6583614172 Offline Harness</title>
      <style>
        body { margin: 0; padding: 16px; font-family: sans-serif; width: 1040px; min-height: 800px; }
        header { height: 48px; margin-bottom: 12px; }
        #new-chat { width: 160px; height: 36px; display: inline-block; }
        main { width: 1000px; min-height: 700px; display: block; }
        #feed { width: 960px; min-height: 520px; display: block; padding: 8px; }
        article { width: 900px; min-height: 44px; margin: 8px 0; padding: 8px; display: block; }
        form { width: 960px; height: 96px; display: block; margin-top: 12px; }
        #composer { width: 780px; height: 64px; display: inline-block; }
        #send { width: 88px; height: 44px; display: inline-block; }
      </style>
    </head>
    <body>
      <header>
        <button id="new-chat" type="button" aria-label="建立副聊天室">+ 副聊天室</button>
      </header>
      <main role="main">
        <div id="feed" data-testid="message-list"></div>
        <form onsubmit="return false;">
          <textarea id="composer" placeholder="Message Muse"></textarea>
          <button id="send" type="button" aria-label="Send">Send</button>
        </form>
      </main>
      <script>
        (() => {
          let clockOffsetMs = 0;
          const origDateNow = Date.now.bind(Date);
          Date.now = () => origDateNow() + clockOffsetMs;
          window.__testAdvanceClock = (ms) => { clockOffsetMs += Number(ms || 0); };

          window.__testNewChatClicks = 0;
          window.__testComposerFills = 0;
          window.__testRawInputEvents = 0;
          window.__testSendClicks = 0;
          window.__testGroupMarkedSubmits = 0;
          window.__testInputsByThread = {};
          window.__testSubmitsByThread = {};
          window.__testMode = 'passive';
          window.__testNextCreatedTid = 'side_s5_1';
          window.__testTurnIndex = 1;
          window.__testReplyText = '';

          const curTid = () => {
            const m = String(location.pathname || '').match(/^\/(?:thread|c|chat|s)\/([^/?#]+)/i);
            return m ? m[1] : String(location.pathname || '/');
          };

          const feed = document.getElementById('feed');
          const newBtn = document.getElementById('new-chat');
          const composer = document.getElementById('composer');
          const sendBtn = document.getElementById('send');

          window.__testMountRow = (id, role, text) => {
            const art = document.createElement('article');
            art.setAttribute('data-message-id', id);
            art.setAttribute('data-message-role', role);
            art.setAttribute('data-message-author-role', role);
            if (role === 'user') {
              const p = document.createElement('p');
              p.textContent = text;
              art.appendChild(p);
            } else {
              const d = document.createElement('div');
              d.className = 'prose';
              d.textContent = text;
              art.appendChild(d);
            }
            feed.appendChild(art);
          };

          window.__testClearFeed = () => { feed.innerHTML = ''; };
          window.__testSetDraft = (v) => {
            origSet.call(composer, String(v || ''));
            lastObservedVal = String(v || '');
          };
          window.__testGetDraft = () => String(composer.value || '');
          window.__testInputsForThread = (tid) => Number(window.__testInputsByThread[tid] || 0);
          window.__testSubmitsForThread = (tid) => Number(window.__testSubmitsByThread[tid] || 0);

          let lastObservedVal = composer.value || '';
          const recordTransition = (nextRaw) => {
            const prevTrim = String(lastObservedVal || '').trim();
            const nextTrim = String(nextRaw || '').trim();
            lastObservedVal = String(nextRaw || '');
            if (prevTrim.length === 0 && nextTrim.length > 0) {
              window.__testComposerFills += 1;
            }
          };

          const taProto = HTMLTextAreaElement.prototype;
          const origDesc = Object.getOwnPropertyDescriptor(taProto, 'value');
          const origSet = origDesc && typeof origDesc.set === 'function'
            ? origDesc.set
            : function(v) { this.textContent = v; };
          if (origDesc && typeof origDesc.get === 'function' && typeof origDesc.set === 'function') {
            Object.defineProperty(composer, 'value', {
              configurable: true,
              enumerable: true,
              get() { return origDesc.get.call(this); },
              set(v) { origDesc.set.call(this, v); recordTransition(v); }
            });
            Object.defineProperty(taProto, 'value', {
              configurable: true,
              enumerable: origDesc.enumerable,
              get() { return origDesc.get.call(this); },
              set(v) { origDesc.set.call(this, v); if (this === composer) recordTransition(v); }
            });
          }

          window.__testResetS5Counters = () => {
            window.__testNewChatClicks = 0;
            window.__testComposerFills = 0;
            window.__testRawInputEvents = 0;
            window.__testSendClicks = 0;
            window.__testGroupMarkedSubmits = 0;
            window.__testInputsByThread = {};
            window.__testSubmitsByThread = {};
            lastObservedVal = composer.value || '';
          };

          newBtn.addEventListener('click', () => {
            window.__testNewChatClicks += 1;
            if (window.__testMode === 'official') {
              const targetTid = String(window.__testNextCreatedTid || 'side_s5_1');
              window.fetch('/api/conversations', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: '{}'
              }).then(() => {
                feed.innerHTML = '';
                history.pushState({}, '', '/thread/' + targetTid);
              });
            }
          });

          composer.addEventListener('input', () => {
            window.__testRawInputEvents += 1;
            const tid = curTid();
            window.__testInputsByThread[tid] = Number(window.__testInputsByThread[tid] || 0) + 1;
            recordTransition(composer.value || '');
          });

          sendBtn.addEventListener('click', () => {
            window.__testSendClicks += 1;
            const text = String(composer.value || '');
            const tid = curTid();
            window.__testSubmitsByThread[tid] = Number(window.__testSubmitsByThread[tid] || 0) + 1;
            if (text.includes('群聊「') || text.includes('[当前问题]') || text.length > 0) {
              window.__testGroupMarkedSubmits += 1;
            }
            origSet.call(composer, '');
            lastObservedVal = '';

            if (window.__testMode === 'legacy_adopt') {
              window.__testMountRow('u_legacy_main_1', 'user', text);
              window.__testMountRow('a_legacy_main_1', 'assistant', String(window.__testReplyText || 'LEGACY_MAIN_CHAT_A_ANSWER'));
              try {
                window.webkit.messageHandlers.offlineEvent.postMessage({
                  type: 's5_rows_mounted',
                  mode: 'legacy_adopt'
                });
              } catch (_) {}
            } else if (window.__testMode === 'official') {
              const turnIdx = Number(window.__testTurnIndex || 1);
              const uid = 'u_s5_' + turnIdx;
              const aid = 'a_s5_' + turnIdx;
              const ans = String(window.__testReplyText || ('ANSWER_' + turnIdx));
              window.fetch('/api/chat', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ thread_id: tid, turn_index: turnIdx })
              }).then(() => {
                window.__testMountRow(uid, 'user', text);
                window.__testMountRow(aid, 'assistant', ans);
                try {
                  window.webkit.messageHandlers.offlineEvent.postMessage({
                    type: 's5_rows_mounted',
                    mode: 'official',
                    threadId: tid,
                    tailId: aid
                  });
                } catch (_) {}
              });
            } else if (window.__testMode === 'unsettled_no_receipt') {
              // Simulate submitted click whose server/DOM receipt never arrives before stop/restart:
              try {
                window.webkit.messageHandlers.offlineEvent.postMessage({
                  type: 's5_unsettled_submitted',
                  threadId: tid
                });
              } catch (_) {}
            }
          });
        })();
      </script>
    </body>
    </html>
    """#

    func evalIntOn(_ wv: WKWebView, _ expr: String) async throws -> Int {
      if let n = try await wv.evaluateJavaScript(expr) as? Int { return n }
      if let num = try await wv.evaluateJavaScript(expr) as? NSNumber { return num.intValue }
      return -1
    }

    func evalStringOn(_ wv: WKWebView, _ expr: String) async throws -> String {
      (try await wv.evaluateJavaScript(expr) as? String) ?? ""
    }

    func waitForOfflineViewReady(
      _ view: WarmMuseView,
      on targetController: AppController,
      expectSessionSource: Bool
    ) async throws {
      for _ in 0..<200 {
        let hasSrc = targetController.sessionSourceForTesting(accountId: view.accountId, webView: view.webView) != nil
        if view.ready && !view.webView.isLoading && (!expectSessionSource || hasSrc) {
          return
        }
        try await Task.sleep(nanoseconds: 20_000_000)
      }
      preconditionFailure("Offline WarmMuseView failed to become ready (expectSessionSource=\(expectSessionSource))")
    }

    // -------------------------------------------------------------------------
    // 5A. Step 1: Legacy mode (`pocGroupWebViewEnabled: false`) adopts empty main
    //             chat A (`/thread/main_legacy_a`) and writes `threadBindings=[A]`
    //             to `muse-switcher-store.json` on disk.
    // -------------------------------------------------------------------------
    let legacySeedDir = tempRoot.appendingPathComponent("s5a-legacy-seed", isDirectory: true)
    let legacyController = AppController(userDataDir: legacySeedDir, pocGroupWebViewEnabled: false)
    legacyController.groupWakeSettleDelayNs = 10_000_000
    legacyController.groupSendRetryDelayNs = 20_000_000
    legacyController.groupPollIntervalNs = 25_000_000
    legacyController.groupCreatePollIntervalNs = 20_000_000

    let s5LegacyGroup = GroupChatRecord(
      id: "g_s5_legacy",
      name: "Review 6583614172 Legacy Group",
      members: [memberKey],
      createdAtMs: 1_700_000_005_000,
      messages: [],
      sharedContext: "",
      sharedSkills: [],
      memberRoles: [],
      workflowMode: "parallel",
      maxRelayHops: 2,
      threadBindings: []
    )
    let legacyMainViewA = WarmMuseView(
      accountId: account.id,
      account: account,
      frame: viewFrame,
      controller: legacyController,
      role: .main,
      websiteDataStoreOverride: .nonPersistent()
    )
    hostWindow.contentView?.addSubview(legacyMainViewA.webView)
    let legacyBridge = OfflineEventBridge()
    legacyMainViewA.webView.configuration.userContentController.add(legacyBridge, name: "offlineEvent")
    defer {
      legacyMainViewA.webView.configuration.userContentController.removeScriptMessageHandler(forName: "offlineEvent")
      legacyMainViewA.webView.removeFromSuperview()
    }

    legacyController.configureOfflineTestEnvironment(
      account: account,
      group: s5LegacyGroup,
      dedicatedView: nil,
      mainView: legacyMainViewA
    )
    legacyMainViewA.webView.loadHTMLString(
      s5PageHtml,
      baseURL: URL(string: "https://muse.ai/thread/main_legacy_a")!
    )
    try await waitForOfflineViewReady(legacyMainViewA, on: legacyController, expectSessionSource: false)

    let legacyStep1Answer = "LEGACY_MAIN_CHAT_A_OLD_ANSWER"
    _ = try await legacyMainViewA.webView.evaluateJavaScript(
      """
      window.__testMode = 'legacy_adopt';
      window.__testReplyText = \(jsQuoted(legacyStep1Answer));
      window.__testResetS5Counters();
      true
      """
    )
    legacyBridge.onEvent = { body in
      if (body["type"] as? String) == "s5_rows_mounted" {
        Task { @MainActor in
          for _ in 0..<200 {
            let cur = legacyController.currentStoreForTesting.groupChats
              .first(where: { $0.id == s5LegacyGroup.id })?.messages
              .first(where: { $0.id == "m_s5_legacy_step1" })?.content
            if cur == legacyStep1Answer { break }
            try? await Task.sleep(nanoseconds: 15_000_000)
          }
          _ = try? await legacyMainViewA.webView.evaluateJavaScript("window.__testAdvanceClock(25000); true")
        }
      }
    }

    prepareIndependentQuestionTurn(
      on: legacyController,
      groupId: s5LegacyGroup.id,
      userRowId: "u_s5_legacy_step1",
      prompt: "旧版默认模式空页首问",
      assistantMessage: GroupChatMessage(
        id: "m_s5_legacy_step1",
        role: "assistant",
        sender: memberKey,
        senderName: account.alias,
        content: "",
        createdAtMs: 1_700_000_005_010,
        status: "queued",
        targets: [memberKey],
        error: nil,
        stageLabel: nil,
        hopDepth: 0,
        autoRoutedChannel: nil
      )
    )
    let legacyStep1Reply = await legacyController.runOfflineSingleMemberTurnForTesting(
      groupId: s5LegacyGroup.id,
      member: eligibleMember,
      msgId: "m_s5_legacy_step1",
      rawContent: "旧版默认模式空页首问"
    )
    let legacyStep1NewClicks = try await evalIntOn(legacyMainViewA.webView, "window.__testNewChatClicks")
    let legacyStep1SubmitsA = try await evalIntOn(legacyMainViewA.webView, "window.__testSubmitsForThread('main_legacy_a')")
    let legacySeedDiskStore = try JSONDecoder().decode(
      MuseStoreFile.self,
      from: Data(contentsOf: legacyController.storeFileUrlForTesting)
    )
    let legacySeedGroup = legacySeedDiskStore.groupChats.first(where: { $0.id == s5LegacyGroup.id })
    precondition(
      legacyStep1Reply == legacyStep1Answer &&
        legacyStep1NewClicks == 0 &&
        legacyStep1SubmitsA == 1 &&
        legacySeedGroup?.threadBindings.map(\.threadUrl) == ["https://muse.ai/thread/main_legacy_a"] &&
        legacySeedDiskStore.groupThreadLedger.threads.isEmpty,
      "Expected Step 1 legacy default mode to adopt empty main_legacy_a (0 newClicks, 1 submit) and persist threadBindings=[main_legacy_a] with empty PoC thread ledger, got reply=\(String(describing: legacyStep1Reply)), newClicks=\(legacyStep1NewClicks), submitsA=\(legacyStep1SubmitsA), bindings=\(String(describing: legacySeedGroup?.threadBindings))"
    )
    print("PASS WKWebView 5A-Step1: legacy mode adopted empty main_legacy_a (newClicks=0, submitsOnA=1) and wrote threadBindings=[main_legacy_a] to disk")

    // -------------------------------------------------------------------------
    // 5A. Step 2: Enable PoC dedicated view (`pocGroupWebViewEnabled: true`),
    //             rebuild `AppController` from Step 1's actual disk file across
    //             ALL 3 main-window startup states (`showingMainA`, `notYetCreated`,
    //             `showingOtherSessionB`), with dedicated view loaded on A
    //             (existing user + answer rows + ready composer, 0 synthetic receipts).
    // -------------------------------------------------------------------------
    enum MainWindowStartupCase: String, CaseIterable {
      case showingMainA = "showing_A"
      case notYetCreated = "not_created"
      case showingOtherSessionB = "showing_B"
    }

    for startupCase in MainWindowStartupCase.allCases {
      let caseDir = tempRoot.appendingPathComponent("s5a-poc-\(startupCase.rawValue)", isDirectory: true)
      try FileManager.default.copyItem(at: legacySeedDir, to: caseDir)

      let rebuiltController = AppController(userDataDir: caseDir, pocGroupWebViewEnabled: true)
      rebuiltController.groupWakeSettleDelayNs = 10_000_000
      rebuiltController.groupSendRetryDelayNs = 20_000_000
      rebuiltController.groupPollIntervalNs = 25_000_000
      rebuiltController.groupCreatePollIntervalNs = 20_000_000

      // Immediately after reading Step 1's disk file, `PendingTurnLedger` MUST NOT synthesize ownership for A:
      precondition(
        rebuiltController.ledgerSnapshotForTesting.threads.isEmpty,
        "Expected rebuilt PoC controller not to synthesize ledger ownership from legacy threadBindings (\(startupCase.rawValue))"
      )

      let dedicatedOnA = WarmMuseView(
        accountId: account.id,
        account: account,
        frame: viewFrame,
        controller: rebuiltController,
        role: .group,
        websiteDataStoreOverride: .nonPersistent()
      )
      hostWindow.contentView?.addSubview(dedicatedOnA.webView)
      defer { dedicatedOnA.webView.removeFromSuperview() }

      dedicatedOnA.webView.loadHTMLString(
        s5PageHtml,
        baseURL: URL(string: "https://muse.ai/thread/main_legacy_a")!
      )
      try await waitForOfflineViewReady(dedicatedOnA, on: rebuiltController, expectSessionSource: true)
      _ = try await dedicatedOnA.webView.evaluateJavaScript(
        """
        window.__testMode = 'passive';
        window.__testMountRow('u_legacy_main_1', 'user', '旧版默认模式空页首问');
        window.__testMountRow('a_legacy_main_1', 'assistant', \(jsQuoted(legacyStep1Answer)));
        window.__testResetS5Counters();
        true
        """
      )

      var optionalMainView: WarmMuseView? = nil
      switch startupCase {
      case .showingMainA:
        let mvA = WarmMuseView(
          accountId: account.id,
          account: account,
          frame: viewFrame,
          controller: rebuiltController,
          role: .main,
          websiteDataStoreOverride: .nonPersistent()
        )
        hostWindow.contentView?.addSubview(mvA.webView)
        mvA.webView.loadHTMLString(
          s5PageHtml,
          baseURL: URL(string: "https://muse.ai/thread/main_legacy_a")!
        )
        try await waitForOfflineViewReady(mvA, on: rebuiltController, expectSessionSource: true)
        _ = try await mvA.webView.evaluateJavaScript("window.__testSetDraft('主窗口A未发送草稿'); window.__testResetS5Counters(); true")
        optionalMainView = mvA
      case .notYetCreated:
        optionalMainView = nil
      case .showingOtherSessionB:
        let mvB = WarmMuseView(
          accountId: account.id,
          account: account,
          frame: viewFrame,
          controller: rebuiltController,
          role: .main,
          websiteDataStoreOverride: .nonPersistent()
        )
        hostWindow.contentView?.addSubview(mvB.webView)
        mvB.webView.loadHTMLString(
          s5PageHtml,
          baseURL: URL(string: "https://muse.ai/thread/main_other_b")!
        )
        try await waitForOfflineViewReady(mvB, on: rebuiltController, expectSessionSource: true)
        _ = try await mvB.webView.evaluateJavaScript("window.__testSetDraft('主窗口B未发送草稿'); window.__testResetS5Counters(); true")
        optionalMainView = mvB
      }
      defer { optionalMainView?.webView.removeFromSuperview() }

      rebuiltController.attachOfflineViewsForTesting(
        accountId: account.id,
        dedicatedView: dedicatedOnA,
        mainView: optionalMainView
      )

      let caseMsgId = "m_s5_step2_\(startupCase.rawValue)"
      prepareIndependentQuestionTurn(
        on: rebuiltController,
        groupId: s5LegacyGroup.id,
        userRowId: "u_s5_step2_\(startupCase.rawValue)",
        prompt: "启用专用视图后不应误投主会话A的新一问",
        assistantMessage: GroupChatMessage(
          id: caseMsgId,
          role: "assistant",
          sender: memberKey,
          senderName: account.alias,
          content: "",
          createdAtMs: 1_700_000_005_100,
          status: "queued",
          targets: [memberKey],
          error: nil,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      let step2Reply = await rebuiltController.runOfflineSingleMemberTurnForTesting(
        groupId: s5LegacyGroup.id,
        member: eligibleMember,
        msgId: caseMsgId,
        rawContent: "启用专用视图后不应误投主会话A的新一问"
      )

      let rawInputsOnA = try await evalIntOn(dedicatedOnA.webView, "window.__testRawInputEvents")
      let fillsOnA = try await evalIntOn(dedicatedOnA.webView, "window.__testComposerFills")
      let sendsOnA = try await evalIntOn(dedicatedOnA.webView, "window.__testSendClicks")
      let groupSubmitsOnA = try await evalIntOn(dedicatedOnA.webView, "window.__testGroupMarkedSubmits")
      let newClicksOnA = try await evalIntOn(dedicatedOnA.webView, "window.__testNewChatClicks")
      let draftOnA = try await evalStringOn(dedicatedOnA.webView, "window.__testGetDraft()")

      if let mv = optionalMainView {
        let mvInputs = try await evalIntOn(mv.webView, "window.__testRawInputEvents")
        let mvSends = try await evalIntOn(mv.webView, "window.__testSendClicks")
        let mvDraft = try await evalStringOn(mv.webView, "window.__testGetDraft()")
        let expectedDraft = startupCase == .showingMainA ? "主窗口A未发送草稿" : "主窗口B未发送草稿"
        precondition(
          mvInputs == 0 && mvSends == 0 && mvDraft == expectedDraft,
          "Expected 0 touches on main window for \(startupCase.rawValue), got inputs=\(mvInputs), sends=\(mvSends), draft=\(mvDraft)"
        )
      }

      let afterDiskStore = try JSONDecoder().decode(
        MuseStoreFile.self,
        from: Data(contentsOf: rebuiltController.storeFileUrlForTesting)
      )
      let afterDiskGroup = afterDiskStore.groupChats.first(where: { $0.id == s5LegacyGroup.id })
      let afterDiskMsg = afterDiskGroup?.messages.first(where: { $0.id == caseMsgId })
      let expectedErr: String = (startupCase == .showingMainA)
        ? "目标线程属于主聊天，禁止旁聊复用"
        : GroupSession.unverifiedHistoricalBindingError
      precondition(
        step2Reply == nil &&
          rawInputsOnA == 0 &&
          fillsOnA == 0 &&
          sendsOnA == 0 &&
          groupSubmitsOnA == 0 &&
          newClicksOnA == 0 &&
          draftOnA.isEmpty &&
          afterDiskMsg?.status == "error" &&
          afterDiskMsg?.content == "" &&
          afterDiskMsg?.error == expectedErr &&
          afterDiskGroup?.threadBindings.map(\.threadUrl) == ["https://muse.ai/thread/main_legacy_a"] &&
          afterDiskStore.groupThreadLedger.threads.isEmpty,
        "Expected \(startupCase.rawValue) to fail closed with 0 inputs/submits/old-answer writes, preserve threadBindings clue, and write 0 bare ledger threads; got reply=\(String(describing: step2Reply)), inputs=\(rawInputsOnA), fills=\(fillsOnA), sends=\(sendsOnA), groupSubmits=\(groupSubmitsOnA), newClicks=\(newClicksOnA), diskStatus=\(String(describing: afterDiskMsg?.status)), diskContent=\(String(describing: afterDiskMsg?.content)), diskError=\(String(describing: afterDiskMsg?.error)), ledgerThreads=\(afterDiskStore.groupThreadLedger.threads)"
      )
      print("PASS WKWebView 5A-Step2 (\(startupCase.rawValue)): inputsOnA=0, groupSubmitsOnA=0, oldAnswerWrites=0, recoverable error persisted, clue preserved, ledgerThreads=0")
    }

    // -------------------------------------------------------------------------
    // 5B. Positive & Control Matrix (`正常首发`、`已确认旁聊重开`、`换话题`、`回执未明不补发`)
    //     judged by actual page landing point AND re-read disk JSON.
    // -------------------------------------------------------------------------
    let s5FetchStubJs = #"""
    (() => {
      window.__s5AllocThreadId = 'side_ctrl_topic0';
      window.__s5HistoryByThread = {};
      window.fetch = async function(input, init) {
        const rawUrl = typeof input === 'string' ? input : ((input && input.url) || '');
        const method = String((init && init.method) || (input && input.method) || 'GET').toUpperCase();
        let pathname = '/';
        try { pathname = new URL(rawUrl, location.origin).pathname; } catch (_) {}
        if (pathname === '/api/client-version' || pathname === '/api/auth/check') {
          return new Response('{}', { status: 200, headers: { 'Content-Type': 'application/json' } });
        }
        if (method === 'POST' && pathname === '/api/conversations') {
          const tid = String(window.__s5AllocThreadId || 'side_ctrl_topic0');
          return new Response(JSON.stringify({ id: tid, messages: [] }), {
            status: 201,
            headers: { 'Content-Type': 'application/json' }
          });
        }
        if (method === 'POST' && pathname === '/api/chat') {
          let bodyObj = {};
          try { bodyObj = JSON.parse(String((init && init.body) || '{}')); } catch (_) {}
          const tid = String(bodyObj.thread_id || 'side_ctrl_topic0');
          const turnIdx = Number(bodyObj.turn_index || 1);
          const uid = 'u_s5_' + turnIdx;
          const aid = 'a_s5_' + turnIdx;
          const prev = Array.isArray(window.__s5HistoryByThread[tid]) ? window.__s5HistoryByThread[tid].slice() : [];
          const withUser = prev.concat([{ id: uid, role: 'user' }]);
          window.__s5HistoryByThread[tid] = withUser.concat([{ id: aid, role: 'assistant' }]);
          const enc = new TextEncoder();
          const stream = new ReadableStream({
            start(ctrl) {
              ctrl.enqueue(enc.encode('data: ' + JSON.stringify({ thread_id: tid, messages: withUser }) + '\n\n'));
              ctrl.enqueue(enc.encode('data: ' + JSON.stringify({ type: 'content_block_delta', assistant_message_id: aid, delta: 'ok' }) + '\n\n'));
              ctrl.close();
            }
          });
          return new Response(stream, {
            status: 200,
            headers: { 'Content-Type': 'text/event-stream' }
          });
        }
        return new Response('{}', { status: 404, headers: { 'Content-Type': 'application/json' } });
      };
    })();
    """#

    let ctrlStoreDir = tempRoot.appendingPathComponent("s5b-controls-store", isDirectory: true)
    let s5CtrlGroup = GroupChatRecord(
      id: "g_s5_ctrl",
      name: "Review 6583614172 Control Group",
      members: [memberKey],
      createdAtMs: 1_700_000_006_000,
      messages: [],
      sharedContext: "",
      sharedSkills: [],
      memberRoles: [],
      workflowMode: "parallel",
      maxRelayHops: 2,
      threadBindings: []
    )

    // --- 5B-1: 正常首发 (Normal first send on unbound group) ---
    do {
      let ctrl1 = AppController(userDataDir: ctrlStoreDir, pocGroupWebViewEnabled: true)
      ctrl1.groupWakeSettleDelayNs = 10_000_000
      ctrl1.groupSendRetryDelayNs = 20_000_000
      ctrl1.groupPollIntervalNs = 25_000_000
      ctrl1.groupCreatePollIntervalNs = 15_000_000

      let ded1 = WarmMuseView(
        accountId: account.id,
        account: account,
        frame: viewFrame,
        controller: ctrl1,
        role: .group,
        websiteDataStoreOverride: .nonPersistent(),
        preInitUserScriptForTesting: s5FetchStubJs
      )
      let main1 = WarmMuseView(
        accountId: account.id,
        account: account,
        frame: viewFrame,
        controller: ctrl1,
        role: .main,
        websiteDataStoreOverride: .nonPersistent()
      )
      hostWindow.contentView?.addSubview(ded1.webView)
      hostWindow.contentView?.addSubview(main1.webView)
      let bridge1 = OfflineEventBridge()
      ded1.webView.configuration.userContentController.add(bridge1, name: "offlineEvent")
      defer {
        ded1.webView.configuration.userContentController.removeScriptMessageHandler(forName: "offlineEvent")
        ded1.webView.removeFromSuperview()
        main1.webView.removeFromSuperview()
      }

      ctrl1.configureOfflineTestEnvironment(
        account: account,
        group: s5CtrlGroup,
        dedicatedView: ded1,
        mainView: main1
      )
      ded1.webView.loadHTMLString(s5PageHtml, baseURL: URL(string: "https://muse.ai/thread/main_ctrl_chat")!)
      main1.webView.loadHTMLString(s5PageHtml, baseURL: URL(string: "https://muse.ai/thread/main_ctrl_chat")!)
      try await waitForOfflineViewReady(ded1, on: ctrl1, expectSessionSource: true)
      try await waitForOfflineViewReady(main1, on: ctrl1, expectSessionSource: true)

      let ans1 = "对照一正常首发旁聊回答。"
      _ = try await main1.webView.evaluateJavaScript("window.__testSetDraft('主窗口草稿_不可污染'); window.__testResetS5Counters(); true")
      _ = try await ded1.webView.evaluateJavaScript(
        """
        window.__testMode = 'official';
        window.__s5AllocThreadId = 'side_ctrl_topic0';
        window.__testNextCreatedTid = 'side_ctrl_topic0';
        window.__testTurnIndex = 1;
        window.__testReplyText = \(jsQuoted(ans1));
        window.__testResetS5Counters();
        true
        """
      )
      bridge1.onEvent = { body in
        if (body["type"] as? String) == "s5_rows_mounted",
           let expectedTail = body["tailId"] as? String,
           let tid = body["threadId"] as? String {
          Task { @MainActor in
            for _ in 0..<200 {
              let tail = ctrl1.ledgerSnapshotForTesting.threads
                .first(where: { $0.threadId == tid })?.confirmedBoundary?.tailId
              if tail == expectedTail { break }
              try? await Task.sleep(nanoseconds: 10_000_000)
            }
            _ = try? await ded1.webView.evaluateJavaScript("window.__testAdvanceClock(25000); true")
          }
        }
      }

      prepareIndependentQuestionTurn(
        on: ctrl1,
        groupId: s5CtrlGroup.id,
        userRowId: "u_s5_ctrl_1",
        prompt: "对照一正常首发问题",
        assistantMessage: GroupChatMessage(
          id: "m_s5_ctrl_1",
          role: "assistant",
          sender: memberKey,
          senderName: account.alias,
          content: "",
          createdAtMs: 1_700_000_006_010,
          status: "queued",
          targets: [memberKey],
          error: nil,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      let r1 = await ctrl1.runOfflineSingleMemberTurnForTesting(
        groupId: s5CtrlGroup.id,
        member: eligibleMember,
        msgId: "m_s5_ctrl_1",
        rawContent: "对照一正常首发问题"
      )
      let newClicks1 = try await evalIntOn(ded1.webView, "window.__testNewChatClicks")
      let sideSubmits1 = try await evalIntOn(ded1.webView, "window.__testSubmitsForThread('side_ctrl_topic0')")
      let mainOnDedSubmits1 = try await evalIntOn(ded1.webView, "window.__testSubmitsForThread('main_ctrl_chat')")
      let mainWinInputs1 = try await evalIntOn(main1.webView, "window.__testRawInputEvents")
      let mainWinSends1 = try await evalIntOn(main1.webView, "window.__testSendClicks")
      let mainWinDraft1 = try await evalStringOn(main1.webView, "window.__testGetDraft()")

      let disk1 = try JSONDecoder().decode(MuseStoreFile.self, from: Data(contentsOf: ctrl1.storeFileUrlForTesting))
      let diskGroup1 = disk1.groupChats.first(where: { $0.id == s5CtrlGroup.id })
      let diskMsg1 = diskGroup1?.messages.first(where: { $0.id == "m_s5_ctrl_1" })
      let diskThread1 = disk1.groupThreadLedger.threads.first(where: { $0.threadId == "side_ctrl_topic0" })
      precondition(
        r1 == ans1 &&
          newClicks1 == 1 &&
          sideSubmits1 == 1 &&
          mainOnDedSubmits1 == 0 &&
          mainWinInputs1 == 0 &&
          mainWinSends1 == 0 &&
          mainWinDraft1 == "主窗口草稿_不可污染" &&
          diskMsg1?.status == "done" &&
          diskMsg1?.content == ans1 &&
          diskGroup1?.threadBindings.map(\.threadUrl) == ["https://muse.ai/thread/side_ctrl_topic0"] &&
          diskThread1?.confirmedBoundary?.userId == "u_s5_1" &&
          diskThread1?.confirmedBoundary?.assistantIds == ["a_s5_1"],
        "Expected 5B-1 normal first send to land once on side_ctrl_topic0 and persist confirmed boundary to disk"
      )
      print("PASS WKWebView 5B-1 (正常首发): newClicks=1, sideSubmits=1, mainInputs=0, confirmed boundary persisted on disk")
    }

    // --- 5B-2 (`已确认旁聊重开`) & 5B-3 (`换话题`) & 5B-4 Step 1 (persist unsettled turn) ---
    do {
      // Rebuild brand-new AppController reading 5B-1's disk file directly (with main window on another session B):
      let ctrl2 = AppController(userDataDir: ctrlStoreDir, pocGroupWebViewEnabled: true)
      ctrl2.groupWakeSettleDelayNs = 10_000_000
      ctrl2.groupSendRetryDelayNs = 20_000_000
      ctrl2.groupPollIntervalNs = 25_000_000
      ctrl2.groupCreatePollIntervalNs = 15_000_000

      let ded2 = WarmMuseView(
        accountId: account.id,
        account: account,
        frame: viewFrame,
        controller: ctrl2,
        role: .group,
        websiteDataStoreOverride: .nonPersistent(),
        preInitUserScriptForTesting: s5FetchStubJs
      )
      let main2 = WarmMuseView(
        accountId: account.id,
        account: account,
        frame: viewFrame,
        controller: ctrl2,
        role: .main,
        websiteDataStoreOverride: .nonPersistent()
      )
      hostWindow.contentView?.addSubview(ded2.webView)
      hostWindow.contentView?.addSubview(main2.webView)
      let bridge2 = OfflineEventBridge()
      ded2.webView.configuration.userContentController.add(bridge2, name: "offlineEvent")
      defer {
        ded2.webView.configuration.userContentController.removeScriptMessageHandler(forName: "offlineEvent")
        ded2.webView.removeFromSuperview()
        main2.webView.removeFromSuperview()
      }

      ded2.webView.loadHTMLString(s5PageHtml, baseURL: URL(string: "https://muse.ai/thread/side_ctrl_topic0")!)
      main2.webView.loadHTMLString(s5PageHtml, baseURL: URL(string: "https://muse.ai/thread/main_other_b")!)
      try await waitForOfflineViewReady(ded2, on: ctrl2, expectSessionSource: true)
      try await waitForOfflineViewReady(main2, on: ctrl2, expectSessionSource: true)
      ctrl2.attachOfflineViewsForTesting(accountId: account.id, dedicatedView: ded2, mainView: main2)

      let ans2 = "对照二已确认旁聊重开第二轮回答。"
      _ = try await main2.webView.evaluateJavaScript("window.__testSetDraft('主窗口B草稿'); window.__testResetS5Counters(); true")
      _ = try await ded2.webView.evaluateJavaScript(
        """
        window.__testMode = 'official';
        window.__s5HistoryByThread['side_ctrl_topic0'] = [
          { id: 'u_s5_1', role: 'user' },
          { id: 'a_s5_1', role: 'assistant' }
        ];
        window.__testMountRow('u_s5_1', 'user', '对照一正常首发问题');
        window.__testMountRow('a_s5_1', 'assistant', '对照一正常首发旁聊回答。');
        window.__testTurnIndex = 2;
        window.__testReplyText = \(jsQuoted(ans2));
        window.__testResetS5Counters();
        true
        """
      )

      var unsettledSubmittedSignal = false
      bridge2.onEvent = { body in
        let evType = (body["type"] as? String) ?? ""
        if evType == "s5_rows_mounted",
           let expectedTail = body["tailId"] as? String,
           let tid = body["threadId"] as? String {
          Task { @MainActor in
            for _ in 0..<200 {
              let tail = ctrl2.ledgerSnapshotForTesting.threads
                .first(where: { $0.threadId == tid })?.confirmedBoundary?.tailId
              if tail == expectedTail { break }
              try? await Task.sleep(nanoseconds: 10_000_000)
            }
            _ = try? await ded2.webView.evaluateJavaScript("window.__testAdvanceClock(25000); true")
          }
        } else if evType == "s5_unsettled_submitted" {
          unsettledSubmittedSignal = true
        }
      }

      prepareIndependentQuestionTurn(
        on: ctrl2,
        groupId: s5CtrlGroup.id,
        userRowId: "u_s5_ctrl_2",
        prompt: "对照二重开复用问题",
        assistantMessage: GroupChatMessage(
          id: "m_s5_ctrl_2",
          role: "assistant",
          sender: memberKey,
          senderName: account.alias,
          content: "",
          createdAtMs: 1_700_000_006_020,
          status: "queued",
          targets: [memberKey],
          error: nil,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      let r2 = await ctrl2.runOfflineSingleMemberTurnForTesting(
        groupId: s5CtrlGroup.id,
        member: eligibleMember,
        msgId: "m_s5_ctrl_2",
        rawContent: "对照二重开复用问题"
      )
      let newClicks2 = try await evalIntOn(ded2.webView, "window.__testNewChatClicks")
      let sideSubmits2 = try await evalIntOn(ded2.webView, "window.__testSubmitsForThread('side_ctrl_topic0')")
      let mainInputs2 = try await evalIntOn(main2.webView, "window.__testRawInputEvents")
      let mainSends2 = try await evalIntOn(main2.webView, "window.__testSendClicks")

      let disk2 = try JSONDecoder().decode(MuseStoreFile.self, from: Data(contentsOf: ctrl2.storeFileUrlForTesting))
      let diskGroup2 = disk2.groupChats.first(where: { $0.id == s5CtrlGroup.id })
      let diskMsg1After2 = diskGroup2?.messages.first(where: { $0.id == "m_s5_ctrl_1" })
      let diskMsg2After2 = diskGroup2?.messages.first(where: { $0.id == "m_s5_ctrl_2" })
      let diskThread2 = disk2.groupThreadLedger.threads.first(where: { $0.threadId == "side_ctrl_topic0" })
      precondition(
        r2 == ans2 &&
          newClicks2 == 0 &&
          sideSubmits2 == 1 &&
          mainInputs2 == 0 &&
          mainSends2 == 0 &&
          diskMsg1After2?.status == "done" &&
          diskMsg1After2?.content == "对照一正常首发旁聊回答。" &&
          diskMsg2After2?.status == "done" &&
          diskMsg2After2?.content == ans2 &&
          diskThread2?.confirmedBoundary?.userId == "u_s5_2" &&
          diskThread2?.confirmedBoundary?.assistantIds == ["a_s5_2"],
        "Expected 5B-2 confirmed side-chat reopen after controller restart to reuse side_ctrl_topic0 once and persist both answers on disk"
      )
      print("PASS WKWebView 5B-2 (已确认旁聊重开): rebuilt controller reused side_ctrl_topic0 once (newClicks=0, submits=1) with both Turn 1 & Turn 2 answers persisted on disk")

      // --- 5B-3: 换话题 (`startGroupNewTopic` -> retires `side_ctrl_topic0`, creates & lands on `side_ctrl_topic1`) ---
      try await ctrl2.startGroupNewTopicForTesting(groupId: s5CtrlGroup.id)
      let diskAfterTopicReset = try JSONDecoder().decode(
        MuseStoreFile.self,
        from: Data(contentsOf: ctrl2.storeFileUrlForTesting)
      )
      let retiredTopic0 = diskAfterTopicReset.groupThreadLedger.threads.first(where: { $0.threadId == "side_ctrl_topic0" })
      precondition(
        diskAfterTopicReset.groupThreadLedger.topicEpochs[s5CtrlGroup.id] == 1 &&
          retiredTopic0?.retired == true &&
          (diskAfterTopicReset.groupChats.first(where: { $0.id == s5CtrlGroup.id })?.threadBindings.isEmpty == true),
        "Expected startGroupNewTopic to advance topicEpoch to 1, retire side_ctrl_topic0, and clear threadBindings on disk"
      )

      let ans3 = "对照三换话题新旁聊首轮回答。"
      _ = try await ded2.webView.evaluateJavaScript(
        """
        window.__testMode = 'official';
        window.__s5AllocThreadId = 'side_ctrl_topic1';
        window.__testNextCreatedTid = 'side_ctrl_topic1';
        window.__testTurnIndex = 3;
        window.__testReplyText = \(jsQuoted(ans3));
        window.__testResetS5Counters();
        true
        """
      )
      prepareIndependentQuestionTurn(
        on: ctrl2,
        groupId: s5CtrlGroup.id,
        userRowId: "u_s5_ctrl_3",
        prompt: "对照三换话题首问",
        assistantMessage: GroupChatMessage(
          id: "m_s5_ctrl_3",
          role: "assistant",
          sender: memberKey,
          senderName: account.alias,
          content: "",
          createdAtMs: 1_700_000_006_030,
          status: "queued",
          targets: [memberKey],
          error: nil,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      let r3 = await ctrl2.runOfflineSingleMemberTurnForTesting(
        groupId: s5CtrlGroup.id,
        member: eligibleMember,
        msgId: "m_s5_ctrl_3",
        rawContent: "对照三换话题首问"
      )
      let newClicks3 = try await evalIntOn(ded2.webView, "window.__testNewChatClicks")
      let oldTopicInputs3 = try await evalIntOn(ded2.webView, "window.__testInputsForThread('side_ctrl_topic0')")
      let oldTopicSubmits3 = try await evalIntOn(ded2.webView, "window.__testSubmitsForThread('side_ctrl_topic0')")
      let newTopicSubmits3 = try await evalIntOn(ded2.webView, "window.__testSubmitsForThread('side_ctrl_topic1')")

      let disk3 = try JSONDecoder().decode(MuseStoreFile.self, from: Data(contentsOf: ctrl2.storeFileUrlForTesting))
      let diskGroup3 = disk3.groupChats.first(where: { $0.id == s5CtrlGroup.id })
      let diskMsg3 = diskGroup3?.messages.first(where: { $0.id == "m_s5_ctrl_3" })
      let diskTopic0After3 = disk3.groupThreadLedger.threads.first(where: { $0.threadId == "side_ctrl_topic0" })
      let diskTopic1After3 = disk3.groupThreadLedger.threads.first(where: { $0.threadId == "side_ctrl_topic1" })
      precondition(
        r3 == ans3 &&
          newClicks3 == 1 &&
          oldTopicInputs3 == 0 &&
          oldTopicSubmits3 == 0 &&
          newTopicSubmits3 == 1 &&
          diskMsg3?.status == "done" &&
          diskMsg3?.content == ans3 &&
          diskGroup3?.threadBindings.map(\.threadUrl) == ["https://muse.ai/thread/side_ctrl_topic1"] &&
          diskTopic0After3?.retired == true &&
          diskTopic1After3?.retired == false &&
          diskTopic1After3?.ownerTopicEpoch == 1 &&
          diskTopic1After3?.confirmedBoundary?.userId == "u_s5_3",
        "Expected 5B-3 topic switch to leave 0 inputs/submits on retired side_ctrl_topic0 and bind/confirm side_ctrl_topic1 on disk"
      )
      print("PASS WKWebView 5B-3 (换话题): oldTopicInputs=0, oldTopicSubmits=0, newClicks=1, newTopicSubmits=1, retired & new boundaries persisted on disk")

      // --- 5B-4 Step 1: Submit Turn 4 on `side_ctrl_topic1` with no server/DOM receipt, stop local collection so unsettled `pendingAttempt` remains persisted on disk ---
      _ = try await ded2.webView.evaluateJavaScript(
        """
        window.__testMode = 'unsettled_no_receipt';
        window.__testResetS5Counters();
        true
        """
      )
      prepareIndependentQuestionTurn(
        on: ctrl2,
        groupId: s5CtrlGroup.id,
        userRowId: "u_s5_ctrl_4",
        prompt: "对照四已提交但回执未明原问",
        assistantMessage: GroupChatMessage(
          id: "m_s5_ctrl_4_unsettled",
          role: "assistant",
          sender: memberKey,
          senderName: account.alias,
          content: "",
          createdAtMs: 1_700_000_006_040,
          status: "queued",
          targets: [memberKey],
          error: nil,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      let unsettledTask = Task { @MainActor in
        await ctrl2.runOfflineSingleMemberTurnForTesting(
          groupId: s5CtrlGroup.id,
          member: eligibleMember,
          msgId: "m_s5_ctrl_4_unsettled",
          rawContent: "对照四已提交但回执未明原问"
        )
      }
      for _ in 0..<200 {
        if unsettledSubmittedSignal,
           ctrl2.ledgerSnapshotForTesting.threads
             .first(where: { $0.threadId == "side_ctrl_topic1" })?.pendingAttempt != nil {
          break
        }
        try await Task.sleep(nanoseconds: 15_000_000)
      }
      ctrl2.stopOfflineMessageForTesting(groupId: s5CtrlGroup.id, messageId: "m_s5_ctrl_4_unsettled")
      _ = await unsettledTask.value

      let diskBeforeUnsettledRestart = try JSONDecoder().decode(
        MuseStoreFile.self,
        from: Data(contentsOf: ctrl2.storeFileUrlForTesting)
      )
      let unsettledDiskRec = diskBeforeUnsettledRestart.groupThreadLedger.threads
        .first(where: { $0.threadId == "side_ctrl_topic1" })
      precondition(
        unsettledDiskRec?.pendingAttempt != nil &&
          unsettledDiskRec?.pendingAttempt?.baselineIds == ["u_s5_3", "a_s5_3"],
        "Expected unsettled Turn 4 pendingAttempt to be persisted on disk before restart"
      )
    }

    // --- 5B-4 Step 2 (`回执未明不补发`): Rebuild fresh AppController from disk and attempt send while Turn 4 receipt is still unknown -> read-only reconciliation ONLY, 0 inputs, 0 resends! ---
    do {
      let ctrl3 = AppController(userDataDir: ctrlStoreDir, pocGroupWebViewEnabled: true)
      ctrl3.groupWakeSettleDelayNs = 10_000_000
      ctrl3.groupSendRetryDelayNs = 20_000_000
      ctrl3.groupPollIntervalNs = 25_000_000
      ctrl3.groupCreatePollIntervalNs = 15_000_000

      let ded3 = WarmMuseView(
        accountId: account.id,
        account: account,
        frame: viewFrame,
        controller: ctrl3,
        role: .group,
        websiteDataStoreOverride: .nonPersistent(),
        preInitUserScriptForTesting: s5FetchStubJs
      )
      hostWindow.contentView?.addSubview(ded3.webView)
      defer { ded3.webView.removeFromSuperview() }

      ded3.webView.loadHTMLString(s5PageHtml, baseURL: URL(string: "https://muse.ai/thread/side_ctrl_topic1")!)
      try await waitForOfflineViewReady(ded3, on: ctrl3, expectSessionSource: true)
      ctrl3.attachOfflineViewsForTesting(accountId: account.id, dedicatedView: ded3, mainView: nil)

      _ = try await ded3.webView.evaluateJavaScript(
        """
        window.__testMode = 'passive';
        window.__testMountRow('u_s5_3', 'user', '对照三换话题首问');
        window.__testMountRow('a_s5_3', 'assistant', '对照三换话题新旁聊首轮回答。');
        window.__testResetS5Counters();
        true
        """
      )

      prepareIndependentQuestionTurn(
        on: ctrl3,
        groupId: s5CtrlGroup.id,
        userRowId: "u_s5_ctrl_5_retry",
        prompt: "回执未明期间禁止自动补发或再次提交",
        assistantMessage: GroupChatMessage(
          id: "m_s5_ctrl_5_no_resend",
          role: "assistant",
          sender: memberKey,
          senderName: account.alias,
          content: "",
          createdAtMs: 1_700_000_006_050,
          status: "queued",
          targets: [memberKey],
          error: nil,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      let r4 = await ctrl3.runOfflineSingleMemberTurnForTesting(
        groupId: s5CtrlGroup.id,
        member: eligibleMember,
        msgId: "m_s5_ctrl_5_no_resend",
        rawContent: "回执未明期间禁止自动补发或再次提交"
      )
      let rawInputs4 = try await evalIntOn(ded3.webView, "window.__testRawInputEvents")
      let fills4 = try await evalIntOn(ded3.webView, "window.__testComposerFills")
      let sends4 = try await evalIntOn(ded3.webView, "window.__testSendClicks")
      let newClicks4 = try await evalIntOn(ded3.webView, "window.__testNewChatClicks")
      let submitsOnTopic1 = try await evalIntOn(ded3.webView, "window.__testSubmitsForThread('side_ctrl_topic1')")

      let disk4 = try JSONDecoder().decode(MuseStoreFile.self, from: Data(contentsOf: ctrl3.storeFileUrlForTesting))
      let diskGroup4 = disk4.groupChats.first(where: { $0.id == s5CtrlGroup.id })
      let diskMsg4 = diskGroup4?.messages.first(where: { $0.id == "m_s5_ctrl_5_no_resend" })
      let diskThread4 = disk4.groupThreadLedger.threads.first(where: { $0.threadId == "side_ctrl_topic1" })
      precondition(
        r4 == nil &&
          rawInputs4 == 0 &&
          fills4 == 0 &&
          sends4 == 0 &&
          newClicks4 == 0 &&
          submitsOnTopic1 == 0 &&
          diskMsg4?.status == "error" &&
          diskMsg4?.content == "" &&
          (diskMsg4?.error?.contains("上一轮发送回执未确认") == true) &&
          diskThread4?.pendingAttempt != nil,
        "Expected 5B-4 unsettled receipt after restart to run read-only reconciliation only with 0 inputs, 0 resends, 0 old-answer writes, and unsettled pendingAttempt preserved on disk"
      )
      print("PASS WKWebView 5B-4 (回执未明不补发): rebuilt controller entered read-only reconciliation only (inputs=0, fills=0, sends=0, oldAnswerWrites=0, pendingAttempt preserved on disk)")
    }

    // =========================================================================
    // 6. Review #6584226577: Candidate Ordinary Startup Regression
    //    (NO mode parameter, NO environment variable; explicit PoC-off control;
    //     13-member Commander 1.3s delayed new-chat entry + summary + 2-round
    //     continuation + retry + unconfirmed/unsettled fail-closed; page-switch
    //     retry, delayed click, and Enter fallback leaving main chat untouched
    //     with 0 inputs, 0 submits, 0 Enter events, and draft + attachment intact).
    // =========================================================================
    let s6FetchStubJs = #"""
    (() => {
      window.__s6AllocThreadId = window.__s6AllocThreadId || 'side_s6_default';
      window.__s6HistoryByThread = window.__s6HistoryByThread || {};
      window.fetch = async function(input, init) {
        const rawUrl = typeof input === 'string' ? input : ((input && input.url) || '');
        const method = String((init && init.method) || (input && input.method) || 'GET').toUpperCase();
        let pathname = '/';
        try { pathname = new URL(rawUrl, location.origin).pathname; } catch (_) {}
        if (pathname === '/api/client-version' || pathname === '/api/auth/check') {
          return new Response('{}', { status: 200, headers: { 'Content-Type': 'application/json' } });
        }
        if (method === 'POST' && pathname === '/api/conversations') {
          const tid = String(window.__s6AllocThreadId || 'side_s6_default');
          return new Response(JSON.stringify({ id: tid, messages: [] }), {
            status: 201,
            headers: { 'Content-Type': 'application/json' }
          });
        }
        if (method === 'POST' && pathname === '/api/chat') {
          let bodyObj = {};
          try { bodyObj = JSON.parse(String((init && init.body) || '{}')); } catch (_) {}
          const tid = String(bodyObj.thread_id || 'side_s6_default');
          const turnIdx = Number(bodyObj.turn_index || 1);
          const uid = 'u_' + tid + '_' + turnIdx;
          const aid = 'a_' + tid + '_' + turnIdx;
          const prev = Array.isArray(window.__s6HistoryByThread[tid]) ? window.__s6HistoryByThread[tid].slice() : [];
          const withUser = prev.concat([{ id: uid, role: 'user' }]);
          window.__s6HistoryByThread[tid] = withUser.concat([{ id: aid, role: 'assistant' }]);
          const enc = new TextEncoder();
          const stream = new ReadableStream({
            start(ctrl) {
              ctrl.enqueue(enc.encode('data: ' + JSON.stringify({ thread_id: tid, messages: withUser }) + '\n\n'));
              ctrl.enqueue(enc.encode('data: ' + JSON.stringify({ type: 'content_block_delta', assistant_message_id: aid, delta: 'ok' }) + '\n\n'));
              ctrl.close();
            }
          });
          return new Response(stream, {
            status: 200,
            headers: { 'Content-Type': 'text/event-stream' }
          });
        }
        return new Response('{}', { status: 404, headers: { 'Content-Type': 'application/json' } });
      };
    })();
    """#

    let s6PageTemplate = #"""
    <!doctype html>
    <html>
    <head>
      <meta charset="utf-8">
      <title>Candidate Startup Harness</title>
      <style>
        body { margin: 0; padding: 16px; font-family: sans-serif; width: 1040px; min-height: 800px; }
        header { height: 48px; margin-bottom: 12px; }
        #new-chat { width: 160px; height: 36px; display: inline-block; }
        main { width: 1000px; min-height: 700px; display: block; }
        #feed { width: 960px; min-height: 500px; display: block; padding: 8px; }
        article { width: 900px; min-height: 44px; margin: 8px 0; padding: 8px; display: block; }
        form { width: 960px; height: 110px; display: block; margin-top: 12px; }
        #att-chip { min-height: 18px; font-size: 12px; }
        #composer { width: 760px; height: 64px; display: inline-block; }
        #send { width: 88px; height: 44px; display: inline-block; }
      </style>
    </head>
    <body>
      <header>
        <button id="new-chat" type="button" aria-label="建立副聊天室">+ 副聊天室</button>
      </header>
      <main role="main">
        <div id="feed" data-testid="message-list"></div>
        <form id="composer-form" onsubmit="return false;">
          <input id="file-in" type="file" multiple style="width:2px;height:2px;opacity:0.01;">
          <div id="att-chip" data-att-name=""></div>
          <textarea id="composer" placeholder="Message Muse"></textarea>
          <button id="send" type="button" aria-label="Send">Send</button>
        </form>
      </main>
      <script>
        (() => {
          let clockOffsetMs = 0;
          const origNow = Date.now.bind(Date);
          Date.now = () => origNow() + clockOffsetMs;
          window.__testAdvanceClock = (ms) => { clockOffsetMs += Number(ms || 0); };

          const feed = document.getElementById('feed');
          const newBtn = document.getElementById('new-chat');
          const fileIn = document.getElementById('file-in');
          const attChip = document.getElementById('att-chip');
          const composer = document.getElementById('composer');
          const sendBtn = document.getElementById('send');

          const delayNewChatMs = Number(__DELAY_NEW_CHAT_MS__);
          window.__s6AllocThreadId = __ALLOC_TID_JSON__;
          window.__testNextCreatedTid = __ALLOC_TID_JSON__;
          window.__testMode = __INITIAL_MODE_JSON__;
          window.__hazardMode = '';
          window.__sawNoComposerAttempt = false;
          window.__s6TurnSeqByThread = {};
          window.__testReplyPrefix = __REPLY_PREFIX_JSON__;

          if (delayNewChatMs > 0) {
            newBtn.style.display = 'none';
            window.__newChatRevealed = false;
            setTimeout(() => {
              newBtn.style.display = 'inline-block';
              window.__newChatRevealed = true;
            }, delayNewChatMs);
          } else {
            window.__newChatRevealed = true;
          }

          const curTid = () => {
            const m = String(location.pathname || '').match(/^\/(?:thread|c|chat|s)\/([^/?#]+)/);
            return m ? m[1] : '_root';
          };

          const taProto = HTMLTextAreaElement.prototype;
          const origDesc = Object.getOwnPropertyDescriptor(taProto, 'value');
          const origSet = origDesc && typeof origDesc.set === 'function'
            ? origDesc.set
            : function(v) { this.textContent = v; };

          let suppressCounterMutations = false;
          let lastObservedVal = '';
          window.__testNewChatClicks = 0;
          window.__testComposerFills = 0;
          window.__testRawInputEvents = 0;
          window.__testSendClicks = 0;
          window.__testEnterKeyEvents = 0;
          window.__testFileChanges = 0;
          window.__testInputsByThread = {};
          window.__testSubmitsByThread = {};
          window.__testEntersByThread = {};
          window.__testFileChangesByThread = {};

          const recordFillTransition = (nextVal) => {
            if (suppressCounterMutations) return;
            const s = String(nextVal || '');
            if (s.length > 0 && s !== lastObservedVal) {
              window.__testComposerFills += 1;
            }
            lastObservedVal = s;
          };

          if (origDesc && typeof origDesc.get === 'function' && typeof origDesc.set === 'function') {
            Object.defineProperty(composer, 'value', {
              configurable: true,
              enumerable: true,
              get() { return origDesc.get.call(this); },
              set(v) { origDesc.set.call(this, v); recordFillTransition(v); }
            });
            Object.defineProperty(taProto, 'value', {
              configurable: true,
              enumerable: origDesc.enumerable,
              get() { return origDesc.get.call(this); },
              set(v) { origDesc.set.call(this, v); if (this === composer) recordFillTransition(v); }
            });
          }

          window.__testMountRow = (id, role, text) => {
            const art = document.createElement('article');
            art.setAttribute('data-message-id', id);
            art.setAttribute('data-message-author-role', role);
            if (role === 'user') {
              const p = document.createElement('p');
              p.textContent = text;
              art.appendChild(p);
            } else {
              const d = document.createElement('div');
              d.className = 'prose';
              d.textContent = text;
              art.appendChild(d);
            }
            feed.appendChild(art);
          };

          window.__testResetS6Counters = () => {
            window.__testNewChatClicks = 0;
            window.__testComposerFills = 0;
            window.__testRawInputEvents = 0;
            window.__testSendClicks = 0;
            window.__testEnterKeyEvents = 0;
            window.__testFileChanges = 0;
            window.__testInputsByThread = {};
            window.__testSubmitsByThread = {};
            window.__testEntersByThread = {};
            window.__testFileChangesByThread = {};
            lastObservedVal = origDesc ? origDesc.get.call(composer) : (composer.value || '');
          };

          window.__testInputsForThread = (tid) => Number(window.__testInputsByThread[tid] || 0);
          window.__testSubmitsForThread = (tid) => Number(window.__testSubmitsByThread[tid] || 0);
          window.__testEntersForThread = (tid) => Number(window.__testEntersByThread[tid] || 0);
          window.__testFileChangesForThread = (tid) => Number(window.__testFileChangesByThread[tid] || 0);

          window.__testSeedMainDraftAndAttachment = (draftText, fileName) => {
            suppressCounterMutations = true;
            try {
              origSet.call(composer, String(draftText || ''));
              lastObservedVal = String(draftText || '');
              const dt = new DataTransfer();
              dt.items.add(new File([new Uint8Array([137, 80, 78, 71])], String(fileName || 'draft.png'), { type: 'image/png' }));
              fileIn.files = dt.files;
              attChip.setAttribute('data-att-name', String(fileName || 'draft.png'));
              attChip.textContent = String(fileName || 'draft.png');
            } finally {
              suppressCounterMutations = false;
            }
          };

          window.__testSwitchToMainChatWithDraftAndAttachment = (mainTid, draftText, fileName) => {
            history.pushState({}, '', '/thread/' + String(mainTid));
            composer.style.display = 'inline-block';
            sendBtn.style.display = 'inline-block';
            sendBtn.disabled = false;
            window.__testSeedMainDraftAndAttachment(draftText, fileName);
          };

          window.__testVerifyMainDraftAndAttachment = (expectedDraft, expectedFileName) => {
            const curVal = origDesc ? origDesc.get.call(composer) : (composer.value || '');
            const hasExactDraft = curVal === String(expectedDraft);
            const hasExactFile = Boolean(
              fileIn.files &&
              fileIn.files.length === 1 &&
              fileIn.files[0] &&
              fileIn.files[0].name === String(expectedFileName)
            );
            const hasExactChip = Boolean(
              attChip &&
              attChip.isConnected &&
              attChip.getAttribute('data-att-name') === String(expectedFileName) &&
              attChip.textContent === String(expectedFileName)
            );
            return hasExactDraft && hasExactFile && hasExactChip;
          };

          const origJsonStringify = JSON.stringify.bind(JSON);
          JSON.stringify = function(val, ...rest) {
            if (val && typeof val === 'object' && val.status === 'no_composer' &&
                window.__hazardMode === 'no_composer_then_switch' && !window.__sawNoComposerAttempt) {
              window.__sawNoComposerAttempt = true;
              const targetMain = String(window.__hazardMainTid || 'main_s6c');
              const targetDraft = String(window.__hazardMainDraft || '主聊重要草稿_切勿覆盖');
              const targetFile = String(window.__hazardMainFile || 'main-draft-spec.png');
              queueMicrotask(() => {
                window.__testSwitchToMainChatWithDraftAndAttachment(targetMain, targetDraft, targetFile);
              });
            }
            return origJsonStringify(val, ...rest);
          };

          fileIn.addEventListener('change', () => {
            if (suppressCounterMutations) return;
            window.__testFileChanges += 1;
            const tid = curTid();
            window.__testFileChangesByThread[tid] = Number(window.__testFileChangesByThread[tid] || 0) + 1;
          });

          composer.addEventListener('paste', () => {
            if (suppressCounterMutations) return;
            window.__testFileChanges += 1;
            const tid = curTid();
            window.__testFileChangesByThread[tid] = Number(window.__testFileChangesByThread[tid] || 0) + 1;
          });

          ['keydown', 'keypress', 'keyup'].forEach((evName) => {
            composer.addEventListener(evName, (ev) => {
              if (ev.key === 'Enter' || ev.code === 'Enter' || ev.keyCode === 13) {
                window.__testEnterKeyEvents += 1;
                const tid = curTid();
                window.__testEntersByThread[tid] = Number(window.__testEntersByThread[tid] || 0) + 1;
              }
            });
          });

          composer.addEventListener('input', () => {
            if (suppressCounterMutations) return;
            window.__testRawInputEvents += 1;
            const tid = curTid();
            window.__testInputsByThread[tid] = Number(window.__testInputsByThread[tid] || 0) + 1;
            recordFillTransition(origDesc ? origDesc.get.call(composer) : (composer.value || ''));
            if (window.__hazardMode === 'switch_before_delayed_click' ||
                window.__hazardMode === 'switch_before_enter_fallback') {
              const modeNow = window.__hazardMode;
              window.__hazardMode = modeNow + '_armed';
              const targetMain = String(window.__hazardMainTid || 'main_s6c');
              const targetDraft = String(window.__hazardMainDraft || '主聊重要草稿_切勿覆盖');
              const targetFile = String(window.__hazardMainFile || 'main-draft-spec.png');
              setTimeout(() => {
                window.__testSwitchToMainChatWithDraftAndAttachment(targetMain, targetDraft, targetFile);
                if (modeNow === 'switch_before_enter_fallback') {
                  sendBtn.disabled = true;
                }
              }, 20);
            }
          });

          newBtn.addEventListener('click', () => {
            window.__testNewChatClicks += 1;
            const targetTid = String(window.__testNextCreatedTid || 'side_s6_default');
            if (window.__testMode === 'url_only_unverified') {
              feed.innerHTML = '';
              history.pushState({}, '', '/thread/' + targetTid);
              return;
            }
            if (window.__testMode === 'official') {
              window.__s6AllocThreadId = targetTid;
              window.fetch('/api/conversations', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: '{}'
              }).then(() => {
                feed.innerHTML = '';
                history.pushState({}, '', '/thread/' + targetTid);
              });
            }
          });

          sendBtn.addEventListener('click', () => {
            window.__testSendClicks += 1;
            const text = String(origDesc ? origDesc.get.call(composer) : (composer.value || ''));
            const tid = curTid();
            window.__testSubmitsByThread[tid] = Number(window.__testSubmitsByThread[tid] || 0) + 1;

            if (window.__hazardMode === 'first_click_no_receipt_then_switch') {
              window.__hazardMode = 'first_click_no_receipt_switched';
              const targetMain = String(window.__hazardMainTid || 'main_s6c');
              const targetDraft = String(window.__hazardMainDraft || '主聊超过二十字的重要长草稿_绝不可被450ms回车误提交');
              const targetFile = String(window.__hazardMainFile || 'main-draft-spec.png');
              window.__testSwitchToMainChatWithDraftAndAttachment(targetMain, targetDraft, targetFile);
              try {
                window.webkit.messageHandlers.offlineEvent.postMessage({
                  type: 's6_unsettled_submitted',
                  threadId: tid
                });
              } catch (_) {}
              return;
            }

            suppressCounterMutations = true;
            origSet.call(composer, '');
            lastObservedVal = '';
            suppressCounterMutations = false;

            if (window.__testMode === 'unsettled_no_receipt') {
              try {
                window.webkit.messageHandlers.offlineEvent.postMessage({
                  type: 's6_unsettled_submitted',
                  threadId: tid
                });
              } catch (_) {}
              return;
            }

            if (window.__testMode === 'official') {
              const nextSeq = Number(window.__s6TurnSeqByThread[tid] || 0) + 1;
              window.__s6TurnSeqByThread[tid] = nextSeq;
              const uid = 'u_' + tid + '_' + nextSeq;
              const aid = 'a_' + tid + '_' + nextSeq;
              const ans = String(window.__testReplyPrefix || '旁聊回复') + '#' + nextSeq;
              window.fetch('/api/chat', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ thread_id: tid, turn_index: nextSeq })
              }).then(() => {
                window.__testMountRow(uid, 'user', text);
                window.__testMountRow(aid, 'assistant', ans);
                try {
                  window.webkit.messageHandlers.offlineEvent.postMessage({
                    type: 's6_rows_mounted',
                    threadId: tid,
                    tailId: aid
                  });
                } catch (_) {}
              });
            }
          });
        })();
      </script>
    </body>
    </html>
    """#

    func makeS6PageHtml(
      allocTid: String,
      delayNewChatMs: Int = 0,
      initialMode: String = "official",
      replyPrefix: String = "专用旁聊完成"
    ) -> String {
      s6PageTemplate
        .replacingOccurrences(of: "__DELAY_NEW_CHAT_MS__", with: "\(delayNewChatMs)")
        .replacingOccurrences(of: "__ALLOC_TID_JSON__", with: jsQuoted(allocTid))
        .replacingOccurrences(of: "__INITIAL_MODE_JSON__", with: jsQuoted(initialMode))
        .replacingOccurrences(of: "__REPLY_PREFIX_JSON__", with: jsQuoted(replyPrefix))
    }

    func evalBoolOn(_ wv: WKWebView, _ expr: String) async throws -> Bool {
      if let b = try await wv.evaluateJavaScript(expr) as? Bool { return b }
      if let n = try await wv.evaluateJavaScript(expr) as? NSNumber { return n.boolValue }
      return false
    }

    // -------------------------------------------------------------------------
    // 6A. Candidate Ordinary Startup (NO mode parameter, NO environment variable),
    //     Explicit PoC-Off Override (`MUSE_SWITCHER_POC_GROUP_WEBVIEW=0`), and
    //     Historical Disk File Re-check (using 5A's explicit `pocGroupWebViewEnabled: false` seed).
    // -------------------------------------------------------------------------
    do {
      #if MUSE_POC_CANDIDATE_BUILD
      unsetenv("MUSE_SWITCHER_POC_GROUP_WEBVIEW")
      precondition(
        ProcessInfo.processInfo.environment["MUSE_SWITCHER_POC_GROUP_WEBVIEW"] == nil,
        "Expected MUSE_SWITCHER_POC_GROUP_WEBVIEW unset in candidate startup regression"
      )
      let ordinaryCandidate = AppController(
        userDataDir: tempRoot.appendingPathComponent("s6a-ordinary-candidate", isDirectory: true)
      )
      precondition(
        ordinaryCandidate.POC_GROUP_WEBVIEW_ENABLED == true,
        "Candidate build ordinary startup (no mode arg, no env var) must enable dedicated group WebView"
      )

      setenv("MUSE_SWITCHER_POC_GROUP_WEBVIEW", "0", 1)
      let explicitOffCandidate = AppController(
        userDataDir: tempRoot.appendingPathComponent("s6a-explicit-off", isDirectory: true)
      )
      unsetenv("MUSE_SWITCHER_POC_GROUP_WEBVIEW")
      precondition(
        explicitOffCandidate.POC_GROUP_WEBVIEW_ENABLED == false &&
          ProcessInfo.processInfo.environment["MUSE_SWITCHER_POC_GROUP_WEBVIEW"] == nil,
        "Candidate build must honor explicit MUSE_SWITCHER_POC_GROUP_WEBVIEW=0 override and restore unset env"
      )
      #else
      precondition(
        GroupSession.resolveDefaultPocGroupWebViewEnabled(environment: [:], candidateBuildDefault: true) == true &&
          GroupSession.resolveDefaultPocGroupWebViewEnabled(
            environment: ["MUSE_SWITCHER_POC_GROUP_WEBVIEW": "0"],
            candidateBuildDefault: true
          ) == false,
        "Expected candidateBuildDefault resolution to default ON and allow explicit 0 override"
      )
      #endif

      // Rebuild AppController with NO mode parameter from 5A's legacy disk file (`legacySeedDir`):
      let candLegacyDir = tempRoot.appendingPathComponent("s6a-cand-from-legacy", isDirectory: true)
      try FileManager.default.copyItem(at: legacySeedDir, to: candLegacyDir)
      let candFromLegacy = AppController(userDataDir: candLegacyDir)
      candFromLegacy.groupWakeSettleDelayNs = 10_000_000
      candFromLegacy.groupSendRetryDelayNs = 20_000_000
      candFromLegacy.groupPollIntervalNs = 25_000_000
      candFromLegacy.groupCreatePollIntervalNs = 20_000_000
      precondition(
        candFromLegacy.POC_GROUP_WEBVIEW_ENABLED &&
          candFromLegacy.ledgerSnapshotForTesting.threads.isEmpty,
        "Expected no-arg candidate AppController to enable dedicated view and synthesize 0 bare threads from legacy file"
      )

      let ded6A = WarmMuseView(
        accountId: account.id,
        account: account,
        frame: viewFrame,
        controller: candFromLegacy,
        role: .group,
        websiteDataStoreOverride: .nonPersistent(),
        preInitUserScriptForTesting: s6FetchStubJs
      )
      let main6A = WarmMuseView(
        accountId: account.id,
        account: account,
        frame: viewFrame,
        controller: candFromLegacy,
        role: .main,
        websiteDataStoreOverride: .nonPersistent(),
        preInitUserScriptForTesting: s6FetchStubJs
      )
      hostWindow.contentView?.addSubview(ded6A.webView)
      hostWindow.contentView?.addSubview(main6A.webView)
      defer { candFromLegacy.teardownOfflineViewsForTesting() }

      ded6A.webView.loadHTMLString(
        makeS6PageHtml(allocTid: "side_unused_6a", initialMode: "passive"),
        baseURL: URL(string: "https://muse.ai/thread/main_legacy_a")!
      )
      main6A.webView.loadHTMLString(
        makeS6PageHtml(allocTid: "side_unused_main_6a", initialMode: "passive"),
        baseURL: URL(string: "https://muse.ai/thread/main_other_6a")!
      )
      try await waitForOfflineViewReady(ded6A, on: candFromLegacy, expectSessionSource: true)
      try await waitForOfflineViewReady(main6A, on: candFromLegacy, expectSessionSource: true)
      _ = try await ded6A.webView.evaluateJavaScript(
        """
        window.__testMountRow('u_legacy_main_1', 'user', '旧版默认模式空页首问');
        window.__testMountRow('a_legacy_main_1', 'assistant', 'LEGACY_MAIN_CHAT_A_OLD_ANSWER');
        window.__testResetS6Counters();
        true
        """
      )
      _ = try await main6A.webView.evaluateJavaScript(
        """
        window.__testSeedMainDraftAndAttachment('候选启动主聊草稿_6A', 'main-6a.png');
        window.__testResetS6Counters();
        true
        """
      )
      candFromLegacy.attachOfflineViewsForTesting(accountId: account.id, dedicatedView: ded6A, mainView: main6A)
      candFromLegacy.resetEnsureAccountViewCallCountForTesting()

      _ = try await candFromLegacy.sendGroupMessageForTesting(
        groupId: s5LegacyGroup.id,
        content: "候选普通启动遇到旧绑定应明确报错且不退回主窗口"
      )
      let drained6A = await candFromLegacy.waitForGroupTasksForTesting(groupId: s5LegacyGroup.id)
      let dedInputs6A = try await evalIntOn(ded6A.webView, "window.__testRawInputEvents")
      let dedSubmits6A = try await evalIntOn(ded6A.webView, "window.__testSendClicks")
      let mainInputs6A = try await evalIntOn(main6A.webView, "window.__testRawInputEvents")
      let mainSubmits6A = try await evalIntOn(main6A.webView, "window.__testSendClicks")
      let mainIntact6A = try await evalBoolOn(
        main6A.webView,
        "window.__testVerifyMainDraftAndAttachment('候选启动主聊草稿_6A', 'main-6a.png')"
      )
      let disk6A = try JSONDecoder().decode(MuseStoreFile.self, from: Data(contentsOf: candFromLegacy.storeFileUrlForTesting))
      let lastAsst6A = disk6A.groupChats.first(where: { $0.id == s5LegacyGroup.id })?.messages.last(where: { $0.role == "assistant" })
      precondition(
        drained6A &&
          candFromLegacy.ensureAccountViewCallCountForTesting == 0 &&
          dedInputs6A == 0 &&
          dedSubmits6A == 0 &&
          mainInputs6A == 0 &&
          mainSubmits6A == 0 &&
          mainIntact6A &&
          lastAsst6A?.status == "error" &&
          lastAsst6A?.error == GroupSession.unverifiedHistoricalBindingError &&
          disk6A.groupThreadLedger.threads.isEmpty,
        "Expected 6A candidate ordinary startup to block unverified historical binding with 0 inputs/submits and 0 ensureAccountView calls"
      )
      print("PASS WKWebView 6A (候选普通启动与显式关闭对照): no-arg/no-env startup enabled dedicated view, MUSE_SWITCHER_POC_GROUP_WEBVIEW=0 disabled it, legacy binding blocked with 0 inputs/submits & main draft+attachment intact")
    }

    // -------------------------------------------------------------------------
    // 6B. 13-Member Commander Dispatch (2 preloaded + 11 cold pages with 1.3s
    //     delayed new-chat entry) + Summary ("指挥官拍板") + 2-Round Continuation
    //     (`discussionRounds: 2`) + Unconfirmed Fail-Closed + `retryGroupMessage`
    //     Recovery + Unsettled `retryGroupMessage` Read-Only No-Resend
    //     (ALL on NO-mode-arg, NO-env-var Candidate `AppController`).
    // -------------------------------------------------------------------------
    do {
      #if MUSE_POC_CANDIDATE_BUILD
      precondition(
        ProcessInfo.processInfo.environment["MUSE_SWITCHER_POC_GROUP_WEBVIEW"] == nil,
        "6B must run with MUSE_SWITCHER_POC_GROUP_WEBVIEW unset"
      )
      #endif
      let cmdStoreDir = tempRoot.appendingPathComponent("s6b-commander-13", isDirectory: true)
      let cmdController = AppController(userDataDir: cmdStoreDir)
      precondition(cmdController.POC_GROUP_WEBVIEW_ENABLED, "Expected candidate default ON in 6B")
      cmdController.groupWakeSettleDelayNs = 10_000_000
      cmdController.groupSendRetryDelayNs = 20_000_000
      cmdController.groupPollIntervalNs = 25_000_000
      cmdController.groupCreatePollIntervalNs = 20_000_000

      let memberCount = 13
      var cmdAccounts: [MuseAccountRecord] = []
      var cmdMemberKeys: [MemberKey] = []
      var cmdRoles: [GroupMemberRole] = []
      for i in 0..<memberCount {
        let accId = "acc_cmd_\(i)"
        let alias = i == 0 ? "Commander0" : "Worker\(i)"
        cmdAccounts.append(
          MuseAccountRecord(
            id: accId,
            alias: alias,
            email: nil,
            displayName: alias,
            note: "",
            createdAtMs: 1_700_000_010_000 + Int64(i),
            autoAlias: false,
            proxyUrl: nil,
            timezone: nil,
            avatarUrl: nil,
            quotaText: nil,
            quotaPercent: 80,
            quotaDetail: nil,
            authState: "authenticated",
            cookieExpiresAtMs: nil,
            cookieSessionOnly: true,
            lastSyncedAtMs: nil
          )
        )
        let mk = MemberKey(kind: "muse", id: accId)
        cmdMemberKeys.append(mk)
        cmdRoles.append(GroupMemberRole(member: mk, role: i == 0 ? "总指挥" : "领域专家\(i)"))
      }

      let cmdGroup = GroupChatRecord(
        id: "g_s6b_commander",
        name: "13-Member Candidate Commander Group",
        members: cmdMemberKeys,
        createdAtMs: 1_700_000_010_500,
        messages: [],
        sharedContext: "",
        sharedSkills: [],
        memberRoles: cmdRoles,
        workflowMode: "commander",
        maxRelayHops: 2,
        threadBindings: []
      )

      var mainViewsByAcc: [String: WarmMuseView] = [:]
      var dedicatedViewsByAcc: [String: WarmMuseView] = [:]
      var bridgesByAcc: [String: OfflineEventBridge] = [:]
      var coldFactoryCreatedIds: [String] = []

      func attachAutoClockBridge(for view: WarmMuseView, accountId: String) {
        let bridge = OfflineEventBridge()
        view.webView.configuration.userContentController.add(bridge, name: "offlineEvent")
        bridgesByAcc[accountId] = bridge
        let weakWv = view.webView
        bridge.onEvent = { [weak cmdController, weak weakWv] body in
          guard let cmdController, let wv = weakWv else { return }
          if (body["type"] as? String) == "s6_rows_mounted",
             let expectedTail = body["tailId"] as? String,
             let tid = body["threadId"] as? String {
            Task { @MainActor in
              for _ in 0..<250 {
                let tail = cmdController.ledgerSnapshotForTesting.threads
                  .first(where: { $0.threadId == tid })?.confirmedBoundary?.tailId
                if tail == expectedTail { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
              }
              _ = try? await wv.evaluateJavaScript("window.__testAdvanceClock(25000); true")
            }
          }
        }
      }

      defer {
        for (accId, _) in bridgesByAcc {
          dedicatedViewsByAcc[accId]?.webView.configuration.userContentController.removeScriptMessageHandler(forName: "offlineEvent")
        }
        cmdController.makeOfflineGroupViewForTesting = nil
        cmdController.teardownOfflineViewsForTesting()
      }

      // Mount all 13 `.main` views in `warmPool` with distinct drafts & file attachments:
      for i in 0..<memberCount {
        let acc = cmdAccounts[i]
        let mv = WarmMuseView(
          accountId: acc.id,
          account: acc,
          frame: viewFrame,
          controller: cmdController,
          role: .main,
          websiteDataStoreOverride: .nonPersistent(),
          preInitUserScriptForTesting: s6FetchStubJs
        )
        hostWindow.contentView?.addSubview(mv.webView)
        mv.webView.loadHTMLString(
          makeS6PageHtml(allocTid: "main_unused_\(i)", initialMode: "passive"),
          baseURL: URL(string: "https://muse.ai/thread/main_win_\(i)")!
        )
        mainViewsByAcc[acc.id] = mv
      }

      // Preload ONLY 2 dedicated `.group` pages (`acc_cmd_0` and `acc_cmd_1`) with immediate new-chat button;
      // the remaining 11 (`acc_cmd_2`..`acc_cmd_12`) are created on demand via `ensureGroupView` and only
      // reveal `#new-chat` 1.3s (`1300ms`) after `#composer` appears!
      var preloadedDedicated: [String: WarmMuseView] = [:]
      for i in 0..<2 {
        let acc = cmdAccounts[i]
        let dv = WarmMuseView(
          accountId: acc.id,
          account: acc,
          frame: viewFrame,
          controller: cmdController,
          role: .group,
          websiteDataStoreOverride: .nonPersistent(),
          preInitUserScriptForTesting: s6FetchStubJs
        )
        hostWindow.contentView?.addSubview(dv.webView)
        attachAutoClockBridge(for: dv, accountId: acc.id)
        dv.webView.loadHTMLString(
          makeS6PageHtml(allocTid: "side_cmd_\(i)", delayNewChatMs: 0, initialMode: "official", replyPrefix: "成员\(i)旁聊回复"),
          baseURL: URL(string: "https://muse.ai/thread/main_entry_\(i)")!
        )
        preloadedDedicated[acc.id] = dv
        dedicatedViewsByAcc[acc.id] = dv
      }

      cmdController.makeOfflineGroupViewForTesting = { [weak cmdController] accId, acc in
        guard let cmdController else { preconditionFailure("cmdController released unexpectedly") }
        let idxStr = accId.replacingOccurrences(of: "acc_cmd_", with: "")
        let idx = Int(idxStr) ?? 99
        coldFactoryCreatedIds.append(accId)
        let dv = WarmMuseView(
          accountId: accId,
          account: acc,
          frame: viewFrame,
          controller: cmdController,
          role: .group,
          websiteDataStoreOverride: .nonPersistent(),
          preInitUserScriptForTesting: s6FetchStubJs
        )
        hostWindow.contentView?.addSubview(dv.webView)
        attachAutoClockBridge(for: dv, accountId: accId)
        dv.webView.loadHTMLString(
          makeS6PageHtml(
            allocTid: "side_cmd_\(idx)",
            delayNewChatMs: 1300,
            initialMode: "official",
            replyPrefix: "延迟成员\(idx)旁聊回复"
          ),
          baseURL: URL(string: "https://muse.ai/thread/main_entry_\(idx)")!
        )
        dedicatedViewsByAcc[accId] = dv
        return dv
      }

      cmdController.configureOfflineMultiAccountTestEnvironment(
        accounts: cmdAccounts,
        group: cmdGroup,
        dedicatedViews: preloadedDedicated,
        mainViews: mainViewsByAcc
      )
      for i in 0..<memberCount {
        let accId = "acc_cmd_\(i)"
        if let mv = mainViewsByAcc[accId] {
          try await waitForOfflineViewReady(mv, on: cmdController, expectSessionSource: true)
          _ = try await mv.webView.evaluateJavaScript(
            """
            window.__testSeedMainDraftAndAttachment('主聊草稿_成员\(i)', 'main-spec-\(i).png');
            window.__testResetS6Counters();
            true
            """
          )
        }
        if let dv = preloadedDedicated[accId] {
          try await waitForOfflineViewReady(dv, on: cmdController, expectSessionSource: true)
          _ = try await dv.webView.evaluateJavaScript("window.__testResetS6Counters(); true")
        }
      }
      cmdController.resetEnsureAccountViewCallCountForTesting()

      // 1) Execute 13-member Commander dispatch (1 dispatch + 12 workers + 1 "指挥官拍板" summary = 14 turns):
      _ = try await cmdController.sendGroupMessageForTesting(
        groupId: cmdGroup.id,
        content: "候选版 13 成员指挥官派活与拍板汇总回归"
      )
      let cmdDrained = await cmdController.waitForGroupTasksForTesting(groupId: cmdGroup.id, timeoutMs: 45_000)
      precondition(cmdDrained, "13-member Commander dispatch timed out waiting for group tasks")

      var totalMainWinInputs = 0
      var totalMainWinSubmits = 0
      var totalMainEntrySubmits = 0
      var totalCorrectSideSubmits = 0
      for i in 0..<memberCount {
        let accId = "acc_cmd_\(i)"
        guard let mv = mainViewsByAcc[accId], let dv = dedicatedViewsByAcc[accId] else {
          preconditionFailure("Missing main or dedicated view for \(accId)")
        }
        let mvIn = try await evalIntOn(mv.webView, "window.__testRawInputEvents")
        let mvSend = try await evalIntOn(mv.webView, "window.__testSendClicks")
        let mvEnter = try await evalIntOn(mv.webView, "window.__testEnterKeyEvents")
        let mvIntact = try await evalBoolOn(
          mv.webView,
          "window.__testVerifyMainDraftAndAttachment('主聊草稿_成员\(i)', 'main-spec-\(i).png')"
        )
        precondition(mvEnter == 0 && mvIntact, "Main window \(i) draft/attachment or Enter counter mutated")
        totalMainWinInputs += mvIn
        totalMainWinSubmits += mvSend

        let entryIn = try await evalIntOn(dv.webView, "window.__testInputsForThread('main_entry_\(i)')")
        let entrySend = try await evalIntOn(dv.webView, "window.__testSubmitsForThread('main_entry_\(i)')")
        let sideSend = try await evalIntOn(dv.webView, "window.__testSubmitsForThread('side_cmd_\(i)')")
        let revealed = try await evalBoolOn(dv.webView, "Boolean(window.__newChatRevealed)")
        precondition(
          entryIn == 0 && entrySend == 0 && revealed,
          "Expected 0 inputs/submits on initial main_entry_\(i) and revealed delayed new-chat button"
        )
        let expectedSideSends = (i == 0) ? 2 : 1 // Commander dispatches (1) + synthesizes (1) = 2; 12 workers = 1 each
        precondition(
          sideSend == expectedSideSends,
          "Expected \(expectedSideSends) side-chat submits for member \(i), got \(sideSend)"
        )
        totalMainEntrySubmits += entrySend
        totalCorrectSideSubmits += sideSend
      }

      let cmdDisk1 = try JSONDecoder().decode(MuseStoreFile.self, from: Data(contentsOf: cmdController.storeFileUrlForTesting))
      let cmdGroupDisk1 = cmdDisk1.groupChats.first(where: { $0.id == cmdGroup.id })
      let asstMsgs1 = cmdGroupDisk1?.messages.filter { $0.role == "assistant" } ?? []
      let synthMsgs1 = asstMsgs1.filter { $0.stageLabel == "指挥官拍板" && $0.status == "done" }
      var correctlyBoundMembers = 0
      for i in 0..<memberCount {
        let mk = MemberKey(kind: "muse", id: "acc_cmd_\(i)")
        let expectedUrl = "https://muse.ai/thread/side_cmd_\(i)"
        let boundOk = cmdGroupDisk1?.threadBindings.first(where: { $0.member == mk })?.threadUrl == expectedUrl
        let ledgerOk = cmdDisk1.groupThreadLedger.threads.first(where: {
          $0.accountId == mk.id && $0.threadId == "side_cmd_\(i)" && !$0.retired
        })?.confirmedBoundary != nil
        if boundOk && ledgerOk { correctlyBoundMembers += 1 }
      }
      precondition(
        coldFactoryCreatedIds.count == 11 &&
          cmdController.ensureAccountViewCallCountForTesting == 0 &&
          totalMainWinInputs == 0 &&
          totalMainWinSubmits == 0 &&
          totalMainEntrySubmits == 0 &&
          totalCorrectSideSubmits == 14 &&
          correctlyBoundMembers == 13 &&
          asstMsgs1.count == 14 &&
          asstMsgs1.allSatisfy({ $0.status == "done" && !$0.content.isEmpty }) &&
          synthMsgs1.count == 1,
        "Expected 0 main submits, 14 side-chat submits, 13/13 bound members, and 1 done synthesis row; got mainWinSubmits=\(totalMainWinSubmits), sideSubmits=\(totalCorrectSideSubmits), bound=\(correctlyBoundMembers)/13, asstCount=\(asstMsgs1.count)"
      )
      print("PASS WKWebView 6B-1 (13成员指挥官+1.3s延迟入口+汇总拍板): mainSubmits=0, sideSubmits=14, bound=13/13, ensureAccountViewCalls=0")

      // 2) Multi-round continuation (`discussionRounds: 2` -> Round 1 + `runExtraDiscussionRounds` Round 2)
      //    reuses the exact same dedicated views (`side_cmd_0`, `side_cmd_1`) with 0 new-chat clicks and 0 main touches:
      for i in 0..<2 {
        if let dv = dedicatedViewsByAcc["acc_cmd_\(i)"] {
          _ = try await dv.webView.evaluateJavaScript("window.__testResetS6Counters(); true")
        }
      }
      _ = try await cmdController.sendGroupMessageForTesting(
        groupId: cmdGroup.id,
        content: "@Commander0 @Worker1 候选版两轮续轮复核",
        targetMembers: [cmdMemberKeys[0], cmdMemberKeys[1]],
        discussionRounds: 2
      )
      let roundsDrained = await cmdController.waitForGroupTasksForTesting(groupId: cmdGroup.id, timeoutMs: 30_000)
      let dv0NewClicksR2 = try await evalIntOn(dedicatedViewsByAcc["acc_cmd_0"]!.webView, "window.__testNewChatClicks")
      let dv1NewClicksR2 = try await evalIntOn(dedicatedViewsByAcc["acc_cmd_1"]!.webView, "window.__testNewChatClicks")
      let dv0SideSendsR2 = try await evalIntOn(dedicatedViewsByAcc["acc_cmd_0"]!.webView, "window.__testSubmitsForThread('side_cmd_0')")
      let dv1SideSendsR2 = try await evalIntOn(dedicatedViewsByAcc["acc_cmd_1"]!.webView, "window.__testSubmitsForThread('side_cmd_1')")
      let cmdDisk2 = try JSONDecoder().decode(MuseStoreFile.self, from: Data(contentsOf: cmdController.storeFileUrlForTesting))
      let extraRoundRows = cmdDisk2.groupChats.first(where: { $0.id == cmdGroup.id })?.messages.filter {
        $0.stageLabel == "托管讨论 2/2" && $0.status == "done"
      } ?? []
      // Note: Commander workflow with 2 members runs Round 1 (dispatch + 1 worker + synthesis = 3 turns on [0,1,0])
      // PLUS Round 2 continuation (`托管讨论 2/2` = 1 turn on 0 + 1 turn on 1) -> 3 submits on side_cmd_0, 2 on side_cmd_1!
      precondition(
        roundsDrained &&
          cmdController.ensureAccountViewCallCountForTesting == 0 &&
          dv0NewClicksR2 == 0 &&
          dv1NewClicksR2 == 0 &&
          dv0SideSendsR2 == 3 &&
          dv1SideSendsR2 == 2 &&
          extraRoundRows.count == 2,
        "Expected 2-round continuation to reuse dedicated side chats (newClicks=0, dv0=3, dv1=2, extraRoundRows=2), got newClicks=(\(dv0NewClicksR2),\(dv1NewClicksR2)), sends=(\(dv0SideSendsR2),\(dv1SideSendsR2)), extraRows=\(extraRoundRows.count)"
      )
      print("PASS WKWebView 6B-2 (候选版多轮续轮): reused dedicated views across Commander + Round 2 continuation (newClicks=0, extraRoundDone=2, ensureAccountViewCalls=0)")

      // 3) Topic switch -> unconfirmed new-chat fails closed (0 fallback to `ensureAccountView`) ->
      //    `retryGroupMessage` recovers on the same dedicated view -> unsettled receipt `retryGroupMessage`
      //    runs read-only reconciliation ONLY (0 resends!):
      try await cmdController.startGroupNewTopicForTesting(groupId: cmdGroup.id)
      let dvRetry = dedicatedViewsByAcc["acc_cmd_1"]!
      let mvRetry = mainViewsByAcc["acc_cmd_1"]!
      var retryUnsettledSubmitted = false
      bridgesByAcc["acc_cmd_1"]?.onEvent = { [weak cmdController, weak dvRetry] body in
        guard let cmdController, let wv = dvRetry?.webView else { return }
        let evType = (body["type"] as? String) ?? ""
        if evType == "s6_rows_mounted",
           let expectedTail = body["tailId"] as? String,
           let tid = body["threadId"] as? String {
          Task { @MainActor in
            for _ in 0..<250 {
              let tail = cmdController.ledgerSnapshotForTesting.threads
                .first(where: { $0.threadId == tid })?.confirmedBoundary?.tailId
              if tail == expectedTail { break }
              try? await Task.sleep(nanoseconds: 10_000_000)
            }
            _ = try? await wv.evaluateJavaScript("window.__testAdvanceClock(25000); true")
          }
        } else if evType == "s6_unsettled_submitted" {
          retryUnsettledSubmitted = true
        }
      }

      _ = try await dvRetry.webView.evaluateJavaScript(
        """
        window.__testMode = 'url_only_unverified';
        window.__testNextCreatedTid = 'side_unverified_topic1';
        window.__testResetS6Counters();
        true
        """
      )
      _ = try await cmdController.sendGroupMessageForTesting(
        groupId: cmdGroup.id,
        content: "@Worker1 新话题缺少独立创建证据时应报错且不退回主视图",
        targetMembers: [cmdMemberKeys[1]]
      )
      let unverifiedDrained = await cmdController.waitForGroupTasksForTesting(groupId: cmdGroup.id, timeoutMs: 25_000)
      let unvInputs = try await evalIntOn(dvRetry.webView, "window.__testRawInputEvents")
      let unvSubmits = try await evalIntOn(dvRetry.webView, "window.__testSendClicks")
      let cmdDiskUnv = try JSONDecoder().decode(MuseStoreFile.self, from: Data(contentsOf: cmdController.storeFileUrlForTesting))
      guard let failedRow = cmdDiskUnv.groupChats.first(where: { $0.id == cmdGroup.id })?.messages.last(where: { $0.role == "assistant" }) else {
        preconditionFailure("Expected failed assistant row after unverified new-chat click")
      }
      precondition(
        unverifiedDrained &&
          cmdController.ensureAccountViewCallCountForTesting == 0 &&
          unvInputs == 0 &&
          unvSubmits == 0 &&
          failedRow.status == "error" &&
          (cmdDiskUnv.groupChats.first(where: { $0.id == cmdGroup.id })?.threadBindings.isEmpty == true),
        "Expected unverified new-chat click to fail closed with 0 binds, 0 inputs, 0 submits, and 0 ensureAccountView calls"
      )

      // Now switch dedicated view back to a clean pre-create route with official evidence and run `retryGroupMessage`:
      _ = try await dvRetry.webView.evaluateJavaScript(
        """
        history.pushState({}, '', '/thread/main_entry_1_topic1');
        window.__testMode = 'official';
        window.__s6AllocThreadId = 'side_cmd_1_topic1';
        window.__testNextCreatedTid = 'side_cmd_1_topic1';
        window.__testResetS6Counters();
        true
        """
      )
      _ = try await cmdController.retryGroupMessageForTesting(groupId: cmdGroup.id, messageId: failedRow.id)
      let retryOkDrained = await cmdController.waitForGroupTasksForTesting(groupId: cmdGroup.id, timeoutMs: 25_000)
      let retrySideSends = try await evalIntOn(dvRetry.webView, "window.__testSubmitsForThread('side_cmd_1_topic1')")
      let mvRetryIn = try await evalIntOn(mvRetry.webView, "window.__testRawInputEvents")
      let mvRetrySend = try await evalIntOn(mvRetry.webView, "window.__testSendClicks")
      let cmdDiskRetryOk = try JSONDecoder().decode(MuseStoreFile.self, from: Data(contentsOf: cmdController.storeFileUrlForTesting))
      let retriedRowDisk = cmdDiskRetryOk.groupChats.first(where: { $0.id == cmdGroup.id })?.messages.first(where: { $0.id == failedRow.id })
      precondition(
        retryOkDrained &&
          cmdController.ensureAccountViewCallCountForTesting == 0 &&
          retrySideSends == 1 &&
          mvRetryIn == 0 &&
          mvRetrySend == 0 &&
          retriedRowDisk?.status == "done" &&
          !(retriedRowDisk?.content.isEmpty ?? true),
        "Expected retryGroupMessage to succeed on the same dedicated view with 1 side-chat submit and 0 main-view touches"
      )

      // Next, submit a turn with unknown receipt (`unsettled_no_receipt`), stop local polling, and invoke `retryGroupMessage`:
      // retry MUST perform read-only reconciliation ONLY (0 inputs, 0 resends!):
      retryUnsettledSubmitted = false
      _ = try await dvRetry.webView.evaluateJavaScript(
        """
        window.__testMode = 'unsettled_no_receipt';
        window.__testResetS6Counters();
        true
        """
      )
      _ = try await cmdController.sendGroupMessageForTesting(
        groupId: cmdGroup.id,
        content: "@Worker1 回执未明时点击重试只核对不补发",
        targetMembers: [cmdMemberKeys[1]]
      )
      for _ in 0..<250 {
        if retryUnsettledSubmitted,
           cmdController.ledgerSnapshotForTesting.threads
             .first(where: { $0.threadId == "side_cmd_1_topic1" })?.pendingAttempt != nil {
          break
        }
        try await Task.sleep(nanoseconds: 15_000_000)
      }
      guard let unsettledRowId = cmdController.currentStoreForTesting.groupChats
        .first(where: { $0.id == cmdGroup.id })?.messages
        .last(where: { $0.role == "assistant" })?.id else {
        preconditionFailure("Expected unsettled assistant row")
      }
      cmdController.stopGroupGenerationForTesting(groupId: cmdGroup.id)
      _ = await cmdController.waitForGroupTasksForTesting(groupId: cmdGroup.id, timeoutMs: 10_000)

      _ = try await dvRetry.webView.evaluateJavaScript(
        """
        window.__testMode = 'passive';
        window.__testResetS6Counters();
        true
        """
      )
      _ = try await cmdController.retryGroupMessageForTesting(groupId: cmdGroup.id, messageId: unsettledRowId)
      let unsettledRetryDrained = await cmdController.waitForGroupTasksForTesting(groupId: cmdGroup.id, timeoutMs: 20_000)
      let unsettledRetryInputs = try await evalIntOn(dvRetry.webView, "window.__testRawInputEvents")
      let unsettledRetryFills = try await evalIntOn(dvRetry.webView, "window.__testComposerFills")
      let unsettledRetrySends = try await evalIntOn(dvRetry.webView, "window.__testSendClicks")
      let mvAfterUnsettledIn = try await evalIntOn(mvRetry.webView, "window.__testRawInputEvents")
      let mvAfterUnsettledSend = try await evalIntOn(mvRetry.webView, "window.__testSendClicks")
      let mvAfterUnsettledIntact = try await evalBoolOn(
        mvRetry.webView,
        "window.__testVerifyMainDraftAndAttachment('主聊草稿_成员1', 'main-spec-1.png')"
      )
      let cmdDiskUnsettledRetry = try JSONDecoder().decode(MuseStoreFile.self, from: Data(contentsOf: cmdController.storeFileUrlForTesting))
      let unsettledRowAfterRetry = cmdDiskUnsettledRetry.groupChats
        .first(where: { $0.id == cmdGroup.id })?.messages
        .first(where: { $0.id == unsettledRowId })
      let unsettledLedgerRec = cmdDiskUnsettledRetry.groupThreadLedger.threads
        .first(where: { $0.threadId == "side_cmd_1_topic1" })
      precondition(
        unsettledRetryDrained &&
          cmdController.ensureAccountViewCallCountForTesting == 0 &&
          unsettledRetryInputs == 0 &&
          unsettledRetryFills == 0 &&
          unsettledRetrySends == 0 &&
          mvAfterUnsettledIn == 0 &&
          mvAfterUnsettledSend == 0 &&
          mvAfterUnsettledIntact &&
          unsettledRowAfterRetry?.status == "error" &&
          (unsettledRowAfterRetry?.error?.contains("上一轮发送回执未确认") == true) &&
          unsettledLedgerRec?.pendingAttempt != nil,
        "Expected retryGroupMessage on unsettled turn to reconcile read-only with 0 inputs, 0 resends, and preserved pendingAttempt"
      )
      print("PASS WKWebView 6B-3 (旁聊未确认报错+重试专用视图+回执未明不补发): unverified=0 sends, retry=1 side send, unsettled retry=0 inputs/0 resends, ensureAccountViewCalls=0")
    }

    // -------------------------------------------------------------------------
    // 6C. Page-Switch Retry (`no_composer` -> route switch), Post-Fill Delayed
    //     Click (`submitDelay` -> route switch), and Enter Fallbacks (450ms
    //     post-first-click no-receipt + `attempt == 40` disabled-button Enter)
    //     on NO-mode-arg, NO-env-var Candidate `AppController`:
    //     0 main-chat inputs, 0 main-chat submits, 0 main-chat Enter events,
    //     and main-chat draft + file attachment 100% unchanged!
    // -------------------------------------------------------------------------
    do {
      #if MUSE_POC_CANDIDATE_BUILD
      precondition(
        ProcessInfo.processInfo.environment["MUSE_SWITCHER_POC_GROUP_WEBVIEW"] == nil,
        "6C must run with MUSE_SWITCHER_POC_GROUP_WEBVIEW unset"
      )
      #endif
      let s6cDir = tempRoot.appendingPathComponent("s6c-route-switch-hazards", isDirectory: true)
      let s6cCtrl = AppController(userDataDir: s6cDir)
      precondition(s6cCtrl.POC_GROUP_WEBVIEW_ENABLED, "Expected candidate default ON in 6C")
      s6cCtrl.groupWakeSettleDelayNs = 10_000_000
      s6cCtrl.groupSendRetryDelayNs = 12_000_000
      s6cCtrl.groupPollIntervalNs = 25_000_000
      s6cCtrl.groupCreatePollIntervalNs = 15_000_000

      let s6cAcc = MuseAccountRecord(
        id: "acc_s6c",
        alias: "HazardGuardMuse",
        email: nil,
        displayName: "HazardGuardMuse",
        note: "",
        createdAtMs: 1_700_000_020_000,
        autoAlias: false,
        proxyUrl: nil,
        timezone: nil,
        avatarUrl: nil,
        quotaText: nil,
        quotaPercent: 80,
        quotaDetail: nil,
        authState: "authenticated",
        cookieExpiresAtMs: nil,
        cookieSessionOnly: true,
        lastSyncedAtMs: nil
      )
      let s6cKey = MemberKey(kind: "muse", id: s6cAcc.id)
      let s6cGroup = GroupChatRecord(
        id: "g_s6c_hazards",
        name: "Route Switch & Delayed Click/Enter Guard Group",
        members: [s6cKey],
        createdAtMs: 1_700_000_020_100,
        messages: [],
        sharedContext: "",
        sharedSkills: [],
        memberRoles: [],
        workflowMode: "parallel",
        maxRelayHops: 2,
        threadBindings: []
      )

      let ded6C = WarmMuseView(
        accountId: s6cAcc.id,
        account: s6cAcc,
        frame: viewFrame,
        controller: s6cCtrl,
        role: .group,
        websiteDataStoreOverride: .nonPersistent(),
        preInitUserScriptForTesting: s6FetchStubJs
      )
      let main6C = WarmMuseView(
        accountId: s6cAcc.id,
        account: s6cAcc,
        frame: viewFrame,
        controller: s6cCtrl,
        role: .main,
        websiteDataStoreOverride: .nonPersistent(),
        preInitUserScriptForTesting: s6FetchStubJs
      )
      hostWindow.contentView?.addSubview(ded6C.webView)
      hostWindow.contentView?.addSubview(main6C.webView)
      let bridge6C = OfflineEventBridge()
      ded6C.webView.configuration.userContentController.add(bridge6C, name: "offlineEvent")
      defer {
        ded6C.webView.configuration.userContentController.removeScriptMessageHandler(forName: "offlineEvent")
        s6cCtrl.teardownOfflineViewsForTesting()
      }

      let mainDraftLong = "主聊超过二十字的重要长草稿_切页重试延迟点击回车均不可覆盖或提交"
      let mainFileName = "main-draft-spec.png"

      ded6C.webView.loadHTMLString(
        makeS6PageHtml(allocTid: "side_s6c_base", initialMode: "official", replyPrefix: "基线旁聊确认"),
        baseURL: URL(string: "https://muse.ai/thread/main_s6c_entry")!
      )
      main6C.webView.loadHTMLString(
        makeS6PageHtml(allocTid: "main_unused_6c", initialMode: "passive"),
        baseURL: URL(string: "https://muse.ai/thread/main_s6c")!
      )
      s6cCtrl.configureOfflineTestEnvironment(
        account: s6cAcc,
        group: s6cGroup,
        dedicatedView: ded6C,
        mainView: main6C
      )
      try await waitForOfflineViewReady(ded6C, on: s6cCtrl, expectSessionSource: true)
      try await waitForOfflineViewReady(main6C, on: s6cCtrl, expectSessionSource: true)

      _ = try await main6C.webView.evaluateJavaScript(
        """
        window.__testSeedMainDraftAndAttachment(\(jsQuoted(mainDraftLong)), \(jsQuoted(mainFileName)));
        window.__testResetS6Counters();
        true
        """
      )
      var s6cFirstClickSwitched = false
      bridge6C.onEvent = { [weak s6cCtrl, weak ded6C] body in
        guard let s6cCtrl, let wv = ded6C?.webView else { return }
        let evType = (body["type"] as? String) ?? ""
        if evType == "s6_rows_mounted",
           let expectedTail = body["tailId"] as? String,
           let tid = body["threadId"] as? String {
          Task { @MainActor in
            for _ in 0..<250 {
              let tail = s6cCtrl.ledgerSnapshotForTesting.threads
                .first(where: { $0.threadId == tid })?.confirmedBoundary?.tailId
              if tail == expectedTail { break }
              try? await Task.sleep(nanoseconds: 10_000_000)
            }
            _ = try? await wv.evaluateJavaScript("window.__testAdvanceClock(25000); true")
          }
        } else if evType == "s6_unsettled_submitted" {
          s6cFirstClickSwitched = true
        }
      }
      s6cCtrl.resetEnsureAccountViewCallCountForTesting()

      // Seed confirmed side chat `side_s6c_base` via normal Turn 1:
      _ = try await s6cCtrl.sendGroupMessageForTesting(groupId: s6cGroup.id, content: "建立已确认旁聊基线")
      let seed6CDrained = await s6cCtrl.waitForGroupTasksForTesting(groupId: s6cGroup.id, timeoutMs: 25_000)
      precondition(seed6CDrained, "Failed to seed confirmed side chat in 6C")

      func assertMainChatCompletelyUntouched(onDedMainTid dedMainTid: String, stepLabel: String) async throws {
        let mvIn = try await evalIntOn(main6C.webView, "window.__testRawInputEvents")
        let mvSend = try await evalIntOn(main6C.webView, "window.__testSendClicks")
        let mvEnter = try await evalIntOn(main6C.webView, "window.__testEnterKeyEvents")
        let mvFiles = try await evalIntOn(main6C.webView, "window.__testFileChanges")
        let mvIntact = try await evalBoolOn(
          main6C.webView,
          "window.__testVerifyMainDraftAndAttachment(\(jsQuoted(mainDraftLong)), \(jsQuoted(mainFileName)))"
        )
        let dedMainIn = try await evalIntOn(ded6C.webView, "window.__testInputsForThread(\(jsQuoted(dedMainTid)))")
        let dedMainSend = try await evalIntOn(ded6C.webView, "window.__testSubmitsForThread(\(jsQuoted(dedMainTid)))")
        let dedMainEnter = try await evalIntOn(ded6C.webView, "window.__testEntersForThread(\(jsQuoted(dedMainTid)))")
        let dedMainFiles = try await evalIntOn(ded6C.webView, "window.__testFileChangesForThread(\(jsQuoted(dedMainTid)))")
        let dedMainIntact = try await evalBoolOn(
          ded6C.webView,
          "window.__testVerifyMainDraftAndAttachment(\(jsQuoted(mainDraftLong)), \(jsQuoted(mainFileName)))"
        )
        precondition(
          s6cCtrl.ensureAccountViewCallCountForTesting == 0 &&
            mvIn == 0 && mvSend == 0 && mvEnter == 0 && mvFiles == 0 && mvIntact &&
            dedMainIn == 0 && dedMainSend == 0 && dedMainEnter == 0 && dedMainFiles == 0 && dedMainIntact,
          "Main chat touched in \(stepLabel): mainWin=(in:\(mvIn),send:\(mvSend),enter:\(mvEnter),files:\(mvFiles),intact:\(mvIntact)), dedMain[\(dedMainTid)]=(in:\(dedMainIn),send:\(dedMainSend),enter:\(dedMainEnter),files:\(dedMainFiles),intact:\(dedMainIntact))"
        )
      }

      // --- 6C-1: 切页重试 (`no_composer` on side chat -> route switches to `/thread/main_s6c` before retry) ---
      _ = try await ded6C.webView.evaluateJavaScript(
        """
        document.getElementById('composer').style.display = 'none';
        window.__sawNoComposerAttempt = false;
        window.__hazardMainTid = 'main_s6c';
        window.__hazardMainDraft = \(jsQuoted(mainDraftLong));
        window.__hazardMainFile = \(jsQuoted(mainFileName));
        window.__hazardMode = 'no_composer_then_switch';
        window.__testResetS6Counters();
        true
        """
      )
      _ = try await s6cCtrl.sendGroupMessageForTesting(
        groupId: s6cGroup.id,
        content: "切页重试时绝不能覆盖主聊草稿或提交到主聊"
      )
      let drained6C1 = await s6cCtrl.waitForGroupTasksForTesting(groupId: s6cGroup.id, timeoutMs: 25_000)
      let sawNoComp6C1 = try await evalBoolOn(ded6C.webView, "Boolean(window.__sawNoComposerAttempt)")
      precondition(drained6C1 && sawNoComp6C1, "Expected 6C-1 no_composer retry path to execute and drain")
      try await assertMainChatCompletelyUntouched(onDedMainTid: "main_s6c", stepLabel: "6C-1 (切页重试)")
      print("PASS WKWebView 6C-1 (切页重试 no_composer->切主聊): mainInputs=0, mainSubmits=0, mainEnters=0, draft & attachment intact")

      // --- 6C-2: 延迟点击 (Post-fill route switch during 360ms `submitDelay` before `trySubmit(0)` clicks Send) ---
      let onePxPngDataUrl = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
      _ = try await ded6C.webView.evaluateJavaScript(
        """
        history.pushState({}, '', '/thread/side_s6c_base');
        document.getElementById('composer').style.display = 'inline-block';
        window.__testSeedMainDraftAndAttachment('', 'placeholder-reset.png');
        document.getElementById('file-in').value = '';
        document.getElementById('att-chip').setAttribute('data-att-name', '');
        document.getElementById('att-chip').textContent = '';
        window.__hazardMainTid = 'main_s6c_delay';
        window.__hazardMainDraft = \(jsQuoted(mainDraftLong));
        window.__hazardMainFile = \(jsQuoted(mainFileName));
        window.__hazardMode = 'switch_before_delayed_click';
        window.__testResetS6Counters();
        true
        """
      )
      _ = try await s6cCtrl.sendGroupMessageForTesting(
        groupId: s6cGroup.id,
        content: "填入后在延迟点击前切回主聊不应误点主聊发送",
        attachments: [
          GroupChatAttachment(name: "group-chart.png", mimeType: "image/png", dataUrl: onePxPngDataUrl, sizeBytes: 68)
        ]
      )
      // Wait > 360ms `submitDelay` (`520ms`) so `trySubmit(0)` definitely executes against the switched route:
      try await Task.sleep(nanoseconds: 520_000_000)
      s6cCtrl.stopGroupGenerationForTesting(groupId: s6cGroup.id)
      _ = await s6cCtrl.waitForGroupTasksForTesting(groupId: s6cGroup.id, timeoutMs: 10_000)
      let totalSends6C2 = try await evalIntOn(ded6C.webView, "window.__testSendClicks")
      precondition(totalSends6C2 == 0, "Expected delayed click to cancel on route_changed with 0 send clicks, got \(totalSends6C2)")
      try await assertMainChatCompletelyUntouched(onDedMainTid: "main_s6c_delay", stepLabel: "6C-2 (延迟点击)")
      print("PASS WKWebView 6C-2 (填入后切页延迟点击拦截): delayed click cancelled (sendClicks=0), mainInputs=0, mainSubmits=0, draft & attachment intact")

      // Reconcile 6C-2's unsubmitted job cleanly on `/thread/side_s6c_base` (`revoked_before_submit`), then test 6C-3a & 6C-3b:
      _ = try await ded6C.webView.evaluateJavaScript(
        """
        history.pushState({}, '', '/thread/side_s6c_base');
        window.__hazardMode = '';
        window.__testMode = 'official';
        true
        """
      )

      // --- 6C-3a: 首次点击无回执后切页 -> 450ms 回车补发防护 (`strictGuard` disables post-click Enter fallback) ---
      s6cFirstClickSwitched = false
      _ = try await ded6C.webView.evaluateJavaScript(
        """
        window.__hazardMainTid = 'main_s6c_enter_450';
        window.__hazardMainDraft = \(jsQuoted(mainDraftLong));
        window.__hazardMainFile = \(jsQuoted(mainFileName));
        window.__hazardMode = 'first_click_no_receipt_then_switch';
        window.__testResetS6Counters();
        true
        """
      )
      _ = try await s6cCtrl.sendGroupMessageForTesting(
        groupId: s6cGroup.id,
        content: "首次点击无回执后切页绝不能在450ms后对主聊长草稿按回车"
      )
      for _ in 0..<150 {
        if s6cFirstClickSwitched { break }
        try await Task.sleep(nanoseconds: 15_000_000)
      }
      // Wait 620ms (> 450ms post-click fallback window!) after the first click switched route to `/thread/main_s6c_enter_450`:
      try await Task.sleep(nanoseconds: 620_000_000)
      s6cCtrl.stopGroupGenerationForTesting(groupId: s6cGroup.id)
      _ = await s6cCtrl.waitForGroupTasksForTesting(groupId: s6cGroup.id, timeoutMs: 10_000)
      precondition(s6cFirstClickSwitched, "Expected 6C-3a first click to occur on side chat before switching to main chat")
      try await assertMainChatCompletelyUntouched(onDedMainTid: "main_s6c_enter_450", stepLabel: "6C-3a (首次点击无回执后切页450ms回车)")

      // --- 6C-3b: 发送按钮不可用 -> `trySubmit(40)` 延迟回车回退切页拦截 (`strictGuard && submitBlockedReason()`) ---
      try await s6cCtrl.startGroupNewTopicForTesting(groupId: s6cGroup.id)
      _ = try await ded6C.webView.evaluateJavaScript(
        """
        history.pushState({}, '', '/thread/main_s6c_topic1_entry');
        document.getElementById('feed').innerHTML = '';
        window.__hazardMode = '';
        window.__testMode = 'official';
        window.__s6AllocThreadId = 'side_s6c_topic1';
        window.__testNextCreatedTid = 'side_s6c_topic1';
        window.__testResetS6Counters();
        true
        """
      )
      _ = try await s6cCtrl.sendGroupMessageForTesting(groupId: s6cGroup.id, content: "新话题旁聊首问确认")
      let seed3bDrained = await s6cCtrl.waitForGroupTasksForTesting(groupId: s6cGroup.id, timeoutMs: 25_000)
      precondition(seed3bDrained, "Failed to seed side_s6c_topic1 for 6C-3b")

      _ = try await ded6C.webView.evaluateJavaScript(
        """
        document.getElementById('send').disabled = true;
        window.__hazardMainTid = 'main_s6c_enter_fallback';
        window.__hazardMainDraft = \(jsQuoted(mainDraftLong));
        window.__hazardMainFile = \(jsQuoted(mainFileName));
        window.__hazardMode = 'switch_before_enter_fallback';
        window.__testResetS6Counters();
        true
        """
      )
      _ = try await s6cCtrl.sendGroupMessageForTesting(
        groupId: s6cGroup.id,
        content: "按钮禁用进入回车回退倒计时期间切页绝不能对主聊草稿按回车"
      )
      // Wait 4300ms (> 60ms submitDelay + 40 * 100ms = 4060ms) so `trySubmit(40)` Enter fallback timer fires:
      try await Task.sleep(nanoseconds: 4_300_000_000)
      s6cCtrl.stopGroupGenerationForTesting(groupId: s6cGroup.id)
      _ = await s6cCtrl.waitForGroupTasksForTesting(groupId: s6cGroup.id, timeoutMs: 10_000)
      let totalEnters6C3b = try await evalIntOn(ded6C.webView, "window.__testEnterKeyEvents")
      let totalSends6C3b = try await evalIntOn(ded6C.webView, "window.__testSendClicks")
      precondition(
        totalEnters6C3b == 0 && totalSends6C3b == 0,
        "Expected trySubmit(40) Enter fallback to cancel on route_changed with 0 Enter events and 0 clicks, got enters=\(totalEnters6C3b), sends=\(totalSends6C3b)"
      )
      try await assertMainChatCompletelyUntouched(onDedMainTid: "main_s6c_enter_fallback", stepLabel: "6C-3b (按钮不可用延迟回车回退)")
      print("PASS WKWebView 6C-3 (首次点击无回执450ms回车与按钮不可用延迟回车回退): mainInputs=0, mainSubmits=0, mainEnters=0, draft & attachment intact")
    }
  }
}
