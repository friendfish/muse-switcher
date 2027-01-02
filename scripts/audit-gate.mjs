#!/usr/bin/env node
/**
 * Automated Pre-Commit / Pre-Release Security, Parity & UI Integrity Gate
 * Run via: npm run audit:gate
 */
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { execFileSync } from "node:child_process";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const errors = [];
const checks = [];

function read(rel) {
  return fs.readFileSync(path.join(ROOT, rel), "utf8");
}

function assert(cond, msg) {
  if (cond) {
    checks.push(`OK: ${msg}`);
  } else {
    errors.push(`FAIL: ${msg}`);
  }
}

// 1. Version parity across all 4 manifests (+ optional CI tag)
const pkg = JSON.parse(read("package.json"));
const pkgVer = String(pkg.version || "").trim();
const plist = read("macos/Info.plist");
const plistVer = (plist.match(/<key>CFBundleShortVersionString<\/key>\s*<string>([^<]+)<\/string>/) || [])[1]?.trim();
const cargoToml = read("windows/src-tauri/Cargo.toml");
const cargoVer = (cargoToml.match(/^version\s*=\s*"([^"]+)"/m) || [])[1]?.trim();
const tauriConf = JSON.parse(read("windows/src-tauri/tauri.conf.json"));
const tauriVer = String(tauriConf.version || "").trim();

assert(Boolean(pkgVer), `package.json version present (${pkgVer})`);
assert(plistVer === pkgVer, `macos/Info.plist version (${plistVer}) matches package.json (${pkgVer})`);
assert(cargoVer === pkgVer, `windows/src-tauri/Cargo.toml version (${cargoVer}) matches package.json (${pkgVer})`);
assert(tauriVer === pkgVer, `windows/src-tauri/tauri.conf.json version (${tauriVer}) matches package.json (${pkgVer})`);

if (process.env.GITHUB_REF_TYPE === "tag" && process.env.GITHUB_REF_NAME) {
  const tagVer = process.env.GITHUB_REF_NAME.replace(/^v/, "");
  assert(tagVer === pkgVer, `git tag (${tagVer}) matches package.json (${pkgVer})`);
}

// 2. CSS custom properties integrity (every var(--x) used in styles.css must be defined)
function checkCssVars(cssPath) {
  const css = read(cssPath);
  const defined = new Set();
  for (const m of css.matchAll(/(--[a-zA-Z0-9_-]+)\s*:/g)) {
    defined.add(m[1]);
  }
  const missing = new Set();
  for (const m of css.matchAll(/var\(\s*(--[a-zA-Z0-9_-]+)\s*[,)]/g)) {
    if (!defined.has(m[1])) missing.add(m[1]);
  }
  assert(
    missing.size === 0,
    `${cssPath}: zero undefined CSS variables${missing.size ? ` (missing: ${[...missing].join(", ")})` : ""}`
  );
}
checkCssVars("src/renderer/styles.css");
checkCssVars("src/mobile/styles.css");

// 3. Static CSS class coverage check for critical renderer & mobile classes
function checkCssClassesPresent(cssPath, requiredClasses) {
  const css = read(cssPath);
  const missing = requiredClasses.filter((cls) => !new RegExp(`\\.${cls}(?![a-zA-Z0-9_-])`).test(css));
  assert(
    missing.length === 0,
    `${cssPath}: critical classes present${missing.length ? ` (missing: ${missing.join(", ")})` : ""}`
  );
}
checkCssClassesPresent("src/renderer/styles.css", [
  "mc-intro-box",
  "mc-guide",
  "mc-status-grid",
  "mc-status-card",
  "mc-preset-grid",
  "usage-toolbar",
  "usage-range-seg",
  "floating-topbar-notice",
  "pulse-badge",
  "warm-ready",
  "pinned",
  "grp-tpl-grid",
  "grp-tpl-card",
  "gm-mermaid-card",
  "gm-code-wrap",
  "msg-quote-ref",
  "msg-att-thumb",
  "composer-quote-chip",
  "composer-att-strip",
  "rounds-picker",
  "share-preview-frame",
  "lightbox-img",
  "danger-btn",
]);
checkCssClassesPresent("src/mobile/styles.css", [
  "space-full-wrap",
  "space-mirror-busy",
  "space-mirror-busy-pill",
  "space-mirror-progress",
]);

// 4. Mobile PWA XSS & iframe bridge invariants
const mobileMain = read("src/mobile/main.ts");
assert(!mobileMain.includes('${transportStatus.hostOnline ? "电脑端在线" : transportStatus.error'), "src/mobile/main.ts: transportStatus.error escaped");
assert(mobileMain.includes("function safeImageDataUrl("), "src/mobile/main.ts: safeImageDataUrl validator present");
assert(mobileMain.includes("function sanitizeSpaceHtml("), "src/mobile/main.ts: sanitizeSpaceHtml sanitizer present");
assert(mobileMain.includes("ev.source !== liveFrame.contentWindow"), "src/mobile/main.ts: postMessage ev.source verified");
assert(mobileMain.includes("data.nonce !== spaceBridgeNonce"), "src/mobile/main.ts: postMessage per-render nonce verified");

