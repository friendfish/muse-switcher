import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import vm from "node:vm";

// Behavior tests for the PoC strict send guard (friendfish/muse-switcher#1
// review): extract the actual send/stop JS templates from MuseScripts.swift
// and run them against a fake DOM with manual timers, reproducing the
// delayed-submit event sequences from the review.

const swift = fs.readFileSync(
  path.resolve(__dirname, "../../macos/Sources/MuseScripts.swift"),
  "utf8"
);

function extractSendJs(): string {
  const start = swift.indexOf("static func buildGroupSendJs");
  assert.ok(start >= 0, "buildGroupSendJs present");
  const open = swift.indexOf('return #"""', start);
  const close = swift.indexOf('"""#.replacingOccurrences', open);
  assert.ok(open >= 0 && close > open, "send JS template found");
  return swift.slice(open + 'return #"""'.length, close);
}

function extractStopJs(
  cancelPending: boolean,
  opts: {
    cancelJobIds?: string[];
    expectedPath?: string;
    sessionGen?: number;
    clickStopButton?: boolean;
    experimentalAction?: string;
  } = {}
): string {
  const start = swift.indexOf("static func buildStopGroupWebViewJs");
  assert.ok(start >= 0, "buildStopGroupWebViewJs present");
  const open = swift.indexOf('return """', start);
  const close = swift.indexOf('"""', open + 'return """'.length);
  assert.ok(open >= 0 && close > open, "stop JS template found");
  return swift
    .slice(open + 'return """'.length, close)
    .replace("\\(aJson)", JSON.stringify(adapter))
    .replace(
      '\\(cancelPendingGroupJobs ? "true" : "false")',
      cancelPending ? "true" : "false"
    )
    .replace("\\(jobIdsJson)", JSON.stringify(opts.cancelJobIds ?? []))
    .replace("\\(expectedPathJson)", JSON.stringify(opts.expectedPath ?? ""))
    .replace("\\(sessionGen)", String(opts.sessionGen ?? -1))
    .replace("\\(actionJson)", JSON.stringify(opts.experimentalAction ?? "none"))
    .replace(
      '\\(clickStopButton ? "true" : "false")',
      opts.clickStopButton === false ? "false" : "true"
    );
}

const adapter = {
  composerSelectors: ["#composer"],
  sendButtonSelectors: ["#send"],
  stopButtonSelectors: ["#stop"],
  assistantMessageSelectors: [],
  messageListSelectors: [],
  preferEnterSubmit: false,
  threadUrlPatterns: [],
};

class FakeEvent {
  type: string;
  constructor(type: string, _opts?: unknown) {
    this.type = type;
  }
}

function makeEl(tag: string, rect: { width: number; height: number; bottom?: number }) {
  const el: any = {
    tagName: tag.toUpperCase(),
    nodeType: 1,
    isConnected: true,
    disabled: false,
    readOnly: false,
    value: "",
    innerText: "",
    textContent: "",
    children: [],
    parentElement: null,
    attrs: {} as Record<string, string>,
    events: [] as string[],
    clicks: 0,
    getAttribute(name: string) {
      return this.attrs[name] ?? null;
    },
    getBoundingClientRect() {
      return {
        width: rect.width,
        height: rect.height,
        left: 0,
        right: rect.width,
        top: (rect.bottom ?? rect.height) - rect.height,
        bottom: rect.bottom ?? rect.height,
      };
    },
    closest(sel: string) {
      let cur: any = this;
      while (cur) {
        if (sel === "form" && cur.tagName === "FORM") return cur;
        cur = cur.parentElement;
      }
      return null;
    },
    contains(other: any) {
      let cur: any = other;
      while (cur) {
        if (cur === this) return true;
        cur = cur.parentElement;
      }
      return false;
    },
    querySelector() {
      return null;
    },
    querySelectorAll() {
      return [];
    },
    dispatchEvent(ev: any) {
      this.events.push(ev.type);
      return true;
    },
    focus() {},
    click() {
      this.clicks++;
    },
  };
  return el;
}

