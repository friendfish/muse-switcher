import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import vm from "node:vm";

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
// ============================================================================

const sendTemplate = swift
  .split("static func buildGroupSendJs(")[1]
  .split('return #"""')[1]
  .split('"""#')[0];

const reconcileTemplate = swift
  .split("static func buildReconcilePendingGroupJobJs(")[1]
  .split('return #"""')[1]
  .split('"""#')[0];

const pollTemplate = swift
  .split("static func buildGroupPollJs(")[1]
  .split('return #"""')[1]
  .split('"""#')[0];

const DEFAULT_ADAPTER = {
  composerSelectors: ["#prompt-textarea"],
  sendButtonSelectors: ['button[data-testid="send-button"]'],
  stopButtonSelectors: ["button"],
  assistantMessageSelectors: ['[data-message-role="assistant"]'],
  messageListSelectors: ["main"],
  threadUrlPatterns: ["/thread/", "/c/"],
  chatApiPatterns: ["/api/chat"],
  preferEnterSubmit: false,
  asyncAgent: false,
};

function renderSendJs(args: {
  jobId: string;
  promptText: string;
  expectedPath: string;
  sessionGen: number;
  priorRowId?: string;
  priorRowRole?: string;
  requiredBaselineIds?: string[];
  confirmedNewThreadPath?: string;
}): string {
  const payload = {
    adapter: DEFAULT_ADAPTER,
    jobId: args.jobId,
    promptText: args.promptText,
    attachments: [],
    recoverOnly: false,
    recoverLastText: "",
    strictGuard: true,
    expectedPath: args.expectedPath,
    sessionGen: args.sessionGen,
    baselineMessageIdsOverride: null,
    confirmedNewThreadPath: args.confirmedNewThreadPath ?? "",
    priorRow: { id: args.priorRowId ?? "", role: args.priorRowRole ?? "" },
    requiredBaselineIds: args.requiredBaselineIds ?? [],
  };
  return sendTemplate.replace("__PAYLOAD__", JSON.stringify(payload));
}

function renderReconcileJs(args: {
  jobId: string;
  expectedPath: string;
  sessionGen: number;
  promptText: string;
  baselineMessageIds: string[];
  startedEmptyThread: boolean;
  sameDocumentSource: boolean;
}): string {
  return reconcileTemplate.replace("__PAYLOAD__", JSON.stringify(args));
}

function renderPollJs(args: { jobId: string; boundThreadUrl: string }): string {
  const payload = {
    adapter: DEFAULT_ADAPTER,
    jobId: args.jobId,
    memberAlias: "Muse A",
    boundThreadUrl: args.boundThreadUrl,
    expectedNewThread: false,
  };
  return pollTemplate.replace("__PAYLOAD__", JSON.stringify(payload));
}

function renderTargetedStopJs(args: {
  jobId: string;
  expectedPath: string;
  sessionGen: number;
  experimentalAction: "none" | "current_turn" | "abort_stream";
}): string {
  return stopBody
    .replace("\\(aJson)", JSON.stringify(DEFAULT_ADAPTER))
    .replace("\\(jobIdsJson)", JSON.stringify([args.jobId]))
    .replace("\\(expectedPathJson)", JSON.stringify(args.expectedPath))
    .replace("\\(sessionGen)", String(args.sessionGen))
    .replace("\\(actionJson)", JSON.stringify(args.experimentalAction))
    .replace('\\(cancelPendingGroupJobs ? "true" : "false")', "true")
    .replace('\\(clickStopButton ? "true" : "false")', "false")
    .replaceAll("\\\\", "\\");
}

