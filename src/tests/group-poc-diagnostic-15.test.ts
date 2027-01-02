import assert from "node:assert/strict";
import { describe, it } from "node:test";

import { createEndToEndFlowHarness } from "./helpers/group-poc-harness";

type EvidenceCase = "missing" | "mismatch" | "verified";
type ButtonCase =
  | "none"
  | "single_current_turn"
  | "single_unscoped"
  | "multiple_candidates"
  | "single_conflicting_or_generic";

const EVIDENCE_CASES: EvidenceCase[] = ["missing", "mismatch", "verified"];
const BUTTON_CASES: ButtonCase[] = [
  "none",
  "single_current_turn",
  "single_unscoped",
  "multiple_candidates",
  "single_conflicting_or_generic",
];

describe("Offline Stop Diagnostic Regression [15/15] (3 提交证据状态 × 5 停止按钮候选)", () => {
  for (const evCase of EVIDENCE_CASES) {
    for (const btnCase of BUTTON_CASES) {
      it(`[诊断 15-${evCase} × ${btnCase}] 仅 verified + single_current_turn 允许点击 1 次，其余 14 组均为 0 点击且不回退主聊`, async () => {
        const h = createEndToEndFlowHarness({
          initialPathname: "/thread/side_diag",
          initialHistory: [
            { id: "hQ", role: "user", text: "历史问" },
            { id: "hA", role: "assistant", text: "历史答" },
          ],
          defaultGroupId: "gDiag",
          defaultBoundUrl: "https://muse.ai/thread/side_diag",
          siteEvidenceMode: "manual",
        });

        const sent = await h.attemptSend("诊断本轮问题", { groupId: "gDiag" });
        assert.equal(sent.sent, true);
        await h.flushMicrotasksAndTimers();
        const op = h.getActiveOperation()!;

        h.mountUserRow("u_diag", "诊断本轮问题");
        const asst = h.mountAssistantRow("a_diag", "正在生成的诊断回答", false);

        const clickCounters: Array<() => number> = [];
        if (btnCase === "single_current_turn") {
          clickCounters.push(asst.addStopButton({ label: "Stop generating" }));
        } else if (btnCase === "single_unscoped") {
          const unscoped = h.mountUnscopedStopButton({ label: "Stop generating" });
          clickCounters.push(unscoped.stopClicks);
        } else if (btnCase === "multiple_candidates") {
          clickCounters.push(asst.addStopButton({ label: "Stop generating" }));
          const unscoped = h.mountUnscopedStopButton({ label: "Stop generating" });
          clickCounters.push(unscoped.stopClicks);
        } else if (btnCase === "single_conflicting_or_generic") {
          clickCounters.push(
            asst.addStopButton({
              label: "Stop generating",
              subElements: [{ tagName: "TITLE", textContent: "Stop reading aloud" }],
            })
          );
        }

        if (evCase === "verified") {
          h.evidenceBook.recordSubmission(op, "side_diag", "u_diag");
          const polled = h.pollActiveJob();
          assert.equal(polled?.text, "正在生成的诊断回答");
        } else if (evCase === "mismatch") {
          h.evidenceBook.recordSubmissionMismatch(op.jobId);
          const polled = h.pollActiveJob();
          assert.equal(polled?.state, "rejected_poll");
          assert.deepEqual(h.displayedAnswers, []);
        } else {
          // missing (.unknown):
          const polled = h.pollActiveJob();
          assert.equal(polled?.state, "waiting_submission_evidence");
          assert.deepEqual(h.displayedAnswers, []);
        }

        const receipt = h.triggerExplicitStop("current_turn");
        const totalClicks = clickCounters.reduce((acc, fn) => acc + fn(), 0);
        const shouldClick = evCase === "verified" && btnCase === "single_current_turn";

        assert.equal(receipt.clicked, shouldClick);
        assert.equal(totalClicks, shouldClick ? 1 : 0);
        assert.equal(receipt.abortedStreams, 0);

        if (evCase !== "verified") {
          assert.equal(receipt.gatedByEvidence, true);
        } else if (btnCase === "none") {
          assert.equal(receipt.target, "none");
        } else if (btnCase === "single_current_turn") {
          assert.equal(receipt.target, "current_turn");
        } else if (btnCase === "single_unscoped") {
          assert.equal(receipt.target, "unscoped");
        } else if (btnCase === "multiple_candidates") {
          assert.equal(receipt.target, "ambiguous");
        } else if (btnCase === "single_conflicting_or_generic") {
          assert.equal(receipt.target, "ambiguous");
        }
      });
    }
  }
});