function makeWorld() {
  const composer = makeEl("textarea", { width: 400, height: 40, bottom: 700 });
  const sendBtn = makeEl("button", { width: 32, height: 32, bottom: 700 });
  sendBtn.attrs["aria-label"] = "Send";
  const stopBtn = makeEl("button", { width: 32, height: 32, bottom: 700 });
  stopBtn.attrs["aria-label"] = "Stop";
  const form = makeEl("form", { width: 600, height: 100, bottom: 720 });
  const column = makeEl("main", { width: 600, height: 800, bottom: 800 });
  const body = makeEl("body", { width: 1000, height: 800, bottom: 800 });
  composer.parentElement = form;
  sendBtn.parentElement = form;
  stopBtn.parentElement = form;
  form.parentElement = column;
  column.parentElement = body;
  form.querySelectorAll = (sel: string) => {
    if (sel === "#send") return [sendBtn];
    if (sel === "#stop") return [stopBtn];
    if (sel.includes("button")) return [sendBtn, stopBtn];
    return [];
  };
  const historyRow = makeEl("div", { width: 600, height: 40 });
  historyRow.attrs["data-message-id"] = "hist1";
  historyRow.attrs["data-message-role"] = "assistant";
  column.querySelectorAll = (sel: string) => sel.includes("data-message-id") ? [historyRow] : [];

  let pageText = "";
  const timers: Array<{ at: number; fn: () => void }> = [];
  let now = 0;
  const location = { hostname: "muse.ai", pathname: "/thread/side", href: "https://muse.ai/thread/side" };

  const document: any = {
    body,
    documentElement: body,
    querySelectorAll(sel: string) {
      if (sel === "#composer") return [composer];
      if (sel === "#send") return [sendBtn];
      if (sel === "#stop") return [stopBtn];
      if (sel.includes("textarea")) return [composer];
      if (sel.includes("button")) return [sendBtn, stopBtn];
      return [];
    },
    querySelector(sel: string) {
      if (sel.includes("main")) return column;
      return null;
    },
    createTreeWalker() {
      let yielded = false;
      return {
        nextNode: () => {
          if (yielded || !pageText) return null;
          yielded = true;
          return { nodeValue: pageText, parentElement: column };
        },
      };
    },
    createElement() {
      return makeEl("div", { width: 10, height: 10 });
    },
    execCommand() {
      return true;
    },
  };

  class FakeDataTransfer {
    files: unknown[] = [];
    items = {
      add: (f: unknown) => {
        this.files.push(f);
      },
    };
  }
  class FakeFile {
    constructor(public parts: unknown[], public name: string, public opts: unknown) {}
  }
  class HTMLTextAreaElement {}
  class HTMLInputElement {}

  const sandbox: any = {
    console,
    document,
    location,
    innerHeight: 800,
    setTimeout: (fn: () => void, ms: number) => {
      timers.push({ at: now + ms, fn });
      return timers.length;
    },
    clearTimeout: () => {},
    getComputedStyle: () => ({ display: "block", visibility: "visible", opacity: "1" }),
    getSelection: () => null,
    Event: FakeEvent,
    InputEvent: FakeEvent,
    KeyboardEvent: FakeEvent,
    PointerEvent: FakeEvent,
    MouseEvent: FakeEvent,
    ClipboardEvent: FakeEvent,
    DataTransfer: FakeDataTransfer,
    File: FakeFile,
    HTMLTextAreaElement,
    HTMLInputElement,
    atob: (s: string) => Buffer.from(s, "base64").toString("binary"),
  };
  sandbox.window = sandbox;
  vm.createContext(sandbox);

  const advance = (ms: number) => {
    const target = now + ms;
    for (;;) {
      timers.sort((a, b) => a.at - b.at);
      const next = timers[0];
      if (!next || next.at > target) break;
      timers.shift();
      now = next.at;
      next.fn();
    }
    now = target;
  };

  const runSend = (overrides: Record<string, unknown> = {}) => {
    const payload = {
      adapter,
      jobId: "job_test1",
      promptText: "hello prompt text for test",
      attachments: [],
      recoverOnly: false,
      recoverLastText: "",
      strictGuard: true,
      expectedPath: "/thread/side",
      sessionGen: 0,
      ...overrides,
    };
    const code = extractSendJs().replace("__PAYLOAD__", JSON.stringify(payload));
    return JSON.parse(vm.runInContext(code, sandbox) as string);
  };

  const runStop = (
    cancelPending = true,
    opts: { cancelJobIds?: string[]; expectedPath?: string; sessionGen?: number; clickStopButton?: boolean } = {}
  ) => JSON.parse(vm.runInContext(extractStopJs(cancelPending, opts), sandbox) as string);

  const flush = async () => {
    await Promise.resolve();
    await Promise.resolve();
  };

  return {
    sandbox, composer, sendBtn, stopBtn, location, advance, runSend, runStop, flush,
    setPageText: (t: string) => { pageText = t; },
  };
}

