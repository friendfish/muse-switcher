import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import vm from "node:vm";

import { createEndToEndFlowHarness } from "./helpers/group-poc-harness";

const swift = fs.readFileSync(path.resolve(__dirname, "../../macos/Sources/MuseScripts.swift"), "utf8");
const stopBody = swift.split("static func buildStopGroupWebViewJs(")[1].split('return """')[1].split('"""')[0];

function buildStopScript(experimentalAction: "none" | "current_turn" | "abort_stream" = "none"): string {
  return stopBody
    .replace("\\(aJson)", JSON.stringify({ stopButtonSelectors: ["button"] }))
    .replace("\\(jobIdsJson)", '["job_private"]')
    .replace("\\(expectedPathJson)", '"/thread/side_private"')
    .replace("\\(sessionGen)", "7")
    .replace("\\(actionJson)", JSON.stringify(experimentalAction))
    .replace('\\(cancelPendingGroupJobs ? "true" : "false")', "true")
    .replace('\\(clickStopButton ? "true" : "false")', "false")
    .replaceAll("\\\\", "\\");
}

const streamTrackerInitScript = swift
  .split("static let groupStreamTrackerInitJs: String = #\"\"\"")[1]
  .split('"""#')[0];

function row(id: string | null, role: string) {
  const attrs: Record<string, string> = { "data-message-role": role };
  if (id !== null) attrs["data-message-id"] = id;
  return { getAttribute: (key: string) => attrs[key] ?? null };
}

type ButtonOverrides = {
  disabled?: boolean;
  ariaDisabled?: string | null;
  hidden?: boolean;
  label?: string | null;
  title?: string | null;
  innerText?: string;
  textContent?: string;
  testId?: string | null;
  id?: string | null;
  name?: string | null;
  className?: string;
  subElements?: Array<{ tagName?: string; ariaLabel?: string | null; title?: string | null; textContent?: string }>;
};

type ListenerEntry = {
  type: string;
  fn: (ev: any) => void;
  capture: boolean;
  once: boolean;
};

function page() {
  const user = row("question_private", "user");
  const reply = row("answer_private", "assistant");
  const rows = [user, reply];
  const job: Record<string, any> = {
    strictGuard: true,
    submitted: true,
    cancelled: false,
    sessionGen: 7,
    expectedPath: "/thread/side_private",
    promptText: "请给出本轮隔离架构评估结论",
    baselineMessageIds: [] as string[],
    pinnedUserId: "question_private",
    pinnedUserEl: user,
    confirmedTail: { id: "answer_private", role: "assistant" },
  };
  const other = { cancelled: false, submitted: false };
  let clicks = 0;

  function button(owner: typeof user | null, overrides: ButtonOverrides = {}) {
    const subs = (overrides.subElements ?? []).map((s) => ({
      tagName: (s.tagName ?? "SPAN").toUpperCase(),
      textContent: s.textContent ?? "",
      getAttribute(k: string) {
        if (k === "aria-label") return s.ariaLabel ?? null;
        if (k === "title") return s.title ?? null;
        return null;
      },
    }));
    const listeners: ListenerEntry[] = [];
    const normalizeCapture = (opts?: boolean | { capture?: boolean; once?: boolean }) =>
      typeof opts === "boolean" ? opts : Boolean(opts?.capture);

    const btn: Record<string, any> = {
      disabled: overrides.disabled ?? false,
      ariaDisabled: overrides.ariaDisabled ?? null,
      isConnected: true,
      hidden: overrides.hidden ?? false,
      label: overrides.label !== undefined ? overrides.label : "Stop generating",
      titleAttr: overrides.title ?? null,
      innerText: overrides.innerText ?? "",
      textContent: overrides.textContent ?? "",
      testId: overrides.testId ?? null,
      elId: overrides.id ?? null,
      elName: overrides.name ?? null,
      className: overrides.className ?? "",
      getBoundingClientRect: () => ({ left: 0, top: 0, width: 32, height: 32 }),
      checkVisibility() {
        return !this.hidden;
      },
      getAttribute(key: string) {
        if (key === "aria-label") return this.label;
        if (key === "aria-disabled") return this.ariaDisabled;
        if (key === "title") return this.titleAttr;
        if (key === "data-testid") return this.testId;
        if (key === "id") return this.elId;
        if (key === "name") return this.elName;
        return null;
      },
      querySelectorAll() {
        return subs;
      },
      closest: (selector: string) => (selector.includes("[data-message-id]") ? owner : null),
      addEventListener(type: string, fn: (ev: any) => void, opts?: boolean | { capture?: boolean; once?: boolean }) {
        const capture = normalizeCapture(opts);
        const once = typeof opts === "object" && opts !== null ? Boolean(opts.once) : false;
        listeners.push({ type, fn, capture, once });
      },
      removeEventListener(type: string, fn: (ev: any) => void, opts?: boolean | { capture?: boolean; once?: boolean }) {
        const capture = normalizeCapture(opts);
        const idx = listeners.findIndex((l) => l.type === type && l.fn === fn && l.capture === capture);
        if (idx >= 0) listeners.splice(idx, 1);
      },
      dispatchEvent(rawEv: any) {
        const type = String(rawEv?.type ?? "");
        let immediateStopped = false;
        let propagationStopped = false;
        const ev = Object.assign(rawEv ?? {}, {
          type,
          target: this,
          currentTarget: this,
          defaultPrevented: Boolean(rawEv?.defaultPrevented),
          preventDefault() {
            this.defaultPrevented = true;
          },
          stopPropagation() {
            propagationStopped = true;
          },
          stopImmediatePropagation() {
            immediateStopped = true;
            propagationStopped = true;
          },
        });
        for (const phaseCapture of [true, false]) {
          if (propagationStopped) break;
          for (const entry of [...listeners]) {
            if (entry.type !== type || entry.capture !== phaseCapture) continue;
            if (entry.once) {
              const i = listeners.indexOf(entry);
              if (i >= 0) listeners.splice(i, 1);
            }
            entry.fn.call(this, ev);
            if (immediateStopped) break;
          }
        }
        return !ev.defaultPrevented;
      },
      click() {
        // HTML5 spec: disabled form controls do not fire click activation events.
        if (this.disabled) return;
        let immediateStopped = false;
        let propagationStopped = false;
        const ev = {
          type: "click",
          target: this,
          currentTarget: this,
          defaultPrevented: false,
          preventDefault() {
            this.defaultPrevented = true;
          },
          stopPropagation() {
            propagationStopped = true;
          },
          stopImmediatePropagation() {
            immediateStopped = true;
            propagationStopped = true;
          },
        };
        for (const entry of [...listeners]) {
          if (entry.type !== "click" || !entry.capture) continue;
          if (entry.once) {
            const i = listeners.indexOf(entry);
            if (i >= 0) listeners.splice(i, 1);
          }
          entry.fn.call(this, ev);
          if (immediateStopped) break;
        }
        if (propagationStopped || this.disabled) return;
        clicks++;
        for (const entry of [...listeners]) {
          if (entry.type !== "click" || entry.capture) continue;
          if (entry.once) {
            const i = listeners.indexOf(entry);
            if (i >= 0) listeners.splice(i, 1);
          }
          entry.fn.call(this, ev);
          if (immediateStopped) break;
        }
      },
    };
    return btn;
  }

  const buttons = [button(reply)];
  const document = {
    querySelectorAll: (selector: string) => (selector.startsWith("button") ? buttons : rows),
  };
  const location = {
    protocol: "https:",
    hostname: "muse.ai",
    pathname: "/c/side_private",
    origin: "https://muse.ai",
  };
  const window: Record<string, any> = {
    __museGroupJobs: { job_private: job, other },
    __museInvalidatedThroughGen: 6,
  };
  window.top = window;

  function runRaw(action: "none" | "current_turn" | "abort_stream" = "none") {
    return JSON.parse(
      vm.runInNewContext(buildStopScript(action), {
        window,
        location,
        document,
        getComputedStyle: () => ({}),
      })
    );
  }

  function check(target: string, blocked = "remote_stop_unproven", cancelledJobs = 0) {
    assert.deepEqual(runRaw("none"), { clicked: false, cancelledJobs, blocked, target });
    assert.equal(clicks, 0);
    assert.equal(other.cancelled, false);
  }

  return {
    job,
    other,
    window,
    location,
    document,
    rows,
    user,
    reply,
    buttons,
    button,
    check,
    runRaw,
    getClicks: () => clicks,
  };
}

function installStreamHarness(p: ReturnType<typeof page>) {
  const calls: Array<{ url: string; method: string; signal?: AbortSignal; release: () => void }> = [];
  const baseFetch = (input: string, init?: RequestInit) => {
    let releaseFn!: () => void;
    const method = String(init?.method ?? "GET").toUpperCase();
    const record = {
      url: input,
      method,
      signal: init?.signal ?? undefined,
      release: () => releaseFn(),
    };
    calls.push(record);
    return new Promise((resolve) => {
      releaseFn = () =>
        resolve({
          status: 200,
          clone: () => ({
            body: {
              getReader: () => ({
                read: () => new Promise(() => {}),
              }),
            },
          }),
        });
    });
  };
  Object.assign(p.window, {
    fetch: baseFetch,
    __museGroupSession: { epoch: 2, blocked: false },
  });
  vm.runInNewContext(streamTrackerInitScript, {
    window: p.window,
    location: p.location,
    URL,
    AbortController,
  });
  return { calls };
}

