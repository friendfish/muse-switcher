import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";

const swiftScriptsSource = fs.readFileSync(
  path.resolve(__dirname, "../../../macos/Sources/MuseScripts.swift"),
  "utf8"
);

export const stopBodyTemplate = swiftScriptsSource
  .split("static func buildStopGroupWebViewJs(")[1]
  .split('return """')[1]
  .split('"""')[0];

export const streamTrackerInitScript = swiftScriptsSource
  .split('static let groupStreamTrackerInitJs: String = #"""')[1]
  .split('"""#')[0];

export const probeTemplate = swiftScriptsSource
  .split("static func buildGroupThreadProbeJs(")[1]
  .split('return #"""')[1]
  .split('"""#')[0];

export const unknownEvidenceCheckTemplate = swiftScriptsSource
  .split("static func buildGroupUnknownEvidenceCheckJs(")[1]
  .split('return #"""')[1]
  .split('"""#')[0];

export const newThreadClickTemplate = swiftScriptsSource
  .split("static func buildGroupNewThreadClickJs(")[1]
  .split('return #"""')[1]
  .split('"""#')[0];

export const sendTemplate = swiftScriptsSource
  .split("static func buildGroupSendJs(")[1]
  .split('return #"""')[1]
  .split('"""#')[0];

export const reconcileTemplate = swiftScriptsSource
  .split("static func buildReconcilePendingGroupJobJs(")[1]
  .split('return #"""')[1]
  .split('"""#')[0];

export const pollTemplate = swiftScriptsSource
  .split("static func buildGroupPollJs(")[1]
  .split('return #"""')[1]
  .split('"""#')[0];

export const DEFAULT_ADAPTER = {
  composerSelectors: ["#prompt-textarea"],
  sendButtonSelectors: ['button[data-testid="send-button"]'],
  stopButtonSelectors: ["button"],
  newChatSelectors: ['button[data-testid="new-side-chat"]'],
  assistantMessageSelectors: ['[data-message-role="assistant"]'],
  messageListSelectors: ["main"],
  threadUrlPatterns: ["/thread/", "/c/", "/chat/", "/s/"],
  chatApiPatterns: ["/api/chat"],
  preferEnterSubmit: false,
  asyncAgent: false,
};

export function renderProbeJs(): string {
  return probeTemplate.replace("__PAYLOAD__", JSON.stringify({ adapter: DEFAULT_ADAPTER }));
}

export function renderUnknownEvidenceCheckJs(args: { jobId: string; sessionGen: number }): string {
  return unknownEvidenceCheckTemplate.replace("__PAYLOAD__", JSON.stringify(args));
}

export function renderNewThreadClickJs(): string {
  return newThreadClickTemplate.replace("__PAYLOAD__", JSON.stringify({ adapter: DEFAULT_ADAPTER }));
}

export type TargetedStopSnapshotJson = {
  requestId: string;
  documentBinding: string;
  accountId: string;
  groupId: string;
  topicEpoch: number;
  sessionGen: number;
  jobId: string;
  attemptSeq: number;
  formalThreadId: string;
  baselineIds: string[];
  pinnedUserId: string;
  firstAssistantId: string;
  assistantIds: string[];
  tailRowId: string;
  tailRowRole: string;
  allowComposerStop: boolean;
};

export function renderSendJs(args: {
  jobId: string;
  promptText: string;
  expectedPath: string;
  sessionGen: number;
  priorRowId?: string;
  priorRowRole?: string;
  requiredBaselineIds?: string[];
  expectedBaselineRows?: Array<{ id: string; role: string }> | null;
  confirmedNewThreadPath?: string;
  recoverOnly?: boolean;
  recoverLastText?: string;
  baselineMessageIdsOverride?: string[] | null;
  submitSpec?: {
    accountId: string;
    groupId: string;
    topicEpoch: number;
    sessionGen: number;
    jobId: string;
    attemptSeq: number;
    documentBinding: string;
    expectedThreadId: string;
    createActionId: string;
  } | null;
  recoverTurn?: {
    userId?: string;
    firstAssistantId?: string;
    tailId?: string;
    tailRole?: string;
    assistantIds?: string[];
  };
}): string {
  const payload = {
    adapter: DEFAULT_ADAPTER,
    jobId: args.jobId,
    promptText: args.promptText,
    attachments: [],
    recoverOnly: args.recoverOnly ?? false,
    recoverLastText: args.recoverLastText ?? "",
    strictGuard: true,
    expectedPath: args.expectedPath,
    sessionGen: args.sessionGen,
    baselineMessageIdsOverride: args.baselineMessageIdsOverride ?? null,
    expectedBaselineRows: args.expectedBaselineRows ?? null,
    confirmedNewThreadPath: args.confirmedNewThreadPath ?? "",
    priorRow: { id: args.priorRowId ?? "", role: args.priorRowRole ?? "" },
    requiredBaselineIds: args.requiredBaselineIds ?? [],
    submitSpec: args.submitSpec ?? null,
    recoverTurn: {
      userId: args.recoverTurn?.userId ?? "",
      firstAssistantId: args.recoverTurn?.firstAssistantId ?? "",
      tailId: args.recoverTurn?.tailId ?? "",
      tailRole: args.recoverTurn?.tailRole ?? "",
      assistantIds: args.recoverTurn?.assistantIds ?? [],
    },
  };
  return sendTemplate.replace("__PAYLOAD__", JSON.stringify(payload));
}

export function renderReconcileJs(args: {
  jobId: string;
  expectedPath: string;
  sessionGen: number;
  baselineMessageIds: string[];
  knownEmptyThread: boolean;
  sameDocumentSource: boolean;
  exclusiveLeaseIntact?: boolean;
  verifiedUserId?: string;
}): string {
  return reconcileTemplate.replace(
    "__PAYLOAD__",
    JSON.stringify({
      jobId: args.jobId,
      expectedPath: args.expectedPath,
      sessionGen: args.sessionGen,
      baselineMessageIds: args.baselineMessageIds,
      knownEmptyThread: args.knownEmptyThread,
      sameDocumentSource: args.sameDocumentSource,
      exclusiveLeaseIntact: args.exclusiveLeaseIntact ?? true,
      verifiedUserId: args.verifiedUserId ?? "",
    })
  );
}

export function renderPollJs(args: {
  jobId: string;
  boundThreadUrl: string | null;
  expectedNewThread?: boolean;
  verifiedUserId?: string;
}): string {
  const payload = {
    adapter: DEFAULT_ADAPTER,
    jobId: args.jobId,
    memberAlias: "Muse A",
    boundThreadUrl: args.boundThreadUrl,
    expectedNewThread: args.expectedNewThread ?? false,
    verifiedUserId: args.verifiedUserId ?? "",
  };
  return pollTemplate.replace("__PAYLOAD__", JSON.stringify(payload));
}