const attachment = [
  { dataUrl: "data:image/png;base64,aGVsbG8=", mimeType: "image/png", name: "a.png" },
];

describe("PoC poll new-turn gate (retry attribution)", () => {
  const poll = swift.slice(swift.indexOf("static func buildGroupPollJs"));
  it("same-path URL alone never allows sampling in strict mode", () => {
    assert.ok(poll.includes("const urlOnlyOk = urlMatch === true && !job.strictGuard;"));
  });
  function row(id: string, role: string, text: string) {
    return { id, text,
      getAttribute: (key: string) => key === "data-message-id" ? id : role,
      querySelectorAll: (selector: string) => selector === "p" ? [{ text }] : [] };
  }
  type Row = ReturnType<typeof row>;
  function selected(rows: Row[], base: string[], oldTail?: Row, verifiedUserId = "u1", existingJob?: Record<string, unknown>) {
    const start = poll.indexOf("const messageRows = [];");
    const end = poll.indexOf("const strictNewTurn =", start);
    assert.ok(start >= 0 && end > start, "poll turn resolver found");
    const job = existingJob ?? { strictGuard: true, baselineMessageIds: base, baselineTailEl: oldTail };
    return vm.runInNewContext(poll.slice(start, end) + "\nnewUserRow?.id ?? null", {
      job,
      verifiedUserId,
      searchRoot: { querySelectorAll: () => rows },
      getNodeText: (el: { text: string }) => el.text,
      normWs: (x: string) => x.trim().replace(/\s+/g, " "),
      promptNormWs: "Swift",
      isBaselineNode: (el: Row) => el === oldTail,
    }, { timeout: 500 });
  }
  it("does not reinterpret a renamed old user as a retry", () => {
    const old = row("u1", "user", "Swift");
    const late = row("a1", "assistant", "first response");
    assert.equal(selected([old, late], ["temp"], old, "u1"), null);
    assert.equal(selected([old, late], ["temp"], undefined, "u2"), null);
    assert.equal(selected([old, late, row("u2", "user", "Swift")], ["temp"], old, "u2"), "u2");
  });
  it("keeps the verified user and rejects a different prompt or missing current-frame verifiedUserId", () => {
    const first = row("u1", "user", "Swift");
    const other = row("u2", "user", "Swift More details please.");
    assert.equal(selected([first, other], [], undefined, "u1"), "u1");
    assert.equal(selected([other], [], undefined, "u2"), null);
    assert.equal(selected([first, other], ["u1"], undefined, "u1"), null);
    assert.equal(selected([row("a1", "assistant", "Swift")], [], undefined, "a1"), null);
    // Strict PoC poll never falls back to same-text selection or cached pinnedUserId without current-frame verifiedUserId:
    assert.equal(selected([first], [], undefined, ""), null);
    const cachedJob = { strictGuard: true, baselineMessageIds: [] as string[], pinnedUserId: "u1", verifiedUserId: "u1" };
    assert.equal(selected([first], [], undefined, "", cachedJob), null);
  });
  it("assistant quoting the prompt is excluded from anchor search", () => {
    assert.ok(poll.includes("if (job.strictGuard && isAssistantNode(el)) continue;"));
  });
  it("needle/head counts alone do not open strict sampling", () => {
    assert.ok(!poll.includes("job.strictGuard ? hasNewUserTurn"));
    assert.ok(!poll.includes("job.strictGuard ? confirmedNewTurn"));
  });
});

