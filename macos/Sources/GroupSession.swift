import Foundation

/// An account generation owns its group jobs. A document owns only the observations
/// made on that page. Neither wall-clock timestamps nor cached UI state prove recovery.
struct GroupSession {
  struct Source: Equatable, Hashable {
    let view: ObjectIdentifier
    let document: UUID
    let generation: Int
  }

  static let unverifiedHistoricalBindingError = "历史绑定缺少可复核的旁聊归属，未发送。请重新确认旁聊或开启新话题。"

  private(set) var generation = 0
  private(set) var awaitingRecovery = false
  private(set) var pendingLoginVerification = false

  func source(view: AnyObject, document: UUID) -> Source {
    Source(view: ObjectIdentifier(view), document: document, generation: generation)
  }

  enum Change {
    case expiry, configuration, replacement
  }

  /// A configuration edit revokes independently, while preserving any pending
  /// imported-login verification onto the new generation.
  mutating func revoke(_ change: Change) -> Bool {
    if change == .expiry && awaitingRecovery {
      pendingLoginVerification = false
      return false
    }
    generation += 1
    switch change {
    case .expiry:
      awaitingRecovery = true
      pendingLoginVerification = false
    case .replacement:
      awaitingRecovery = true
      pendingLoginVerification = false
    case .configuration:
      break
    }
    return true
  }

  /// Marks that new login cookies were actually written during the current
  /// awaiting-recovery episode, so cold checks, refreshes, and proxy/timezone
  /// edits continue verifying it until confirmed or proven expired.
  mutating func noteLoginDataWritten() {
    if awaitingRecovery {
      pendingLoginVerification = true
    }
  }

  mutating func clearPendingLoginVerification() {
    pendingLoginVerification = false
  }

  /// Preserves the already-revoked monotonic generation as an in-process tombstone
  /// when an account is deleted, while clearing login/recovery flags so a later
  /// same-ID restore advances monotonically (e.g. 1 -> 2 -> 3) instead of colliding.
  mutating func clearRecoveryForDeletion() {
    awaitingRecovery = false
    pendingLoginVerification = false
  }

  /// Returns true when a cold account (no warm view) needs off-screen recovery
  /// verification on refresh: skips ordinary logged-out accounts that have no
  /// newly written login data awaiting verification.
  func needsColdRecoveryCheck(authState: String) -> Bool {
    awaitingRecovery && (authState != "logged_out" || pendingLoginVerification)
  }

  struct RetiredTurnRef: Equatable {
    let groupId: String
    let messageId: String
    let member: MemberKey
    let previousStatus: String
  }

  /// Synchronously retires queued, sending, and streaming assistant rows for the
  /// specified member keys (scoped to one group on member removal, or across all
  /// groups on account / external-agent deletion) and bumps their message turn
  /// generations so waiting queues, streaming callbacks, and auto-failover all stop.
  static func retireMemberTurns(
    for members: Set<MemberKey>,
    inGroupId targetGroupId: String? = nil,
    reason: String,
    in chats: inout [GroupChatRecord],
    generations: inout [String: Int]
  ) -> [RetiredTurnRef] {
    guard !members.isEmpty else { return [] }
    var retired: [RetiredTurnRef] = []
    for g in chats.indices {
      if let targetGroupId, chats[g].id != targetGroupId { continue }
      let gid = chats[g].id
      for i in chats[g].messages.indices {
        let message = chats[g].messages[i]
        guard message.role == "assistant",
              let sender = message.sender,
              members.contains(sender),
              ["queued", "sending", "streaming"].contains(message.status) else { continue }
        let prevStatus = message.status
        chats[g].messages[i].status = "error"
        chats[g].messages[i].error = reason
        generations[message.id, default: 0] += 1
        retired.append(RetiredTurnRef(groupId: gid, messageId: message.id, member: sender, previousStatus: prevStatus))
      }
    }
    return retired
  }

  /// Retire only outstanding turns of this account, including jobs which
  /// have not acquired a dedicated view. Return ids for removing live handles.
  static func retireTurns(for account: String, in chats: inout [GroupChatRecord],
                          generations: inout [String: Int]) -> [String] {
    retireMemberTurns(
      for: [MemberKey(kind: "muse", id: account)],
      inGroupId: nil,
      reason: "账号会话已失效，已停止本地采集。远端旁聊可能仍在生成",
      in: &chats,
      generations: &generations
    ).map(\.messageId)
  }

  /// Only a successful check started *after* revocation can end this episode.
  /// Recovery does not increment generation or re-enable any old job.
  mutating func recover(started: Source, current: Source?, verified: Bool) -> Bool {
    guard awaitingRecovery, verified, started.generation == generation, started == current else { return false }
    awaitingRecovery = false
    pendingLoginVerification = false
    return true
  }

  func isAccountEligible(authState: String, hasPageError: Bool) -> Bool {
    !awaitingRecovery && authState != "logged_out" && !hasPageError
  }

  /// Verifies that a Muse member still matches the account generation captured
  /// when the user initiated the dispatch and remains eligible for new stages.
  static func isMuseDispatchValid(
    accountId: String,
    dispatchGenerations: [String: Int],
    sessions: [String: GroupSession],
    authState: String,
    hasPageError: Bool
  ) -> Bool {
    guard let expectedGen = dispatchGenerations[accountId] else { return false }
    let session = sessions[accountId] ?? GroupSession()
    guard session.generation == expectedGen else { return false }
    return session.isAccountEligible(authState: authState, hasPageError: hasPageError)
  }

  /// Verifies that a member in an automatic follow-up stage/round/hop is still a
  /// current member of the group AND still matches the generation snapshot captured
  /// when the user initiated the dispatch (surviving delete + same-ID restore).
  static func isContinuationMemberValid(
    memberKey: MemberKey,
    groupMembers: [MemberKey],
    pocEnabled: Bool,
    accounts: [MuseAccountRecord],
    accountErrors: [String: String],
    sessions: [String: GroupSession],
    dispatchMuseGenerations: [String: Int],
    externalAgentIds: Set<String>,
    currentExternalGenerations: [String: Int] = [:],
    dispatchExternalGenerations: [String: Int] = [:]
  ) -> Bool {
    guard groupMembers.contains(memberKey) else { return false }
    if memberKey.kind == "muse" {
      guard let acc = accounts.first(where: { $0.id == memberKey.id }) else { return false }
      if pocEnabled {
        return isMuseDispatchValid(
          accountId: memberKey.id,
          dispatchGenerations: dispatchMuseGenerations,
          sessions: sessions,
          authState: acc.authState,
          hasPageError: accountErrors[memberKey.id] != nil
        )
      }
      return acc.authState != "logged_out"
    }
    guard externalAgentIds.contains(memberKey.id) else { return false }
    if let expectedExtGen = dispatchExternalGenerations[memberKey.id] {
      return (currentExternalGenerations[memberKey.id] ?? 0) == expectedExtGen
    }
    return true
  }

  // MARK: - Independent Site Evidence Interfaces (Creation & Submission, returning .unknown when unavailable)

  struct CreateOperationKey: Hashable, Equatable {
    let accountId: String
    let groupId: String
    let topicEpoch: Int
    let sessionGen: Int
    let createActionId: String
    let source: Source
  }

  enum CreationTarget: Hashable, Equatable {
    case directFormalThread(String)
    case dedicatedPlaceholder
  }

  enum CreationEvidence: Equatable {
    case unknown
    case mismatch
    case verified(operation: CreateOperationKey, target: CreationTarget)
  }

  struct CreationEvidenceQuery: Equatable {
    let operation: CreateOperationKey
    let currentSource: Source?
    let currentPathname: String
    let candidateFormalThreadId: String?
  }

  /// Category/count-only diagnostics for ONE dedicated side-chat creation wait (review #6587823773).
  /// Records which step stopped the first send, how many page reads succeeded, the last gate
  /// decision and in-page creation transaction categories. Never stores prompt text, thread ids,
  /// URLs, labels or request bodies. Purely observational: it never confirms or relaxes a creation.
  struct CreationWaitDiagnostics: Equatable {
    enum ClickResult: String, Equatable {
      case none
      case clicked
      case indeterminate
      case armRejected = "arm_rejected"
      case notFound = "not_found"
    }

    enum LastGate: String, Equatable {
      case none
      case waitReadOnly = "wait_read_only"
      case rejected
      case boundDirect = "bound_direct"
      case permittedPlaceholder = "permitted_placeholder"
    }

    enum Stage: String, Equatable {
      case clickNotTriggered = "click_not_triggered"
      case armRejected = "arm_rejected"
      case pageUnreadable = "page_unreadable"
      case readButUnconfirmed = "read_but_unconfirmed"
      case explicitStop = "explicit_stop"
      case confirmed
    }

    /// In-page creation transaction categories reported by `__museGroupEvidence.creationDiag`.
    struct SiteCreationDiag: Equatable {
      static let allowedOutcomes: Set<String> = [
        "pending", "verified_direct", "verified_placeholder", "mismatch",
        "non_2xx", "no_marker_post", "no_marker_get"
      ]
      var armed = false
      var createPost = 0
      var createRscGet = 0
      var resp2xx = 0
      var respNon2xx = 0
      var unclassifiedPost = 0
      var unclassifiedRscGet = 0
      var deniedPost = 0
      var outcome = "pending"

      init() {}

      /// Parses the in-page snapshot; returns nil when unavailable. Unknown outcome strings are
      /// coerced to `pending` so no free-form page text can reach logs or the error message.
      init?(json: [String: Any]?) {
        guard let json, (json["available"] as? Bool) == true else { return nil }
        func count(_ key: String) -> Int {
          let raw = (json[key] as? Int) ?? (json[key] as? NSNumber)?.intValue ?? 0
          return max(0, min(raw, 9_999))
        }
        armed = (json["armed"] as? Bool) == true
        createPost = count("createPost")
        createRscGet = count("createRscGet")
        resp2xx = count("resp2xx")
        respNon2xx = count("respNon2xx")
        unclassifiedPost = count("unclassifiedPost")
        unclassifiedRscGet = count("unclassifiedRscGet")
        deniedPost = count("deniedPost")
        let rawOutcome = (json["outcome"] as? String) ?? "pending"
        outcome = Self.allowedOutcomes.contains(rawOutcome) ? rawOutcome : "pending"
      }

      var outcomeLabel: String {
        switch outcome {
        case "verified_direct": return "已验证新正式旁聊"
        case "verified_placeholder": return "已验证专属占位"
        case "mismatch": return "与本次操作不匹配"
        case "non_2xx": return "非成功响应"
        case "no_marker_post": return "POST 响应无新建标记"
        case "no_marker_get": return "新建页 RSC 响应无新建标记"
        default: return "未收到新建响应"
        }
      }
    }

    var clickAttempts = 0
    var clickResult: ClickResult = .none
    var polls = 0
    var probeOk = 0
    var probeFail = 0
    var placeholderPathReads = 0
    var formalCandidateReads = 0
    var lastGate: LastGate = .none
    var site: SiteCreationDiag?

    init() {}

    var clickTriggered: Bool {
      clickResult == .clicked || clickResult == .indeterminate
    }

    mutating func recordGate(_ decision: PendingTurnLedger.CreationGateDecision) {
      switch decision {
      case .boundDirectFormalThread: lastGate = .boundDirect
      case .permittedDedicatedPlaceholder: lastGate = .permittedPlaceholder
      case .waitReadOnly: lastGate = .waitReadOnly
      case .rejected: lastGate = .rejected
      }
    }

    func stage(hasExplicitReason: Bool) -> Stage {
      if lastGate == .boundDirect || lastGate == .permittedPlaceholder { return .confirmed }
      // Explicit ledger/source rejections are always kept verbatim.
      if hasExplicitReason || lastGate == .rejected { return .explicitStop }
      if clickResult == .armRejected { return .armRejected }
      if !clickTriggered { return .clickNotTriggered }
      if probeOk == 0 { return .pageUnreadable }
      return .readButUnconfirmed
    }

    private var siteSummary: String {
      guard let s = site else { return "站点侧诊断不可读" }
      return "站点侧：登记\(s.armed ? "有效" : "已失效")、创建请求 \(s.createPost)、新建页 RSC \(s.createRscGet)、成功响应 \(s.resp2xx)、非成功响应 \(s.respNon2xx)、未归类同源 POST \(s.unclassifiedPost)、未归类 RSC \(s.unclassifiedRscGet)、已排除遥测/非聊天 POST \(s.deniedPost)、结果「\(s.outcomeLabel)」"
    }

    /// User-facing stop reason for the stages that have no explicit ledger/source rejection.
    /// Returns nil for `.confirmed` and `.explicitStop` (the explicit reason must be kept verbatim).
    func failureReason(hasExplicitReason: Bool) -> String? {
      let tail = "已阻止绑定、输入与发送（零绑定、零输入、零发送），主聊天未受影响"
      switch stage(hasExplicitReason: hasExplicitReason) {
      case .confirmed, .explicitStop:
        return nil
      case .armRejected:
        return "专属副聊天室创建未开始（PoC）：停在「登记新建」，页面拒绝登记本次新建（会话来源已变化或已有未决创建），未点击新建；\(tail)"
      case .clickNotTriggered:
        let clickPart = clickResult == .notFound
          ? "\(clickAttempts) 次尝试均未找到可用的新建入口"
          : "\(clickAttempts) 次尝试均未触发新建入口"
        return "专属副聊天室创建未开始（PoC）：停在「点击新建」，\(clickPart)；\(tail)"
      case .pageUnreadable:
        return "专属副聊天室创建凭据未确认（PoC）：停在「读取页面」，点击新建后 \(polls) 次页面读取均未成功，无法判断是否已新建；\(siteSummary)；\(tail)"
      case .readButUnconfirmed:
        let clickPart = clickResult == .indeterminate ? "（点击结果不确定，未重复点击）" : ""
        return "专属副聊天室创建凭据未确认（PoC）：停在「确认新建」\(clickPart)，已成功读取页面 \(probeOk)/\(polls) 次，但未收到本次新建的站点凭据（最后判定：等待只读；占位路径 \(placeholderPathReads) 次、新正式路径 \(formalCandidateReads) 次）；\(siteSummary)；空白页、占位路径或等待时长均不放行，\(tail)"
      }
    }

    /// Single desensitized Console line (categories and counts only).
    func logLine(hasExplicitReason: Bool) -> String {
      let s = site
      return [
        "MuseGroupPoC create_wait",
        "stage=\(stage(hasExplicitReason: hasExplicitReason).rawValue)",
        "click_attempts=\(clickAttempts)",
        "click_result=\(clickResult.rawValue)",
        "polls=\(polls)",
        "probe_ok=\(probeOk)",
        "probe_fail=\(probeFail)",
        "placeholder_reads=\(placeholderPathReads)",
        "formal_reads=\(formalCandidateReads)",
        "last_gate=\(lastGate.rawValue)",
        "site=\(s == nil ? "unavailable" : "available")",
        "site_armed=\(s?.armed == true ? 1 : 0)",
        "site_create_post=\(s?.createPost ?? 0)",
        "site_create_rsc_get=\(s?.createRscGet ?? 0)",
        "site_2xx=\(s?.resp2xx ?? 0)",
        "site_non2xx=\(s?.respNon2xx ?? 0)",
        "site_unclassified_post=\(s?.unclassifiedPost ?? 0)",
        "site_unclassified_rsc_get=\(s?.unclassifiedRscGet ?? 0)",
        "site_denied_post=\(s?.deniedPost ?? 0)",
        "site_outcome=\(s?.outcome ?? "unavailable")"
      ].joined(separator: " ")
    }
  }

  /// Original submission operation key:
  /// `(account, group, topicEpoch, originalSessionGen, jobId, attemptSeq)`.
  struct SubmitOperationKey: Hashable, Equatable {
    let accountId: String
    let groupId: String
    let topicEpoch: Int
    let sessionGen: Int
    let jobId: String
    let attemptSeq: Int
  }

  struct VerifiedSubmission: Equatable {
    let operation: SubmitOperationKey
    let formalThreadId: String
    let userId: String
    let createActionId: String?

    init(
      operation: SubmitOperationKey,
      formalThreadId: String,
      userId: String,
      createActionId: String? = nil
    ) {
      self.operation = operation
      self.formalThreadId = formalThreadId
      self.userId = userId
      self.createActionId = createActionId
    }
  }

  enum SubmissionEvidence: Equatable {
    case unknown
    case mismatch
    case verified(VerifiedSubmission)
  }

  struct SubmissionEvidenceQuery: Equatable {
    let operation: SubmitOperationKey
    let expectedFormalThreadId: String?
    let expectedCreateActionId: String?
  }

  struct SiteEvidenceProvider {
    let readCreation: (CreationEvidenceQuery) -> CreationEvidence
    let readSubmission: (SubmissionEvidenceQuery) -> SubmissionEvidence

    init(
      readCreation: @escaping (CreationEvidenceQuery) -> CreationEvidence = { _ in .unknown },
      readSubmission: @escaping (SubmissionEvidenceQuery) -> SubmissionEvidence = { _ in .unknown }
    ) {
      self.readCreation = readCreation
      self.readSubmission = readSubmission
    }

    static let unknown = SiteEvidenceProvider()
  }

  /// Deterministic in-memory site evidence store for offline tests.
  /// Production defaults to `SiteEvidenceProvider.unknown` whenever real site evidence is unavailable.
  final class MockSiteEvidenceBook {
    private struct StoredCreation {
      let operation: CreateOperationKey
      let target: CreationTarget
      var promotedFormalThreadId: String?
    }

    private var creationsByActionId: [String: StoredCreation] = [:]
    private var mismatchedCreateActionIds: Set<String> = []
    private var submissions: [VerifiedSubmission] = []
    private var mismatchedJobIds: Set<String> = []

    init() {}

    func recordDirectCreation(operation: CreateOperationKey, formalThreadId: String) {
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      mismatchedCreateActionIds.remove(operation.createActionId)
      creationsByActionId[operation.createActionId] = StoredCreation(
        operation: operation,
        target: .directFormalThread(cleanTid),
        promotedFormalThreadId: cleanTid
      )
    }

    func recordPlaceholderCreation(operation: CreateOperationKey, promotedFormalThreadId: String? = nil) {
      let cleanPromoted = promotedFormalThreadId?.trimmingCharacters(in: .whitespacesAndNewlines)
      mismatchedCreateActionIds.remove(operation.createActionId)
      creationsByActionId[operation.createActionId] = StoredCreation(
        operation: operation,
        target: .dedicatedPlaceholder,
        promotedFormalThreadId: (cleanPromoted?.isEmpty == false) ? cleanPromoted : nil
      )
    }

    func recordCreationMismatch(forCreateActionId actionId: String) {
      creationsByActionId.removeValue(forKey: actionId)
      mismatchedCreateActionIds.insert(actionId)
    }

    func recordSubmission(
      operation: SubmitOperationKey,
      formalThreadId: String,
      userId: String,
      createActionId: String? = nil
    ) {
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanUid = userId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanAction = createActionId?.trimmingCharacters(in: .whitespacesAndNewlines)
      mismatchedJobIds.remove(operation.jobId)
      submissions.removeAll { $0.operation == operation }
      submissions.append(VerifiedSubmission(
        operation: operation,
        formalThreadId: cleanTid,
        userId: cleanUid,
        createActionId: (cleanAction?.isEmpty == false) ? cleanAction : nil
      ))
      if let act = cleanAction, !act.isEmpty, var cr = creationsByActionId[act] {
        cr.promotedFormalThreadId = cleanTid
        creationsByActionId[act] = cr
      }
    }

    func recordSubmissionMismatch(forJobId jobId: String) {
      submissions.removeAll { $0.operation.jobId == jobId }
      mismatchedJobIds.insert(jobId)
    }

    func clearSubmissions() {
      submissions.removeAll()
      mismatchedJobIds.removeAll()
    }

