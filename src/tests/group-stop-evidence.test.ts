import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import vm from "node:vm";

const swift = fs.readFileSync(path.resolve(__dirname, "../../macos/Sources/MuseScripts.swift"), "utf8");
const body = swift.split("static func buildStopGroupWebViewJs(")[1].split('return """')[1].split('"""')[0];
const stop = body
  .replace("\\(aJson)", JSON.stringify({ stopButtonSelectors: ["button"] }))
  .replace("\\(jobIdsJson)", '["job_private"]')
  .replace("\\(expectedPathJson)", '"/thread/side_private"')
  .replace("\\(sessionGen)", "7")
  .replace('\\(cancelPendingGroupJobs ? "true" : "false")', "true")
  .replace('\\(clickStopButton ? "true" : "false")', "false")
  .replaceAll("\\\\", "\\");

function row(id: string, role: string) {
  const attrs: Record<string, string> = { "data-message-id": id, "data-message-role": role };
  return { getAttribute: (key: string) => attrs[key] ?? null };
}

function page() {
  const user = row("question_private", "user");
  const reply = row("answer_private", "assistant");
  const rows = [user, reply];
  const job = {
    strictGuard: true, submitted: true, cancelled: false, sessionGen: 7,
    expectedPath: "/thread/side_private", baselineMessageIds: [] as string[],
    pinnedUserId: "question_private", pinnedUserEl: user,
    confirmedTail: { id: "answer_private", role: "assistant" },
  };
  const other = { cancelled: false, submitted: false };
  let clicks = 0;
  function button(owner: typeof user | null) {
    return {
      disabled: false, isConnected: true, hidden: false, label: "Stop generating",
      getBoundingClientRect: () => ({ width: 32, height: 32 }),
      checkVisibility() { return !this.hidden; },
      getAttribute(key: string) { return key === "aria-label" ? this.label : null; },
      closest: (selector: string) => selector.includes("[data-message-id]") ? owner : null,
      click() { clicks++; },
    };
  }
  const buttons = [button(reply)];
  const document = {
    querySelectorAll: (selector: string) => selector.startsWith("button") ? buttons : rows,
  };
  const location = { protocol: "https:", hostname: "muse.ai", pathname: "/c/side_private" };
  const window = { __museGroupJobs: { job_private: job, other }, __museInvalidatedThroughGen: 6 };
  function check(target: string, blocked = "remote_stop_unproven", cancelledJobs = 0) {
    const raw = vm.runInNewContext(stop, { window, location, document, getComputedStyle: () => ({}) });
    assert.deepEqual(JSON.parse(raw), { clicked: false, cancelledJobs, blocked, target });
    assert.equal(clicks, 0);
    assert.equal(other.cancelled, false);
  }
  return { job, window, location, document, rows, user, reply, buttons, button, check };
}

describe("group stop UI evidence", () => {
  it("reports a unique current reply control without clicking or exposing page data", () => {
    const p = page();
    p.buttons[0].label = "停止生成";
    p.check("current_turn");
    assert.equal(p.job.cancelled, false);
  });

  it("does not choose between controls by document order", () => {
    const p = page();
    p.buttons.push(p.button(null));
    p.check("ambiguous");
    p.buttons.reverse();
    p.check("ambiguous");
    p.buttons.pop();
    p.check("unscoped");
    p.buttons[0] = p.button(p.user);
    p.check("unscoped");
  });

  it("ignores hidden, disabled and unrelated controls", () => {
    const p = page();
    p.buttons[0].hidden = true;
    p.buttons.push({ ...p.button(p.reply), disabled: true });
    p.buttons.push({ ...p.button(p.reply), label: "Stop sharing" });
    p.check("none");
  });

  it("rejects duplicate IDs, a later question, a replaced pin and baseline replies", () => {
    const p = page();
    p.rows.push(row("answer_private", "assistant"));
    p.check("ambiguous");
    p.rows.pop();
    p.rows.splice(1, 0, row("later", "user"));
    p.check("unavailable");
    p.rows.splice(1, 1);
    p.rows[0] = row("question_private", "user");
    p.check("unavailable");
    p.rows[0] = p.user;
    p.job.baselineMessageIds.push("answer_private");
    p.check("unavailable");
  });

  it("withholds evidence on route changes, stale jobs and invalidated sessions", () => {
    const p = page();
    p.location.pathname = "/thread/another";
    p.check("unavailable", "route_changed");
    p.location.pathname = p.job.expectedPath;
    p.job.sessionGen--;
    p.check("unavailable");
    p.job.sessionGen++;
    p.window.__museInvalidatedThroughGen = 7;
    p.check("unavailable", "session_invalidated");
  });

  it("requires the prior history boundary to remain before the pinned question", () => {
    const p = page();
    const previous = row("previous", "assistant");
    p.job.baselineMessageIds = ["previous"];
    p.check("unavailable");
    p.rows.splice(1, 0, previous);
    p.check("unavailable");
    p.rows.splice(1, 1);
    p.rows.unshift(previous);
    p.check("current_turn");
  });

  it("withholds evidence on other domains or after session loss", () => {
    const p = page();
    p.location.hostname = "other-muse.ai";
    p.check("unavailable");
    p.location.hostname = "muse.ai";
    Object.assign(p.window, { __museAuthCheck: { status: "invalid" } });
    p.check("unavailable");
  });

  it("still revokes only the pending target and never inspects its page", () => {
    const p = page();
    p.job.submitted = false;
    let inspected = false;
    p.document.querySelectorAll = () => { inspected = true; return []; };
    p.check("unavailable", "remote_stop_unproven", 1);
    assert.equal(p.job.cancelled, true);
    assert.equal(inspected, false);
  });

  it("returns only fixed fields if the page cannot be read", () => {
    const p = page();
    p.document.querySelectorAll = () => { throw new Error("private document detail"); };
    p.check("unavailable");
  });
});