// 5. Shared crypto PBKDF2 upper bound
const sharedCrypto = read("src/shared/crypto-sync.ts");
assert(sharedCrypto.includes("1_000_000") && sharedCrypto.includes("Number.isInteger"), "src/shared/crypto-sync.ts: PBKDF2 iterations bounded");

// 6. Relay worker syntax & protocol invariants
const workerJs = read("relay-worker/src/worker.js");
assert(workerJs.includes("version: 2") && workerJs.includes("authHeader: true"), "relay-worker: advertises v2 authHeader capability on /health");
assert(workerJs.includes('"Sec-WebSocket-Protocol": selectedProto'), "relay-worker: echoes Sec-WebSocket-Protocol on 101");
assert(workerJs.includes("MAX_CLIENTS_PER_ROOM"), "relay-worker: enforces client connection cap");
assert(workerJs.includes("message.byteLength"), "relay-worker: checks binary size before TextDecoder");
try {
  execFileSync(process.execPath, ["--check", path.join(ROOT, "relay-worker/src/worker.js")], { stdio: "pipe" });
  checks.push("OK: relay-worker/src/worker.js passes node --check");
} catch (err) {
  errors.push(`FAIL: relay-worker/src/worker.js syntax error: ${err.message}`);
}

// 7. macOS Swift security & reliability invariants
const macApp = read("macos/Sources/AppController.swift");
assert(macApp.includes("func isBundledUiUrl("), "macOS AppController: bundled ui/ origin check present");
assert(macApp.includes("decidePolicyFor navigationAction"), "macOS AppController: uiWebView navigation guard present");
assert(macApp.includes("isSafeExternalHttpUrl("), "macOS AppController: http/https scheme check on NSWorkspace.open");
assert(
  (macApp.match(/relayService\?\.stop\(\)/g) || []).length === 1,
  "macOS AppController: relayService?.stop() only called in applicationWillTerminate (not download handlers)"
);
assert(
  (macApp.match(/UUID\(uuidString:/g) || []).length === 1,
  "macOS AppController: all DataStore lookups go through deterministicDataStoreUUID"
);
const macExt = read("macos/Sources/ExternalTransport.swift");
assert(macExt.includes("getaddrinfo(") && macExt.includes("isForbiddenSockaddr("), "macOS ExternalTransport: webhook DNS + IP SSRF guard present");
const macProxy = read("macos/Sources/MuseCodeProxy.swift");
assert(macProxy.includes("addingReportingOverflow") && macProxy.includes("isAllowedLoopbackHost"), "macOS MuseCodeProxy: chunked overflow & DNS rebinding guards present");
const macRelay = read("macos/Sources/RelayService.swift");
assert(macRelay.includes("Bearer \\(hostToken)") && macRelay.includes("probeRelayWorkerSupportsHeaderAuth"), "macOS RelayService: prefers Bearer header auth with explicit v1 Worker version probe");
assert(macRelay.includes("seenE2eeReplayKeys") && macRelay.includes("maxRelayBodyBytes"), "macOS RelayService: E2EE replay guard & body cap present");
const macUpdater = read("macos/Sources/Updater.swift");
assert(macUpdater.includes("/lucaisgrowing/muse-switcher/releases/download/") && macUpdater.includes("--proto-redir"), "macOS Updater: repo path & curl https-only redirect guard present");

// 8. Windows Rust security & reliability invariants
const winLib = read("windows/src-tauri/src/lib.rs");
assert(!winLib.includes("block_on("), "Windows lib.rs: no main-thread block_on deadlock");
const winMgr = read("windows/src-tauri/src/manager.rs");
assert(winMgr.includes("fn is_safe_account_id(") && winMgr.includes("fn safe_profile_dir("), "Windows manager.rs: account profile path traversal guard present");
assert(winMgr.includes("fn remap_group_chat_account_ids("), "Windows manager.rs: backup import migrates group chat account references");
assert(winMgr.includes("fn is_safe_external_http_url("), "Windows manager.rs: openExternalUrl http/https scheme guard present");
const winRelay = read("windows/src-tauri/src/relay.rs");
assert(winRelay.includes("Bearer {host_token}") && winRelay.includes("probe_relay_worker_supports_header_auth"), "Windows relay.rs: prefers Bearer header auth with explicit v1 Worker version probe");
assert(winRelay.includes("seen_replay_keys") && winRelay.includes("diag{:08x}"), "Windows relay.rs: E2EE replay guard & zero-padded diag_room present");
const winProxy = read("windows/src-tauri/src/muse_code_proxy.rs");
assert(winProxy.includes("is_allowed_loopback_host") && winProxy.includes("MAX_PROXY_RESPONSE_BYTES"), "Windows muse_code_proxy.rs: loopback host & response cap present");
const winProxyRelay = read("windows/src-tauri/src/proxy_relay.rs");
assert(winProxyRelay.includes("is_http_connect_200") && winProxyRelay.includes("impl Drop for ProxyRelay"), "Windows proxy_relay.rs: strict CONNECT status & Drop cleanup present");
const winUpdater = read("windows/src-tauri/src/updater.rs");
assert(winUpdater.includes("/lucaisgrowing/muse-switcher/releases/download/") && winUpdater.includes("is_trusted_updater_hop"), "Windows updater.rs: repo path & per-hop redirect allowlist present");
const winGroup = read("windows/src-tauri/src/group_engine.rs");
assert(winGroup.includes("kill_on_drop(true)") && winGroup.includes("parsed.set_host("), "Windows group_engine.rs: CLI kill_on_drop & trailing-dot DNS pin normalization present");
const winScripts = read("windows/src-tauri/src/muse_scripts.rs");
assert(!winScripts.includes('.replace("__ADAPTER__", &a_json)\n    .replace("__JOB_ID__"'), "Windows muse_scripts.rs: single JSON payload substitution (no chained replace injection)");

// 9. v1.9.0 Group Chat parity & security invariants
const mermaidLite = read("src/renderer/mermaid-lite.ts").replace(/\/\*[\s\S]*?\*\//g, "").replace(/\/\/.*$/gm, "");
assert(!mermaidLite.includes("foreignObject"), "mermaid-lite.ts: zero <foreignObject> in code (Canvas PNG safe)");
assert(macApp.includes("stopGroupGeneration") && macApp.includes("saveGroupShareImage") && macApp.includes("runCommanderPipeline"), "macOS AppController: v1.9.0 commander/stop/share IPCs present");
assert(winMgr.includes("stopGroupGeneration") && winMgr.includes("saveGroupShareImage") && winMgr.includes("run_commander_pipeline"), "Windows manager.rs: v1.9.0 commander/stop/share IPCs present");
assert(macApp.includes("groupRunGen") && winMgr.includes("group_cancel_flags"), "Both platforms track group generation cancellation cleanly");

// 10. v1.9.1 Shared Relay Vault & Auto-Handoff security invariants
const macVault = read("macos/Sources/RelayVaultService.swift");
assert(
  macVault.includes("resolveSafeLocalVaultRoot") &&
    macVault.includes("isSafeVaultFileName") &&
    macVault.includes("O_NOFOLLOW") &&
    macVault.includes("resolvingSymlinksInPath"),
  "macOS RelayVaultService: O_NOFOLLOW symlink-safe IO, canonical containment & filename guard present"
);
assert(
  macVault.includes("https://www.googleapis.com/drive/v3/files") &&
    macVault.includes("NoRedirectRelayVaultDelegate") &&
    macVault.includes("isValidDriveId") &&
    macVault.includes("redactToken"),
  "macOS RelayVaultService: Google Drive host pinned, ID validated, redirects disabled & tokens redacted"
);
assert(
  macVault.includes("autoRelayCooldownMs") &&
    macApp.includes("relayVaultInFlight") &&
    macApp.includes("relayVaultLatchedAccounts"),
  "macOS RelayVault: anti-loop cooldown, hysteresis latch & in-flight reentrancy guard present"
);
const winVault = read("windows/src-tauri/src/relay_vault.rs");
assert(
  winVault.includes("resolve_safe_local_vault_root") &&
    winVault.includes("is_safe_vault_file_name") &&
    winVault.includes("Prefix::Disk") &&
    winVault.includes("is_symlink_path"),
  "Windows relay_vault.rs: disk-only UNC block, symlink rejection & filename guard present"
);
assert(
  winVault.includes("https://www.googleapis.com/drive/v3/files") &&
    winVault.includes("Policy::none()") &&
    winVault.includes("is_valid_drive_id") &&
    winVault.includes("to_ascii_lowercase"),
  "Windows relay_vault.rs: Google Drive pinned, ID validated, redirects disabled & UTF-8-safe XML parser present"
);
assert(
  winVault.includes("AUTO_RELAY_COOLDOWN_MS") &&
    winMgr.includes("relay_vault_sem") &&
    winMgr.includes("relay_vault_latched_accounts"),
  "Windows relay_vault: anti-loop cooldown, hysteresis latch & RAII semaphore guard present"
);

// 11. Anti-false-logout invariants (never auto-hit /api/logout or invalidate on transient 403 / arbitrary /api/* 401)
assert(
  !macApp.includes("https://muse.ai/api/logout"),
  "macOS AppController: must never auto-navigate to /api/logout on heuristic staleSession"
);
const macScripts = read("macos/Sources/MuseScripts.swift");
assert(
  !macScripts.includes("markAuthInvalid('muse_sub_auth')") &&
    !macScripts.includes("markAuthInvalid('http_401')") &&
    macScripts.includes("authCheck.failCount >= 2") &&
    !winScripts.includes("markAuthInvalid('muse_sub_auth')") &&
    !winScripts.includes("markAuthInvalid('http_401')") &&
    winScripts.includes("authCheck.failCount >= 2"),
  "Both platforms: require >=2 core-auth 401 failures and never invalidate on quota action or arbitrary /api/* errors"
);

// 12. PoC dedicated group-chat WebView invariants (friendfish/muse-switcher#1, release default off + separate candidate build)
assert(
  macApp.includes("#if MUSE_POC_CANDIDATE_BUILD") &&
    macApp.includes("let IS_POC_CANDIDATE_BUILD = false") &&
    macApp.includes("pocGroupWebViewEnabled: Bool = resolveDefaultPocGroupWebViewEnabled()"),
  "macOS AppController: release PoC global switch stays default OFF while separate candidate build defaults ordinary startup ON"
);
assert(
  macApp.includes("POC_GROUP_WEBVIEW_ENABLED ? groupPool[accountId] : warmPool[accountId]"),
  "macOS AppController: groupTurnView resolves to groupPool only when PoC flag is on (no main-view fallback)"
);
assert(
  macApp.includes("entry = try ensureGroupView(member.key.id)"),
  "macOS AppController: group turn entry swaps to dedicated group view under PoC flag"
);
assert(
  macApp.includes("guard let entry = groupTurnView(forAccountId: accId) else { continue }") &&
    macApp.includes("let entry = groupTurnView(forAccountId: sender.id)") &&
    macApp.includes("let prevEntry = groupTurnView(forAccountId: prevSender.id)") &&
    macApp.includes("let wv = groupTurnView(forAccountId: member.key.id)?.webView") &&
    !macApp.includes("warmPool[sender.id]") &&
    !macApp.includes("warmPool[prevSender.id]") &&
    !macApp.includes("warmPool[member.key.id]?.webView"),
  "macOS AppController: group stop/skip/reroute/capture bypasses resolve via groupTurnView, never warmPool directly"
);
assert(
  (macApp.match(/if role == \.group \{/g) || []).length === 4,
  "macOS AppController: WarmMuseView group-role gates present in didFinish, process-terminate and navigation-error paths"
);
const ensureGroupBody = macApp.slice(
  macApp.indexOf("private func ensureGroupView"),
  macApp.indexOf("private func scheduleGroupViewIdleRelease")
);
assert(
  ensureGroupBody.includes("role: .group") &&
    !ensureGroupBody.includes("releaseSameProxyPeers") &&
    !ensureGroupBody.includes("ensureAccountView"),
  "macOS AppController: ensureGroupView creates a .group view without warm-pool eviction or main-view creation"
);
assert(
  macApp.includes("if POC_GROUP_WEBVIEW_ENABLED && !entry.ready {") &&
    macApp.includes("群聊专用视图未就绪（PoC），已阻止发送以免污染主聊天，请重试"),
  "macOS AppController: PoC group view not-ready fails closed instead of sending via main chat"
);

assert(
  macApp.includes("for entry in groupPool.values { await syncPluginsToView(entry) }"),
  "macOS AppController: plugin sync (auto-approve toggle) reaches dedicated group views"
);
assert(
  macApp.includes("strictGuard: pocMuseMember") &&
    macApp.includes("cancelJobIds: [info.jobId]") &&
    macApp.includes("invalidateAccountSession(id)") &&
    macApp.includes("let maybeSubmitted"),
  "macOS AppController: PoC strict send guard, pending-job cancellation and session invalidation wired"
);
const macScriptsGuard = read("macos/Sources/MuseScripts.swift");
assert(
  macScriptsGuard.includes("window.__museCancelGroupJobs") &&
    macScriptsGuard.includes("submitBlockedReason") &&
    macScriptsGuard.includes("jobRec.submitted = true") &&
    macScriptsGuard.includes("wrong_host") &&
    macScriptsGuard.includes("route_changed"),
  "macOS MuseScripts: strict guard revokes pending submits and submits at most once per job"
);

assert(
  macApp.includes("guard POC_GROUP_WEBVIEW_ENABLED else { return }") &&
    macApp.includes('#"^/(thread|c|chat|s)/(new|new-chat|new_chat|create|draft)(/|$)"#') &&
    macApp.includes('m.status == "queued" || m.status == "sending" || m.status == "streaming"'),
  "macOS AppController: session invalidation marking is PoC-gated, placeholder path exact, targeted stop status-guarded"
);

assert(
  macApp.includes("info.msgGen == (messageTurnGen[messageId] ?? 0)") &&
    macApp.includes("expectedMsgGen: job.msgGen") &&
    macApp.includes("expectedMsgGen: wj.msgGen"),
  "macOS AppController: dispatch carries enqueue msgGen, targeted stop verifies job generation"
);

assert(
  macApp.includes("clickStopButton: false") && macScriptsGuard.includes("remote_stop_unproven"),
  "macOS PoC stop is fail-closed: revokes pending jobs, never clicks page stop button (P05)"
);

assert(
  macScriptsGuard.includes("const urlOnlyOk = urlMatch === true && !job.strictGuard;"),
  "macOS PoC poll sampling requires new user-turn evidence, same-path URL alone never captures previous reply"
);

const macGroupObserver = read("macos/Sources/GroupSessionObserver.swift");
const macGroupSession = read("macos/Sources/GroupSession.swift");
assert(
  macApp.includes("private func recoveryObserver(") &&
    macApp.includes("customWebView: target.customWebView") &&
    macGroupObserver.includes("return 'unbound';") &&
    macGroupObserver.includes('if outcome == "unbound"') &&
    macGroupSession.includes("struct RecoveryQueue") &&
    macApp.includes("private func enqueueColdRecovery(") &&
    macApp.includes("private func runColdRecoveryTicket("),
  "macOS PoC recovery coalesces cold account verifications with cooldown-aware bounded retries"
);

const streamTrackerBody = macScriptsGuard.slice(
  macScriptsGuard.indexOf("static let groupStreamTrackerInitJs:"),
  macScriptsGuard.indexOf("static let runtimeInitJs:")
);
const stopJsBody = macScriptsGuard.slice(
  macScriptsGuard.indexOf("const inspectDomTurn = () =>"),
  macScriptsGuard.indexOf("for (const sel of (adapter.stopButtonSelectors")
);
assert(
  macGroupSession.includes('environment["MUSE_SWITCHER_POC_STOP_MODE"]') &&
    macApp.includes("let POC_GROUP_STOP_MODE = owningController.effectivePocStopMode") &&
    macApp.includes("if role == .group && POC_GROUP_STOP_MODE == .abortStream") &&
    macApp.includes("experimentalAction: allowedAction.rawValue") &&
    macApp.includes("GroupSession.beginStop(") &&
    macApp.includes("GroupSession.preserveStoppedContent(") &&
    macApp.includes("GroupSession.applyStopReceipt(") &&
    macScriptsGuard.includes("static let groupStreamTrackerInitJs:") &&
    !macScriptsGuard.includes("window.__musePocStopMode") &&
    !streamTrackerBody.includes("matchesPrompt") &&
    !streamTrackerBody.includes("promptFields") &&
    !streamTrackerBody.includes("promptText") &&
    !stopJsBody.includes("promptText") &&
    stopJsBody.includes("onClickProbe") &&
    !stopJsBody.includes("pointerdown") &&
    !stopJsBody.includes("mousedown"),
  "macOS PoC opt-in P05b stop modes use per-call authorization, structured turn-ID ownership, and click-delivery probing without synthetic press events"
);

assert(
  macApp.includes("let waiter = Task<Void, Never>") &&
    macGroupSession.includes("static func isMuseDispatchValid(") &&
    macGroupSession.includes("static func isContinuationMemberValid(") &&
    macGroupSession.includes("struct PendingTurnLedger") &&
    macGroupSession.includes("mutating func clearRecoveryForDeletion()") &&
    macGroupSession.includes("func needsColdRecoveryCheck(authState: String)") &&
    macGroupSession.includes("private(set) var pendingLoginVerification = false") &&
    macGroupSession.includes("private var inFlight: [String: Ticket] = [:]") &&
    macScriptsGuard.includes("static func buildReconcilePendingGroupJobJs(") &&
    macApp.includes("private var pendingTurnLedger = GroupSession.PendingTurnLedger()") &&
    macApp.includes("groupSessions[id]?.clearRecoveryForDeletion()") &&
    !macApp.includes("groupSessions.removeValue(forKey: id)") &&
    macApp.includes("private func isMemberValidForGroupContinuation(") &&
    macApp.includes("private func captureDispatchAccountGenerations()") &&
    macApp.includes("dispatchAccountGens: dispatchAccountGens") &&
    macApp.includes("groupSessions[id]?.noteLoginDataWritten()") &&
    !macApp.includes("pendingColdLoginGen"),
  "macOS PoC pending-turn boundary ledger, monotonic deletion tombstones, multi-round continuation isolation, and cold recovery filtering wired"
);

const macModels = read("macos/Sources/Models.swift");
const reconcileHeader = macScriptsGuard.slice(
  macScriptsGuard.indexOf("static func buildReconcilePendingGroupJobJs("),
  macScriptsGuard.indexOf("const clearUnsubmittedDraft =")
);
assert(
  macModels.includes("struct GroupThreadLedgerSnapshot") &&
    macModels.includes("var groupThreadLedger: GroupThreadLedgerSnapshot") &&
    macModels.includes("static func saveAtomic(_ store: MuseStoreFile, to url: URL) -> Bool") &&
    !macModels.slice(macModels.indexOf("struct PersistedConfirmedBoundary"), macModels.indexOf("struct MuseStoreFile")).includes("promptText") &&
    !reconcileHeader.includes("promptText") &&
    macGroupSession.includes("static func retireMemberTurns(") &&
    macGroupSession.includes("mutating func revokeRuntimeExecution(forAccount accountId: String)") &&
    macGroupSession.includes("mutating func claimFormalThreadFromPlaceholder(") &&
    macGroupSession.includes("mutating func revokeExplicitlyUnsubmitted(") &&
    macScriptsGuard.includes("recoverTurn") &&
    macScriptsGuard.includes("recover_id_mismatch") &&
    macScriptsGuard.includes("placeholder_ownership_unproven") &&
    macApp.includes("pendingTurnLedger.revokeRuntimeExecution(forAccount: accountId)") &&
    macApp.includes("private func isDispatchQualified(") &&
    macApp.includes("GroupSession.retireMemberTurns(") &&
    macApp.includes("func tryRecoverJobAfterReload()"),
  "macOS PoC separates thread ownership, prose-free persisted boundaries, runtime execution leases, reload ID verification, and 4-checkpoint member retirement"
);

const stopEvidenceTest = read("src/tests/group-stop-evidence.test.ts");
const pocHarness = read("src/tests/helpers/group-poc-harness.ts");
assert(
  macGroupSession.includes("struct SiteEvidenceProvider") &&
    macGroupSession.includes("enum CreationEvidence:") &&
    macGroupSession.includes("enum SubmissionEvidence:") &&
    macGroupSession.includes("struct FirstSendPermit:") &&
    macGroupSession.includes("mutating func evaluateCreationGate(") &&
    macGroupSession.includes("mutating func markAttemptDeliveryUnknown(") &&
    macGroupSession.includes("func canExecuteTargetedStop(") &&
    macScriptsGuard.includes("verifiedUserId: String = \"\"") &&
    macScriptsGuard.includes("submission_evidence_unverified") &&
    macApp.includes("var siteEvidenceProvider: GroupSession.SiteEvidenceProvider = .unknown") &&
    macApp.includes("pendingTurnLedger.evaluateCreationGate(") &&
    macApp.includes("pendingTurnLedger.canExecuteTargetedStop("),
  "macOS PoC enforces independent creation/submission site evidence (.unknown default), 1-shot FirstSendPermit separation, and shared targeted-stop verification"
);

assert(
  macGroupSession.includes("static func sanitizePageOrderIds(") &&
    macGroupSession.includes("static func isOrderedSubsequence(") &&
    macGroupSession.includes("static func validatePreSendDomHistory(") &&
    macModels.includes("var assistantIds: [String]?") &&
    macScriptsGuard.includes("confirmedAssistantIds") &&
    macScriptsGuard.includes("tailMissingInDom") &&
    !macGroupSession.includes("mergeOrderedIds(") &&
    !stopEvidenceTest.includes("mergeIds(requiredBaselineIds") &&
    !pocHarness.includes("mergeIds(requiredBaselineIds") &&
    fs.existsSync(path.join(ROOT, "src/tests/group-poc-functional-53.test.ts")) &&
    fs.existsSync(path.join(ROOT, "src/tests/group-poc-diagnostic-15.test.ts")),
  "macOS PoC preserves exact page order on every attempt without requiredBaselineIds prepending, locks multi-row contiguous assistant chains, and maintains separate 53+15 offline suites"
);

const siteEvidenceBody = macScriptsGuard.slice(
  macScriptsGuard.indexOf("static let groupSiteEvidenceInitJs:"),
  macScriptsGuard.indexOf("static let groupStreamTrackerInitJs:")
);
assert(
  siteEvidenceBody.length > 0 &&
    !siteEvidenceBody.includes("promptText") &&
    !siteEvidenceBody.includes("matchesPrompt") &&
    !siteEvidenceBody.includes("promptFields") &&
    macGroupSession.includes("final class LiveSiteEvidenceBook") &&
    macGroupSession.includes("func ingestPageMessage(") &&
    macApp.includes("private let liveSiteEvidenceBook = GroupSession.LiveSiteEvidenceBook()") &&
    macApp.includes("self.siteEvidenceProvider = liveSiteEvidenceBook.provider") &&
    macApp.includes("WeakGroupEvidenceBridgeHandler") &&
    macApp.includes('removeScriptMessageHandler(forName: "museGroupEvidence")') &&
    macApp.includes("fileprivate func handleGroupEvidenceBridgeMessage("),
  "macOS PoC wires prose-free official-site protocol evidence collector exclusively on dedicated group WebViews with fail-closed .unknown fallback"
);

assert(
  macGroupSession.includes("struct TargetedStopSnapshot:") &&
    macGroupSession.includes("struct TargetedStopAuthorization:") &&
    macGroupSession.includes("mutating func refreshTargetedStopRequest(") &&
    macGroupSession.includes("mutating func consumeTargetedStopRequest(") &&
    macGroupSession.includes("已停止本地采集；已触发本轮停止控件（current_turn），服务端是否中断仍待刷新确认") &&
    macScriptsGuard.includes("resolveStrictComposerRoot") &&
    macScriptsGuard.includes("composerEpisode") &&
    macScriptsGuard.includes("isProvenComposerCandidate") &&
    macScriptsGuard.includes("snapshotMatchesCurrentTurn") &&
    macApp.includes("pendingTurnLedger.refreshTargetedStopRequest(") &&
    macApp.includes("pendingTurnLedger.consumeTargetedStopRequest("),
  "macOS PoC binds causal composer Send->generating transition, reuses a single one-time TargetedStopSnapshot per turn, and preserves unconfirmed remote stop wording"
);

const macGroupSessionTests = read("macos/Tests/GroupSessionTests.swift");
const probeBody = macScriptsGuard.slice(
  macScriptsGuard.indexOf("static func buildGroupThreadProbeJs("),
  macScriptsGuard.indexOf("static func buildGroupUnknownEvidenceCheckJs(")
);
function hasEnumComparisonAfterCall(src, fnName) {
  let idx = 0;
  while ((idx = src.indexOf(`${fnName}(`, idx)) !== -1) {
    let depth = 1;
    let k = idx + fnName.length + 1;
    while (k < src.length && depth > 0) {
      if (src[k] === "(") depth++;
      else if (src[k] === ")") depth--;
      k++;
    }
    const after = src.slice(k, k + 40);
    if (/^\s*[!=]=\s*\.[A-Za-z_]/.test(after)) return true;
    idx = k;
  }
  return false;
}
assert(
  macApp.includes("var currentNoticeForTesting: String? { notice }") &&
    !macApp.includes("var currentNoticeForTesting: String {") &&
    macGroupSession.includes("CFGetTypeID(n) == CFBooleanGetTypeID()") &&
    probeBody.includes("el.getAttribute('data-message-role') || el.getAttribute('data-message-author-role')") &&
    macApp.includes("struct PendingInFlightStopIntent") &&
    macApp.includes("func settleInFlightStopIntent(") &&
    macApp.includes("hasUnstoppedInFlightJobs") &&
    macGroupSessionTests.includes("let book = GroupSession.LiveSiteEvidenceBook()") &&
    macGroupSessionTests.includes("verifiedSource: src1") &&
    !hasEnumComparisonAfterCall(macGroupSessionTests, "beginFormalSendAttempt"),
  "macOS Swift targets enforce CFBooleanGetTypeID strictInt, probe author-role parity, repeated-stop guard, unified in-flight poll/stop state machine, and LiveSiteEvidenceBook verifiedSource tests"
);

const macGroupWebKitTests = read("macos/Tests/GroupControllerWebKitTests.swift");
assert(
  macGroupSession.includes('static let unverifiedHistoricalBindingError = "历史绑定缺少可复核的旁聊归属，未发送。请重新确认旁聊或开启新话题。"') &&
    macGroupSession.includes("func canReuseFormalThreadForSend(") &&
    macGroupSession.includes("private mutating func bindVerifiedNewFormalThread(") &&
    !macGroupSession.includes("func verifyOrBindFormalThread(") &&
    !macGroupSession.includes("for b in g.threadBindings") &&
    macGroupSession.includes("guard rec.retired || boundary != nil || pending != nil else { continue }") &&
    macGroupSession.includes("guard state.retired || state.confirmedBoundary != nil || effectivePending != nil else {") &&
    macApp.includes("currentSource: sessionSource(member.key.id, for: entry.webView)") &&
    macGroupWebKitTests.includes("pocGroupWebViewEnabled: false") &&
    macGroupWebKitTests.includes("MainWindowStartupCase.allCases") &&
    macGroupWebKitTests.includes("GroupSession.unverifiedHistoricalBindingError"),
  "macOS PoC forbids synthesizing or persisting bare URLs as confirmed side-chat ownership, unifies reuse gates on canReuseFormalThreadForSend, and covers legacy-to-PoC 3-state WebKit regression"
);

const buildAppSh = read("scripts/build-app.sh");
const buildDmgSh = read("scripts/build-dmg.sh");
const testGroupSessionSh = read("scripts/test-group-session.sh");
const pkgJson = read("package.json");
const hasEmptyBashArray = [buildAppSh, buildDmgSh, testGroupSessionSh].some((sh) =>
  /^[ \t]*[A-Za-z_][A-Za-z0-9_]*=\(\s*\)/m.test(sh)
);
assert(
  !hasEmptyBashArray &&
    pkgJson.includes('"build:app": "bash scripts/build-app.sh"') &&
    pkgJson.includes('"build:app:candidate": "bash scripts/build-app.sh --candidate"') &&
    buildAppSh.includes('if [[ "${1:-}" == "--candidate" ]]; then') &&
    buildAppSh.includes('OUT_ROOT="$ROOT_DIR/dist/candidate"') &&
    buildAppSh.includes("SWIFT_FLAGS=(-O -DMUSE_POC_CANDIDATE_BUILD)") &&
    buildAppSh.includes("SWIFT_FLAGS=(-O)") &&
    buildAppSh.includes('swiftc "${SWIFT_FLAGS[@]}" \\') &&
    !buildAppSh.includes("SWIFT_EXTRA_FLAGS") &&
    testGroupSessionSh.includes("-DMUSE_POC_CANDIDATE_BUILD") &&
    testGroupSessionSh.includes('env -u MUSE_SWITCHER_POC_GROUP_WEBVIEW "$BUILD_DIR/GroupControllerWebKitTests"') &&
    macGroupSession.includes("static func resolveDefaultPocGroupWebViewEnabled(") &&
    macGroupSession.includes('if raw == "0" || raw == "false" || raw == "no" { return false }') &&
    macGroupWebKitTests.includes('unsetenv("MUSE_SWITCHER_POC_GROUP_WEBVIEW")') &&
    macGroupWebKitTests.includes("delayNewChatMs: 1300") &&
    macGroupWebKitTests.includes("no_composer_then_switch") &&
    macGroupWebKitTests.includes("switch_before_delayed_click") &&
    macGroupWebKitTests.includes("switch_before_enter_fallback"),
  "macOS candidate & release build scripts stay Bash 3.2 set -u compatible (non-empty SWIFT_FLAGS, 0 empty arrays) while keeping release default OFF and candidate ordinary startup ON"
);

const siteEvidenceTest = read("src/tests/group-site-evidence.test.ts");
const creationGateBody = macGroupSession.slice(
  macGroupSession.indexOf("private mutating func _evaluateCreationGate("),
  macGroupSession.indexOf("func evaluateSubmissionEvidence(")
);
const creationDiagJsStart = macScripts.indexOf("creationDiag(createActionId) {");
const creationDiagJsBody =
  creationDiagJsStart >= 0 ? macScripts.slice(creationDiagJsStart, macScripts.indexOf("retireCreation(createActionId) {", creationDiagJsStart)) : "";
assert(
  macGroupSession.includes("struct CreationWaitDiagnostics") &&
    macGroupSession.includes('"read_but_unconfirmed"') &&
    macGroupSession.includes('"page_unreadable"') &&
    macGroupSession.includes("停在「读取页面」") &&
    macGroupSession.includes("停在「确认新建」") &&
    macGroupSession.includes("零绑定、零输入、零发送") &&
    creationGateBody.length > 0 &&
    !creationGateBody.includes("CreationWaitDiagnostics") &&
    !creationGateBody.includes("creationDiag") &&
    macApp.includes("createDiag.recordGate(gateDecision)") &&
    macApp.includes("createDiag.probeOk += 1") &&
    macApp.includes("createDiag.probeFail += 1") &&
    macApp.includes("MuseScripts.buildGroupCreationDiagJs(createActionId: createActionId)") &&
    macApp.includes("createDiag.clickResult = .armRejected") &&
    macScripts.includes("armRejected: true") &&
    macScripts.includes("lastCreationDiag = null;") &&
    creationDiagJsBody.length > 0 &&
    !creationDiagJsBody.includes("formalThreadId") &&
    !creationDiagJsBody.includes("beforeThreadId") &&
    !creationDiagJsBody.includes("pathname") &&
    macGroupSessionTests.includes("Review #6587823773") &&
    siteEvidenceTest.includes("creationDiag"),
  "macOS PoC P03 creation wait reports stage-specific, category/count-only diagnostics (page unreadable vs read-but-unconfirmed vs arm rejected) without feeding them into the creation gate or relaxing confirmation"
);

console.log(`[audit:gate] ${checks.length} passed, ${errors.length} failed.`);
if (errors.length > 0) {
  for (const e of errors) console.error("  " + e);
  process.exit(1);
}

