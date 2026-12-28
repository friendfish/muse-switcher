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

function row(id: string, role: string) {
  const attrs: Record<string, string> = { "data-message-id": id, "data-message-role": role };
  return { getAttribute: (key: string) => attrs[key] ?? null };
}

type ButtonOverrides = {
  disabled?: boolean;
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
    const btn: Record<string, any> = {
      disabled: overrides.disabled ?? false,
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
      dispatchEvent() {
        return true;
      },
      click() {
        clicks++;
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
});