    var provider: SiteEvidenceProvider {
      SiteEvidenceProvider(
        readCreation: { [weak self] query in
          guard let self else { return .unknown }
          let actionId = query.operation.createActionId
          if self.mismatchedCreateActionIds.contains(actionId) {
            return .mismatch
          }
          guard let stored = self.creationsByActionId[actionId] else {
            return .unknown
          }
          guard stored.operation == query.operation,
                query.currentSource == stored.operation.source else {
            return .mismatch
          }
          let candidateTid = query.candidateFormalThreadId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
          switch stored.target {
          case .directFormalThread(let expectedTid):
            if candidateTid.isEmpty {
              return .unknown
            }
            guard candidateTid == expectedTid else {
              return .mismatch
            }
            return .verified(operation: stored.operation, target: .directFormalThread(expectedTid))
          case .dedicatedPlaceholder:
            if candidateTid.isEmpty {
              guard PendingTurnLedger.isPlaceholderRoutePath(query.currentPathname) else {
                return .unknown
              }
              return .verified(operation: stored.operation, target: .dedicatedPlaceholder)
            }
            if let promoted = stored.promotedFormalThreadId, promoted == candidateTid {
              return .verified(operation: stored.operation, target: .directFormalThread(promoted))
            }
            return .mismatch
          }
        },
        readSubmission: { [weak self] query in
          guard let self else { return .unknown }
          if self.mismatchedJobIds.contains(query.operation.jobId) {
            return .mismatch
          }
          if let exact = self.submissions.first(where: { $0.operation == query.operation }) {
            if let expTid = query.expectedFormalThreadId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !expTid.isEmpty, exact.formalThreadId != expTid {
              return .mismatch
            }
            if let expAct = query.expectedCreateActionId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !expAct.isEmpty, exact.createActionId != expAct {
              return .mismatch
            }
            return .verified(exact)
          }
          // Same jobId with a different attemptSeq/sessionGen/slot, OR same slot+attemptSeq with a swapped jobId -> mismatch!
          let conflicting = self.submissions.contains { rec in
            rec.operation.jobId == query.operation.jobId ||
              (rec.operation.accountId == query.operation.accountId &&
               rec.operation.groupId == query.operation.groupId &&
               rec.operation.topicEpoch == query.operation.topicEpoch &&
               rec.operation.sessionGen == query.operation.sessionGen &&
               rec.operation.attemptSeq == query.operation.attemptSeq &&
               rec.operation.jobId != query.operation.jobId)
          }
          return conflicting ? .mismatch : .unknown
        }
      )
    }
  }

  /// Production fail-closed official-site evidence book populated strictly from verified
  /// dedicated `.group` `WKWebView` protocol receipts (`museGroupEvidence`).
  /// Unrecorded queries always return `.unknown` (0 blind bind/send, 0 automatic resend),
  /// while conflicting or malformed receipts monotonically latch `.mismatch`.
  final class LiveSiteEvidenceBook {
    private struct StoredCreation {
      let operation: CreateOperationKey
      let target: CreationTarget
      var promotedFormalThreadId: String?
      var promotedByJobId: String?
    }

    private enum CreationEntry {
      case verified(StoredCreation)
      case mismatch
    }

    private enum SubmissionEntry {
      case verified(VerifiedSubmission)
      case mismatch
    }

    private struct AccountBucket {
      var creationOrder: [String] = []
      var creationsByActionId: [String: CreationEntry] = [:]
      var submissionOrder: [SubmitOperationKey] = []
      var submissionsByOperation: [SubmitOperationKey: SubmissionEntry] = [:]
      var mismatchedJobOrder: [String] = []
      var mismatchedJobIds: Set<String> = []
    }

    private static let maxEntriesPerAccount = 256

    private var bucketsByAccount: [String: AccountBucket] = [:]

    init() {}

    static func strictInt(_ raw: Any?) -> Int? {
      if let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
      if let i = raw as? Int { return i }
      if let n = raw as? NSNumber {
        let d = n.doubleValue
        guard d.isFinite, d == d.rounded(.towardZero),
              d >= Double(Int32.min), d <= Double(Int32.max) else {
          return nil
        }
        return n.intValue
      }
      return nil
    }

    private static func upsertCreationEntry(
      _ bucket: inout AccountBucket,
      actionId: String,
      entry: CreationEntry
    ) {
      if bucket.creationsByActionId[actionId] == nil {
        bucket.creationOrder.append(actionId)
      }
      bucket.creationsByActionId[actionId] = entry
    }

    private static func upsertSubmissionEntry(
      _ bucket: inout AccountBucket,
      operation: SubmitOperationKey,
      entry: SubmissionEntry
    ) {
      if bucket.submissionsByOperation[operation] == nil {
        bucket.submissionOrder.append(operation)
      }
      bucket.submissionsByOperation[operation] = entry
    }

    private static func markJobMismatch(_ bucket: inout AccountBucket, jobId: String) {
      if !bucket.mismatchedJobIds.contains(jobId) {
        bucket.mismatchedJobIds.insert(jobId)
        bucket.mismatchedJobOrder.append(jobId)
      }
      for key in Array(bucket.submissionsByOperation.keys) where key.jobId == jobId {
        bucket.submissionsByOperation[key] = .mismatch
      }
    }

    /// Returns true only when `byJobId` is allowed to poison `actionId` (i.e. `actionId` is not
    /// an already-completed direct creation or a placeholder already promoted by a different job).
    private static func canPoisonCreateAction(
      _ bucket: AccountBucket,
      actionId: String,
      byJobId: String?
    ) -> Bool {
      guard let existing = bucket.creationsByActionId[actionId] else {
        return true
      }
      switch existing {
      case .mismatch:
        return true
      case .verified(let stored):
        guard let byJobId else {
          return true
        }
        switch stored.target {
        case .directFormalThread:
          return false
        case .dedicatedPlaceholder:
          if let ownerJob = stored.promotedByJobId {
            return ownerJob == byJobId
          }
          return true
        }
      }
    }

    private static func trimBucketIfNeeded(_ bucket: inout AccountBucket) {
      while bucket.creationOrder.count > Self.maxEntriesPerAccount {
        let oldest = bucket.creationOrder.removeFirst()
        bucket.creationsByActionId.removeValue(forKey: oldest)
      }
      while bucket.submissionOrder.count > Self.maxEntriesPerAccount {
        let oldestOp = bucket.submissionOrder.removeFirst()
        bucket.submissionsByOperation.removeValue(forKey: oldestOp)
      }
      while bucket.mismatchedJobOrder.count > Self.maxEntriesPerAccount {
        let oldestJob = bucket.mismatchedJobOrder.removeFirst()
        bucket.mismatchedJobIds.remove(oldestJob)
      }
    }

    func recordCreationMismatch(accountId: String, forCreateActionId actionId: String) {
      let cleanAcc = accountId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanAct = actionId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanAcc.isEmpty, !cleanAct.isEmpty else { return }
      var bucket = bucketsByAccount[cleanAcc] ?? AccountBucket()
      Self.upsertCreationEntry(&bucket, actionId: cleanAct, entry: .mismatch)
      Self.trimBucketIfNeeded(&bucket)
      bucketsByAccount[cleanAcc] = bucket
    }

    @discardableResult
    func recordVerifiedCreation(operation: CreateOperationKey, target: CreationTarget) -> Bool {
      let cleanAcc = operation.accountId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanGroup = operation.groupId.trimmingCharacters(in: .whitespacesAndNewlines)
      let actionId = operation.createActionId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanAcc.isEmpty,
            !cleanGroup.isEmpty,
            !actionId.isEmpty,
            operation.topicEpoch >= 0,
            operation.sessionGen >= 0 else {
        return false
      }
      let normalizedOp = CreateOperationKey(
        accountId: cleanAcc,
        groupId: cleanGroup,
        topicEpoch: operation.topicEpoch,
        sessionGen: operation.sessionGen,
        createActionId: actionId,
        source: operation.source
      )
      var bucket = bucketsByAccount[cleanAcc] ?? AccountBucket()
      if case .mismatch = bucket.creationsByActionId[actionId] {
        return false
      }

      let normalizedTarget: CreationTarget
      let initialPromotedTid: String?
      switch target {
      case .directFormalThread(let rawTid):
        let cleanTid = rawTid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTid.isEmpty, !PendingTurnLedger.isPlaceholderSegment(cleanTid) else {
          Self.upsertCreationEntry(&bucket, actionId: actionId, entry: .mismatch)
          Self.trimBucketIfNeeded(&bucket)
          bucketsByAccount[cleanAcc] = bucket
          return false
        }
        let alreadyOwnedElsewhere = bucket.creationsByActionId.values.contains { entry in
          guard case .verified(let otherCr) = entry else { return false }
          return otherCr.operation.createActionId != actionId && otherCr.promotedFormalThreadId == cleanTid
        } || bucket.submissionsByOperation.values.contains { entry in
          guard case .verified(let otherSub) = entry else { return false }
          return otherSub.formalThreadId == cleanTid
        }
        if alreadyOwnedElsewhere {
          Self.upsertCreationEntry(&bucket, actionId: actionId, entry: .mismatch)
          Self.trimBucketIfNeeded(&bucket)
          bucketsByAccount[cleanAcc] = bucket
          return false
        }
        normalizedTarget = .directFormalThread(cleanTid)
        initialPromotedTid = cleanTid
      case .dedicatedPlaceholder:
        normalizedTarget = .dedicatedPlaceholder
        initialPromotedTid = nil
      }

      if let existingEntry = bucket.creationsByActionId[actionId] {
        switch existingEntry {
        case .mismatch:
          return false
        case .verified(let existing):
          if existing.operation == normalizedOp && existing.target == normalizedTarget {
            return true
          }
          Self.upsertCreationEntry(&bucket, actionId: actionId, entry: .mismatch)
          Self.trimBucketIfNeeded(&bucket)
          bucketsByAccount[cleanAcc] = bucket
          return false
        }
      }

      Self.upsertCreationEntry(
        &bucket,
        actionId: actionId,
        entry: .verified(StoredCreation(
          operation: normalizedOp,
          target: normalizedTarget,
          promotedFormalThreadId: initialPromotedTid,
          promotedByJobId: nil
        ))
      )
      Self.trimBucketIfNeeded(&bucket)
      bucketsByAccount[cleanAcc] = bucket
      return true
    }

    func recordSubmissionMismatch(
      accountId: String,
      forJobId jobId: String,
      createActionId: String? = nil
    ) {
      let cleanAcc = accountId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanJob = jobId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanAct = createActionId?.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanAcc.isEmpty, !cleanJob.isEmpty else { return }
      var bucket = bucketsByAccount[cleanAcc] ?? AccountBucket()
      Self.markJobMismatch(&bucket, jobId: cleanJob)
      if let act = cleanAct, !act.isEmpty,
         Self.canPoisonCreateAction(bucket, actionId: act, byJobId: cleanJob) {
        Self.upsertCreationEntry(&bucket, actionId: act, entry: .mismatch)
      }
      Self.trimBucketIfNeeded(&bucket)
      bucketsByAccount[cleanAcc] = bucket
    }

    @discardableResult
    func recordVerifiedSubmission(
      operation: SubmitOperationKey,
      formalThreadId: String,
      userId: String,
      createActionId: String? = nil,
      verifiedSource: Source? = nil
    ) -> Bool {
      let cleanAcc = operation.accountId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanGroup = operation.groupId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanJobId = operation.jobId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanUid = userId.trimmingCharacters(in: .whitespacesAndNewlines)
      let rawAct = createActionId?.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanAct: String? = (rawAct?.isEmpty == false) ? rawAct : nil

      guard !cleanAcc.isEmpty,
            !cleanGroup.isEmpty,
            !cleanJobId.isEmpty,
            operation.topicEpoch >= 0,
            operation.sessionGen >= 0,
            operation.attemptSeq >= 0 else {
        return false
      }
      let normalizedOp = SubmitOperationKey(
        accountId: cleanAcc,
        groupId: cleanGroup,
        topicEpoch: operation.topicEpoch,
        sessionGen: operation.sessionGen,
        jobId: cleanJobId,
        attemptSeq: operation.attemptSeq
      )
      guard !cleanTid.isEmpty,
            !PendingTurnLedger.isPlaceholderSegment(cleanTid),
            !cleanUid.isEmpty else {
        recordSubmissionMismatch(accountId: cleanAcc, forJobId: cleanJobId, createActionId: cleanAct)
        return false
      }

      var bucket = bucketsByAccount[cleanAcc] ?? AccountBucket()
      if bucket.mismatchedJobIds.contains(cleanJobId) {
        return false
      }

      if let existingEntry = bucket.submissionsByOperation[normalizedOp] {
        switch existingEntry {
        case .mismatch:
          return false
        case .verified(let exact):
          if exact.formalThreadId == cleanTid && exact.userId == cleanUid && exact.createActionId == cleanAct {
            return true
          }
          Self.markJobMismatch(&bucket, jobId: cleanJobId)
          if let act = cleanAct, Self.canPoisonCreateAction(bucket, actionId: act, byJobId: cleanJobId) {
            Self.upsertCreationEntry(&bucket, actionId: act, entry: .mismatch)
          }
          Self.trimBucketIfNeeded(&bucket)
          bucketsByAccount[cleanAcc] = bucket
          return false
        }
      }

      // Same jobId recorded under a different SubmitOperationKey (attemptSeq/groupId/topicEpoch/sessionGen) -> conflict for this jobId.
      if bucket.submissionsByOperation.keys.contains(where: { $0.jobId == cleanJobId }) {
        Self.upsertSubmissionEntry(&bucket, operation: normalizedOp, entry: .mismatch)
        Self.markJobMismatch(&bucket, jobId: cleanJobId)
        if let act = cleanAct, Self.canPoisonCreateAction(bucket, actionId: act, byJobId: cleanJobId) {
          Self.upsertCreationEntry(&bucket, actionId: act, entry: .mismatch)
        }
        Self.trimBucketIfNeeded(&bucket)
        bucketsByAccount[cleanAcc] = bucket
        return false
      }

      // Distinguish "cached completed turn A" (harmless) from "current turn B's result erroneously pointing to A"
      // (same `(formalThreadId, userId)`, reused `createActionId`, or `formalThreadId` owned by a different slot):
      // reject & latch ONLY B as `.mismatch` while keeping A's completed record intact.
      let pointsToPriorOrForeignRecord = bucket.submissionsByOperation.values.contains { entry in
        guard case .verified(let existing) = entry else { return false }
        if existing.formalThreadId == cleanTid && existing.userId == cleanUid {
          return true
        }
        if let act = cleanAct, existing.createActionId == act {
          return true
        }
        if existing.formalThreadId == cleanTid &&
            (existing.operation.groupId != cleanGroup || existing.operation.topicEpoch != normalizedOp.topicEpoch) {
          return true
        }
        return false
      }
      if pointsToPriorOrForeignRecord {
        Self.upsertSubmissionEntry(&bucket, operation: normalizedOp, entry: .mismatch)
        Self.markJobMismatch(&bucket, jobId: cleanJobId)
        if let act = cleanAct, Self.canPoisonCreateAction(bucket, actionId: act, byJobId: cleanJobId) {
          Self.upsertCreationEntry(&bucket, actionId: act, entry: .mismatch)
        }
        Self.trimBucketIfNeeded(&bucket)
        bucketsByAccount[cleanAcc] = bucket
        return false
      }

      if let act = cleanAct {
        guard let crEntry = bucket.creationsByActionId[act],
              case .verified(var cr) = crEntry,
              cr.operation.accountId == cleanAcc,
              cr.operation.groupId == cleanGroup,
              cr.operation.topicEpoch == normalizedOp.topicEpoch,
              cr.operation.sessionGen == normalizedOp.sessionGen,
              verifiedSource == nil || cr.operation.source == verifiedSource,
              cr.promotedFormalThreadId == nil || cr.promotedFormalThreadId == cleanTid,
              cr.promotedByJobId == nil || cr.promotedByJobId == cleanJobId else {
          Self.upsertSubmissionEntry(&bucket, operation: normalizedOp, entry: .mismatch)
          Self.markJobMismatch(&bucket, jobId: cleanJobId)
          if Self.canPoisonCreateAction(bucket, actionId: act, byJobId: cleanJobId) {
            Self.upsertCreationEntry(&bucket, actionId: act, entry: .mismatch)
          }
          Self.trimBucketIfNeeded(&bucket)
          bucketsByAccount[cleanAcc] = bucket
          return false
        }
        let claimedByOtherCreation = bucket.creationsByActionId.values.contains { entry in
          guard case .verified(let otherCr) = entry else { return false }
          return otherCr.operation.createActionId != act && otherCr.promotedFormalThreadId == cleanTid
        }
        if claimedByOtherCreation {
          Self.upsertSubmissionEntry(&bucket, operation: normalizedOp, entry: .mismatch)
          Self.markJobMismatch(&bucket, jobId: cleanJobId)
          if Self.canPoisonCreateAction(bucket, actionId: act, byJobId: cleanJobId) {
            Self.upsertCreationEntry(&bucket, actionId: act, entry: .mismatch)
          }
          Self.trimBucketIfNeeded(&bucket)
          bucketsByAccount[cleanAcc] = bucket
          return false
        }
        cr.promotedFormalThreadId = cleanTid
        cr.promotedByJobId = cleanJobId
        bucket.creationsByActionId[act] = .verified(cr)
      } else {
        let foreignCreationOwner = bucket.creationsByActionId.values.contains { entry in
          guard case .verified(let cr) = entry, cr.promotedFormalThreadId == cleanTid else { return false }
          return cr.operation.groupId != cleanGroup || cr.operation.topicEpoch != normalizedOp.topicEpoch
        }
        if foreignCreationOwner {
          Self.upsertSubmissionEntry(&bucket, operation: normalizedOp, entry: .mismatch)
          Self.markJobMismatch(&bucket, jobId: cleanJobId)
          Self.trimBucketIfNeeded(&bucket)
          bucketsByAccount[cleanAcc] = bucket
          return false
        }
      }

      Self.upsertSubmissionEntry(
        &bucket,
        operation: normalizedOp,
        entry: .verified(VerifiedSubmission(
          operation: normalizedOp,
          formalThreadId: cleanTid,
          userId: cleanUid,
          createActionId: cleanAct
        ))
      )
      Self.trimBucketIfNeeded(&bucket)
      bucketsByAccount[cleanAcc] = bucket
      return true
    }

    func purgeAccount(_ accountId: String) {
      let cleanAcc = accountId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanAcc.isEmpty else { return }
      bucketsByAccount.removeValue(forKey: cleanAcc)
    }

