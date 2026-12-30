import { describe, it } from "node:test";
import assert from "node:assert/strict";
import { createEndToEndFlowHarness } from "./helpers/group-poc-harness";

describe("PR #3 Review #6556286925 Behavioral Closure Suite", () => {
  describe("Item 2: P04 / P05b — 1-frame late submission evidence never pins old same-text user row", () => {
    it("Timing 1: submission evidence arrives before first poll -> returns new answer cleanly with 0 old answers", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/side_private",
        siteEvidenceMode: "manual",
      });

      const sent = await h.attemptSend("同一句话");
      assert.equal(sent.sent, true);
      await h.flushMicrotasksAndTimers();
      const op = h.getActiveOperation()!;
      assert.ok(op);

      // Same-text old row X + old answer appear alongside real U + new answer; evidence arrives first:
      h.mountUserRow("X", "同一句话", { skipAutoEvidence: true });
      h.mountAssistantRow("X_ans", "OLD_ANSWER", false);
      h.evidenceBook.recordSubmission(op, "side_private", "U");
      h.mountUserRow("U", "同一句话", { skipAutoEvidence: true });
      h.mountAssistantRow("U_ans", "NEW_ANSWER", false);

      const p1 = h.pollActiveJob();
      assert.equal(p1?.text, "NEW_ANSWER");
      assert.equal(h.inspectPageJobPinnedUserId(sent.jobId!), "U");
      assert.ok(!h.displayedAnswers.includes("OLD_ANSWER"));
      assert.ok(!h.persistedAnswers.includes("OLD_ANSWER"));
    });

    it("Timing 2: 1 poll frame while unknown with same-text old row X & OLD_ANSWER, then evidence U arrives -> 0 old answers, 0 false stops, normal new answer", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/side_private",
        siteEvidenceMode: "manual",
      });

      const sent = await h.attemptSend("同一句话");
      assert.equal(sent.sent, true);
      await h.flushMicrotasksAndTimers();
      const op = h.getActiveOperation()!;

      // Mount same-text old question X + old answer (with stop button!) while evidence is still unknown:
      h.mountUserRow("X", "同一句话", { skipAutoEvidence: true });
      const oldAsst = h.mountAssistantRow("X_ans", "OLD_ANSWER", true);

      const pUnknown = h.pollActiveJob();
      assert.equal(pUnknown?.state, "waiting_submission_evidence");
      assert.equal(pUnknown?.text, "");
      // Page job MUST NOT have pinned X on the unknown frame:
      assert.equal(h.inspectPageJobPinnedUserId(sent.jobId!), null);
      assert.deepEqual(h.displayedAnswers, []);
      assert.deepEqual(h.persistedAnswers, []);

      // Targeted stop on unknown frame MUST be blocked (0 remote clicks):
      const peekStop = h.peekExplicitStopWithoutClearing("current_turn");
      assert.equal(peekStop.gatedByEvidence, true);
      assert.equal(peekStop.clicked, false);
      assert.equal(oldAsst.stopClicks(), 0);

      // Now real submission evidence U arrives and U + NEW_ANSWER mount:
      h.evidenceBook.recordSubmission(op, "side_private", "U");
      h.mountUserRow("U", "同一句话", { skipAutoEvidence: true });
      const newAsst = h.mountAssistantRow("U_ans", "NEW_ANSWER_PART1", true);

      const pStream = h.pollActiveJob();
      assert.equal(pStream?.state, "streaming");
      assert.equal(pStream?.text, "NEW_ANSWER_PART1");
      assert.equal(h.inspectPageJobPinnedUserId(sent.jobId!), "U");

      newAsst.removeStopButton();
      oldAsst.removeStopButton();
      newAsst.updateText("NEW_ANSWER_FINAL");
      assert.equal(h.pollActiveJob()?.state, "streaming");
      h.advanceTimeMs(25000);
      const pDone = h.pollActiveJob();
      assert.equal(pDone?.state, "done");
      assert.equal(pDone?.text, "NEW_ANSWER_FINAL");
      assert.equal((h.displayedAnswers as string[]).includes("OLD_ANSWER"), false);
      assert.deepEqual(h.persistedAnswers, ["NEW_ANSWER_FINAL"]);
      assert.equal(oldAsst.stopClicks(), 0);
    });

    it("Timing 3: 1 poll frame while unknown + stop sampling, then evidence U arrives + manual retry -> settles U same-page and sends once", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/side_private",
        siteEvidenceMode: "manual",
      });

      const sent = await h.attemptSend("同一句话");
      assert.equal(sent.sent, true);
      await h.flushMicrotasksAndTimers();
      const op = h.getActiveOperation()!;

      h.mountUserRow("X", "同一句话", { skipAutoEvidence: true });
      h.mountAssistantRow("X_ans", "OLD_ANSWER", false);
      assert.equal(h.pollActiveJob()?.state, "waiting_submission_evidence");
      assert.equal(h.inspectPageJobPinnedUserId(sent.jobId!), null);

      // User stops local sampling while evidence was still unknown:
      h.stopLocalOnlyForRetry();

      // Independent evidence for U + U's completed answer arrive on the same page:
      h.evidenceBook.recordSubmission(op, "side_private", "U");
      h.mountUserRow("U", "同一句话", { skipAutoEvidence: true });
      h.mountAssistantRow("U_ans", "NEW_ANSWER", false);

      // Manual retry settles U on the same page and sends the next turn once:
      const retryRes = await h.attemptSend("后续新问题");
      assert.equal(retryRes.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 2);
      assert.deepEqual(h.displayedAnswers, []);
    });
  });

  describe("Item 3: P04 / P07 — Unified [userId] + assistantChainIds across probe, pre-inject check, poll, and settlement", () => {
    it("blocks missing middle assistant segment [u1, a1, a3] with 0 inputs, 0 submits, and 0 partial snapshot, then sends once and settles after restoring [u1, a1, a2, a3]", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/side_private",
        siteEvidenceMode: "manual",
      });

      // Turn 1 learns [u1, a1, a2, a3] and stops sampling:
      const t1 = await h.attemptSend("首轮多段问答");
      assert.equal(t1.sent, true);
      await h.flushMicrotasksAndTimers();
      const op1 = h.getActiveOperation()!;
      h.evidenceBook.recordSubmission(op1, "side_private", "u1");
      h.mountUserRow("u1", "首轮多段问答", { skipAutoEvidence: true });
      h.mountAssistantRow("a1", "第一段", false);
      h.mountAssistantRow("a2", "第二段", false);
      h.mountAssistantRow("a3", "第三段", false);

      assert.equal(h.pollActiveJob()?.state, "streaming");
      h.advanceTimeMs(25000);
      const p1 = h.pollActiveJob();
      assert.equal(p1?.state, "done");
      assert.ok(p1?.text.includes("第三段"));
      h.stopLocalOnlyForRetry();

      const injectionsAfterT1 = h.getComposerInjections();
      const submitsAfterT1 = h.submittedPrompts.length;

      // Remove only middle assistant segment `a2`, leaving `[hq, ha, u1, a1, a3]`:
      assert.equal(h.removeMessageRow("a2"), true);
      const blockedMissingMid = await h.attemptSend("第二问");
      assert.equal(blockedMissingMid.sent, false);
      assert.equal(blockedMissingMid.blockedReason, "retry_soon");
      await h.flushMicrotasksAndTimers();
      assert.equal(h.getComposerInjections(), injectionsAfterT1);
      assert.equal(h.submittedPrompts.length, submitsAfterT1);
      // Must NOT have persisted a partial pendingAttempt snapshot missing `a2`:
      const snapWhileMissing = h.getDiskSnapshot().threads.find((t) => t.threadId === "side_private");
      assert.equal(snapWhileMissing?.pendingAttempt, null);

      // Probe failure (distinct from verified empty thread) also waits with 0 inputs and 0 submits:
      h.setProbeShouldFail(true);
      const blockedProbeFail = await h.attemptSend("第二问");
      assert.equal(blockedProbeFail.sent, false);
      assert.equal(blockedProbeFail.blockedReason, "retry_soon");
      assert.equal(h.getComposerInjections(), injectionsAfterT1);
      assert.equal(h.submittedPrompts.length, submitsAfterT1);
      h.setProbeShouldFail(false);

      // Restore full `[u1, a1, a2, a3]`, first verify probe-vs-send DOM change between reads aborts with 0 input & 0 submit:
      h.insertAssistantRowBefore("a2", "第二段", "a3");
      const betweenReadsMismatch = await h.attemptSend("第二问", {
        onBetweenProbeAndSend: () => {
          h.removeMessageRow("a2");
        },
      });
      assert.equal(betweenReadsMismatch.sent, false);
      assert.equal(betweenReadsMismatch.blockedReason, "retry_soon");
      await h.flushMicrotasksAndTimers();
      assert.equal(h.getComposerInjections(), injectionsAfterT1);
      assert.equal(h.submittedPrompts.length, submitsAfterT1);

      // Restore `[u1, a1, a2, a3]` and drop script return on Turn 2: sends 1 time and settles via independent record!
      h.insertAssistantRowBefore("a2", "第二段", "a3");
      const droppedT2 = await h.attemptSend("第二问", { dropScriptReturnOnAttempt: 0 });
      assert.equal(droppedT2.sent, false);
      assert.equal(droppedT2.blockedReason, "delivery_unknown");
      await h.flushMicrotasksAndTimers();
      assert.equal(h.getComposerInjections(), injectionsAfterT1 + 1);
      assert.equal(h.submittedPrompts.length, submitsAfterT1 + 1);

      const savedPending = h.getDiskSnapshot().threads.find((t) => t.threadId === "side_private")?.pendingAttempt;
      assert.deepEqual(savedPending?.baselineIds, ["hq", "ha", "u1", "a1", "a2", "a3"]);

      // Independent evidence + Turn 2 rows arrive -> Turn 3 settles Turn 2 cleanly and sends once:
      h.evidenceBook.recordSubmission(
        {
          accountId: h.accountId,
          groupId: "g1",
          topicEpoch: 0,
          sessionGen: h.getAccountGen(),
          jobId: droppedT2.jobId!,
          attemptSeq: 0,
        },
        "side_private",
        "u2"
      );
      h.mountUserRow("u2", "第二问", { skipAutoEvidence: true });
      h.mountAssistantRow("b1", "第二答", false);

      const t3 = await h.attemptSend("第三问");
      assert.equal(t3.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, submitsAfterT1 + 2);
    });
  });

  describe("Item 4: Pre-click creation registration (single-click delayed evidence, 0 second clicks on unknown/mismatch/nav)", () => {
    it("clicks new-chat exactly once when creation evidence arrives late, and binds + permits 1 first-send", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/main_chat_1",
        initialHistory: [],
        defaultGroupId: "gPreCreateOk",
        defaultBoundUrl: null,
        mainChatThreadIds: ["main_chat_1"],
        siteEvidenceMode: "manual",
      });

      const newBtn = h.mountNewChatButton({
        onClick: () => {
          // SPA route has not transitioned yet on click; transitions on poll 1 without document reload:
        },
      });

      const created = await h.runPreClickCreationFlow({
        groupId: "gPreCreateOk",
        createActionId: "act_delayed_ok",
        maxWaitPolls: 5,
        onWaitPoll: (pollIdx, op) => {
          if (pollIdx === 1) {
            h.setRoutePath("/thread/side_delayed_1", false);
          }
          if (pollIdx === 2) {
            h.evidenceBook.recordDirectCreation(op, "side_delayed_1");
          }
        },
      });

      assert.equal(newBtn.getClicks(), 1);
      assert.equal(created.confirmed, true);
      assert.equal(created.boundThreadId, "side_delayed_1");
      assert.equal(h.getGroupBoundUrl("gPreCreateOk"), "https://muse.ai/thread/side_delayed_1");

      const firstSend = await h.attemptSend("新建首问", { groupId: "gPreCreateOk" });
      assert.equal(firstSend.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 1);
    });

    it("never clicks new-chat a second time and performs 0 bind / 0 input / 0 send on missing evidence, mismatch, or mid-wait document change", async () => {
      // 1. Missing evidence (.unknown across all polls):
      const hUnknown = createEndToEndFlowHarness({
        initialPathname: "/thread/main_chat_1",
        initialHistory: [],
        defaultGroupId: "gCreateUnknown",
        defaultBoundUrl: null,
        mainChatThreadIds: ["main_chat_1"],
        siteEvidenceMode: "manual",
      });
      const btnUnknown = hUnknown.mountNewChatButton({
        onClick: () => hUnknown.setRoutePath("/thread/unverified_side", false),
      });
      const resUnknown = await hUnknown.runPreClickCreationFlow({
        groupId: "gCreateUnknown",
        maxWaitPolls: 4,
      });
      assert.equal(btnUnknown.getClicks(), 1);
      assert.equal(resUnknown.confirmed, false);
      assert.equal(resUnknown.failReason, "creation_evidence_unknown");
      assert.equal(hUnknown.getGroupBoundUrl("gCreateUnknown"), null);
      assert.equal(hUnknown.getComposerInjections(), 0);
      assert.equal(hUnknown.submittedPrompts.length, 0);

      // 2. Mismatch evidence stops immediately on poll 0:
      const hMismatch = createEndToEndFlowHarness({
        initialPathname: "/thread/main_chat_1",
        initialHistory: [],
        defaultGroupId: "gCreateMismatch",
        defaultBoundUrl: null,
        siteEvidenceMode: "manual",
      });
      const btnMismatch = hMismatch.mountNewChatButton();
      let mismatchPolls = 0;
      const resMismatch = await hMismatch.runPreClickCreationFlow({
        groupId: "gCreateMismatch",
        createActionId: "act_bad_create",
        maxWaitPolls: 5,
        onWaitPoll: () => {
          mismatchPolls++;
          hMismatch.evidenceBook.recordCreationMismatch("act_bad_create");
        },
      });
      assert.equal(btnMismatch.getClicks(), 1);
      assert.equal(mismatchPolls, 1);
      assert.equal(resMismatch.confirmed, false);
      assert.equal(resMismatch.failReason, "creation_evidence_mismatch");
      assert.equal(hMismatch.getGroupBoundUrl("gCreateMismatch"), null);

      // 3. Document navigation mid-wait stops immediately:
      const hNav = createEndToEndFlowHarness({
        initialPathname: "/thread/main_chat_1",
        initialHistory: [],
        defaultGroupId: "gCreateNav",
        defaultBoundUrl: null,
        siteEvidenceMode: "manual",
      });
      const btnNav = hNav.mountNewChatButton();
      let navPolls = 0;
      const resNav = await hNav.runPreClickCreationFlow({
        groupId: "gCreateNav",
        maxWaitPolls: 5,
        onWaitPoll: () => {
          navPolls++;
          hNav.setRoutePath("/thread/reloaded_doc", true); // Full navigation bumps docRevision!
        },
      });
      assert.equal(btnNav.getClicks(), 1);
      assert.equal(navPolls, 1);
      assert.equal(resNav.confirmed, false);
      assert.equal(resNav.failReason, "creation_source_changed");
      assert.equal(hNav.getGroupBoundUrl("gCreateNav"), null);
      assert.equal(hNav.getComposerInjections(), 0);
      assert.equal(hNav.submittedPrompts.length, 0);
    });
  });

  describe("Item 5: Explicitly-unsubmitted cleanup persistence failure preserves unsubmitted fact and blocks new attempts until saved", () => {
    it("after no_composer + cleanup disk failure + stop, forbids new attempts until storage recovers, then allows 1 same-source active first-send while blocking cross-source empty send and keeping delivery_unknown unsettled", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/main_1",
        initialHistory: [],
        defaultGroupId: "gCleanupLatch",
        defaultBoundUrl: null,
        mainChatThreadIds: ["main_1"],
        siteEvidenceMode: "manual",
      });

      const newBtn = h.mountNewChatButton({
        onClick: () => h.setRoutePath("/thread/fresh_cleanup_side", false),
      });
      const created = await h.runPreClickCreationFlow({
        groupId: "gCleanupLatch",
        createActionId: "act_cleanup_1",
        onWaitPoll: (_idx, op) => {
          h.evidenceBook.recordDirectCreation(op, "fresh_cleanup_side");
        },
      });
      assert.equal(newBtn.getClicks(), 1);
      assert.equal(created.confirmed, true);

      // Hide composer -> hits `no_composer`, cleanup write fails, and user stops during retry wait:
      h.setComposerVisible(false);
      const firstTry = await h.attemptSend("新旁聊首问", {
        groupId: "gCleanupLatch",
        failUnsubmittedCleanupSaveOnAttempt: 0,
        stopDuringRetryWait: true,
      });
      assert.equal(firstTry.sent, false);
      assert.equal(firstTry.blockedReason, "stopped_during_no_composer_wait");
      assert.equal(h.getComposerInjections(), 0);
      assert.equal(h.submittedPrompts.length, 0);

      // While storage remains broken, even with composer visible, new attempts are FORBIDDEN (only cleanup is retried):
      h.setComposerVisible(true);
      h.setDiskSaveShouldFail(true);
      const blockedWhileDiskBroken = await h.attemptSend("新旁聊首问", {
        groupId: "gCleanupLatch",
        maxAttempts: 3,
      });
      assert.equal(blockedWhileDiskBroken.sent, false);
      assert.equal(blockedWhileDiskBroken.blockedReason, "cleanup_persist_failed");
      assert.equal(h.getComposerInjections(), 0);
      assert.equal(h.submittedPrompts.length, 0);

      // Storage recovers on the SAME document source -> cleans up unsubmitted record and performs 1 active first-send!
      h.setDiskSaveShouldFail(false);
      const recoveredSameSource = await h.attemptSend("新旁聊首问", { groupId: "gCleanupLatch" });
      assert.equal(recoveredSameSource.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.getComposerInjections(), 1);
      assert.equal(h.submittedPrompts.length, 1);

      // Control A: different document source after storage recovery does NOT first-send into an empty thread:
      const hDiffSrc = createEndToEndFlowHarness({
        initialPathname: "/thread/main_1",
        initialHistory: [],
        defaultGroupId: "gDiffSrc",
        defaultBoundUrl: null,
        siteEvidenceMode: "manual",
      });
      hDiffSrc.mountNewChatButton({
        onClick: () => hDiffSrc.setRoutePath("/thread/fresh_diff_src", false),
      });
      await hDiffSrc.runPreClickCreationFlow({
        groupId: "gDiffSrc",
        onWaitPoll: (_i, op) => hDiffSrc.evidenceBook.recordDirectCreation(op, "fresh_diff_src"),
      });
      hDiffSrc.setComposerVisible(false);
      await hDiffSrc.attemptSend("首问", {
        groupId: "gDiffSrc",
        failUnsubmittedCleanupSaveOnAttempt: 0,
        stopDuringRetryWait: true,
      });
      hDiffSrc.setComposerVisible(true);
      hDiffSrc.simulatePageReload("/thread/fresh_diff_src"); // New document source revokes FirstSendPermit!
      const afterReloadEmpty = await hDiffSrc.attemptSend("首问", { groupId: "gDiffSrc" });
      assert.equal(afterReloadEmpty.sent, false);
      assert.equal(afterReloadEmpty.blockedReason, "retry_soon");
      assert.equal(hDiffSrc.submittedPrompts.length, 0);

      // Control B: maybe-submitted (`delivery_unknown`) path MUST remain unsettled (`pending_turn_unsettled`):
      const hMaybe = createEndToEndFlowHarness({
        initialPathname: "/thread/side_maybe",
        defaultGroupId: "gMaybe",
        defaultBoundUrl: "https://muse.ai/thread/side_maybe",
        siteEvidenceMode: "manual",
      });
      const dropped = await hMaybe.attemptSend("可能已提交", {
        groupId: "gMaybe",
        dropScriptReturnOnAttempt: 0,
      });
      assert.equal(dropped.blockedReason, "delivery_unknown");
      const retryUnsettled = await hMaybe.attemptSend("再次重试", { groupId: "gMaybe" });
      assert.equal(retryUnsettled.sent, false);
      assert.equal(retryUnsettled.blockedReason, "pending_turn_unsettled");
    });
  });
});