export function renderTargetedStopJs(args: {
  jobId: string;
  expectedPath: string;
  sessionGen: number;
  experimentalAction: "none" | "current_turn" | "abort_stream";
  stopAuthorization?: { authorized: boolean; snapshot: Record<string, any> | null } | null;
}): string {
  const adapterWithAuth =
    args.stopAuthorization !== undefined && args.stopAuthorization !== null
      ? { ...DEFAULT_ADAPTER, __museStopAuth: args.stopAuthorization }
      : DEFAULT_ADAPTER;
  return stopBodyTemplate
    .replace("\\(aJson)", JSON.stringify(adapterWithAuth))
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
  if (s === "a[href]") return el.tagName === "A" && el.getAttribute("href") !== null;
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

export function extractFormalTid(pathOrUrl: string | null | undefined): string | null {
  if (!pathOrUrl) return null;
  let pathname = pathOrUrl;
  if (pathname.includes("://")) {
    try {
      pathname = new URL(pathname).pathname;
    } catch {
      return null;
    }
  }
  const m = pathname.match(/^\/(?:thread|c|chat|s)\/([^/?#]+)/i);
  if (!m) return null;
  const raw = decodeURIComponent(m[1]).trim();
  if (!raw || /^(?:new|new-chat|new_chat|create|draft|undefined|null)$/i.test(raw)) return null;
  return raw;
}

export function isPlaceholderRoutePath(pathOrUrl: string | null | undefined): boolean {
  if (!pathOrUrl) return false;
  let pathname = pathOrUrl;
  if (pathname.includes("://")) {
    try {
      pathname = new URL(pathname).pathname;
    } catch {
      return false;
    }
  }
  const m = pathname.match(/^\/(?:thread|c|chat|s)\/([^/?#]+)/i);
  if (!m) return false;
  const raw = decodeURIComponent(m[1]).trim().toLowerCase();
  return ["new", "new-chat", "new_chat", "create", "draft"].includes(raw);
}

export function sanitizePageOrderIds(ids: string[]): string[] | null {
  const out: string[] = [];
  const seen = new Set<string>();
  for (const raw of ids) {
    const clean = String(raw ?? "").trim();
    if (!clean) continue;
    if (seen.has(clean)) return null;
    seen.add(clean);
    out.push(clean);
  }
  return out;
}

export function isOrderedSubsequence(required: string[], baseline: string[]): boolean {
  const dedupReq: string[] = [];
  for (const raw of required) {
    const c = String(raw ?? "").trim();
    if (c && !dedupReq.includes(c)) dedupReq.push(c);
  }
  if (dedupReq.length === 0) return true;
  const cleanBase = baseline.map((x) => String(x ?? "").trim()).filter(Boolean);
  let prev = -1;
  for (const req of dedupReq) {
    const idx = cleanBase.indexOf(req);
    if (idx < 0 || idx <= prev) return false;
    prev = idx;
  }
  return true;
}

export function normalizeComparableProse(raw: string | null | undefined): string {
  if (!raw) return "";
  return raw
    .split(/\s+/)
    .filter(Boolean)
    .join(" ");
}

export function isComparableProse(raw: string | null | undefined): boolean {
  const norm = normalizeComparableProse(raw);
  if (!norm) return false;
  if (/[`*_#~>|\\]/.test(norm)) return false;
  if (norm.includes("](")) return false;
  return true;
}

/**
 * Exact mirror of Swift `GroupEngine.buildMemberTurnPrompts` (GroupEngine.swift:138-164)
 * for verifying context-synced retry byte shrink (e.g. 134 -> 9 UTF-8 bytes).
 */
export function buildSwiftCompatibleWebPrompt(opts: {
  rawQuestion: string;
  sharedContext?: string;
  includeKnowledge: boolean;
}): string {
  const cleanQ = opts.rawQuestion.trim();
  const sys: string[] = [];
  if (opts.includeKnowledge) {
    const ctx = (opts.sharedContext ?? "").trim();
    if (ctx) {
      sys.push(`[共享上下文]\n${ctx.slice(0, 3200)}`);
    }
  }
  const sysPrompt = sys.join("\n\n");
  if (!sysPrompt) return cleanQ;
  return [sysPrompt, `[当前问题]\n${cleanQ}`, "（请直接回答「当前问题」，不要复述上方方括号标题）"].join("\n\n");
}

export type SourceRef = {
  viewId: number;
  docRevision: number;
  generation: number;
};

export type CreateOperationKey = {
  accountId: string;
  groupId: string;
  topicEpoch: number;
  sessionGen: number;
  createActionId: string;
  source: SourceRef;
};

export type CreationTarget =
  | { kind: "direct_formal"; threadId: string }
  | { kind: "dedicated_placeholder" };

export type CreationEvidence =
  | { kind: "unknown" }
  | { kind: "mismatch" }
  | { kind: "verified"; operation: CreateOperationKey; target: CreationTarget };

export type SubmitOperationKey = {
  accountId: string;
  groupId: string;
  topicEpoch: number;
  sessionGen: number;
  jobId: string;
  attemptSeq: number;
};

export type VerifiedSubmissionRecord = {
  operation: SubmitOperationKey;
  formalThreadId: string;
  userId: string;
  createActionId: string | null;
};

export type SubmissionEvidence =
  | { kind: "unknown" }
  | { kind: "mismatch" }
  | { kind: "verified"; record: VerifiedSubmissionRecord };

function sameSource(a: SourceRef | null | undefined, b: SourceRef | null | undefined): boolean {
  return Boolean(a && b && a.viewId === b.viewId && a.docRevision === b.docRevision && a.generation === b.generation);
}

function sameCreateOp(a: CreateOperationKey, b: CreateOperationKey): boolean {
  return (
    a.accountId === b.accountId &&
    a.groupId === b.groupId &&
    a.topicEpoch === b.topicEpoch &&
    a.sessionGen === b.sessionGen &&
    a.createActionId === b.createActionId &&
    sameSource(a.source, b.source)
  );
}

function sameSubmitOp(a: SubmitOperationKey, b: SubmitOperationKey): boolean {
  return (
    a.accountId === b.accountId &&
    a.groupId === b.groupId &&
    a.topicEpoch === b.topicEpoch &&
    a.sessionGen === b.sessionGen &&
    a.jobId === b.jobId &&
    a.attemptSeq === b.attemptSeq
  );
}

export class MockSiteEvidenceBook {
  private creations = new Map<
    string,
    { operation: CreateOperationKey; target: CreationTarget; promotedFormalThreadId: string | null }
  >();
  private mismatchedCreateActions = new Set<string>();
  private submissions: VerifiedSubmissionRecord[] = [];
  private mismatchedJobs = new Set<string>();

  recordDirectCreation(operation: CreateOperationKey, formalThreadId: string): void {
    const cleanTid = formalThreadId.trim();
    this.mismatchedCreateActions.delete(operation.createActionId);
    this.creations.set(operation.createActionId, {
      operation,
      target: { kind: "direct_formal", threadId: cleanTid },
      promotedFormalThreadId: cleanTid,
    });
  }

  recordPlaceholderCreation(operation: CreateOperationKey, promotedFormalThreadId: string | null = null): void {
    const cleanPromoted = promotedFormalThreadId?.trim() || null;
    this.mismatchedCreateActions.delete(operation.createActionId);
    this.creations.set(operation.createActionId, {
      operation,
      target: { kind: "dedicated_placeholder" },
      promotedFormalThreadId: cleanPromoted,
    });
  }

  recordCreationMismatch(createActionId: string): void {
    this.creations.delete(createActionId);
    this.mismatchedCreateActions.add(createActionId);
  }

  recordSubmission(
    operation: SubmitOperationKey,
    formalThreadId: string,
    userId: string,
    createActionId: string | null = null
  ): void {
    const cleanTid = formalThreadId.trim();
    const cleanUid = userId.trim();
    const cleanAct = createActionId?.trim() || null;
    this.mismatchedJobs.delete(operation.jobId);
    this.submissions = this.submissions.filter((s) => !sameSubmitOp(s.operation, operation));
    this.submissions.push({
      operation,
      formalThreadId: cleanTid,
      userId: cleanUid,
      createActionId: cleanAct,
    });
    if (cleanAct) {
      const cr = this.creations.get(cleanAct);
      if (cr) cr.promotedFormalThreadId = cleanTid;
    }
  }

  recordSubmissionMismatch(jobId: string): void {
    this.submissions = this.submissions.filter((s) => s.operation.jobId !== jobId);
    this.mismatchedJobs.add(jobId);
  }

  removeSubmissionForJob(jobId: string): void {
    this.submissions = this.submissions.filter((s) => s.operation.jobId !== jobId);
    this.mismatchedJobs.delete(jobId);
  }

  clearSubmissions(): void {
    this.submissions = [];
    this.mismatchedJobs.clear();
  }

  readCreation(query: {
    operation: CreateOperationKey;
    currentSource: SourceRef | null;
    currentPathname: string;
    candidateFormalThreadId: string | null;
  }): CreationEvidence {
    const actionId = query.operation.createActionId;
    if (this.mismatchedCreateActions.has(actionId)) return { kind: "mismatch" };
    const stored = this.creations.get(actionId);
    if (!stored) return { kind: "unknown" };
    if (!sameCreateOp(stored.operation, query.operation) || !sameSource(query.currentSource, stored.operation.source)) {
      return { kind: "mismatch" };
    }
    const candidateTid = (query.candidateFormalThreadId ?? "").trim();
    if (stored.target.kind === "direct_formal") {
      if (!candidateTid) return { kind: "unknown" };
      if (candidateTid !== stored.target.threadId) return { kind: "mismatch" };
      return { kind: "verified", operation: stored.operation, target: stored.target };
    }
    if (!candidateTid) {
      if (!isPlaceholderRoutePath(query.currentPathname)) return { kind: "unknown" };
      return { kind: "verified", operation: stored.operation, target: { kind: "dedicated_placeholder" } };
    }
    if (stored.promotedFormalThreadId && stored.promotedFormalThreadId === candidateTid) {
      return {
        kind: "verified",
        operation: stored.operation,
        target: { kind: "direct_formal", threadId: stored.promotedFormalThreadId },
      };
    }
    return { kind: "mismatch" };
  }

  readSubmission(query: {
    operation: SubmitOperationKey;
    expectedFormalThreadId: string | null;
    expectedCreateActionId: string | null;
  }): SubmissionEvidence {
    if (this.mismatchedJobs.has(query.operation.jobId)) return { kind: "mismatch" };
    const exact = this.submissions.find((s) => sameSubmitOp(s.operation, query.operation));
    if (exact) {
      if (!exact.formalThreadId || !exact.userId) return { kind: "mismatch" };
      const expTid = (query.expectedFormalThreadId ?? "").trim();
      if (expTid && exact.formalThreadId !== expTid) return { kind: "mismatch" };
      const expAct = (query.expectedCreateActionId ?? "").trim();
      if (expAct && (exact.createActionId ?? "") !== expAct) return { kind: "mismatch" };
      return { kind: "verified", record: exact };
    }
    const conflicting = this.submissions.some(
      (s) =>
        s.operation.jobId === query.operation.jobId ||
        (s.operation.accountId === query.operation.accountId &&
          s.operation.groupId === query.operation.groupId &&
          s.operation.topicEpoch === query.operation.topicEpoch &&
          s.operation.sessionGen === query.operation.sessionGen &&
          s.operation.attemptSeq === query.operation.attemptSeq &&
          s.operation.jobId !== query.operation.jobId)
    );
    return conflicting ? { kind: "mismatch" } : { kind: "unknown" };
  }
}

export type PersistedBoundaryJson = {
  jobId: string;
  userId: string;
  firstAssistantId: string | null;
  tailId: string;
  tailRole: string;
  assistantIds?: string[];
};

export type PersistedFormalThreadJson = {
  threadId: string;
  ownerGroupId: string;
  ownerTopicEpoch: number;
  retired: boolean;
  confirmedBoundary: PersistedBoundaryJson | null;
  pendingAttempt: {
    jobId: string;
    attemptSeq: number;
    sessionGen: number;
    baselineIds: string[];
    knownEmptyThread: boolean;
    awaitingUnsubmittedCleanup?: boolean;
  } | null;
};

export type PersistedPlaceholderJson = {
  groupId: string;
  topicEpoch: number;
  createActionId: string | null;
  jobId: string;
  attemptSeq: number;
  sessionGen: number;
  beforeThreadId: string | null;
  observedUserId: string | null;
  observedFirstAssistantId: string | null;
  observedTailId: string | null;
  observedTailRole: string | null;
  observedAssistantIds?: string[];
  awaitingUnsubmittedCleanup?: boolean;
};

export type LedgerDiskSnapshot = {
  topicEpochs: Record<string, number>;
  threads: PersistedFormalThreadJson[];
  placeholders: PersistedPlaceholderJson[];
};

export type StopButtonCustomSpec = {
  label?: string | null;
  title?: string | null;
  testId?: string | null;
  disabled?: boolean;
  ariaDisabled?: string | null;
  hidden?: boolean;
  subElements?: Array<{ tagName: string; textContent?: string; ariaLabel?: string; title?: string }>;
};

export function createEndToEndFlowHarness(opts?: {
  accountId?: string;
  initialPathname?: string;
  initialHistory?: Array<{ id: string; role: "user" | "assistant"; text: string }>;
  defaultGroupId?: string;
  defaultBoundUrl?: string | null;
  mainChatThreadIds?: string[];
  siteEvidenceMode?: "auto_on_submit" | "manual";
}) {
  const accountId = opts?.accountId ?? "acc1";
  const siteEvidenceMode = opts?.siteEvidenceMode ?? "auto_on_submit";
  const mainChatThreadIds = new Set<string>(opts?.mainChatThreadIds ?? []);
  const evidenceBook = new MockSiteEvidenceBook();
  const activeObservers = new Set<{ target: MiniEl | null; cb: () => void }>();
  function notifyDomMutated(node: MiniEl | null) {
    if (!node || activeObservers.size === 0) return;
    for (const obs of [...activeObservers]) {
      if (obs.target && obs.target.contains(node)) {
        try {
          obs.cb();
        } catch {
          // ignore observer callback error
        }
      }
    }
  }

  class MiniEl {
    tagName: string;
    nodeType = 1;
    id = "";
    className = "";
    attrs: Record<string, string> = {};
    children: MiniEl[] = [];
    parentElement: MiniEl | null = null;
    private _textValue = "";
    value?: string;
    private _disabled = false;
    readOnly = false;
    isConnected = true;
    private _rect = { left: 20, top: 20, right: 760, bottom: 80, width: 740, height: 60 };
    private listeners: Array<{ type: string; fn: (ev: any) => void; capture: boolean; once: boolean }> = [];
    onNativeClick?: () => void;

    constructor(tagName: string, attrs: Record<string, string> = {}, rect?: Partial<MiniEl["rect"]>) {
      this.tagName = tagName.toUpperCase();
      this.attrs = { ...attrs };
      if (attrs.id) this.id = attrs.id;
      if (attrs.class) this.className = attrs.class;
      if (rect) this._rect = { ...this._rect, ...rect };
    }

    get textValue(): string {
      return this._textValue;
    }

    set textValue(v: string) {
      this._textValue = v;
      notifyDomMutated(this);
    }

    get disabled(): boolean {
      return this._disabled;
    }

    set disabled(v: boolean) {
      this._disabled = v;
      notifyDomMutated(this);
    }

    get rect() {
      return this._rect;
    }

    set rect(v: { left: number; top: number; right: number; bottom: number; width: number; height: number }) {
      this._rect = v;
      notifyDomMutated(this);
    }

    appendChild(child: MiniEl): MiniEl {
      child.parentElement = this;
      child.isConnected = true;
      this.children.push(child);
      notifyDomMutated(this);
      return child;
    }

    removeChild(child: MiniEl): void {
      const idx = this.children.indexOf(child);
      if (idx >= 0) {
        this.children.splice(idx, 1);
        child.parentElement = null;
        child.isConnected = false;
        notifyDomMutated(this);
      }
    }

    clearChildren(): void {
      for (const c of this.children) {
        c.parentElement = null;
        c.isConnected = false;
      }
      this.children = [];
      notifyDomMutated(this);
    }

    get innerText(): string {
      if (this.children.length === 0) return this._textValue;
      return this.children.map((c) => c.innerText).filter(Boolean).join("\n");
    }

    set innerText(v: string) {
      this._textValue = v;
      this.children = [];
      notifyDomMutated(this);
    }

    get textContent(): string {
      return this.innerText;
    }

    set textContent(v: string) {
      this.innerText = v;
    }

    getBoundingClientRect() {
      return this._rect;
    }

    checkVisibility() {
      return this.isConnected && this._rect.width > 0 && this._rect.height > 0;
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
      notifyDomMutated(this);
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

    addEventListener(type: string, fn: (ev: any) => void, optsArg?: boolean | { capture?: boolean; once?: boolean }) {
      const capture = typeof optsArg === "boolean" ? optsArg : Boolean(optsArg?.capture);
      const once = typeof optsArg === "object" && optsArg !== null ? Boolean(optsArg.once) : false;
      this.listeners.push({ type, fn, capture, once });
    }

    removeEventListener(type: string, fn: (ev: any) => void, optsArg?: boolean | { capture?: boolean; once?: boolean }) {
      const capture = typeof optsArg === "boolean" ? optsArg : Boolean(optsArg?.capture);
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
    new MiniEl(
      "TEXTAREA",
      { id: "prompt-textarea", placeholder: "Message Muse" },
      { left: 20, top: 660, right: 760, bottom: 720, width: 740, height: 60 }
    )
  );
  composer.value = "";
  const sendBtn = form.appendChild(
    new MiniEl(
      "BUTTON",
      { "data-testid": "send-button", "aria-label": "Send", type: "submit" },
      { left: 770, top: 670, right: 820, bottom: 710, width: 50, height: 40 }
    )
  );

  const submittedPrompts: string[] = [];
  let composerInjections = 0;
  const origSetDesc = {
    set(v: string) {
      if (v) composerInjections++;
      composer.value = v;
    },
  };

  // Simulated server-side pending receipt for `auto_on_submit` mode (never used in `manual` mode):
  let inFlightAttemptContext: {
    operation: SubmitOperationKey;
    createActionId: string | null;
    formalTidAtSend: string | null;
    baselineIdsAtSend: Set<string>;
  } | null = null;
  let pendingAutoServerSubmission: {
    operation: SubmitOperationKey;
    createActionId: string | null;
    formalTidAtSend: string | null;
    baselineIdsAtSend: Set<string>;
    assignedUserId: string | null;
  } | null = null;

  let onAfterSendClickHook: (() => void) | null = null;

  sendBtn.onNativeClick = () => {
    submittedPrompts.push(composer.value ?? "");
    composer.value = "";
    if (siteEvidenceMode === "auto_on_submit" && inFlightAttemptContext) {
      pendingAutoServerSubmission = {
        operation: { ...inFlightAttemptContext.operation },
        createActionId: inFlightAttemptContext.createActionId,
        formalTidAtSend: inFlightAttemptContext.formalTidAtSend,
        baselineIdsAtSend: new Set(inFlightAttemptContext.baselineIdsAtSend),
        assignedUserId: null,
      };
    }
    onAfterSendClickHook?.();
  };

  function setSendButtonState(optsBtn: { visible?: boolean; disabled?: boolean; ariaDisabled?: string | null }) {
    if (optsBtn.visible !== undefined) {
      sendBtn.rect = optsBtn.visible
        ? { left: 770, top: 670, right: 820, bottom: 710, width: 50, height: 40 }
        : { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 };
    }
    if (optsBtn.disabled !== undefined) {
      sendBtn.disabled = optsBtn.disabled;
    }
    if (optsBtn.ariaDisabled !== undefined) {
      if (optsBtn.ariaDisabled === null) {
        delete sendBtn.attrs["aria-disabled"];
        notifyDomMutated(sendBtn);
      } else {
        sendBtn.setAttribute("aria-disabled", optsBtn.ariaDisabled);
      }
    }
  }

  function maybeAutoAssignServerSubmission(userRowId: string) {
    if (siteEvidenceMode !== "auto_on_submit" || !pendingAutoServerSubmission) return;
    const cleanUid = userRowId.trim();
    if (!cleanUid || pendingAutoServerSubmission.baselineIdsAtSend.has(cleanUid)) return;
    if (pendingAutoServerSubmission.assignedUserId === null) {
      pendingAutoServerSubmission.assignedUserId = cleanUid;
    }
    if (pendingAutoServerSubmission.assignedUserId !== cleanUid) return;
    const curTid = extractFormalTid(location.pathname) ?? pendingAutoServerSubmission.formalTidAtSend;
    if (curTid) {
      evidenceBook.recordSubmission(
        pendingAutoServerSubmission.operation,
        curTid,
        cleanUid,
        pendingAutoServerSubmission.createActionId
      );
      pendingAutoServerSubmission = null;
    }
  }

  function setComposerVisible(visible: boolean) {
    composer.rect = visible
      ? { left: 20, top: 660, right: 760, bottom: 720, width: 740, height: 60 }
      : { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 };
  }

  function clearFeed() {
    feed.clearChildren();
  }

  function createStopButtonEl(spec?: StopButtonCustomSpec): { btn: MiniEl; getClicks: () => number } {
    const attrs: Record<string, string> = {};
    const label = spec?.label !== undefined ? spec.label : "Stop generating";
    if (label !== null) attrs["aria-label"] = label;
    if (spec?.title) attrs["title"] = spec.title;
    if (spec?.testId) attrs["data-testid"] = spec.testId;
    if (spec?.ariaDisabled) attrs["aria-disabled"] = spec.ariaDisabled;
    const rect = spec?.hidden
      ? { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 }
      : { left: 680, top: 30, right: 720, bottom: 62, width: 40, height: 32 };
    const btn = new MiniEl("BUTTON", attrs, rect);
    btn.disabled = Boolean(spec?.disabled);
    for (const sub of spec?.subElements ?? []) {
      const subAttrs: Record<string, string> = {};
      if (sub.ariaLabel) subAttrs["aria-label"] = sub.ariaLabel;
      if (sub.title) subAttrs["title"] = sub.title;
      const child = btn.appendChild(new MiniEl(sub.tagName, subAttrs));
      if (sub.textContent) child.textValue = sub.textContent;
    }
    let clicks = 0;
    btn.onNativeClick = () => {
      clicks++;
    };
    return { btn, getClicks: () => clicks };
  }

  function mountUserRow(id: string, text: string, optsRow?: { skipAutoEvidence?: boolean }): MiniEl {
    const r = feed.appendChild(new MiniEl("ARTICLE", { "data-message-id": id, "data-message-role": "user" }));
    const p = r.appendChild(new MiniEl("P"));
    p.textValue = text;
    if (!optsRow?.skipAutoEvidence) {
      maybeAutoAssignServerSubmission(id);
    }
    return r;
  }

  function mountAssistantRow(
    id: string,
    text: string,
    withStopButton: boolean | StopButtonCustomSpec = false
  ): {
    rowEl: MiniEl;
    stopClicks: () => number;
    removeStopButton: () => void;
    addStopButton: (spec?: StopButtonCustomSpec) => () => number;
    updateText: (t: string) => void;
  } {
    const r = feed.appendChild(new MiniEl("ARTICLE", { "data-message-id": id, "data-message-role": "assistant" }));
    const prose = r.appendChild(new MiniEl("DIV", { class: "prose" }));
    prose.textValue = text;
    let totalClicks = 0;
    const stopBtns: MiniEl[] = [];
    const addStopButton = (spec?: StopButtonCustomSpec) => {
      const created = createStopButtonEl(spec);
      let localClicks = 0;
      created.btn.onNativeClick = () => {
        localClicks++;
        totalClicks++;
      };
      r.appendChild(created.btn);
      stopBtns.push(created.btn);
      return () => localClicks;
    };
    if (withStopButton) {
      addStopButton(typeof withStopButton === "object" ? withStopButton : undefined);
    }
    return {
      rowEl: r,
      stopClicks: () => totalClicks,
      removeStopButton: () => {
        for (const b of stopBtns.splice(0, stopBtns.length)) {
          r.removeChild(b);
        }
      },
      addStopButton,
      updateText: (t: string) => {
        prose.textValue = t;
      },
    };
  }

  function removeMessageRow(id: string): boolean {
    const target = feed.children.find((c) => c.getAttribute("data-message-id") === id);
    if (!target) return false;
    feed.removeChild(target);
    return true;
  }

  function insertAssistantRowBefore(id: string, text: string, beforeId: string): MiniEl {
    const r = new MiniEl("ARTICLE", { "data-message-id": id, "data-message-role": "assistant" });
    const prose = r.appendChild(new MiniEl("DIV", { class: "prose" }));
    prose.textValue = text;
    r.parentElement = feed;
    r.isConnected = true;
    const idx = feed.children.findIndex((c) => c.getAttribute("data-message-id") === beforeId);
    if (idx >= 0) feed.children.splice(idx, 0, r);
    else feed.children.push(r);
    return r;
  }

  function mountNewChatButton(optsBtn?: {
    label?: string;
    visible?: boolean;
    onClick?: () => void;
  }): {
    btnEl: MiniEl;
    getClicks: () => number;
    setVisible: (v: boolean) => void;
  } {
    const rect =
      optsBtn?.visible === false
        ? { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 }
        : { left: 20, top: 8, right: 160, bottom: 40, width: 140, height: 32 };
    const btn = new MiniEl(
      "BUTTON",
      {
        "data-testid": "new-side-chat",
        "aria-label": optsBtn?.label ?? "+ 副聊天室",
      },
      rect
    );
    btn.textValue = optsBtn?.label ?? "+ 副聊天室";
    let clicks = 0;
    btn.onNativeClick = () => {
      clicks++;
      optsBtn?.onClick?.();
    };
    body.appendChild(btn);
    return {
      btnEl: btn,
      getClicks: () => clicks,
      setVisible: (v: boolean) => {
        btn.rect = v
          ? { left: 20, top: 8, right: 160, bottom: 40, width: 140, height: 32 }
          : { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 };
      },
    };
  }

  function mountUnscopedStopButton(spec?: StopButtonCustomSpec): { btnEl: MiniEl; stopClicks: () => number; remove: () => void } {
    const created = createStopButtonEl(spec);
    form.appendChild(created.btn);
    return {
      btnEl: created.btn,
      stopClicks: created.getClicks,
      remove: () => form.removeChild(created.btn),
    };
  }

  function replaceMessageRowInPlace(
    targetId: string,
    newSpec: {
      id: string;
      role: "user" | "assistant";
      text: string;
      withStopButton?: boolean | StopButtonCustomSpec;
    }
  ): { rowEl: MiniEl; stopClicks: () => number } | null {
    const idx = feed.children.findIndex((c) => c.getAttribute("data-message-id") === targetId);
    if (idx < 0) return null;
    const oldEl = feed.children[idx];
    oldEl.parentElement = null;
    oldEl.isConnected = false;

    const r = new MiniEl("ARTICLE", { "data-message-id": newSpec.id, "data-message-role": newSpec.role });
    let totalClicks = 0;
    if (newSpec.role === "user") {
      const p = r.appendChild(new MiniEl("P"));
      p.textValue = newSpec.text;
    } else {
      const prose = r.appendChild(new MiniEl("DIV", { class: "prose" }));
      prose.textValue = newSpec.text;
      if (newSpec.withStopButton) {
        const created = createStopButtonEl(
          typeof newSpec.withStopButton === "object" ? newSpec.withStopButton : undefined
        );
        created.btn.onNativeClick = () => {
          totalClicks++;
        };
        r.appendChild(created.btn);
      }
    }
    r.parentElement = feed;
    r.isConnected = true;
    feed.children.splice(idx, 1, r);
    notifyDomMutated(feed);
    return {
      rowEl: r,
      stopClicks: () => totalClicks,
    };
  }

  function enableAutoComposerGeneratingOnSubmit(defaultSpec?: StopButtonCustomSpec) {
    let currentStopBtn: MiniEl | null = null;
    let currentBtnClicks = 0;
    let totalStopClicks = 0;

    const mountComposerStop = (specArg?: StopButtonCustomSpec) => {
      const effectiveSpec: StopButtonCustomSpec = specArg ?? defaultSpec ?? {
        label: "停止生成",
        testId: "stop-generating-button",
      };
      const created = createStopButtonEl(effectiveSpec);
      let thisBtnClicks = 0;
      created.btn.onNativeClick = () => {
        thisBtnClicks++;
        currentBtnClicks = thisBtnClicks;
        totalStopClicks++;
      };
      currentBtnClicks = 0;
      currentStopBtn = created.btn;
      form.appendChild(created.btn);
      return { btnEl: created.btn, getClicks: () => thisBtnClicks };
    };

    const transitionToGenerating = (specArg?: StopButtonCustomSpec) => {
      setSendButtonState({ visible: false });
      if (currentStopBtn && currentStopBtn.parentElement === form) {
        form.removeChild(currentStopBtn);
      }
      return mountComposerStop(specArg);
    };

    const transitionToIdle = () => {
      if (currentStopBtn && currentStopBtn.parentElement === form) {
        form.removeChild(currentStopBtn);
      }
      currentStopBtn = null;
      setSendButtonState({ visible: true, disabled: false, ariaDisabled: null });
    };

    const replaceStopButtonInPlace = (specArg?: StopButtonCustomSpec) => {
      const prev = currentStopBtn;
      const next = mountComposerStop(specArg);
      if (prev && prev.parentElement === form) {
        form.removeChild(prev);
      }
      return next;
    };

    onAfterSendClickHook = () => {
      transitionToGenerating();
    };

    return {
      getCurrentStopClicks: () => currentBtnClicks,
      getTotalStopClicks: () => totalStopClicks,
      getCurrentButtonEl: () => currentStopBtn,
      transitionToIdle,
      transitionToGenerating,
      replaceStopButtonInPlace,
      mountExtraComposerStopButton: (extraSpec?: StopButtonCustomSpec) =>
        mountUnscopedStopButton(extraSpec ?? { label: "停止生成", testId: "stop-generating-button" }),
      disableAuto: () => {
        onAfterSendClickHook = null;
      },
    };
  }

  const initHistory = opts?.initialHistory ?? [
    { id: "hq", role: "user" as const, text: "历史问题" },
    { id: "ha", role: "assistant" as const, text: "历史回答" },
  ];
  for (const rowSpec of initHistory) {
    if (rowSpec.role === "user") mountUserRow(rowSpec.id, rowSpec.text, { skipAutoEvidence: true });
    else mountAssistantRow(rowSpec.id, rowSpec.text);
  }

  const document = {
    title: "Muse",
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

  const startPathname = opts?.initialPathname ?? "/thread/side_private";
  const location = {
    protocol: "https:",
    hostname: "muse.ai",
    pathname: startPathname,
    search: "",
    hash: "",
    origin: "https://muse.ai",
    href: `https://muse.ai${startPathname}`,
  };

  const pendingTimers: Array<() => void> = [];
  const streamCalls: Array<{ url: string; body: string; signal?: AbortSignal }> = [];
  const windowListeners: Array<{ type: string; fn: (ev: any) => void }> = [];
  let viewId = 1;
  let docRevision = 1;
  let currentAccountGen = 1;
  let clockOffsetMs = 0;

  function currentSource(): SourceRef {
    return { viewId, docRevision, generation: currentAccountGen };
  }

  function docBindingOf(src: SourceRef = currentSource()): string {
    return `doc-${src.viewId}-${src.docRevision}`;
  }

  function createBaseHistory() {
    const applyUrl = (url?: string | URL | null) => {
      if (url !== undefined && url !== null) {
        const u = new URL(String(url), location.origin);
        location.pathname = u.pathname;
        location.search = u.search;
        location.hash = u.hash;
        location.href = u.href;
      }
    };
    return {
      pushState(_state: any, _title: string, url?: string | URL | null) {
        applyUrl(url);
      },
      replaceState(_state: any, _title: string, url?: string | URL | null) {
        applyUrl(url);
      },
    };
  }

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
    __museGroupSession: { epoch: 1, blocked: false, binding: docBindingOf() },
    __museInvalidatedThroughGen: 0,
    getSelection: () => null,
    history: createBaseHistory(),
    addEventListener: (type: string, fn: (ev: any) => void) => {
      windowListeners.push({ type, fn });
    },
    removeEventListener: (type: string, fn: (ev: any) => void) => {
      const idx = windowListeners.findIndex((l) => l.type === type && l.fn === fn);
      if (idx >= 0) windowListeners.splice(idx, 1);
    },
    dispatchEvent: (ev: { type: string }) => {
      for (const l of [...windowListeners]) {
        if (l.type === ev.type) {
          try {
            l.fn(ev);
          } catch {
            // ignore
          }
        }
      }
      return true;
    },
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
    class FakeMutationObserver {
      private entry: { target: MiniEl | null; cb: () => void };
      constructor(cb: () => void) {
        this.entry = { target: null, cb };
      }
      observe(target: MiniEl) {
        this.entry.target = target;
        activeObservers.add(this.entry);
      }
      disconnect() {
        activeObservers.delete(this.entry);
      }
    }
    const FakeDate: any = function (...args: any[]) {
      return args.length === 0 ? new Date(Date.now() + clockOffsetMs) : new (Date as any)(...args);
    };
    FakeDate.now = () => Date.now() + clockOffsetMs;
    const textareaProto = {};
    Object.defineProperty(textareaProto, "value", {
      set: origSetDesc.set,
      configurable: true,
    });
    return {
      window,
      history: window.history,
      document,
      location,
      URL,
      Date: FakeDate,
      AbortController,
      MutationObserver: FakeMutationObserver,
      getComputedStyle: () => ({ display: "block", visibility: "visible", opacity: "1" }),
      HTMLTextAreaElement: { prototype: textareaProto },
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

  const defaultGroupId = opts?.defaultGroupId ?? "g1";
  const topicEpochsByGroup = new Map<string, number>();
  const groupBoundUrls = new Map<string, string | null>();
  const initialBound = opts?.defaultBoundUrl !== undefined ? opts.defaultBoundUrl : "https://muse.ai/thread/side_private";
  groupBoundUrls.set(defaultGroupId, initialBound);

  const threadsById = new Map<string, PersistedFormalThreadJson>();
  const placeholdersBySlot = new Map<string, PersistedPlaceholderJson>();
  const runtimeLeases = new Map<
    string,
    {
      groupId: string;
      topicEpoch: number;
      jobId: string;
      attemptSeq: number;
      source: SourceRef;
      exclusiveViewUnbroken: boolean;
    }
  >();
  const firstSendPermitsBySlot = new Map<
    string,
    {
      operation: CreateOperationKey;
      target: CreationTarget;
      beforeThreadId: string | null;
    }
  >();
  const pendingCreateBySlot = new Map<string, CreateOperationKey>();
  const runtimeSentPrompts = new Map<string, string>();
  const groupContextSynced = new Map<string, string>();

  // Runtime-only reusable one-time targeted stop request state (mirrors GroupSession.PendingTurnLedger):
  const initialSendSourcesByOp = new Map<string, SourceRef>();
  const activeStopRequestsByOp = new Map<
    string,
    {
      requestId: string;
      slotKey: string;
      operation: SubmitOperationKey;
      source: SourceRef;
      composerDisqualified: boolean;
      snapshot: TargetedStopSnapshotJson;
    }
  >();
  const permanentlyInvalidatedStopOps = new Set<string>();
  const consumedStopRequestIds = new Set<string>();
  let nextStopRequestSeq = 1;

  function opStopKey(op: SubmitOperationKey): string {
    return `${op.accountId}::${op.groupId}::${op.topicEpoch}::${op.sessionGen}::${op.jobId}#${op.attemptSeq}`;
  }

  function invalidateTargetedStopRequestForOp(op: SubmitOperationKey, permanent = true) {
    const key = opStopKey(op);
    const existing = activeStopRequestsByOp.get(key);
    if (existing) {
      consumedStopRequestIds.add(existing.requestId);
      activeStopRequestsByOp.delete(key);
    }
    if (permanent) {
      permanentlyInvalidatedStopOps.add(key);
    }
  }

  function slotKey(groupId: string, topicEpoch = topicEpochsByGroup.get(groupId) ?? 0): string {
    return `${accountId}::${groupId}::${topicEpoch}`;
  }

  function topicEpochOf(groupId = defaultGroupId): number {
    return topicEpochsByGroup.get(groupId) ?? 0;
  }

  if (initialBound) {
    const tid = extractFormalTid(initialBound);
    if (tid) {
      threadsById.set(tid, {
        threadId: tid,
        ownerGroupId: defaultGroupId,
        ownerTopicEpoch: 0,
        retired: false,
        confirmedBoundary: null,
        pendingAttempt: null,
      });
    }
  }

  let diskSaveShouldFail = false;
  function snapshotLedger(): LedgerDiskSnapshot {
    const epochsObj: Record<string, number> = {};
    for (const [g, ep] of topicEpochsByGroup.entries()) epochsObj[g] = ep;
    const diskThreads = Array.from(threadsById.values()).map((t) => {
      if (!t.pendingAttempt || t.pendingAttempt.awaitingUnsubmittedCleanup) {
        return { ...t, pendingAttempt: null };
      }
      const { awaitingUnsubmittedCleanup: _runtimeOnly, ...persistedPending } = t.pendingAttempt;
      return { ...t, pendingAttempt: persistedPending };
    });
    const diskPlaceholders = Array.from(placeholdersBySlot.values())
      .filter((p) => !p.awaitingUnsubmittedCleanup)
      .map((p) => {
        const { awaitingUnsubmittedCleanup: _runtimeOnly, ...persistedPh } = p;
        return persistedPh;
      });
    return JSON.parse(
      JSON.stringify({
        topicEpochs: epochsObj,
        threads: diskThreads,
        placeholders: diskPlaceholders,
      })
    );
  }

  let lastSavedDiskJson = JSON.stringify(snapshotLedger());

  function noteSnapshotPersisted() {
    for (const t of threadsById.values()) {
      if (t.pendingAttempt?.awaitingUnsubmittedCleanup) {
        const lk = `${t.pendingAttempt.jobId}#${t.pendingAttempt.attemptSeq}`;
        runtimeLeases.delete(lk);
        runtimeSentPrompts.delete(lk);
        t.pendingAttempt = null;
      }
    }
    for (const [sk, p] of [...placeholdersBySlot.entries()]) {
      if (p.awaitingUnsubmittedCleanup) {
        const lk = `${p.jobId}#${p.attemptSeq}`;
        runtimeLeases.delete(lk);
        runtimeSentPrompts.delete(lk);
        placeholdersBySlot.delete(sk);
      }
    }
  }

  function persistLedger(): boolean {
    if (diskSaveShouldFail) return false;
    lastSavedDiskJson = JSON.stringify(snapshotLedger());
    noteSnapshotPersisted();
    return true;
  }

  function setRoutePath(pathname: string, isNavigation = true) {
    if (activeTask?.boundFormalTid) {
      const nextTid = extractFormalTid(pathname);
      if (nextTid !== activeTask.boundFormalTid) {
        invalidateTargetedStopRequestForOp(
          {
            accountId,
            groupId: activeTask.groupId,
            topicEpoch: activeTask.topicEpoch,
            sessionGen: activeTask.sessionGen,
            jobId: activeTask.jobId,
            attemptSeq: activeTask.attemptSeq,
          },
          true
        );
      }
    }
    if (isNavigation) {
      location.pathname = pathname;
      location.href = `https://muse.ai${pathname}`;
      docRevision++;
      window.__museGroupSession = { epoch: docRevision, blocked: false, binding: docBindingOf() };
      for (const lease of runtimeLeases.values()) {
        lease.exclusiveViewUnbroken = false;
      }
      for (const [key, req] of [...activeStopRequestsByOp.entries()]) {
        if (!sameSource(req.source, currentSource())) {
          consumedStopRequestIds.add(req.requestId);
          activeStopRequestsByOp.delete(key);
        }
      }
      firstSendPermitsBySlot.clear();
      pendingCreateBySlot.clear();
    } else {
      window.history.pushState({}, "", pathname);
      if (siteEvidenceMode === "auto_on_submit" && pendingAutoServerSubmission?.assignedUserId) {
        maybeAutoAssignServerSubmission(pendingAutoServerSubmission.assignedUserId);
      }
    }
  }

  function startStream(
    userMessageId?: string,
    prompt = "同一句话",
    threadId = extractFormalTid(location.pathname) ?? "side_private",
    historyRows: Array<{ id: string; role: string; content: string }> = [
      { id: "hq", role: "user", content: "历史问题" },
      { id: "ha", role: "assistant", content: "历史回答" },
    ]
  ) {
    if (userMessageId) {
      maybeAutoAssignServerSubmission(userMessageId);
    }
    const payload: Record<string, any> = {
      thread_id: threadId,
      prompt,
      messages: [
        ...historyRows,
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

  function simulatePageReload(nextPathname?: string) {
    if (nextPathname && activeTask?.boundFormalTid && extractFormalTid(nextPathname) !== activeTask.boundFormalTid) {
      invalidateTargetedStopRequestForOp(
        {
          accountId,
          groupId: activeTask.groupId,
          topicEpoch: activeTask.topicEpoch,
          sessionGen: activeTask.sessionGen,
          jobId: activeTask.jobId,
          attemptSeq: activeTask.attemptSeq,
        },
        true
      );
    }
    docRevision++;
    if (nextPathname) {
      location.pathname = nextPathname;
      location.href = `https://muse.ai${nextPathname}`;
    }
    for (const lease of runtimeLeases.values()) {
      lease.exclusiveViewUnbroken = false;
    }
    for (const [key, req] of [...activeStopRequestsByOp.entries()]) {
      if (!sameSource(req.source, currentSource())) {
        consumedStopRequestIds.add(req.requestId);
        activeStopRequestsByOp.delete(key);
      }
    }
    firstSendPermitsBySlot.clear();
    pendingCreateBySlot.clear();
    activeObservers.clear();
    windowListeners.length = 0;
    delete window.__museGroupJobs;
    delete window.__museCancelGroupJobs;
    delete window.__museGroupStreams;
    delete window.__museStopRouteWatcherInstalled;
    delete window.__museConsumedStopRequestIds;
    window.history = createBaseHistory();
    window.fetch = baseFetch;
    window.__museGroupSession = { epoch: docRevision, blocked: false, binding: docBindingOf() };
    vm.runInNewContext(streamTrackerInitScript, makeVmGlobals());
  }

  function boundaryAssistantChain(b: PersistedBoundaryJson | null): string[] {
    if (!b || b.tailRole !== "assistant") return [];
    const out: string[] = [];
    const raw = b.assistantIds && b.assistantIds.length > 0 ? b.assistantIds : [b.firstAssistantId ?? "", b.tailId];
    for (const id of [b.firstAssistantId ?? "", ...raw, b.tailId]) {
      const c = id.trim();
      if (c && c !== b.userId && !out.includes(c)) out.push(c);
    }
    return out;
  }

  function boundaryRequiredIds(b: PersistedBoundaryJson | null): string[] {
    if (!b) return [];
    const out: string[] = [];
    const chain = boundaryAssistantChain(b);
    const fallbackTail = b.tailRole === "assistant" && chain.length === 0 ? [b.firstAssistantId ?? "", b.tailId] : [];
    for (const id of [b.userId, ...chain, ...fallbackTail]) {
      const c = id.trim();
      if (c && !out.includes(c)) out.push(c);
    }
    return out;
  }

  function boundaryAllTurnIds(b: PersistedBoundaryJson | null): Set<string> {
    if (!b) return new Set();
    return new Set([b.userId, ...boundaryAssistantChain(b), ...boundaryRequiredIds(b)]);
  }

  function resolveContiguousChain(
    userId: string,
    firstAssistantId: string | null | undefined,
    tailRowId: string,
    tailRowRole: string,
    turnAssistantIds?: string[] | null
  ): { isAssistant: boolean; firstId: string | null; tailId: string; tailRole: "user" | "assistant"; chain: string[] } | null {
    const cleanUser = userId.trim();
    if (!cleanUser) return null;
    const cleanFirst = (firstAssistantId ?? "").trim();
    const cleanTail = (tailRowId ?? "").trim();
    const roleNorm = (tailRowRole ?? "").trim().toLowerCase();

    if (Array.isArray(turnAssistantIds)) {
      const sanitized = sanitizePageOrderIds(turnAssistantIds);
      if (!sanitized || sanitized.includes(cleanUser)) return null;
      if (sanitized.length === 0) {
        if (roleNorm === "assistant" && cleanTail && cleanTail !== cleanUser) return null;
        return { isAssistant: false, firstId: null, tailId: cleanUser, tailRole: "user", chain: [] };
      }
      const first = sanitized[0];
      const last = sanitized[sanitized.length - 1];
      if (cleanFirst && cleanFirst !== first) return null;
      if (cleanTail && roleNorm === "assistant" && cleanTail !== last) return null;
      return { isAssistant: true, firstId: first, tailId: last, tailRole: "assistant", chain: sanitized };
    }

    const incomingIsAsst = roleNorm === "assistant" && Boolean(cleanTail) && cleanTail !== cleanUser;
    if (!incomingIsAsst) {
      return { isAssistant: false, firstId: null, tailId: cleanUser, tailRole: "user", chain: [] };
    }
    const effFirst = cleanFirst || cleanTail;
    if (effFirst === cleanUser) return null;
    const chain = effFirst === cleanTail ? [effFirst] : [effFirst, cleanTail];
    return { isAssistant: true, firstId: effFirst, tailId: cleanTail, tailRole: "assistant", chain };
  }

  type ActiveTaskState = {
    jobId: string;
    attemptSeq: number;
    groupId: string;
    topicEpoch: number;
    promptText: string;
    expectedPath: string;
    boundThreadUrl: string | null;
    boundFormalTid: string | null;
    preSendProbedIds: string[];
    sentBaselineIds: string[];
    sessionGen: number;
    awaitingReloadRecovery: boolean;
    lastRealText: string;
    lastFrameLedgerConfirmed: boolean;
  };

  let activeTask: ActiveTaskState | null = null;
  let lastStoppedTask: ActiveTaskState | null = null;
  let nextJobSeq = 1;
  let nextCreateSeq = 1;
  let probeShouldFail = false;
  const displayedAnswers: string[] = [];
  const persistedAnswers: string[] = [];

  function switchDedicatedViewToGroup(groupId: string, targetPathname: string, bindGroupToTarget = false) {
    const ep = topicEpochOf(groupId);
    for (const lease of runtimeLeases.values()) {
      if (lease.groupId !== groupId || lease.topicEpoch !== ep) lease.exclusiveViewUnbroken = false;
    }
    for (const [key, req] of [...activeStopRequestsByOp.entries()]) {
      if (req.slotKey !== slotKey(groupId, ep)) {
        consumedStopRequestIds.add(req.requestId);
        activeStopRequestsByOp.delete(key);
        permanentlyInvalidatedStopOps.add(key);
      }
    }
    for (const sk of [...firstSendPermitsBySlot.keys()]) {
      if (sk !== slotKey(groupId, ep)) firstSendPermitsBySlot.delete(sk);
    }
    for (const sk of [...pendingCreateBySlot.keys()]) {
      if (sk !== slotKey(groupId, ep)) pendingCreateBySlot.delete(sk);
    }
    pendingAutoServerSubmission = null;
    setRoutePath(targetPathname, true);
    if (bindGroupToTarget) {
      const tid = extractFormalTid(targetPathname);
      if (tid) {
        groupBoundUrls.set(groupId, `https://muse.ai${targetPathname}`);
        if (!threadsById.has(tid)) {
          threadsById.set(tid, {
            threadId: tid,
            ownerGroupId: groupId,
            ownerTopicEpoch: ep,
            retired: false,
            confirmedBoundary: null,
            pendingAttempt: null,
          });
          persistLedger();
        }
      }
    }
  }

  function advanceTopicEpoch(groupId = defaultGroupId): boolean {
    const oldEp = topicEpochOf(groupId);
    const newEp = oldEp + 1;
    const prevSnap = snapshotLedger();
    topicEpochsByGroup.set(groupId, newEp);
    for (const t of threadsById.values()) {
      if (t.ownerGroupId === groupId && t.ownerTopicEpoch <= oldEp) {
        t.retired = true;
      }
    }
    for (const [sk, ph] of placeholdersBySlot.entries()) {
      if (ph.groupId === groupId && ph.topicEpoch <= oldEp) placeholdersBySlot.delete(sk);
    }
    groupBoundUrls.set(groupId, null);
    if (!persistLedger()) {
      restoreFromSnapshotObj(prevSnap);
      return false;
    }
    for (const [lk, lease] of runtimeLeases.entries()) {
      if (lease.groupId === groupId && lease.topicEpoch <= oldEp) runtimeLeases.delete(lk);
    }
    for (const [key, req] of [...activeStopRequestsByOp.entries()]) {
      if (req.operation.groupId === groupId && req.operation.topicEpoch <= oldEp) {
        consumedStopRequestIds.add(req.requestId);
        activeStopRequestsByOp.delete(key);
        permanentlyInvalidatedStopOps.add(key);
      }
    }
    for (const sk of [...firstSendPermitsBySlot.keys()]) {
      if (sk.startsWith(`${accountId}::${groupId}::`)) firstSendPermitsBySlot.delete(sk);
    }
    for (const sk of [...pendingCreateBySlot.keys()]) {
      if (sk.startsWith(`${accountId}::${groupId}::`)) pendingCreateBySlot.delete(sk);
    }
    if (activeTask?.groupId === groupId) activeTask = null;
    return true;
  }

  function restoreFromSnapshotObj(parsed: LedgerDiskSnapshot) {
    topicEpochsByGroup.clear();
    for (const [g, ep] of Object.entries(parsed.topicEpochs ?? {})) {
      topicEpochsByGroup.set(g, ep);
    }
    threadsById.clear();
    for (const t of parsed.threads) threadsById.set(t.threadId, JSON.parse(JSON.stringify(t)));
    placeholdersBySlot.clear();
    for (const p of parsed.placeholders) {
      placeholdersBySlot.set(slotKey(p.groupId, p.topicEpoch), JSON.parse(JSON.stringify(p)));
    }
  }

  function simulateConfigGenerationBump() {
    currentAccountGen++;
    window.__museInvalidatedThroughGen = currentAccountGen - 1;
    runtimeLeases.clear();
    for (const [key, req] of [...activeStopRequestsByOp.entries()]) {
      consumedStopRequestIds.add(req.requestId);
      activeStopRequestsByOp.delete(key);
      permanentlyInvalidatedStopOps.add(key);
    }
    firstSendPermitsBySlot.clear();
    pendingCreateBySlot.clear();
    activeTask = null;
    simulatePageReload();
    window.__museInvalidatedThroughGen = currentAccountGen - 1;
  }

  function simulateProcessRestartFromDisk() {
    const parsed: LedgerDiskSnapshot = JSON.parse(lastSavedDiskJson);
    restoreFromSnapshotObj(parsed);
    runtimeLeases.clear();
    initialSendSourcesByOp.clear();
    activeStopRequestsByOp.clear();
    permanentlyInvalidatedStopOps.clear();
    consumedStopRequestIds.clear();
    firstSendPermitsBySlot.clear();
    pendingCreateBySlot.clear();
    runtimeSentPrompts.clear();
    viewId++;
    activeTask = null;
    lastStoppedTask = null;
    simulatePageReload();
  }

  function probeCurrentPage(): {
    ok: boolean;
    messageIds: string[];
    messageRows: Array<{ id: string; role: string }>;
    hasDuplicateMessageIds: boolean;
    pathname: string;
    url: string;
    hasComposer: boolean;
    loggedOut: boolean;
  } {
    if (probeShouldFail) {
      return {
        ok: false,
        messageIds: [],
        messageRows: [],
        hasDuplicateMessageIds: false,
        pathname: location.pathname,
        url: location.href,
        hasComposer: false,
        loggedOut: false,
      };
    }
    const raw = vm.runInNewContext(renderProbeJs(), makeVmGlobals());
    const obj = JSON.parse(raw);
    const messageRows: Array<{ id: string; role: string }> = Array.isArray(obj.messageRows)
      ? obj.messageRows.map((r: any) => ({
          id: String(r?.id ?? "").trim(),
          role: String(r?.role ?? "").trim().toLowerCase(),
        }))
      : [];
    return {
      ok: Boolean(obj.ok),
      messageIds: Array.isArray(obj.messageIds) ? obj.messageIds : [],
      messageRows,
      hasDuplicateMessageIds: Boolean(obj.hasDuplicateMessageIds),
      pathname: String(obj.pathname || location.pathname),
      url: String(obj.url || location.href),
      hasComposer: Boolean(obj.hasComposer),
      loggedOut: Boolean(obj.loggedOut),
    };
  }

  function activeFormalThreadIdForSlot(groupId: string, topicEpoch: number): string | null {
    for (const t of threadsById.values()) {
      if (!t.retired && t.ownerGroupId === groupId && t.ownerTopicEpoch === topicEpoch) {
        return t.threadId;
      }
    }
    return null;
  }

  function canClaimNewFormalThread(
    groupId: string,
    topicEpoch: number,
    threadId: string,
    beforeThreadId: string | null
  ): boolean {
    const cleanTid = threadId.trim();
    if (!cleanTid || !extractFormalTid(`/thread/${cleanTid}`)) return false;
    if (beforeThreadId && cleanTid === beforeThreadId.trim()) return false;
    if (mainChatThreadIds.has(cleanTid)) return false;
    if (activeFormalThreadIdForSlot(groupId, topicEpoch) !== null) return false;
    return !threadsById.has(cleanTid);
  }

  function hasValidFirstSendPermit(
    groupId: string,
    topicEpoch: number,
    target: CreationTarget,
    src: SourceRef
  ): boolean {
    const sk = slotKey(groupId, topicEpoch);
    const permit = firstSendPermitsBySlot.get(sk);
    if (!permit) return false;
    if (
      permit.operation.accountId !== accountId ||
      permit.operation.groupId !== groupId ||
      permit.operation.topicEpoch !== topicEpoch ||
      permit.operation.sessionGen !== currentAccountGen ||
      !sameSource(permit.operation.source, src)
    ) {
      return false;
    }
    if (target.kind === "direct_formal") {
      if (permit.target.kind !== "direct_formal" || permit.target.threadId !== target.threadId) return false;
      const st = threadsById.get(target.threadId);
      return Boolean(
        st &&
          !st.retired &&
          st.ownerGroupId === groupId &&
          st.ownerTopicEpoch === topicEpoch &&
          st.confirmedBoundary === null &&
          st.pendingAttempt === null
      );
    }
    return (
      permit.target.kind === "dedicated_placeholder" &&
      activeFormalThreadIdForSlot(groupId, topicEpoch) === null &&
      !placeholdersBySlot.has(sk)
    );
  }

  function validatePreSendDomHistory(params: {
    rows: Array<{ id: string; role: string }>;
    requiredBoundary: PersistedBoundaryJson | null;
    allowKnownEmpty: boolean;
  }): boolean {
    const seen = new Set<string>();
    const pageIds: string[] = [];
    for (const r of params.rows) {
      const cid = String(r.id ?? "").trim();
      const role = String(r.role ?? "").trim().toLowerCase();
      if (!cid || (role !== "user" && role !== "assistant")) return false;
      if (seen.has(cid)) return false;
      seen.add(cid);
      pageIds.push(cid);
    }
    if (pageIds.length === 0) {
      return params.allowKnownEmpty && params.requiredBoundary === null;
    }
    if (!params.requiredBoundary) return true;
    const b = params.requiredBoundary;
    const reqIds = boundaryRequiredIds(b);
    if (!isOrderedSubsequence(reqIds, pageIds)) return false;
    const uIdx = pageIds.indexOf(b.userId);
    if (uIdx < 0) return false;
    if (b.tailRole === "assistant") {
      const chain = boundaryAssistantChain(b);
      if (chain.length === 0) return false;
      for (let offset = 0; offset < chain.length; offset++) {
        const expectedIdx = uIdx + 1 + offset;
        if (expectedIdx >= pageIds.length || pageIds[expectedIdx] !== chain[offset]) return false;
        if (params.rows[expectedIdx].role !== "assistant") return false;
      }
      return params.rows[uIdx].role === "user";
    }
    return b.tailId === b.userId && params.rows[uIdx].role === "user";
  }

  function evaluateCreationGate(params: {
    groupId: string;
    topicEpoch: number;
    createActionId: string;
    beforeThreadId: string | null;
    initialSource?: SourceRef;
  }):
    | { decision: "bound_direct"; threadId: string }
    | { decision: "permitted_placeholder"; createActionId: string }
    | { decision: "wait_read_only" }
    | { decision: "rejected"; reason: string } {
    const curSrc = currentSource();
    const initSrc = params.initialSource ?? curSrc;
    const sk = slotKey(params.groupId, params.topicEpoch);
    if (activeFormalThreadIdForSlot(params.groupId, params.topicEpoch) !== null || placeholdersBySlot.has(sk)) {
      pendingCreateBySlot.delete(sk);
      return { decision: "rejected", reason: "slot_already_bound_or_pending" };
    }
    const existingPendingCreate = pendingCreateBySlot.get(sk);
    const op: CreateOperationKey = {
      accountId,
      groupId: params.groupId,
      topicEpoch: params.topicEpoch,
      sessionGen: currentAccountGen,
      createActionId: params.createActionId,
      source: initSrc,
    };
    if (existingPendingCreate) {
      if (existingPendingCreate.sessionGen !== currentAccountGen || !sameSource(existingPendingCreate.source, curSrc)) {
        pendingCreateBySlot.delete(sk);
        return { decision: "rejected", reason: "creation_source_changed" };
      }
      if (!sameCreateOp(existingPendingCreate, op)) {
        // Reject conflicting/late create action WITHOUT clearing the active valid registration!
        return { decision: "rejected", reason: "creation_action_conflict" };
      }
    }
    if (!sameSource(curSrc, initSrc)) {
      return { decision: "rejected", reason: "creation_source_changed" };
    }
    const rawCandidateTid = extractFormalTid(location.pathname);
    const candidateTid =
      rawCandidateTid && params.beforeThreadId && rawCandidateTid === params.beforeThreadId.trim()
        ? null
        : rawCandidateTid;
    const ev = evidenceBook.readCreation({
      operation: op,
      currentSource: curSrc,
      currentPathname: location.pathname,
      candidateFormalThreadId: candidateTid,
    });
    if (ev.kind === "unknown") return { decision: "wait_read_only" };
    if (ev.kind === "mismatch") {
      pendingCreateBySlot.delete(sk);
      return { decision: "rejected", reason: "creation_evidence_mismatch" };
    }
    if (ev.target.kind === "direct_formal") {
      const newTid = ev.target.threadId;
      if (!canClaimNewFormalThread(params.groupId, params.topicEpoch, newTid, params.beforeThreadId)) {
        pendingCreateBySlot.delete(sk);
        return { decision: "rejected", reason: "creation_target_excluded" };
      }
      const prevSnap = snapshotLedger();
      threadsById.set(newTid, {
        threadId: newTid,
        ownerGroupId: params.groupId,
        ownerTopicEpoch: params.topicEpoch,
        retired: false,
        confirmedBoundary: null,
        pendingAttempt: null,
      });
      if (!persistLedger()) {
        restoreFromSnapshotObj(prevSnap);
        return { decision: "rejected", reason: "ledger_save_failed" };
      }
      pendingCreateBySlot.delete(sk);
      const boundUrl = `https://muse.ai/thread/${newTid}`;
      groupBoundUrls.set(params.groupId, boundUrl);
      firstSendPermitsBySlot.set(sk, {
        operation: op,
        target: { kind: "direct_formal", threadId: newTid },
        beforeThreadId: params.beforeThreadId,
      });
      return { decision: "bound_direct", threadId: newTid };
    }
    if (!isPlaceholderRoutePath(location.pathname)) {
      return { decision: "wait_read_only" };
    }
    pendingCreateBySlot.delete(sk);
    firstSendPermitsBySlot.set(sk, {
      operation: op,
      target: { kind: "dedicated_placeholder" },
      beforeThreadId: params.beforeThreadId,
    });
    return { decision: "permitted_placeholder", createActionId: op.createActionId };
  }

  /**
   * Mirrors `AppController.runSingleMemberTurn` pre-click creation flow:
   * 1. Pre-registers `(createActionId, initialSource)` BEFORE clicking new-chat.
   * 2. Retries clicking ONLY when explicitly un-triggered (`ok === true && clicked === false`).
   * 3. Once triggered, waits read-only on that single action; aborts immediately on source change or `mismatch`.
   */
  async function runPreClickCreationFlow(params?: {
    groupId?: string;
    createActionId?: string;
    maxClickAttempts?: number;
    maxWaitPolls?: number;
    onWaitPoll?: (pollIndex: number, operation: CreateOperationKey) => void | Promise<void>;
  }): Promise<{
    confirmed: boolean;
    createActionId: string;
    operation: CreateOperationKey;
    boundThreadId: string | null;
    failReason?: string;
  }> {
    const groupId = params?.groupId ?? defaultGroupId;
    const topicEpoch = topicEpochOf(groupId);
    const sk = slotKey(groupId, topicEpoch);
    const initialSrc = currentSource();
    const beforeThreadId = extractFormalTid(location.pathname);
    const createActionId = params?.createActionId ?? `create_${nextCreateSeq++}`;
    const operation: CreateOperationKey = {
      accountId,
      groupId,
      topicEpoch,
      sessionGen: currentAccountGen,
      createActionId,
      source: initialSrc,
    };

    if (
      activeFormalThreadIdForSlot(groupId, topicEpoch) !== null ||
      placeholdersBySlot.has(sk) ||
      pendingCreateBySlot.has(sk)
    ) {
      return {
        confirmed: false,
        createActionId,
        operation,
        boundThreadId: null,
        failReason: "slot_already_bound_or_pending",
      };
    }
    pendingCreateBySlot.set(sk, operation);

    const maxClicks = Math.max(1, Math.min(4, params?.maxClickAttempts ?? 4));
    let clickTriggered = false;
    for (let clickAttempt = 0; clickAttempt < maxClicks; clickAttempt++) {
      if (!sameSource(currentSource(), initialSrc)) {
        pendingCreateBySlot.delete(sk);
        return {
          confirmed: false,
          createActionId,
          operation,
          boundThreadId: null,
          failReason: "source_changed_before_click",
        };
      }
      const clickRaw = vm.runInNewContext(renderNewThreadClickJs(), makeVmGlobals());
      const clickObj = JSON.parse(clickRaw);
      const explicitlyUntriggered = clickObj.ok === true && clickObj.clicked === false;
      if (!explicitlyUntriggered) {
        clickTriggered = true;
        break;
      }
    }

    if (!clickTriggered) {
      pendingCreateBySlot.delete(sk);
      return {
        confirmed: false,
        createActionId,
        operation,
        boundThreadId: null,
        failReason: "new_chat_button_not_found",
      };
    }

    const maxPolls = Math.max(1, Math.min(12, params?.maxWaitPolls ?? 6));
    for (let pollIdx = 0; pollIdx < maxPolls; pollIdx++) {
      if (params?.onWaitPoll) {
        await params.onWaitPoll(pollIdx, operation);
      }
      if (!sameSource(currentSource(), initialSrc)) {
        pendingCreateBySlot.delete(sk);
        return {
          confirmed: false,
          createActionId,
          operation,
          boundThreadId: null,
          failReason: "creation_source_changed",
        };
      }
      const p = probeCurrentPage();
      if (!p.ok) continue;
      const gate = evaluateCreationGate({
        groupId,
        topicEpoch,
        createActionId,
        beforeThreadId,
        initialSource: initialSrc,
      });
      if (gate.decision === "bound_direct") {
        return {
          confirmed: true,
          createActionId,
          operation,
          boundThreadId: gate.threadId,
        };
      }
      if (gate.decision === "permitted_placeholder") {
        return {
          confirmed: true,
          createActionId,
          operation,
          boundThreadId: null,
        };
      }
      if (gate.decision === "rejected") {
        pendingCreateBySlot.delete(sk);
        return {
          confirmed: false,
          createActionId,
          operation,
          boundThreadId: null,
          failReason: gate.reason,
        };
      }
    }

    pendingCreateBySlot.delete(sk);
    return {
      confirmed: false,
      createActionId,
      operation,
      boundThreadId: null,
      failReason: "creation_evidence_unknown",
    };
  }

  async function attemptSend(
    promptText: string,
    sendOpts?: {
      groupId?: string;
      confirmedNewThreadPath?: string;
      createActionId?: string;
      beforeThreadId?: string | null;
      stopDuringRetryWait?: boolean;
      maxAttempts?: number;
      onBeforeAttempt?: (attemptSeq: number) => void | Promise<void>;
      onBetweenProbeAndSend?: (attemptSeq: number) => void | Promise<void>;
      dropScriptReturnOnAttempt?: number;
      failPostSubmitSaveOnAttempt?: number;
      failUnsubmittedCleanupSaveOnAttempt?: number;
      sharedContext?: string;
      useContextSyncAssembly?: boolean;
    }
  ): Promise<{ sent: boolean; jobId?: string; attemptSeq?: number; sentByteLength?: number; blockedReason?: string }> {
    const groupId = sendOpts?.groupId ?? defaultGroupId;
    const topicEpoch = topicEpochOf(groupId);
    const sk = slotKey(groupId, topicEpoch);
    for (const lease of runtimeLeases.values()) {
      if (lease.groupId !== groupId || lease.topicEpoch !== topicEpoch) lease.exclusiveViewUnbroken = false;
    }
    for (const key of [...firstSendPermitsBySlot.keys()]) {
      if (key !== sk) firstSendPermitsBySlot.delete(key);
    }
    for (const key of [...pendingCreateBySlot.keys()]) {
      if (key !== sk) pendingCreateBySlot.delete(key);
    }

    let boundUrl = groupBoundUrls.get(groupId) ?? null;
    let boundTid = extractFormalTid(boundUrl);

    // 1. Pre-navigation placeholder reconciliation check:
    const existingPh = placeholdersBySlot.get(sk);
    if (existingPh) {
      const lk = `${existingPh.jobId}#${existingPh.attemptSeq}`;
      if (existingPh.awaitingUnsubmittedCleanup) {
        placeholdersBySlot.delete(sk);
        if (!persistLedger()) {
          placeholdersBySlot.set(sk, existingPh);
          return { sent: false, blockedReason: "cleanup_persist_failed" };
        }
        runtimeLeases.delete(lk);
        runtimeSentPrompts.delete(lk);
      } else {
        const lease = runtimeLeases.get(lk);
        const src = currentSource();
        const leaseIntact = Boolean(
          lease &&
            sameSource(lease.source, src) &&
            existingPh.sessionGen === currentAccountGen &&
            lease.exclusiveViewUnbroken &&
            existingPh.observedUserId === null
        );
        const curTid = extractFormalTid(location.pathname);
        const phOp: SubmitOperationKey = {
          accountId,
          groupId,
          topicEpoch,
          sessionGen: existingPh.sessionGen,
          jobId: existingPh.jobId,
          attemptSeq: existingPh.attemptSeq,
        };
        let verifiedPhUserId = "";
        if (curTid && existingPh.createActionId) {
          const subEv = evidenceBook.readSubmission({
            operation: phOp,
            expectedFormalThreadId: curTid,
            expectedCreateActionId: existingPh.createActionId,
          });
          if (subEv.kind === "verified") verifiedPhUserId = subEv.record.userId;
        }
        const recObj = JSON.parse(
          vm.runInNewContext(
            renderReconcileJs({
              jobId: existingPh.jobId,
              expectedPath: curTid ? location.pathname : "",
              sessionGen: currentAccountGen,
              baselineMessageIds: [],
              knownEmptyThread: true,
              sameDocumentSource: leaseIntact,
              exclusiveLeaseIntact: leaseIntact,
              verifiedUserId: verifiedPhUserId,
            }),
            makeVmGlobals()
          )
        );
        if (recObj.status === "revoked_before_submit" && leaseIntact) {
          placeholdersBySlot.delete(sk);
          runtimeLeases.delete(lk);
          runtimeSentPrompts.delete(lk);
          if (!persistLedger()) {
            placeholdersBySlot.set(sk, existingPh);
            return { sent: false, blockedReason: "ledger_save_failed" };
          }
        } else if (
          recObj.status === "confirmed_in_dom" &&
          curTid &&
          recObj.currentThreadId === curTid &&
          recObj.confirmedUserId &&
          recObj.confirmedUserId === verifiedPhUserId &&
          existingPh.createActionId &&
          canClaimNewFormalThread(groupId, topicEpoch, curTid, existingPh.beforeThreadId)
        ) {
          if (existingPh.observedUserId && existingPh.observedUserId !== recObj.confirmedUserId) {
            return { sent: false, blockedReason: "placeholder_ownership_unsettled" };
          }
          const origPrompt = runtimeSentPrompts.get(lk);
          if (origPrompt && isComparableProse(origPrompt) && isComparableProse(recObj.observedUserText)) {
            if (normalizeComparableProse(recObj.observedUserText) !== origPrompt) {
              return { sent: false, blockedReason: "placeholder_ownership_unsettled" };
            }
          }
          const resolved = resolveContiguousChain(
            recObj.confirmedUserId,
            recObj.firstAssistantId,
            recObj.tailRowId,
            recObj.tailRowRole,
            recObj.turnAssistantIds
          );
          if (!resolved) {
            return { sent: false, blockedReason: "placeholder_ownership_unsettled" };
          }
          const prevSnap = snapshotLedger();
          threadsById.set(curTid, {
            threadId: curTid,
            ownerGroupId: groupId,
            ownerTopicEpoch: topicEpoch,
            retired: false,
            confirmedBoundary: {
              jobId: existingPh.jobId,
              userId: recObj.confirmedUserId,
              firstAssistantId: resolved.firstId,
              tailId: resolved.tailId,
              tailRole: resolved.tailRole,
              assistantIds: resolved.chain,
            },
            pendingAttempt: null,
          });
          placeholdersBySlot.delete(sk);
          if (!persistLedger()) {
            restoreFromSnapshotObj(prevSnap);
            return { sent: false, blockedReason: "ledger_save_failed" };
          }
          runtimeLeases.delete(lk);
          runtimeSentPrompts.delete(lk);
          firstSendPermitsBySlot.delete(sk);
          boundUrl = `https://muse.ai${location.pathname}`;
          boundTid = curTid;
          groupBoundUrls.set(groupId, boundUrl);
        } else {
          return { sent: false, blockedReason: "placeholder_ownership_unsettled" };
        }
      }
    }

    // 2. Ownership & 4-branch Creation Gate:
    let activeCreateActionId: string | null = null;
    if (boundTid) {
      if (mainChatThreadIds.has(boundTid)) {
        return { sent: false, blockedReason: "ownership_conflict" };
      }
      const existingThread = threadsById.get(boundTid);
      if (
        existingThread &&
        (existingThread.retired || existingThread.ownerGroupId !== groupId || existingThread.ownerTopicEpoch !== topicEpoch)
      ) {
        return { sent: false, blockedReason: "ownership_conflict" };
      }
      if (!existingThread) {
        const snapBefore = snapshotLedger();
        threadsById.set(boundTid, {
          threadId: boundTid,
          ownerGroupId: groupId,
          ownerTopicEpoch: topicEpoch,
          retired: false,
          confirmedBoundary: null,
          pendingAttempt: null,
        });
        if (!persistLedger()) {
          restoreFromSnapshotObj(snapBefore);
          return { sent: false, blockedReason: "ledger_save_failed" };
        }
      }
      // Compatibility helper when legacy test passes explicit `confirmedNewThreadPath` on an empty bound thread in auto_on_submit mode:
      if (
        siteEvidenceMode === "auto_on_submit" &&
        sendOpts?.confirmedNewThreadPath &&
        extractFormalTid(sendOpts.confirmedNewThreadPath) === boundTid
      ) {
        const st = threadsById.get(boundTid)!;
        if (!st.confirmedBoundary && !st.pendingAttempt && !firstSendPermitsBySlot.has(sk)) {
          const autoAct = sendOpts.createActionId ?? `auto_create_${nextCreateSeq++}`;
          const op: CreateOperationKey = {
            accountId,
            groupId,
            topicEpoch,
            sessionGen: currentAccountGen,
            createActionId: autoAct,
            source: currentSource(),
          };
          evidenceBook.recordDirectCreation(op, boundTid);
          firstSendPermitsBySlot.set(sk, {
            operation: op,
            target: { kind: "direct_formal", threadId: boundTid },
            beforeThreadId: sendOpts.beforeThreadId ?? null,
          });
        }
      }
    } else {
      const src = currentSource();
      const retainedPhPermit = firstSendPermitsBySlot.get(sk);
      if (
        retainedPhPermit &&
        hasValidFirstSendPermit(groupId, topicEpoch, { kind: "dedicated_placeholder" }, src) &&
        isPlaceholderRoutePath(location.pathname)
      ) {
        activeCreateActionId = retainedPhPermit.operation.createActionId;
      } else {
        const actionId = sendOpts?.createActionId ?? `create_${nextCreateSeq++}`;
        if (siteEvidenceMode === "auto_on_submit" && sendOpts?.createActionId === undefined) {
          const curTid = extractFormalTid(location.pathname);
          const probe = probeCurrentPage();
          if (!curTid && isPlaceholderRoutePath(location.pathname)) {
            evidenceBook.recordPlaceholderCreation({
              accountId,
              groupId,
              topicEpoch,
              sessionGen: currentAccountGen,
              createActionId: actionId,
              source: src,
            });
          } else if (
            curTid &&
            !threadsById.has(curTid) &&
            !mainChatThreadIds.has(curTid) &&
            probe.ok &&
            probe.messageRows.length === 0 &&
            Boolean(sendOpts?.confirmedNewThreadPath)
          ) {
            evidenceBook.recordDirectCreation(
              {
                accountId,
                groupId,
                topicEpoch,
                sessionGen: currentAccountGen,
                createActionId: actionId,
                source: src,
              },
              curTid
            );
          }
        }
        const gate = evaluateCreationGate({
          groupId,
          topicEpoch,
          createActionId: actionId,
          beforeThreadId: sendOpts?.beforeThreadId ?? null,
        });
        if (gate.decision === "bound_direct") {
          boundTid = gate.threadId;
          boundUrl = groupBoundUrls.get(groupId) ?? `https://muse.ai${location.pathname}`;
        } else if (gate.decision === "permitted_placeholder") {
          activeCreateActionId = gate.createActionId;
        } else if (gate.decision === "wait_read_only") {
          return { sent: false, blockedReason: "creation_evidence_unknown" };
        } else {
          return { sent: false, blockedReason: gate.reason };
        }
      }
    }

    const expectedPath = boundUrl ? new URL(boundUrl).pathname : location.pathname;

    // 3. Formal pending-turn reconciliation before send:
    if (boundTid) {
      const threadState = threadsById.get(boundTid)!;
      if (threadState.pendingAttempt) {
        const pending = threadState.pendingAttempt;
        const lk = `${pending.jobId}#${pending.attemptSeq}`;
        if (pending.awaitingUnsubmittedCleanup) {
          threadState.pendingAttempt = null;
          if (!persistLedger()) {
            threadState.pendingAttempt = pending;
            return { sent: false, blockedReason: "cleanup_persist_failed" };
          }
          runtimeLeases.delete(lk);
          runtimeSentPrompts.delete(lk);
        } else {
          const lease = runtimeLeases.get(lk);
          const src = currentSource();
          const leaseIntact = Boolean(
            lease &&
              sameSource(lease.source, src) &&
              pending.sessionGen === currentAccountGen &&
              lease.exclusiveViewUnbroken
          );
          const pendingOp: SubmitOperationKey = {
            accountId,
            groupId,
            topicEpoch,
            sessionGen: pending.sessionGen,
            jobId: pending.jobId,
            attemptSeq: pending.attemptSeq,
          };
          const subEv = evidenceBook.readSubmission({
            operation: pendingOp,
            expectedFormalThreadId: boundTid,
            expectedCreateActionId: null,
          });
          const verifiedUid = subEv.kind === "verified" ? subEv.record.userId : "";

          const recRaw = vm.runInNewContext(
            renderReconcileJs({
              jobId: pending.jobId,
              expectedPath,
              sessionGen: currentAccountGen,
              baselineMessageIds: pending.baselineIds,
              knownEmptyThread: pending.knownEmptyThread,
              sameDocumentSource: leaseIntact,
              exclusiveLeaseIntact: leaseIntact,
              verifiedUserId: verifiedUid,
            }),
            makeVmGlobals()
          );
          const recObj = JSON.parse(recRaw);

          if (recObj.status === "revoked_before_submit" && leaseIntact) {
            threadState.pendingAttempt = null;
            runtimeLeases.delete(lk);
            runtimeSentPrompts.delete(lk);
            if (!persistLedger()) {
              threadState.pendingAttempt = pending;
              return { sent: false, blockedReason: "ledger_save_failed" };
            }
          } else if (
            recObj.status === "confirmed_in_dom" &&
            subEv.kind === "verified" &&
            recObj.currentThreadId === boundTid &&
            recObj.confirmedUserId &&
            recObj.confirmedUserId === subEv.record.userId
          ) {
            const prevB = threadState.confirmedBoundary;
            if (
              prevB &&
              (!isOrderedSubsequence(boundaryRequiredIds(prevB), pending.baselineIds) ||
                !isOrderedSubsequence(boundaryAssistantChain(prevB), pending.baselineIds))
            ) {
              return { sent: false, blockedReason: "pending_turn_unsettled" };
            }
            const origPrompt = runtimeSentPrompts.get(lk);
            if (origPrompt && isComparableProse(origPrompt) && isComparableProse(recObj.observedUserText)) {
              if (normalizeComparableProse(recObj.observedUserText) !== origPrompt) {
                return { sent: false, blockedReason: "pending_turn_unsettled" };
              }
            }
            const forbidden = new Set([...pending.baselineIds, ...boundaryAllTurnIds(prevB)]);
            if (forbidden.has(recObj.confirmedUserId)) {
              return { sent: false, blockedReason: "pending_turn_unsettled" };
            }
            const resolved = resolveContiguousChain(
              recObj.confirmedUserId,
              recObj.firstAssistantId,
              recObj.tailRowId,
              recObj.tailRowRole,
              recObj.turnAssistantIds
            );
            if (!resolved || resolved.chain.some((aid) => forbidden.has(aid))) {
              return { sent: false, blockedReason: "pending_turn_unsettled" };
            }
            threadState.confirmedBoundary = {
              jobId: pending.jobId,
              userId: recObj.confirmedUserId,
              firstAssistantId: resolved.firstId,
              tailId: resolved.tailId,
              tailRole: resolved.tailRole,
              assistantIds: resolved.chain,
            };
            threadState.pendingAttempt = null;
            if (!persistLedger()) {
              threadState.confirmedBoundary = prevB;
              threadState.pendingAttempt = pending;
              return { sent: false, blockedReason: "ledger_save_failed" };
            }
            runtimeLeases.delete(lk);
            runtimeSentPrompts.delete(lk);
            firstSendPermitsBySlot.delete(sk);
          } else {
            return { sent: false, blockedReason: "pending_turn_unsettled" };
          }
        }
      }
    }

    // 4. Context-synced web prompt assembly (`134 -> 9` UTF-8 bytes when useContextSyncAssembly is enabled):
    const syncKey = `${groupId}::muse:${accountId}`;
    const ctxText = (sendOpts?.sharedContext ?? "").trim();
    const fp = `ctx:${ctxText}|epoch:${topicEpoch}`;
    const effectiveWebPrompt = sendOpts?.useContextSyncAssembly
      ? buildSwiftCompatibleWebPrompt({
          rawQuestion: promptText,
          sharedContext: ctxText,
          includeKnowledge: groupContextSynced.get(syncKey) !== fp,
        })
      : promptText;
    const sentByteLength = Buffer.byteLength(effectiveWebPrompt, "utf8");

    // 5. Real multi-attempt send loop (`attemptSeq = 0, 1, ...`) with unconditional page re-probe and pre-send validation:
    const jobId = `job_${nextJobSeq++}`;
    const threadState = boundTid ? threadsById.get(boundTid)! : null;
    const requiredBaselineIds = boundaryRequiredIds(threadState?.confirmedBoundary ?? null);
    const priorRowId = threadState?.confirmedBoundary?.tailId ?? "";
    const priorRowRole = threadState?.confirmedBoundary?.tailRole ?? "";
    const maxAttempts = Math.max(1, Math.min(20, sendOpts?.maxAttempts ?? 1));

    let lastStatus = "error";
    for (let attemptSeq = 0; attemptSeq < maxAttempts; attemptSeq++) {
      if (sendOpts?.onBeforeAttempt) {
        await sendOpts.onBeforeAttempt(attemptSeq);
      }

      // If previous attempt was explicitly unsubmitted and cleanup write failed, ONLY retry cleanup persistence:
      if (boundTid && threadState?.pendingAttempt?.awaitingUnsubmittedCleanup) {
        const latched = threadState.pendingAttempt;
        threadState.pendingAttempt = null;
        if (!persistLedger()) {
          threadState.pendingAttempt = latched;
          lastStatus = "cleanup_persist_failed";
          if (attemptSeq + 1 < maxAttempts) continue;
          return { sent: false, jobId, attemptSeq, blockedReason: "cleanup_persist_failed" };
        }
      } else if (!boundTid && placeholdersBySlot.get(sk)?.awaitingUnsubmittedCleanup) {
        const latchedPh = placeholdersBySlot.get(sk)!;
        placeholdersBySlot.delete(sk);
        if (!persistLedger()) {
          placeholdersBySlot.set(sk, latchedPh);
          lastStatus = "cleanup_persist_failed";
          if (attemptSeq + 1 < maxAttempts) continue;
          return { sent: false, jobId, attemptSeq, blockedReason: "cleanup_persist_failed" };
        }
      }

      const sendSrc = currentSource();
      // Rule 3: unconditionally re-read the page on EVERY attempt; distinguish probe failure from verified empty thread!
      const probe = probeCurrentPage();
      if (!probe.ok) {
        lastStatus = "retry_soon";
        if (sendOpts?.stopDuringRetryWait) {
          return { sent: false, jobId, attemptSeq, blockedReason: "stopped_during_retry_soon_wait" };
        }
        if (attemptSeq + 1 < maxAttempts) continue;
        return { sent: false, jobId, attemptSeq, blockedReason: "retry_soon" };
      }
      if (probe.hasDuplicateMessageIds) {
        return { sent: false, jobId, attemptSeq, blockedReason: "duplicate_dom_message_ids" };
      }
      if (boundTid) {
        const probedTid = extractFormalTid(probe.pathname) ?? extractFormalTid(probe.url);
        if (probedTid !== boundTid) {
          lastStatus = "retry_soon";
          if (sendOpts?.stopDuringRetryWait) {
            return { sent: false, jobId, attemptSeq, blockedReason: "stopped_during_retry_soon_wait" };
          }
          if (attemptSeq + 1 < maxAttempts) continue;
          return { sent: false, jobId, attemptSeq, blockedReason: "retry_soon" };
        }
      } else if (!isPlaceholderRoutePath(probe.pathname)) {
        lastStatus = "retry_soon";
        if (sendOpts?.stopDuringRetryWait) {
          return { sent: false, jobId, attemptSeq, blockedReason: "stopped_during_retry_soon_wait" };
        }
        if (attemptSeq + 1 < maxAttempts) continue;
        return { sent: false, jobId, attemptSeq, blockedReason: "retry_soon" };
      }

      let confirmedNewThreadPath = "";
      let preSendHistoryValid = false;
      if (boundTid && threadState) {
        const permitValid = hasValidFirstSendPermit(
          groupId,
          topicEpoch,
          { kind: "direct_formal", threadId: boundTid },
          sendSrc
        );
        if (permitValid) {
          confirmedNewThreadPath = expectedPath;
        }
        preSendHistoryValid = validatePreSendDomHistory({
          rows: probe.messageRows,
          requiredBoundary: threadState.confirmedBoundary,
          allowKnownEmpty: permitValid,
        });
      } else {
        const phPermitValid =
          Boolean(activeCreateActionId) &&
          hasValidFirstSendPermit(groupId, topicEpoch, { kind: "dedicated_placeholder" }, sendSrc);
        if (!phPermitValid) {
          return { sent: false, jobId, attemptSeq, blockedReason: "missing_placeholder_first_send_permit" };
        }
        preSendHistoryValid = probe.messageRows.length === 0;
      }

      if (!preSendHistoryValid) {
        lastStatus = "retry_soon";
        if (sendOpts?.stopDuringRetryWait) {
          return { sent: false, jobId, attemptSeq, blockedReason: "stopped_during_retry_soon_wait" };
        }
        if (attemptSeq + 1 < maxAttempts) continue;
        return { sent: false, jobId, attemptSeq, blockedReason: "retry_soon" };
      }

      const sanitizedProbed = probe.messageRows.map((r) => r.id);
      const expectedBaselineRows = probe.messageRows.map((r) => ({ id: r.id, role: r.role }));

      const lk = `${jobId}#${attemptSeq}`;
      if (boundTid && threadState) {
        const prevPending = threadState.pendingAttempt;
        // Rule 3: strictly preserve actual page order (`sanitizedProbed`); NEVER prepend `requiredBaselineIds`!
        threadState.pendingAttempt = {
          jobId,
          attemptSeq,
          sessionGen: currentAccountGen,
          baselineIds: [...sanitizedProbed],
          knownEmptyThread: Boolean(confirmedNewThreadPath) && sanitizedProbed.length === 0 && !threadState.confirmedBoundary,
        };
        if (!persistLedger()) {
          threadState.pendingAttempt = prevPending;
          return { sent: false, jobId, attemptSeq, blockedReason: "ledger_save_failed" };
        }
      } else {
        const prevPh = placeholdersBySlot.get(sk);
        placeholdersBySlot.set(sk, {
          groupId,
          topicEpoch,
          createActionId: activeCreateActionId,
          jobId,
          attemptSeq,
          sessionGen: currentAccountGen,
          beforeThreadId: sendOpts?.beforeThreadId ?? null,
          observedUserId: null,
          observedFirstAssistantId: null,
          observedTailId: null,
          observedTailRole: null,
          observedAssistantIds: [],
        });
        if (!persistLedger()) {
          if (prevPh) placeholdersBySlot.set(sk, prevPh);
          else placeholdersBySlot.delete(sk);
          return { sent: false, jobId, attemptSeq, blockedReason: "ledger_save_failed" };
        }
      }

      for (const [key, req] of [...activeStopRequestsByOp.entries()]) {
        if (req.slotKey === sk) {
          consumedStopRequestIds.add(req.requestId);
          activeStopRequestsByOp.delete(key);
          permanentlyInvalidatedStopOps.add(key);
        }
      }

      const attemptOp: SubmitOperationKey = {
        accountId,
        groupId,
        topicEpoch,
        sessionGen: currentAccountGen,
        jobId,
        attemptSeq,
      };
      initialSendSourcesByOp.set(opStopKey(attemptOp), { ...sendSrc });

      runtimeLeases.set(lk, {
        groupId,
        topicEpoch,
        jobId,
        attemptSeq,
        source: sendSrc,
        exclusiveViewUnbroken: true,
      });
      const normSent = normalizeComparableProse(effectiveWebPrompt);
      if (normSent) runtimeSentPrompts.set(lk, normSent);

      inFlightAttemptContext = {
        operation: attemptOp,
        createActionId: activeCreateActionId,
        formalTidAtSend: boundTid,
        baselineIdsAtSend: new Set([...sanitizedProbed, ...requiredBaselineIds]),
      };

      if (sendOpts?.onBetweenProbeAndSend) {
        await sendOpts.onBetweenProbeAndSend(attemptSeq);
      }

      const sendRaw = vm.runInNewContext(
        renderSendJs({
          jobId,
          promptText: effectiveWebPrompt,
          expectedPath,
          sessionGen: currentAccountGen,
          priorRowId,
          priorRowRole,
          requiredBaselineIds,
          expectedBaselineRows,
          confirmedNewThreadPath,
          submitSpec: {
            accountId,
            groupId,
            topicEpoch,
            sessionGen: currentAccountGen,
            jobId,
            attemptSeq,
            documentBinding: docBindingOf(sendSrc),
            expectedThreadId: boundTid ?? "",
            createActionId: activeCreateActionId ?? "",
          },
        }),
        makeVmGlobals()
      );
      await new Promise((r) => setImmediate(r)); // queue trySubmit timer without firing yet

      // Simulate dropped script return (`nil` receipt after calling evaluateJavaScript):
      if (sendOpts?.dropScriptReturnOnAttempt === attemptSeq) {
        firstSendPermitsBySlot.delete(sk);
        runtimeLeases.delete(lk);
        activeTask = null;
        return { sent: false, jobId, attemptSeq, sentByteLength, blockedReason: "delivery_unknown" };
      }

      const sendObj = JSON.parse(sendRaw);
      if (!sendObj.ok) {
        lastStatus = String(sendObj.status || "error");
        if (lastStatus !== "delivery_unknown") {
          const canRetrySend = lastStatus === "no_composer" || lastStatus === "retry_soon";
          if (!canRetrySend) {
            firstSendPermitsBySlot.delete(sk);
          }
          runtimeLeases.delete(lk);
          runtimeSentPrompts.delete(lk);

          const prevFailFlag = diskSaveShouldFail;
          if (sendOpts?.failUnsubmittedCleanupSaveOnAttempt === attemptSeq) {
            diskSaveShouldFail = true;
          }
          let cleanupSaved = true;
          if (boundTid && threadState?.pendingAttempt?.jobId === jobId && threadState.pendingAttempt.attemptSeq === attemptSeq) {
            const latchedPending = { ...threadState.pendingAttempt, awaitingUnsubmittedCleanup: true };
            threadState.pendingAttempt = null;
            cleanupSaved = persistLedger();
            if (!cleanupSaved) {
              threadState.pendingAttempt = latchedPending;
            }
          } else if (!boundTid) {
            const ph = placeholdersBySlot.get(sk);
            if (ph && ph.jobId === jobId && ph.attemptSeq === attemptSeq && ph.observedUserId === null) {
              const latchedPh = { ...ph, awaitingUnsubmittedCleanup: true };
              placeholdersBySlot.delete(sk);
              cleanupSaved = persistLedger();
              if (!cleanupSaved) {
                placeholdersBySlot.set(sk, latchedPh);
              }
            }
          }
          diskSaveShouldFail = prevFailFlag;

          activeTask = null;
          if (!canRetrySend) {
            return { sent: false, jobId, attemptSeq, blockedReason: lastStatus };
          }
          if (sendOpts?.stopDuringRetryWait) {
            return { sent: false, jobId, attemptSeq, blockedReason: `stopped_during_${lastStatus}_wait` };
          }
          if (!cleanupSaved) {
            lastStatus = "cleanup_persist_failed";
            if (attemptSeq + 1 < maxAttempts) continue;
            return { sent: false, jobId, attemptSeq, blockedReason: "cleanup_persist_failed" };
          }
          if (attemptSeq + 1 < maxAttempts) {
            continue;
          }
          return { sent: false, jobId, attemptSeq, blockedReason: lastStatus };
        }
        firstSendPermitsBySlot.delete(sk);
        runtimeLeases.delete(lk);
        activeTask = null;
        return { sent: false, jobId, attemptSeq, blockedReason: "delivery_unknown" };
      }

      // `sendObj.ok === true`: immediately consume 1-shot first-send permit!
      firstSendPermitsBySlot.delete(sk);
      const rawSentBase: string[] = Array.isArray(sendObj.baselineMessageIds) ? sendObj.baselineMessageIds : [];
      const sanitizedSentBase = sanitizePageOrderIds(rawSentBase);
      if (boundTid && threadState?.pendingAttempt?.jobId === jobId && threadState.pendingAttempt.attemptSeq === attemptSeq) {
        const prevPendingSnapshot = JSON.parse(JSON.stringify(threadState.pendingAttempt));
        if (!sanitizedSentBase) {
          runtimeLeases.delete(lk);
          activeTask = null;
          return { sent: false, jobId, attemptSeq, blockedReason: "delivery_unknown" };
        }
        // Rule 3: preserve actual page order from receipt; if receipt empty, keep pre-send snapshot. NEVER prepend requiredBaselineIds!
        if (sanitizedSentBase.length > 0) {
          threadState.pendingAttempt.baselineIds = [...sanitizedSentBase];
        }
        if (threadState.pendingAttempt.baselineIds.length > 0) {
          threadState.pendingAttempt.knownEmptyThread = false;
        }
        const prevFailFlag = diskSaveShouldFail;
        if (sendOpts?.failPostSubmitSaveOnAttempt === attemptSeq) {
          diskSaveShouldFail = true;
        }
        const savedReceipt = persistLedger();
        diskSaveShouldFail = prevFailFlag;
        if (!savedReceipt) {
          // Rule 3: post-submit receipt save failure keeps pre-send pendingAttempt unsettled and does NOT resend!
          threadState.pendingAttempt = prevPendingSnapshot;
          runtimeLeases.delete(lk);
          activeTask = null;
          return { sent: false, jobId, attemptSeq, sentByteLength, blockedReason: "post_submit_receipt_save_failed" };
        }
      }

      if (sendOpts?.useContextSyncAssembly) {
        groupContextSynced.set(syncKey, fp);
      }

      activeTask = {
        jobId,
        attemptSeq,
        groupId,
        topicEpoch,
        promptText: effectiveWebPrompt,
        expectedPath,
        boundThreadUrl: boundUrl,
        boundFormalTid: boundTid,
        preSendProbedIds: [...sanitizedProbed],
        sentBaselineIds: sanitizedSentBase && sanitizedSentBase.length > 0 ? [...sanitizedSentBase] : [...sanitizedProbed],
        sessionGen: currentAccountGen,
        awaitingReloadRecovery: false,
        lastRealText: "",
        lastFrameLedgerConfirmed: false,
      };
      return { sent: true, jobId, attemptSeq, sentByteLength };
    }

    return { sent: false, blockedReason: lastStatus };
  }

  function noteFormalPollConfirmed(
    tid: string,
    groupId: string,
    topicEpoch: number,
    operation: SubmitOperationKey,
    pinnedUserId: string,
    firstAssistantId: string,
    tailRowId: string,
    tailRowRole: string,
    turnAssistantIds?: string[]
  ): boolean {
    const state = threadsById.get(tid);
    const src = currentSource();
    if (
      !state ||
      state.retired ||
      state.ownerGroupId !== groupId ||
      state.ownerTopicEpoch !== topicEpoch ||
      !pinnedUserId ||
      src.generation !== currentAccountGen ||
      operation.sessionGen !== currentAccountGen
    ) {
      return false;
    }
    const subEv = evidenceBook.readSubmission({
      operation,
      expectedFormalThreadId: tid,
      expectedCreateActionId: null,
    });
    if (subEv.kind !== "verified" || subEv.record.userId !== pinnedUserId) {
      return false;
    }
    const resolved = resolveContiguousChain(pinnedUserId, firstAssistantId, tailRowId, tailRowRole, turnAssistantIds);
    if (!resolved) return false;

    if (state.pendingAttempt) {
      if (
        state.pendingAttempt.jobId !== operation.jobId ||
        state.pendingAttempt.attemptSeq !== operation.attemptSeq ||
        state.pendingAttempt.sessionGen !== operation.sessionGen
      ) {
        return false;
      }
      if (state.confirmedBoundary) {
        if (
          !isOrderedSubsequence(boundaryRequiredIds(state.confirmedBoundary), state.pendingAttempt.baselineIds) ||
          !isOrderedSubsequence(boundaryAssistantChain(state.confirmedBoundary), state.pendingAttempt.baselineIds)
        ) {
          return false;
        }
      }
      const baseSet = new Set(state.pendingAttempt.baselineIds);
      if (baseSet.has(pinnedUserId) || resolved.chain.some((id) => baseSet.has(id))) {
        return false;
      }
    } else if (state.confirmedBoundary?.jobId !== operation.jobId) {
      return false;
    }

    if (state.confirmedBoundary) {
      const prev = state.confirmedBoundary;
      if (prev.jobId === operation.jobId) {
        if (pinnedUserId !== prev.userId) return false;
        if (prev.tailRole === "assistant") {
          const prevChain = boundaryAssistantChain(prev);
          if (
            !resolved.isAssistant ||
            !prev.firstAssistantId ||
            resolved.firstId !== prev.firstAssistantId ||
            !resolved.chain.includes(prev.tailId) ||
            !isOrderedSubsequence(prevChain, resolved.chain)
          ) {
            return false;
          }
        }
      } else {
        const prevIds = boundaryAllTurnIds(prev);
        if (prevIds.has(pinnedUserId) || resolved.chain.some((id) => prevIds.has(id))) {
          return false;
        }
      }
    }

    const prevPending = state.pendingAttempt;
    const prevBoundary = state.confirmedBoundary;
    state.confirmedBoundary = {
      jobId: operation.jobId,
      userId: pinnedUserId,
      firstAssistantId: resolved.firstId ?? state.confirmedBoundary?.firstAssistantId ?? null,
      tailId: resolved.tailId,
      tailRole: resolved.tailRole,
      assistantIds: resolved.chain,
    };
    state.pendingAttempt = null;
    if (!persistLedger()) {
      state.confirmedBoundary = prevBoundary;
      state.pendingAttempt = prevPending;
      return false;
    }
    if (prevPending) {
      const lk = `${prevPending.jobId}#${prevPending.attemptSeq}`;
      runtimeLeases.delete(lk);
      runtimeSentPrompts.delete(lk);
    }
    firstSendPermitsBySlot.delete(slotKey(groupId, topicEpoch));
    return true;
  }

  function currentActiveOperation(): SubmitOperationKey | null {
    if (!activeTask) return null;
    return {
      accountId,
      groupId: activeTask.groupId,
      topicEpoch: activeTask.topicEpoch,
      sessionGen: activeTask.sessionGen,
      jobId: activeTask.jobId,
      attemptSeq: activeTask.attemptSeq,
    };
  }

  function verifiedConfirmedBoundaryForTask(task: ActiveTaskState): {
    tid: string;
    op: SubmitOperationKey;
    confirmed: PersistedBoundaryJson;
  } | null {
    const tid = task.boundFormalTid ?? extractFormalTid(task.boundThreadUrl);
    if (!tid) return null;
    const op: SubmitOperationKey = {
      accountId,
      groupId: task.groupId,
      topicEpoch: task.topicEpoch,
      sessionGen: task.sessionGen,
      jobId: task.jobId,
      attemptSeq: task.attemptSeq,
    };
    if (permanentlyInvalidatedStopOps.has(opStopKey(op))) return null;
    const src = currentSource();
    if (src.generation !== currentAccountGen || task.sessionGen !== currentAccountGen) return null;
    const state = threadsById.get(tid);
    if (
      !state ||
      state.retired ||
      state.ownerGroupId !== task.groupId ||
      state.ownerTopicEpoch !== task.topicEpoch ||
      state.pendingAttempt !== null ||
      !state.confirmedBoundary ||
      state.confirmedBoundary.jobId !== task.jobId
    ) {
      return null;
    }
    const subEv = evidenceBook.readSubmission({
      operation: op,
      expectedFormalThreadId: tid,
      expectedCreateActionId: null,
    });
    if (subEv.kind !== "verified" || subEv.record.userId !== state.confirmedBoundary.userId) return null;
    return { tid, op, confirmed: state.confirmedBoundary };
  }

  function refreshTargetedStopRequestForTask(
    task: ActiveTaskState,
    composerStopEligibleOnPage: boolean
  ): TargetedStopSnapshotJson | null {
    const verified = verifiedConfirmedBoundaryForTask(task);
    const opForCleanup: SubmitOperationKey = {
      accountId,
      groupId: task.groupId,
      topicEpoch: task.topicEpoch,
      sessionGen: task.sessionGen,
      jobId: task.jobId,
      attemptSeq: task.attemptSeq,
    };
    const key = opStopKey(opForCleanup);
    if (!verified) {
      const old = activeStopRequestsByOp.get(key);
      if (old) {
        consumedStopRequestIds.add(old.requestId);
        activeStopRequestsByOp.delete(key);
      }
      return null;
    }
    const { tid, op, confirmed } = verified;
    const src = currentSource();
    const sk = slotKey(task.groupId, task.topicEpoch);
    const initSrc = initialSendSourcesByOp.get(key);
    const unbrokenInitialDoc = Boolean(initSrc && sameSource(initSrc, src));
    const cleanBase = sanitizePageOrderIds(task.sentBaselineIds) ?? [];
    const chain = confirmed.tailRole === "assistant" ? boundaryAssistantChain(confirmed) : [];
    const firstAsst = confirmed.tailRole === "assistant" ? (confirmed.firstAssistantId ?? confirmed.tailId) : "";

    const existing = activeStopRequestsByOp.get(key);
    if (
      existing &&
      sameSource(existing.source, src) &&
      existing.slotKey === sk &&
      !consumedStopRequestIds.has(existing.requestId)
    ) {
      if (existing.snapshot.allowComposerStop && (!unbrokenInitialDoc || !composerStopEligibleOnPage)) {
        existing.composerDisqualified = true;
      }
      const allowComposer =
        !existing.composerDisqualified &&
        unbrokenInitialDoc &&
        composerStopEligibleOnPage &&
        confirmed.tailRole === "assistant";
      const updatedSnapshot: TargetedStopSnapshotJson = {
        requestId: existing.requestId,
        documentBinding: docBindingOf(src),
        accountId: op.accountId,
        groupId: op.groupId,
        topicEpoch: op.topicEpoch,
        sessionGen: op.sessionGen,
        jobId: op.jobId,
        attemptSeq: op.attemptSeq,
        formalThreadId: tid,
        baselineIds: cleanBase,
        pinnedUserId: confirmed.userId,
        firstAssistantId: firstAsst,
        assistantIds: chain,
        tailRowId: confirmed.tailId,
        tailRowRole: confirmed.tailRole,
        allowComposerStop: allowComposer,
      };
      existing.snapshot = updatedSnapshot;
      return updatedSnapshot;
    }

    if (existing) {
      consumedStopRequestIds.add(existing.requestId);
      activeStopRequestsByOp.delete(key);
    }
    const requestId = `stopreq_${op.jobId}_${op.attemptSeq}_${nextStopRequestSeq++}`;
    const allowComposer = unbrokenInitialDoc && composerStopEligibleOnPage && confirmed.tailRole === "assistant";
    const snapshot: TargetedStopSnapshotJson = {
      requestId,
      documentBinding: docBindingOf(src),
      accountId: op.accountId,
      groupId: op.groupId,
      topicEpoch: op.topicEpoch,
      sessionGen: op.sessionGen,
      jobId: op.jobId,
      attemptSeq: op.attemptSeq,
      formalThreadId: tid,
      baselineIds: cleanBase,
      pinnedUserId: confirmed.userId,
      firstAssistantId: firstAsst,
      assistantIds: chain,
      tailRowId: confirmed.tailId,
      tailRowRole: confirmed.tailRole,
      allowComposerStop: allowComposer,
    };
    activeStopRequestsByOp.set(key, {
      requestId,
      slotKey: sk,
      operation: op,
      source: { ...src },
      composerDisqualified: false,
      snapshot,
    });
    return snapshot;
  }

  function consumeTargetedStopRequestForTask(task: ActiveTaskState): TargetedStopSnapshotJson | null {
    const op: SubmitOperationKey = {
      accountId,
      groupId: task.groupId,
      topicEpoch: task.topicEpoch,
      sessionGen: task.sessionGen,
      jobId: task.jobId,
      attemptSeq: task.attemptSeq,
    };
    const key = opStopKey(op);
    const wasTombstoned = permanentlyInvalidatedStopOps.has(key);
    const removed = activeStopRequestsByOp.get(key);
    activeStopRequestsByOp.delete(key);
    if (removed) {
      consumedStopRequestIds.add(removed.requestId);
    }
    if (wasTombstoned) {
      permanentlyInvalidatedStopOps.add(key);
      return null;
    }
    const verified = verifiedConfirmedBoundaryForTask(task);
    permanentlyInvalidatedStopOps.add(key);
    if (!removed || !verified) return null;
    const src = currentSource();
    const sk = slotKey(task.groupId, task.topicEpoch);
    if (
      !sameSource(removed.source, src) ||
      removed.slotKey !== sk ||
      removed.snapshot.documentBinding !== docBindingOf(src)
    ) {
      return null;
    }
    const { tid, confirmed } = verified;
    const expectedFirst = confirmed.tailRole === "assistant" ? (confirmed.firstAssistantId ?? confirmed.tailId) : "";
    const expectedChain = confirmed.tailRole === "assistant" ? boundaryAssistantChain(confirmed) : [];
    if (
      removed.snapshot.formalThreadId !== tid ||
      removed.snapshot.pinnedUserId !== confirmed.userId ||
      removed.snapshot.firstAssistantId !== expectedFirst ||
      JSON.stringify(removed.snapshot.assistantIds) !== JSON.stringify(expectedChain) ||
      removed.snapshot.tailRowId !== confirmed.tailId ||
      removed.snapshot.tailRowRole !== confirmed.tailRole
    ) {
      return null;
    }
    return removed.snapshot;
  }

  function canExecuteTargetedStopForActiveTask(): boolean {
    if (!activeTask || !activeTask.lastFrameLedgerConfirmed) return false;
    return verifiedConfirmedBoundaryForTask(activeTask) !== null;
  }

  function getActiveStopRequestSnapshot(): TargetedStopSnapshotJson | null {
    const op = currentActiveOperation();
    if (!op) return null;
    const key = opStopKey(op);
    if (permanentlyInvalidatedStopOps.has(key)) return null;
    const req = activeStopRequestsByOp.get(key);
    if (!req || consumedStopRequestIds.has(req.requestId)) return null;
    return JSON.parse(JSON.stringify(req.snapshot));
  }

  function tryRecoverActiveJob(): string {
    if (!activeTask) return "no_active_task";
    const tid = activeTask.boundFormalTid ?? extractFormalTid(activeTask.boundThreadUrl);
    if (!tid) return "placeholder_unrecoverable";
    const state = threadsById.get(tid);
    const confirmed = state?.confirmedBoundary?.jobId === activeTask.jobId ? state.confirmedBoundary : null;
    const op = currentActiveOperation()!;
    const subEv = evidenceBook.readSubmission({
      operation: op,
      expectedFormalThreadId: tid,
      expectedCreateActionId: null,
    });
    if (subEv.kind === "unknown") return "recover_hydrating";
    if (subEv.kind === "mismatch") return "recover_id_mismatch";
    if (confirmed && confirmed.userId !== subEv.record.userId) return "recover_id_mismatch";

    const baselineForRecover =
      activeTask.sentBaselineIds.length > 0 ? activeTask.sentBaselineIds : activeTask.preSendProbedIds;
    const recRaw = vm.runInNewContext(
      renderSendJs({
        jobId: activeTask.jobId,
        promptText: activeTask.promptText,
        expectedPath: activeTask.expectedPath,
        sessionGen: activeTask.sessionGen,
        recoverOnly: true,
        recoverLastText: activeTask.lastRealText,
        baselineMessageIdsOverride: baselineForRecover,
        recoverTurn: {
          userId: subEv.record.userId,
          firstAssistantId: confirmed?.firstAssistantId ?? "",
          tailId: confirmed?.tailId ?? "",
          tailRole: confirmed?.tailRole ?? "",
          assistantIds: boundaryAssistantChain(confirmed),
        },
      }),
      makeVmGlobals()
    );
    const recRes = JSON.parse(recRaw);
    if (recRes.ok) {
      if (recRes.pinnedRowId) {
        const ok = noteFormalPollConfirmed(
          tid,
          activeTask.groupId,
          activeTask.topicEpoch,
          op,
          recRes.pinnedRowId,
          recRes.firstAssistantId || "",
          recRes.tailRowId || recRes.pinnedRowId,
          recRes.tailRowRole || "user",
          Array.isArray(recRes.turnAssistantIds) ? recRes.turnAssistantIds : undefined
        );
        if (!ok) return "recover_id_mismatch";
      }
      return "recovered";
    }
    return String(recRes.status || "recover_failed");
  }

  function pollActiveJob(): { state: string; text: string; recoverStatus?: string } | null {
    if (!activeTask) return null;
    activeTask.lastFrameLedgerConfirmed = false;

    const op = currentActiveOperation()!;
    const sk = slotKey(activeTask.groupId, activeTask.topicEpoch);
    const phBeforePoll = placeholdersBySlot.get(sk);
    // Rule 2: check SubmissionEvidence BEFORE running buildGroupPollJs!
    const pollSubEv = evidenceBook.readSubmission({
      operation: op,
      expectedFormalThreadId: activeTask.boundFormalTid,
      expectedCreateActionId: activeTask.boundFormalTid ? null : phBeforePoll?.createActionId ?? null,
    });
    if (pollSubEv.kind === "mismatch") {
      invalidateTargetedStopRequestForOp(op, true);
      return { state: "rejected_poll", text: "" };
    }
    if (pollSubEv.kind === "unknown") {
      const livenessRaw = vm.runInNewContext(
        renderUnknownEvidenceCheckJs({
          jobId: activeTask.jobId,
          sessionGen: activeTask.sessionGen,
        }),
        makeVmGlobals()
      );
      const liveness = JSON.parse(livenessRaw);
      if (liveness.ok && !liveness.jobPresent) {
        for (const lease of runtimeLeases.values()) lease.exclusiveViewUnbroken = false;
        activeTask.awaitingReloadRecovery = true;
      }
      return { state: "waiting_submission_evidence", text: "" };
    }

    if (activeTask.awaitingReloadRecovery) {
      const recSt = tryRecoverActiveJob();
      if (recSt !== "recovered") {
        return { state: "recover_waiting", text: "", recoverStatus: recSt };
      }
      activeTask.awaitingReloadRecovery = false;
    }

    const pollVerifiedUid = pollSubEv.record.userId.trim();
    if (!pollVerifiedUid) {
      return { state: "waiting_submission_evidence", text: "" };
    }

    let raw = vm.runInNewContext(
      renderPollJs({
        jobId: activeTask.jobId,
        boundThreadUrl: activeTask.boundThreadUrl,
        expectedNewThread: !activeTask.boundThreadUrl,
        verifiedUserId: pollVerifiedUid,
      }),
      makeVmGlobals()
    );
    let pObj = JSON.parse(raw);

    if (pObj.jobMissing) {
      for (const lease of runtimeLeases.values()) lease.exclusiveViewUnbroken = false;
      activeTask.awaitingReloadRecovery = true;
      const recSt = tryRecoverActiveJob();
      if (recSt !== "recovered") {
        return { state: "recover_waiting", text: "", recoverStatus: recSt };
      }
      activeTask.awaitingReloadRecovery = false;
      raw = vm.runInNewContext(
        renderPollJs({
          jobId: activeTask.jobId,
          boundThreadUrl: activeTask.boundThreadUrl,
          expectedNewThread: !activeTask.boundThreadUrl,
          verifiedUserId: pollVerifiedUid,
        }),
        makeVmGlobals()
      );
      pObj = JSON.parse(raw);
    }

    const diag = pObj.diag ?? {};
    const stopEpisodeInvalidated = diag.stopEpisodeInvalidated === true;
    const composerStopEligibleOnPage = diag.composerStopEligible === true;
    if (stopEpisodeInvalidated) {
      invalidateTargetedStopRequestForOp(op, true);
    }
    if (diag.tailVerifyFailed || diag.tailMissingInDom) {
      invalidateTargetedStopRequestForOp(op, true);
      return { state: "rejected_poll", text: "" };
    }

    const pinnedId = String(diag.pinnedRowId || "").trim();
    const firstAsstId = String(diag.firstAssistantId || "").trim();
    const tailId = String(diag.tailRowId || pinnedId).trim();
    const tailRole = String(diag.tailRowRole || "user").trim();
    const turnAsstIds: string[] | undefined = Array.isArray(diag.turnAssistantIds) ? diag.turnAssistantIds : undefined;
    const jsTid = String(diag.jsThreadId || "").trim() || null;
    let currentFrameLedgerConfirmed = false;

    if (activeTask.boundFormalTid) {
      if (diag.urlMatch !== false) {
        if (pinnedId) {
          const accepted = noteFormalPollConfirmed(
            activeTask.boundFormalTid,
            activeTask.groupId,
            activeTask.topicEpoch,
            op,
            pinnedId,
            firstAsstId,
            tailId,
            tailRole,
            turnAsstIds
          );
          if (!accepted) {
            invalidateTargetedStopRequestForOp(op, true);
            return { state: "rejected_poll", text: "" };
          }
          currentFrameLedgerConfirmed = true;
        } else {
          const st = threadsById.get(activeTask.boundFormalTid);
          if (st?.confirmedBoundary?.jobId === activeTask.jobId) {
            invalidateTargetedStopRequestForOp(op, true);
            return { state: "rejected_poll", text: "" };
          }
        }
      } else {
        invalidateTargetedStopRequestForOp(op, true);
      }
    } else {
      const ph = placeholdersBySlot.get(sk);
      const lk = ph ? `${ph.jobId}#${ph.attemptSeq}` : "";
      const lease = lk ? runtimeLeases.get(lk) : undefined;
      const src = currentSource();
      const leaseOk = Boolean(
        ph &&
          ph.jobId === activeTask.jobId &&
          ph.createActionId &&
          lease &&
          sameSource(lease.source, src) &&
          lease.exclusiveViewUnbroken
      );
      if (jsTid) {
        if (!pinnedId) {
          if (!leaseOk || !canClaimNewFormalThread(activeTask.groupId, activeTask.topicEpoch, jsTid, ph?.beforeThreadId ?? null)) {
            invalidateTargetedStopRequestForOp(op, true);
            activeTask = null;
            return null;
          }
          return { state: "waiting_placeholder_pin", text: "" };
        }
        const subCheck = evidenceBook.readSubmission({
          operation: op,
          expectedFormalThreadId: jsTid,
          expectedCreateActionId: ph?.createActionId ?? null,
        });
        if (
          !leaseOk ||
          !ph ||
          subCheck.kind !== "verified" ||
          subCheck.record.userId !== pinnedId ||
          !canClaimNewFormalThread(activeTask.groupId, activeTask.topicEpoch, jsTid, ph.beforeThreadId) ||
          (ph.observedUserId && ph.observedUserId !== pinnedId)
        ) {
          invalidateTargetedStopRequestForOp(op, true);
          activeTask = null;
          return null;
        }
        const resolved = resolveContiguousChain(pinnedId, firstAsstId, tailId, tailRole, turnAsstIds);
        if (!resolved) {
          invalidateTargetedStopRequestForOp(op, true);
          activeTask = null;
          return null;
        }
        if (ph.observedTailRole === "assistant") {
          const prevPhChain = ph.observedAssistantIds ?? [];
          if (
            !resolved.isAssistant ||
            resolved.firstId !== ph.observedFirstAssistantId ||
            (ph.observedTailId && !resolved.chain.includes(ph.observedTailId)) ||
            !isOrderedSubsequence(prevPhChain, resolved.chain)
          ) {
            invalidateTargetedStopRequestForOp(op, true);
            return { state: "rejected_poll", text: "" };
          }
        }
        threadsById.set(jsTid, {
          threadId: jsTid,
          ownerGroupId: activeTask.groupId,
          ownerTopicEpoch: activeTask.topicEpoch,
          retired: false,
          confirmedBoundary: {
            jobId: activeTask.jobId,
            userId: pinnedId,
            firstAssistantId: resolved.firstId ?? ph.observedFirstAssistantId ?? null,
            tailId: resolved.tailId,
            tailRole: resolved.tailRole,
            assistantIds: resolved.chain,
          },
          pendingAttempt: null,
        });
        placeholdersBySlot.delete(sk);
        if (lk) {
          runtimeLeases.delete(lk);
          runtimeSentPrompts.delete(lk);
        }
        firstSendPermitsBySlot.delete(sk);
        const claimedUrl = `https://muse.ai${location.pathname}`;
        groupBoundUrls.set(activeTask.groupId, claimedUrl);
        activeTask.boundThreadUrl = claimedUrl;
        activeTask.boundFormalTid = jsTid;
        activeTask.expectedPath = location.pathname;
        persistLedger();
        currentFrameLedgerConfirmed = true;
      } else if (pinnedId) {
        if (!leaseOk || !ph || pollSubEv.record.userId !== pinnedId || (ph.observedUserId && ph.observedUserId !== pinnedId)) {
          invalidateTargetedStopRequestForOp(op, true);
          return { state: "rejected_poll", text: "" };
        }
        const resolved = resolveContiguousChain(pinnedId, firstAsstId, tailId, tailRole, turnAsstIds);
        if (!resolved) {
          invalidateTargetedStopRequestForOp(op, true);
          return { state: "rejected_poll", text: "" };
        }
        if (ph.observedTailRole === "assistant") {
          const prevPhChain = ph.observedAssistantIds ?? [];
          if (
            !resolved.isAssistant ||
            resolved.firstId !== ph.observedFirstAssistantId ||
            (ph.observedTailId && !resolved.chain.includes(ph.observedTailId)) ||
            !isOrderedSubsequence(prevPhChain, resolved.chain)
          ) {
            invalidateTargetedStopRequestForOp(op, true);
            return { state: "rejected_poll", text: "" };
          }
        }
        ph.observedUserId = pinnedId;
        ph.observedFirstAssistantId = resolved.firstId ?? ph.observedFirstAssistantId;
        ph.observedTailId = resolved.tailId;
        ph.observedTailRole = resolved.tailRole;
        ph.observedAssistantIds = resolved.chain;
        persistLedger();
        currentFrameLedgerConfirmed = true;
      }
    }

    activeTask.lastFrameLedgerConfirmed = currentFrameLedgerConfirmed;
    if (currentFrameLedgerConfirmed && !stopEpisodeInvalidated && (activeTask.boundFormalTid ?? extractFormalTid(activeTask.boundThreadUrl))) {
      refreshTargetedStopRequestForTask(activeTask, composerStopEligibleOnPage);
    } else if (!currentFrameLedgerConfirmed) {
      invalidateTargetedStopRequestForOp(op, false);
    }
    if (!currentFrameLedgerConfirmed) {
      return { state: pObj.state === "done" ? "streaming" : pObj.state, text: "" };
    }

    const txt = String(pObj.text || "").trim();
    if (txt && !pObj.transient) {
      activeTask.lastRealText = txt;
      displayedAnswers.push(txt);
    }
    if (pObj.state === "done" && txt) persistedAnswers.push(txt);
    return { state: pObj.state, text: txt };
  }

  function stopLocalOnlyForRetry() {
    if (!activeTask) return;
    const op = currentActiveOperation()!;
    invalidateTargetedStopRequestForOp(op, true);
    const task = activeTask;
    lastStoppedTask = task;
    activeTask = null;
    vm.runInNewContext(
      renderTargetedStopJs({
        jobId: task.jobId,
        expectedPath: task.expectedPath,
        sessionGen: task.sessionGen,
        experimentalAction: "none",
        stopAuthorization: { authorized: false, snapshot: null },
      }),
      makeVmGlobals()
    );
  }

  function triggerExplicitStop(mode: "current_turn" | "abort_stream") {
    if (!activeTask) {
      return { clicked: false, abortedStreams: 0, skippedNoActiveJob: true, blocked: "no_active_job", target: "unavailable" };
    }
    const task = activeTask;
    const op = currentActiveOperation()!;
    const consumedSnapshot = task.lastFrameLedgerConfirmed
      ? consumeTargetedStopRequestForTask(task)
      : (invalidateTargetedStopRequestForOp(op, true), null);
    lastStoppedTask = task;
    activeTask = null;
    const parsed = JSON.parse(
      vm.runInNewContext(
        renderTargetedStopJs({
          jobId: task.jobId,
          expectedPath: task.expectedPath,
          sessionGen: task.sessionGen,
          experimentalAction: mode,
          stopAuthorization: {
            authorized: consumedSnapshot !== null,
            snapshot: consumedSnapshot,
          },
        }),
        makeVmGlobals()
      )
    );
    return {
      ...parsed,
      abortedStreams: parsed.abortedStreams ?? 0,
      gatedByEvidence: consumedSnapshot === null,
    };
  }

  function repeatExplicitStopAfterStopped(mode: "current_turn" | "abort_stream", replaySnapshot?: TargetedStopSnapshotJson | null) {
    const task = lastStoppedTask;
    if (!task) {
      return { clicked: false, abortedStreams: 0, skippedNoActiveJob: true, blocked: "no_active_job", target: "unavailable" };
    }
    const reConsumed = consumeTargetedStopRequestForTask(task);
    const effectiveSnap = replaySnapshot !== undefined ? replaySnapshot : reConsumed;
    const parsed = JSON.parse(
      vm.runInNewContext(
        renderTargetedStopJs({
          jobId: task.jobId,
          expectedPath: task.expectedPath,
          sessionGen: task.sessionGen,
          experimentalAction: mode,
          stopAuthorization: {
            authorized: effectiveSnap !== null,
            snapshot: effectiveSnap,
          },
        }),
        makeVmGlobals()
      )
    );
    return {
      ...parsed,
      abortedStreams: parsed.abortedStreams ?? 0,
      gatedByEvidence: reConsumed === null,
    };
  }

  function peekExplicitStopWithoutClearing(mode: "current_turn" | "abort_stream") {
    if (!activeTask) {
      return { clicked: false, abortedStreams: 0, skippedNoActiveJob: true, blocked: "no_active_job", target: "unavailable" };
    }
    const canExec = canExecuteTargetedStopForActiveTask();
    const allowedAction = canExec ? mode : "none";
    const jobObj = window.__museGroupJobs?.[activeTask.jobId];
    const savedReq = jobObj ? jobObj.stopRequest : undefined;
    const savedConsumed = jobObj ? jobObj.stopRequestConsumed : undefined;
    const parsed = JSON.parse(
      vm.runInNewContext(
        renderTargetedStopJs({
          jobId: activeTask.jobId,
          expectedPath: activeTask.expectedPath,
          sessionGen: activeTask.sessionGen,
          experimentalAction: allowedAction,
          stopAuthorization: canExec
            ? { authorized: getActiveStopRequestSnapshot() !== null, snapshot: getActiveStopRequestSnapshot() }
            : { authorized: false, snapshot: null },
        }),
        makeVmGlobals()
      )
    );
    if (!canExec && jobObj) {
      jobObj.stopRequest = savedReq;
      jobObj.stopRequestConsumed = savedConsumed;
    }
    return {
      ...parsed,
      abortedStreams: parsed.abortedStreams ?? 0,
      gatedByEvidence: !canExec,
    };
  }

  return {
    accountId,
    evidenceBook,
    currentSource,
    getAccountGen: () => currentAccountGen,
    topicEpochOf,
    advanceTopicEpoch,
    composer,
    submittedPrompts,
    getComposerInjections: () => composerInjections,
    displayedAnswers,
    persistedAnswers,
    setComposerVisible,
    setSendButtonState,
    setProbeShouldFail: (v: boolean) => {
      probeShouldFail = v;
    },
    clearFeed,
    removeMessageRow,
    replaceMessageRowInPlace,
    insertAssistantRowBefore,
    mountNewChatButton,
    setRoutePath,
    switchDedicatedViewToGroup,
    getGroupBoundUrl: (gid = defaultGroupId) => groupBoundUrls.get(gid) ?? null,
    getLastSavedDiskJson: () => lastSavedDiskJson,
    getDiskSnapshot: (): LedgerDiskSnapshot => JSON.parse(lastSavedDiskJson),
    persistFullSnapshotToDisk: () => persistLedger(),
    setDiskSaveShouldFail: (v: boolean) => {
      diskSaveShouldFail = v;
    },
    advanceTimeMs: (ms: number) => {
      clockOffsetMs += ms;
    },
    simulateConfigGenerationBump,
    simulateProcessRestartFromDisk,
    mountUserRow,
    mountAssistantRow,
    mountUnscopedStopButton,
    enableAutoComposerGeneratingOnSubmit,
    startStream,
    flushMicrotasksAndTimers,
    simulatePageReload,
    probeCurrentPage,
    evaluateCreationGate,
    runPreClickCreationFlow,
    attemptSend,
    pollActiveJob,
    tryRecoverActiveJob,
    stopLocalOnlyForRetry,
    triggerExplicitStop,
    repeatExplicitStopAfterStopped,
    peekExplicitStopWithoutClearing,
    getActiveStopRequestSnapshot,
    getActiveOperation: currentActiveOperation,
    inspectPageJobPinnedUserId: (jobId: string): string | null => {
      const jobs = window.__museGroupJobs;
      if (!jobs || !jobs[jobId]) return null;
      return jobs[jobId].pinnedUserId ?? null;
    },
  };
}

// ============================================================================
// Dispatch Qualification, Cold Recovery & 4-Checkpoint Member Retirement Harness
// Mirrors GroupSession.swift + AppController.swift multi-round / failover / reroute
// ============================================================================

export type SimMemberKey = { kind: "muse" | "api" | "cli"; id: string };

export type SimGroupMessage = {
  id: string;
  role: "user" | "assistant";
  sender: SimMemberKey | null;
  status: "queued" | "sending" | "streaming" | "done" | "error" | "stopped";
  content: string;
  error: string | null;
};

export function memberKeyStr(k: SimMemberKey): string {
  return `${k.kind}:${k.id}`;
}

export function createDispatchLifecycleHarness() {
  const museSessions = new Map<
    string,
    { generation: number; awaitingRecovery: boolean; pendingLoginVerification: boolean; authState: string; hasPageError: boolean; deleted: boolean }
  >();
  const externalAgents = new Map<string, { generation: number; deleted: boolean }>();
  const groups = new Map<
    string,
    { id: string; members: SimMemberKey[]; memberEpochs: Map<string, number>; messages: SimGroupMessage[] }
  >();
  const messageTurnGen = new Map<string, number>();
  const coldQueue = new Map<string, { generation: number; attempt: number; notBeforeMs: number; inFlight: boolean }>();
  const coldCooldowns = new Map<string, { generation: number; notBeforeMs: number }>();

  let museViewCreations = 0;
  let museSendCalls = 0;
  const externalTransportCalls: string[] = [];
  let persistedDiskRows: Record<string, SimGroupMessage[]> = {};

  function persistStore() {
    const snap: Record<string, SimGroupMessage[]> = {};
    for (const [gid, g] of groups.entries()) {
      snap[gid] = JSON.parse(JSON.stringify(g.messages));
    }
    persistedDiskRows = snap;
  }

  function addMuseAccount(id: string, authState = "authenticated") {
    const prev = museSessions.get(id);
    if (prev) {
      // Same-ID restore advances monotonically (e.g. 1 -> 2 -> 3)
      prev.generation += 1;
      prev.awaitingRecovery = true;
      prev.pendingLoginVerification = true;
      prev.authState = authState;
      prev.deleted = false;
      return;
    }
    museSessions.set(id, {
      generation: 0,
      awaitingRecovery: false,
      pendingLoginVerification: false,
      authState,
      hasPageError: false,
      deleted: false,
    });
  }

  function revokeMuseAccount(id: string, change: "expiry" | "configuration" | "replacement"): boolean {
    const s = museSessions.get(id);
    if (!s) return false;
    if (change === "expiry" && s.awaitingRecovery) {
      s.pendingLoginVerification = false;
      return false;
    }
    s.generation += 1;
    if (change === "expiry") {
      s.awaitingRecovery = true;
      s.pendingLoginVerification = false;
      s.authState = "logged_out";
      retireMemberTurns([{ kind: "muse", id }], null, "账号会话已失效，已停止本地采集");
    } else if (change === "replacement") {
      s.awaitingRecovery = true;
      s.pendingLoginVerification = true;
    }
    return true;
  }

  function verifyMuseRecovery(id: string, expectedGen: number): boolean {
    const s = museSessions.get(id);
    if (!s || !s.awaitingRecovery || s.generation !== expectedGen) return false;
    s.awaitingRecovery = false;
    s.pendingLoginVerification = false;
    s.authState = "authenticated";
    return true;
  }

  function deleteMuseAccount(id: string) {
    const s = museSessions.get(id);
    if (!s) return;
    s.generation += 1; // monotonic tombstone
    s.awaitingRecovery = false;
    s.pendingLoginVerification = false;
    s.deleted = true;
    retireMemberTurns([{ kind: "muse", id }], null, "账号已删除，已停止本轮输出");
  }

  function addExternalAgent(id: string) {
    const prev = externalAgents.get(id);
    if (prev) {
      prev.generation += 1;
      prev.deleted = false;
      return;
    }
    externalAgents.set(id, { generation: 0, deleted: false });
  }

  function deleteExternalAgent(id: string) {
    const ext = externalAgents.get(id);
    if (!ext) return;
    ext.generation += 1;
    ext.deleted = true;
    retireMemberTurns(
      [
        { kind: "api", id },
        { kind: "cli", id },
      ],
      null,
      "外部成员已删除，已停止本轮输出"
    );
  }

  function createGroup(id: string, members: SimMemberKey[]) {
    const epochs = new Map<string, number>();
    for (const m of members) epochs.set(memberKeyStr(m), 0);
    groups.set(id, { id, members: [...members], memberEpochs: epochs, messages: [] });
    persistStore();
  }

  function removeMemberFromGroup(groupId: string, member: SimMemberKey) {
    const g = groups.get(groupId);
    if (!g) return;
    const mk = memberKeyStr(member);
    g.members = g.members.filter((m) => memberKeyStr(m) !== mk);
    g.memberEpochs.set(mk, (g.memberEpochs.get(mk) ?? 0) + 1);
    retireMemberTurns([member], groupId, "成员已移出当前群聊，已终止本轮调度");
  }

  function addMemberToGroup(groupId: string, member: SimMemberKey) {
    const g = groups.get(groupId);
    if (!g) return;
    const mk = memberKeyStr(member);
    if (!g.members.some((m) => memberKeyStr(m) === mk)) {
      g.members.push(member);
      g.memberEpochs.set(mk, (g.memberEpochs.get(mk) ?? 0) + 1);
    }
    persistStore();
  }

  function retireMemberTurns(targets: SimMemberKey[], targetGroupId: string | null, reason: string): string[] {
    const targetSet = new Set(targets.map(memberKeyStr));
    const retiredIds: string[] = [];
    for (const [gid, g] of groups.entries()) {
      if (targetGroupId && gid !== targetGroupId) continue;
      for (const m of g.messages) {
        if (
          m.role === "assistant" &&
          m.sender &&
          targetSet.has(memberKeyStr(m.sender)) &&
          (m.status === "queued" || m.status === "sending" || m.status === "streaming")
        ) {
          m.status = "error";
          m.error = reason;
          messageTurnGen.set(m.id, (messageTurnGen.get(m.id) ?? 0) + 1);
          retiredIds.push(m.id);
        }
      }
    }
    persistStore();
    return retiredIds;
  }

  type DispatchQualificationSnapshot = {
    museGens: Map<string, number>;
    extGens: Map<string, number>;
    memberEpochs: Map<string, number>;
  };

  function captureDispatchSnapshot(groupId: string): DispatchQualificationSnapshot {
    const museGens = new Map<string, number>();
    for (const [id, s] of museSessions.entries()) {
      if (!s.deleted) museGens.set(id, s.generation);
    }
    const extGens = new Map<string, number>();
    for (const [id, e] of externalAgents.entries()) {
      if (!e.deleted) extGens.set(id, e.generation);
    }
    const memberEpochs = new Map<string, number>();
    const g = groups.get(groupId);
    if (g) {
      for (const [k, v] of g.memberEpochs.entries()) memberEpochs.set(k, v);
    }
    return { museGens, extGens, memberEpochs };
  }

  function isDispatchQualified(
    groupId: string,
    member: SimMemberKey,
    snap: DispatchQualificationSnapshot,
    requireGroupMembership = true
  ): boolean {
    const g = groups.get(groupId);
    if (!g) return false;
    const mk = memberKeyStr(member);
    if (requireGroupMembership) {
      if (!g.members.some((m) => memberKeyStr(m) === mk)) return false;
      const expectedEp = snap.memberEpochs.get(mk);
      if (expectedEp === undefined || (g.memberEpochs.get(mk) ?? 0) !== expectedEp) return false;
    }
    if (member.kind === "muse") {
      const s = museSessions.get(member.id);
      const expGen = snap.museGens.get(member.id);
      if (!s || s.deleted || expGen === undefined || s.generation !== expGen) return false;
      return !s.awaitingRecovery && s.authState !== "logged_out" && !s.hasPageError;
    }
    const ext = externalAgents.get(member.id);
    const expExtGen = snap.extGens.get(member.id);
    if (!ext || ext.deleted || expExtGen === undefined || ext.generation !== expExtGen) return false;
    return true;
  }

  function enqueueAssistantRow(groupId: string, msgId: string, sender: SimMemberKey): number {
    const g = groups.get(groupId)!;
    const msgGen = messageTurnGen.get(msgId) ?? 0;
    messageTurnGen.set(msgId, msgGen);
    g.messages.push({
      id: msgId,
      role: "assistant",
      sender,
      status: "queued",
      content: "",
      error: null,
    });
    persistStore();
    return msgGen;
  }

  /**
   * Executes a queued row across all 4 checkpoints:
   * (1) after queue waiter wakes,
   * (2) before view creation / external transport call,
   * (3) before streaming progress & final writeback (checking both qualification and expectedMsgGen),
   * (4) before automatic failover to backup external agent.
   */
  async function executeScheduledTurn(params: {
    groupId: string;
    msgId: string;
    expectedMsgGen: number;
    member: SimMemberKey;
    snap: DispatchQualificationSnapshot;
    requireGroupMembership?: boolean;
    duringQueueWait?: () => void | Promise<void>;
    duringStreamingBeforeComplete?: (
      emitLateProgress: (chunk: string) => boolean
    ) => ({ failPrimary?: boolean } | void) | Promise<{ failPrimary?: boolean } | void>;
    replyText?: string;
  }): Promise<{ outcome: "done" | "aborted_disqualified" | "failed_no_failover" | "failover_done" }> {
    const requireMembership = params.requireGroupMembership ?? true;
    const g = groups.get(params.groupId)!;
    const findMsg = () => g.messages.find((m) => m.id === params.msgId)!;

    if (params.duringQueueWait) {
      await params.duringQueueWait();
    }

    // Checkpoint 1 (post-waiter) & Checkpoint 2 (pre-view / pre-transport):
    if ((messageTurnGen.get(params.msgId) ?? 0) !== params.expectedMsgGen) {
      return { outcome: "aborted_disqualified" };
    }
    if (!isDispatchQualified(params.groupId, params.member, params.snap, requireMembership)) {
      const m = findMsg();
      if (m && (m.status === "queued" || m.status === "sending" || m.status === "streaming")) {
        m.status = "error";
        m.error = m.error ?? "成员资格已变更，已终止本轮调度";
        persistStore();
      }
      return { outcome: "aborted_disqualified" };
    }

    const row = findMsg();
    row.status = "streaming";
    persistStore();

    if (params.member.kind === "muse") {
      museViewCreations++;
      museSendCalls++;
    } else {
      externalTransportCalls.push(params.member.id);
    }

    const emitProgress = (chunk: string): boolean => {
      // Checkpoint 3a (streaming callback writeback):
      if (
        (messageTurnGen.get(params.msgId) ?? 0) !== params.expectedMsgGen ||
        !isDispatchQualified(params.groupId, params.member, params.snap, requireMembership)
      ) {
        return false;
      }
      const cur = findMsg();
      if (cur.status !== "streaming") return false;
      cur.content = chunk;
      persistStore();
      return true;
    };

    const hookRes = params.duringStreamingBeforeComplete ? await params.duringStreamingBeforeComplete(emitProgress) : undefined;

    // Checkpoint 3b (final return writeback):
    if ((messageTurnGen.get(params.msgId) ?? 0) !== params.expectedMsgGen) {
      return { outcome: "aborted_disqualified" };
    }
    if (!isDispatchQualified(params.groupId, params.member, params.snap, requireMembership)) {
      const cur = findMsg();
      if (cur.status === "queued" || cur.status === "sending" || cur.status === "streaming") {
        cur.status = "error";
        cur.error = cur.error ?? "成员资格已变更，已停止输出";
        persistStore();
      }
      return { outcome: "aborted_disqualified" };
    }

    if (hookRes && hookRes.failPrimary && params.member.kind !== "muse") {
      // Checkpoint 4 (pre-automatic-failover): mirrors AppController.swift:6256-6262
      // (`eligibleMembers(for: g).filter { isDispatchQualified(...) }` + `pickAutoChannel(..., excluded: [member.key])`).
      if (
        (messageTurnGen.get(params.msgId) ?? 0) === params.expectedMsgGen &&
        isDispatchQualified(params.groupId, params.member, params.snap, requireMembership)
      ) {
        const backupKey = g.members.find(
          (m) =>
            m.kind === params.member.kind &&
            m.id !== params.member.id &&
            isDispatchQualified(params.groupId, m, params.snap, true)
        );
        if (backupKey) {
          externalTransportCalls.push(backupKey.id);
          row.sender = backupKey;
          row.content = params.replyText ?? "备用成员回复";
          row.status = "done";
          persistStore();
          return { outcome: "failover_done" };
        }
      }
      row.status = "error";
      row.error = "主成员失败且未触发自动转派";
      persistStore();
      return { outcome: "failed_no_failover" };
    }

    row.content = params.replyText ?? "正常回复";
    row.status = "done";
    persistStore();
    return { outcome: "done" };
  }

  /**
   * Explicit manual reroute (`rerouteGroupMessage` in `AppController.swift:5815-5860`):
   * Selects a Muse account (`store.accounts`) and runs `runMemberTurnWithFailover(..., requireGroupMembership: false)`,
   * allowing a qualified OUT-OF-GROUP Muse account while advancing `messageTurnGen` so stale progress/final
   * replies from the superseded task can never overwrite the rerouted task.
   */
  async function explicitRerouteMessage(params: {
    groupId: string;
    msgId: string;
    newTarget: SimMemberKey;
    replyText?: string;
  }): Promise<{ ok: boolean; reason?: string }> {
    const g = groups.get(params.groupId);
    if (!g) return { ok: false, reason: "group_not_found" };
    if (params.newTarget.kind !== "muse") {
      return { ok: false, reason: "target_not_muse_account" };
    }
    const museAcc = museSessions.get(params.newTarget.id);
    if (!museAcc || museAcc.deleted) {
      return { ok: false, reason: "target_not_found" };
    }
    const freshSnap = captureDispatchSnapshot(params.groupId);
    if (!isDispatchQualified(params.groupId, params.newTarget, freshSnap, false)) {
      return { ok: false, reason: "target_session_ineligible" };
    }
    const row = g.messages.find((m) => m.id === params.msgId);
    if (!row) return { ok: false, reason: "message_not_found" };
    const nextMsgGen = (messageTurnGen.get(params.msgId) ?? 0) + 1;
    messageTurnGen.set(params.msgId, nextMsgGen);
    row.sender = params.newTarget;
    row.status = "queued";
    row.error = null;
    row.content = "";
    persistStore();

    const res = await executeScheduledTurn({
      groupId: params.groupId,
      msgId: params.msgId,
      expectedMsgGen: nextMsgGen,
      member: params.newTarget,
      snap: freshSnap,
      requireGroupMembership: false,
      replyText: params.replyText ?? "改派成功回复",
    });
    return { ok: res.outcome === "done" };
  }

  function needsColdRecoveryCheck(accountId: string): boolean {
    const s = museSessions.get(accountId);
    if (!s || s.deleted) return false;
    return s.awaitingRecovery && (s.authState !== "logged_out" || s.pendingLoginVerification);
  }

  function enqueueColdRecovery(accountId: string, nowMs: number): boolean {
    if (!needsColdRecoveryCheck(accountId)) return false;
    const s = museSessions.get(accountId)!;
    const existing = coldQueue.get(accountId);
    if (existing) {
      if (s.generation <= existing.generation) return false;
      coldCooldowns.delete(accountId);
      coldQueue.set(accountId, { generation: s.generation, attempt: 0, notBeforeMs: nowMs, inFlight: false });
      return true;
    }
    const cd = coldCooldowns.get(accountId);
    let notBefore = nowMs;
    if (cd) {
      if (cd.generation === s.generation) notBefore = Math.max(nowMs, cd.notBeforeMs);
      else if (s.generation < cd.generation) return false;
      else coldCooldowns.delete(accountId);
    }
    coldQueue.set(accountId, { generation: s.generation, attempt: 0, notBeforeMs: notBefore, inFlight: false });
    return true;
  }

  function recordColdFailureWithCooldown(accountId: string, cooldownUntilMs: number) {
    const item = coldQueue.get(accountId);
    if (!item) return;
    coldCooldowns.set(accountId, { generation: item.generation, notBeforeMs: cooldownUntilMs });
    if (item.attempt + 1 < 3) {
      item.attempt += 1;
      item.notBeforeMs = cooldownUntilMs;
      item.inFlight = false;
    } else {
      coldQueue.delete(accountId);
    }
  }

  return {
    museSessions,
    externalAgents,
    groups,
    messageTurnGen,
    coldQueue,
    getMuseViewCreations: () => museViewCreations,
    getMuseSendCalls: () => museSendCalls,
    externalTransportCalls,
    getPersistedDiskRows: (gid: string) => persistedDiskRows[gid] ?? [],
    addMuseAccount,
    revokeMuseAccount,
    verifyMuseRecovery,
    deleteMuseAccount,
    addExternalAgent,
    deleteExternalAgent,
    createGroup,
    removeMemberFromGroup,
    addMemberToGroup,
    captureDispatchSnapshot,
    isDispatchQualified,
    enqueueAssistantRow,
    executeScheduledTurn,
    explicitRerouteMessage,
    needsColdRecoveryCheck,
    enqueueColdRecovery,
    recordColdFailureWithCooldown,
  };
}