function matchSimpleSelector(el: any, rawSel: string): boolean {
  const s = rawSel.trim();
  if (!s) return false;
  if (s === "*") return true;
  if (s === ".prose") return String(el.className || "").split(/\s+/).includes("prose");
  if (s === "#prompt-textarea") return el.id === "prompt-textarea";
  if (s === 'button[data-testid="send-button"]') {
    return el.tagName === "BUTTON" && el.getAttribute("data-testid") === "send-button";
  }
  if (s === 'input[type="password"]') return el.tagName === "INPUT" && el.getAttribute("type") === "password";
  if (s === 'input[type="email"]') return el.tagName === "INPUT" && el.getAttribute("type") === "email";
  if (s === 'input[type="file"]') return el.tagName === "INPUT" && el.getAttribute("type") === "file";
  if (s === 'a[href]') return el.tagName === "A" && el.getAttribute("href") !== null;
  if (s === "[data-message-id][data-message-role]") {
    return el.getAttribute("data-message-id") !== null && el.getAttribute("data-message-role") !== null;
  }
  if (s.startsWith("[") && s.endsWith("]")) {
    const inner = s.slice(1, -1).trim();
    const eqIdx = inner.indexOf("=");
    if (eqIdx < 0) return el.getAttribute(inner) !== null;
    const attr = inner.slice(0, eqIdx).replace(/\*$/, "").trim();
    const isSub = inner[eqIdx - 1] === "*";
    const rawVal = inner
      .slice(eqIdx + 1)
      .replace(/\s+i$/i, "")
      .trim()
      .replace(/^["']|["']$/g, "");
    const got = el.getAttribute(attr);
    if (got === null) return false;
    return isSub ? got.toLowerCase().includes(rawVal.toLowerCase()) : got.toLowerCase() === rawVal.toLowerCase();
  }
  if (/^[a-z0-9]+$/i.test(s)) return el.tagName === s.toUpperCase();
  return false;
}

function matchesSelectorList(el: any, selectorList: string): boolean {
  return selectorList.split(",").some((part) => matchSimpleSelector(el, part));
}

function createEndToEndFlowHarness() {
  class MiniEl {
    tagName: string;
    nodeType = 1;
    id = "";
    className = "";
    attrs: Record<string, string> = {};
    children: MiniEl[] = [];
    parentElement: MiniEl | null = null;
    textValue = "";
    value?: string;
    disabled = false;
    readOnly = false;
    isConnected = true;
    rect = { left: 20, top: 20, right: 760, bottom: 80, width: 740, height: 60 };
    private listeners: Array<{ type: string; fn: (ev: any) => void; capture: boolean; once: boolean }> = [];
    onNativeClick?: () => void;

    constructor(tagName: string, attrs: Record<string, string> = {}, rect?: Partial<MiniEl["rect"]>) {
      this.tagName = tagName.toUpperCase();
      this.attrs = { ...attrs };
      if (attrs.id) this.id = attrs.id;
      if (attrs.class) this.className = attrs.class;
      if (rect) this.rect = { ...this.rect, ...rect };
    }

    appendChild(child: MiniEl): MiniEl {
      child.parentElement = this;
      this.children.push(child);
      return child;
    }

    removeChild(child: MiniEl): void {
      const idx = this.children.indexOf(child);
      if (idx >= 0) {
        this.children.splice(idx, 1);
        child.parentElement = null;
        child.isConnected = false;
      }
    }

    get innerText(): string {
      if (this.children.length === 0) return this.textValue;
      return this.children.map((c) => c.innerText).filter(Boolean).join("\n");
    }

    set innerText(v: string) {
      this.textValue = v;
      this.children = [];
    }

    get textContent(): string {
      return this.innerText;
    }

    set textContent(v: string) {
      this.innerText = v;
    }

    getBoundingClientRect() {
      return this.rect;
    }

    checkVisibility() {
      return this.isConnected && this.rect.width > 0 && this.rect.height > 0;
    }

    getAttribute(k: string): string | null {
      if (k === "id" && this.id) return this.id;
      if (k === "class" && this.className) return this.className;
      return this.attrs[k] ?? null;
    }

    setAttribute(k: string, v: string): void {
      this.attrs[k] = v;
      if (k === "id") this.id = v;
      if (k === "class") this.className = v;
    }

    matches(sel: string): boolean {
      return matchesSelectorList(this, sel);
    }

    closest(sel: string): MiniEl | null {
      let cur: MiniEl | null = this;
      while (cur) {
        if (matchesSelectorList(cur, sel)) return cur;
        cur = cur.parentElement;
      }
      return null;
    }

    contains(other: MiniEl | null): boolean {
      let cur = other;
      while (cur) {
        if (cur === this) return true;
        cur = cur.parentElement;
      }
      return false;
    }

    querySelectorAll(sel: string): MiniEl[] {
      const out: MiniEl[] = [];
      const walk = (node: MiniEl) => {
        for (const c of node.children) {
          if (matchesSelectorList(c, sel)) out.push(c);
          walk(c);
        }
      };
      walk(this);
      return out;
    }

    querySelector(sel: string): MiniEl | null {
      return this.querySelectorAll(sel)[0] ?? null;
    }

    compareDocumentPosition(other: MiniEl): number {
      if (this === other) return 0;
      const all = body.querySelectorAll("*");
      return all.indexOf(this) < all.indexOf(other) ? 4 : 2;
    }

    focus() {}

    addEventListener(type: string, fn: (ev: any) => void, opts?: boolean | { capture?: boolean; once?: boolean }) {
      const capture = typeof opts === "boolean" ? opts : Boolean(opts?.capture);
      const once = typeof opts === "object" && opts !== null ? Boolean(opts.once) : false;
      this.listeners.push({ type, fn, capture, once });
    }

    removeEventListener(type: string, fn: (ev: any) => void, opts?: boolean | { capture?: boolean; once?: boolean }) {
      const capture = typeof opts === "boolean" ? opts : Boolean(opts?.capture);
      const idx = this.listeners.findIndex((l) => l.type === type && l.fn === fn && l.capture === capture);
      if (idx >= 0) this.listeners.splice(idx, 1);
    }

    dispatchEvent() {
      return true;
    }

    click() {
      if (this.disabled) return;
      let immediateStopped = false;
      let propagationStopped = false;
      const ev = {
        type: "click",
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
      for (const entry of [...this.listeners]) {
        if (entry.type !== "click" || !entry.capture) continue;
        if (entry.once) {
          const i = this.listeners.indexOf(entry);
          if (i >= 0) this.listeners.splice(i, 1);
        }
        entry.fn.call(this, ev);
        if (immediateStopped) break;
      }
      if (propagationStopped || this.disabled) return;
      this.onNativeClick?.();
      for (const entry of [...this.listeners]) {
        if (entry.type !== "click" || entry.capture) continue;
        if (entry.once) {
          const i = this.listeners.indexOf(entry);
          if (i >= 0) this.listeners.splice(i, 1);
        }
        entry.fn.call(this, ev);
        if (immediateStopped) break;
      }
    }
  }

  const body = new MiniEl("BODY", {}, { left: 0, top: 0, right: 900, bottom: 800, width: 900, height: 800 });
  const main = body.appendChild(
    new MiniEl("MAIN", { role: "main" }, { left: 0, top: 0, right: 860, bottom: 760, width: 860, height: 760 })
  );
  const feed = main.appendChild(
    new MiniEl("DIV", { "data-testid": "message-list" }, { left: 0, top: 0, right: 860, bottom: 640, width: 860, height: 640 })
  );
  const form = main.appendChild(
    new MiniEl("FORM", {}, { left: 0, top: 650, right: 860, bottom: 740, width: 860, height: 90 })
  );
  const composer = form.appendChild(
    new MiniEl("TEXTAREA", { id: "prompt-textarea", placeholder: "Message Muse" }, { left: 20, top: 660, right: 760, bottom: 720, width: 740, height: 60 })
  );
  composer.value = "";
  const sendBtn = form.appendChild(
    new MiniEl("BUTTON", { "data-testid": "send-button", "aria-label": "Send", type: "submit" }, { left: 770, top: 670, right: 820, bottom: 710, width: 50, height: 40 })
  );

  const submittedPrompts: string[] = [];
  sendBtn.onNativeClick = () => {
    submittedPrompts.push(composer.value ?? "");
    composer.value = "";
  };

  function mountUserRow(id: string, text: string): MiniEl {
    const r = feed.appendChild(new MiniEl("ARTICLE", { "data-message-id": id, "data-message-role": "user" }));
    const p = r.appendChild(new MiniEl("P"));
    p.textValue = text;
    return r;
  }

  function mountAssistantRow(id: string, text: string, withStopButton = false): { rowEl: MiniEl; stopClicks: () => number; removeStopButton: () => void } {
    const r = feed.appendChild(new MiniEl("ARTICLE", { "data-message-id": id, "data-message-role": "assistant" }));
    const prose = r.appendChild(new MiniEl("DIV", { class: "prose" }));
    prose.textValue = text;
    let stopCount = 0;
    let stopBtn: MiniEl | null = null;
    if (withStopButton) {
      stopBtn = r.appendChild(
        new MiniEl("BUTTON", { "aria-label": "Stop generating" }, { left: 680, top: 30, right: 720, bottom: 62, width: 40, height: 32 })
      );
      stopBtn.onNativeClick = () => {
        stopCount++;
      };
    }
    return {
      rowEl: r,
      stopClicks: () => stopCount,
      removeStopButton: () => {
        if (stopBtn) r.removeChild(stopBtn);
      },
    };
  }

  // Initial history [hq, ha]
  mountUserRow("hq", "历史问题");
  mountAssistantRow("ha", "历史回答");

  const document = {
    body,
    documentElement: { clientHeight: 800 },
    querySelector: (sel: string) => body.querySelector(sel),
    querySelectorAll: (sel: string) => body.querySelectorAll(sel),
    createTreeWalker: (rootNode: MiniEl) => {
      const leaves: Array<{ nodeValue: string; parentElement: MiniEl }> = [];
      const collect = (n: MiniEl) => {
        if (n.children.length === 0 && n.textValue) {
          leaves.push({ nodeValue: n.textValue, parentElement: n });
        }
        for (const c of n.children) collect(c);
      };
      collect(rootNode);
      let idx = -1;
      return {
        nextNode() {
          idx++;
          return idx < leaves.length ? leaves[idx] : null;
        },
      };
    },
    createRange: () => ({ selectNodeContents() {} }),
    execCommand: () => false,
  };

  const location = {
    protocol: "https:",
    hostname: "muse.ai",
    pathname: "/thread/side_private",
    origin: "https://muse.ai",
    href: "https://muse.ai/thread/side_private",
  };

  const pendingTimers: Array<() => void> = [];
  const streamCalls: Array<{ url: string; body: string; signal?: AbortSignal }> = [];
  let docRevision = 1;

  const baseFetch = (input: string, init?: RequestInit) => {
    streamCalls.push({
      url: input,
      body: String(init?.body ?? ""),
      signal: init?.signal ?? undefined,
    });
    return new Promise(() => {});
  };

  const window: Record<string, any> = {
    innerHeight: 800,
    fetch: baseFetch,
    __museGroupSession: { epoch: 1, blocked: false },
    __museInvalidatedThroughGen: 0,
    getSelection: () => null,
  };
  window.top = window;

  function makeVmGlobals() {
    class FakeEvent {
      type: string;
      constructor(type: string, init?: Record<string, any>) {
        this.type = type;
        if (init) Object.assign(this, init);
      }
    }
    return {
      window,
      document,
      location,
      URL,
      AbortController,
      getComputedStyle: () => ({ display: "block", visibility: "visible", opacity: "1" }),
      HTMLTextAreaElement: { prototype: {} },
      HTMLInputElement: { prototype: {} },
      Event: FakeEvent,
      InputEvent: FakeEvent,
      PointerEvent: FakeEvent,
      MouseEvent: FakeEvent,
      KeyboardEvent: FakeEvent,
      setTimeout: (fn: () => void) => {
        pendingTimers.push(fn);
        return pendingTimers.length;
      },
      clearTimeout: () => {},
    };
  }

  vm.runInNewContext(streamTrackerInitScript, makeVmGlobals());

  function startStream(userMessageId?: string, prompt = "同一句话") {
    const payload: Record<string, any> = {
      thread_id: "side_private",
      prompt,
      messages: [
        { id: "hq", role: "user", content: "历史问题" },
        { id: "ha", role: "assistant", content: "历史回答" },
        userMessageId ? { id: userMessageId, role: "user", content: prompt } : { role: "user", content: prompt },
      ],
    };
    if (userMessageId) payload.user_message_id = userMessageId;
    void window.fetch("/api/chat", { method: "POST", body: JSON.stringify(payload) });
    return streamCalls[streamCalls.length - 1];
  }

  async function flushMicrotasksAndTimers() {
    await new Promise((r) => setImmediate(r));
    while (pendingTimers.length > 0) {
      const fn = pendingTimers.shift()!;
      fn();
    }
  }

  function simulatePageReload() {
    docRevision++;
    delete window.__museGroupJobs;
    delete window.__museCancelGroupJobs;
    delete window.__museGroupStreams;
    window.fetch = baseFetch;
    window.__museGroupSession = { epoch: docRevision, blocked: false };
    vm.runInNewContext(streamTrackerInitScript, makeVmGlobals());
  }

  // Exact mirror of Swift GroupSession.PendingTurnLedger + AppController pre-send / poll / stop wiring
  let pendingRecord: {
    jobId: string;
    promptText: string;
    expectedPath: string;
    baselineMessageIds: string[];
    startedEmptyThread: boolean;
    sendDocRevision: number;
  } | null = null;
  let confirmedBoundary: { requiredUserId: string; tailRowId: string; tailRowRole: string } | null = null;
  let activeJobId: string | null = null;
  let nextJobSeq = 1;
  const displayedAnswers: string[] = [];
  const persistedAnswers: string[] = [];

  async function attemptSend(promptText: string): Promise<{ sent: boolean; jobId?: string; blockedReason?: string }> {
    const expectedPath = "/thread/side_private";
    if (pendingRecord) {
      const sameDoc = pendingRecord.sendDocRevision === docRevision;
      const recRaw = vm.runInNewContext(
        renderReconcileJs({
          jobId: pendingRecord.jobId,
          expectedPath,
          sessionGen: 1,
          promptText: pendingRecord.promptText,
          baselineMessageIds: pendingRecord.baselineMessageIds,
          startedEmptyThread: pendingRecord.startedEmptyThread,
          sameDocumentSource: sameDoc,
        }),
        makeVmGlobals()
      );
      const recObj = JSON.parse(recRaw);
      if (recObj.status === "revoked_before_submit" && sameDoc) {
        pendingRecord = null;
      } else if (
        recObj.status === "confirmed_in_dom" &&
        recObj.confirmedUserId &&
        !pendingRecord.baselineMessageIds.includes(recObj.confirmedUserId)
      ) {
        const tailValid = recObj.tailRowId && !pendingRecord.baselineMessageIds.includes(recObj.tailRowId);
        confirmedBoundary = {
          requiredUserId: recObj.confirmedUserId,
          tailRowId: tailValid ? recObj.tailRowId : recObj.confirmedUserId,
          tailRowRole: tailValid && recObj.tailRowRole ? recObj.tailRowRole : "user",
        };
        pendingRecord = null;
      } else {
        return { sent: false, blockedReason: "pending_turn_unsettled" };
      }
    }

    const jobId = `job_${nextJobSeq++}`;
    const requiredBaselineIds = confirmedBoundary
      ? Array.from(new Set([confirmedBoundary.requiredUserId, confirmedBoundary.tailRowId].filter(Boolean)))
      : [];
    const priorRowId = confirmedBoundary?.tailRowId ?? "";
    const priorRowRole = confirmedBoundary?.tailRowRole ?? "";

    activeJobId = jobId;
    pendingRecord = {
      jobId,
      promptText,
      expectedPath,
      baselineMessageIds: requiredBaselineIds,
      startedEmptyThread: false,
      sendDocRevision: docRevision,
    };

    const sendRaw = vm.runInNewContext(
      renderSendJs({
        jobId,
        promptText,
        expectedPath,
        sessionGen: 1,
        priorRowId,
        priorRowRole,
        requiredBaselineIds,
      }),
      makeVmGlobals()
    );
    const sendObj = JSON.parse(sendRaw);
    await new Promise((r) => setImmediate(r)); // queue trySubmit timer without firing it yet
    if (!sendObj.ok) {
      pendingRecord = null;
      activeJobId = null;
      return { sent: false, blockedReason: sendObj.status };
    }
    pendingRecord.baselineMessageIds = sendObj.baselineMessageIds ?? [];
    return { sent: true, jobId };
  }

  function pollActiveJob(): { state: string; text: string } | null {
    if (!activeJobId) return null;
    const raw = vm.runInNewContext(
      renderPollJs({ jobId: activeJobId, boundThreadUrl: "https://muse.ai/thread/side_private" }),
      makeVmGlobals()
    );
    const pObj = JSON.parse(raw);
    const diag = pObj.diag ?? {};
    if (diag.urlMatch !== false && diag.pinnedRowId) {
      if (pendingRecord && pendingRecord.jobId === activeJobId && !pendingRecord.baselineMessageIds.includes(diag.pinnedRowId)) {
        pendingRecord = null;
      }
      confirmedBoundary = {
        requiredUserId: diag.pinnedRowId,
        tailRowId: diag.tailRowId || diag.pinnedRowId,
        tailRowRole: diag.tailRowRole || "user",
      };
    }
    const txt = String(pObj.text || "").trim();
    if (txt && !pObj.transient) displayedAnswers.push(txt);
    if (pObj.state === "done" && txt) persistedAnswers.push(txt);
    return { state: pObj.state, text: txt };
  }

  function stopLocalOnlyForRetry() {
    if (!activeJobId) return;
    const jobId = activeJobId;
    activeJobId = null;
    vm.runInNewContext(
      renderTargetedStopJs({
        jobId,
        expectedPath: "/thread/side_private",
        sessionGen: 1,
        experimentalAction: "none",
      }),
      makeVmGlobals()
    );
  }

  function triggerExplicitStop(mode: "current_turn" | "abort_stream") {
    if (!activeJobId) {
      // Unsettled / blocked turn has no activeGroupJobByMsg entry -> 0 page stop actions!
      return { clicked: false, abortedStreams: 0, skippedNoActiveJob: true };
    }
    const jobId = activeJobId;
    activeJobId = null;
    return JSON.parse(
      vm.runInNewContext(
        renderTargetedStopJs({
          jobId,
          expectedPath: "/thread/side_private",
          sessionGen: 1,
          experimentalAction: mode,
        }),
        makeVmGlobals()
      )
    );
  }

  return {
    composer,
    submittedPrompts,
    displayedAnswers,
    persistedAnswers,
    mountUserRow,
    mountAssistantRow,
    startStream,
    flushMicrotasksAndTimers,
    simulatePageReload,
    attemptSend,
    pollActiveJob,
    stopLocalOnlyForRetry,
    triggerExplicitStop,
  };
}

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