describe("group stop UI evidence & P05b target selection", () => {
  it("row 1 (default none): reports a unique current reply control without clicking or aborting streams", () => {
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
    p.buttons.push(p.button(p.reply, { disabled: true }));
    p.buttons.push(p.button(p.reply, { label: "Stop sharing" }));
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
    p.document.querySelectorAll = () => {
      inspected = true;
      return [];
    };
    p.check("unavailable", "remote_stop_unproven", 1);
    assert.equal(p.job.cancelled, true);
    assert.equal(inspected, false);
  });

  it("returns only fixed fields if the page cannot be read", () => {
    const p = page();
    p.document.querySelectorAll = () => {
      throw new Error("private document detail");
    };
    p.check("unavailable");
  });

  it("row 5 (current_turn): clicks once only when tail button is generation-specific and refuses unscoped/ambiguous controls", () => {
    const p = page();
    assert.deepEqual(p.runRaw("current_turn"), {
      clicked: true,
      cancelledJobs: 0,
      blocked: "",
      target: "current_turn",
      mode: "current_turn",
      abortedStreams: 0,
    });
    assert.equal(p.getClicks(), 1);
    // Repeated stop on the same job must not click a second time.
    assert.deepEqual(p.runRaw("current_turn"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "current_turn",
      mode: "current_turn",
      abortedStreams: 0,
    });
    assert.equal(p.getClicks(), 1);

    // Unscoped composer-level stop button must never be clicked.
    const unscopedPage = page();
    unscopedPage.buttons[0] = unscopedPage.button(null);
    assert.deepEqual(unscopedPage.runRaw("current_turn"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "unscoped",
      mode: "current_turn",
      abortedStreams: 0,
    });
    assert.equal(unscopedPage.getClicks(), 0);
  });

  it("row 6 (current_turn non-generation controls): 0 clicks on aria-label='Stop' + title='Stop reading aloud', conflicting titles, or bare generic 'Stop'", () => {
    // 1. aria-label="Stop" + title="Stop reading aloud" -> skipped as non-generation control (0 clicks)
    const readAloud = page();
    readAloud.buttons[0] = readAloud.button(readAloud.reply, {
      label: "Stop",
      title: "Stop reading aloud",
    });
    assert.deepEqual(readAloud.runRaw("current_turn"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "none",
      mode: "current_turn",
      abortedStreams: 0,
    });
    assert.equal(readAloud.getClicks(), 0);

    // 2. Explicit label combined with conflicting title/SVG child/testid -> ambiguous, 0 clicks
    const conflicting = page();
    conflicting.buttons[0] = conflicting.button(conflicting.reply, {
      label: "Stop generating",
      subElements: [{ tagName: "TITLE", textContent: "Stop reading aloud" }],
    });
    assert.deepEqual(conflicting.runRaw("current_turn"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "ambiguous",
      mode: "current_turn",
      abortedStreams: 0,
    });
    assert.equal(conflicting.getClicks(), 0);

    // 3. Bare generic aria-label="Stop" without generation-specific label or testid -> 0 clicks
    const genericOnly = page();
    genericOnly.buttons[0] = genericOnly.button(genericOnly.reply, {
      label: "Stop",
    });
    assert.deepEqual(genericOnly.runRaw("current_turn"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "current_turn",
      mode: "current_turn",
      abortedStreams: 0,
    });
    assert.equal(genericOnly.getClicks(), 0);

    // 4. Generic aria-label="Stop" paired with generation-specific data-testid="stop-generating-button" -> 1 click
    const specificTestId = page();
    specificTestId.buttons[0] = specificTestId.button(specificTestId.reply, {
      label: "Stop",
      testId: "stop-generating-button",
    });
    assert.deepEqual(specificTestId.runRaw("current_turn"), {
      clicked: true,
      cancelledJobs: 0,
      blocked: "",
      target: "current_turn",
      mode: "current_turn",
      abortedStreams: 0,
    });
    assert.equal(specificTestId.getClicks(), 1);
  });

  it("row 2 (abort_stream + concurrent preference save): aborts only proven current-turn generation stream and touches 0 unrelated POSTs", () => {
    const p = page();
    const { calls } = installStreamHarness(p);

    void p.window.fetch("/api/preferences", {
      method: "POST",
      body: JSON.stringify({ theme: "dark", sidebar: true }),
    });
    void p.window.fetch("/api/chat", {
      method: "POST",
      body: JSON.stringify({
        thread_id: "side_private",
        user_message_id: "question_private",
        prompt: "请给出本轮隔离架构评估结论",
      }),
    });

    assert.equal(calls.length, 2);
    // Preference save is never wrapped with an AbortSignal.
    assert.equal(calls[0].signal, undefined);
    assert.ok(calls[1].signal && !calls[1].signal.aborted);

    // Works even before the first assistant row mounts (confirmedTail absent -> target unavailable).
    p.job.confirmedTail = null;
    assert.deepEqual(p.runRaw("abort_stream"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "",
      target: "unavailable",
      mode: "abort_stream",
      abortedStreams: 1,
    });
    assert.equal(calls[0].signal, undefined);
    assert.equal(calls[1].signal?.aborted, true);
    assert.equal(p.getClicks(), 0);

    // Repeated stop after abort reports remote_stop_unproven and aborts 0 further requests.
    assert.deepEqual(p.runRaw("abort_stream"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "unavailable",
      mode: "abort_stream",
      abortedStreams: 0,
    });
  });

  it("row 3 (abort_stream with only preference/settings POSTs): reports 0 aborts", () => {
    const p = page();
    const { calls } = installStreamHarness(p);

    void p.window.fetch("/api/preferences", {
      method: "POST",
      body: JSON.stringify({ locale: "zh-CN" }),
    });
    void p.window.fetch("/api/conversations/side_private/rename", {
      method: "POST",
      body: JSON.stringify({ thread_id: "side_private", title: "新标题" }),
    });

    assert.deepEqual(p.runRaw("abort_stream"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "current_turn",
      mode: "abort_stream",
      abortedStreams: 0,
    });
    assert.equal(calls.length, 2);
    assert.equal(calls[0].signal, undefined);
    assert.equal(calls[1].signal, undefined);
  });

  it("row 4 (abort_stream + 12+ unrelated POSTs after generation): still aborts the target stream with 0 unrelated aborts", () => {
    const p = page();
    const { calls } = installStreamHarness(p);

    // 1. Real current-turn generation stream
    void p.window.fetch("/api/conversations/side_private/messages", {
      method: "POST",
      body: JSON.stringify({
        user_message_id: "question_private",
        messages: [{ id: "question_private", role: "user", content: "请给出本轮隔离架构评估结论" }],
      }),
    });

    // 2. Follow with 16 unrelated POSTs (both preference/settings and other-thread chat streams)
    for (let i = 0; i < 8; i++) {
      void p.window.fetch("/api/preferences", {
        method: "POST",
        body: JSON.stringify({ seq: i }),
      });
      void p.window.fetch("/api/chat", {
        method: "POST",
        body: JSON.stringify({
          thread_id: `other_thread_${i}`,
          user_message_id: `other_q_${i}`,
          prompt: `其他旁聊问题 ${i}`,
        }),
      });
    }

    assert.equal(calls.length, 17);
    assert.deepEqual(p.runRaw("abort_stream"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "",
      target: "current_turn",
      mode: "abort_stream",
      abortedStreams: 1,
    });

    assert.equal(calls[0].signal?.aborted, true);
    for (let i = 1; i < calls.length; i++) {
      assert.notEqual(calls[i].signal?.aborted, true, `unrelated call ${i} must not be aborted`);
    }
  });

  it("blocks both current_turn click and abort_stream when a subsequent user turn ('下一问') exists or stream evidence is ambiguous/historical", () => {
    // 1. Subsequent user row ("下一问") after pinnedUserId blocks BOTH current_turn and abort_stream
    const nextTurnPage = page();
    const { calls: nextTurnCalls } = installStreamHarness(nextTurnPage);
    void nextTurnPage.window.fetch("/api/chat", {
      method: "POST",
      body: JSON.stringify({
        thread_id: "side_private",
        user_message_id: "question_private",
        prompt: "请给出本轮隔离架构评估结论",
      }),
    });
    nextTurnPage.rows.push(row("next_user_question", "user"));

    assert.deepEqual(nextTurnPage.runRaw("current_turn"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "unavailable",
      mode: "current_turn",
      abortedStreams: 0,
    });
    assert.equal(nextTurnPage.getClicks(), 0);

    assert.deepEqual(nextTurnPage.runRaw("abort_stream"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "unavailable",
      mode: "abort_stream",
      abortedStreams: 0,
    });
    assert.equal(nextTurnCalls[0].signal?.aborted, false);

    // 2. Historical baseline stream with identical prompt text must not be mistaken for current turn
    const histPage = page();
    histPage.job.baselineMessageIds = ["old_question_1", "old_answer_1"];
    histPage.rows.unshift(row("old_question_1", "user"), row("old_answer_1", "assistant"));
    const { calls: histCalls } = installStreamHarness(histPage);
    void histPage.window.fetch("/api/chat", {
      method: "POST",
      body: JSON.stringify({
        thread_id: "side_private",
        messages: [{ id: "old_question_1", role: "user", content: "请给出本轮隔离架构评估结论" }],
      }),
    });
    assert.deepEqual(histPage.runRaw("abort_stream"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "current_turn",
      mode: "abort_stream",
      abortedStreams: 0,
    });
    assert.equal(histCalls[0].signal?.aborted, false);

    // 3. Two concurrent matching streams fail closed as ambiguous_stream (0 aborts)
    const ambigPage = page();
    const { calls: ambigCalls } = installStreamHarness(ambigPage);
    for (let i = 0; i < 2; i++) {
      void ambigPage.window.fetch("/api/chat", {
        method: "POST",
        body: JSON.stringify({
          thread_id: "side_private",
          user_message_id: "question_private",
          prompt: "请给出本轮隔离架构评估结论",
        }),
      });
    }
    assert.deepEqual(ambigPage.runRaw("abort_stream"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "ambiguous_stream",
      target: "current_turn",
      mode: "abort_stream",
      abortedStreams: 0,
    });
    assert.equal(ambigCalls[0].signal?.aborted, false);
    assert.equal(ambigCalls[1].signal?.aborted, false);
  });

  it("per-call 'none' action (deleteGroupChat / newTopic / retry / skip / reroute) performs 0 clicks and 0 aborts even when stream tracker and Stop generating button are active", () => {
    const p = page();
    const { calls } = installStreamHarness(p);
    void p.window.fetch("/api/chat", {
      method: "POST",
      body: JSON.stringify({
        thread_id: "side_private",
        user_message_id: "question_private",
        prompt: "请给出本轮隔离架构评估结论",
      }),
    });

    // Active turn: per-call "none" never clicks Stop generating and never aborts the tracked stream.
    assert.deepEqual(p.runRaw("none"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "current_turn",
    });
    assert.equal(p.getClicks(), 0);
    assert.equal(calls[0].signal?.aborted, false);

    // Unsubmitted turn: per-call "none" revokes only the target pending job.
    p.job.submitted = false;
    assert.deepEqual(p.runRaw("none"), {
      clicked: false,
      cancelledJobs: 1,
      blocked: "remote_stop_unproven",
      target: "unavailable",
    });
    assert.equal(p.job.cancelled, true);
    assert.equal(p.other.cancelled, false);
    assert.equal(p.getClicks(), 0);
    assert.equal(calls[0].signal?.aborted, false);
  });

  it("P05b turn proof 1: same side chat retries identical prompt while only old stream is active and historical rows have no data-message-id -> 0 aborts", () => {
    const p = page();
    const oldUserNoId = row(null, "user");
    const oldReplyNoId = row(null, "assistant");
    p.rows.splice(0, p.rows.length, oldUserNoId, oldReplyNoId);
    p.job.baselineMessageIds = [];
    p.job.baselineTailEl = oldReplyNoId;
    p.job.baselineDomEls = new Set([oldUserNoId, oldReplyNoId]);
    p.job.pinnedUserId = "";
    p.job.pinnedUserEl = null;
    p.job.confirmedTail = null;

    const { calls } = installStreamHarness(p);
    // Old still-active stream carrying the exact same prompt text on the same side chat, without current-turn ID
    void p.window.fetch("/api/chat", {
      method: "POST",
      body: JSON.stringify({
        thread_id: "side_private",
        prompt: "请给出本轮隔离架构评估结论",
        messages: [{ role: "user", content: "请给出本轮隔离架构评估结论" }],
      }),
    });

    // 1. Before new user row mounts (pre-pin): must NOT abort the old stream.
    assert.deepEqual(p.runRaw("abort_stream"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "unavailable",
      mode: "abort_stream",
      abortedStreams: 0,
    });
    assert.equal(calls[0].signal?.aborted, false);

    // 2. After new user row mounts with its own turn ID, while ONLY the old stream is active: still 0 aborts!
    const newUser = row("question_retry_2", "user");
    p.rows.push(newUser);
    p.job.pinnedUserId = "question_retry_2";
    p.job.pinnedUserEl = newUser;
    assert.deepEqual(p.runRaw("abort_stream"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "unavailable",
      mode: "abort_stream",
      abortedStreams: 0,
    });
    assert.equal(calls[0].signal?.aborted, false);

    // 3. If baselineTailEl boundary is missing or out of order relative to newUser, DOM turn fails closed.
    p.rows.splice(1, 1); // remove oldReplyNoId (baselineTailEl)
    assert.deepEqual(p.runRaw("current_turn"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "unavailable",
      mode: "current_turn",
      abortedStreams: 0,
    });
  });

  it("P05b turn proof 2: old stream has identical prompt text only while new stream carries current user message ID -> aborts ONLY new stream", () => {
    const p = page();
    const { calls } = installStreamHarness(p);

    // Old stream: same thread + same prompt text, no current-turn ID
    void p.window.fetch("/api/chat", {
      method: "POST",
      body: JSON.stringify({
        thread_id: "side_private",
        prompt: "请给出本轮隔离架构评估结论",
        messages: [{ role: "user", content: "请给出本轮隔离架构评估结论" }],
      }),
    });

    // New stream: same thread + same prompt text + structured current-turn user message ID
    void p.window.fetch("/api/chat", {
      method: "POST",
      body: JSON.stringify({
        thread_id: "side_private",
        user_message_id: "question_private",
        messages: [
          { role: "user", content: "请给出本轮隔离架构评估结论" },
          { role: "assistant", content: "上一轮旧回答" },
          { id: "question_private", role: "user", content: "请给出本轮隔离架构评估结论" },
        ],
      }),
    });

    assert.equal(calls.length, 2);
    assert.deepEqual(p.runRaw("abort_stream"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "",
      target: "current_turn",
      mode: "abort_stream",
      abortedStreams: 1,
    });
    assert.equal(calls[0].signal?.aborted, false, "old identical-prompt stream must not be aborted");
    assert.equal(calls[1].signal?.aborted, true, "new current-turn stream must be aborted");

    // Also verify a later Turn 3 stream that includes question_private earlier in messages[] is NOT matched for Turn 2
    const pLater = page();
    const { calls: laterCalls } = installStreamHarness(pLater);
    void pLater.window.fetch("/api/chat", {
      method: "POST",
      body: JSON.stringify({
        thread_id: "side_private",
        messages: [
          { id: "question_private", role: "user", content: "请给出本轮隔离架构评估结论" },
          { id: "answer_private", role: "assistant", content: "本轮回复" },
          { id: "question_turn_3", role: "user", content: "下一问" },
        ],
      }),
    });
    assert.deepEqual(pLater.runRaw("abort_stream"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "current_turn",
      mode: "abort_stream",
      abortedStreams: 0,
    });
    assert.equal(laterCalls[0].signal?.aborted, false);
  });

  it("P05b turn proof 3: unique stop button that switches to Retry on pointerdown or right before click activation triggers 0 retries", () => {
    // 1. Button has a pointerdown/mousedown listener that switches it to "Retry":
    // current_turn never dispatches synthetic pointerdown/mousedown, so 0 pointerdowns and 0 Retry clicks occur.
    const p1 = page();
    const btn1 = p1.buttons[0];
    let pointerDowns = 0;
    let retryClicks = 0;
    let stopClicks = 0;
    btn1.addEventListener("pointerdown", () => {
      pointerDowns++;
      btn1.label = "Retry";
    });
    btn1.addEventListener("mousedown", () => {
      pointerDowns++;
      btn1.label = "Retry";
    });
    btn1.addEventListener("click", () => {
      if (btn1.label === "Retry") retryClicks++;
      else stopClicks++;
    });

    assert.deepEqual(p1.runRaw("current_turn"), {
      clicked: true,
      cancelledJobs: 0,
      blocked: "",
      target: "current_turn",
      mode: "current_turn",
      abortedStreams: 0,
    });
    assert.equal(pointerDowns, 0);
    assert.equal(retryClicks, 0);
    assert.equal(stopClicks, 1);

    // 2. Race where the button mutates to "Retry" right as click begins (before target bubble activation):
    // capture probe cancels propagation and reports clicked: false with 0 Retry clicks.
    const p2 = page();
    const btn2 = p2.buttons[0];
    let racedRetryClicks = 0;
    btn2.addEventListener(
      "click",
      () => {
        btn2.label = "Retry";
      },
      { capture: true }
    );
    btn2.addEventListener("click", () => {
      racedRetryClicks++;
    });

    assert.deepEqual(p2.runRaw("current_turn"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "current_turn",
      mode: "current_turn",
      abortedStreams: 0,
    });
    assert.equal(racedRetryClicks, 0);
    assert.equal(p2.getClicks(), 0);
    assert.ok(!p2.job.remoteStopClicked);
  });

  it("P05b turn proof 4: stop button that becomes disabled on press / before click delivery emits 0 stop events and does not record clicked=true", () => {
    // 1. Button disables via native `disabled = true` right before target click delivery:
    const pNative = page();
    const btnNative = pNative.buttons[0];
    let nativeStopEvents = 0;
    btnNative.addEventListener(
      "click",
      () => {
        btnNative.disabled = true;
      },
      { capture: true }
    );
    btnNative.addEventListener("click", () => {
      nativeStopEvents++;
    });

    assert.deepEqual(pNative.runRaw("current_turn"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "current_turn",
      mode: "current_turn",
      abortedStreams: 0,
    });
    assert.equal(nativeStopEvents, 0);
    assert.equal(pNative.getClicks(), 0);
    assert.ok(!pNative.job.remoteStopClicked);

    // 2. Button disables via `aria-disabled="true"` right before target click delivery:
    const pAria = page();
    const btnAria = pAria.buttons[0];
    let ariaStopEvents = 0;
    btnAria.addEventListener(
      "click",
      () => {
        btnAria.ariaDisabled = "true";
      },
      { capture: true }
    );
    btnAria.addEventListener("click", () => {
      ariaStopEvents++;
    });

    assert.deepEqual(pAria.runRaw("current_turn"), {
      clicked: false,
      cancelledJobs: 0,
      blocked: "remote_stop_unproven",
      target: "current_turn",
      mode: "current_turn",
      abortedStreams: 0,
    });
    assert.equal(ariaStopEvents, 0);
    assert.equal(pAria.getClicks(), 0);
    assert.ok(!pAria.job.remoteStopClicked);

    // 3. Normal stop button that disables itself INSIDE its own bubble onClick handler after receiving the stop click:
    // counts as 1 stop event and clicked=true!
    const pNormal = page();
    const btnNormal = pNormal.buttons[0];
    let normalStopEvents = 0;
    btnNormal.addEventListener("click", () => {
      normalStopEvents++;
      btnNormal.disabled = true;
    });

    assert.deepEqual(pNormal.runRaw("current_turn"), {
      clicked: true,
      cancelledJobs: 0,
      blocked: "",
      target: "current_turn",
      mode: "current_turn",
      abortedStreams: 0,
    });
    assert.equal(normalStopEvents, 1);
    assert.equal(pNormal.getClicks(), 1);
    assert.equal(pNormal.job.remoteStopClicked, true);
  });
});