describe("strict send history gate", () => {
  for (const scenario of ["loading", "created", "unknown"]) {
    it("strict send " + scenario, async () => {
      const w = makeWorld();
      const article = makeEl("article", { width: 450, height: 40 });
      article.innerText = "正在加载历史消息，请稍候";
      w.sandbox.document.querySelector("main").querySelectorAll = (sel: string) =>
        scenario === "loading" && sel.includes("article") ? [article] : [];
      const res = w.runSend(scenario === "created" ? { confirmedNewThreadPath: "/thread/side" } : {});
      await w.flush();
      w.advance(1500);
      assert.equal(w.sendBtn.clicks, scenario === "created" ? 1 : 0);
      if (scenario !== "created") assert.equal(res.status, "retry_soon");
    });
  }
  it("rejects probe-vs-send expectedBaselineRows mismatch with zero input and zero submit", async () => {
    const w = makeWorld();
    const mkRow = (id: string, role: string) => {
      const r = makeEl("div", { width: 450, height: 40 });
      r.attrs["data-message-id"] = id;
      r.attrs["data-message-role"] = role;
      return r;
    };
    const domRows = [mkRow("u1", "user"), mkRow("a1", "assistant")];
    w.sandbox.document.querySelector("main").querySelectorAll = (sel: string) =>
      sel.includes("data-message-id") ? domRows : [];
    const mismatchRes = w.runSend({
      expectedBaselineRows: [
        { id: "u1", role: "user" },
        { id: "a1", role: "assistant" },
        { id: "a2", role: "assistant" },
      ],
    });
    await w.flush();
    w.advance(1500);
    assert.equal(mismatchRes.ok, false);
    assert.equal(mismatchRes.status, "retry_soon");
    assert.equal(w.composer.value, "");
    assert.equal(w.sendBtn.clicks, 0);
  });
  it("cross-frame boundary and pinned identity", () => {
    const poll = swift.slice(swift.indexOf("static func buildGroupPollJs"));
    const pick = poll.slice(poll.indexOf("const messageRows = [];"), poll.indexOf("const strictNewTurn ="));
    const take = poll.slice(poll.indexOf("if (candidateAllowed && job.strictGuard && newUserRow)"),
      poll.indexOf("} else if (candidateAllowed)")) + "}";
    const run = new vm.Script(pick + "\nlet candidateText = '';\n" + take + "\n[newUserRow?.id, candidateText]");
    const row = (id: any, role: string, text: string) => ({ id, role, text, querySelectorAll: () => [],
      getAttribute: (k: string) => k === "data-message-id" ? id : role, querySelector() { return this; } });
    const h = row("h", "assistant", "old"), u = row("u", "user", "Swift"), a = row("a", "assistant", "FIRST");
    const v = row("v", "user", "Swift"), b = row("b", "assistant", "OTHER"), gap = row(null, "user", "different");
    const check = (frames: any[][]) => {
      const job: any = { strictGuard: true, baselineMessageIds: ["h"] };
      for (const rows of frames) {
        const [id, text] = run.runInNewContext({ job, window: {}, currentThreadId: "t", candidateAllowed: true,
          verifiedUserId: "u",
          promptNormWs: "Swift", getNodeText: (e: any) => e.text, normWs: (t: string) => t, cleanChrome: (t: string) => t,
          isBaselineNode: (e: any) => e === h,
          searchRoot: { querySelectorAll: (sel: string) => rows.filter((e: any) => e.id || sel.includes("data-message-role")) } });
        assert.notEqual(id, "v");
        assert.ok(!String(text).includes("OTHER"), String(text));
        if (rows.includes(a)) assert.equal(text, "FIRST");
      }
    };
    check([[h, u, a, gap, b]]);
    check([[h, u, gap, b]]);
    check([[h, u, a], [h, u, a, v, b], [h, v, b]]);
    const collision = row("u", "user", "different");
    check([[h, u], [h, u, collision, b], [h, u, v, b]]);
    const prior = row("h", "assistant", "OTHER-OLD");
    check([[prior, u], [u, prior], [prior, u]]);
  });
});