    /// Validates and ingests a structured evidence message from a dedicated `.group` view's
    /// main frame after the host has verified WebView identity, HTTPS `muse.ai` origin, and document UUID.
    @discardableResult
    func ingestPageMessage(
      _ body: [String: Any],
      accountId: String,
      currentGeneration: Int,
      verifiedSource: Source,
      expectedDocumentBinding: String
    ) -> Bool {
      let cleanAccount = accountId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanAccount.isEmpty,
            !expectedDocumentBinding.isEmpty,
            currentGeneration >= 0,
            verifiedSource.generation == currentGeneration,
            let kind = (body["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            let msgAccount = (body["accountId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            msgAccount == cleanAccount,
            let msgBinding = (body["documentBinding"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            msgBinding == expectedDocumentBinding,
            let msgGen = Self.strictInt(body["sessionGen"]),
            msgGen == currentGeneration else {
        return false
      }

      switch kind {
      case "creation_mismatch":
        guard let act = (body["createActionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !act.isEmpty else {
          return false
        }
        recordCreationMismatch(accountId: cleanAccount, forCreateActionId: act)
        return true

      case "creation_verified":
        guard let groupId = (body["groupId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !groupId.isEmpty,
              let topicEpoch = Self.strictInt(body["topicEpoch"]),
              topicEpoch >= 0,
              let act = (body["createActionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !act.isEmpty,
              let targetKind = (body["targetKind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
          return false
        }
        let op = CreateOperationKey(
          accountId: cleanAccount,
          groupId: groupId,
          topicEpoch: topicEpoch,
          sessionGen: msgGen,
          createActionId: act,
          source: verifiedSource
        )
        switch targetKind {
        case "direct_formal":
          let tid = ((body["formalThreadId"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
          return recordVerifiedCreation(operation: op, target: .directFormalThread(tid))
        case "dedicated_placeholder":
          return recordVerifiedCreation(operation: op, target: .dedicatedPlaceholder)
        default:
          recordCreationMismatch(accountId: cleanAccount, forCreateActionId: act)
          return false
        }

      case "submission_mismatch":
        guard let jobId = (body["jobId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !jobId.isEmpty else {
          return false
        }
        let createAct = (body["createActionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        recordSubmissionMismatch(accountId: cleanAccount, forJobId: jobId, createActionId: createAct)
        return true

      case "submission_verified":
        guard let groupId = (body["groupId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !groupId.isEmpty,
              let topicEpoch = Self.strictInt(body["topicEpoch"]),
              topicEpoch >= 0,
              let jobId = (body["jobId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !jobId.isEmpty,
              let attemptSeq = Self.strictInt(body["attemptSeq"]),
              attemptSeq >= 0 else {
          return false
        }
        let tid = ((body["formalThreadId"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let uid = ((body["userId"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let createAct = (body["createActionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let op = SubmitOperationKey(
          accountId: cleanAccount,
          groupId: groupId,
          topicEpoch: topicEpoch,
          sessionGen: msgGen,
          jobId: jobId,
          attemptSeq: attemptSeq
        )
        return recordVerifiedSubmission(
          operation: op,
          formalThreadId: tid,
          userId: uid,
          createActionId: createAct,
          verifiedSource: verifiedSource
        )

      default:
        return false
      }
    }

    var provider: SiteEvidenceProvider {
      SiteEvidenceProvider(
        readCreation: { [weak self] query in
          guard let self else { return .unknown }
          let cleanAcc = query.operation.accountId.trimmingCharacters(in: .whitespacesAndNewlines)
          let cleanGroup = query.operation.groupId.trimmingCharacters(in: .whitespacesAndNewlines)
          let actionId = query.operation.createActionId.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !cleanAcc.isEmpty,
                !actionId.isEmpty,
                let bucket = self.bucketsByAccount[cleanAcc],
                let entry = bucket.creationsByActionId[actionId] else {
            return .unknown
          }
          switch entry {
          case .mismatch:
            return .mismatch
          case .verified(let stored):
            let normalizedQueryOp = CreateOperationKey(
              accountId: cleanAcc,
              groupId: cleanGroup,
              topicEpoch: query.operation.topicEpoch,
              sessionGen: query.operation.sessionGen,
              createActionId: actionId,
              source: query.operation.source
            )
            guard stored.operation == normalizedQueryOp,
                  query.currentSource == stored.operation.source else {
              return .mismatch
            }
            let candidateTid = query.candidateFormalThreadId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            switch stored.target {
            case .directFormalThread(let expectedTid):
              if candidateTid.isEmpty {
                return .unknown
              }
              guard candidateTid == expectedTid else {
                return .mismatch
              }
              return .verified(operation: stored.operation, target: .directFormalThread(expectedTid))
            case .dedicatedPlaceholder:
              if candidateTid.isEmpty {
                guard PendingTurnLedger.isPlaceholderRoutePath(query.currentPathname) else {
                  return .unknown
                }
                return .verified(operation: stored.operation, target: .dedicatedPlaceholder)
              }
              if let promoted = stored.promotedFormalThreadId, promoted == candidateTid {
                return .verified(operation: stored.operation, target: .directFormalThread(promoted))
              }
              return .mismatch
            }
          }
        },
        readSubmission: { [weak self] query in
          guard let self else { return .unknown }
          let cleanAcc = query.operation.accountId.trimmingCharacters(in: .whitespacesAndNewlines)
          let cleanGroup = query.operation.groupId.trimmingCharacters(in: .whitespacesAndNewlines)
          let cleanJobId = query.operation.jobId.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !cleanAcc.isEmpty,
                !cleanJobId.isEmpty,
                let bucket = self.bucketsByAccount[cleanAcc] else {
            return .unknown
          }
          if bucket.mismatchedJobIds.contains(cleanJobId) {
            return .mismatch
          }
          let normalizedQueryOp = SubmitOperationKey(
            accountId: cleanAcc,
            groupId: cleanGroup,
            topicEpoch: query.operation.topicEpoch,
            sessionGen: query.operation.sessionGen,
            jobId: cleanJobId,
            attemptSeq: query.operation.attemptSeq
          )
          if let entry = bucket.submissionsByOperation[normalizedQueryOp] {
            switch entry {
            case .mismatch:
              return .mismatch
            case .verified(let exact):
              if let expTid = query.expectedFormalThreadId?.trimmingCharacters(in: .whitespacesAndNewlines),
                 !expTid.isEmpty, exact.formalThreadId != expTid {
                return .mismatch
              }
              if let expAct = query.expectedCreateActionId?.trimmingCharacters(in: .whitespacesAndNewlines),
                 !expAct.isEmpty, exact.createActionId != expAct {
                return .mismatch
              }
              if let act = exact.createActionId,
                 case .mismatch = bucket.creationsByActionId[act] {
                return .mismatch
              }
              return .verified(exact)
            }
          }
          let sameJobDifferentKey = bucket.submissionsByOperation.keys.contains { key in
            key.jobId == cleanJobId
          }
          return sameJobDifferentKey ? .mismatch : .unknown
        }
      )
    }
  }

  // MARK: - Unified Thread-Ownership, Confirmed-Boundary & Pending-Turn Ledger (P03 / P04 / P05b)

  struct PendingTurnLedger {
    struct FormalThreadKey: Hashable, Equatable {
      let accountId: String
      let threadId: String
    }

    struct SlotKey: Hashable, Equatable {
      let accountId: String
      let groupId: String
      let topicEpoch: Int
    }

    struct DomRow: Equatable {
      let id: String
      let role: String
      let text: String?

      init(id: String, role: String, text: String? = nil) {
        self.id = id
        self.role = role
        self.text = text
      }
    }

    struct ConfirmedBoundary: Equatable {
      let jobId: String
      let userId: String
      let firstAssistantId: String?
      let tailId: String
      let tailRole: String
      let assistantIds: [String]

      init(
        jobId: String,
        userId: String,
        firstAssistantId: String?,
        tailId: String,
        tailRole: String,
        assistantIds: [String]? = nil
      ) {
        self.jobId = jobId
        self.userId = userId
        self.firstAssistantId = firstAssistantId
        self.tailId = tailId
        self.tailRole = tailRole
        if tailRole == "assistant" {
          var chain: [String] = []
          let rawChain = (assistantIds?.isEmpty == false)
            ? assistantIds!
            : [firstAssistantId ?? "", tailId]
          for candidate in [firstAssistantId ?? ""] + rawChain + [tailId] {
            let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && clean != userId && !chain.contains(clean) {
              chain.append(clean)
            }
          }
          self.assistantIds = chain
        } else {
          self.assistantIds = []
        }
      }

      /// `required = [userId] + assistantChainIds` deduped & non-empty in exact turn order.
      var requiredBaselineIds: [String] {
        var out: [String] = []
        let fallbackTail = (tailRole == "assistant" && assistantChainIds.isEmpty) ? [firstAssistantId ?? "", tailId] : []
        for candidate in [userId] + assistantChainIds + fallbackTail {
          let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
          if !clean.isEmpty && !out.contains(clean) {
            out.append(clean)
          }
        }
        return out
      }

      /// Full ordered chain of confirmed contiguous assistant row IDs for this turn.
      var assistantChainIds: [String] {
        if tailRole != "assistant" { return [] }
        if !assistantIds.isEmpty { return assistantIds }
        var out: [String] = []
        for candidate in [firstAssistantId ?? "", tailId] {
          let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
          if !clean.isEmpty && clean != userId && !out.contains(clean) {
            out.append(clean)
          }
        }
        return out
      }

      var allTurnIds: Set<String> {
        Set([userId] + assistantChainIds + requiredBaselineIds)
      }
    }

    struct PendingAttempt: Equatable {
      let jobId: String
      let attemptSeq: Int
      let sessionGen: Int
      var baselineIds: [String]
      var knownEmptyThread: Bool
      var awaitingUnsubmittedCleanup: Bool

      init(
        jobId: String,
        attemptSeq: Int,
        sessionGen: Int,
        baselineIds: [String],
        knownEmptyThread: Bool,
        awaitingUnsubmittedCleanup: Bool = false
      ) {
        self.jobId = jobId
        self.attemptSeq = attemptSeq
        self.sessionGen = sessionGen
        self.baselineIds = baselineIds
        self.knownEmptyThread = knownEmptyThread
        self.awaitingUnsubmittedCleanup = awaitingUnsubmittedCleanup
      }
    }

    struct FormalThreadState: Equatable {
      let ownerGroupId: String
      let ownerTopicEpoch: Int
      var retired: Bool
      var confirmedBoundary: ConfirmedBoundary?
      var pendingAttempt: PendingAttempt?
    }

    struct PlaceholderCreate: Equatable {
      let slot: SlotKey
      let createActionId: String?
      let jobId: String
      let attemptSeq: Int
      let sessionGen: Int
      let beforeThreadId: String?
      var observedUserId: String?
      var observedFirstAssistantId: String?
      var observedTailId: String?
      var observedTailRole: String?
      var observedAssistantIds: [String]
      var awaitingUnsubmittedCleanup: Bool

      init(
        slot: SlotKey,
        createActionId: String? = nil,
        jobId: String,
        attemptSeq: Int,
        sessionGen: Int,
        beforeThreadId: String?,
        observedUserId: String?,
        observedFirstAssistantId: String?,
        observedTailId: String?,
        observedTailRole: String?,
        observedAssistantIds: [String] = [],
        awaitingUnsubmittedCleanup: Bool = false
      ) {
        self.slot = slot
        self.createActionId = createActionId
        self.jobId = jobId
        self.attemptSeq = attemptSeq
        self.sessionGen = sessionGen
        self.beforeThreadId = beforeThreadId
        self.observedUserId = observedUserId
        self.observedFirstAssistantId = observedFirstAssistantId
        self.observedTailId = observedTailId
        self.observedTailRole = observedTailRole
        self.awaitingUnsubmittedCleanup = awaitingUnsubmittedCleanup
        if observedTailRole == "assistant" {
          var chain: [String] = []
          for candidate in [observedFirstAssistantId ?? ""] + observedAssistantIds + [observedTailId ?? ""] {
            let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && clean != (observedUserId ?? "") && !chain.contains(clean) {
              chain.append(clean)
            }
          }
          self.observedAssistantIds = chain
        } else {
          self.observedAssistantIds = []
        }
      }
    }

    struct FirstSendPermit: Equatable {
      let operation: CreateOperationKey
      let target: CreationTarget
      let beforeThreadId: String?
    }

    enum CreationGateDecision: Equatable {
      case boundDirectFormalThread(threadId: String)
      case permittedDedicatedPlaceholder(createActionId: String)
      case waitReadOnly
      case rejected(reason: String)
    }

    private struct RuntimeLease: Equatable {
      let accountId: String
      let slot: SlotKey
      let jobId: String
      let attemptSeq: Int
      let sendSource: Source
      var exclusiveViewUnbroken: Bool
    }

    private struct RuntimeSentPromptEntry: Equatable {
      let accountId: String
      let slot: SlotKey
      let normalizedPrompt: String
    }

    enum PageObservation: Equatable {
      case revokedBeforeSubmit
      case confirmedUserTurn(
        userId: String,
        firstAssistantId: String? = nil,
        tailRowId: String,
        tailRowRole: String,
        threadId: String?,
        turnAssistantIds: [String]? = nil,
        observedUserText: String? = nil
      )
      case unsettled
    }

    enum PreSendDecision: Equatable {
      case allow(formalThreadId: String?, priorRowId: String, priorRowRole: String, requiredBaselineIds: [String])
      case needsFormalReconciliation(formalThreadId: String, pending: PendingAttempt, confirmed: ConfirmedBoundary?)
      case needsPlaceholderReconciliation(placeholder: PlaceholderCreate)
      case blockedOwnershipConflict(reason: String)
      case blockedUnsettled
    }

    private static let placeholderIds: Set<String> = [
      "new", "new-chat", "new_chat", "create", "draft", "undefined", "null"
    ]

    static func isPlaceholderSegment(_ raw: String) -> Bool {
      let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      return clean.isEmpty || placeholderIds.contains(clean)
    }

    static func isPlaceholderRoutePath(_ rawPathOrUrl: String?) -> Bool {
      guard let raw = rawPathOrUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return false }
      let path: String
      if raw.contains("://"), let u = URL(string: raw) {
        path = u.path
      } else {
        path = raw.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? raw
      }
      let parts = path.split(separator: "/").map(String.init)
      guard parts.count >= 2,
            ["thread", "c", "chat", "s"].contains(parts[0].lowercased()) else { return false }
      let decoded = (parts[1].removingPercentEncoding ?? parts[1]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      return ["new", "new-chat", "new_chat", "create", "draft"].contains(decoded)
    }

    static func formalThreadId(fromUrlOrPath raw: String?) -> String? {
      guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
      let path: String
      if raw.contains("://"), let u = URL(string: raw) {
        path = u.path
      } else {
        path = raw.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? raw
      }
      let parts = path.split(separator: "/").map(String.init)
      guard parts.count >= 2,
            ["thread", "c", "chat", "s"].contains(parts[0].lowercased()) else { return nil }
      let decoded = (parts[1].removingPercentEncoding ?? parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !isPlaceholderSegment(decoded) else { return nil }
      return decoded
    }

    /// Collapses runs of whitespace for in-memory prose comparison only (never persisted).
    static func normalizeComparableProse(_ raw: String?) -> String {
      guard let raw else { return "" }
      let parts = raw.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
      return parts.joined(separator: " ")
    }

    /// True only when text has no Markdown/code formatting tokens that DOM rendering could alter.
    static func isComparableProse(_ raw: String?) -> Bool {
      let norm = normalizeComparableProse(raw)
      guard !norm.isEmpty else { return false }
      let nonComparable = CharacterSet(charactersIn: "`*_#~>|\\")
      if norm.rangeOfCharacter(from: nonComparable) != nil { return false }
      if norm.contains("](") { return false }
      return true
    }

    /// Preserves exact page order while trimming whitespace; returns `nil` if duplicate non-empty IDs exist.
    static func sanitizePageOrderIds(_ ids: [String]) -> [String]? {
      var out: [String] = []
      var seen: Set<String> = []
      for raw in ids {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { continue }
        if seen.contains(clean) { return nil }
        seen.insert(clean)
        out.append(clean)
      }
      return out
    }

    /// Checks whether `required` (after dropping empty/duplicate entries) is a strict ordered subsequence of `baseline`.
    static func isOrderedSubsequence(_ required: [String], of baseline: [String]) -> Bool {
      var dedupRequired: [String] = []
      for raw in required {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty && !dedupRequired.contains(clean) {
          dedupRequired.append(clean)
        }
      }
      if dedupRequired.isEmpty { return true }
      let cleanBase = baseline.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
      var prevIdx = -1
      for req in dedupRequired {
        guard let idx = cleanBase.firstIndex(of: req), idx > prevIdx else {
          return false
        }
        prevIdx = idx
      }
      return true
    }

    /// Validates pre-send DOM rows against the confirmed boundary:
    /// - Rejects duplicate row IDs.
    /// - Requires `required` to be an ordered subsequence of the page's IDs.
    /// - Enforces that all confirmed assistant rows reside inside the contiguous assistant block
    ///   immediately after `userId` and strictly BEFORE any subsequent `user` row (`[u1, a1, u2, a2]` -> false).
    static func validatePreSendDomHistory(
      rows: [DomRow],
      requiredBoundary: ConfirmedBoundary?,
      allowKnownEmpty: Bool
    ) -> Bool {
      var seenIds: Set<String> = []
      var pageIds: [String] = []
      for r in rows {
        let cid = r.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let role = r.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cid.isEmpty, role == "user" || role == "assistant" else {
          return false
        }
        if seenIds.contains(cid) { return false }
        seenIds.insert(cid)
        pageIds.append(cid)
      }
      if pageIds.isEmpty {
        return allowKnownEmpty && requiredBoundary == nil
      }
      guard let boundary = requiredBoundary else {
        return false
      }
      guard isOrderedSubsequence(boundary.requiredBaselineIds, of: pageIds) else {
        return false
      }
      guard let uPos = rows.firstIndex(where: { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) == boundary.userId }),
            rows[uPos].role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "user" else {
        return false
      }
      var contiguousAsstIds: [String] = []
      for idx in (uPos + 1)..<rows.count {
        let role = rows[idx].role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rid = rows[idx].id.trimmingCharacters(in: .whitespacesAndNewlines)
        if role == "user" { break }
        guard role == "assistant", !rid.isEmpty, rid != boundary.userId else {
          return false
        }
        contiguousAsstIds.append(rid)
      }
      if boundary.tailRole == "assistant" {
        let wantChain = boundary.assistantChainIds
        guard !contiguousAsstIds.isEmpty, !wantChain.isEmpty else { return false }
        let wantFirst = (boundary.firstAssistantId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
          ? boundary.firstAssistantId!.trimmingCharacters(in: .whitespacesAndNewlines)
          : boundary.tailId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard contiguousAsstIds[0] == wantFirst,
              isOrderedSubsequence(wantChain, of: contiguousAsstIds) else {
          return false
        }
      }
      return true
    }

    private static func resolveContiguousAssistantChain(
      userId: String,
      firstAssistantId: String?,
      tailRowId: String,
      tailRowRole: String,
      turnAssistantIds: [String]?
    ) -> (isAssistant: Bool, firstId: String?, tailId: String, tailRole: String, chain: [String])? {
      let cleanUser = userId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanUser.isEmpty else { return nil }
      let cleanTail = tailRowId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanFirst = (firstAssistantId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let roleNorm = tailRowRole.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

      if let explicitChain = turnAssistantIds {
        guard let sanitized = sanitizePageOrderIds(explicitChain) else { return nil }
        if sanitized.contains(cleanUser) { return nil }
        if sanitized.isEmpty {
          if roleNorm == "assistant" && !cleanTail.isEmpty && cleanTail != cleanUser {
            return nil
          }
          return (false, nil, cleanUser, "user", [])
        }
        let first = sanitized[0]
        let last = sanitized[sanitized.count - 1]
        if !cleanFirst.isEmpty && cleanFirst != first { return nil }
        if !cleanTail.isEmpty && roleNorm == "assistant" && cleanTail != last { return nil }
        return (true, first, last, "assistant", sanitized)
      }

      let incomingIsAsst = roleNorm == "assistant" && !cleanTail.isEmpty && cleanTail != cleanUser
      if !incomingIsAsst {
        return (false, nil, cleanUser, "user", [])
      }
      let effFirst = cleanFirst.isEmpty ? cleanTail : cleanFirst
      if effFirst == cleanUser { return nil }
      let chain = effFirst == cleanTail ? [effFirst] : [effFirst, cleanTail]
      return (true, effFirst, cleanTail, "assistant", chain)
    }

    private var topicEpochsByGroup: [String: Int] = [:]
    private var threadsByKey: [FormalThreadKey: FormalThreadState] = [:]
    private var placeholderBySlot: [SlotKey: PlaceholderCreate] = [:]
    // Runtime-only state: never persisted to disk, never survives reload/revocation/restart.
    private struct ActiveTargetedStopRequest: Equatable {
      let requestId: String
      let slot: SlotKey
      let operation: SubmitOperationKey
      let source: Source
      var composerDisqualified: Bool
      var snapshot: TargetedStopSnapshot
    }

    private var runtimeLeases: [String: RuntimeLease] = [:]
    private var firstSendPermitsBySlot: [SlotKey: FirstSendPermit] = [:]
    private var pendingCreateBySlot: [SlotKey: CreateOperationKey] = [:]
    private var runtimeSentPrompts: [String: RuntimeSentPromptEntry] = [:]
    private var jobLockedThread: [String: FormalThreadKey] = [:]
    private var initialSendSourcesByOperation: [SubmitOperationKey: Source] = [:]
    private var activeStopRequestsByOperation: [SubmitOperationKey: ActiveTargetedStopRequest] = [:]
    private var permanentlyInvalidatedStopOperations: Set<SubmitOperationKey> = []
    private var everIssuedStopOperations: Set<SubmitOperationKey> = []
    private var consumedStopRequestIds: Set<String> = []
    private var nextStopRequestSeq: Int = 1

    init(restoring snapshot: GroupThreadLedgerSnapshot = .empty(), existingGroups: [GroupChatRecord] = []) {
      _ = existingGroups
      self.topicEpochsByGroup = snapshot.topicEpochs
      for rec in snapshot.threads {
        guard !rec.accountId.isEmpty, !Self.isPlaceholderSegment(rec.threadId) else { continue }
        let key = FormalThreadKey(accountId: rec.accountId, threadId: rec.threadId)
        let boundary = rec.confirmedBoundary.map {
          ConfirmedBoundary(
            jobId: $0.jobId,
            userId: $0.userId,
            firstAssistantId: $0.firstAssistantId,
            tailId: $0.tailId,
            tailRole: $0.tailRole,
            assistantIds: $0.assistantIds
          )
        }
        let pending = rec.pendingAttempt.map {
          PendingAttempt(
            jobId: $0.jobId,
            attemptSeq: $0.attemptSeq,
            sessionGen: $0.sessionGen,
            baselineIds: $0.baselineIds,
            knownEmptyThread: $0.knownEmptyThread
          )
        }
        guard rec.retired || boundary != nil || pending != nil else { continue }
        threadsByKey[key] = FormalThreadState(
          ownerGroupId: rec.ownerGroupId,
          ownerTopicEpoch: rec.ownerTopicEpoch,
          retired: rec.retired,
          confirmedBoundary: boundary,
          pendingAttempt: pending
        )
        if let b = boundary, !b.jobId.isEmpty {
          jobLockedThread[b.jobId] = key
        }
      }
      for ph in snapshot.placeholders {
        guard !ph.accountId.isEmpty, !ph.groupId.isEmpty else { continue }
        let slot = SlotKey(accountId: ph.accountId, groupId: ph.groupId, topicEpoch: ph.topicEpoch)
        placeholderBySlot[slot] = PlaceholderCreate(
          slot: slot,
          createActionId: ph.createActionId,
          jobId: ph.jobId,
          attemptSeq: ph.attemptSeq,
          sessionGen: ph.sessionGen,
          beforeThreadId: ph.beforeThreadId,
          observedUserId: ph.observedUserId,
          observedFirstAssistantId: ph.observedFirstAssistantId,
          observedTailId: ph.observedTailId,
          observedTailRole: ph.observedTailRole,
          observedAssistantIds: ph.observedAssistantIds ?? []
        )
      }
    }

    func snapshot() -> GroupThreadLedgerSnapshot {
      let persistedThreads = threadsByKey
        .sorted { ($0.key.accountId, $0.key.threadId) < ($1.key.accountId, $1.key.threadId) }
        .compactMap { key, state -> PersistedFormalThreadRecord? in
          // Once storage recovers and saves a full snapshot, explicitly-unsubmitted attempts
          // awaiting cleanup are excluded so reconstruction from disk preserves the cleanup fact
          // while keeping `delivery_unknown` (`awaitingUnsubmittedCleanup == false`) unsettled.
          let effectivePending: PersistedPendingAttempt? = (state.pendingAttempt?.awaitingUnsubmittedCleanup == true)
            ? nil
            : state.pendingAttempt.map {
              PersistedPendingAttempt(
                jobId: $0.jobId,
                attemptSeq: $0.attemptSeq,
                sessionGen: $0.sessionGen,
                baselineIds: $0.baselineIds,
                knownEmptyThread: $0.knownEmptyThread
              )
            }
          // Never persist a bare URL without confirmed boundary, unsettled pending attempt, or retirement tombstone.
          guard state.retired || state.confirmedBoundary != nil || effectivePending != nil else {
            return nil
          }
          return PersistedFormalThreadRecord(
            accountId: key.accountId,
            threadId: key.threadId,
            ownerGroupId: state.ownerGroupId,
            ownerTopicEpoch: state.ownerTopicEpoch,
            retired: state.retired,
            confirmedBoundary: state.confirmedBoundary.map {
              PersistedConfirmedBoundary(
                jobId: $0.jobId,
                userId: $0.userId,
                firstAssistantId: $0.firstAssistantId,
                tailId: $0.tailId,
                tailRole: $0.tailRole,
                assistantIds: $0.assistantChainIds.isEmpty ? nil : $0.assistantChainIds
              )
            },
            pendingAttempt: effectivePending
          )
        }
      let persistedPlaceholders = placeholderBySlot
        .filter { !$0.value.awaitingUnsubmittedCleanup }
        .sorted { ($0.key.accountId, $0.key.groupId, $0.key.topicEpoch) < ($1.key.accountId, $1.key.groupId, $1.key.topicEpoch) }
        .map { _, ph in
          PersistedPlaceholderCreateRecord(
            accountId: ph.slot.accountId,
            groupId: ph.slot.groupId,
            topicEpoch: ph.slot.topicEpoch,
            createActionId: ph.createActionId,
            jobId: ph.jobId,
            attemptSeq: ph.attemptSeq,
            sessionGen: ph.sessionGen,
            beforeThreadId: ph.beforeThreadId,
            observedUserId: ph.observedUserId,
            observedFirstAssistantId: ph.observedFirstAssistantId,
            observedTailId: ph.observedTailId,
            observedTailRole: ph.observedTailRole,
            observedAssistantIds: ph.observedAssistantIds.isEmpty ? nil : ph.observedAssistantIds
          )
        }
      return GroupThreadLedgerSnapshot(
        topicEpochs: topicEpochsByGroup,
        threads: persistedThreads,
        placeholders: persistedPlaceholders
      )
    }

    /// Clears in-memory `awaitingUnsubmittedCleanup` latches once a full `snapshot()` (which omits them)
    /// has been durably written to disk. Does NOT restore or grant any runtime lease or first-send permit.
    mutating func noteSnapshotPersisted() {
      for (k, var st) in threadsByKey where st.pendingAttempt?.awaitingUnsubmittedCleanup == true {
        if let p = st.pendingAttempt {
          let lk = leaseKey(p.jobId, p.attemptSeq)
          runtimeLeases.removeValue(forKey: lk)
          runtimeSentPrompts.removeValue(forKey: lk)
        }
        st.pendingAttempt = nil
        threadsByKey[k] = st
      }
      for (slot, ph) in placeholderBySlot where ph.awaitingUnsubmittedCleanup {
        let lk = leaseKey(ph.jobId, ph.attemptSeq)
        runtimeLeases.removeValue(forKey: lk)
        runtimeSentPrompts.removeValue(forKey: lk)
        placeholderBySlot.removeValue(forKey: slot)
      }
    }

    private mutating func commitLedgerMutation(
      persist: (GroupThreadLedgerSnapshot) -> Bool,
      isDurableWrite: Bool
    ) -> Bool {
      if !isDurableWrite {
        return true
      }
      guard persist(snapshot()) else {
        return false
      }
      noteSnapshotPersisted()
      return true
    }

    private func leaseKey(_ jobId: String, _ attemptSeq: Int) -> String {
      "\(jobId)#\(attemptSeq)"
    }

    func topicEpoch(forGroup groupId: String) -> Int {
      topicEpochsByGroup[groupId] ?? 0
    }

    @discardableResult
    mutating func advanceTopicEpoch(forGroup groupId: String) -> Bool {
      _advanceTopicEpoch(forGroup: groupId, isDurableWrite: false, persist: { _ in true })
    }

    @discardableResult
    mutating func advanceTopicEpoch(
      forGroup groupId: String,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      _advanceTopicEpoch(forGroup: groupId, isDurableWrite: true, persist: persist)
    }

    private mutating func _advanceTopicEpoch(
      forGroup groupId: String,
      isDurableWrite: Bool,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      let prevTopics = topicEpochsByGroup
      let prevThreads = threadsByKey
      let prevPlaceholders = placeholderBySlot
      let oldEpoch = topicEpochsByGroup[groupId] ?? 0
      topicEpochsByGroup[groupId] = oldEpoch + 1
      for (k, var v) in threadsByKey where v.ownerGroupId == groupId && v.ownerTopicEpoch <= oldEpoch {
        v.retired = true
        threadsByKey[k] = v
      }
      placeholderBySlot = placeholderBySlot.filter { $0.key.groupId != groupId || $0.key.topicEpoch > oldEpoch }
      guard commitLedgerMutation(persist: persist, isDurableWrite: isDurableWrite) else {
        topicEpochsByGroup = prevTopics
        threadsByKey = prevThreads
        placeholderBySlot = prevPlaceholders
        return false
      }
      for (lk, lease) in runtimeLeases where lease.slot.groupId == groupId && lease.slot.topicEpoch <= oldEpoch {
        runtimeLeases.removeValue(forKey: lk)
      }
      firstSendPermitsBySlot = firstSendPermitsBySlot.filter { $0.key.groupId != groupId || $0.key.topicEpoch > oldEpoch }
      pendingCreateBySlot = pendingCreateBySlot.filter { $0.key.groupId != groupId || $0.key.topicEpoch > oldEpoch }
      runtimeSentPrompts = runtimeSentPrompts.filter { $0.value.slot.groupId != groupId || $0.value.slot.topicEpoch > oldEpoch }
      for (op, req) in activeStopRequestsByOperation where op.groupId == groupId && op.topicEpoch <= oldEpoch {
        consumedStopRequestIds.insert(req.requestId)
        permanentlyInvalidatedStopOperations.insert(op)
        activeStopRequestsByOperation.removeValue(forKey: op)
      }
      initialSendSourcesByOperation = initialSendSourcesByOperation.filter { $0.key.groupId != groupId || $0.key.topicEpoch > oldEpoch }
      return true
    }

    func activeFormalThreadId(for slot: SlotKey) -> String? {
      threadsByKey.first(where: { key, state in
        key.accountId == slot.accountId &&
          !state.retired &&
          state.ownerGroupId == slot.groupId &&
          state.ownerTopicEpoch == slot.topicEpoch
      })?.key.threadId
    }

    func threadState(accountId: String, threadId: String) -> FormalThreadState? {
      threadsByKey[FormalThreadKey(accountId: accountId, threadId: threadId)]
    }

    func placeholder(for slot: SlotKey) -> PlaceholderCreate? {
      placeholderBySlot[slot]
    }

    func confirmedBoundary(forSlot slot: SlotKey, formalThreadId: String) -> ConfirmedBoundary? {
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let state = threadsByKey[FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)],
            !state.retired,
            state.ownerGroupId == slot.groupId,
            state.ownerTopicEpoch == slot.topicEpoch else { return nil }
      return state.confirmedBoundary
    }

    func confirmedTurn(forSlot slot: SlotKey, formalThreadId: String, jobId: String) -> ConfirmedBoundary? {
      guard let b = confirmedBoundary(forSlot: slot, formalThreadId: formalThreadId),
            b.jobId == jobId else { return nil }
      return b
    }

    func isExclusiveLeaseIntact(jobId: String, attemptSeq: Int, currentSource: Source?, currentAccountGen: Int, expectedSessionGen: Int) -> Bool {
      guard let currentSource,
            currentSource.generation == currentAccountGen,
            currentAccountGen == expectedSessionGen,
            let lease = runtimeLeases[leaseKey(jobId, attemptSeq)] else { return false }
      return lease.sendSource == currentSource && lease.exclusiveViewUnbroken
    }

    mutating func noteDedicatedViewAcquired(accountId: String, groupId: String, topicEpoch: Int) {
      for (k, var lease) in runtimeLeases where lease.accountId == accountId {
        if lease.slot.groupId != groupId || lease.slot.topicEpoch != topicEpoch {
          lease.exclusiveViewUnbroken = false
          runtimeLeases[k] = lease
        }
      }
      firstSendPermitsBySlot = firstSendPermitsBySlot.filter { key, _ in
        key.accountId != accountId || (key.groupId == groupId && key.topicEpoch == topicEpoch)
      }
      pendingCreateBySlot = pendingCreateBySlot.filter { key, _ in
        key.accountId != accountId || (key.groupId == groupId && key.topicEpoch == topicEpoch)
      }
      for (op, req) in activeStopRequestsByOperation where op.accountId == accountId && (op.groupId != groupId || op.topicEpoch != topicEpoch) {
        consumedStopRequestIds.insert(req.requestId)
        permanentlyInvalidatedStopOperations.insert(op)
        activeStopRequestsByOperation.removeValue(forKey: op)
      }
    }

    mutating func noteViewNavigation(accountId: String) {
      for (k, var lease) in runtimeLeases where lease.accountId == accountId {
        lease.exclusiveViewUnbroken = false
        runtimeLeases[k] = lease
      }
      firstSendPermitsBySlot = firstSendPermitsBySlot.filter { $0.key.accountId != accountId }
      pendingCreateBySlot = pendingCreateBySlot.filter { $0.key.accountId != accountId }
      for (op, req) in activeStopRequestsByOperation where op.accountId == accountId {
        consumedStopRequestIds.insert(req.requestId)
        activeStopRequestsByOperation.removeValue(forKey: op)
      }
    }

    /// Revokes runtime execution leases and empty-thread first-send permits when an account
    /// generation changes (configuration edit, expiry, cookie replacement) WITHOUT discarding
    /// persisted formal-thread ownership, confirmed boundaries, or unsettled pending markers.
    mutating func revokeRuntimeExecution(forAccount accountId: String) {
      runtimeLeases = runtimeLeases.filter { $0.value.accountId != accountId }
      firstSendPermitsBySlot = firstSendPermitsBySlot.filter { $0.key.accountId != accountId }
      pendingCreateBySlot = pendingCreateBySlot.filter { $0.key.accountId != accountId }
      for (op, req) in activeStopRequestsByOperation where op.accountId == accountId {
        consumedStopRequestIds.insert(req.requestId)
        permanentlyInvalidatedStopOperations.insert(op)
        activeStopRequestsByOperation.removeValue(forKey: op)
      }
      initialSendSourcesByOperation = initialSendSourcesByOperation.filter { $0.key.accountId != accountId }
    }

    /// Discards an account's records ONLY when the account itself is deleted.
    mutating func discardAccount(_ accountId: String) {
      threadsByKey = threadsByKey.filter { $0.key.accountId != accountId }
      placeholderBySlot = placeholderBySlot.filter { $0.key.accountId != accountId }
      runtimeLeases = runtimeLeases.filter { $0.value.accountId != accountId }
      firstSendPermitsBySlot = firstSendPermitsBySlot.filter { $0.key.accountId != accountId }
      pendingCreateBySlot = pendingCreateBySlot.filter { $0.key.accountId != accountId }
      runtimeSentPrompts = runtimeSentPrompts.filter { $0.value.accountId != accountId }
      jobLockedThread = jobLockedThread.filter { $0.value.accountId != accountId }
      for (op, req) in activeStopRequestsByOperation where op.accountId == accountId {
        consumedStopRequestIds.insert(req.requestId)
        activeStopRequestsByOperation.removeValue(forKey: op)
      }
      permanentlyInvalidatedStopOperations = permanentlyInvalidatedStopOperations.filter { $0.accountId != accountId }
      everIssuedStopOperations = everIssuedStopOperations.filter { $0.accountId != accountId }
      initialSendSourcesByOperation = initialSendSourcesByOperation.filter { $0.key.accountId != accountId }
    }

    /// Retires a deleted group's threads so another group on the same account
    /// can never adopt the deleted group's formal thread ID.
    mutating func retireGroup(_ groupId: String) {
      topicEpochsByGroup.removeValue(forKey: groupId)
      placeholderBySlot = placeholderBySlot.filter { $0.key.groupId != groupId }
      runtimeLeases = runtimeLeases.filter { $0.value.slot.groupId != groupId }
      firstSendPermitsBySlot = firstSendPermitsBySlot.filter { $0.key.groupId != groupId }
      pendingCreateBySlot = pendingCreateBySlot.filter { $0.key.groupId != groupId }
      runtimeSentPrompts = runtimeSentPrompts.filter { $0.value.slot.groupId != groupId }
      for (op, req) in activeStopRequestsByOperation where op.groupId == groupId {
        consumedStopRequestIds.insert(req.requestId)
        permanentlyInvalidatedStopOperations.insert(op)
        activeStopRequestsByOperation.removeValue(forKey: op)
      }
      initialSendSourcesByOperation = initialSendSourcesByOperation.filter { $0.key.groupId != groupId }
      for (k, var state) in threadsByKey where state.ownerGroupId == groupId {
        state.retired = true
        state.pendingAttempt = nil
        threadsByKey[k] = state
      }
    }

    // MARK: - First-Send Permit & Creation Evidence Gate (Rule 1)

    /// Pre-registers a new-chat creation action and its initial document `source` BEFORE clicking new-chat.
    @discardableResult
    mutating func beginCreateAction(
      slot: SlotKey,
      operation: CreateOperationKey,
      currentAccountGen: Int
    ) -> Bool {
      guard operation.accountId == slot.accountId,
            operation.groupId == slot.groupId,
            operation.topicEpoch == slot.topicEpoch,
            operation.sessionGen == currentAccountGen,
            operation.source.generation == currentAccountGen,
            !operation.createActionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            activeFormalThreadId(for: slot) == nil,
            placeholderBySlot[slot] == nil,
            pendingCreateBySlot[slot] == nil else {
        return false
      }
      pendingCreateBySlot[slot] = operation
      return true
    }

    func activeCreateAction(for slot: SlotKey) -> CreateOperationKey? {
      pendingCreateBySlot[slot]
    }

    mutating func clearCreateAction(slot: SlotKey, matching operation: CreateOperationKey? = nil) {
      if let operation {
        guard pendingCreateBySlot[slot] == operation else { return }
      }
      pendingCreateBySlot.removeValue(forKey: slot)
    }

    func hasValidFirstSendPermit(
      slot: SlotKey,
      target: CreationTarget,
      currentSource: Source?,
      currentAccountGen: Int
    ) -> Bool {
      guard let currentSource,
            currentSource.generation == currentAccountGen,
            let permit = firstSendPermitsBySlot[slot],
            permit.operation.accountId == slot.accountId,
            permit.operation.groupId == slot.groupId,
            permit.operation.topicEpoch == slot.topicEpoch,
            permit.operation.sessionGen == currentAccountGen,
            permit.operation.source == currentSource,
            permit.target == target else {
        return false
      }
      switch target {
      case .directFormalThread(let rawTid):
        let cleanTid = rawTid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let state = threadsByKey[FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)],
              !state.retired,
              state.ownerGroupId == slot.groupId,
              state.ownerTopicEpoch == slot.topicEpoch,
              state.confirmedBoundary == nil,
              state.pendingAttempt == nil else {
          return false
        }
        return true
      case .dedicatedPlaceholder:
        return activeFormalThreadId(for: slot) == nil && placeholderBySlot[slot] == nil
      }
    }

    func validPlaceholderFirstSendPermit(
      slot: SlotKey,
      currentSource: Source?,
      currentAccountGen: Int
    ) -> FirstSendPermit? {
      guard hasValidFirstSendPermit(
        slot: slot,
        target: .dedicatedPlaceholder,
        currentSource: currentSource,
        currentAccountGen: currentAccountGen
      ) else {
        return nil
      }
      return firstSendPermitsBySlot[slot]
    }

    mutating func consumeFirstSendPermit(slot: SlotKey) {
      firstSendPermitsBySlot.removeValue(forKey: slot)
    }

    func evaluateCreationEvidence(
      query: CreationEvidenceQuery,
      provider: SiteEvidenceProvider
    ) -> CreationEvidence {
      guard let curSrc = query.currentSource, curSrc == query.operation.source else {
        return .mismatch
      }
      let raw = provider.readCreation(query)
      switch raw {
      case .unknown:
        return .unknown
      case .mismatch:
        return .mismatch
      case .verified(let op, let target):
        guard op == query.operation else { return .mismatch }
        let candidateTid = query.candidateFormalThreadId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch target {
        case .directFormalThread(let tid):
          let cleanTid = tid.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !Self.isPlaceholderSegment(cleanTid), candidateTid == cleanTid else {
            return .mismatch
          }
          return .verified(operation: op, target: .directFormalThread(cleanTid))
        case .dedicatedPlaceholder:
          guard candidateTid.isEmpty, Self.isPlaceholderRoutePath(query.currentPathname) else {
            return .mismatch
          }
          return .verified(operation: op, target: .dedicatedPlaceholder)
        }
      }
    }

    /// Evaluates the 4-branch creation gate for an unbound slot (pure in-memory overload).
    mutating func evaluateCreationGate(
      slot: SlotKey,
      operation: CreateOperationKey,
      currentSource: Source?,
      currentAccountGen: Int,
      currentPathname: String,
      candidateFormalThreadId: String?,
      beforeThreadId: String?,
      mainChatThreadIds: Set<String> = [],
      evidenceProvider: SiteEvidenceProvider = .unknown
    ) -> CreationGateDecision {
      _evaluateCreationGate(
        slot: slot,
        operation: operation,
        currentSource: currentSource,
        currentAccountGen: currentAccountGen,
        currentPathname: currentPathname,
        candidateFormalThreadId: candidateFormalThreadId,
        beforeThreadId: beforeThreadId,
        mainChatThreadIds: mainChatThreadIds,
        evidenceProvider: evidenceProvider,
        isDurableWrite: false,
        persist: { _ in true }
      )
    }

    /// Evaluates the 4-branch creation gate for an unbound slot (durable-write overload).
    mutating func evaluateCreationGate(
      slot: SlotKey,
      operation: CreateOperationKey,
      currentSource: Source?,
      currentAccountGen: Int,
      currentPathname: String,
      candidateFormalThreadId: String?,
      beforeThreadId: String?,
      mainChatThreadIds: Set<String> = [],
      evidenceProvider: SiteEvidenceProvider = .unknown,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> CreationGateDecision {
      _evaluateCreationGate(
        slot: slot,
        operation: operation,
        currentSource: currentSource,
        currentAccountGen: currentAccountGen,
        currentPathname: currentPathname,
        candidateFormalThreadId: candidateFormalThreadId,
        beforeThreadId: beforeThreadId,
        mainChatThreadIds: mainChatThreadIds,
        evidenceProvider: evidenceProvider,
        isDurableWrite: true,
        persist: persist
      )
    }

    private mutating func _evaluateCreationGate(
      slot: SlotKey,
      operation: CreateOperationKey,
      currentSource: Source?,
      currentAccountGen: Int,
      currentPathname: String,
      candidateFormalThreadId: String?,
      beforeThreadId: String?,
      mainChatThreadIds: Set<String>,
      evidenceProvider: SiteEvidenceProvider,
      isDurableWrite: Bool,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> CreationGateDecision {
      if activeFormalThreadId(for: slot) != nil || placeholderBySlot[slot] != nil {
        pendingCreateBySlot.removeValue(forKey: slot)
        return .rejected(reason: "当前槽位已存在正式绑定或未决创建")
      }
      if let registered = pendingCreateBySlot[slot] {
        guard let currentSource,
              currentSource.generation == currentAccountGen,
              registered.sessionGen == currentAccountGen,
              registered.source == currentSource else {
          pendingCreateBySlot.removeValue(forKey: slot)
          return .rejected(reason: "创建操作来源或代次已变化")
        }
        if registered != operation {
          // Reject duplicate or late non-matching action WITHOUT clearing the active valid registration!
          return .rejected(reason: "创建动作编号或初始来源与预登记记录不一致")
        }
      }
      guard operation.accountId == slot.accountId,
            operation.groupId == slot.groupId,
            operation.topicEpoch == slot.topicEpoch,
            operation.sessionGen == currentAccountGen,
            !operation.createActionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let currentSource,
            currentSource.generation == currentAccountGen,
            operation.source == currentSource else {
        clearCreateAction(slot: slot, matching: operation)
        return .rejected(reason: "创建操作来源或代次已变化")
      }
      let query = CreationEvidenceQuery(
        operation: operation,
        currentSource: currentSource,
        currentPathname: currentPathname,
        candidateFormalThreadId: candidateFormalThreadId
      )
      switch evaluateCreationEvidence(query: query, provider: evidenceProvider) {
      case .unknown:
        return .waitReadOnly
      case .mismatch:
        clearCreateAction(slot: slot, matching: operation)
        return .rejected(reason: "站点创建凭据与当前操作不匹配")
      case .verified(let verifiedOp, let target):
        let cleanBefore = beforeThreadId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normBefore = (cleanBefore?.isEmpty == false) ? cleanBefore : nil
        switch target {
        case .directFormalThread(let newTid):
          guard canClaimNewFormalThread(
            slot: slot,
            threadId: newTid,
            beforeThreadId: normBefore,
            mainChatThreadIds: mainChatThreadIds
          ) else {
            clearCreateAction(slot: slot, matching: operation)
            return .rejected(reason: "目标会话属于主聊、其他群聊或旧话题")
          }
          guard bindVerifiedNewFormalThread(
            slot: slot,
            threadId: newTid,
            mainChatThreadIds: mainChatThreadIds,
            isDurableWrite: isDurableWrite,
            persist: persist
          ) else {
            return .rejected(reason: "新建正式旁聊落盘或归属校验失败")
          }
          clearCreateAction(slot: slot, matching: operation)
          firstSendPermitsBySlot[slot] = FirstSendPermit(
            operation: verifiedOp,
            target: .directFormalThread(newTid),
            beforeThreadId: normBefore
          )
          return .boundDirectFormalThread(threadId: newTid)

        case .dedicatedPlaceholder:
          guard Self.isPlaceholderRoutePath(currentPathname) else {
            return .waitReadOnly
          }
          clearCreateAction(slot: slot, matching: operation)
          firstSendPermitsBySlot[slot] = FirstSendPermit(
            operation: verifiedOp,
            target: .dedicatedPlaceholder,
            beforeThreadId: normBefore
          )
          return .permittedDedicatedPlaceholder(createActionId: verifiedOp.createActionId)
        }
      }
    }

    func evaluateSubmissionEvidence(
      operation: SubmitOperationKey,
      expectedFormalThreadId: String?,
      expectedCreateActionId: String? = nil,
      provider: SiteEvidenceProvider
    ) -> SubmissionEvidence {
      let query = SubmissionEvidenceQuery(
        operation: operation,
        expectedFormalThreadId: expectedFormalThreadId,
        expectedCreateActionId: expectedCreateActionId
      )
      switch provider.readSubmission(query) {
      case .unknown:
        return .unknown
      case .mismatch:
        return .mismatch
      case .verified(let rec):
        let cleanTid = rec.formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUid = rec.userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard rec.operation == operation,
              !Self.isPlaceholderSegment(cleanTid),
              !cleanUid.isEmpty else {
          return .mismatch
        }
        if let expTid = expectedFormalThreadId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expTid.isEmpty, cleanTid != expTid {
          return .mismatch
        }
        if let expAct = expectedCreateActionId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expAct.isEmpty, rec.createActionId?.trimmingCharacters(in: .whitespacesAndNewlines) != expAct {
          return .mismatch
        }
        return .verified(VerifiedSubmission(
          operation: rec.operation,
          formalThreadId: cleanTid,
          userId: cleanUid,
          createActionId: rec.createActionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        ))
      }
    }

    func canClaimNewFormalThread(
      slot: SlotKey,
      threadId: String,
      beforeThreadId: String?,
      mainChatThreadIds: Set<String> = []
    ) -> Bool {
      let cleanTid = threadId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !Self.isPlaceholderSegment(cleanTid) else { return false }
      if let before = beforeThreadId?.trimmingCharacters(in: .whitespacesAndNewlines),
         !before.isEmpty, cleanTid == before {
        return false
      }
      if mainChatThreadIds.contains(cleanTid) { return false }
      if activeFormalThreadId(for: slot) != nil { return false }
      return threadsByKey[FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)] == nil
    }

    private mutating func bindVerifiedNewFormalThread(
      slot: SlotKey,
      threadId: String,
      mainChatThreadIds: Set<String>,
      isDurableWrite: Bool,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      let cleanTid = threadId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !Self.isPlaceholderSegment(cleanTid),
            !mainChatThreadIds.contains(cleanTid),
            placeholderBySlot[slot] == nil else { return false }
      if let existingBound = activeFormalThreadId(for: slot), existingBound != cleanTid {
        return false
      }
      let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)
      if let state = threadsByKey[key] {
        return !state.retired && state.ownerGroupId == slot.groupId && state.ownerTopicEpoch == slot.topicEpoch
      }
      let prevThreads = threadsByKey
      threadsByKey[key] = FormalThreadState(
        ownerGroupId: slot.groupId,
        ownerTopicEpoch: slot.topicEpoch,
        retired: false,
        confirmedBoundary: nil,
        pendingAttempt: nil
      )
      if !commitLedgerMutation(persist: persist, isDurableWrite: isDurableWrite) {
        threadsByKey = prevThreads
        return false
      }
      return true
    }

    /// Unified side-chat reuse verification shared across all pre-navigation, pre-send,
    /// reconciliation-completion, and send-attempt entry points: a formal thread may only
    /// be reused for sending when it is actively owned by `(accountId, groupId, topicEpoch)`
    /// without an unsettled pending attempt AND has either a confirmed turn boundary or a
    /// live same-document `FirstSendPermit` from verified creation.
    func canReuseFormalThreadForSend(
      slot: SlotKey,
      formalThreadId: String,
      currentSource: Source?,
      currentAccountGen: Int,
      mainChatThreadIds: Set<String> = []
    ) -> Bool {
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !Self.isPlaceholderSegment(cleanTid),
            !mainChatThreadIds.contains(cleanTid),
            placeholderBySlot[slot] == nil else {
        return false
      }
      if let existingBound = activeFormalThreadId(for: slot), existingBound != cleanTid {
        return false
      }
      let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)
      guard let state = threadsByKey[key],
            !state.retired,
            state.ownerGroupId == slot.groupId,
            state.ownerTopicEpoch == slot.topicEpoch,
            state.pendingAttempt == nil else {
        return false
      }
      if state.confirmedBoundary != nil {
        return true
      }
      return hasValidFirstSendPermit(
        slot: slot,
        target: .directFormalThread(cleanTid),
        currentSource: currentSource,
        currentAccountGen: currentAccountGen
      )
    }

    func checkBeforeSend(
      slot: SlotKey,
      boundFormalThreadId: String?,
      mainChatThreadIds: Set<String> = [],
      currentSource: Source? = nil,
      currentAccountGen: Int = 0
    ) -> PreSendDecision {
      if let ph = placeholderBySlot[slot] {
        return .needsPlaceholderReconciliation(placeholder: ph)
      }
      let cleanRequested = boundFormalThreadId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let existingOwned = activeFormalThreadId(for: slot)
      if !cleanRequested.isEmpty {
        if Self.isPlaceholderSegment(cleanRequested) {
          return .blockedOwnershipConflict(reason: "旁聊绑定 ID 非法")
        }
        if mainChatThreadIds.contains(cleanRequested) {
          return .blockedOwnershipConflict(reason: "目标线程属于主聊天，禁止旁聊复用")
        }
        if let existingOwned, existingOwned != cleanRequested {
          return .blockedOwnershipConflict(reason: "当前群聊话题已绑定另一正式旁聊，禁止自动换绑")
        }
        let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanRequested)
        guard let state = threadsByKey[key] else {
          return .blockedOwnershipConflict(reason: GroupSession.unverifiedHistoricalBindingError)
        }
        if state.retired || state.ownerGroupId != slot.groupId || state.ownerTopicEpoch != slot.topicEpoch {
          return .blockedOwnershipConflict(reason: "目标旁聊已被其他群聊或旧话题占用，禁止跨群绑定")
        }
      }
      if let tid = (!cleanRequested.isEmpty ? cleanRequested : existingOwned) {
        let key = FormalThreadKey(accountId: slot.accountId, threadId: tid)
        guard let state = threadsByKey[key],
              !state.retired,
              state.ownerGroupId == slot.groupId,
              state.ownerTopicEpoch == slot.topicEpoch else {
          return .blockedOwnershipConflict(reason: "旁聊归属校验未通过")
        }
        if let pending = state.pendingAttempt {
          return .needsFormalReconciliation(formalThreadId: tid, pending: pending, confirmed: state.confirmedBoundary)
        }
        guard canReuseFormalThreadForSend(
          slot: slot,
          formalThreadId: tid,
          currentSource: currentSource,
          currentAccountGen: currentAccountGen,
          mainChatThreadIds: mainChatThreadIds
        ) else {
          return .blockedOwnershipConflict(reason: GroupSession.unverifiedHistoricalBindingError)
        }
        return .allow(
          formalThreadId: tid,
          priorRowId: state.confirmedBoundary?.tailId ?? "",
          priorRowRole: state.confirmedBoundary?.tailRole ?? "",
          requiredBaselineIds: state.confirmedBoundary?.requiredBaselineIds ?? []
        )
      }
      return .allow(formalThreadId: nil, priorRowId: "", priorRowRole: "", requiredBaselineIds: [])
    }

    func hasPendingUnsubmittedCleanup(slot: SlotKey, formalThreadId: String?) -> Bool {
      let cleanTid = formalThreadId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if !cleanTid.isEmpty {
        let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)
        guard let state = threadsByKey[key],
              !state.retired,
              state.ownerGroupId == slot.groupId,
              state.ownerTopicEpoch == slot.topicEpoch else {
          return false
        }
        return state.pendingAttempt?.awaitingUnsubmittedCleanup == true
      }
      return placeholderBySlot[slot]?.awaitingUnsubmittedCleanup == true
    }

    @discardableResult
    mutating func retryPendingUnsubmittedCleanup(
      slot: SlotKey,
      formalThreadId: String?,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      let cleanTid = formalThreadId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if !cleanTid.isEmpty {
        let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)
        guard var state = threadsByKey[key],
              !state.retired,
              state.ownerGroupId == slot.groupId,
              state.ownerTopicEpoch == slot.topicEpoch,
              let pending = state.pendingAttempt,
              pending.awaitingUnsubmittedCleanup else {
          return false
        }
        let prevThreads = threadsByKey
        state.pendingAttempt = nil
        threadsByKey[key] = state
        guard commitLedgerMutation(persist: persist, isDurableWrite: true) else {
          threadsByKey = prevThreads
          return false
        }
        return true
      }
      guard let ph = placeholderBySlot[slot], ph.awaitingUnsubmittedCleanup else {
        return false
      }
      let prevPlaceholders = placeholderBySlot
      placeholderBySlot.removeValue(forKey: slot)
      guard commitLedgerMutation(persist: persist, isDurableWrite: true) else {
        placeholderBySlot = prevPlaceholders
        return false
      }
      return true
    }

    mutating func applyFormalReconciliation(
      slot: SlotKey,
      formalThreadId: String,
      jobId: String,
      observation: PageObservation,
      currentSource: Source?,
      currentAccountGen: Int,
      evidenceProvider: SiteEvidenceProvider = .unknown
    ) -> PreSendDecision {
      _applyFormalReconciliation(
        slot: slot,
        formalThreadId: formalThreadId,
        jobId: jobId,
        observation: observation,
        currentSource: currentSource,
        currentAccountGen: currentAccountGen,
        evidenceProvider: evidenceProvider,
        isDurableWrite: false,
        persist: { _ in true }
      )
    }

    mutating func applyFormalReconciliation(
      slot: SlotKey,
      formalThreadId: String,
      jobId: String,
      observation: PageObservation,
      currentSource: Source?,
      currentAccountGen: Int,
      evidenceProvider: SiteEvidenceProvider = .unknown,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> PreSendDecision {
      _applyFormalReconciliation(
        slot: slot,
        formalThreadId: formalThreadId,
        jobId: jobId,
        observation: observation,
        currentSource: currentSource,
        currentAccountGen: currentAccountGen,
        evidenceProvider: evidenceProvider,
        isDurableWrite: true,
        persist: persist
      )
    }

    private mutating func _applyFormalReconciliation(
      slot: SlotKey,
      formalThreadId: String,
      jobId: String,
      observation: PageObservation,
      currentSource: Source?,
      currentAccountGen: Int,
      evidenceProvider: SiteEvidenceProvider,
      isDurableWrite: Bool,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> PreSendDecision {
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)
      guard var state = threadsByKey[key],
            !state.retired,
            state.ownerGroupId == slot.groupId,
            state.ownerTopicEpoch == slot.topicEpoch,
            let pending = state.pendingAttempt,
            pending.jobId == jobId else {
        return .blockedUnsettled
      }
      let prevThreads = threadsByKey
      let lk = leaseKey(pending.jobId, pending.attemptSeq)
      if pending.awaitingUnsubmittedCleanup {
        // An unpersisted disk cleanup latch MUST NOT clear on a pure in-memory call; requires a real durable write.
        guard isDurableWrite else {
          return .blockedUnsettled
        }
        state.pendingAttempt = nil
        threadsByKey[key] = state
        let reusable = canReuseFormalThreadForSend(
          slot: slot,
          formalThreadId: cleanTid,
          currentSource: currentSource,
          currentAccountGen: currentAccountGen
        )
        if !reusable && state.confirmedBoundary == nil {
          threadsByKey.removeValue(forKey: key)
        }
        guard commitLedgerMutation(persist: persist, isDurableWrite: true) else {
          threadsByKey = prevThreads
          return .blockedUnsettled
        }
        runtimeLeases.removeValue(forKey: lk)
        runtimeSentPrompts.removeValue(forKey: lk)
        guard reusable else {
          return .blockedOwnershipConflict(reason: GroupSession.unverifiedHistoricalBindingError)
        }
        return .allow(
          formalThreadId: cleanTid,
          priorRowId: state.confirmedBoundary?.tailId ?? "",
          priorRowRole: state.confirmedBoundary?.tailRole ?? "",
          requiredBaselineIds: state.confirmedBoundary?.requiredBaselineIds ?? []
        )
      }
      switch observation {
      case .revokedBeforeSubmit:
        guard isExclusiveLeaseIntact(
          jobId: pending.jobId,
          attemptSeq: pending.attemptSeq,
          currentSource: currentSource,
          currentAccountGen: currentAccountGen,
          expectedSessionGen: pending.sessionGen
        ) else {
          return .blockedUnsettled
        }
        state.pendingAttempt = nil
        threadsByKey[key] = state
        let reusable = canReuseFormalThreadForSend(
          slot: slot,
          formalThreadId: cleanTid,
          currentSource: currentSource,
          currentAccountGen: currentAccountGen
        )
        if !reusable && state.confirmedBoundary == nil {
          threadsByKey.removeValue(forKey: key)
        }
        guard commitLedgerMutation(persist: persist, isDurableWrite: isDurableWrite) else {
          threadsByKey = prevThreads
          return .blockedUnsettled
        }
        runtimeLeases.removeValue(forKey: lk)
        runtimeSentPrompts.removeValue(forKey: lk)
        guard reusable else {
          return .blockedOwnershipConflict(reason: GroupSession.unverifiedHistoricalBindingError)
        }
        return .allow(
          formalThreadId: cleanTid,
          priorRowId: state.confirmedBoundary?.tailId ?? "",
          priorRowRole: state.confirmedBoundary?.tailRole ?? "",
          requiredBaselineIds: state.confirmedBoundary?.requiredBaselineIds ?? []
        )

      case .confirmedUserTurn(let userId, let firstAssistantId, let tailRowId, let tailRowRole, let observedTid, let turnAssistantIds, let observedUserText):
        let cleanObsTid = (observedTid ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanObsTid == cleanTid else {
          return .blockedUnsettled
        }
        if let prevBoundary = state.confirmedBoundary {
          guard Self.isOrderedSubsequence(prevBoundary.requiredBaselineIds, of: pending.baselineIds),
                Self.isOrderedSubsequence(prevBoundary.assistantChainIds, of: pending.baselineIds) else {
            return .blockedUnsettled
          }
        }
        let expectedOp = SubmitOperationKey(
          accountId: slot.accountId,
          groupId: slot.groupId,
          topicEpoch: slot.topicEpoch,
          sessionGen: pending.sessionGen,
          jobId: pending.jobId,
          attemptSeq: pending.attemptSeq
        )
        let cleanUser = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard case .verified(let verifiedSub) = evaluateSubmissionEvidence(
          operation: expectedOp,
          expectedFormalThreadId: cleanTid,
          expectedCreateActionId: nil,
          provider: evidenceProvider
        ), verifiedSub.userId == cleanUser else {
          return .blockedUnsettled
        }
        // Optional in-memory original-prompt negative exclusion (never required if missing, never proves submission):
        if let sentEntry = runtimeSentPrompts[lk],
           Self.isComparableProse(sentEntry.normalizedPrompt),
           Self.isComparableProse(observedUserText) {
          let obsNorm = Self.normalizeComparableProse(observedUserText)
          if obsNorm != sentEntry.normalizedPrompt {
            return .blockedUnsettled
          }
        }
        var forbiddenIds = Set(pending.baselineIds)
        if let prevB = state.confirmedBoundary {
          forbiddenIds.formUnion(prevB.allTurnIds)
        }
        guard !cleanUser.isEmpty, !forbiddenIds.contains(cleanUser),
              let resolved = Self.resolveContiguousAssistantChain(
                userId: cleanUser,
                firstAssistantId: firstAssistantId,
                tailRowId: tailRowId,
                tailRowRole: tailRowRole,
                turnAssistantIds: turnAssistantIds
              ),
              resolved.chain.allSatisfy({ !forbiddenIds.contains($0) }) else {
          return .blockedUnsettled
        }
        let boundary = ConfirmedBoundary(
          jobId: pending.jobId,
          userId: cleanUser,
          firstAssistantId: resolved.firstId,
          tailId: resolved.tailId,
          tailRole: resolved.tailRole,
          assistantIds: resolved.chain
        )
        state.confirmedBoundary = boundary
        state.pendingAttempt = nil
        threadsByKey[key] = state
        guard commitLedgerMutation(persist: persist, isDurableWrite: isDurableWrite) else {
          threadsByKey = prevThreads
          return .blockedUnsettled
        }
        jobLockedThread[pending.jobId] = key
        // Old task execution, polling, sending, and stopping privileges are permanently cleared:
        runtimeLeases.removeValue(forKey: lk)
        runtimeSentPrompts.removeValue(forKey: lk)
        firstSendPermitsBySlot.removeValue(forKey: slot)
        return .allow(
          formalThreadId: cleanTid,
          priorRowId: boundary.tailId,
          priorRowRole: boundary.tailRole,
          requiredBaselineIds: boundary.requiredBaselineIds
        )

      case .unsettled:
        return .blockedUnsettled
      }
    }

    /// Reconciles an unsettled placeholder (`/c/new`) creation attempt (pure in-memory overload).
    mutating func applyPlaceholderReconciliation(
      slot: SlotKey,
      jobId: String,
      observation: PageObservation,
      currentSource: Source?,
      currentAccountGen: Int,
      mainChatThreadIds: Set<String> = [],
      evidenceProvider: SiteEvidenceProvider = .unknown
    ) -> PreSendDecision {
      _applyPlaceholderReconciliation(
        slot: slot,
        jobId: jobId,
        observation: observation,
        currentSource: currentSource,
        currentAccountGen: currentAccountGen,
        mainChatThreadIds: mainChatThreadIds,
        evidenceProvider: evidenceProvider,
        isDurableWrite: false,
        persist: { _ in true }
      )
    }

    /// Reconciles an unsettled placeholder (`/c/new`) creation attempt (durable-write overload).
    mutating func applyPlaceholderReconciliation(
      slot: SlotKey,
      jobId: String,
      observation: PageObservation,
      currentSource: Source?,
      currentAccountGen: Int,
      mainChatThreadIds: Set<String> = [],
      evidenceProvider: SiteEvidenceProvider = .unknown,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> PreSendDecision {
      _applyPlaceholderReconciliation(
        slot: slot,
        jobId: jobId,
        observation: observation,
        currentSource: currentSource,
        currentAccountGen: currentAccountGen,
        mainChatThreadIds: mainChatThreadIds,
        evidenceProvider: evidenceProvider,
        isDurableWrite: true,
        persist: persist
      )
    }

    private mutating func _applyPlaceholderReconciliation(
      slot: SlotKey,
      jobId: String,
      observation: PageObservation,
      currentSource: Source?,
      currentAccountGen: Int,
      mainChatThreadIds: Set<String>,
      evidenceProvider: SiteEvidenceProvider,
      isDurableWrite: Bool,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> PreSendDecision {
      guard let ph = placeholderBySlot[slot], ph.jobId == jobId else {
        return .blockedUnsettled
      }
      let lk = leaseKey(ph.jobId, ph.attemptSeq)
      if ph.awaitingUnsubmittedCleanup {
        guard isDurableWrite else {
          return .blockedUnsettled
        }
        let prevPlaceholders = placeholderBySlot
        placeholderBySlot.removeValue(forKey: slot)
        guard commitLedgerMutation(persist: persist, isDurableWrite: true) else {
          placeholderBySlot = prevPlaceholders
          return .blockedUnsettled
        }
        runtimeLeases.removeValue(forKey: lk)
        runtimeSentPrompts.removeValue(forKey: lk)
        return .allow(formalThreadId: nil, priorRowId: "", priorRowRole: "", requiredBaselineIds: [])
      }
      switch observation {
      case .revokedBeforeSubmit:
        guard ph.observedUserId == nil,
              isExclusiveLeaseIntact(
                jobId: ph.jobId,
                attemptSeq: ph.attemptSeq,
                currentSource: currentSource,
                currentAccountGen: currentAccountGen,
                expectedSessionGen: ph.sessionGen
              ) else {
          return .blockedUnsettled
        }
        let prevPlaceholders = placeholderBySlot
        placeholderBySlot.removeValue(forKey: slot)
        guard commitLedgerMutation(persist: persist, isDurableWrite: isDurableWrite) else {
          placeholderBySlot = prevPlaceholders
          return .blockedUnsettled
        }
        runtimeLeases.removeValue(forKey: lk)
        runtimeSentPrompts.removeValue(forKey: lk)
        return .allow(formalThreadId: nil, priorRowId: "", priorRowRole: "", requiredBaselineIds: [])

      case .confirmedUserTurn(let userId, let firstAssistantId, let tailRowId, let tailRowRole, let observedTid, let turnAssistantIds, let observedUserText):
        let cleanTid = (observedTid ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanActionId = (ph.createActionId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Self.isPlaceholderSegment(cleanTid),
              !cleanUser.isEmpty,
              !cleanActionId.isEmpty,
              canClaimNewFormalThread(
                slot: slot,
                threadId: cleanTid,
                beforeThreadId: ph.beforeThreadId,
                mainChatThreadIds: mainChatThreadIds
              ) else {
          return .blockedUnsettled
        }
        if let prevObsUser = ph.observedUserId, prevObsUser != cleanUser {
          return .blockedUnsettled
        }
        let expectedOp = SubmitOperationKey(
          accountId: slot.accountId,
          groupId: slot.groupId,
          topicEpoch: slot.topicEpoch,
          sessionGen: ph.sessionGen,
          jobId: ph.jobId,
          attemptSeq: ph.attemptSeq
        )
        guard case .verified(let verifiedSub) = evaluateSubmissionEvidence(
          operation: expectedOp,
          expectedFormalThreadId: cleanTid,
          expectedCreateActionId: cleanActionId,
          provider: evidenceProvider
        ), verifiedSub.userId == cleanUser else {
          return .blockedUnsettled
        }
        if let sentEntry = runtimeSentPrompts[lk],
           Self.isComparableProse(sentEntry.normalizedPrompt),
           Self.isComparableProse(observedUserText) {
          let obsNorm = Self.normalizeComparableProse(observedUserText)
          if obsNorm != sentEntry.normalizedPrompt {
            return .blockedUnsettled
          }
        }
        guard let resolved = Self.resolveContiguousAssistantChain(
          userId: cleanUser,
          firstAssistantId: firstAssistantId,
          tailRowId: tailRowId,
          tailRowRole: tailRowRole,
          turnAssistantIds: turnAssistantIds
        ) else {
          return .blockedUnsettled
        }
        if ph.observedTailRole == "assistant" {
          guard resolved.isAssistant,
                let prevFirst = ph.observedFirstAssistantId,
                resolved.firstId == prevFirst,
                Self.isOrderedSubsequence(ph.observedAssistantIds, of: resolved.chain) else {
            return .blockedUnsettled
          }
        }
        let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)
        let boundary = ConfirmedBoundary(
          jobId: ph.jobId,
          userId: cleanUser,
          firstAssistantId: resolved.firstId,
          tailId: resolved.tailId,
          tailRole: resolved.tailRole,
          assistantIds: resolved.chain
        )
        let prevThreads = threadsByKey
        let prevPlaceholders = placeholderBySlot
        threadsByKey[key] = FormalThreadState(
          ownerGroupId: slot.groupId,
          ownerTopicEpoch: slot.topicEpoch,
          retired: false,
          confirmedBoundary: boundary,
          pendingAttempt: nil
        )
        placeholderBySlot.removeValue(forKey: slot)
        guard commitLedgerMutation(persist: persist, isDurableWrite: isDurableWrite) else {
          threadsByKey = prevThreads
          placeholderBySlot = prevPlaceholders
          return .blockedUnsettled
        }
        jobLockedThread[ph.jobId] = key
        runtimeLeases.removeValue(forKey: lk)
        runtimeSentPrompts.removeValue(forKey: lk)
        firstSendPermitsBySlot.removeValue(forKey: slot)
        return .allow(
          formalThreadId: cleanTid,
          priorRowId: boundary.tailId,
          priorRowRole: boundary.tailRole,
          requiredBaselineIds: boundary.requiredBaselineIds
        )

      case .unsettled:
        return .blockedUnsettled
      }
    }

    mutating func beginFormalSendAttempt(
      slot: SlotKey,
      formalThreadId: String,
      jobId: String,
      attemptSeq: Int,
      sessionGen: Int,
      baselineIds: [String],
      knownEmptyThread: Bool,
      sendSource: Source?,
      mainChatThreadIds: Set<String> = [],
      inMemorySentPrompt: String? = nil,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let sendSource,
            sendSource.generation == sessionGen,
            let cleanBaseline = Self.sanitizePageOrderIds(baselineIds) else {
        return false
      }
      guard !Self.isPlaceholderSegment(cleanTid),
            !mainChatThreadIds.contains(cleanTid),
            placeholderBySlot[slot] == nil else {
        return false
      }
      if let existingBound = activeFormalThreadId(for: slot), existingBound != cleanTid {
        return false
      }
      let prevThreads = threadsByKey
      let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)
      guard var state = threadsByKey[key],
            !state.retired,
            state.ownerGroupId == slot.groupId,
            state.ownerTopicEpoch == slot.topicEpoch else {
        return false
      }
      if let existingPending = state.pendingAttempt,
         (existingPending.jobId != jobId || existingPending.awaitingUnsubmittedCleanup) {
        return false
      }
      let permittedEmpty = knownEmptyThread &&
        cleanBaseline.isEmpty &&
        state.confirmedBoundary == nil &&
        canReuseFormalThreadForSend(
          slot: slot,
          formalThreadId: cleanTid,
          currentSource: sendSource,
          currentAccountGen: sessionGen,
          mainChatThreadIds: mainChatThreadIds
        )
      let hasConfirmedOwnership = state.confirmedBoundary != nil && !knownEmptyThread
      guard hasConfirmedOwnership || permittedEmpty else {
        return false
      }
      // Preserve actual page order strictly; never prepend requiredBaselineIds onto baselineIds!
      state.pendingAttempt = PendingAttempt(
        jobId: jobId,
        attemptSeq: attemptSeq,
        sessionGen: sessionGen,
        baselineIds: cleanBaseline,
        knownEmptyThread: permittedEmpty
      )
      threadsByKey[key] = state
      guard commitLedgerMutation(persist: persist, isDurableWrite: true) else {
        threadsByKey = prevThreads
        return false
      }
      let lk = leaseKey(jobId, attemptSeq)
      runtimeLeases[lk] = RuntimeLease(
        accountId: slot.accountId,
        slot: slot,
        jobId: jobId,
        attemptSeq: attemptSeq,
        sendSource: sendSource,
        exclusiveViewUnbroken: true
      )
      let attemptOp = SubmitOperationKey(
        accountId: slot.accountId,
        groupId: slot.groupId,
        topicEpoch: slot.topicEpoch,
        sessionGen: sessionGen,
        jobId: jobId,
        attemptSeq: attemptSeq
      )
      initialSendSourcesByOperation[attemptOp] = sendSource
      for (op, req) in activeStopRequestsByOperation where req.slot == slot && op != attemptOp {
        consumedStopRequestIds.insert(req.requestId)
        permanentlyInvalidatedStopOperations.insert(op)
        activeStopRequestsByOperation.removeValue(forKey: op)
      }
      let normPrompt = Self.normalizeComparableProse(inMemorySentPrompt)
      if !normPrompt.isEmpty {
        runtimeSentPrompts[lk] = RuntimeSentPromptEntry(accountId: slot.accountId, slot: slot, normalizedPrompt: normPrompt)
      }
      return true
    }

    mutating func beginPlaceholderSendAttempt(
      slot: SlotKey,
      createActionId: String? = nil,
      jobId: String,
      attemptSeq: Int,
      sessionGen: Int,
      beforeThreadId: String?,
      sendSource: Source?,
      inMemorySentPrompt: String? = nil,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      guard activeFormalThreadId(for: slot) == nil,
            placeholderBySlot[slot]?.awaitingUnsubmittedCleanup != true,
            let sendSource,
            sendSource.generation == sessionGen,
            let permit = validPlaceholderFirstSendPermit(
              slot: slot,
              currentSource: sendSource,
              currentAccountGen: sessionGen
            ) else {
        return false
      }
      let cleanAction = (createActionId ?? permit.operation.createActionId).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanAction.isEmpty, cleanAction == permit.operation.createActionId else {
        return false
      }
      if let existing = placeholderBySlot[slot], (existing.jobId != jobId || existing.observedUserId != nil) {
        return false
      }
      let prevPlaceholders = placeholderBySlot
      let cleanBefore = (beforeThreadId ?? permit.beforeThreadId)?.trimmingCharacters(in: .whitespacesAndNewlines)
      placeholderBySlot[slot] = PlaceholderCreate(
        slot: slot,
        createActionId: cleanAction,
        jobId: jobId,
        attemptSeq: attemptSeq,
        sessionGen: sessionGen,
        beforeThreadId: (cleanBefore?.isEmpty == false) ? cleanBefore : nil,
        observedUserId: nil,
        observedFirstAssistantId: nil,
        observedTailId: nil,
        observedTailRole: nil,
        observedAssistantIds: []
      )
      guard commitLedgerMutation(persist: persist, isDurableWrite: true) else {
        placeholderBySlot = prevPlaceholders
        return false
      }
      let lk = leaseKey(jobId, attemptSeq)
      runtimeLeases[lk] = RuntimeLease(
        accountId: slot.accountId,
        slot: slot,
        jobId: jobId,
        attemptSeq: attemptSeq,
        sendSource: sendSource,
        exclusiveViewUnbroken: true
      )
      let attemptOp = SubmitOperationKey(
        accountId: slot.accountId,
        groupId: slot.groupId,
        topicEpoch: slot.topicEpoch,
        sessionGen: sessionGen,
        jobId: jobId,
        attemptSeq: attemptSeq
      )
      initialSendSourcesByOperation[attemptOp] = sendSource
      for (op, req) in activeStopRequestsByOperation where req.slot == slot && op != attemptOp {
        consumedStopRequestIds.insert(req.requestId)
        permanentlyInvalidatedStopOperations.insert(op)
        activeStopRequestsByOperation.removeValue(forKey: op)
      }
      let normPrompt = Self.normalizeComparableProse(inMemorySentPrompt)
      if !normPrompt.isEmpty {
        runtimeSentPrompts[lk] = RuntimeSentPromptEntry(accountId: slot.accountId, slot: slot, normalizedPrompt: normPrompt)
      }
      return true
    }

    @discardableResult
    mutating func revokeExplicitlyUnsubmitted(
      slot: SlotKey,
      formalThreadId: String?,
      jobId: String,
      attemptSeq: Int
    ) -> Bool {
      _revokeExplicitlyUnsubmitted(
        slot: slot,
        formalThreadId: formalThreadId,
        jobId: jobId,
        attemptSeq: attemptSeq,
        isDurableWrite: false,
        persist: { _ in true }
      )
    }

    @discardableResult
    mutating func revokeExplicitlyUnsubmitted(
      slot: SlotKey,
      formalThreadId: String?,
      jobId: String,
      attemptSeq: Int,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      _revokeExplicitlyUnsubmitted(
        slot: slot,
        formalThreadId: formalThreadId,
        jobId: jobId,
        attemptSeq: attemptSeq,
        isDurableWrite: true,
        persist: persist
      )
    }

    private mutating func _revokeExplicitlyUnsubmitted(
      slot: SlotKey,
      formalThreadId: String?,
      jobId: String,
      attemptSeq: Int,
      isDurableWrite: Bool,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      let lk = leaseKey(jobId, attemptSeq)
      runtimeLeases.removeValue(forKey: lk)
      runtimeSentPrompts.removeValue(forKey: lk)
      // Deliberately preserves any unconsumed same-source FirstSendPermit for explicit pre-submit
      // failures (`no_composer` / `retry_soon` / pre-call abort) so user retry can first-send once.
      let cleanTid = formalThreadId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if !cleanTid.isEmpty {
        let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)
        guard var state = threadsByKey[key],
              !state.retired,
              state.ownerGroupId == slot.groupId,
              state.ownerTopicEpoch == slot.topicEpoch,
              var pending = state.pendingAttempt,
              pending.jobId == jobId,
              pending.attemptSeq == attemptSeq else {
          return false
        }
        // Latch `awaitingUnsubmittedCleanup = true` before attempting disk cleanup so a failed
        // disk write preserves the explicitly-unsubmitted fact and blocks new attempts until saved.
        pending.awaitingUnsubmittedCleanup = true
        state.pendingAttempt = pending
        threadsByKey[key] = state
        let latchedThreads = threadsByKey
        state.pendingAttempt = nil
        threadsByKey[key] = state
        guard commitLedgerMutation(persist: persist, isDurableWrite: isDurableWrite) else {
          threadsByKey = latchedThreads
          return false
        }
        return true
      }
      guard var ph = placeholderBySlot[slot],
            ph.jobId == jobId,
            ph.attemptSeq == attemptSeq,
            ph.observedUserId == nil else {
        return false
      }
      ph.awaitingUnsubmittedCleanup = true
      placeholderBySlot[slot] = ph
      let latchedPlaceholders = placeholderBySlot
      placeholderBySlot.removeValue(forKey: slot)
      guard commitLedgerMutation(persist: persist, isDurableWrite: isDurableWrite) else {
        placeholderBySlot = latchedPlaceholders
        return false
      }
      return true
    }

    /// Consumes any 1-shot first-send permit and drops the pre-submit revocation lease on `delivery_unknown`
    /// (or post-submit receipt save failure), preserving the pending record for independent evidence verification.
    mutating func markAttemptDeliveryUnknown(
      slot: SlotKey,
      jobId: String,
      attemptSeq: Int
    ) {
      consumeFirstSendPermit(slot: slot)
      runtimeLeases.removeValue(forKey: leaseKey(jobId, attemptSeq))
    }

    @discardableResult
    mutating func updateFormalSubmittedBaseline(
      slot: SlotKey,
      formalThreadId: String,
      jobId: String,
      attemptSeq: Int,
      baselineIds: [String]
    ) -> Bool {
      _updateFormalSubmittedBaseline(
        slot: slot,
        formalThreadId: formalThreadId,
        jobId: jobId,
        attemptSeq: attemptSeq,
        baselineIds: baselineIds,
        isDurableWrite: false,
        persist: { _ in true }
      )
    }

    @discardableResult
    mutating func updateFormalSubmittedBaseline(
      slot: SlotKey,
      formalThreadId: String,
      jobId: String,
      attemptSeq: Int,
      baselineIds: [String],
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      _updateFormalSubmittedBaseline(
        slot: slot,
        formalThreadId: formalThreadId,
        jobId: jobId,
        attemptSeq: attemptSeq,
        baselineIds: baselineIds,
        isDurableWrite: true,
        persist: persist
      )
    }

    private mutating func _updateFormalSubmittedBaseline(
      slot: SlotKey,
      formalThreadId: String,
      jobId: String,
      attemptSeq: Int,
      baselineIds: [String],
      isDurableWrite: Bool,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      consumeFirstSendPermit(slot: slot)
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)
      guard var state = threadsByKey[key],
            !state.retired,
            state.ownerGroupId == slot.groupId,
            state.ownerTopicEpoch == slot.topicEpoch,
            var pending = state.pendingAttempt,
            !pending.awaitingUnsubmittedCleanup,
            pending.jobId == jobId,
            pending.attemptSeq == attemptSeq else {
        return false
      }
      guard let cleanIncoming = Self.sanitizePageOrderIds(baselineIds) else {
        return false
      }
      let prevThreads = threadsByKey
      // Keep exact page order from submission receipt; if receipt carried no IDs, keep pre-send snapshot.
      if !cleanIncoming.isEmpty {
        pending.baselineIds = cleanIncoming
      }
      if !pending.baselineIds.isEmpty {
        pending.knownEmptyThread = false
      }
      state.pendingAttempt = pending
      threadsByKey[key] = state
      guard commitLedgerMutation(persist: persist, isDurableWrite: isDurableWrite) else {
        // Post-submit receipt save failure keeps the pre-send pendingAttempt unsettled on memory & disk.
        threadsByKey = prevThreads
        return false
      }
      return true
    }

    /// Records user/assistant row IDs observed while a live creation turn is still
    /// on a placeholder path (`/c/new`) (pure in-memory overload).
    @discardableResult
    mutating func notePlaceholderPollObserved(
      slot: SlotKey,
      jobId: String,
      currentSource: Source?,
      currentAccountGen: Int,
      pinnedUserId: String,
      firstAssistantId: String? = nil,
      tailRowId: String,
      tailRowRole: String,
      turnAssistantIds: [String]? = nil,
      evidenceProvider: SiteEvidenceProvider = .unknown
    ) -> Bool {
      _notePlaceholderPollObserved(
        slot: slot,
        jobId: jobId,
        currentSource: currentSource,
        currentAccountGen: currentAccountGen,
        pinnedUserId: pinnedUserId,
        firstAssistantId: firstAssistantId,
        tailRowId: tailRowId,
        tailRowRole: tailRowRole,
        turnAssistantIds: turnAssistantIds,
        evidenceProvider: evidenceProvider,
        isDurableWrite: false,
        persist: { _ in true }
      )
    }

    /// Records user/assistant row IDs observed while a live creation turn is still
    /// on a placeholder path (`/c/new`) (durable-write overload).
    @discardableResult
    mutating func notePlaceholderPollObserved(
      slot: SlotKey,
      jobId: String,
      currentSource: Source?,
      currentAccountGen: Int,
      pinnedUserId: String,
      firstAssistantId: String? = nil,
      tailRowId: String,
      tailRowRole: String,
      turnAssistantIds: [String]? = nil,
      evidenceProvider: SiteEvidenceProvider = .unknown,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      _notePlaceholderPollObserved(
        slot: slot,
        jobId: jobId,
        currentSource: currentSource,
        currentAccountGen: currentAccountGen,
        pinnedUserId: pinnedUserId,
        firstAssistantId: firstAssistantId,
        tailRowId: tailRowId,
        tailRowRole: tailRowRole,
        turnAssistantIds: turnAssistantIds,
        evidenceProvider: evidenceProvider,
        isDurableWrite: true,
        persist: persist
      )
    }

    private mutating func _notePlaceholderPollObserved(
      slot: SlotKey,
      jobId: String,
      currentSource: Source?,
      currentAccountGen: Int,
      pinnedUserId: String,
      firstAssistantId: String?,
      tailRowId: String,
      tailRowRole: String,
      turnAssistantIds: [String]?,
      evidenceProvider: SiteEvidenceProvider,
      isDurableWrite: Bool,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      let cleanUser = pinnedUserId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanUser.isEmpty,
            var ph = placeholderBySlot[slot],
            !ph.awaitingUnsubmittedCleanup,
            ph.jobId == jobId,
            let cleanActionId = ph.createActionId, !cleanActionId.isEmpty,
            isExclusiveLeaseIntact(
              jobId: ph.jobId,
              attemptSeq: ph.attemptSeq,
              currentSource: currentSource,
              currentAccountGen: currentAccountGen,
              expectedSessionGen: ph.sessionGen
            ) else {
        return false
      }
      let expectedOp = SubmitOperationKey(
        accountId: slot.accountId,
        groupId: slot.groupId,
        topicEpoch: slot.topicEpoch,
        sessionGen: ph.sessionGen,
        jobId: ph.jobId,
        attemptSeq: ph.attemptSeq
      )
      guard case .verified(let verifiedSub) = evaluateSubmissionEvidence(
        operation: expectedOp,
        expectedFormalThreadId: nil,
        expectedCreateActionId: cleanActionId,
        provider: evidenceProvider
      ), verifiedSub.userId == cleanUser else {
        return false
      }
      if let prevUser = ph.observedUserId, prevUser != cleanUser {
        return false
      }
      guard let resolved = Self.resolveContiguousAssistantChain(
        userId: cleanUser,
        firstAssistantId: firstAssistantId,
        tailRowId: tailRowId,
        tailRowRole: tailRowRole,
        turnAssistantIds: turnAssistantIds
      ) else {
        return false
      }
      if ph.observedTailRole == "assistant" {
        guard resolved.isAssistant,
              let prevFirst = ph.observedFirstAssistantId,
              resolved.firstId == prevFirst,
              let prevTail = ph.observedTailId,
              resolved.chain.contains(prevTail),
              Self.isOrderedSubsequence(ph.observedAssistantIds, of: resolved.chain) else {
          return false
        }
      }
      let nextPh = PlaceholderCreate(
        slot: slot,
        createActionId: ph.createActionId,
        jobId: ph.jobId,
        attemptSeq: ph.attemptSeq,
        sessionGen: ph.sessionGen,
        beforeThreadId: ph.beforeThreadId,
        observedUserId: cleanUser,
        observedFirstAssistantId: resolved.firstId ?? ph.observedFirstAssistantId,
        observedTailId: resolved.tailId,
        observedTailRole: resolved.tailRole,
        observedAssistantIds: resolved.chain
      )
      if nextPh == ph { return true }
      let prevPlaceholders = placeholderBySlot
      ph = nextPh
      placeholderBySlot[slot] = ph
      guard commitLedgerMutation(persist: persist, isDurableWrite: isDurableWrite) else {
        placeholderBySlot = prevPlaceholders
        return false
      }
      return true
    }

    /// Promotes an active placeholder creation (`/c/new`) to a formal thread binding (pure in-memory overload).
    @discardableResult
    mutating func claimFormalThreadFromPlaceholder(
      slot: SlotKey,
      jobId: String,
      formalThreadId: String,
      currentSource: Source?,
      currentAccountGen: Int,
      mainChatThreadIds: Set<String> = [],
      pinnedUserId: String,
      firstAssistantId: String? = nil,
      tailRowId: String,
      tailRowRole: String,
      turnAssistantIds: [String]? = nil,
      evidenceProvider: SiteEvidenceProvider = .unknown
    ) -> Bool {
      _claimFormalThreadFromPlaceholder(
        slot: slot,
        jobId: jobId,
        formalThreadId: formalThreadId,
        currentSource: currentSource,
        currentAccountGen: currentAccountGen,
        mainChatThreadIds: mainChatThreadIds,
        pinnedUserId: pinnedUserId,
        firstAssistantId: firstAssistantId,
        tailRowId: tailRowId,
        tailRowRole: tailRowRole,
        turnAssistantIds: turnAssistantIds,
        evidenceProvider: evidenceProvider,
        isDurableWrite: false,
        persist: { _ in true }
      )
    }

    /// Promotes an active placeholder creation (`/c/new`) to a formal thread binding (durable-write overload).
    @discardableResult
    mutating func claimFormalThreadFromPlaceholder(
      slot: SlotKey,
      jobId: String,
      formalThreadId: String,
      currentSource: Source?,
      currentAccountGen: Int,
      mainChatThreadIds: Set<String> = [],
      pinnedUserId: String,
      firstAssistantId: String? = nil,
      tailRowId: String,
      tailRowRole: String,
      turnAssistantIds: [String]? = nil,
      evidenceProvider: SiteEvidenceProvider = .unknown,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      _claimFormalThreadFromPlaceholder(
        slot: slot,
        jobId: jobId,
        formalThreadId: formalThreadId,
        currentSource: currentSource,
        currentAccountGen: currentAccountGen,
        mainChatThreadIds: mainChatThreadIds,
        pinnedUserId: pinnedUserId,
        firstAssistantId: firstAssistantId,
        tailRowId: tailRowId,
        tailRowRole: tailRowRole,
        turnAssistantIds: turnAssistantIds,
        evidenceProvider: evidenceProvider,
        isDurableWrite: true,
        persist: persist
      )
    }

    private mutating func _claimFormalThreadFromPlaceholder(
      slot: SlotKey,
      jobId: String,
      formalThreadId: String,
      currentSource: Source?,
      currentAccountGen: Int,
      mainChatThreadIds: Set<String>,
      pinnedUserId: String,
      firstAssistantId: String?,
      tailRowId: String,
      tailRowRole: String,
      turnAssistantIds: [String]?,
      evidenceProvider: SiteEvidenceProvider,
      isDurableWrite: Bool,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanUser = pinnedUserId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanUser.isEmpty,
            let ph = placeholderBySlot[slot],
            !ph.awaitingUnsubmittedCleanup,
            ph.jobId == jobId,
            let cleanActionId = ph.createActionId, !cleanActionId.isEmpty,
            isExclusiveLeaseIntact(
              jobId: ph.jobId,
              attemptSeq: ph.attemptSeq,
              currentSource: currentSource,
              currentAccountGen: currentAccountGen,
              expectedSessionGen: ph.sessionGen
            ),
            canClaimNewFormalThread(
              slot: slot,
              threadId: cleanTid,
              beforeThreadId: ph.beforeThreadId,
              mainChatThreadIds: mainChatThreadIds
            ) else {
        return false
      }
      let expectedOp = SubmitOperationKey(
        accountId: slot.accountId,
        groupId: slot.groupId,
        topicEpoch: slot.topicEpoch,
        sessionGen: ph.sessionGen,
        jobId: ph.jobId,
        attemptSeq: ph.attemptSeq
      )
      guard case .verified(let verifiedSub) = evaluateSubmissionEvidence(
        operation: expectedOp,
        expectedFormalThreadId: cleanTid,
        expectedCreateActionId: cleanActionId,
        provider: evidenceProvider
      ), verifiedSub.userId == cleanUser else {
        return false
      }
      if let currentSource {
        let createCheck = CreationEvidenceQuery(
          operation: CreateOperationKey(
            accountId: slot.accountId,
            groupId: slot.groupId,
            topicEpoch: slot.topicEpoch,
            sessionGen: ph.sessionGen,
            createActionId: cleanActionId,
            source: currentSource
          ),
          currentSource: currentSource,
          currentPathname: "/thread/\(cleanTid)",
          candidateFormalThreadId: cleanTid
        )
        if case .mismatch = evidenceProvider.readCreation(createCheck) {
          return false
        }
      }
      if let prevUser = ph.observedUserId, prevUser != cleanUser {
        return false
      }
      guard let resolved = Self.resolveContiguousAssistantChain(
        userId: cleanUser,
        firstAssistantId: firstAssistantId,
        tailRowId: tailRowId,
        tailRowRole: tailRowRole,
        turnAssistantIds: turnAssistantIds
      ) else {
        return false
      }
      if ph.observedTailRole == "assistant" {
        guard resolved.isAssistant,
              let prevFirst = ph.observedFirstAssistantId,
              resolved.firstId == prevFirst,
              let prevTail = ph.observedTailId,
              resolved.chain.contains(prevTail),
              Self.isOrderedSubsequence(ph.observedAssistantIds, of: resolved.chain) else {
          return false
        }
      }
      let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)
      let boundary = ConfirmedBoundary(
        jobId: jobId,
        userId: cleanUser,
        firstAssistantId: resolved.firstId ?? ph.observedFirstAssistantId,
        tailId: resolved.tailId,
        tailRole: resolved.tailRole,
        assistantIds: resolved.chain
      )
      let prevThreads = threadsByKey
      let prevPlaceholders = placeholderBySlot
      threadsByKey[key] = FormalThreadState(
        ownerGroupId: slot.groupId,
        ownerTopicEpoch: slot.topicEpoch,
        retired: false,
        confirmedBoundary: boundary,
        pendingAttempt: nil
      )
      placeholderBySlot.removeValue(forKey: slot)
      guard commitLedgerMutation(persist: persist, isDurableWrite: isDurableWrite) else {
        threadsByKey = prevThreads
        placeholderBySlot = prevPlaceholders
        return false
      }
      let lk = leaseKey(ph.jobId, ph.attemptSeq)
      jobLockedThread[jobId] = key
      runtimeLeases.removeValue(forKey: lk)
      runtimeSentPrompts.removeValue(forKey: lk)
      firstSendPermitsBySlot.removeValue(forKey: slot)
      return true
    }

    /// Settles and monotonically updates the confirmed turn boundary on a formal thread (pure in-memory overload).
    @discardableResult
    mutating func notePollConfirmed(
      slot: SlotKey,
      formalThreadId: String,
      operation: SubmitOperationKey,
      currentSource: Source?,
      currentAccountGen: Int,
      pinnedUserId: String,
      firstAssistantId: String? = nil,
      tailRowId: String,
      tailRowRole: String,
      turnAssistantIds: [String]? = nil,
      evidenceProvider: SiteEvidenceProvider = .unknown
    ) -> Bool {
      _notePollConfirmed(
        slot: slot,
        formalThreadId: formalThreadId,
        operation: operation,
        currentSource: currentSource,
        currentAccountGen: currentAccountGen,
        pinnedUserId: pinnedUserId,
        firstAssistantId: firstAssistantId,
        tailRowId: tailRowId,
        tailRowRole: tailRowRole,
        turnAssistantIds: turnAssistantIds,
        evidenceProvider: evidenceProvider,
        isDurableWrite: false,
        persist: { _ in true }
      )
    }

    /// Settles and monotonically updates the confirmed turn boundary on a formal thread (durable-write overload).
    @discardableResult
    mutating func notePollConfirmed(
      slot: SlotKey,
      formalThreadId: String,
      operation: SubmitOperationKey,
      currentSource: Source?,
      currentAccountGen: Int,
      pinnedUserId: String,
      firstAssistantId: String? = nil,
      tailRowId: String,
      tailRowRole: String,
      turnAssistantIds: [String]? = nil,
      evidenceProvider: SiteEvidenceProvider = .unknown,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      _notePollConfirmed(
        slot: slot,
        formalThreadId: formalThreadId,
        operation: operation,
        currentSource: currentSource,
        currentAccountGen: currentAccountGen,
        pinnedUserId: pinnedUserId,
        firstAssistantId: firstAssistantId,
        tailRowId: tailRowId,
        tailRowRole: tailRowRole,
        turnAssistantIds: turnAssistantIds,
        evidenceProvider: evidenceProvider,
        isDurableWrite: true,
        persist: persist
      )
    }

    private mutating func _notePollConfirmed(
      slot: SlotKey,
      formalThreadId: String,
      operation: SubmitOperationKey,
      currentSource: Source?,
      currentAccountGen: Int,
      pinnedUserId: String,
      firstAssistantId: String?,
      tailRowId: String,
      tailRowRole: String,
      turnAssistantIds: [String]?,
      evidenceProvider: SiteEvidenceProvider,
      isDurableWrite: Bool,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanUser = pinnedUserId.trimmingCharacters(in: .whitespacesAndNewlines)
      let jobId = operation.jobId
      guard !Self.isPlaceholderSegment(cleanTid),
            !cleanUser.isEmpty,
            !jobId.isEmpty,
            let currentSource,
            currentSource.generation == currentAccountGen,
            operation.accountId == slot.accountId,
            operation.groupId == slot.groupId,
            operation.topicEpoch == slot.topicEpoch,
            operation.sessionGen == currentAccountGen else {
        return false
      }
      let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)
      if let lockedKey = jobLockedThread[jobId], lockedKey != key {
        return false
      }
      guard var state = threadsByKey[key],
            !state.retired,
            state.ownerGroupId == slot.groupId,
            state.ownerTopicEpoch == slot.topicEpoch else {
        return false
      }
      guard case .verified(let verifiedSub) = evaluateSubmissionEvidence(
        operation: operation,
        expectedFormalThreadId: cleanTid,
        expectedCreateActionId: nil,
        provider: evidenceProvider
      ), verifiedSub.userId == cleanUser else {
        return false
      }
      guard let resolved = Self.resolveContiguousAssistantChain(
        userId: cleanUser,
        firstAssistantId: firstAssistantId,
        tailRowId: tailRowId,
        tailRowRole: tailRowRole,
        turnAssistantIds: turnAssistantIds
      ) else {
        return false
      }

      if let pending = state.pendingAttempt {
        guard !pending.awaitingUnsubmittedCleanup,
              pending.jobId == jobId,
              pending.attemptSeq == operation.attemptSeq,
              pending.sessionGen == operation.sessionGen else {
          return false
        }
        if let prevB = state.confirmedBoundary {
          guard Self.isOrderedSubsequence(prevB.requiredBaselineIds, of: pending.baselineIds),
                Self.isOrderedSubsequence(prevB.assistantChainIds, of: pending.baselineIds) else {
            return false
          }
        }
        let baseSet = Set(pending.baselineIds)
        if baseSet.contains(cleanUser) || resolved.chain.contains(where: { baseSet.contains($0) }) {
          return false
        }
      } else if state.confirmedBoundary?.jobId != jobId {
        // Cannot overwrite or confirm a new turn without a matching pendingAttempt for this jobId.
        return false
      }

      if let prev = state.confirmedBoundary {
        if prev.jobId == jobId {
          guard cleanUser == prev.userId else { return false }
          if prev.tailRole == "assistant" {
            guard resolved.isAssistant,
                  let lockedFirst = prev.firstAssistantId,
                  resolved.firstId == lockedFirst,
                  resolved.chain.contains(prev.tailId),
                  Self.isOrderedSubsequence(prev.assistantChainIds, of: resolved.chain) else {
              return false
            }
          }
        } else {
          let prevIds = prev.allTurnIds
          if prevIds.contains(cleanUser) || resolved.chain.contains(where: { prevIds.contains($0) }) {
            return false
          }
        }
      }

      let nextBoundary = ConfirmedBoundary(
        jobId: jobId,
        userId: cleanUser,
        firstAssistantId: resolved.firstId,
        tailId: resolved.tailId,
        tailRole: resolved.tailRole,
        assistantIds: resolved.chain
      )
      if state.pendingAttempt == nil && state.confirmedBoundary == nextBoundary {
        jobLockedThread[jobId] = key
        return true
      }
      let prevThreads = threadsByKey
      let clearedPending = state.pendingAttempt
      state.pendingAttempt = nil
      state.confirmedBoundary = nextBoundary
      threadsByKey[key] = state
      guard commitLedgerMutation(persist: persist, isDurableWrite: isDurableWrite) else {
        threadsByKey = prevThreads
        return false
      }
      jobLockedThread[jobId] = key
      firstSendPermitsBySlot.removeValue(forKey: slot)
      if let clearedPending {
        let lk = leaseKey(clearedPending.jobId, clearedPending.attemptSeq)
        runtimeLeases.removeValue(forKey: lk)
        runtimeSentPrompts.removeValue(forKey: lk)
      }
      return true
    }

    /// Evaluates `可定向停止 = 可执行且已独立确认本轮` (DOM unique-target check is performed by `buildStopGroupWebViewJs`).
    func canExecuteTargetedStop(
      slot: SlotKey,
      formalThreadId: String,
      operation: SubmitOperationKey,
      currentSource: Source?,
      currentAccountGen: Int,
      evidenceProvider: SiteEvidenceProvider = .unknown
    ) -> Bool {
      guard !permanentlyInvalidatedStopOperations.contains(operation) else {
        return false
      }
      return verifiedConfirmedBoundaryForTargetedStop(
        slot: slot,
        formalThreadId: formalThreadId,
        operation: operation,
        currentSource: currentSource,
        currentAccountGen: currentAccountGen,
        evidenceProvider: evidenceProvider
      ) != nil
    }

    private func verifiedConfirmedBoundaryForTargetedStop(
      slot: SlotKey,
      formalThreadId: String,
      operation: SubmitOperationKey,
      currentSource: Source?,
      currentAccountGen: Int,
      evidenceProvider: SiteEvidenceProvider
    ) -> ConfirmedBoundary? {
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !Self.isPlaceholderSegment(cleanTid),
            let currentSource,
            currentSource.generation == currentAccountGen,
            operation.accountId == slot.accountId,
            operation.groupId == slot.groupId,
            operation.topicEpoch == slot.topicEpoch,
            operation.sessionGen == currentAccountGen else {
        return nil
      }
      let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)
      guard let state = threadsByKey[key],
            !state.retired,
            state.ownerGroupId == slot.groupId,
            state.ownerTopicEpoch == slot.topicEpoch,
            state.pendingAttempt == nil,
            let confirmed = state.confirmedBoundary,
            confirmed.jobId == operation.jobId else {
        return nil
      }
      guard case .verified(let verifiedSub) = evaluateSubmissionEvidence(
        operation: operation,
        expectedFormalThreadId: cleanTid,
        expectedCreateActionId: nil,
        provider: evidenceProvider
      ), verifiedSub.userId == confirmed.userId else {
        return nil
      }
      return confirmed
    }

    /// Reuses a single one-time targeted stop request across continuous confirmed poll frames of the same
    /// `(operation, currentSource)` episode, updating its monotonic turn/assistant-chain snapshot in place.
    @discardableResult
    mutating func refreshTargetedStopRequest(
      slot: SlotKey,
      formalThreadId: String,
      operation: SubmitOperationKey,
      currentSource: Source?,
      currentAccountGen: Int,
      baselineIds: [String] = [],
      composerStopEligibleOnPage: Bool = false,
      evidenceProvider: SiteEvidenceProvider = .unknown
    ) -> TargetedStopSnapshot? {
      guard !permanentlyInvalidatedStopOperations.contains(operation),
            let currentSource,
            let confirmed = verifiedConfirmedBoundaryForTargetedStop(
              slot: slot,
              formalThreadId: formalThreadId,
              operation: operation,
              currentSource: currentSource,
              currentAccountGen: currentAccountGen,
              evidenceProvider: evidenceProvider
            ) else {
        if let old = activeStopRequestsByOperation.removeValue(forKey: operation) {
          consumedStopRequestIds.insert(old.requestId)
        }
        return nil
      }
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanBase = Self.sanitizePageOrderIds(baselineIds) ?? []
      let unbrokenInitialDoc = initialSendSourcesByOperation[operation] == currentSource
      let firstAsst = confirmed.tailRole == "assistant" ? (confirmed.firstAssistantId ?? confirmed.tailId) : ""
      let chain = confirmed.tailRole == "assistant" ? confirmed.assistantChainIds : []

      if var existing = activeStopRequestsByOperation[operation],
         existing.source == currentSource,
         existing.slot == slot,
         !consumedStopRequestIds.contains(existing.requestId) {
        if existing.snapshot.allowComposerStop && (!unbrokenInitialDoc || !composerStopEligibleOnPage) {
          existing.composerDisqualified = true
        }
        let allowComposer = !existing.composerDisqualified &&
          unbrokenInitialDoc &&
          composerStopEligibleOnPage &&
          confirmed.tailRole == "assistant"
        let updatedSnapshot = TargetedStopSnapshot(
          requestId: existing.requestId,
          documentBinding: currentSource.document.uuidString,
          accountId: operation.accountId,
          groupId: operation.groupId,
          topicEpoch: operation.topicEpoch,
          sessionGen: operation.sessionGen,
          jobId: operation.jobId,
          attemptSeq: operation.attemptSeq,
          formalThreadId: cleanTid,
          baselineIds: cleanBase,
          pinnedUserId: confirmed.userId,
          firstAssistantId: firstAsst,
          assistantIds: chain,
          tailRowId: confirmed.tailId,
          tailRowRole: confirmed.tailRole,
          allowComposerStop: allowComposer
        )
        existing.snapshot = updatedSnapshot
        activeStopRequestsByOperation[operation] = existing
        return updatedSnapshot
      }

      if let stale = activeStopRequestsByOperation.removeValue(forKey: operation) {
        consumedStopRequestIds.insert(stale.requestId)
      }
      let requestId = "stopreq_\(operation.jobId)_\(operation.attemptSeq)_\(nextStopRequestSeq)"
      nextStopRequestSeq += 1
      let allowComposer = unbrokenInitialDoc && composerStopEligibleOnPage && confirmed.tailRole == "assistant"
      let snapshot = TargetedStopSnapshot(
        requestId: requestId,
        documentBinding: currentSource.document.uuidString,
        accountId: operation.accountId,
        groupId: operation.groupId,
        topicEpoch: operation.topicEpoch,
        sessionGen: operation.sessionGen,
        jobId: operation.jobId,
        attemptSeq: operation.attemptSeq,
        formalThreadId: cleanTid,
        baselineIds: cleanBase,
        pinnedUserId: confirmed.userId,
        firstAssistantId: firstAsst,
        assistantIds: chain,
        tailRowId: confirmed.tailId,
        tailRowRole: confirmed.tailRole,
        allowComposerStop: allowComposer
      )
      everIssuedStopOperations.insert(operation)
      activeStopRequestsByOperation[operation] = ActiveTargetedStopRequest(
        requestId: requestId,
        slot: slot,
        operation: operation,
        source: currentSource,
        composerDisqualified: false,
        snapshot: snapshot
      )
      return snapshot
    }

    func activeTargetedStopRequest(forOperation operation: SubmitOperationKey) -> TargetedStopSnapshot? {
      guard !permanentlyInvalidatedStopOperations.contains(operation),
            let req = activeStopRequestsByOperation[operation],
            !consumedStopRequestIds.contains(req.requestId) else {
        return nil
      }
      return req.snapshot
    }

    func canSettleFirstFrameTargetedStop(forOperation operation: SubmitOperationKey) -> Bool {
      !permanentlyInvalidatedStopOperations.contains(operation) &&
        !everIssuedStopOperations.contains(operation) &&
        activeStopRequestsByOperation[operation] == nil
    }

    /// Invalidates the active one-time targeted stop request for `operation`.
    /// When `permanent` is `true` (route departure, regeneration, busy->idle->busy, missing segment,
    /// control replacement, next user turn, cancellation, or turn completion), no stop request can be
    /// re-issued for this `operation`.
    mutating func invalidateTargetedStopRequest(
      forOperation operation: SubmitOperationKey,
      permanent: Bool = true
    ) {
      if let req = activeStopRequestsByOperation.removeValue(forKey: operation) {
        consumedStopRequestIds.insert(req.requestId)
      }
      if permanent {
        permanentlyInvalidatedStopOperations.insert(operation)
      }
    }

    /// Atomically takes and invalidates (`取出并作废请求`) the single reusable one-time stop request
    /// on explicit user stop, returning the turn snapshot iff it still matches the live confirmed turn.
    mutating func consumeTargetedStopRequest(
      slot: SlotKey,
      formalThreadId: String,
      operation: SubmitOperationKey,
      currentSource: Source?,
      currentAccountGen: Int,
      evidenceProvider: SiteEvidenceProvider = .unknown
    ) -> TargetedStopSnapshot? {
      let wasTombstoned = permanentlyInvalidatedStopOperations.contains(operation)
      let removed = activeStopRequestsByOperation.removeValue(forKey: operation)
      permanentlyInvalidatedStopOperations.insert(operation)
      if let removed {
        consumedStopRequestIds.insert(removed.requestId)
      }
      guard !wasTombstoned,
            let req = removed,
            let currentSource,
            req.source == currentSource,
            req.slot == slot,
            req.snapshot.documentBinding == currentSource.document.uuidString,
            let confirmed = verifiedConfirmedBoundaryForTargetedStop(
              slot: slot,
              formalThreadId: formalThreadId,
              operation: operation,
              currentSource: currentSource,
              currentAccountGen: currentAccountGen,
              evidenceProvider: evidenceProvider
            ) else {
        return nil
      }
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      let expectedFirstAsst = confirmed.tailRole == "assistant" ? (confirmed.firstAssistantId ?? confirmed.tailId) : ""
      let expectedChain = confirmed.tailRole == "assistant" ? confirmed.assistantChainIds : []
      guard req.snapshot.formalThreadId == cleanTid,
            req.snapshot.pinnedUserId == confirmed.userId,
            req.snapshot.firstAssistantId == expectedFirstAsst,
            req.snapshot.assistantIds == expectedChain,
            req.snapshot.tailRowId == confirmed.tailId,
            req.snapshot.tailRowRole == confirmed.tailRole else {
        return nil
      }
      return req.snapshot
    }
  }

  // MARK: - Explicit Stop Action & Receipt State Machine

  struct TargetedStopSnapshot: Equatable, Codable {
    let requestId: String
    let documentBinding: String
    let accountId: String
    let groupId: String
    let topicEpoch: Int
    let sessionGen: Int
    let jobId: String
    let attemptSeq: Int
    let formalThreadId: String
    let baselineIds: [String]
    let pinnedUserId: String
    let firstAssistantId: String
    let assistantIds: [String]
    let tailRowId: String
    let tailRowRole: String
    let allowComposerStop: Bool
  }

  struct TargetedStopAuthorization: Equatable, Codable {
    let authorized: Bool
    let snapshot: TargetedStopSnapshot?
  }

  enum StopMode: String, Equatable, Decodable {
    case none
    case currentTurn = "current_turn"
    case abortStream = "abort_stream"
  }

  /// Resolves whether dedicated group WebViews are enabled on controller startup.
  /// Release builds pass `candidateBuildDefault: false` (default OFF per #1 unless
  /// `MUSE_SWITCHER_POC_GROUP_WEBVIEW` is `1`/`true`/`yes`); separate candidate builds
  /// pass `candidateBuildDefault: true` so ordinary launch (no mode argument, no env var)
  /// uses the verified dedicated view while `0`/`false`/`no` still explicitly disables it.
  static func resolveDefaultPocGroupWebViewEnabled(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    candidateBuildDefault: Bool
  ) -> Bool {
    if let raw = environment["MUSE_SWITCHER_POC_GROUP_WEBVIEW"]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased(),
       !raw.isEmpty {
      if raw == "1" || raw == "true" || raw == "yes" { return true }
      if raw == "0" || raw == "false" || raw == "no" { return false }
    }
    return candidateBuildDefault
  }

  /// Resolves P05b opt-in remote-stop mode gated on the controller's effective `pocEnabled`
  /// state rather than requiring `MUSE_SWITCHER_POC_GROUP_WEBVIEW=1` in the environment.
  static func resolveConfiguredPocStopMode(
    pocEnabled: Bool,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> StopMode {
    guard pocEnabled else { return .none }
    switch environment["MUSE_SWITCHER_POC_STOP_MODE"]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased() {
    case "current_turn": return .currentTurn
    case "abort_stream": return .abortStream
    default: return .none
    }
  }

  enum StopTarget: String, Equatable, Decodable {
    case unavailable, none, unscoped, ambiguous, currentTurn = "current_turn"
  }

  struct StopReceipt: Equatable, Decodable {
    let clicked: Bool
    let cancelledJobs: Int
    let target: StopTarget
    let mode: StopMode?
    let abortedStreams: Int?
  }

  static let unconfirmedStopMessageError = "已停止本地采集；远端停止未确认，旁聊可能仍在生成"
  static let unconfirmedStopNotice = "已停止本地采集，远端停止未确认，旁聊可能仍在生成"

  /// Transitions queued and active assistant messages in `groupId` to `"stopped"`
  /// with neutral unconfirmed remote wording for active PoC Muse turns, so
  /// missing or delayed receipts never leave a false "not clicked" or "stopped" claim.
  static func beginStop(groupId: String, pocEnabled: Bool, in chats: inout [GroupChatRecord]) -> String {
    guard let gIdx = chats.firstIndex(where: { $0.id == groupId }) else {
      return "已停止本轮群聊生成"
    }
    var hadActiveMuseTurn = false
    for i in chats[gIdx].messages.indices {
      let st = chats[gIdx].messages[i].status
      guard chats[gIdx].messages[i].role == "assistant",
            st == "queued" || st == "sending" || st == "streaming" else { continue }
      let isActiveMuse = chats[gIdx].messages[i].sender?.kind == "muse" && st != "queued"
      if isActiveMuse { hadActiveMuseTurn = true }
      chats[gIdx].messages[i].status = "stopped"
      chats[gIdx].messages[i].error = (pocEnabled && isActiveMuse) ? unconfirmedStopMessageError : nil
    }
    return (pocEnabled && hadActiveMuseTurn) ? unconfirmedStopNotice : "已停止本轮群聊生成"
  }

  /// Cancelled polling preserves only already-sampled reply text on a stopped
  /// message of the same turn generation, never overwriting or clearing `error`.
  static func preserveStoppedContent(
    groupId: String,
    messageId: String,
    content: String,
    expectedMsgGen: Int,
    generations: [String: Int],
    in chats: inout [GroupChatRecord]
  ) -> Bool {
    guard !content.isEmpty,
          (generations[messageId] ?? 0) == expectedMsgGen,
          let gIdx = chats.firstIndex(where: { $0.id == groupId }),
          let mIdx = chats[gIdx].messages.firstIndex(where: { $0.id == messageId }),
          chats[gIdx].messages[mIdx].status == "stopped" else {
      return false
    }
    guard chats[gIdx].messages[mIdx].content != content else { return false }
    chats[gIdx].messages[mIdx].content = content
    return true
  }

  /// Validates and applies an async stop receipt against the exact run, turn,
  /// and document source. Returns the updated group-level notice when applied
  /// (or `""` for valid diagnostic-only `.none` receipts), or `nil` if rejected.
  static func applyStopReceipt(
    _ receipt: StopReceipt,
    requestedMode: StopMode,
    groupId: String,
    messageId: String,
    expectedRunGen: Int,
    currentRunGen: Int?,
    expectedMsgGen: Int,
    generations: [String: Int],
    expectedSource: Source,
    currentSource: Source?,
    in chats: inout [GroupChatRecord]
  ) -> String? {
    guard currentRunGen == expectedRunGen,
          (generations[messageId] ?? 0) == expectedMsgGen,
          currentSource == expectedSource,
          (0...1).contains(receipt.cancelledJobs),
          let gIdx = chats.firstIndex(where: { $0.id == groupId }),
          let mIdx = chats[gIdx].messages.firstIndex(where: { $0.id == messageId }),
          chats[gIdx].messages[mIdx].status == "stopped" else {
      return nil
    }
    if let rowSender = chats[gIdx].messages[mIdx].sender,
       chats[gIdx].messages[(mIdx + 1)...].contains(where: { $0.role == "assistant" && $0.sender == rowSender }) {
      return nil
    }
    let aborted = receipt.abortedStreams ?? 0
    guard (0...1).contains(aborted) else { return nil }

    let detail: String
    switch requestedMode {
    case .none:
      guard !receipt.clicked, aborted == 0, receipt.mode == nil || receipt.mode == .none else { return nil }
      return ""
    case .currentTurn:
      guard receipt.mode == .currentTurn, !receipt.clicked || receipt.target == .currentTurn, aborted == 0 else {
        return nil
      }
      detail = receipt.clicked
        ? "已停止本地采集；已触发本轮停止控件（current_turn），服务端是否中断仍待刷新确认"
        : "已停止本地采集；未触发停止控件（target=\(receipt.target.rawValue)），远端旁聊可能仍在生成"
    case .abortStream:
      guard receipt.mode == .abortStream, !receipt.clicked else { return nil }
      detail = aborted == 1
        ? "已停止本地采集；已断开本轮浏览器流式请求（abort_stream），服务端是否中断仍待刷新确认"
        : "已停止本地采集；未断开任何请求（target=\(receipt.target.rawValue)），远端旁聊可能仍在生成"
    }

    chats[gIdx].messages[mIdx].error = detail
    return summarizeLatestRoundStopNotice(in: chats[gIdx].messages, fallback: detail)
  }

  private static func summarizeLatestRoundStopNotice(in messages: [GroupChatMessage], fallback: String) -> String {
    let lastUserIdx = messages.lastIndex(where: { $0.role == "user" })
    let slice = lastUserIdx.map { Array(messages[($0 + 1)...]) } ?? messages
    let stoppedMuse = slice.filter {
      $0.role == "assistant" && $0.sender?.kind == "muse" && $0.status == "stopped" && $0.error != nil
    }
    guard stoppedMuse.count > 1 else { return fallback }
    var triggered = 0
    var pending = 0
    for m in stoppedMuse {
      let err = m.error ?? ""
      if err == unconfirmedStopMessageError {
        pending += 1
      } else if err.contains("已触发本轮停止控件") || err.contains("已断开本轮浏览器流式请求") {
        triggered += 1
      }
    }
    if pending > 0 {
      return triggered > 0
        ? "已停止本地采集；部分旁聊已尝试远端停止，其余远端状态仍待确认"
        : unconfirmedStopNotice
    }
    if triggered == 0 {
      return "已停止本地采集；未触发远端停止，远端旁聊可能仍在生成"
    }
    return "已停止本地采集；\(triggered)/\(stoppedMuse.count) 个旁聊已尝试远端停止，服务端是否中断仍待刷新确认"
  }

  // MARK: - Coalescing Cold Recovery Verification Queue

  struct RecoveryQueue {
    struct Ticket: Equatable {
      let accountId: String
      let generation: Int
      let attempt: Int
      let notBefore: ContinuousClock.Instant
    }

    enum Step: Equatable {
      case empty
      case run(Ticket)
      case waitUntil(ContinuousClock.Instant)
    }

    static let maxAttempts = 3

    private var order: [String] = []
    private var byAccount: [String: Ticket] = [:]
    private var inFlight: [String: Ticket] = [:]
    private var cooldowns: [String: (generation: Int, notBefore: ContinuousClock.Instant)] = [:]
    private(set) var draining = false

    var isEmpty: Bool { byAccount.isEmpty && inFlight.isEmpty }

    func ticket(for accountId: String) -> Ticket? {
      byAccount[accountId] ?? inFlight[accountId]
    }

    func isInFlight(accountId: String, generation: Int? = nil) -> Bool {
      guard let active = inFlight[accountId] else { return false }
      return generation == nil || active.generation == generation
    }

    /// Enqueues or supersedes an account's cold recovery check by generation.
    /// Coalesces with both queued and currently executing checks of the same
    /// (or newer) generation, and preserves any active same-generation cooldown.
    @discardableResult
    mutating func enqueue(accountId: String, generation: Int, now: ContinuousClock.Instant = .now) -> Bool {
      if let active = inFlight[accountId] {
        guard generation > active.generation else { return false }
        inFlight.removeValue(forKey: accountId)
      }
      if let existing = byAccount[accountId] {
        guard generation > existing.generation else { return false }
        cooldowns.removeValue(forKey: accountId)
        byAccount[accountId] = Ticket(accountId: accountId, generation: generation, attempt: 0, notBefore: now)
        return true
      }
      let effectiveNotBefore: ContinuousClock.Instant
      if let cd = cooldowns[accountId] {
        if cd.generation == generation {
          effectiveNotBefore = cd.notBefore > now ? cd.notBefore : now
        } else if generation < cd.generation {
          return false
        } else {
          cooldowns.removeValue(forKey: accountId)
          effectiveNotBefore = now
        }
      } else {
        effectiveNotBefore = now
      }
      if !order.contains(accountId) {
        order.append(accountId)
      }
      byAccount[accountId] = Ticket(
        accountId: accountId,
        generation: generation,
        attempt: 0,
        notBefore: effectiveNotBefore
      )
      return true
    }

    mutating func discard(accountId: String, throughGeneration: Int? = nil) {
      if let active = inFlight[accountId] {
        if throughGeneration == nil || active.generation <= throughGeneration! {
          inFlight.removeValue(forKey: accountId)
        }
      }
      if let cd = cooldowns[accountId] {
        if throughGeneration == nil || cd.generation <= throughGeneration! {
          cooldowns.removeValue(forKey: accountId)
        }
      }
      if let existing = byAccount[accountId] {
        if let maxGen = throughGeneration, existing.generation > maxGen { return }
        byAccount.removeValue(forKey: accountId)
        order.removeAll { $0 == accountId }
      }
    }

    mutating func finishInFlight(
      _ ticket: Ticket,
      cooldownUntil: ContinuousClock.Instant? = nil
    ) {
      if let cooldownUntil {
        if let cur = cooldowns[ticket.accountId], cur.generation == ticket.generation {
          if cooldownUntil > cur.notBefore {
            cooldowns[ticket.accountId] = (ticket.generation, cooldownUntil)
          }
        } else if cooldowns[ticket.accountId] == nil || cooldowns[ticket.accountId]!.generation <= ticket.generation {
          cooldowns[ticket.accountId] = (ticket.generation, cooldownUntil)
        }
      }
      if inFlight[ticket.accountId] == ticket {
        inFlight.removeValue(forKey: ticket.accountId)
      }
    }

    mutating func beginDrain() -> Bool {
      guard !draining, !byAccount.isEmpty else { return false }
      draining = true
      return true
    }

    mutating func nextStep(
      now: ContinuousClock.Instant = .now,
      isStillNeeded: (Ticket) -> Bool
    ) -> Step {
      var staleIds: [String] = []
      var chosenId: String? = nil
      var earliestWait: ContinuousClock.Instant? = nil

      for id in order {
        guard let t = byAccount[id] else { continue }
        if !isStillNeeded(t) {
          staleIds.append(id)
          continue
        }
        if t.notBefore <= now {
          chosenId = id
          break
        }
        if let cur = earliestWait {
          if t.notBefore < cur { earliestWait = t.notBefore }
        } else {
          earliestWait = t.notBefore
        }
      }

      if !staleIds.isEmpty {
        for id in staleIds { byAccount.removeValue(forKey: id) }
        let staleSet = Set(staleIds)
        order.removeAll { staleSet.contains($0) || byAccount[$0] == nil }
      }

      if let id = chosenId, let t = byAccount.removeValue(forKey: id) {
        order.removeAll { $0 == id }
        inFlight[id] = t
        return .run(t)
      }
      if let deadline = earliestWait {
        return .waitUntil(deadline)
      }
      order.removeAll()
      draining = false
      return .empty
    }

    @discardableResult
    mutating func scheduleRetry(
      for ticket: Ticket,
      retryAt: ContinuousClock.Instant,
      currentGeneration: Int,
      stillAwaitingRecovery: Bool,
      hasWarmView: Bool
    ) -> Bool {
      if inFlight[ticket.accountId] == ticket {
        inFlight.removeValue(forKey: ticket.accountId)
      }
      if currentGeneration == ticket.generation {
        if let cur = cooldowns[ticket.accountId], cur.generation == ticket.generation {
          if retryAt > cur.notBefore {
            cooldowns[ticket.accountId] = (ticket.generation, retryAt)
          }
        } else {
          cooldowns[ticket.accountId] = (ticket.generation, retryAt)
        }
      }
      guard stillAwaitingRecovery, !hasWarmView,
            currentGeneration == ticket.generation,
            ticket.attempt + 1 < Self.maxAttempts,
            byAccount[ticket.accountId] == nil,
            inFlight[ticket.accountId] == nil else {
        return false
      }
      if !order.contains(ticket.accountId) {
        order.append(ticket.accountId)
      }
      byAccount[ticket.accountId] = Ticket(
        accountId: ticket.accountId,
        generation: ticket.generation,
        attempt: ticket.attempt + 1,
        notBefore: retryAt
      )
      return true
    }
  }
}