// ============================================================================
// End-to-End Send -> Read-Only Reconcile -> Poll -> Stop (8/8 Matrix, No Pre-filled User Row)
// Uses unified page-order-preserving createEndToEndFlowHarness from ./helpers/group-poc-harness
// ============================================================================


describe("P04/P05b 8/8 end-to-end send -> reconcile -> poll -> stop timing matrix (no pre-filled user row)", () => {
  for (const stopMode of ["current_turn", "abort_stream"] as const) {
    it(`[${stopMode}] 1/4 旧行已出现 (old rows appear before retry): confirms boundary, samples ONLY new reply, and stops ONLY new turn`, async () => {
      const h = createEndToEndFlowHarness();

      // 1. First send submits "同一句话", then local collection stops for retry before polling
      const first = await h.attemptSend("同一句话");
      assert.equal(first.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 1);
      const oldStream = h.startStream("oldq", "同一句话");
      h.stopLocalOnlyForRetry();

      // Old rows mount BEFORE retry starts (old stop button is finished/absent when new turn streams, while oldStream stays open for abort_stream)
      h.mountUserRow("oldq", "同一句话");
      const oldAsst = h.mountAssistantRow("olda", "旧回答正文", true);
      oldAsst.removeStopButton();

      // 2. Retry runs pre-send read-only boundary check: settles oldq/olda into baseline without displaying/persisting olda, and sends new turn
      const retry = await h.attemptSend("同一句话");
      assert.equal(retry.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 2);
      assert.deepEqual(h.displayedAnswers, []);
      assert.deepEqual(h.persistedAnswers, []);

      // 3. New turn mounts; poll organically pins newq (never oldq) and reads ONLY "新回答正文"
      const newStream = h.startStream("newq", "同一句话");
      h.mountUserRow("newq", "同一句话");
      const newAsst = h.mountAssistantRow("newa", "新回答正文", true);

      const polled = h.pollActiveJob();
      assert.equal(polled?.text, "新回答正文");
      assert.deepEqual(h.displayedAnswers, ["新回答正文"]);

      // 4. Explicit stop touches ONLY the new turn
      const receipt = h.triggerExplicitStop(stopMode);
      if (stopMode === "current_turn") {
        assert.equal(receipt.clicked, true);
        assert.equal(newAsst.stopClicks(), 1);
        assert.equal(oldAsst.stopClicks(), 0);
      } else {
        assert.equal(receipt.abortedStreams, 1);
        assert.equal(newStream.signal?.aborted, true);
        assert.equal(oldStream.signal?.aborted, false);
      }
    });

    it(`[${stopMode}] 2/4 迟到 (old rows arrive AFTER first retry): unsettled retry does 0 sends / 0 old display / 0 false stops; manual retry after arrival gets ONLY new reply and stops ONLY new turn`, async () => {
      const h = createEndToEndFlowHarness();

      // 1. First send submits "同一句话", oldq has NOT mounted yet when user retries
      const first = await h.attemptSend("同一句话");
      assert.equal(first.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 1);
      const oldStream = h.startStream("oldq", "同一句话");
      h.stopLocalOnlyForRetry();

      // 2. Retry #1 while oldq is still absent -> blocked as unsettled (0 new sends!)
      const unsettledRetry = await h.attemptSend("同一句话");
      assert.equal(unsettledRetry.sent, false);
      assert.equal(unsettledRetry.blockedReason, "pending_turn_unsettled");
      assert.equal(h.submittedPrompts.length, 1);

      // 3. Old user row oldq arrives LATE after Retry #1 (and an early old reply chunk / stream is active while unsettled):
      h.mountUserRow("oldq", "同一句话");

      // Polling & stopping while unsettled must produce 0 old-answer displays/persists and 0 false stops on oldStream!
      assert.equal(h.pollActiveJob(), null);
      assert.deepEqual(h.displayedAnswers, []);
      assert.deepEqual(h.persistedAnswers, []);
      const unsettledStop = h.triggerExplicitStop(stopMode);
      assert.equal(unsettledStop.clicked, false);
      assert.equal(unsettledStop.abortedStreams, 0);
      assert.equal(oldStream.signal?.aborted, false);

      // 4. Now that oldq has arrived, user manually retries once -> confirms oldq into baseline and sends once;
      // THEN BOTH olda ("旧回答正文") AND newq/newa ("新回答正文") render after retry with olda in front!
      const confirmedRetry = await h.attemptSend("同一句话");
      assert.equal(confirmedRetry.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 2);
      assert.deepEqual(h.displayedAnswers, []);

      const oldAsst = h.mountAssistantRow("olda", "旧回答正文", true);
      oldAsst.removeStopButton();
      const newStream = h.startStream("newq", "同一句话");
      h.mountUserRow("newq", "同一句话");
      const newAsst = h.mountAssistantRow("newa", "新回答正文", true);

      const polled = h.pollActiveJob();
      assert.equal(polled?.text, "新回答正文");
      assert.deepEqual(h.displayedAnswers, ["新回答正文"]);

      const receipt = h.triggerExplicitStop(stopMode);
      if (stopMode === "current_turn") {
        assert.equal(receipt.clicked, true);
        assert.equal(newAsst.stopClicks(), 1);
        assert.equal(oldAsst.stopClicks(), 0);
      } else {
        assert.equal(receipt.abortedStreams, 1);
        assert.equal(newStream.signal?.aborted, true);
        assert.equal(oldStream.signal?.aborted, false);
      }
    });

    it(`[${stopMode}] 3/4 一直缺失 (old row never appears, even across page reload): 0 duplicate sends, 0 old display/persist, 0 false stops`, async () => {
      const h = createEndToEndFlowHarness();

      const first = await h.attemptSend("同一句话");
      assert.equal(first.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 1);
      const orphanStream = h.startStream(undefined, "同一句话");
      h.stopLocalOnlyForRetry();

      // Retry before reload: blocked (0 new sends)
      const retry1 = await h.attemptSend("同一句话");
      assert.equal(retry1.sent, false);
      assert.equal(h.submittedPrompts.length, 1);

      // Page reload wipes window.__museGroupJobs: absence of old job after reload must NOT be mistaken for revoked_before_submit!
      h.simulatePageReload();
      const retryAfterReload = await h.attemptSend("同一句话");
      assert.equal(retryAfterReload.sent, false);
      assert.equal(retryAfterReload.blockedReason, "pending_turn_unsettled");
      assert.equal(h.submittedPrompts.length, 1);
      assert.deepEqual(h.displayedAnswers, []);
      assert.deepEqual(h.persistedAnswers, []);

      const stopRes = h.triggerExplicitStop(stopMode);
      assert.equal(stopRes.clicked, false);
      assert.equal(stopRes.abortedStreams, 0);
      assert.equal(orphanStream.signal?.aborted, false);
    });

    it(`[${stopMode}] 4/4 提交前已撤销 (pending submit revoked before 60ms timer): allows immediate retry, sends once total, collects ONLY new reply, stops ONLY new turn`, async () => {
      const h = createEndToEndFlowHarness();

      // 1. First send injects prompt and queues 60ms submit timer, then user immediately retries BEFORE 60ms timer fires
      const first = await h.attemptSend("同一句话");
      assert.equal(first.sent, true);
      assert.equal(h.submittedPrompts.length, 0);

      h.stopLocalOnlyForRetry();
      assert.equal(h.composer.value, "");
      // Even when the 60ms timer from Job 1 fires afterwards, it performs 0 submits!
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 0);

      // 2. Retry runs pre-send check on same document: sees revoked_before_submit -> immediately allows new send!
      const retry = await h.attemptSend("同一句话");
      assert.equal(retry.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 1);

      const newStream = h.startStream("newq", "同一句话");
      h.mountUserRow("newq", "同一句话");
      const newAsst = h.mountAssistantRow("newa", "新回答正文", true);

      const polled = h.pollActiveJob();
      assert.equal(polled?.text, "新回答正文");

      const receipt = h.triggerExplicitStop(stopMode);
      if (stopMode === "current_turn") {
        assert.equal(receipt.clicked, true);
        assert.equal(newAsst.stopClicks(), 1);
      } else {
        assert.equal(receipt.abortedStreams, 1);
        assert.equal(newStream.signal?.aborted, true);
      }
    });
  }
});

