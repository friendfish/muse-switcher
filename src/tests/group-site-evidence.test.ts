import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import vm from "node:vm";

const swiftSource = fs.readFileSync(
  path.resolve(__dirname, "../../macos/Sources/MuseScripts.swift"),
  "utf8"
);

const sessionInitMatch = swiftSource.match(/static let groupSessionInitJs\s*=\s*#"""([\s\S]*?)"""#/);
assert.ok(sessionInitMatch, "groupSessionInitJs present in MuseScripts.swift");
const sessionInitScript = sessionInitMatch[1];

const evidenceInitMatch = swiftSource.match(/static let groupSiteEvidenceInitJs:\s*String\s*=\s*#"""([\s\S]*?)"""#/);
assert.ok(evidenceInitMatch, "groupSiteEvidenceInitJs present in MuseScripts.swift");
const evidenceInitScript = evidenceInitMatch[1];

type BridgeMsg = Record<string, unknown>;

type FakeResponseSpec = {
  status?: number;
  headers?: Record<string, string | undefined>;
  body?: string;
  sseChunks?: string[];
};

function createPageEnv(
  fetchHandler: (url: string, init: Record<string, unknown> | undefined) => Promise<FakeResponseSpec> | FakeResponseSpec
) {
  const bridgeMessages: BridgeMsg[] = [];
  let cancelledStreamReaders = 0;

  class FakeHeaders {
    private map = new Map<string, string>();
    constructor(raw?: Record<string, string | undefined>) {
      if (raw) {
        for (const [k, v] of Object.entries(raw)) {
          if (typeof v === "string") this.map.set(k.toLowerCase(), v);
        }
      }
    }
    get(k: string): string | null {
      return this.map.get(String(k || "").toLowerCase()) ?? null;
    }
  }

  function makeResponse(spec: FakeResponseSpec) {
    const status = spec.status ?? 200;
    const headers = new FakeHeaders(spec.headers);
    const chunks = spec.sseChunks ? spec.sseChunks.slice() : null;
    const fullText = chunks ? chunks.join("") : (spec.body ?? "");

    const buildObj = () => ({
      status,
      ok: status >= 200 && status < 300,
      headers,
      body: chunks
        ? {
            getReader() {
              let idx = 0;
              const enc = new TextEncoder();
              return {
                async read() {
                  if (idx >= chunks.length) {
                    return { value: undefined, done: true };
                  }
                  const val = enc.encode(chunks[idx++]);
                  return { value: val, done: false };
                },
                async cancel() {
                  cancelledStreamReaders += 1;
                },
              };
            },
          }
        : null,
      async text() {
        return fullText;
      },
      clone() {
        return buildObj();
      },
    });
    return buildObj();
  }

  class FakeXMLHttpRequest {
    status = 0;
    responseText = "";
    private method = "GET";
    private url = "";
    private reqHeaders: Record<string, string> = {};
    private respHeaders: Record<string, string | undefined> = {};
    private listeners: Array<() => void> = [];

    open(method: string, url: string) {
      this.method = method;
      this.url = url;
    }
    setRequestHeader(name: string, value: string) {
      this.reqHeaders[name] = value;
    }
    getResponseHeader(name: string): string | null {
      const want = name.toLowerCase();
      for (const [k, v] of Object.entries(this.respHeaders)) {
        if (typeof v === "string" && k.toLowerCase() === want) return v;
      }
      return null;
    }
    addEventListener(type: string, cb: () => void) {
      if (type === "loadend") this.listeners.push(cb);
    }
    send(body?: unknown) {
      Promise.resolve(fetchHandler(this.url, { method: this.method, headers: this.reqHeaders, body })).then((spec) => {
        this.status = spec.status ?? 200;
        this.respHeaders = spec.headers ?? {};
        this.responseText = spec.sseChunks ? spec.sseChunks.join("") : (spec.body ?? "");
        for (const fn of this.listeners) fn();
      });
    }
  }

  const location = {
    protocol: "https:",
    hostname: "muse.ai",
    origin: "https://muse.ai",
    pathname: "/thread/main_1",
    href: "https://muse.ai/thread/main_1",
  };

  const sandbox: Record<string, any> = {
    location,
    URL,
    TextDecoder,
    TextEncoder,
    FormData,
    Set,
    Map,
    Promise,
    Object,
    Array,
    Number,
    String,
    Boolean,
    Math,
    JSON,
    XMLHttpRequest: FakeXMLHttpRequest,
    fetch: (input: any, init?: Record<string, unknown>) => {
      const url = typeof input === "string" ? input : String(input?.url || "");
      return Promise.resolve(fetchHandler(url, init)).then(makeResponse);
    },
    webkit: {
      messageHandlers: {
        museGroupSession: { postMessage() {} },
        museGroupEvidence: {
          postMessage(payload: BridgeMsg) {
            bridgeMessages.push(JSON.parse(JSON.stringify(payload)));
          },
        },
      },
    },
  };
  sandbox.window = sandbox;
  sandbox.window.top = sandbox;
  sandbox.globalThis = sandbox;

  const ctx = vm.createContext(sandbox);
  vm.runInContext(sessionInitScript, ctx);
  vm.runInContext(evidenceInitScript, ctx);
  sandbox.__museGroupSession.bind("doc-uuid-1");

  return {
    window: sandbox,
    bridgeMessages,
    getCancelledStreamReaders: () => cancelledStreamReaders,
    flush: () => new Promise((r) => setTimeout(r, 25)),
  };
}

describe("Official-site protocol evidence correlation (groupSiteEvidenceInitJs)", () => {
  it("1. Direct formal creation via POST /api/conversations JSON (excluding parent_thread_id) -> creation_verified", async () => {
    const env = createPageEnv((url) => {
      if (url.includes("/api/falco")) {
        return { status: 200, headers: { "content-type": "application/json" }, body: '{"ok":true}' };
      }
      return {
        status: 201,
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          id: "side_new_101",
          parent_thread_id: "main_1",
          messages: [],
        }),
      };
    });

    const armed = env.window.__museGroupEvidence.armCreation({
      accountId: "acc1",
      groupId: "g1",
      topicEpoch: 0,
      sessionGen: 1,
      createActionId: "create_101",
      documentBinding: "doc-uuid-1",
      beforeThreadId: "main_1",
    });
    assert.equal(armed, true);

    // Concurrent Falco telemetry POST must be ignored completely:
    await env.window.fetch("/api/falco", { method: "POST", body: '{"event":"click"}' });
    await env.window.fetch("/api/conversations", { method: "POST", body: '{"parent_thread_id":"main_1"}' });
    await env.flush();

    assert.equal(env.bridgeMessages.length, 1);
    assert.deepEqual(env.bridgeMessages[0], {
      kind: "creation_verified",
      accountId: "acc1",
      groupId: "g1",
      topicEpoch: 0,
      sessionGen: 1,
      createActionId: "create_101",
      documentBinding: "doc-uuid-1",
      targetKind: "direct_formal",
      formalThreadId: "side_new_101",
    });
  });

  it("2. Next.js Server Action creation (Next-Action + RSC Flight NEXT_REDIRECT) -> creation_verified", async () => {
    const env = createPageEnv(() => ({
      status: 200,
      headers: { "content-type": "text/x-component" },
      body: '0:["$@1",null]\n1:E{"digest":"NEXT_REDIRECT;push;/thread/side_rsc_202;307;"}\n',
    }));

    assert.equal(
      env.window.__museGroupEvidence.armCreation({
        accountId: "acc1",
        groupId: "g1",
        topicEpoch: 2,
        sessionGen: 1,
        createActionId: "create_rsc",
        documentBinding: "doc-uuid-1",
        beforeThreadId: "main_1",
      }),
      true
    );

    await env.window.fetch("/thread/main_1", {
      method: "POST",
      headers: { "Next-Action": "a1b2c3d4e5f60123456789abcdef0123456789ab" },
      body: '[{"kind":"side_chat"}]',
    });
    await env.flush();

    assert.equal(env.bridgeMessages.length, 1);
    assert.equal(env.bridgeMessages[0].kind, "creation_verified");
    assert.equal(env.bridgeMessages[0].targetKind, "direct_formal");
    assert.equal(env.bridgeMessages[0].formalThreadId, "side_rsc_202");
  });

  it("3. Fail-closed creation controls: non-empty messages, beforeThreadId echo, or duplicate armCreation", async () => {
    const env = createPageEnv(() => ({
      status: 200,
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        thread_id: "existing_nonempty",
        messages: [{ id: "old_u", role: "user" }],
      }),
    }));

    assert.equal(
      env.window.__museGroupEvidence.armCreation({
        accountId: "acc1",
        groupId: "g1",
        topicEpoch: 0,
        sessionGen: 1,
        createActionId: "create_first",
        documentBinding: "doc-uuid-1",
        beforeThreadId: "main_1",
      }),
      true
    );
    // Second distinct createActionId while first is active MUST be rejected without overwriting:
    assert.equal(
      env.window.__museGroupEvidence.armCreation({
        accountId: "acc1",
        groupId: "g2",
        topicEpoch: 0,
        sessionGen: 1,
        createActionId: "create_second",
        documentBinding: "doc-uuid-1",
        beforeThreadId: "main_1",
      }),
      false
    );

    await env.window.fetch("/api/threads", { method: "POST", body: "{}" });
    await env.flush();

    assert.equal(env.bridgeMessages.length, 1);
    assert.equal(env.bridgeMessages[0].kind, "creation_mismatch");
    assert.equal(env.bridgeMessages[0].createActionId, "create_first");
  });

  it("4. Placeholder creation + first-send SSE stream promotion cancels cloned reader and emits submission_verified", async () => {
    const env = createPageEnv((url) => {
      if (url.includes("/api/side-chats/new")) {
        return {
          status: 200,
          headers: { "content-type": "application/json", "x-action-redirect": "/thread/new;push" },
          body: '{"draft_id":"draft_99"}',
        };
      }
      return {
        status: 200,
        headers: { "content-type": "text/event-stream" },
        sseChunks: [
          'event: meta\ndata: {"conversation_id":"side_promoted_99"}\n\n',
          'event: turn\ndata: {"type":"user_message","message":{"id":"u_new_99","role":"user"}}\n\n',
          'event: delta\ndata: {"type":"assistant_message","message":{"id":"a_new_99","role":"assistant"}}\n\n',
          'data: [DONE]\n\n',
        ],
      };
    });

    assert.equal(
      env.window.__museGroupEvidence.armCreation({
        accountId: "acc1",
        groupId: "g1",
        topicEpoch: 0,
        sessionGen: 1,
        createActionId: "create_ph_99",
        documentBinding: "doc-uuid-1",
        beforeThreadId: "main_1",
      }),
      true
    );
    await env.window.fetch("/api/side-chats/new", { method: "POST", body: "{}" });
    await env.flush();
    assert.equal(env.bridgeMessages.length, 1);
    assert.equal(env.bridgeMessages[0].kind, "creation_verified");
    assert.equal(env.bridgeMessages[0].targetKind, "dedicated_placeholder");

    env.window.__museGroupEvidence.retireCreation("create_ph_99");

    assert.equal(
      env.window.__museGroupEvidence.armSubmission({
        accountId: "acc1",
        groupId: "g1",
        topicEpoch: 0,
        sessionGen: 1,
        jobId: "job_99",
        attemptSeq: 0,
        documentBinding: "doc-uuid-1",
        expectedThreadId: "",
        createActionId: "create_ph_99",
        baselineMessageIds: [],
      }),
      true
    );

    await env.window.fetch("/api/chat", { method: "POST", body: "{}" });
    await env.flush();

    assert.equal(env.bridgeMessages.length, 2);
    assert.deepEqual(env.bridgeMessages[1], {
      kind: "submission_verified",
      accountId: "acc1",
      groupId: "g1",
      topicEpoch: 0,
      sessionGen: 1,
      jobId: "job_99",
      attemptSeq: 0,
      createActionId: "create_ph_99",
      documentBinding: "doc-uuid-1",
      formalThreadId: "side_promoted_99",
      userId: "u_new_99",
    });
    assert.ok(env.getCancelledStreamReaders() >= 1, "cloned SSE stream reader must be cancelled in finally");
  });

  it("5. Client-UUID request body + baseline exclusion + Next.js Server Action array & XHR parity", async () => {
    const env = createPageEnv(() => ({
      status: 200,
      headers: { "content-type": "text/event-stream" },
      sseChunks: [
        'data: {"thread_id":"side_bound_1","type":"content_block_delta","delta":"Hello"}\n\n',
      ],
    }));

    // Background Turbopack subscription action must be ignored even while submission is armed:
    env.window.__museSubActionId = "40e0249eeae158685b6a8d0c3b203f53dd4f2c7d63";

    assert.equal(
      env.window.__museGroupEvidence.armSubmission({
        accountId: "acc1",
        groupId: "g1",
        topicEpoch: 1,
        sessionGen: 2,
        jobId: "job_client_uuid",
        attemptSeq: 1,
        documentBinding: "doc-uuid-1",
        expectedThreadId: "side_bound_1",
        createActionId: "",
        baselineMessageIds: ["hist_u1", "hist_a1"],
      }),
      true
    );

    await env.window.fetch("/thread/side_bound_1", {
      method: "POST",
      headers: { "Next-Action": "40e0249eeae158685b6a8d0c3b203f53dd4f2c7d63" },
      body: '[{"includeAgreement":true}]',
    });
    await env.window.fetch("/thread/side_bound_1", {
      method: "POST",
      headers: { "Next-Action": "9999999999999999999999999999999999999999" },
      body: JSON.stringify([
        {
          threadId: "side_bound_1",
          messages: [
            { id: "hist_u1", role: "user" },
            { id: "hist_a1", role: "assistant" },
            { id: "u_client_fresh", role: "user" },
          ],
        },
      ]),
    });
    await env.flush();

    assert.equal(env.bridgeMessages.length, 1);
    assert.equal(env.bridgeMessages[0].kind, "submission_verified");
    assert.equal(env.bridgeMessages[0].formalThreadId, "side_bound_1");
    assert.equal(env.bridgeMessages[0].userId, "u_client_fresh");

    // XHR submission with wrong thread ID must emit submission_mismatch:
    const xhrEnv = createPageEnv(() => ({
      status: 200,
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ thread_id: "wrong_thread", user_message_id: "u_xhr" }),
    }));
    assert.equal(
      xhrEnv.window.__museGroupEvidence.armSubmission({
        accountId: "acc1",
        groupId: "g1",
        topicEpoch: 0,
        sessionGen: 1,
        jobId: "job_xhr_bad",
        attemptSeq: 0,
        documentBinding: "doc-uuid-1",
        expectedThreadId: "side_bound_1",
        createActionId: "",
        baselineMessageIds: [],
      }),
      true
    );
    const xhr = new xhrEnv.window.XMLHttpRequest();
    xhr.open("POST", "/api/chat");
    xhr.setRequestHeader("Content-Type", "application/json");
    xhr.send(JSON.stringify({ thread_id: "side_bound_1" }));
    await xhrEnv.flush();

    assert.equal(xhrEnv.bridgeMessages.length, 1);
    assert.equal(xhrEnv.bridgeMessages[0].kind, "submission_mismatch");
    assert.equal(xhrEnv.bridgeMessages[0].jobId, "job_xhr_bad");
  });

  it("6. Session expiry or HTTP 500 error envelope emits zero false verified receipts", async () => {
    const errEnv = createPageEnv(() => ({
      status: 200,
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ error: "rate_limit_exceeded" }),
    }));
    errEnv.window.__museGroupEvidence.armSubmission({
      accountId: "acc1",
      groupId: "g1",
      topicEpoch: 0,
      sessionGen: 1,
      jobId: "job_err",
      attemptSeq: 0,
      documentBinding: "doc-uuid-1",
      expectedThreadId: "side_1",
      createActionId: "",
      baselineMessageIds: [],
    });
    await errEnv.window.fetch("/api/chat", {
      method: "POST",
      body: JSON.stringify({ thread_id: "side_1", user_message_id: "u_optimistic" }),
    });
    await errEnv.flush();
    assert.equal(errEnv.bridgeMessages.length, 0);

    // Session expire mid-flight suppresses late verified receipts:
    let resolveFetch!: (spec: FakeResponseSpec) => void;
    const expEnv = createPageEnv(
      () =>
        new Promise<FakeResponseSpec>((res) => {
          resolveFetch = res;
        })
    );
    expEnv.window.__museGroupEvidence.armCreation({
      accountId: "acc1",
      groupId: "g1",
      topicEpoch: 0,
      sessionGen: 1,
      createActionId: "create_exp",
      documentBinding: "doc-uuid-1",
      beforeThreadId: "main_1",
    });
    const pending = expEnv.window.fetch("/api/conversations", { method: "POST", body: "{}" });
    expEnv.window.__museGroupSession.expire();
    resolveFetch({
      status: 201,
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ id: "side_after_expire", messages: [] }),
    });
    await pending;
    await expEnv.flush();
    assert.equal(expEnv.bridgeMessages.length, 0);
  });

  it("7. Consecutive turns A -> B (both attemptSeq 0) verify cleanly, while Turn C echoing Turn A's user_message emits submission_mismatch", async () => {
    let callIdx = 0;
    const env = createPageEnv(() => {
      callIdx++;
      if (callIdx === 1) {
        return {
          status: 200,
          headers: { "content-type": "text/event-stream" },
          sseChunks: [
            'data: {"thread_id":"side_multi_1","user_message":{"id":"u_turn_A","role":"user"}}\n\n',
            'data: {"type":"content_block_delta","delta":"Ans A"}\n\n',
          ],
        };
      }
      if (callIdx === 2) {
        return {
          status: 200,
          headers: { "content-type": "text/event-stream" },
          sseChunks: [
            'data: {"thread_id":"side_multi_1","messages":[{"id":"u_turn_A","role":"user"},{"id":"a_turn_A","role":"assistant"},{"id":"u_turn_B","role":"user"}]}\n\n',
            'data: {"type":"content_block_delta","delta":"Ans B"}\n\n',
          ],
        };
      }
      return {
        status: 200,
        headers: { "content-type": "text/event-stream" },
        sseChunks: [
          'data: {"thread_id":"side_multi_1","user_message":{"id":"u_turn_A","role":"user"}}\n\n',
          'data: {"type":"content_block_delta","delta":"Stale A"}\n\n',
        ],
      };
    });

    // Turn A (attemptSeq: 0):
    assert.equal(
      env.window.__museGroupEvidence.armSubmission({
        accountId: "acc1",
        groupId: "g1",
        topicEpoch: 0,
        sessionGen: 1,
        jobId: "job_turn_A",
        attemptSeq: 0,
        documentBinding: "doc-uuid-1",
        expectedThreadId: "side_multi_1",
        createActionId: "",
        baselineMessageIds: [],
      }),
      true
    );
    await env.window.fetch("/api/chat", { method: "POST", body: JSON.stringify({ thread_id: "side_multi_1" }) });
    await env.flush();

    // Turn B (attemptSeq: 0, baseline [u_turn_A, a_turn_A]):
    assert.equal(
      env.window.__museGroupEvidence.armSubmission({
        accountId: "acc1",
        groupId: "g1",
        topicEpoch: 0,
        sessionGen: 1,
        jobId: "job_turn_B",
        attemptSeq: 0,
        documentBinding: "doc-uuid-1",
        expectedThreadId: "side_multi_1",
        createActionId: "",
        baselineMessageIds: ["u_turn_A", "a_turn_A"],
      }),
      true
    );
    await env.window.fetch("/api/chat", { method: "POST", body: JSON.stringify({ thread_id: "side_multi_1" }) });
    await env.flush();

    // Turn C (attemptSeq: 0, request carries client UUID u_turn_C_req, but server single-turn user_message echoes u_turn_A!):
    assert.equal(
      env.window.__museGroupEvidence.armSubmission({
        accountId: "acc1",
        groupId: "g1",
        topicEpoch: 0,
        sessionGen: 1,
        jobId: "job_turn_C",
        attemptSeq: 0,
        documentBinding: "doc-uuid-1",
        expectedThreadId: "side_multi_1",
        createActionId: "",
        baselineMessageIds: ["u_turn_A", "a_turn_A", "u_turn_B", "a_turn_B"],
      }),
      true
    );
    await env.window.fetch("/api/chat", {
      method: "POST",
      body: JSON.stringify({
        thread_id: "side_multi_1",
        messages: [
          { id: "u_turn_A", role: "user" },
          { id: "a_turn_A", role: "assistant" },
          { id: "u_turn_B", role: "user" },
          { id: "a_turn_B", role: "assistant" },
          { id: "u_turn_C_req", role: "user" },
        ],
      }),
    });
    await env.flush();

    assert.equal(env.bridgeMessages.length, 3);
    assert.equal(env.bridgeMessages[0].kind, "submission_verified");
    assert.equal(env.bridgeMessages[0].jobId, "job_turn_A");
    assert.equal(env.bridgeMessages[0].userId, "u_turn_A");
    assert.equal(env.bridgeMessages[1].kind, "submission_verified");
    assert.equal(env.bridgeMessages[1].jobId, "job_turn_B");
    assert.equal(env.bridgeMessages[1].userId, "u_turn_B");
    assert.equal(env.bridgeMessages[2].kind, "submission_mismatch");
    assert.equal(env.bridgeMessages[2].jobId, "job_turn_C");
  });

  it("8. buildGroupThreadProbeJs reads data-message-role || data-message-author-role in poll order while preserving duplicate-ID and unknown-role detection", () => {
    const probeMatch = swiftSource.match(
      /static func buildGroupThreadProbeJs\(adapter:\s*SiteAdapterConfig\)\s*->\s*String\s*\{[\s\S]*?return\s*#"""([\s\S]*?)"""#/
    );
    assert.ok(probeMatch, "buildGroupThreadProbeJs present in MuseScripts.swift");
    const probeTemplate = probeMatch[1];

    function runProbeOnRows(rawRows: Array<{ id: string; roleAttr?: string; authorRoleAttr?: string }>) {
      const makeRowNode = (spec: { id: string; roleAttr?: string; authorRoleAttr?: string }) => ({
        isConnected: true,
        nodeType: 1,
        parentElement: null,
        getBoundingClientRect: () => ({ width: 640, height: 48, top: 0, bottom: 48, left: 0, right: 640 }),
        getAttribute(name: string) {
          if (name === "data-message-id") return spec.id;
          if (name === "data-message-role") return spec.roleAttr ?? null;
          if (name === "data-message-author-role") return spec.authorRoleAttr ?? null;
          return null;
        },
        closest: () => null,
      });
      const rowEls = rawRows.map(makeRowNode);
      const composerEl = {
        tagName: "TEXTAREA",
        isConnected: true,
        nodeType: 1,
        disabled: false,
        readOnly: false,
        value: "",
        parentElement: null,
        getBoundingClientRect: () => ({ width: 640, height: 44, top: 500, bottom: 544, left: 0, right: 640 }),
        getAttribute: () => "",
        contains: () => false,
      };
      const feedRoot = {
        isConnected: true,
        nodeType: 1,
        innerText: "",
        getBoundingClientRect: () => ({ width: 800, height: 600, top: 0, bottom: 600, left: 0, right: 800 }),
        querySelector(sel: string) {
          if (sel.includes("message-list")) return feedRoot;
          return null;
        },
        querySelectorAll(sel: string) {
          if (sel === "[data-message-id], [data-message-role]") return rowEls;
          if (sel.includes("textarea")) return [composerEl];
          return [];
        },
      };
      const doc = {
        title: "Muse Side Chat",
        body: feedRoot,
        documentElement: { clientHeight: 800 },
        querySelector(sel: string) {
          if (sel.includes("main")) return feedRoot;
          return null;
        },
        querySelectorAll(sel: string) {
          if (sel.includes("textarea")) return [composerEl];
          if (sel.includes("data-message-author-role")) return rowEls;
          return [];
        },
        createTreeWalker: () => ({ nextNode: () => null }),
      };
      const ctx = vm.createContext({
        window: { innerHeight: 800, innerWidth: 1000 },
        document: doc,
        location: { href: "https://muse.ai/thread/side_3c", pathname: "/thread/side_3c", search: "", hash: "" },
        NodeFilter: { SHOW_TEXT: 4 },
        getComputedStyle: () => ({ display: "block", visibility: "visible", opacity: "1" }),
        Set,
        Array,
        String,
        Boolean,
        Number,
        Math,
        JSON,
      });
      const js = probeTemplate.replace("__PAYLOAD__", JSON.stringify({ adapter: {} }));
      const rawJson = vm.runInContext(js, ctx);
      return JSON.parse(String(rawJson));
    }

    const resAuthorRole = runProbeOnRows([
      { id: "u_1", authorRoleAttr: "user" },
      { id: "a_1", authorRoleAttr: "assistant" },
    ]);
    assert.equal(resAuthorRole.ok, true);
    assert.equal(resAuthorRole.hasDuplicateMessageIds, false);
    assert.deepEqual(resAuthorRole.messageIds, ["u_1", "a_1"]);
    assert.deepEqual(resAuthorRole.messageRows, [
      { id: "u_1", role: "user" },
      { id: "a_1", role: "assistant" },
    ]);

    // Precedence + duplicate-ID + missing/unknown role preservation:
    const resMixed = runProbeOnRows([
      { id: "u_dup", roleAttr: "user", authorRoleAttr: "assistant" },
      { id: "u_dup", authorRoleAttr: "system" },
      { id: "no_role_row" },
    ]);
    assert.equal(resMixed.ok, true);
    assert.equal(resMixed.hasDuplicateMessageIds, true);
    assert.deepEqual(resMixed.messageRows, [
      { id: "u_dup", role: "user" },
      { id: "u_dup", role: "system" },
      { id: "no_role_row", role: "" },
    ]);
  });
  it("9. creationDiag (review #6587823773): category/count-only snapshot never confirms, never leaks ids/paths, and is scoped to the armed action + session epoch", async () => {
    const DIAG_KEYS = [
      "armed",
      "available",
      "createPost",
      "createRscGet",
      "deniedPost",
      "outcome",
      "resp2xx",
      "respNon2xx",
      "unclassifiedPost",
      "unclassifiedRscGet",
    ];
    const spec = (id: string) => ({
      accountId: "acc1",
      groupId: "g1",
      topicEpoch: 0,
      sessionGen: 1,
      createActionId: id,
      documentBinding: "doc-uuid-1",
      beforeThreadId: "main_1",
    });

    // (a) Client-side route to /thread/new with only telemetry, an unrelated POST and a marker-less RSC GET:
    // counters move, but NOTHING is confirmed (zero bridge messages) and the outcome stays non-verified.
    {
      const env = createPageEnv((url) => {
        if (url.includes("/thread/new")) {
          return { status: 200, headers: { "content-type": "text/x-component" }, body: '0:["$","div",null,{}]\n' };
        }
        return { status: 200, headers: { "content-type": "application/json" }, body: '{"ok":true}' };
      });
      const ev = env.window.__museGroupEvidence;
      assert.deepEqual(JSON.parse(JSON.stringify(ev.creationDiag("create_diag_a"))), { available: false });
      assert.equal(ev.armCreation(spec("create_diag_a")), true);
      const before = JSON.parse(JSON.stringify(ev.creationDiag("create_diag_a")));
      assert.equal(before.available, true);
      assert.equal(before.armed, true);
      assert.equal(before.outcome, "pending");

      await env.window.fetch("/api/falco", { method: "POST", body: '{"event":"click"}' });
      await env.window.fetch("/api/other", { method: "POST", body: "{}" });
      await env.window.fetch("/thread/new", { method: "GET", headers: { RSC: "1" } });
      await env.flush();

      assert.equal(env.bridgeMessages.length, 0, "diagnostic counters must never confirm a creation");
      const snap = JSON.parse(JSON.stringify(ev.creationDiag("create_diag_a")));
      assert.deepEqual(Object.keys(snap).sort(), DIAG_KEYS);
      assert.equal(snap.deniedPost, 1);
      assert.equal(snap.unclassifiedPost, 1);
      assert.equal(snap.createPost, 0);
      assert.equal(snap.createRscGet, 1);
      assert.equal(snap.resp2xx, 1);
      assert.equal(snap.respNon2xx, 0);
      assert.equal(snap.outcome, "no_marker_get");
      const raw = JSON.stringify(snap);
      for (const leak of ["main_1", "/thread", "thread/new", "doc-uuid-1", "acc1", "g1", "create_diag_a", "falco", "/api"]) {
        assert.equal(raw.includes(leak), false, `snapshot must not contain ${leak}`);
      }

      // Unknown id -> unavailable; after retire the snapshot stays readable but is no longer armed.
      assert.deepEqual(JSON.parse(JSON.stringify(ev.creationDiag("create_other"))), { available: false });
      ev.retireCreation("create_diag_a");
      const retired = JSON.parse(JSON.stringify(ev.creationDiag("create_diag_a")));
      assert.equal(retired.available, true);
      assert.equal(retired.armed, false);
      assert.equal(retired.createRscGet, 1);

      // Requests after retire are not counted.
      await env.window.fetch("/api/other", { method: "POST", body: "{}" });
      await env.flush();
      assert.equal(JSON.parse(JSON.stringify(ev.creationDiag("create_diag_a"))).unclassifiedPost, 1);
      assert.equal(env.bridgeMessages.length, 0);

      // Session epoch change (rebind) drops the snapshot entirely.
      env.window.__museGroupSession.bind("doc-uuid-2");
      assert.deepEqual(JSON.parse(JSON.stringify(ev.creationDiag("create_diag_a"))), { available: false });
    }

    // (b) Create POST answered non-2xx -> respNon2xx + outcome non_2xx, still zero confirmation.
    {
      const env = createPageEnv(() => ({ status: 500, headers: { "content-type": "application/json" }, body: '{"error":"x"}' }));
      const ev = env.window.__museGroupEvidence;
      assert.equal(ev.armCreation(spec("create_diag_b")), true);
      await env.window.fetch("/api/conversations", { method: "POST", body: "{}" });
      await env.flush();
      const snap = JSON.parse(JSON.stringify(ev.creationDiag("create_diag_b")));
      assert.equal(snap.createPost, 1);
      assert.equal(snap.respNon2xx, 1);
      assert.equal(snap.resp2xx, 0);
      assert.equal(snap.outcome, "non_2xx");
      assert.equal(env.bridgeMessages.length, 0);
    }

    // (c) Create POST 2xx without any thread id / placeholder marker -> no_marker_post, zero confirmation.
    {
      const env = createPageEnv(() => ({ status: 200, headers: { "content-type": "application/json" }, body: '{"ok":true}' }));
      const ev = env.window.__museGroupEvidence;
      assert.equal(ev.armCreation(spec("create_diag_c")), true);
      await env.window.fetch("/api/conversations", { method: "POST", body: "{}" });
      await env.flush();
      const snap = JSON.parse(JSON.stringify(ev.creationDiag("create_diag_c")));
      assert.equal(snap.createPost, 1);
      assert.equal(snap.resp2xx, 1);
      assert.equal(snap.outcome, "no_marker_post");
      assert.equal(env.bridgeMessages.length, 0);
    }

    // (d) Direct formal creation still verifies exactly as before; the diagnostic only mirrors the outcome.
    {
      const env = createPageEnv(() => ({
        status: 201,
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ id: "side_diag_d", parent_thread_id: "main_1", messages: [] }),
      }));
      const ev = env.window.__museGroupEvidence;
      assert.equal(ev.armCreation(spec("create_diag_d")), true);
      await env.window.fetch("/api/conversations", { method: "POST", body: '{"parent_thread_id":"main_1"}' });
      await env.flush();
      assert.equal(env.bridgeMessages.length, 1);
      assert.deepEqual(env.bridgeMessages[0], {
        kind: "creation_verified",
        accountId: "acc1",
        groupId: "g1",
        topicEpoch: 0,
        sessionGen: 1,
        createActionId: "create_diag_d",
        documentBinding: "doc-uuid-1",
        targetKind: "direct_formal",
        formalThreadId: "side_diag_d",
      });
      const snap = JSON.parse(JSON.stringify(ev.creationDiag("create_diag_d")));
      assert.equal(snap.outcome, "verified_direct");
      assert.equal(JSON.stringify(snap).includes("side_diag_d"), false);
    }

    // (e) XHR parity for the non-2xx path.
    {
      const env = createPageEnv(() => ({ status: 403, headers: { "content-type": "application/json" }, body: "{}" }));
      const ev = env.window.__museGroupEvidence;
      assert.equal(ev.armCreation(spec("create_diag_e")), true);
      const xhr = new env.window.XMLHttpRequest();
      xhr.open("POST", "/api/threads");
      xhr.send("{}");
      await env.flush();
      const snap = JSON.parse(JSON.stringify(ev.creationDiag("create_diag_e")));
      assert.equal(snap.createPost, 1);
      assert.equal(snap.respNon2xx, 1);
      assert.equal(snap.outcome, "non_2xx");
      assert.equal(env.bridgeMessages.length, 0);
    }
  });
});