describe("confirmed tail cross-frame", () => {
  it("next question and reorder do not overwrite tail", () => {
    const poll = swift.slice(swift.indexOf("static func buildGroupPollJs"));
    const pick = poll.slice(poll.indexOf("const messageRows = [];"), poll.indexOf("if (job.strictGuard) userTurnBox"));
    const tail = poll.slice(poll.indexOf("try { if (urlMatch !== false"), poll.indexOf("const cleanupJob"));
    const run = new vm.Script(pick + "\n" + tail + "\n[diagState.tailRowId, diagState.tailRowRole]");
    const row = (id: string, role: string, text: string) => ({ id, role, text, querySelectorAll: () => [],
      getAttribute: (k: string) => k === "data-message-id" ? id : role, querySelector() { return this; } });
    type Row = ReturnType<typeof row>;
    const notice = row("notice", "assistant", "old"), u = row("u1", "user", "Swift");
    const a = row("a1", "assistant", "FIRST"), v = row("v", "user", "Swift"), other = row("other", "assistant", "OTHER");
    const collision = row("u1", "user", "different");
    const newJob = () => ({ strictGuard: true, baselineMessageIds: ["notice"] });
    function report(rows: Row[], urlMatch: boolean | null, job = newJob(), verifiedUserId = "u1") {
      const [id, role] = run.runInNewContext({ job, currentThreadId: "t", urlMatch,
        candidateAllowed: true, verifiedUserId, promptNormWs: "Swift", diagState: {},
        getNodeText: (e: Row) => e.text, normWs: (t: string) => t,
        isBaselineNode: (e: Row) => e === notice, searchRoot: { querySelectorAll: () => rows } });
      return id ? id + "/" + role : undefined;
    }

    // The first frame on the new thread can precede URL confirmation.
    assert.equal(report([notice, u, a], null), "a1/assistant");
    assert.equal(report([notice, u, a], false), undefined);

    const job = newJob();
    const frame = (rows: Row[]) => report(rows, true, job);
    function checkInvalidFrames(expected: string) {
      for (const rows of [[u, notice], [notice, u, collision, other]]) {
        // Swift keeps the previous tail when the poll reports no row.
        const reported = frame(rows);
        if (reported !== undefined) assert.equal(reported, expected);
        assert.equal(frame([notice, u]), expected);
      }
    }
    assert.equal(frame([notice, u]), "u1/user");
    assert.equal(report([notice, u, a], true, job, ""), undefined);
    assert.equal(frame([notice, u, v, other]), "u1/user");
    checkInvalidFrames("u1/user");
    assert.equal(frame([notice, u, a]), "a1/assistant");
    assert.equal(frame([notice, u]), "a1/assistant");
    assert.equal(frame([notice, u, a, v, other]), "a1/assistant");
    assert.equal(frame([notice, u, v, other]), "a1/assistant");
    checkInvalidFrames("a1/assistant");
  });
});

describe("retry requires previous confirmed tail", () => {
  for (const ready of [false, true]) {
    it("ready=" + ready, async () => {
      const w = makeWorld();
      const rows = (ready ? ["a0", "a1"] : ["a0"]).map(id => {
        const r = makeEl("div", { width: 450, height: 40 });
        r.attrs["data-message-id"] = id;
        r.attrs["data-message-role"] = "assistant";
        return r;
      });
      w.sandbox.document.querySelector("main").querySelectorAll = (sel: string) =>
        sel.includes("data-message-id") ? rows : [];
      const result = w.runSend({ priorRow: { id: "a1", role: "assistant" } });
      await w.flush();
      w.advance(1500);
      assert.equal(w.sendBtn.clicks, ready ? 1 : 0);
      if (!ready) assert.equal(result.status, "retry_soon");
    });
  }
});