describe("Review #6547734005 P03/P04/P05b thread ownership, reload recoverOnly, disk/config persistence & unsubmitted revocation (organic IDs)", () => {
  it("Row 1: Group A submits on /c/new and stops before formal ID; dedicated view switches to Group B's formal side chat with identical first prompt -> Group A retry does 0 bindings, 0 injections, 0 submits", async () => {
    for (const userRowAppearedOnPlaceholder of [false, true]) {
      const h = createEndToEndFlowHarness({
        initialPathname: "/c/new",
        initialHistory: [],
        defaultGroupId: "groupA",
        defaultBoundUrl: null,
      });

      // Group A submits "相同首问" on /c/new
      const firstA = await h.attemptSend("相同首问", { groupId: "groupA" });
      assert.equal(firstA.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 1);

      if (userRowAppearedOnPlaceholder) {
        // User row mounts while route is STILL /c/new (formal ownership not yet proven!)
        h.mountUserRow("ua_temp", "相同首问");
        h.pollActiveJob();
        assert.equal(h.getGroupBoundUrl("groupA"), null);
      }

      // Group A ends collection before acquiring a formal thread ID
      h.stopLocalOnlyForRetry();

      // Same account's dedicated view switches to Group B's formal side chat /c/side_group_b with the EXACT same first question!
      h.clearFeed();
      h.switchDedicatedViewToGroup("groupB", "/c/side_group_b", true);
      h.mountUserRow("ub_1", "相同首问");
      h.mountAssistantRow("ab_1", "乙群专属回答");

      const injectionsBeforeRetry = h.getComposerInjections();
      const submitsBeforeRetry = h.submittedPrompts.length;

      // Group A retries -> without independent creation ownership proof, bind = 0, inject = 0, submit = 0!
      const retryA = await h.attemptSend("相同首问", { groupId: "groupA" });
      assert.equal(retryA.sent, false);
      assert.equal(retryA.blockedReason, "placeholder_ownership_unsettled");
      assert.equal(h.getGroupBoundUrl("groupA"), null);
      assert.equal(h.getComposerInjections(), injectionsBeforeRetry);
      assert.equal(h.submittedPrompts.length, submitsBeforeRetry);
    }
  });

  it("Row 1 positive: normal first send (正常首发) on /c/new claims fresh formal ID under unbroken lease and supports /c/ <-> /thread/ path aliases", async () => {
    const h = createEndToEndFlowHarness({
      initialPathname: "/c/new",
      initialHistory: [],
      defaultGroupId: "groupA",
      defaultBoundUrl: null,
    });

    const first = await h.attemptSend("首发提问", { groupId: "groupA" });
    assert.equal(first.sent, true);
    await h.flushMicrotasksAndTimers();
    assert.equal(h.submittedPrompts.length, 1);

    // SPA pushState transitions /c/new -> /c/fresh_side_a within the same unbroken document lease
    h.setRoutePath("/c/fresh_side_a", false);
    h.mountUserRow("u_first", "首发提问");
    const asst1 = h.mountAssistantRow("a_first", "首发回答正文", false);
    assert.ok(asst1.rowEl);

    const polled = h.pollActiveJob();
    assert.equal(polled?.text, "首发回答正文");
    assert.equal(h.getGroupBoundUrl("groupA"), "https://muse.ai/c/fresh_side_a");
    h.stopLocalOnlyForRetry();

    // Switch route to path alias /thread/fresh_side_a of the SAME owned formal ID -> Turn 2 works seamlessly!
    h.setRoutePath("/thread/fresh_side_a", true);
    const second = await h.attemptSend("第二轮追问", { groupId: "groupA" });
    assert.equal(second.sent, true);
    await h.flushMicrotasksAndTimers();
    assert.equal(h.submittedPrompts.length, 2);

    h.mountUserRow("u_second", "第二轮追问");
    const asst2 = h.mountAssistantRow("a_second", "第二轮回答正文", true);
    const polled2 = h.pollActiveJob();
    assert.equal(polled2?.text, "第二轮回答正文");

    const stopRes = h.triggerExplicitStop("current_turn");
    assert.equal(stopRes.clicked, true);
    assert.equal(asst2.stopClicks(), 1);
  });

  for (const stopMode of ["current_turn", "abort_stream"] as const) {
    it(`[${stopMode}] Row 2: after u1/a1 confirmed organically, reload with only u1 waits without downgrading baseline (0 premature submits); reload swapped to same-text u2/a2 does 0 sampling / 0 writes / 0 stops; restoring u1/a1 recognizes ONLY u1/a1`, async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/side_private",
        initialHistory: [],
      });

      // 1. Organically send Turn 1 on empty created formal thread and learn u1/a1 from real pollJs
      const turn1 = await h.attemptSend("同文问题", { confirmedNewThreadPath: "/thread/side_private" });
      assert.equal(turn1.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 1);

      h.mountUserRow("u1", "同文问题");
      h.mountAssistantRow("a1", "原轮回答片段一", true);
      const p1 = h.pollActiveJob();
      assert.equal(p1?.text, "原轮回答片段一");
      assert.deepEqual(h.displayedAnswers, ["原轮回答片段一"]);

      // 2. Reload Case A: page reloads showing ONLY u1 (missing a1)
      h.simulatePageReload();
      h.clearFeed();
      h.mountUserRow("u1", "同文问题");

      const waitingPoll = h.pollActiveJob();
      assert.equal(waitingPoll?.state, "recover_waiting");
      assert.equal(waitingPoll?.recoverStatus, "recover_hydrating");
      assert.deepEqual(h.displayedAnswers, ["原轮回答片段一"]);

      // Reload Case B: DOM swaps to another same-text pair u2/a2 with live stop button & stream
      h.simulatePageReload();
      h.clearFeed();
      const stream2 = h.startStream("u2", "同文问题", "side_private", []);
      h.mountUserRow("u2", "同文问题");
      const asst2 = h.mountAssistantRow("a2", "另一轮串入回答", true);

      const swappedPoll = h.pollActiveJob();
      assert.equal(swappedPoll?.state, "recover_waiting");
      assert.equal(swappedPoll?.recoverStatus, "recover_id_mismatch");
      // 0 sampling and 0 writes of a2!
      assert.ok(!h.displayedAnswers.includes("另一轮串入回答"));
      assert.deepEqual(h.persistedAnswers, []);

      // Even if a targeted stop script runs against the reloaded page while u2/a2 is shown -> 0 clicks, 0 aborts!
      const rawStopOnSwapped = h.peekExplicitStopWithoutClearing(stopMode);
      assert.equal(rawStopOnSwapped.clicked, false);
      assert.equal(asst2.stopClicks(), 0);
      assert.equal(stream2.signal?.aborted, false);

      // 3. Original rows u1/a1 are restored ("原行恢复后只认原轮") while u2/a2 is replaced back by u1/a1:
      h.simulatePageReload();
      h.clearFeed();
      const stream1Restored = h.startStream("u1", "同文问题", "side_private", []);
      h.mountUserRow("u1", "同文问题");
      const asst1Restored = h.mountAssistantRow("a1", "原轮回答完整正文", true);

      const recoveredPoll = h.pollActiveJob();
      assert.equal(recoveredPoll?.text, "原轮回答完整正文");
      assert.deepEqual(h.displayedAnswers, ["原轮回答片段一", "原轮回答完整正文"]);

      const stopReceipt = h.triggerExplicitStop(stopMode);
      if (stopMode === "current_turn") {
        assert.equal(stopReceipt.clicked, true);
        assert.equal(asst1Restored.stopClicks(), 1);
        assert.equal(asst2.stopClicks(), 0);
      } else {
        assert.equal(stopReceipt.abortedStreams, 1);
        assert.equal(stream1Restored.signal?.aborted, true);
        assert.equal(stream2.signal?.aborted, false);
      }

      // 4. Verify baseline never downgraded to u1-only: if page reloads showing ONLY u1, Turn 2 refuses premature submit!
      h.simulatePageReload();
      h.clearFeed();
      h.mountUserRow("u1", "同文问题");
      const prematureTurn2 = await h.attemptSend("下一轮问题");
      assert.equal(prematureTurn2.sent, false);
      assert.equal(prematureTurn2.blockedReason, "retry_soon");
      assert.equal(h.submittedPrompts.length, 1); // 0 premature submits!

      // Once a1 finishes hydrating alongside u1, Turn 2 submits cleanly 1 time!
      h.mountAssistantRow("a1", "原轮回答完整正文", false);
      const validTurn2 = await h.attemptSend("下一轮问题");
      assert.equal(validTurn2.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 2);
    });
  }

  for (const disruption of ["config_generation_bump", "process_restart"] as const) {
    for (const stopMode of ["current_turn", "abort_stream"] as const) {
      it(`[${disruption} + ${stopMode}] Row 3: submitted before first row -> ${disruption} restores only old history without saving prose -> manual retry before old Q&A does 0 sends / 0 old writes / 0 false stops, then settles cleanly`, async () => {
        const h = createEndToEndFlowHarness({
          initialPathname: "/thread/side_private",
          initialHistory: [],
        });

        // Establish organic history [u0, a0] from Turn 0 first (no pre-filled IDs!)
        const t0 = await h.attemptSend("历史首问", { confirmedNewThreadPath: "/thread/side_private" });
        assert.equal(t0.sent, true);
        await h.flushMicrotasksAndTimers();
        h.mountUserRow("u0", "历史首问");
        h.mountAssistantRow("a0", "历史首答", false);
        assert.equal(h.pollActiveJob()?.text, "历史首答");
        h.stopLocalOnlyForRetry();
        h.displayedAnswers.length = 0;
        h.persistedAnswers.length = 0;

        // Turn 1 submits "秘密同文提问", and BEFORE u_old appears, config generation bumps OR process restarts!
        const secretPrompt = "秘密同文提问_绝不可落盘正文";
        const t1 = await h.attemptSend(secretPrompt);
        assert.equal(t1.sent, true);
        await h.flushMicrotasksAndTimers();
        assert.equal(h.submittedPrompts.length, 2);

        // Verify persisted ledger JSON stores ZERO message prose ("无需保存消息正文")!
        assert.equal(h.getLastSavedDiskJson().includes(secretPrompt), false);
        assert.equal(h.getLastSavedDiskJson().includes("历史首问"), false);

        if (disruption === "config_generation_bump") {
          h.simulateConfigGenerationBump();
        } else {
          h.simulateProcessRestartFromDisk();
        }

        // Reloaded bound formal thread initially restores ONLY old history [u0, a0]
        h.clearFeed();
        h.mountUserRow("u0", "历史首问");
        h.mountAssistantRow("a0", "历史首答", false);

        // Manual same-text retry BEFORE u_old/a_old appears -> blocked as unsettled (0 new sends!)
        const earlyRetry = await h.attemptSend(secretPrompt);
        assert.equal(earlyRetry.sent, false);
        assert.equal(earlyRetry.blockedReason, "pending_turn_unsettled");
        assert.equal(h.submittedPrompts.length, 2);

        // Old Q&A u_old/a_old arrives AFTER manual retry with live stop button & stream:
        const oldStream = h.startStream("u_old", secretPrompt, "side_private", [
          { id: "u0", role: "user", content: "历史首问" },
          { id: "a0", role: "assistant", content: "历史首答" },
        ]);
        h.mountUserRow("u_old", secretPrompt);
        const oldAsst = h.mountAssistantRow("a_old", "迟到的旧回答", true);

        // Old task has zero execution permission and retry was blocked: 0 old-answer writes, 0 false stops!
        assert.equal(h.pollActiveJob(), null);
        assert.deepEqual(h.displayedAnswers, []);
        assert.deepEqual(h.persistedAnswers, []);
        const falseStopAttempt = h.triggerExplicitStop(stopMode);
        assert.equal(falseStopAttempt.clicked, false);
        assert.equal(falseStopAttempt.abortedStreams, 0);
        assert.equal(oldAsst.stopClicks(), 0);
        assert.equal(oldStream.signal?.aborted, false);

        // Once u_old/a_old finishes, manual retry reconciles u_old/a_old into baseline and sends 1 new turn cleanly!
        oldAsst.removeStopButton();
        const settledRetry = await h.attemptSend(secretPrompt);
        assert.equal(settledRetry.sent, true);
        await h.flushMicrotasksAndTimers();
        assert.equal(h.submittedPrompts.length, 3);
        assert.deepEqual(h.displayedAnswers, []);

        const newStream = h.startStream("u_new", secretPrompt, "side_private", [
          { id: "u0", role: "user", content: "历史首问" },
          { id: "a0", role: "assistant", content: "历史首答" },
          { id: "u_old", role: "user", content: secretPrompt },
          { id: "a_old", role: "assistant", content: "迟到的旧回答" },
        ]);
        h.mountUserRow("u_new", secretPrompt);
        const newAsst = h.mountAssistantRow("a_new", "核清后的新回答", true);

        assert.equal(h.pollActiveJob()?.text, "核清后的新回答");
        assert.deepEqual(h.displayedAnswers, ["核清后的新回答"]);

        const stopNew = h.triggerExplicitStop(stopMode);
        if (stopMode === "current_turn") {
          assert.equal(stopNew.clicked, true);
          assert.equal(newAsst.stopClicks(), 1);
          assert.equal(oldAsst.stopClicks(), 0);
        } else {
          assert.equal(stopNew.abortedStreams, 1);
          assert.equal(newStream.signal?.aborted, true);
          assert.equal(oldStream.signal?.aborted, false);
        }
      });
    }
  }

  it("Row 3 atomic save gate: when persisting pending marker fails before send, stops immediately with 0 injections and 0 submits", async () => {
    const h = createEndToEndFlowHarness();
    h.setDiskSaveShouldFail(true);

    const res = await h.attemptSend("保存失败不应发送");
    assert.equal(res.sent, false);
    assert.equal(res.blockedReason, "ledger_save_failed");
    await h.flushMicrotasksAndTimers();
    assert.equal(h.getComposerInjections(), 0);
    assert.equal(h.submittedPrompts.length, 0);
  });

  for (const unsubmittedKind of ["no_composer", "retry_soon"] as const) {
    it(`[${unsubmittedKind}] Row 4: receiving ${unsubmittedKind} and stopping during 500ms wait immediately revokes attempt, preserves prior boundary, and manual retry after recovery/reload sends 1 time`, async () => {
      const h = createEndToEndFlowHarness({
        initialPathname: "/thread/side_private",
        initialHistory: [],
      });

      // Establish organic prior boundary (u1, a1) from Turn 1
      const t1 = await h.attemptSend("第一轮正常提问", { confirmedNewThreadPath: "/thread/side_private" });
      assert.equal(t1.sent, true);
      await h.flushMicrotasksAndTimers();
      h.mountUserRow("u1", "第一轮正常提问");
      h.mountAssistantRow("a1", "第一轮正常回答", false);
      assert.equal(h.pollActiveJob()?.text, "第一轮正常回答");
      h.stopLocalOnlyForRetry();
      assert.equal(h.submittedPrompts.length, 1);

      // Prepare Turn 2 to hit `no_composer` or `retry_soon` and stop during the 500ms wait:
      if (unsubmittedKind === "no_composer") {
        h.setComposerVisible(false);
      } else {
        // Unhydrated page missing a1 triggers `retry_soon`
        h.clearFeed();
        h.mountUserRow("u1", "第一轮正常提问");
      }

      const abortedAttempt = await h.attemptSend("第二轮重试提问", { stopDuringRetryWait: true });
      assert.equal(abortedAttempt.sent, false);
      assert.equal(abortedAttempt.blockedReason, `stopped_during_${unsubmittedKind}_wait`);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 1); // 0 submits occurred!

      // Simulate page recovery + reload with prior boundary [u1, a1] and visible composer:
      h.setComposerVisible(true);
      h.simulatePageReload();
      h.clearFeed();
      h.mountUserRow("u1", "第一轮正常提问");
      // Prior boundary (u1, a1) MUST still be preserved: missing a1 must still wait (`retry_soon`), proving boundary wasn't lost!
      const stillNeedsPriorTail = await h.attemptSend("第二轮重试提问");
      assert.equal(stillNeedsPriorTail.sent, false);
      assert.equal(stillNeedsPriorTail.blockedReason, "retry_soon");
      assert.equal(h.submittedPrompts.length, 1);

      // Once [u1, a1] is hydrated, manual retry is NOT blocked by any phantom pending record and sends cleanly 1 time!
      h.mountAssistantRow("a1", "第一轮正常回答", false);
      const manualRetry = await h.attemptSend("第二轮重试提问");
      assert.equal(manualRetry.sent, true);
      await h.flushMicrotasksAndTimers();
      assert.equal(h.submittedPrompts.length, 2); // Sent 1 time on manual retry!
    });
  }
});

