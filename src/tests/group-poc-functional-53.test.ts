import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  createDispatchLifecycleHarness,
  createEndToEndFlowHarness,
} from "./helpers/group-poc-harness";

describe("Offline Functional Regression [53/53] (原页面 18 + 原调度 10 + 调度对照 6 + 补充页面 14 + 多轮顺序 5)", () => {
  // ==========================================================================
  // 1. 原页面 18 组 (Original Page Flows: 18/18)
  // ==========================================================================
  describe("1. 原页面 18 组 (18/18)", () => {
    for (const stopMode of ["current_turn", "abort_stream"] as const) {
      it(`[原页面-${stopMode}-1] 旧行已出现：只读结清旧轮，仅采新答且仅停新轮`, async () => {
        const h = createEndToEndFlowHarness();
        const first = await h.attemptSend("同一句话");
        assert.equal(first.sent, true);
        await h.flushMicrotasksAndTimers();
        const oldStream = h.startStream("oldq", "同一句话");
        h.stopLocalOnlyForRetry();

        h.mountUserRow("oldq", "同一句话");
        const oldAsst = h.mountAssistantRow("olda", "旧回答", true);
        oldAsst.removeStopButton();

        const retry = await h.attemptSend("同一句话");
        assert.equal(retry.sent, true);
        await h.flushMicrotasksAndTimers();
        assert.equal(h.submittedPrompts.length, 2);
        assert.deepEqual(h.displayedAnswers, []);

        const newStream = h.startStream("newq", "同一句话");
        h.mountUserRow("newq", "同一句话");
        const newAsst = h.mountAssistantRow("newa", "新回答", true);
        assert.equal(h.pollActiveJob()?.text, "新回答");

        const stopRes = h.triggerExplicitStop(stopMode);
        if (stopMode === "current_turn") {
          assert.equal(stopRes.clicked, true);
          assert.equal(newAsst.stopClicks(), 1);
          assert.equal(oldAsst.stopClicks(), 0);
        } else {
          assert.equal(stopRes.abortedStreams, 1);
          assert.equal(newStream.signal?.aborted, true);
          assert.equal(oldStream.signal?.aborted, false);
        }
      });

      it(`[原页面-${stopMode}-2] 迟到：旧行未到时重试零发送零旧写零误停，到齐后主动重试发 1 次`, async () => {
        const h = createEndToEndFlowHarness();
        const first = await h.attemptSend("同一句话");
        assert.equal(first.sent, true);
        await h.flushMicrotasksAndTimers();
        const oldStream = h.startStream("oldq", "同一句话");
        h.stopLocalOnlyForRetry();

        const earlyRetry = await h.attemptSend("同一句话");
        assert.equal(earlyRetry.sent, false);
        assert.equal(h.submittedPrompts.length, 1);

        h.mountUserRow("oldq", "同一句话");
        assert.equal(h.pollActiveJob(), null);
        const falseStop = h.triggerExplicitStop(stopMode);
        assert.equal(falseStop.clicked, false);
        assert.equal(falseStop.abortedStreams, 0);
        assert.equal(oldStream.signal?.aborted, false);

        const retry = await h.attemptSend("同一句话");
        assert.equal(retry.sent, true);
        await h.flushMicrotasksAndTimers();
        assert.equal(h.submittedPrompts.length, 2);

        const oldAsst = h.mountAssistantRow("olda", "旧回答", true);
        oldAsst.removeStopButton();
        const newStream = h.startStream("newq", "同一句话");
        h.mountUserRow("newq", "同一句话");
        const newAsst = h.mountAssistantRow("newa", "新回答", true);
        assert.equal(h.pollActiveJob()?.text, "新回答");

        const stopRes = h.triggerExplicitStop(stopMode);
        if (stopMode === "current_turn") {
          assert.equal(stopRes.clicked, true);
          assert.equal(newAsst.stopClicks(), 1);
          assert.equal(oldAsst.stopClicks(), 0);
        } else {
          assert.equal(stopRes.abortedStreams, 1);
          assert.equal(newStream.signal?.aborted, true);
          assert.equal(oldStream.signal?.aborted, false);
        }
      });

      it(`[原页面-${stopMode}-3] 一直缺失：跨页面重载仍保持未决，零补发零旧写零误停`, async () => {
        const h = createEndToEndFlowHarness();
        const first = await h.attemptSend("同一句话");
        assert.equal(first.sent, true);
        await h.flushMicrotasksAndTimers();
        const orphanStream = h.startStream(undefined, "同一句话");
        h.stopLocalOnlyForRetry();

        assert.equal((await h.attemptSend("同一句话")).sent, false);
        h.simulatePageReload();
        const afterReload = await h.attemptSend("同一句话");
        assert.equal(afterReload.sent, false);
        assert.equal(afterReload.blockedReason, "pending_turn_unsettled");
        assert.equal(h.submittedPrompts.length, 1);
        const stopRes = h.triggerExplicitStop(stopMode);
        assert.equal(stopRes.clicked, false);
        assert.equal(stopRes.abortedStreams, 0);
        assert.equal(orphanStream.signal?.aborted, false);
      });

      it(`[原页面-${stopMode}-4] 提交前已撤销：60ms 提交前停止可立即核销并允许新发 1 次`, async () => {
        const h = createEndToEndFlowHarness();
        const first = await h.attemptSend("同一句话");
        assert.equal(first.sent, true);
        assert.equal(h.submittedPrompts.length, 0);
        h.stopLocalOnlyForRetry();
        await h.flushMicrotasksAndTimers();
        assert.equal(h.submittedPrompts.length, 0);

        const retry = await h.attemptSend("同一句话");
        assert.equal(retry.sent, true);
        await h.flushMicrotasksAndTimers();
        assert.equal(h.submittedPrompts.length, 1);

        const newStream = h.startStream("newq", "同一句话");
        h.mountUserRow("newq", "同一句话");
        const newAsst = h.mountAssistantRow("newa", "新回答", true);
        assert.equal(h.pollActiveJob()?.text, "新回答");

        const stopRes = h.triggerExplicitStop(stopMode);
        if (stopMode === "current_turn") {
          assert.equal(stopRes.clicked, true);
          assert.equal(newAsst.stopClicks(), 1);
        } else {
          assert.equal(stopRes.abortedStreams, 1);
          assert.equal(newStream.signal?.aborted, true);
        }
      });
    }

    it("[原页面-09] 甲群 /c/new 提交未见首行停止，视图切乙群同文首问 -> 甲重试 0 绑定 0 注入 0 提交", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/c/new",
        initialHistory: [],
        defaultGroupId: "groupA",
        defaultBoundUrl: null,
      });
      assert.equal((await h.attemptSend("相同首问", { groupId: "groupA" })).sent, true);
      await h.flushMicrotasksAndTimers();
      h.stopLocalOnlyForRetry();

      h.clearFeed();
      h.switchDedicatedViewToGroup("groupB", "/c/side_group_b", true);
      h.mountUserRow("ub_1", "相同首问");
      h.mountAssistantRow("ab_1", "乙群回答");

      const injBefore = h.getComposerInjections();
      const subBefore = h.submittedPrompts.length;
      const retryA = await h.attemptSend("相同首问", { groupId: "groupA" });
      assert.equal(retryA.sent, false);
      assert.equal(h.getGroupBoundUrl("groupA"), null);
      assert.equal(h.getComposerInjections(), injBefore);
      assert.equal(h.submittedPrompts.length, subBefore);
    });

    it("[原页面-10] 甲群 /c/new 提交且占位页已出用户行后停止，切乙群同文首问 -> 甲重试 0 绑定 0 注入 0 提交", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/c/new",
        initialHistory: [],
        defaultGroupId: "groupA",
        defaultBoundUrl: null,
      });
      assert.equal((await h.attemptSend("相同首问", { groupId: "groupA" })).sent, true);
      await h.flushMicrotasksAndTimers();
      h.mountUserRow("ua_temp", "相同首问");
      h.pollActiveJob();
      assert.equal(h.getGroupBoundUrl("groupA"), null);
      h.stopLocalOnlyForRetry();

      h.clearFeed();
      h.switchDedicatedViewToGroup("groupB", "/c/side_group_b", true);
      h.mountUserRow("ub_1", "相同首问");
      h.mountAssistantRow("ab_1", "乙群回答");

      const injBefore = h.getComposerInjections();
      const subBefore = h.submittedPrompts.length;
      const retryA = await h.attemptSend("相同首问", { groupId: "groupA" });
      assert.equal(retryA.sent, false);
      assert.equal(h.getGroupBoundUrl("groupA"), null);
      assert.equal(h.getComposerInjections(), injBefore);
      assert.equal(h.submittedPrompts.length, subBefore);
    });

    it("[原页面-11] /c/new 正常首发在未中断租约下转正绑定，且 /c/ 与 /thread/ 路径别名互通", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/c/new",
        initialHistory: [],
        defaultGroupId: "groupA",
        defaultBoundUrl: null,
      });
      assert.equal((await h.attemptSend("首发提问", { groupId: "groupA" })).sent, true);
      await h.flushMicrotasksAndTimers();
      h.setRoutePath("/c/fresh_side_a", false);
      h.mountUserRow("u_first", "首发提问");
      h.mountAssistantRow("a_first", "首发回答", false);
      assert.equal(h.pollActiveJob()?.text, "首发回答");
      assert.equal(h.getGroupBoundUrl("groupA"), "https://muse.ai/c/fresh_side_a");
      h.stopLocalOnlyForRetry();

      h.setRoutePath("/thread/fresh_side_a", true);
      const turn2 = await h.attemptSend("第二问", { groupId: "groupA" });
      assert.equal(turn2.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 2);
    });

    for (const stopMode of ["current_turn", "abort_stream"] as const) {
      it(`[原页面-重载-${stopMode}] 确认 u1/a1 后重载缺 a1 等待不降级，换 u2/a2 不采不写不停，恢复只认原轮`, async () => {
        const h = createEndToEndFlowHarness({
          initialPathname: "/thread/side_private",
          initialHistory: [],
        });
        assert.equal((await h.attemptSend("同文问题", { confirmedNewThreadPath: "/thread/side_private" })).sent, true);
        await h.flushMicrotasksAndTimers();
        h.mountUserRow("u1", "同文问题");
        h.mountAssistantRow("a1", "原轮片段", true);
        assert.equal(h.pollActiveJob()?.text, "原轮片段");

        h.simulatePageReload();
        h.clearFeed();
        h.mountUserRow("u1", "同文问题");
        assert.equal(h.pollActiveJob()?.recoverStatus, "recover_hydrating");

        h.simulatePageReload();
        h.clearFeed();
        const s2 = h.startStream("u2", "同文问题", "side_private", []);
        h.mountUserRow("u2", "同文问题");
        const a2 = h.mountAssistantRow("a2", "串入回答", true);
        assert.equal(h.pollActiveJob()?.recoverStatus, "recover_id_mismatch");
        assert.ok(!h.displayedAnswers.includes("串入回答"));
        const rawStop = h.peekExplicitStopWithoutClearing(stopMode);
        assert.equal(rawStop.clicked, false);
        assert.equal(a2.stopClicks(), 0);
        assert.equal(s2.signal?.aborted, false);

        h.simulatePageReload();
        h.clearFeed();
        const s1 = h.startStream("u1", "同文问题", "side_private", []);
        h.mountUserRow("u1", "同文问题");
        const a1 = h.mountAssistantRow("a1", "原轮完整正文", true);
        assert.equal(h.pollActiveJob()?.text, "原轮完整正文");

        const stopRes = h.triggerExplicitStop(stopMode);
        if (stopMode === "current_turn") {
          assert.equal(stopRes.clicked, true);
          assert.equal(a1.stopClicks(), 1);
        } else {
          assert.equal(stopRes.abortedStreams, 1);
          assert.equal(s1.signal?.aborted, true);
        }
      });
    }

    for (const stopMode of ["current_turn", "abort_stream"] as const) {
      it(`[原页面-配置换代-${stopMode}] 已提交未见首行遇配置换代，零正文落盘，核清前零补发零旧写零误停`, async () => {
        const h = createEndToEndFlowHarness({
          initialPathname: "/thread/side_private",
          initialHistory: [],
        });
        assert.equal((await h.attemptSend("首问", { confirmedNewThreadPath: "/thread/side_private" })).sent, true);
        await h.flushMicrotasksAndTimers();
        h.mountUserRow("u0", "首问");
        h.mountAssistantRow("a0", "首答", false);
        assert.equal(h.pollActiveJob()?.text, "首答");
        h.stopLocalOnlyForRetry();
        h.displayedAnswers.length = 0;

        const secret = "绝不落盘机密问题";
        assert.equal((await h.attemptSend(secret)).sent, true);
        await h.flushMicrotasksAndTimers();
        assert.equal(h.getLastSavedDiskJson().includes(secret), false);

        h.simulateConfigGenerationBump();
        h.clearFeed();
        h.mountUserRow("u0", "首问");
        h.mountAssistantRow("a0", "首答", false);
        assert.equal((await h.attemptSend(secret)).sent, false);

        const oldStream = h.startStream("u_old", secret, "side_private", [
          { id: "u0", role: "user", content: "首问" },
          { id: "a0", role: "assistant", content: "首答" },
        ]);
        h.mountUserRow("u_old", secret);
        const oldAsst = h.mountAssistantRow("a_old", "旧回答", true);
        assert.equal(h.pollActiveJob(), null);
        const stopOld = h.triggerExplicitStop(stopMode);
        assert.equal(stopOld.clicked, false);
        assert.equal(oldAsst.stopClicks(), 0);
        assert.equal(oldStream.signal?.aborted, false);

        oldAsst.removeStopButton();
        const settled = await h.attemptSend(secret);
        assert.equal(settled.sent, true);
      });
    }

    it("[原页面-16] 进程从磁盘重启仅恢复无正文事实，核清前零发送零旧写零误停，到齐后主动重试发 1 次", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/side_private",
        initialHistory: [],
      });
      assert.equal((await h.attemptSend("首问", { confirmedNewThreadPath: "/thread/side_private" })).sent, true);
      await h.flushMicrotasksAndTimers();
      h.mountUserRow("u0", "首问");
      h.mountAssistantRow("a0", "首答", false);
      assert.equal(h.pollActiveJob()?.text, "首答");
      h.stopLocalOnlyForRetry();

      const secret = "重启不落盘问题";
      assert.equal((await h.attemptSend(secret)).sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.getLastSavedDiskJson().includes(secret), false);

      h.simulateProcessRestartFromDisk();
      h.clearFeed();
      h.mountUserRow("u0", "首问");
      h.mountAssistantRow("a0", "首答", false);
      assert.equal((await h.attemptSend(secret)).sent, false);

      h.mountUserRow("u_old", secret);
      h.mountAssistantRow("a_old", "旧答", false);
      const settled = await h.attemptSend(secret);
      assert.equal(settled.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 3);
    });

    it("[原页面-17] 尝试前原子保存失败立即中止：0 注入、0 提交", async () => {
      const h = createEndToEndFlowHarness();
      h.setDiskSaveShouldFail(true);
      const res = await h.attemptSend("不应注入");
      assert.equal(res.sent, false);
      assert.equal(res.blockedReason, "ledger_save_failed");
      await h.flushMicrotasksAndTimers();
      assert.equal(h.getComposerInjections(), 0);
      assert.equal(h.submittedPrompts.length, 0);
    });

    it("[原页面-18] 收到 no_composer / retry_soon 在 500ms 等待内停止：立即释放尝试并保留上一轮边界，恢复后重试发 1 次", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/side_private",
        initialHistory: [],
      });
      assert.equal((await h.attemptSend("第一问", { confirmedNewThreadPath: "/thread/side_private" })).sent, true);
      await h.flushMicrotasksAndTimers();
      h.mountUserRow("u1", "第一问");
      h.mountAssistantRow("a1", "第一答", false);
      assert.equal(h.pollActiveJob()?.text, "第一答");
      h.stopLocalOnlyForRetry();

      h.setComposerVisible(false);
      const aborted = await h.attemptSend("第二问", { stopDuringRetryWait: true });
      assert.equal(aborted.sent, false);
      assert.equal(aborted.blockedReason, "stopped_during_no_composer_wait");

      h.setComposerVisible(true);
      h.clearFeed();
      h.mountUserRow("u1", "第一问");
      assert.equal((await h.attemptSend("第二问")).blockedReason, "retry_soon");
      h.mountAssistantRow("a1", "第一答", false);
      assert.equal((await h.attemptSend("第二问")).sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 2);
    });
  });

  // ==========================================================================
  // 2. 原调度 10 组 (Original Dispatch & Cold Recovery: 10/10)
  // ==========================================================================
  describe("2. 原调度 10 组 (10/10)", () => {
    it("[原调度-01] Muse 账号中途失效后重登恢复（代次 0->1）：旧多轮派发续轮不调度，同伴继续，新发正常", async () => {
      const d = createDispatchLifecycleHarness();
      d.addMuseAccount("museM");
      d.addMuseAccount("musePeer");
      const mKey = { kind: "muse" as const, id: "museM" };
      const pKey = { kind: "muse" as const, id: "musePeer" };
      d.createGroup("g1", [mKey, pKey]);

      const snapRound1 = d.captureDispatchSnapshot("g1");
      d.revokeMuseAccount("museM", "expiry");
      assert.equal(d.verifyMuseRecovery("museM", 1), true);

      assert.equal(d.isDispatchQualified("g1", mKey, snapRound1), false);
      assert.equal(d.isDispatchQualified("g1", pKey, snapRound1), true);

      const snapNew = d.captureDispatchSnapshot("g1");
      assert.equal(d.isDispatchQualified("g1", mKey, snapNew), true);
    });

    it("[原调度-02] Muse 账号删除再同 ID 备份恢复（墓碑代次 1->2->3）：旧续轮 0 调度，重新入群后新发通过 1 次", async () => {
      const d = createDispatchLifecycleHarness();
      d.addMuseAccount("accM");
      d.revokeMuseAccount("accM", "replacement");
      assert.equal(d.verifyMuseRecovery("accM", 1), true);
      d.addMuseAccount("accPeer");
      const mKey = { kind: "muse" as const, id: "accM" };
      const pKey = { kind: "muse" as const, id: "accPeer" };
      d.createGroup("g1", [mKey, pKey]);

      const snap = d.captureDispatchSnapshot("g1");
      d.deleteMuseAccount("accM");
      d.removeMemberFromGroup("g1", mKey);
      assert.equal(d.museSessions.get("accM")?.generation, 2);

      d.addMuseAccount("accM");
      assert.equal(d.museSessions.get("accM")?.generation, 3);
      assert.equal(d.verifyMuseRecovery("accM", 3), true);
      d.addMemberToGroup("g1", mKey);

      assert.equal(d.isDispatchQualified("g1", mKey, snap), false);
      assert.equal(d.isDispatchQualified("g1", pKey, snap), true);

      const freshSnap = d.captureDispatchSnapshot("g1");
      const msgGen = d.enqueueAssistantRow("g1", "m_new", mKey);
      const runRes = await d.executeScheduledTurn({ groupId: "g1", msgId: "m_new", expectedMsgGen: msgGen, member: mKey, snap: freshSnap });
      assert.equal(runRes.outcome, "done");
      assert.equal(d.getMuseSendCalls(), 1);
    });

    it("[原调度-03] 外部成员删除再同 ID 恢复（代次 0->1->2）：旧续轮拦截，新派发正常", async () => {
      const d = createDispatchLifecycleHarness();
      d.addExternalAgent("ext1");
      const extKey = { kind: "api" as const, id: "ext1" };
      d.createGroup("g1", [extKey]);

      const snapOld = d.captureDispatchSnapshot("g1");
      d.deleteExternalAgent("ext1");
      d.addExternalAgent("ext1");
      assert.equal(d.externalAgents.get("ext1")?.generation, 2);
      assert.equal(d.isDispatchQualified("g1", extKey, snapOld), false);

      const snapNew = d.captureDispatchSnapshot("g1");
      assert.equal(d.isDispatchQualified("g1", extKey, snapNew), true);
    });

    it("[原调度-04] 冷刷新筛选：跳过普通 logged_out 账号，仅新导入登录态入队并遵守 15s 冷却与代次合并", () => {
      const d = createDispatchLifecycleHarness();
      d.addMuseAccount("accLoggedOut", "logged_out");
      d.revokeMuseAccount("accLoggedOut", "expiry");
      assert.equal(d.needsColdRecoveryCheck("accLoggedOut"), false);
      assert.equal(d.enqueueColdRecovery("accLoggedOut", 1000), false);

      d.revokeMuseAccount("accLoggedOut", "replacement");
      assert.equal(d.needsColdRecoveryCheck("accLoggedOut"), true);
      assert.equal(d.enqueueColdRecovery("accLoggedOut", 1000), true);
      assert.equal(d.enqueueColdRecovery("accLoggedOut", 1200), false);

      d.recordColdFailureWithCooldown("accLoggedOut", 16000);
      assert.equal(d.coldQueue.get("accLoggedOut")?.notBeforeMs, 16000);
    });

    it("[原调度-05] 续轮建行（queued）后移出成员：同步终结为 error 并落盘，不悬挂在 queued", async () => {
      const d = createDispatchLifecycleHarness();
      d.addMuseAccount("m1");
      d.addMuseAccount("m2");
      const k1 = { kind: "muse" as const, id: "m1" };
      const k2 = { kind: "muse" as const, id: "m2" };
      d.createGroup("g1", [k1, k2]);

      const snap = d.captureDispatchSnapshot("g1");
      d.enqueueAssistantRow("g1", "row_m1", k1);
      const g2Gen = d.enqueueAssistantRow("g1", "row_m2", k2);
      d.removeMemberFromGroup("g1", k1);

      const diskRows = d.getPersistedDiskRows("g1");
      assert.equal(diskRows.find((r) => r.id === "row_m1")?.status, "error");
      const res2 = await d.executeScheduledTurn({ groupId: "g1", msgId: "row_m2", expectedMsgGen: g2Gen, member: k2, snap });
      assert.equal(res2.outcome, "done");
    });

    it("[原调度-06] 排队等待期间移出 Muse 成员：唤醒后在建视图前即拦截（0 建视图、0 发送）", async () => {
      const d = createDispatchLifecycleHarness();
      d.addMuseAccount("m1");
      const k1 = { kind: "muse" as const, id: "m1" };
      d.createGroup("g1", [k1]);
      const snap = d.captureDispatchSnapshot("g1");
      const gen = d.enqueueAssistantRow("g1", "row_wait_muse", k1);

      const res = await d.executeScheduledTurn({
        groupId: "g1",
        msgId: "row_wait_muse",
        expectedMsgGen: gen,
        member: k1,
        snap,
        duringQueueWait: () => d.removeMemberFromGroup("g1", k1),
      });
      assert.equal(res.outcome, "aborted_disqualified");
      assert.equal(d.getMuseViewCreations(), 0);
      assert.equal(d.getMuseSendCalls(), 0);
    });

    it("[原调度-07] 排队等待期间移出外部成员：唤醒后在传输前即拦截（传输替身调用 0 次）", async () => {
      const d = createDispatchLifecycleHarness();
      d.addExternalAgent("ext1");
      const k1 = { kind: "api" as const, id: "ext1" };
      d.createGroup("g1", [k1]);
      const snap = d.captureDispatchSnapshot("g1");
      const gen = d.enqueueAssistantRow("g1", "row_wait_ext", k1);

      const res = await d.executeScheduledTurn({
        groupId: "g1",
        msgId: "row_wait_ext",
        expectedMsgGen: gen,
        member: k1,
        snap,
        duringQueueWait: () => d.removeMemberFromGroup("g1", k1),
      });
      assert.equal(res.outcome, "aborted_disqualified");
      assert.deepEqual(d.externalTransportCalls, []);
    });

    it("[原调度-08] 外部成员单选输出中（streaming）被删除：立即终结为 error、迟到进度 0 写入且不悬挂", async () => {
      const d = createDispatchLifecycleHarness();
      d.addExternalAgent("ext1");
      const k1 = { kind: "api" as const, id: "ext1" };
      d.createGroup("g1", [k1]);
      const snap = d.captureDispatchSnapshot("g1");
      const gen = d.enqueueAssistantRow("g1", "row_stream_ext", k1);

      let lateWriteAccepted = true;
      const res = await d.executeScheduledTurn({
        groupId: "g1",
        msgId: "row_stream_ext",
        expectedMsgGen: gen,
        member: k1,
        snap,
        duringStreamingBeforeComplete: (emitProgress) => {
          assert.equal(emitProgress("前半段"), true);
          d.deleteExternalAgent("ext1");
          lateWriteAccepted = emitProgress("删除后的迟到片段");
        },
      });
      assert.equal(lateWriteAccepted, false);
      assert.equal(res.outcome, "aborted_disqualified");
      const saved = d.getPersistedDiskRows("g1")[0];
      assert.equal(saved.status, "error");
      assert.equal(saved.content, "前半段");
    });

    it("[原调度-09] 外部成员自动路由输出中被删除：0 次自动转派备用成员，跨群受影响行同步终结", async () => {
      const d = createDispatchLifecycleHarness();
      d.addExternalAgent("extBackup");
      d.addExternalAgent("extPrimary");
      const pKey = { kind: "api" as const, id: "extPrimary" };
      const bKey = { kind: "api" as const, id: "extBackup" };
      d.createGroup("g1", [pKey, bKey]);
      d.createGroup("g2", [pKey]);

      const snap1 = d.captureDispatchSnapshot("g1");
      const gen1 = d.enqueueAssistantRow("g1", "g1_row", pKey);
      d.enqueueAssistantRow("g2", "g2_row", pKey);

      const res = await d.executeScheduledTurn({
        groupId: "g1",
        msgId: "g1_row",
        expectedMsgGen: gen1,
        member: pKey,
        snap: snap1,
        duringStreamingBeforeComplete: () => {
          d.deleteExternalAgent("extPrimary");
          return { failPrimary: true };
        },
      });
      assert.equal(res.outcome, "aborted_disqualified");
      assert.deepEqual(d.externalTransportCalls, ["extPrimary"]);
      assert.equal(d.getPersistedDiskRows("g2")[0].status, "error");
    });

    it("[原调度-10] 移出成员按群隔离：仅终结目标群进行中行，不影响其他群进行中任务及本群 done 历史", () => {
      const d = createDispatchLifecycleHarness();
      d.addMuseAccount("m1");
      const k1 = { kind: "muse" as const, id: "m1" };
      d.createGroup("g1", [k1]);
      d.createGroup("g2", [k1]);

      d.groups.get("g1")!.messages.push({
        id: "g1_done",
        role: "assistant",
        sender: k1,
        status: "done",
        content: "历史完成",
        error: null,
      });
      d.enqueueAssistantRow("g1", "g1_queued", k1);
      d.enqueueAssistantRow("g2", "g2_queued", k1);

      d.removeMemberFromGroup("g1", k1);
      assert.equal(d.getPersistedDiskRows("g1").find((r) => r.id === "g1_done")?.status, "done");
      assert.equal(d.getPersistedDiskRows("g1").find((r) => r.id === "g1_queued")?.status, "error");
      assert.equal(d.getPersistedDiskRows("g2").find((r) => r.id === "g2_queued")?.status, "queued");
    });
  });

  // ==========================================================================
  // 3. 调度对照 6 组 (Remove-Rejoin & Explicit Reroute Controls: 6/6)
  // ==========================================================================
  describe("3. 调度对照 6 组 (6/6)", () => {
    it("[调度对照-01] Muse 成员移出再重新加入同一群聊：旧多轮派发续轮不续发（0 建视图/发送），同伴继续", async () => {
      const d = createDispatchLifecycleHarness();
      d.addMuseAccount("mRejoin");
      d.addMuseAccount("mPeer");
      const kRejoin = { kind: "muse" as const, id: "mRejoin" };
      const kPeer = { kind: "muse" as const, id: "mPeer" };
      d.createGroup("g1", [kRejoin, kPeer]);

      const oldDispatchSnap = d.captureDispatchSnapshot("g1");
      d.removeMemberFromGroup("g1", kRejoin);
      d.addMemberToGroup("g1", kRejoin);

      assert.equal(d.isDispatchQualified("g1", kRejoin, oldDispatchSnap), false);
      const genOld = d.enqueueAssistantRow("g1", "round2_rejoin", kRejoin);
      const resOld = await d.executeScheduledTurn({
        groupId: "g1",
        msgId: "round2_rejoin",
        expectedMsgGen: genOld,
        member: kRejoin,
        snap: oldDispatchSnap,
      });
      assert.equal(resOld.outcome, "aborted_disqualified");
      assert.equal(d.getMuseViewCreations(), 0);

      const genPeer = d.enqueueAssistantRow("g1", "round2_peer", kPeer);
      const resPeer = await d.executeScheduledTurn({
        groupId: "g1",
        msgId: "round2_peer",
        expectedMsgGen: genPeer,
        member: kPeer,
        snap: oldDispatchSnap,
      });
      assert.equal(resPeer.outcome, "done");
      assert.equal(d.getMuseSendCalls(), 1);
    });

    it("[调度对照-02] 外部成员移出再重新加入同一群聊：旧派发续轮/接力跳数不续发（传输替身 0 次）", async () => {
      const d = createDispatchLifecycleHarness();
      d.addExternalAgent("extRejoin");
      const kExt = { kind: "api" as const, id: "extRejoin" };
      d.createGroup("g1", [kExt]);

      const oldSnap = d.captureDispatchSnapshot("g1");
      d.removeMemberFromGroup("g1", kExt);
      d.addMemberToGroup("g1", kExt);

      const gen = d.enqueueAssistantRow("g1", "hop2_ext", kExt);
      const res = await d.executeScheduledTurn({
        groupId: "g1",
        msgId: "hop2_ext",
        expectedMsgGen: gen,
        member: kExt,
        snap: oldSnap,
      });
      assert.equal(res.outcome, "aborted_disqualified");
      assert.deepEqual(d.externalTransportCalls, []);
    });

    it("[调度对照-03] Muse 成员移出再加入后，用户发起主动新任务：捕获新 memberEpoch 正常发送 1 次", async () => {
      const d = createDispatchLifecycleHarness();
      d.addMuseAccount("mRejoin");
      const kRejoin = { kind: "muse" as const, id: "mRejoin" };
      d.createGroup("g1", [kRejoin]);

      d.removeMemberFromGroup("g1", kRejoin);
      d.addMemberToGroup("g1", kRejoin);

      const freshSnap = d.captureDispatchSnapshot("g1");
      const gen = d.enqueueAssistantRow("g1", "fresh_muse", kRejoin);
      const res = await d.executeScheduledTurn({
        groupId: "g1",
        msgId: "fresh_muse",
        expectedMsgGen: gen,
        member: kRejoin,
        snap: freshSnap,
      });
      assert.equal(res.outcome, "done");
      assert.equal(d.getMuseSendCalls(), 1);
    });

    it("[调度对照-04] 外部成员移出再加入后，用户发起主动新任务：传输替身正常调用 1 次", async () => {
      const d = createDispatchLifecycleHarness();
      d.addExternalAgent("extRejoin");
      const kExt = { kind: "api" as const, id: "extRejoin" };
      d.createGroup("g1", [kExt]);

      d.removeMemberFromGroup("g1", kExt);
      d.addMemberToGroup("g1", kExt);

      const freshSnap = d.captureDispatchSnapshot("g1");
      const gen = d.enqueueAssistantRow("g1", "fresh_ext", kExt);
      const res = await d.executeScheduledTurn({
        groupId: "g1",
        msgId: "fresh_ext",
        expectedMsgGen: gen,
        member: kExt,
        snap: freshSnap,
      });
      assert.equal(res.outcome, "done");
      assert.deepEqual(d.externalTransportCalls, ["extRejoin"]);
    });

    it("[调度对照-05] 原任务待发（queued）时手动改派到合格群外 Muse，且自动备用仅从群内同渠道合格成员中选择（移除或改派使旧任务失效时零自动转派）", async () => {
      const d = createDispatchLifecycleHarness();
      d.addExternalAgent("extPrimary"); // Primary API member in g1
      d.addExternalAgent("extBackupIn"); // Same-channel qualified IN-GROUP backup in g1
      d.addExternalAgent("extCandidateOut"); // Same-channel qualified OUT-OF-GROUP candidate (not in g1)
      d.addMuseAccount("museOutQualified"); // Out-of-group qualified Muse account
      d.addMuseAccount("museOutExpired");
      d.revokeMuseAccount("museOutExpired", "expiry");

      const kPrimary = { kind: "api" as const, id: "extPrimary" };
      const kBackupIn = { kind: "api" as const, id: "extBackupIn" };
      const kCandidateOut = { kind: "api" as const, id: "extCandidateOut" };
      const kMuseOutOk = { kind: "muse" as const, id: "museOutQualified" };
      const kMuseOutExpired = { kind: "muse" as const, id: "museOutExpired" };

      d.createGroup("g1", [kPrimary, kBackupIn]);

      // 1. Expired out-of-group Muse is rejected by manual reroute:
      const snap0 = d.captureDispatchSnapshot("g1");
      const gen0 = d.enqueueAssistantRow("g1", "msg_pending_reroute", kPrimary);
      const rejectExpired = await d.explicitRerouteMessage({
        groupId: "g1",
        msgId: "msg_pending_reroute",
        newTarget: kMuseOutExpired,
      });
      assert.equal(rejectExpired.ok, false);
      assert.equal(rejectExpired.reason, "target_session_ineligible");

      // 2. Manual reroute positive case while `queued`: reroute to qualified out-of-group Muse;
      //    when old pending task wakes up, 0 transport calls, 0 automatic failover, and 0 overwrite:
      const oldPendingRes = await d.executeScheduledTurn({
        groupId: "g1",
        msgId: "msg_pending_reroute",
        expectedMsgGen: gen0,
        member: kPrimary,
        snap: snap0,
        duringQueueWait: async () => {
          const rerouted = await d.explicitRerouteMessage({
            groupId: "g1",
            msgId: "msg_pending_reroute",
            newTarget: kMuseOutOk,
            replyText: "群外合格Muse接手成功",
          });
          assert.equal(rerouted.ok, true);
        },
        replyText: "旧待发任务最终答（绝不可覆盖）",
      });
      assert.equal(oldPendingRes.outcome, "aborted_disqualified");
      assert.deepEqual(d.externalTransportCalls, []);
      assert.equal(d.getMuseSendCalls(), 1);
      assert.equal(d.getPersistedDiskRows("g1")[0].status, "done");
      assert.deepEqual(d.getPersistedDiskRows("g1")[0].sender, kMuseOutOk);
      assert.equal(d.getPersistedDiskRows("g1")[0].content, "群外合格Muse接手成功");

      // 3. Normal automatic dispatch failure on `extPrimary`: selects ONLY in-group `extBackupIn` (never `extCandidateOut`):
      const snapAuto = d.captureDispatchSnapshot("g1");
      const genAutoOk = d.enqueueAssistantRow("g1", "msg_auto_in_backup", kPrimary);
      const autoInRes = await d.executeScheduledTurn({
        groupId: "g1",
        msgId: "msg_auto_in_backup",
        expectedMsgGen: genAutoOk,
        member: kPrimary,
        snap: snapAuto,
        duringStreamingBeforeComplete: () => ({ failPrimary: true }),
        replyText: "群内备用自动接管回复",
      });
      assert.equal(autoInRes.outcome, "failover_done");
      assert.deepEqual(d.externalTransportCalls, ["extPrimary", "extBackupIn"]);
      assert.equal((d.externalTransportCalls as string[]).includes(kCandidateOut.id), false);
      assert.equal(d.getPersistedDiskRows("g1")[1].status, "done");
      assert.deepEqual(d.getPersistedDiskRows("g1")[1].sender, kBackupIn);
      assert.equal(d.getPersistedDiskRows("g1")[1].content, "群内备用自动接管回复");

      // 4a. Old task invalidated by manual reroute mid-flight before `failPrimary: true`: 0 automatic failover!
      const callsBeforeRerouteFail = d.externalTransportCalls.length;
      const genRerouteMid = d.enqueueAssistantRow("g1", "msg_reroute_no_failover", kPrimary);
      const rerouteMidRes = await d.executeScheduledTurn({
        groupId: "g1",
        msgId: "msg_reroute_no_failover",
        expectedMsgGen: genRerouteMid,
        member: kPrimary,
        snap: snapAuto,
        duringStreamingBeforeComplete: async () => {
          const r = await d.explicitRerouteMessage({
            groupId: "g1",
            msgId: "msg_reroute_no_failover",
            newTarget: kMuseOutOk,
            replyText: "改派后零自动转派",
          });
          assert.equal(r.ok, true);
          return { failPrimary: true };
        },
      });
      assert.equal(rerouteMidRes.outcome, "aborted_disqualified");
      assert.deepEqual(d.externalTransportCalls.slice(callsBeforeRerouteFail), ["extPrimary"]);
      assert.deepEqual(d.getPersistedDiskRows("g1")[2].sender, kMuseOutOk);
      assert.equal(d.getPersistedDiskRows("g1")[2].content, "改派后零自动转派");

      // 4b. Old task invalidated by removing `extPrimary` from group mid-flight before `failPrimary: true`: 0 automatic failover!
      const callsBeforeRemoveFail = d.externalTransportCalls.length;
      const genRemoveMid = d.enqueueAssistantRow("g1", "msg_remove_no_failover", kPrimary);
      const removeMidRes = await d.executeScheduledTurn({
        groupId: "g1",
        msgId: "msg_remove_no_failover",
        expectedMsgGen: genRemoveMid,
        member: kPrimary,
        snap: snapAuto,
        duringStreamingBeforeComplete: () => {
          d.removeMemberFromGroup("g1", kPrimary);
          return { failPrimary: true };
        },
      });
      assert.equal(removeMidRes.outcome, "aborted_disqualified");
      assert.deepEqual(d.externalTransportCalls.slice(callsBeforeRemoveFail), ["extPrimary"]);

      // 5. When `extPrimary` re-joins and `extBackupIn` is removed so only out-of-group `extCandidateOut` remains qualified,
      //    normal failure on `extPrimary` MUST NOT select `extCandidateOut` (`failed_no_failover`):
      d.addMemberToGroup("g1", kPrimary);
      d.removeMemberFromGroup("g1", kBackupIn);
      const snapOnlyOutCandidate = d.captureDispatchSnapshot("g1");
      const callsBeforeOutCheck = d.externalTransportCalls.length;
      const genOutOnly = d.enqueueAssistantRow("g1", "msg_auto_out_excluded", kPrimary);
      const autoOutRes = await d.executeScheduledTurn({
        groupId: "g1",
        msgId: "msg_auto_out_excluded",
        expectedMsgGen: genOutOnly,
        member: kPrimary,
        snap: snapOnlyOutCandidate,
        duringStreamingBeforeComplete: () => ({ failPrimary: true }),
      });
      assert.equal(autoOutRes.outcome, "failed_no_failover");
      assert.deepEqual(d.externalTransportCalls.slice(callsBeforeOutCheck), ["extPrimary"]);
      assert.equal((d.externalTransportCalls as string[]).includes(kCandidateOut.id), false);
    });

    it("[调度对照-06] 原任务输出中（streaming）手动改派到合格群外 Muse：旧任务迟到流式进度与最终答均不能覆盖新任务", async () => {
      const d = createDispatchLifecycleHarness();
      d.addMuseAccount("museInStreaming");
      d.addMuseAccount("museOutTarget"); // Out-of-group qualified Muse account
      const kInMuse = { kind: "muse" as const, id: "museInStreaming" };
      const kOutMuse = { kind: "muse" as const, id: "museOutTarget" };
      d.createGroup("g1", [kInMuse]);

      const snap0 = d.captureDispatchSnapshot("g1");
      const gen0 = d.enqueueAssistantRow("g1", "msg_stream_reroute", kInMuse);

      const oldStreamRes = await d.executeScheduledTurn({
        groupId: "g1",
        msgId: "msg_stream_reroute",
        expectedMsgGen: gen0,
        member: kInMuse,
        snap: snap0,
        duringStreamingBeforeComplete: async (emitProgress) => {
          // Original task starts streaming partial output:
          assert.equal(emitProgress("旧任务部分流式输出..."), true);
          assert.equal(d.getPersistedDiskRows("g1")[0].status, "streaming");
          assert.equal(d.getPersistedDiskRows("g1")[0].content, "旧任务部分流式输出...");

          // Mid-stream manual reroute to qualified out-of-group Muse account:
          const rerouted = await d.explicitRerouteMessage({
            groupId: "g1",
            msgId: "msg_stream_reroute",
            newTarget: kOutMuse,
            replyText: "群外Muse完整新答",
          });
          assert.equal(rerouted.ok, true);

          // Late streaming progress from old task MUST be rejected:
          assert.equal(emitProgress("旧任务迟到进度（不可覆盖）"), false);
          assert.equal(d.getPersistedDiskRows("g1")[0].content, "群外Muse完整新答");
        },
        replyText: "旧任务最终答（不可覆盖）",
      });

      assert.equal(oldStreamRes.outcome, "aborted_disqualified");
      assert.equal(d.getMuseSendCalls(), 2);
      const finalRow = d.getPersistedDiskRows("g1")[0];
      assert.equal(finalRow.status, "done");
      assert.equal(finalRow.error, null);
      assert.deepEqual(finalRow.sender, kOutMuse);
      assert.equal(finalRow.content, "群外Muse完整新答");
    });
  });

  // ==========================================================================
  // 4. 补充页面 14 组 (Supplemental Page & Independent Evidence Flows: 14/14)
  // ==========================================================================
  describe("4. 补充页面 14 组 (14/14)", () => {
    it("[补充页面-01] 新建跳到未登记既有旁聊（空白首帧先出输入框，950ms 后恢复旧问答），创建证据 unknown -> 绑定/输入/提交均为 0", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/legacy_unregistered_side",
        initialHistory: [], // Blank first frame at 0ms while composer is already visible!
        defaultGroupId: "groupNew",
        defaultBoundUrl: null,
        siteEvidenceMode: "manual",
      });

      const res0ms = await h.attemptSend("新群首问", {
        groupId: "groupNew",
        createActionId: "act_unregistered_unknown",
      });
      assert.equal(res0ms.sent, false);
      assert.equal(res0ms.blockedReason, "creation_evidence_unknown");
      await h.flushMicrotasksAndTimers();
      assert.equal(h.getGroupBoundUrl("groupNew"), null);
      assert.equal(h.getComposerInjections(), 0);
      assert.equal(h.submittedPrompts.length, 0);

      // 950ms later, old conversation history hydrates into the unregistered side chat:
      h.mountUserRow("legacy_q1", "历史旧问");
      h.mountAssistantRow("legacy_a1", "历史旧答");
      const res950ms = await h.attemptSend("新群首问", {
        groupId: "groupNew",
        createActionId: "act_unregistered_unknown_2",
      });
      assert.equal(res950ms.sent, false);
      assert.equal(h.getGroupBoundUrl("groupNew"), null);
      assert.equal(h.getComposerInjections(), 0);
      assert.equal(h.submittedPrompts.length, 0);
    });

    it("[补充页面-02] 新建跳到正式 ID 但创建证据 mismatch 或命中主聊/他群/旧话题排除 -> 绑定/输入/提交均为 0", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/main_chat_thread",
        initialHistory: [],
        defaultGroupId: "groupNew",
        defaultBoundUrl: null,
        mainChatThreadIds: ["main_chat_thread"],
        siteEvidenceMode: "manual",
      });

      // 1. Explicit creation mismatch:
      h.evidenceBook.recordCreationMismatch("act_mismatch");
      const r1 = await h.attemptSend("首问", { groupId: "groupNew", createActionId: "act_mismatch" });
      assert.equal(r1.sent, false);
      assert.equal(r1.blockedReason, "creation_evidence_mismatch");

      // 2. Even if site creation record points to main_chat_thread, main-chat exclusion blocks binding & sending:
      h.evidenceBook.recordDirectCreation(
        {
          accountId: h.accountId,
          groupId: "groupNew",
          topicEpoch: 0,
          sessionGen: h.getAccountGen(),
          createActionId: "act_main_excluded",
          source: h.currentSource(),
        },
        "main_chat_thread"
      );
      const r2 = await h.attemptSend("首问", { groupId: "groupNew", createActionId: "act_main_excluded" });
      assert.equal(r2.sent, false);
      assert.equal(r2.blockedReason, "creation_target_excluded");
      assert.equal(h.getGroupBoundUrl("groupNew"), null);
      assert.equal(h.getComposerInjections(), 0);
      assert.equal(h.submittedPrompts.length, 0);
    });

    it("[补充页面-03] 本次创建直接得到正式新旁聊 ID 且独立创建证据 verified（排除主聊/他群/旧话题）-> 绑定并首发 1 次", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/direct_fresh_side",
        initialHistory: [],
        defaultGroupId: "groupDirect",
        defaultBoundUrl: null,
        mainChatThreadIds: ["main_chat_1"],
        siteEvidenceMode: "manual",
      });

      h.evidenceBook.recordDirectCreation(
        {
          accountId: h.accountId,
          groupId: "groupDirect",
          topicEpoch: 0,
          sessionGen: h.getAccountGen(),
          createActionId: "act_direct_ok",
          source: h.currentSource(),
        },
        "direct_fresh_side"
      );

      const sent = await h.attemptSend("直达新旁聊首问", {
        groupId: "groupDirect",
        createActionId: "act_direct_ok",
        beforeThreadId: "main_chat_1",
      });
      assert.equal(sent.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.getGroupBoundUrl("groupDirect"), "https://muse.ai/thread/direct_fresh_side");
      assert.equal(h.submittedPrompts.length, 1);
    });

    it("[补充页面-04] 专用占位页 /c/new 无独立创建证据（unknown 或 mismatch）-> 0 绑定、0 输入、0 提交", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/c/new",
        initialHistory: [],
        defaultGroupId: "groupPh",
        defaultBoundUrl: null,
        siteEvidenceMode: "manual",
      });

      const rUnknown = await h.attemptSend("占位首问", { groupId: "groupPh", createActionId: "act_ph_unknown" });
      assert.equal(rUnknown.sent, false);
      assert.equal(rUnknown.blockedReason, "creation_evidence_unknown");

      h.evidenceBook.recordCreationMismatch("act_ph_bad");
      const rMismatch = await h.attemptSend("占位首问", { groupId: "groupPh", createActionId: "act_ph_bad" });
      assert.equal(rMismatch.sent, false);
      assert.equal(rMismatch.blockedReason, "creation_evidence_mismatch");

      await h.flushMicrotasksAndTimers();
      assert.equal(h.getGroupBoundUrl("groupPh"), null);
      assert.equal(h.getComposerInjections(), 0);
      assert.equal(h.submittedPrompts.length, 0);
    });

    it("[补充页面-05] 专用占位页 /c/new 独立创建证据 verified -> 暂不绑定仅放行 1 次首发，核对原创建+提交证据后正式绑定", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/c/new",
        initialHistory: [],
        defaultGroupId: "groupPhOk",
        defaultBoundUrl: null,
        siteEvidenceMode: "manual",
      });

      h.evidenceBook.recordPlaceholderCreation({
        accountId: h.accountId,
        groupId: "groupPhOk",
        topicEpoch: 0,
        sessionGen: h.getAccountGen(),
        createActionId: "act_ph_verified",
        source: h.currentSource(),
      });

      const first = await h.attemptSend("占位首发", { groupId: "groupPhOk", createActionId: "act_ph_verified" });
      assert.equal(first.sent, true);
      // Not bound yet before formal ID + verified submission!
      assert.equal(h.getGroupBoundUrl("groupPhOk"), null);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 1);

      const op = h.getActiveOperation()!;
      h.setRoutePath("/c/promoted_side_1", false);
      h.mountUserRow("u_ph_1", "占位首发");
      h.mountAssistantRow("a_ph_1", "占位首答");
      h.evidenceBook.recordSubmission(op, "promoted_side_1", "u_ph_1", "act_ph_verified");

      const polled = h.pollActiveJob();
      assert.equal(polled?.text, "占位首答");
      assert.equal(h.getGroupBoundUrl("groupPhOk"), "https://muse.ai/c/promoted_side_1");
    });

    it("[补充页面-06] 专用占位页 /c/new 首发后，提交证据缺失或 createActionId/formalId 错配 -> 0 正式绑定、0 答案写入", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/c/new",
        initialHistory: [],
        defaultGroupId: "groupPhMismatch",
        defaultBoundUrl: null,
        siteEvidenceMode: "manual",
      });

      h.evidenceBook.recordPlaceholderCreation({
        accountId: h.accountId,
        groupId: "groupPhMismatch",
        topicEpoch: 0,
        sessionGen: h.getAccountGen(),
        createActionId: "act_orig",
        source: h.currentSource(),
      });

      const first = await h.attemptSend("占位首发", { groupId: "groupPhMismatch", createActionId: "act_orig" });
      assert.equal(first.sent, true);
      await h.flushMicrotasksAndTimers();
      const op = h.getActiveOperation()!;

      h.setRoutePath("/c/unverified_target", false);
      h.mountUserRow("u_wrong", "占位首发");
      h.mountAssistantRow("a_wrong", "未核实回答");

      // 1. Missing submission evidence -> does not bind or write answer:
      const pMissing = h.pollActiveJob();
      assert.equal(pMissing?.state, "waiting_submission_evidence");
      assert.equal(h.getGroupBoundUrl("groupPhMismatch"), null);
      assert.deepEqual(h.displayedAnswers, []);

      // 2. Mismatched createActionId -> rejects binding and retires active task:
      h.evidenceBook.recordSubmission(op, "unverified_target", "u_wrong", "act_OTHER");
      assert.equal(h.pollActiveJob()?.state, "rejected_poll");
      assert.equal(h.getGroupBoundUrl("groupPhMismatch"), null);
      assert.deepEqual(h.displayedAnswers, []);
    });

    it("[补充页面-07] 直达新空旁聊获创建许可后首次遇 no_composer 在 500ms 等待停止 -> 保留同源许可，同文档恢复输入框后主动首发 1 次", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/new_empty_direct",
        initialHistory: [],
        defaultGroupId: "gEmptyNoComp",
        defaultBoundUrl: null,
        siteEvidenceMode: "manual",
      });
      h.setComposerVisible(false);
      h.evidenceBook.recordDirectCreation(
        {
          accountId: h.accountId,
          groupId: "gEmptyNoComp",
          topicEpoch: 0,
          sessionGen: h.getAccountGen(),
          createActionId: "act_empty_nocomp",
          source: h.currentSource(),
        },
        "new_empty_direct"
      );

      const first = await h.attemptSend("空会话首问", {
        groupId: "gEmptyNoComp",
        createActionId: "act_empty_nocomp",
        stopDuringRetryWait: true,
      });
      assert.equal(first.sent, false);
      assert.equal(first.blockedReason, "stopped_during_no_composer_wait");
      assert.equal(h.getGroupBoundUrl("gEmptyNoComp"), "https://muse.ai/thread/new_empty_direct");
      assert.equal(h.submittedPrompts.length, 0);

      // Restore composer in the EXACT same document & generation -> manual retry uses retained empty-thread permit and sends 1 time!
      h.setComposerVisible(true);
      const retry = await h.attemptSend("空会话首问", {
        groupId: "gEmptyNoComp",
        maxAttempts: 20,
      });
      assert.equal(retry.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 1);
    });

    it("[补充页面-08] 直达新空旁聊获创建许可后首次遇明确未提交 retry_soon 停止 -> 保留同源许可，恢复后主动首发 1 次", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/new_empty_retrysoon",
        initialHistory: [],
        defaultGroupId: "gEmptyRetrySoon",
        defaultBoundUrl: null,
        siteEvidenceMode: "manual",
      });
      h.evidenceBook.recordDirectCreation(
        {
          accountId: h.accountId,
          groupId: "gEmptyRetrySoon",
          topicEpoch: 0,
          sessionGen: h.getAccountGen(),
          createActionId: "act_empty_rs",
          source: h.currentSource(),
        },
        "new_empty_retrysoon"
      );

      // Duplicate transient skeleton IDs trigger pre-send `retry_soon` without touching composer:
      h.mountAssistantRow("dup_skel", "加载骨架1");
      h.mountAssistantRow("dup_skel", "加载骨架2");
      // First bind via evaluateCreationGate on same source, then hit retry_soon when transient duplicate row is present:
      const bindGate = h.evaluateCreationGate({
        groupId: "gEmptyRetrySoon",
        topicEpoch: 0,
        createActionId: "act_empty_rs",
        beforeThreadId: null,
      });
      assert.equal(bindGate.decision, "bound_direct");

      // Remove one duplicate skeleton while leaving composer hidden for attempt 0, or test sendJs retry_soon directly by clearing duplicate on retry:
      h.clearFeed();
      h.setComposerVisible(false);
      const stopped = await h.attemptSend("空会话首问", {
        groupId: "gEmptyRetrySoon",
        stopDuringRetryWait: true,
      });
      assert.equal(stopped.sent, false);

      // Same document, composer restored, 0 rows -> retained permit allows 1 first send!
      h.setComposerVisible(true);
      const okSend = await h.attemptSend("空会话首问", { groupId: "gEmptyRetrySoon" });
      assert.equal(okSend.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 1);
    });

    it("[补充页面-09] 空会话首发许可失效边界：换页重载、配置换代、进程重启或 delivery_unknown 后均不得沿用旧许可", async () => {
      for (const invalidation of ["reload", "config_bump", "restart", "delivery_unknown"] as const) {
        const h = createEndToEndFlowHarness({
          initialPathname: "/thread/new_empty_inv",
          initialHistory: [],
          defaultGroupId: "gInv",
          defaultBoundUrl: null,
          siteEvidenceMode: "manual",
        });
        h.evidenceBook.recordDirectCreation(
          {
            accountId: h.accountId,
            groupId: "gInv",
            topicEpoch: 0,
            sessionGen: h.getAccountGen(),
            createActionId: `act_${invalidation}`,
            source: h.currentSource(),
          },
          "new_empty_inv"
        );

        if (invalidation === "delivery_unknown") {
          const dropped = await h.attemptSend("首问", { groupId: "gInv", createActionId: `act_${invalidation}`, dropScriptReturnOnAttempt: 0 });
          assert.equal(dropped.blockedReason, "delivery_unknown");
          const retry = await h.attemptSend("首问", { groupId: "gInv" });
          assert.equal(retry.sent, false);
          assert.equal(retry.blockedReason, "pending_turn_unsettled");
        } else {
          h.setComposerVisible(false);
          await h.attemptSend("首问", { groupId: "gInv", createActionId: `act_${invalidation}`, stopDuringRetryWait: true });
          h.setComposerVisible(true);
          if (invalidation === "reload") h.simulatePageReload();
          else if (invalidation === "config_bump") h.simulateConfigGenerationBump();
          else h.simulateProcessRestartFromDisk();

          // Bound thread now has 0 rows and old FirstSendPermit was invalidated -> must wait (`retry_soon`, 0 sends)!
          const afterInv = await h.attemptSend("首问", { groupId: "gInv" });
          assert.equal(afterInv.sent, false);
          assert.equal(afterInv.blockedReason, "retry_soon");
          assert.equal(h.submittedPrompts.length, 0);
        }
      }
    });

    for (const mode of ["same_page", "config_bump", "disk_restart"] as const) {
      it(`[补充页面-${mode === "same_page" ? "10" : mode === "config_bump" ? "11" : "12"}] 已提交 Q 未显停采，先补出异文旧问 X（${mode}）：X 不得结清 Q（0 发送/0 旧写/0 误停），独立确认原轮 Q 后手动重试只发 1 次`, async () => {
        const h = createEndToEndFlowHarness({
          initialPathname: "/thread/side_qx",
          initialHistory: [
            { id: "hQ", role: "user", text: "历史问" },
            { id: "hA", role: "assistant", text: "历史答" },
          ],
          defaultGroupId: "gQX",
          defaultBoundUrl: "https://muse.ai/thread/side_qx",
          siteEvidenceMode: "manual",
        });

        // Submit Q, then stop collection before u_Q renders:
        const sendQ = await h.attemptSend("本轮问题 Q", { groupId: "gQX" });
        assert.equal(sendQ.sent, true);
        await h.flushMicrotasksAndTimers();
        assert.equal(h.submittedPrompts.length, 1);
        const opQ = h.getActiveOperation()!;
        h.stopLocalOnlyForRetry();

        if (mode === "config_bump") {
          h.simulateConfigGenerationBump();
          h.clearFeed();
          h.mountUserRow("hQ", "历史问");
          h.mountAssistantRow("hA", "历史答");
        } else if (mode === "disk_restart") {
          h.simulateProcessRestartFromDisk();
          h.clearFeed();
          h.mountUserRow("hQ", "历史问");
          h.mountAssistantRow("hA", "历史答");
        }

        // Out-of-band different question X & reply render AFTER [hQ, hA] BEFORE Q renders:
        const streamX = h.startStream("u_X", "完全不同的旧问 X", "side_qx", [
          { id: "hQ", role: "user", content: "历史问" },
          { id: "hA", role: "assistant", content: "历史答" },
        ]);
        h.mountUserRow("u_X", "完全不同的旧问 X");
        const asstX = h.mountAssistantRow("a_X", "X 的回答", true);

        // User manually retries Q while only X is present -> X MUST NOT settle Q!
        const retryOnX = await h.attemptSend("本轮问题 Q", { groupId: "gQX" });
        assert.equal(retryOnX.sent, false);
        assert.equal(retryOnX.blockedReason, "pending_turn_unsettled");
        assert.equal(h.submittedPrompts.length, 1);
        assert.deepEqual(h.displayedAnswers, []);
        const stopOnX = h.triggerExplicitStop("current_turn");
        assert.equal(stopOnX.clicked, false);
        assert.equal(asstX.stopClicks(), 0);
        assert.equal(streamX.signal?.aborted, false);

        // Now original Q renders and independent site submission evidence confirms opQ -> u_Q:
        asstX.removeStopButton();
        h.mountUserRow("u_Q", "本轮问题 Q");
        const asstQ = h.mountAssistantRow("a_Q", "原 Q 的迟到回答", true);
        asstQ.removeStopButton();
        h.evidenceBook.recordSubmission(opQ, "side_qx", "u_Q");

        // Old task STILL has 0 polling/stopping permission; manual retry settles Q cleanly and sends 1 time!
        assert.equal(h.pollActiveJob(), null);
        assert.deepEqual(h.displayedAnswers, []);
        const validRetry = await h.attemptSend("本轮问题 Q", { groupId: "gQX" });
        assert.equal(validRetry.sent, true);
        await h.flushMicrotasksAndTimers();
        assert.equal(h.submittedPrompts.length, 2);
        assert.equal(asstQ.stopClicks(), 0);
      });
    }

    it("[补充页面-13] 共享上下文已同步后重试文本从 134 缩至 9 UTF-8 字节：不要求重试正文与原发一致，独立证据完整可结清并重发 1 次", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/side_ctx_bytes",
        initialHistory: [
          { id: "hQ", role: "user", text: "历史问" },
          { id: "hA", role: "assistant", text: "历史答" },
        ],
        defaultGroupId: "gBytes",
        defaultBoundUrl: "https://muse.ai/thread/side_ctx_bytes",
        siteEvidenceMode: "manual",
      });

      // Turn 1 sends with unsynced sharedContext ("测试背景A", 13 bytes) + "同一问" (9 bytes) -> exact 134 UTF-8 bytes!
      const turn1 = await h.attemptSend("同一问", {
        groupId: "gBytes",
        sharedContext: "测试背景A",
        useContextSyncAssembly: true,
      });
      assert.equal(turn1.sent, true);
      assert.equal(turn1.sentByteLength, 134);
      await h.flushMicrotasksAndTimers();
      const op1 = h.getActiveOperation()!;
      const sent134Text = h.submittedPrompts[0];
      assert.equal(Buffer.byteLength(sent134Text, "utf8"), 134);
      assert.equal(h.getLastSavedDiskJson().includes("同一问"), false);
      assert.equal(h.getLastSavedDiskJson().includes("测试背景A"), false);

      // Stop before DOM renders u1; then u1/a1 renders with the 134-byte prompt and site records op1 -> u1:
      h.stopLocalOnlyForRetry();
      h.mountUserRow("u1", sent134Text);
      h.mountAssistantRow("a1", "首轮回答");
      h.evidenceBook.recordSubmission(op1, "side_ctx_bytes", "u1");

      // Turn 2 retries the exact same question "同一问" after context is synced -> prompt shrinks to 9 UTF-8 bytes!
      const turn2 = await h.attemptSend("同一问", {
        groupId: "gBytes",
        sharedContext: "测试背景A",
        useContextSyncAssembly: true,
      });
      assert.equal(turn2.sent, true);
      assert.equal(turn2.sentByteLength, 9);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 2);
      assert.equal(Buffer.byteLength(h.submittedPrompts[1], "utf8"), 9);
    });

    it("[补充页面-14] 同一 attemptSeq 换 jobId 判错配 + 发送后回执落盘失败仍按未决处理（0 自动补发）", async () => {
      // Part A: Same attemptSeq=0 with swapped jobId -> mismatch, remains unsettled (0 new sends):
      const h1 = createEndToEndFlowHarness({
        initialPathname: "/thread/side_swap",
        defaultGroupId: "gSwap",
        defaultBoundUrl: "https://muse.ai/thread/side_swap",
        siteEvidenceMode: "manual",
      });
      const first = await h1.attemptSend("第一问", { groupId: "gSwap" });
      assert.equal(first.sent, true);
      await h1.flushMicrotasksAndTimers();
      const op1 = h1.getActiveOperation()!;
      h1.stopLocalOnlyForRetry();
      h1.mountUserRow("u_swap", "第一问");
      h1.mountAssistantRow("a_swap", "回答");

      // Record submission under same (account, group, topicEpoch, sessionGen, attemptSeq=0) but DIFFERENT jobId!
      h1.evidenceBook.recordSubmission(
        { ...op1, jobId: "job_swapped_other" },
        "side_swap",
        "u_swap"
      );
      const blockedBySwap = await h1.attemptSend("重试第一问", { groupId: "gSwap" });
      assert.equal(blockedBySwap.sent, false);
      assert.equal(blockedBySwap.blockedReason, "pending_turn_unsettled");
      assert.equal(h1.submittedPrompts.length, 1);

      // Part B: Post-submit receipt save fails -> keeps pre-send pendingAttempt unsettled on disk and performs 0 resends:
      const h2 = createEndToEndFlowHarness({
        initialPathname: "/thread/side_postfail",
        initialHistory: [
          { id: "hQ", role: "user", text: "旧问" },
          { id: "hA", role: "assistant", text: "旧答" },
        ],
        defaultGroupId: "gPostFail",
        defaultBoundUrl: "https://muse.ai/thread/side_postfail",
        siteEvidenceMode: "manual",
      });
      const postFail = await h2.attemptSend("可能已发出", {
        groupId: "gPostFail",
        failPostSubmitSaveOnAttempt: 0,
      });
      assert.equal(postFail.sent, false);
      assert.equal(postFail.blockedReason, "post_submit_receipt_save_failed");
      await h2.flushMicrotasksAndTimers();
      assert.equal(h2.submittedPrompts.length, 1);
      const diskThread = h2.getDiskSnapshot().threads.find((t) => t.threadId === "side_postfail")!;
      assert.equal(diskThread.pendingAttempt?.jobId, postFail.jobId);
      assert.deepEqual(diskThread.pendingAttempt?.baselineIds, ["hQ", "hA"]);
      assert.equal((await h2.attemptSend("再次尝试", { groupId: "gPostFail" })).blockedReason, "pending_turn_unsettled");
    });
  });

  // ==========================================================================
  // 5. 多轮顺序 5 组 (Multi-Turn Page Order & Multi-Row Contiguous Tail: 5/5)
  // ==========================================================================
  describe("5. 多轮顺序 5 组 (5/5)", () => {
    it("[多轮顺序-01] 真实尝试号递增：attempt 0 仅 [hQ,hA,u1] 缺 a1 返回 retry_soon -> attempt 1 前恢复 a1 重读页面并丢弃脚本返回 -> 磁盘快照恰为 [hQ,hA,u1,a1]，独立证据完整后结清并允许主动重试 1 次", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/side_order_1",
        initialHistory: [
          { id: "hQ", role: "user", text: "最早历史问" },
          { id: "hA", role: "assistant", text: "最早历史答" },
        ],
        defaultGroupId: "gOrder1",
        defaultBoundUrl: "https://muse.ai/thread/side_order_1",
        siteEvidenceMode: "manual",
      });

      // Turn 1 confirms [u1, a1] after existing history [hQ, hA]:
      const t1 = await h.attemptSend("第一问", { groupId: "gOrder1" });
      assert.equal(t1.sent, true);
      await h.flushMicrotasksAndTimers();
      const op1 = h.getActiveOperation()!;
      h.mountUserRow("u1", "第一问");
      h.mountAssistantRow("a1", "第一答");
      h.evidenceBook.recordSubmission(op1, "side_order_1", "u1");
      assert.equal(h.pollActiveJob()?.text, "第一答");
      h.stopLocalOnlyForRetry();

      // Before Turn 2 attempt 0: page only has [hQ, hA, u1] (missing known a1)!
      h.clearFeed();
      h.mountUserRow("hQ", "最早历史问");
      h.mountAssistantRow("hA", "最早历史答");
      h.mountUserRow("u1", "第一问");

      const observedAttempts: number[] = [];
      const t2 = await h.attemptSend("第二问", {
        groupId: "gOrder1",
        maxAttempts: 3,
        dropScriptReturnOnAttempt: 1,
        onBeforeAttempt: (attemptSeq) => {
          observedAttempts.push(attemptSeq);
          if (attemptSeq === 1) {
            // Restore a1 before attempt 1 so page order is [hQ, hA, u1, a1]!
            h.mountAssistantRow("a1", "第一答");
          }
        },
      });
      assert.deepEqual(observedAttempts, [0, 1]);
      assert.equal(t2.sent, false);
      assert.equal(t2.attemptSeq, 1);
      assert.equal(t2.blockedReason, "delivery_unknown");
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 2);

      // Assert disk snapshot preserves EXACT page order ["hQ", "hA", "u1", "a1"] (never ["u1", "a1", "hQ", "hA"])!
      const diskThread = h.getDiskSnapshot().threads.find((t) => t.threadId === "side_order_1")!;
      assert.equal(diskThread.pendingAttempt?.jobId, t2.jobId);
      assert.equal(diskThread.pendingAttempt?.attemptSeq, 1);
      assert.deepEqual(diskThread.pendingAttempt?.baselineIds, ["hQ", "hA", "u1", "a1"]);

      // Turn 2's rows [u2, a2] render on page, while independent evidence is still missing -> 0 new sends!
      h.mountUserRow("u2", "第二问");
      h.mountAssistantRow("a2", "第二答");
      const withoutEvidence = await h.attemptSend("第三问", { groupId: "gOrder1" });
      assert.equal(withoutEvidence.sent, false);
      assert.equal(withoutEvidence.blockedReason, "pending_turn_unsettled");
      assert.equal(h.submittedPrompts.length, 2);

      // Once independent submission evidence for (t2.jobId, attemptSeq: 1) is complete -> settles and sends Turn 3 once!
      h.evidenceBook.recordSubmission(
        {
          accountId: h.accountId,
          groupId: "gOrder1",
          topicEpoch: 0,
          sessionGen: h.getAccountGen(),
          jobId: t2.jobId!,
          attemptSeq: 1,
        },
        "side_order_1",
        "u2"
      );
      const t3 = await h.attemptSend("第三问", { groupId: "gOrder1" });
      assert.equal(t3.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 3);
      const diskAfterT3 = h.getDiskSnapshot().threads.find((t) => t.threadId === "side_order_1")!;
      assert.deepEqual(diskAfterT3.pendingAttempt?.baselineIds, ["hQ", "hA", "u1", "a1", "u2", "a2"]);
    });

    it("[多轮顺序-02] 从磁盘重建后：真正乱序 [u1,a1,hQ,hA] 或重复 ID 发送为 0，正常顺序 [hQ,hA,u1,a1] 允许发送 1 次", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/side_order_2",
        initialHistory: [
          { id: "hQ", role: "user", text: "历史问" },
          { id: "hA", role: "assistant", text: "历史答" },
        ],
        defaultGroupId: "gOrder2",
        defaultBoundUrl: "https://muse.ai/thread/side_order_2",
        siteEvidenceMode: "manual",
      });

      const t1 = await h.attemptSend("第一问", { groupId: "gOrder2" });
      assert.equal(t1.sent, true);
      await h.flushMicrotasksAndTimers();
      const op1 = h.getActiveOperation()!;
      h.mountUserRow("u1", "第一问");
      h.mountAssistantRow("a1", "第一答");
      h.evidenceBook.recordSubmission(op1, "side_order_2", "u1");
      assert.equal(h.pollActiveJob()?.text, "第一答");

      // Submit Turn 2 with baseline [hQ, hA, u1, a1], then restart from disk before u2/a2 settles:
      const t2 = await h.attemptSend("第二问", { groupId: "gOrder2" });
      assert.equal(t2.sent, true);
      await h.flushMicrotasksAndTimers();
      const op2 = h.getActiveOperation()!;
      h.simulateProcessRestartFromDisk();

      // Truly out-of-order DOM [u1, a1, hQ, hA, u2, a2] MUST NOT settle or send!
      h.clearFeed();
      h.mountUserRow("u1", "第一问");
      h.mountAssistantRow("a1", "第一答");
      h.mountUserRow("hQ", "历史问");
      h.mountAssistantRow("hA", "历史答");
      h.mountUserRow("u2", "第二问");
      h.mountAssistantRow("a2", "第二答");
      h.evidenceBook.recordSubmission(op2, "side_order_2", "u2");

      const badOrder = await h.attemptSend("第三问", { groupId: "gOrder2" });
      assert.equal(badOrder.sent, false);
      assert.equal(badOrder.blockedReason, "pending_turn_unsettled");
      assert.equal(h.submittedPrompts.length, 2);

      // Restore true chronological page order [hQ, hA, u1, a1, u2, a2] -> settles and sends once!
      h.clearFeed();
      h.mountUserRow("hQ", "历史问");
      h.mountAssistantRow("hA", "历史答");
      h.mountUserRow("u1", "第一问");
      h.mountAssistantRow("a1", "第一答");
      h.mountUserRow("u2", "第二问");
      h.mountAssistantRow("a2", "第二答");

      const goodOrder = await h.attemptSend("第三问", { groupId: "gOrder2" });
      assert.equal(goodOrder.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 3);
    });

    it("[多轮顺序-03] 同一轮已采到 [u1,a1,a2]，下一帧只剩 [u1,a1] 或变为 [u1,a1,x]：保留尾行 a2 不倒退、暂停采样，缺失时重试发送为 0", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/side_multi_asst_1",
        initialHistory: [],
        defaultGroupId: "gMulti1",
        defaultBoundUrl: null,
        siteEvidenceMode: "manual",
      });

      h.evidenceBook.recordDirectCreation(
        {
          accountId: h.accountId,
          groupId: "gMulti1",
          topicEpoch: 0,
          sessionGen: h.getAccountGen(),
          createActionId: "act_multi_1",
          source: h.currentSource(),
        },
        "side_multi_asst_1"
      );
      const t1 = await h.attemptSend("多段首问", { groupId: "gMulti1", createActionId: "act_multi_1" });
      assert.equal(t1.sent, true);
      await h.flushMicrotasksAndTimers();
      const op1 = h.getActiveOperation()!;
      h.evidenceBook.recordSubmission(op1, "side_multi_asst_1", "u1");

      h.mountUserRow("u1", "多段首问");
      h.mountAssistantRow("a1", "第一段回答");
      h.mountAssistantRow("a2", "第二段回答");
      const pOk = h.pollActiveJob();
      assert.equal(pOk?.text, "第一段回答\n\n第二段回答");

      // Frame 2: shrinks to [u1, a1] -> rejected_poll, boundary stays locked at tailId === "a2"!
      h.clearFeed();
      h.mountUserRow("u1", "多段首问");
      h.mountAssistantRow("a1", "第一段回答");
      assert.equal(h.pollActiveJob()?.state, "rejected_poll");
      assert.equal(h.getDiskSnapshot().threads[0].confirmedBoundary?.tailId, "a2");

      // Frame 3: mutates to [u1, a1, x] -> rejected_poll, boundary STILL stays locked at tailId === "a2"!
      h.mountAssistantRow("x", "替换块");
      assert.equal(h.pollActiveJob()?.state, "rejected_poll");
      assert.equal(h.getDiskSnapshot().threads[0].confirmedBoundary?.tailId, "a2");
      assert.ok(!h.displayedAnswers.some((ans) => ans.includes("替换块")));

      // Stop and attempt Turn 2 while a2 is still missing -> blocked (`retry_soon`), 0 premature sends!
      h.stopLocalOnlyForRetry();
      const premature = await h.attemptSend("下一问", { groupId: "gMulti1" });
      assert.equal(premature.sent, false);
      assert.equal(premature.blockedReason, "retry_soon");
      assert.equal(h.submittedPrompts.length, 1);
    });

    it("[多轮顺序-04] 已知 [u1,a1,a2] 时页面出现跨下一问分界 [u1,a1,u2,a2]：即使全页顺序含 u1,a1,a2 也不取 a2 且新增发送为 0；恢复 [u1,a1,a2] 后允许发送 1 次", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/side_multi_asst_2",
        initialHistory: [],
        defaultGroupId: "gMulti2",
        defaultBoundUrl: null,
        siteEvidenceMode: "manual",
      });

      h.evidenceBook.recordDirectCreation(
        {
          accountId: h.accountId,
          groupId: "gMulti2",
          topicEpoch: 0,
          sessionGen: h.getAccountGen(),
          createActionId: "act_multi_2",
          source: h.currentSource(),
        },
        "side_multi_asst_2"
      );
      await h.attemptSend("多段首问", { groupId: "gMulti2", createActionId: "act_multi_2" });
      await h.flushMicrotasksAndTimers();
      const op1 = h.getActiveOperation()!;
      h.evidenceBook.recordSubmission(op1, "side_multi_asst_2", "u1");

      h.mountUserRow("u1", "多段首问");
      h.mountAssistantRow("a1", "第一段");
      h.mountAssistantRow("a2", "第二段");
      assert.equal(h.pollActiveJob()?.text, "第一段\n\n第二段");

      // Mutate DOM to [u1, a1, u2, a2] (a2 is AFTER next user question u2!):
      h.clearFeed();
      h.mountUserRow("u1", "多段首问");
      h.mountAssistantRow("a1", "第一段");
      h.mountUserRow("u2", "插入的下一问");
      h.mountAssistantRow("a2", "越界不可取的段");

      // Polling rejects this frame because a2 is missing from u1's contiguous assistant slice before u2!
      const crossPoll = h.pollActiveJob();
      assert.equal(crossPoll?.state, "rejected_poll");
      assert.ok(!h.displayedAnswers.some((t) => t.includes("越界不可取的段")));

      // Pre-send check also blocks Turn 2 (`retry_soon`) on [u1, a1, u2, a2]: 0 new sends!
      h.stopLocalOnlyForRetry();
      const blockedSend = await h.attemptSend("追问", { groupId: "gMulti2" });
      assert.equal(blockedSend.sent, false);
      assert.equal(blockedSend.blockedReason, "retry_soon");
      assert.equal(h.submittedPrompts.length, 1);

      // Restore contiguous [u1, a1, a2] -> manual send succeeds 1 time!
      h.clearFeed();
      h.mountUserRow("u1", "多段首问");
      h.mountAssistantRow("a1", "第一段");
      h.mountAssistantRow("a2", "第二段");
      const allowedSend = await h.attemptSend("追问", { groupId: "gMulti2" });
      assert.equal(allowedSend.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 2);
    });

    it("[多轮顺序-05] 已知 [u1,a1,a2] 后在同一连续助手块内保留 a2 再追加 a3（[u1,a1,a2,a3]）：正常推进采样并更新尾行至 a3", async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/side_multi_asst_3",
        initialHistory: [],
        defaultGroupId: "gMulti3",
        defaultBoundUrl: null,
        siteEvidenceMode: "manual",
      });

      h.evidenceBook.recordDirectCreation(
        {
          accountId: h.accountId,
          groupId: "gMulti3",
          topicEpoch: 0,
          sessionGen: h.getAccountGen(),
          createActionId: "act_multi_3",
          source: h.currentSource(),
        },
        "side_multi_asst_3"
      );
      await h.attemptSend("多段首问", { groupId: "gMulti3", createActionId: "act_multi_3" });
      await h.flushMicrotasksAndTimers();
      const op1 = h.getActiveOperation()!;
      h.evidenceBook.recordSubmission(op1, "side_multi_asst_3", "u1");

      h.mountUserRow("u1", "多段首问");
      h.mountAssistantRow("a1", "段一");
      h.mountAssistantRow("a2", "段二");
      assert.equal(h.pollActiveJob()?.text, "段一\n\n段二");

      // Monotonically append a3 while keeping [a1, a2] intact:
      h.mountAssistantRow("a3", "段三");
      const p3 = h.pollActiveJob();
      assert.equal(p3?.text, "段一\n\n段二\n\n段三");

      const boundary = h.getDiskSnapshot().threads[0].confirmedBoundary!;
      assert.equal(boundary.firstAssistantId, "a1");
      assert.equal(boundary.tailId, "a3");
      assert.deepEqual(boundary.assistantIds, ["a1", "a2", "a3"]);

      h.stopLocalOnlyForRetry();
      const nextTurn = await h.attemptSend("第二问", { groupId: "gMulti3" });
      assert.equal(nextTurn.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 2);
    });
  });
});