describe("PoC strict group send guard", () => {
  it("submits exactly once and never falls back to Enter", async () => {
    const w = makeWorld();
    const res = w.runSend();
    assert.equal(res.ok, true);
    await w.flush();
    w.advance(100);
    assert.equal(w.sendBtn.clicks, 1);
    w.advance(1000);
    assert.equal(w.sendBtn.clicks, 1);
    assert.equal(w.composer.events.filter((e: string) => e === "keydown").length, 0);
  });

  it("stop before the delayed submit revokes it (attachment delay)", async () => {
    const w = makeWorld();
    const res = w.runSend({ attachments: attachment });
    assert.equal(res.ok, true);
    await w.flush();
    w.advance(100);
    const stop = w.runStop(true);
    assert.ok(stop.cancelledJobs >= 1, `cancelledJobs=${stop.cancelledJobs}`);
    w.advance(600);
    assert.equal(w.sendBtn.clicks, 0);
  });

  it("route change before the delayed submit blocks the click", async () => {
    const w = makeWorld();
    w.runSend({ attachments: attachment });
    await w.flush();
    w.advance(100);
    w.location.pathname = "/";
    w.advance(600);
    assert.equal(w.sendBtn.clicks, 0);
  });

  it("auth invalid blocks injection even with a usable composer", async () => {
    const w = makeWorld();
    w.sandbox.__museAuthCheck = { status: "invalid" };
    const res = w.runSend();
    assert.equal(res.ok, false);
    assert.equal(res.status, "logged_out");
    assert.equal(w.composer.value, "");
    await w.flush();
    w.advance(600);
    assert.equal(w.sendBtn.clicks, 0);
  });

  it("invalidated session generation cannot inject or submit", async () => {
    const w = makeWorld();
    w.sandbox.__museInvalidatedThroughGen = 0;
    const res = w.runSend({ sessionGen: 0 });
    assert.equal(res.ok, false);
    assert.equal(res.status, "cancelled");
    assert.equal(w.composer.value, "");
    await w.flush();
    w.advance(600);
    assert.equal(w.sendBtn.clicks, 0);
  });

  it("re-running the same job after submit never submits again", async () => {
    const w = makeWorld();
    w.runSend();
    await w.flush();
    w.advance(100);
    assert.equal(w.sendBtn.clicks, 1);
    const again = w.runSend();
    assert.equal(again.status, "already_sent");
    await w.flush();
    w.advance(600);
    assert.equal(w.sendBtn.clicks, 1);
  });

  it("strict guard blocks a non-Muse host with zero injection", async () => {
    const w = makeWorld();
    w.location.hostname = "example.com";
    const res = w.runSend();
    assert.equal(res.ok, false);
    assert.equal(res.status, "wrong_host");
    assert.equal(w.composer.value, "");
    await w.flush();
    w.advance(600);
    assert.equal(w.sendBtn.clicks, 0);
  });

  it("recover after reload rejects old Q&A sharing only the generic footer", async () => {
    const w = makeWorld();
    const footer = "（请直接回答「当前问题」，不要复述上方方括号标题）";
    w.setPageText(`上一轮问题标题\n旧的具体内容 abc\n${footer}\n旧回答`);
    const res = w.runSend({
      recoverOnly: true,
      promptText: `本轮问题标题\n本轮具体内容 xyz\n${footer}`,
    });
    assert.equal(res.ok, false);
    assert.equal(res.status, "recover_anchor_not_found");
  });

  it("recover with this round's anchor marks submitted; resend never clicks", async () => {
    const w = makeWorld();
    const footer = "（请直接回答「当前问题」，不要复述上方方括号标题）";
    const prompt = `本轮问题标题\n本轮具体内容 xyz\n${footer}`;
    w.setPageText(`${prompt}\n仍在发送中`);
    w.composer.value = prompt;
    const rec = w.runSend({ recoverOnly: true, promptText: prompt });
    assert.equal(rec.status, "already_sent");
    const again = w.runSend({ promptText: prompt });
    assert.equal(again.status, "already_sent");
    await w.flush();
    w.advance(600);
    assert.equal(w.sendBtn.clicks, 0);
  });

  it("targeted stop revokes only the listed job", async () => {
    const w = makeWorld();
    w.sandbox.__museGroupJobs = {
      job_old: { submitted: false, cancelled: false },
      job_new: { submitted: false, cancelled: false },
    };
    const stop = w.runStop(true, { cancelJobIds: ["job_old"], expectedPath: "/thread/side", sessionGen: 0 });
    assert.equal(stop.cancelledJobs, 1);
    assert.equal(w.sandbox.__museGroupJobs.job_old.cancelled, true);
    assert.equal(w.sandbox.__museGroupJobs.job_new.cancelled, false);
    assert.equal(stop.clicked, true);
  });

  it("stop on a changed route revokes the job but does not click stop", async () => {
    const w = makeWorld();
    w.sandbox.__museGroupJobs = { job_old: { submitted: false, cancelled: false } };
    w.location.pathname = "/";
    const stop = w.runStop(true, { cancelJobIds: ["job_old"], expectedPath: "/thread/side", sessionGen: 0 });
    assert.equal(stop.clicked, false);
    assert.equal(stop.blocked, "route_changed");
    assert.equal(w.stopBtn.clicks, 0);
    assert.equal(w.sandbox.__museGroupJobs.job_old.cancelled, true);
  });

  it("same thread id under /c/ matches expected /thread/ route", async () => {
    const w = makeWorld();
    w.location.pathname = "/c/side";
    const res = w.runSend({ expectedPath: "/thread/side" });
    assert.equal(res.ok, true);
    await w.flush();
    w.advance(100);
    assert.equal(w.sendBtn.clicks, 1);
  });

  it("stop clicks once on the formal thread, zero on / or another thread", async () => {
    const w = makeWorld();
    w.sandbox.__museGroupJobs = { job_f: { submitted: true, cancelled: false } };
    w.location.pathname = "/thread/formal";
    let stop = w.runStop(true, { cancelJobIds: ["job_f"], expectedPath: "/thread/formal", sessionGen: 0 });
    assert.equal(stop.clicked, true);
    assert.equal(w.stopBtn.clicks, 1);
    w.location.pathname = "/";
    stop = w.runStop(true, { cancelJobIds: ["job_f"], expectedPath: "/thread/formal", sessionGen: 0 });
    assert.equal(stop.clicked, false);
    w.location.pathname = "/thread/other";
    stop = w.runStop(true, { cancelJobIds: ["job_f"], expectedPath: "/thread/formal", sessionGen: 0 });
    assert.equal(stop.clicked, false);
    assert.equal(w.stopBtn.clicks, 1);
  });

  it("PoC fail-closed stop never clicks the page stop button (P05)", async () => {
    const w = makeWorld();
    w.sandbox.__museGroupJobs = { job_p: { submitted: false, cancelled: false } };
    w.location.pathname = "/thread/formal";
    const stop = w.runStop(true, {
      cancelJobIds: ["job_p"], expectedPath: "/thread/formal", sessionGen: 0, clickStopButton: false,
    });
    assert.equal(stop.clicked, false);
    assert.equal(stop.blocked, "remote_stop_unproven");
    assert.equal(stop.cancelledJobs, 1);
    assert.equal(w.stopBtn.clicks, 0);
    assert.equal(w.sandbox.__museGroupJobs.job_p.cancelled, true);
  });

  it("PoC fail-closed stop after submit still never clicks (P05 real scenario)", async () => {
    const w = makeWorld();
    w.sandbox.__museGroupJobs = { job_s: { submitted: true, cancelled: false } };
    w.location.pathname = "/thread/formal";
    const stop = w.runStop(true, {
      cancelJobIds: ["job_s"], expectedPath: "/thread/formal", sessionGen: 0, clickStopButton: false,
    });
    assert.equal(stop.clicked, false);
    assert.equal(stop.blocked, "remote_stop_unproven");
    assert.equal(stop.cancelledJobs, 0);
    assert.equal(w.stopBtn.clicks, 0);
  });

  it("baseline stop after submit still clicks the stop button (flag-off/relay)", async () => {
    const w = makeWorld();
    w.runSend();
    await w.flush();
    w.advance(100);
    assert.equal(w.sendBtn.clicks, 1);
    const stop = w.runStop(true);
    assert.equal(stop.clicked, true);
    assert.equal(w.stopBtn.clicks, 1);
  });
});