describe("Review #6569963783 P05b causal composer stop, reusable one-time stop request & 6-invalidation matrix", () => {
  it("1. Tail-row stop reuses the same one-time requestId across [a1] -> [a1, a2], clicks once, and repeated stop / replayed snapshot does 0 extra clicks", async () => {
    const h = createEndToEndFlowHarness();
    const sent = await h.attemptSend("测试末行停止请求复用");
    assert.equal(sent.sent, true);
    await h.flushMicrotasksAndTimers();

    h.mountUserRow("u1", "测试末行停止请求复用");
    const a1 = h.mountAssistantRow("a1", "第一段输出", true);
    assert.equal(h.pollActiveJob()?.text, "第一段输出");
    const snap1 = h.getActiveStopRequestSnapshot();
    assert.ok(snap1);
    assert.deepEqual(snap1.assistantIds, ["a1"]);
    assert.equal(snap1.tailRowId, "a1");
    assert.equal(snap1.allowComposerStop, false);

    a1.removeStopButton();
    const a2 = h.mountAssistantRow("a2", "第二段输出", { label: "停止生成" });
    assert.equal(h.pollActiveJob()?.text, "第一段输出\n\n第二段输出");
    const snap2 = h.getActiveStopRequestSnapshot();
    assert.ok(snap2);
    // Reusable one-time request: requestId MUST stay identical while assistant chain updates in place!
    assert.equal(snap2.requestId, snap1.requestId);
    assert.deepEqual(snap2.assistantIds, ["a1", "a2"]);
    assert.equal(snap2.tailRowId, "a2");

    const stop1 = h.triggerExplicitStop("current_turn");
    assert.equal(stop1.clicked, true);
    assert.equal(stop1.target, "current_turn");
    assert.equal(a1.stopClicks(), 0);
    assert.equal(a2.stopClicks(), 1);
    assert.equal(h.getActiveStopRequestSnapshot(), null);

    // Repeated explicit stop (and even replaying the old snapshot) MUST do 0 extra clicks ("重复停止不补点")!
    const stop2 = h.repeatExplicitStopAfterStopped("current_turn");
    assert.equal(stop2.clicked, false);
    const stopReplay = h.repeatExplicitStopAfterStopped("current_turn", snap2);
    assert.equal(stopReplay.clicked, false);
    assert.equal(a2.stopClicks(), 1);
  });

  it("2a. Proven composer stop (Send -> hidden + 停止生成 in same <form> + verified u1 + [a1] -> [a1, a2]) reuses requestId, clicks once, and repeated stop does 0 extra clicks", async () => {
    const h = createEndToEndFlowHarness();
    const compCtrl = h.enableAutoComposerGeneratingOnSubmit({
      label: "停止生成",
      testId: null,
    });

    const sent = await h.attemptSend("测试输入栏因果归属停止");
    assert.equal(sent.sent, true);
    await h.flushMicrotasksAndTimers();

    h.mountUserRow("u1", "测试输入栏因果归属停止");
    h.mountAssistantRow("a1", "旁聊回复第 1 行", false);
    assert.equal(h.pollActiveJob()?.text, "旁聊回复第 1 行");

    const snap1 = h.getActiveStopRequestSnapshot();
    assert.ok(snap1);
    assert.equal(snap1.allowComposerStop, true);
    assert.deepEqual(snap1.assistantIds, ["a1"]);

    // Continuous multi-segment growth [a1] -> [a1, a2] keeps the exact same requestId and composer eligibility:
    h.mountAssistantRow("a2", "旁聊回复第 2 行", false);
    assert.equal(h.pollActiveJob()?.text, "旁聊回复第 1 行\n\n旁聊回复第 2 行");
    const snap2 = h.getActiveStopRequestSnapshot();
    assert.ok(snap2);
    assert.equal(snap2.requestId, snap1.requestId);
    assert.equal(snap2.allowComposerStop, true);
    assert.deepEqual(snap2.assistantIds, ["a1", "a2"]);
    assert.equal(snap2.tailRowId, "a2");

    const stopRes = h.triggerExplicitStop("current_turn");
    assert.equal(stopRes.clicked, true);
    assert.equal(stopRes.target, "current_turn");
    assert.equal(compCtrl.getTotalStopClicks(), 1);

    // Repeated explicit stop (and replaying consumed snapshot) MUST NOT re-click:
    assert.equal(h.repeatExplicitStopAfterStopped("current_turn").clicked, false);
    assert.equal(h.repeatExplicitStopAfterStopped("current_turn", snap2).clicked, false);
    assert.equal(compCtrl.getTotalStopClicks(), 1);
  });

  it("2b. Generic '停止' / 'Stop' label alone in composer without generation-specific label or testId is NOT sufficient to authorize click (0 clicks)", async () => {
    for (const genericLabel of ["停止", "Stop"]) {
      const h = createEndToEndFlowHarness();
      const compCtrl = h.enableAutoComposerGeneratingOnSubmit({
        label: genericLabel,
        testId: null,
      });

      const sent = await h.attemptSend(`泛化字样_${genericLabel}`);
      assert.equal(sent.sent, true);
      await h.flushMicrotasksAndTimers();

      h.mountUserRow("u1", `泛化字样_${genericLabel}`);
      h.mountAssistantRow("a1", "生成中内容", false);
      assert.equal(h.pollActiveJob()?.text, "生成中内容");

      const snap = h.getActiveStopRequestSnapshot();
      assert.ok(snap);
      assert.equal(snap.allowComposerStop, false);

      const stopRes = h.triggerExplicitStop("current_turn");
      assert.equal(stopRes.clicked, false);
      assert.equal(stopRes.target, "unscoped");
      assert.equal(compCtrl.getTotalStopClicks(), 0);
    }
  });

  it("3. Unattributed composer stop buttons (usable Send still active, pre-existing stop before submit, or post-reload recoverOnly) return target='unscoped' and 0 clicks", async () => {
    // 3a: Stop button appears in <form> while Send button remains visible & enabled (no 可发送 -> 生成中 transition)
    {
      const h = createEndToEndFlowHarness();
      const sent = await h.attemptSend("无状态转换的输入栏按钮");
      assert.equal(sent.sent, true);
      await h.flushMicrotasksAndTimers();

      const unscopedInForm = h.mountUnscopedStopButton({ label: "停止生成" });
      h.mountUserRow("u1", "无状态转换的输入栏按钮");
      h.mountAssistantRow("a1", "回复片段", false);
      assert.equal(h.pollActiveJob()?.text, "回复片段");
      assert.equal(h.getActiveStopRequestSnapshot()?.allowComposerStop, false);

      const stopRes = h.triggerExplicitStop("current_turn");
      assert.equal(stopRes.clicked, false);
      assert.equal(stopRes.target, "unscoped");
      assert.equal(unscopedInForm.stopClicks(), 0);
    }

    // 3b: Pre-existing stop button was already in <form> BEFORE submit (cannot exclude another prior/foreign task)
    {
      const h = createEndToEndFlowHarness();
      const preExisting = h.mountUnscopedStopButton({ label: "停止生成" });
      const sent = await h.attemptSend("提交前已存在停止按钮");
      assert.equal(sent.sent, true);
      await h.flushMicrotasksAndTimers();
      h.setSendButtonState({ visible: false });

      h.mountUserRow("u1", "提交前已存在停止按钮");
      h.mountAssistantRow("a1", "回复片段", false);
      assert.equal(h.pollActiveJob()?.text, "回复片段");
      assert.equal(h.getActiveStopRequestSnapshot()?.allowComposerStop, false);

      const stopRes = h.triggerExplicitStop("current_turn");
      assert.equal(stopRes.clicked, false);
      assert.equal(stopRes.target, "unscoped");
      assert.equal(preExisting.stopClicks(), 0);
    }

    // 3c: In-place reload (`recoverOnly`) with composer stop button has no causal submit transition on reloaded document -> unscoped, 0 clicks
    {
      const h = createEndToEndFlowHarness();
      const compCtrl = h.enableAutoComposerGeneratingOnSubmit({ label: "停止生成" });
      const sent = await h.attemptSend("重载后输入栏不可盲点");
      assert.equal(sent.sent, true);
      await h.flushMicrotasksAndTimers();

      h.mountUserRow("u1", "重载后输入栏不可盲点");
      h.mountAssistantRow("a1", "重载前首段", false);
      assert.equal(h.pollActiveJob()?.text, "重载前首段");
      assert.equal(h.getActiveStopRequestSnapshot()?.allowComposerStop, true);

      // Reload the page: composer renders a single "停止生成" button with Send hidden, but recoverOnly has 0 causal transition proof on new doc!
      compCtrl.disableAuto();
      compCtrl.transitionToIdle();
      h.simulatePageReload();
      h.clearFeed();
      h.mountUserRow("hq", "历史问题", { skipAutoEvidence: true });
      h.mountAssistantRow("ha", "历史回答", false);
      h.mountUserRow("u1", "重载后输入栏不可盲点", { skipAutoEvidence: true });
      h.mountAssistantRow("a1", "重载后继续输出", false);
      h.setSendButtonState({ visible: false });
      const reloadedComposerStop = h.mountUnscopedStopButton({ label: "停止生成" });

      assert.equal(h.pollActiveJob()?.text, "重载后继续输出");
      assert.equal(h.getActiveStopRequestSnapshot()?.allowComposerStop, false);

      const stopRes = h.triggerExplicitStop("current_turn");
      assert.equal(stopRes.clicked, false);
      assert.equal(stopRes.target, "unscoped");
      assert.equal(reloadedComposerStop.stopClicks(), 0);
    }
  });

  it("4. Dual candidates (tail + proven composer, and 2 composer stop buttons including late-added/removed duplicate) return target='ambiguous' and 0 clicks", async () => {
    // 4a: Tail-row stop button + proven composer stop button simultaneously
    {
      const h = createEndToEndFlowHarness();
      const compCtrl = h.enableAutoComposerGeneratingOnSubmit({ label: "停止生成" });
      const sent = await h.attemptSend("双候选_末行加输入栏");
      assert.equal(sent.sent, true);
      await h.flushMicrotasksAndTimers();

      h.mountUserRow("u1", "双候选_末行加输入栏");
      const tailAsst = h.mountAssistantRow("a1", "同时出现两个停止按钮", { label: "停止生成" });
      assert.equal(h.pollActiveJob()?.text, "同时出现两个停止按钮");

      const stopRes = h.triggerExplicitStop("current_turn");
      assert.equal(stopRes.clicked, false);
      assert.equal(stopRes.target, "ambiguous");
      assert.equal(compCtrl.getTotalStopClicks(), 0);
      assert.equal(tailAsst.stopClicks(), 0);
    }

    // 4b: Proven composer stop button + second composer stop button mounted after poll 1 (even if duplicate is later removed -> still 0 clicks!)
    {
      const h = createEndToEndFlowHarness();
      const compCtrl = h.enableAutoComposerGeneratingOnSubmit({ label: "停止生成" });
      const sent = await h.attemptSend("双候选_输入栏双按钮");
      assert.equal(sent.sent, true);
      await h.flushMicrotasksAndTimers();

      h.mountUserRow("u1", "双候选_输入栏双按钮");
      h.mountAssistantRow("a1", "回复中", false);
      assert.equal(h.pollActiveJob()?.text, "回复中");
      assert.equal(h.getActiveStopRequestSnapshot()?.allowComposerStop, true);

      const dupBtn = compCtrl.mountExtraComposerStopButton({ label: "停止生成" });
      const stopWhileBothVisible = h.triggerExplicitStop("current_turn");
      assert.equal(stopWhileBothVisible.clicked, false);
      assert.equal(stopWhileBothVisible.target, "ambiguous");
      assert.equal(compCtrl.getTotalStopClicks(), 0);
      assert.equal(dupBtn.stopClicks(), 0);
    }

    // 4c: Duplicate composer stop button briefly appears and is removed before explicit stop -> latched ambiguity still does 0 clicks!
    {
      const h = createEndToEndFlowHarness();
      const compCtrl = h.enableAutoComposerGeneratingOnSubmit({ label: "停止生成" });
      const sent = await h.attemptSend("双候选_闪现后移除");
      assert.equal(sent.sent, true);
      await h.flushMicrotasksAndTimers();

      h.mountUserRow("u1", "双候选_闪现后移除");
      h.mountAssistantRow("a1", "回复中", false);
      assert.equal(h.pollActiveJob()?.text, "回复中");

      const transientDup = compCtrl.mountExtraComposerStopButton({ label: "停止生成" });
      transientDup.remove();

      const stopAfterDupRemoved = h.triggerExplicitStop("current_turn");
      assert.equal(stopAfterDupRemoved.clicked, false);
      assert.equal(stopAfterDupRemoved.target, "ambiguous");
      assert.equal(compCtrl.getTotalStopClicks(), 0);
      assert.equal(transientDup.stopClicks(), 0);
    }
  });

  for (const scopeKind of ["composer_bound", "tail_row"] as const) {
    it(`5a [${scopeKind}] Invalidation #1 (换页再返回 / route_departed): leaving locked formal thread and returning invalidates stop request (both across polls and sub-poll) -> 0 clicks`, async () => {
      for (const subPoll of [false, true]) {
        const h = createEndToEndFlowHarness();
        const compCtrl = scopeKind === "composer_bound" ? h.enableAutoComposerGeneratingOnSubmit({ label: "停止生成" }) : null;
        const sent = await h.attemptSend("换页再返回测试");
        assert.equal(sent.sent, true);
        await h.flushMicrotasksAndTimers();

        h.mountUserRow("u1", "换页再返回测试");
        const tailAsst = h.mountAssistantRow("a1", "生成中片段", scopeKind === "tail_row" ? { label: "停止生成" } : false);
        assert.equal(h.pollActiveJob()?.text, "生成中片段");
        assert.ok(h.getActiveStopRequestSnapshot());

        if (subPoll) {
          // SPA switches to /thread/other_chat and back to /thread/side_private BETWEEN polls!
          h.setRoutePath("/thread/other_chat", false);
          h.setRoutePath("/thread/side_private", false);
        } else {
          h.setRoutePath("/thread/other_chat", false);
          h.pollActiveJob();
          assert.equal(h.getActiveStopRequestSnapshot(), null);
          h.setRoutePath("/thread/side_private", false);
          h.pollActiveJob();
          assert.equal(h.getActiveStopRequestSnapshot(), null);
        }

        const stopRes = h.triggerExplicitStop("current_turn");
        assert.equal(stopRes.clicked, false);
        assert.equal(compCtrl?.getTotalStopClicks() ?? 0, 0);
        assert.equal(tailAsst.stopClicks(), 0);
      }
    });

    it(`5b [${scopeKind}] Invalidation #2 (同问重新生成 / regenerated): replacing assistant row (new ID or same-ID new <article>) or user row invalidates stop request -> 0 clicks`, async () => {
      for (const regenVariant of ["new_assistant_id", "same_assistant_id_new_element", "same_user_id_new_element"] as const) {
        const h = createEndToEndFlowHarness();
        const compCtrl = scopeKind === "composer_bound" ? h.enableAutoComposerGeneratingOnSubmit({ label: "停止生成" }) : null;
        const sent = await h.attemptSend("同问重新生成测试");
        assert.equal(sent.sent, true);
        await h.flushMicrotasksAndTimers();

        h.mountUserRow("u1", "同问重新生成测试");
        const origAsst = h.mountAssistantRow("a1", "初版生成中", scopeKind === "tail_row" ? { label: "停止生成" } : false);
        assert.equal(h.pollActiveJob()?.text, "初版生成中");
        assert.ok(h.getActiveStopRequestSnapshot());

        let regenClicks = () => 0;
        if (regenVariant === "new_assistant_id") {
          const rep = h.replaceMessageRowInPlace("a1", {
            id: "a1_regen",
            role: "assistant",
            text: "重新生成版",
            withStopButton: scopeKind === "tail_row" ? { label: "停止生成" } : false,
          });
          regenClicks = () => rep?.stopClicks() ?? 0;
        } else if (regenVariant === "same_assistant_id_new_element") {
          const rep = h.replaceMessageRowInPlace("a1", {
            id: "a1",
            role: "assistant",
            text: "同 ID 新节点重新生成版",
            withStopButton: scopeKind === "tail_row" ? { label: "停止生成" } : false,
          });
          regenClicks = () => rep?.stopClicks() ?? 0;
        } else {
          h.replaceMessageRowInPlace("u1", {
            id: "u1",
            role: "user",
            text: "同问重新生成测试",
          });
        }

        const stopRes = h.triggerExplicitStop("current_turn");
        assert.equal(stopRes.clicked, false);
        assert.equal(compCtrl?.getTotalStopClicks() ?? 0, 0);
        assert.equal(origAsst.stopClicks(), 0);
        assert.equal(regenClicks(), 0);
      }
    });

    it(`5c [${scopeKind}] Invalidation #3 (忙→闲→忙 / busy_idle_busy): stop control disappearing/idle then reappearing (both sub-poll via MutationObserver and across polls) invalidates stop request -> 0 clicks`, async () => {
      for (const subPoll of [true, false]) {
        const h = createEndToEndFlowHarness();
        const compCtrl = scopeKind === "composer_bound" ? h.enableAutoComposerGeneratingOnSubmit({ label: "停止生成" }) : null;
        const sent = await h.attemptSend("忙闲忙测试");
        assert.equal(sent.sent, true);
        await h.flushMicrotasksAndTimers();

        h.mountUserRow("u1", "忙闲忙测试");
        const tailAsst = h.mountAssistantRow("a1", "第一轮忙输出", scopeKind === "tail_row" ? { label: "停止生成" } : false);
        assert.equal(h.pollActiveJob()?.text, "第一轮忙输出");
        assert.ok(h.getActiveStopRequestSnapshot());

        let secondBusyTailClicks = () => 0;
        if (scopeKind === "composer_bound") {
          compCtrl!.transitionToIdle();
          if (!subPoll) {
            h.pollActiveJob();
            assert.equal(h.getActiveStopRequestSnapshot(), null);
          }
          compCtrl!.transitionToGenerating({ label: "停止生成" });
          if (!subPoll) {
            h.pollActiveJob();
            assert.equal(h.getActiveStopRequestSnapshot(), null);
          }
        } else {
          tailAsst.removeStopButton();
          if (!subPoll) {
            h.pollActiveJob();
          }
          secondBusyTailClicks = tailAsst.addStopButton({ label: "停止生成" });
          if (!subPoll) {
            h.pollActiveJob();
            assert.equal(h.getActiveStopRequestSnapshot(), null);
          }
        }

        const stopRes = h.triggerExplicitStop("current_turn");
        assert.equal(stopRes.clicked, false);
        assert.equal(compCtrl?.getTotalStopClicks() ?? 0, 0);
        assert.equal(tailAsst.stopClicks(), 0);
        assert.equal(secondBusyTailClicks(), 0);
      }
    });

    it(`5d [${scopeKind}] Invalidation #4 (历史缺段 / missing_segment): missing baseline row or missing intermediate assistant segment in [a1, a2, a3] invalidates stop request -> 0 clicks`, async () => {
      for (const missingKind of ["baseline_row", "middle_assistant_segment"] as const) {
        const h = createEndToEndFlowHarness();
        const compCtrl = scopeKind === "composer_bound" ? h.enableAutoComposerGeneratingOnSubmit({ label: "停止生成" }) : null;
        const sent = await h.attemptSend("历史缺段测试");
        assert.equal(sent.sent, true);
        await h.flushMicrotasksAndTimers();

        h.mountUserRow("u1", "历史缺段测试");
        const a1 = h.mountAssistantRow("a1", "段落一", false);
        const a2 = h.mountAssistantRow("a2", "段落二", false);
        const a3 = h.mountAssistantRow("a3", "段落三", scopeKind === "tail_row" ? { label: "停止生成" } : false);
        assert.equal(h.pollActiveJob()?.text, "段落一\n\n段落二\n\n段落三");
        assert.deepEqual(h.getActiveStopRequestSnapshot()?.assistantIds, ["a1", "a2", "a3"]);

        if (missingKind === "baseline_row") {
          assert.equal(h.removeMessageRow("ha"), true);
        } else {
          assert.equal(h.removeMessageRow("a2"), true);
        }

        const stopRes = h.triggerExplicitStop("current_turn");
        assert.equal(stopRes.clicked, false);
        assert.equal(compCtrl?.getTotalStopClicks() ?? 0, 0);
        assert.equal(a1.stopClicks() + a2.stopClicks() + a3.stopClicks(), 0);
      }
    });

    it(`5e [${scopeKind}] Invalidation #5 (控件替换 / control_replaced): replacing bound stop <button> with a new <button> element (0 idle gap) invalidates stop request -> 0 clicks`, async () => {
      const h = createEndToEndFlowHarness();
      const compCtrl = scopeKind === "composer_bound" ? h.enableAutoComposerGeneratingOnSubmit({ label: "停止生成" }) : null;
      const sent = await h.attemptSend("控件替换测试");
      assert.equal(sent.sent, true);
      await h.flushMicrotasksAndTimers();

      h.mountUserRow("u1", "控件替换测试");
      const tailAsst = h.mountAssistantRow("a1", "持续输出中", scopeKind === "tail_row" ? { label: "停止生成" } : false);
      assert.equal(h.pollActiveJob()?.text, "持续输出中");
      assert.ok(h.getActiveStopRequestSnapshot());

      let replacedTailClicks = () => 0;
      if (scopeKind === "composer_bound") {
        // Mount new stop button in <form> and remove old stop button with 0 idle transition (Send stays hidden!)
        compCtrl!.replaceStopButtonInPlace({ label: "停止生成" });
      } else {
        replacedTailClicks = tailAsst.addStopButton({ label: "停止生成" });
        // Remove the originally armed first button so only the replacement button remains:
        const buttonsInRow = tailAsst.rowEl.querySelectorAll("button");
        assert.equal(buttonsInRow.length, 2);
        tailAsst.rowEl.removeChild(buttonsInRow[0]);
      }

      const stopRes = h.triggerExplicitStop("current_turn");
      assert.equal(stopRes.clicked, false);
      assert.equal(compCtrl?.getTotalStopClicks() ?? 0, 0);
      assert.equal(tailAsst.stopClicks(), 0);
      assert.equal(replacedTailClicks(), 0);
    });

    it(`5f [${scopeKind}] Invalidation #6 (出现下一问 / next_user_turn): mounting subsequent user row u2 after [u1, a1] invalidates stop request (both sub-poll and after poll) -> 0 clicks`, async () => {
      for (const pollBeforeStop of [false, true]) {
        const h = createEndToEndFlowHarness();
        const compCtrl = scopeKind === "composer_bound" ? h.enableAutoComposerGeneratingOnSubmit({ label: "停止生成" }) : null;
        const sent = await h.attemptSend("出现下一问测试");
        assert.equal(sent.sent, true);
        await h.flushMicrotasksAndTimers();

        h.mountUserRow("u1", "出现下一问测试");
        const tailAsst = h.mountAssistantRow("a1", "上一轮回答", scopeKind === "tail_row" ? { label: "停止生成" } : false);
        assert.equal(h.pollActiveJob()?.text, "上一轮回答");
        assert.ok(h.getActiveStopRequestSnapshot());

        // Another user question u2 appears in the same chat!
        h.mountUserRow("u2", "手动或下一轮新问题", { skipAutoEvidence: true });
        if (pollBeforeStop) {
          h.pollActiveJob();
          assert.equal(h.getActiveStopRequestSnapshot(), null);
        }

        const stopRes = h.triggerExplicitStop("current_turn");
        assert.equal(stopRes.clicked, false);
        assert.equal(compCtrl?.getTotalStopClicks() ?? 0, 0);
        assert.equal(tailAsst.stopClicks(), 0);
      }
    });
  }
});


