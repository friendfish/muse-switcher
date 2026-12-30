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
    setenv("MUSE_SWITCHER_POC_GROUP_WEBVIEW", "1", 1)
    precondition(
      ProcessInfo.processInfo.environment["MUSE_SWITCHER_POC_GROUP_WEBVIEW"] == "1",
      "GroupControllerWebKitTests must be launched with MUSE_SWITCHER_POC_GROUP_WEBVIEW=1"
    )
    NSApplication.shared.setActivationPolicy(.prohibited)

    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("muse-offline-webkit-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    // 0. Production default adapter invariant: `AppController.siteEvidenceProvider` MUST default to `.unknown`.
    let prodCheckController = AppController(userDataDir: tempRoot.appendingPathComponent("prod-default", isDirectory: true))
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

    controller.prepareOfflineTurnRowForTesting(
      groupId: group.id,
      message: GroupChatMessage(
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

    controller.prepareOfflineTurnRowForTesting(
      groupId: group.id,
      message: GroupChatMessage(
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

    controller.prepareOfflineTurnRowForTesting(
      groupId: group.id,
      message: GroupChatMessage(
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
    liveController.prepareOfflineTurnRowForTesting(
      groupId: liveGroup.id,
      message: GroupChatMessage(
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
    liveController.prepareOfflineTurnRowForTesting(
      groupId: liveGroup.id,
      message: GroupChatMessage(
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
    liveController.prepareOfflineTurnRowForTesting(
      groupId: liveGroup.id,
      message: GroupChatMessage(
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
  }
}
