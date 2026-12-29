import Foundation

/// An account generation owns its group jobs. A document owns only the observations
/// made on that page. Neither wall-clock timestamps nor cached UI state prove recovery.
struct GroupSession {
  struct Source: Equatable {
    let view: ObjectIdentifier
    let document: UUID
    let generation: Int
  }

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

    struct ConfirmedBoundary: Equatable {
      let jobId: String
      let userId: String
      let firstAssistantId: String?
      let tailId: String
      let tailRole: String

      var requiredBaselineIds: [String] {
        var out: [String] = []
        for candidate in [userId, firstAssistantId ?? "", tailId] {
          let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
          if !clean.isEmpty && !out.contains(clean) {
            out.append(clean)
          }
        }
        return out
      }
    }

    struct PendingAttempt: Equatable {
      let jobId: String
      let attemptSeq: Int
      let sessionGen: Int
      var baselineIds: [String]
      var knownEmptyThread: Bool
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
      let jobId: String
      let attemptSeq: Int
      let sessionGen: Int
      let beforeThreadId: String?
      var observedUserId: String?
      var observedFirstAssistantId: String?
      var observedTailId: String?
      var observedTailRole: String?
    }

    private struct RuntimeLease: Equatable {
      let accountId: String
      let slot: SlotKey
      let jobId: String
      let attemptSeq: Int
      let sendSource: Source
      var exclusiveViewUnbroken: Bool
    }

    enum PageObservation: Equatable {
      case revokedBeforeSubmit
      case confirmedUserTurn(userId: String, firstAssistantId: String? = nil, tailRowId: String, tailRowRole: String, threadId: String?)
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

    private var topicEpochsByGroup: [String: Int] = [:]
    private var threadsByKey: [FormalThreadKey: FormalThreadState] = [:]
    private var placeholderBySlot: [SlotKey: PlaceholderCreate] = [:]
    // Runtime-only execution leases: never persisted to disk, never survive reload/revocation/restart.
    private var runtimeLeases: [String: RuntimeLease] = [:]
    private var jobLockedThread: [String: FormalThreadKey] = [:]

    init(restoring snapshot: GroupThreadLedgerSnapshot = .empty(), existingGroups: [GroupChatRecord] = []) {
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
            tailRole: $0.tailRole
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
          jobId: ph.jobId,
          attemptSeq: ph.attemptSeq,
          sessionGen: ph.sessionGen,
          beforeThreadId: ph.beforeThreadId,
          observedUserId: ph.observedUserId,
          observedFirstAssistantId: ph.observedFirstAssistantId,
          observedTailId: ph.observedTailId,
          observedTailRole: ph.observedTailRole
        )
      }
      for g in existingGroups {
        let epoch = topicEpochsByGroup[g.id] ?? 0
        for b in g.threadBindings where b.member.kind == "muse" {
          guard let tid = Self.formalThreadId(fromUrlOrPath: b.threadUrl) else { continue }
          let key = FormalThreadKey(accountId: b.member.id, threadId: tid)
          let slot = SlotKey(accountId: b.member.id, groupId: g.id, topicEpoch: epoch)
          if threadsByKey[key] == nil && activeFormalThreadId(for: slot) == nil && placeholderBySlot[slot] == nil {
            threadsByKey[key] = FormalThreadState(
              ownerGroupId: g.id,
              ownerTopicEpoch: epoch,
              retired: false,
              confirmedBoundary: nil,
              pendingAttempt: nil
            )
          }
        }
      }
    }

    func snapshot() -> GroupThreadLedgerSnapshot {
      let persistedThreads = threadsByKey
        .sorted { ($0.key.accountId, $0.key.threadId) < ($1.key.accountId, $1.key.threadId) }
        .map { key, state in
          PersistedFormalThreadRecord(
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
                tailRole: $0.tailRole
              )
            },
            pendingAttempt: state.pendingAttempt.map {
              PersistedPendingAttempt(
                jobId: $0.jobId,
                attemptSeq: $0.attemptSeq,
                sessionGen: $0.sessionGen,
                baselineIds: $0.baselineIds,
                knownEmptyThread: $0.knownEmptyThread
              )
            }
          )
        }
      let persistedPlaceholders = placeholderBySlot
        .sorted { ($0.key.accountId, $0.key.groupId, $0.key.topicEpoch) < ($1.key.accountId, $1.key.groupId, $1.key.topicEpoch) }
        .map { _, ph in
          PersistedPlaceholderCreateRecord(
            accountId: ph.slot.accountId,
            groupId: ph.slot.groupId,
            topicEpoch: ph.slot.topicEpoch,
            jobId: ph.jobId,
            attemptSeq: ph.attemptSeq,
            sessionGen: ph.sessionGen,
            beforeThreadId: ph.beforeThreadId,
            observedUserId: ph.observedUserId,
            observedFirstAssistantId: ph.observedFirstAssistantId,
            observedTailId: ph.observedTailId,
            observedTailRole: ph.observedTailRole
          )
        }
      return GroupThreadLedgerSnapshot(
        topicEpochs: topicEpochsByGroup,
        threads: persistedThreads,
        placeholders: persistedPlaceholders
      )
    }

    private func leaseKey(_ jobId: String, _ attemptSeq: Int) -> String {
      "\(jobId)#\(attemptSeq)"
    }

    private static func mergeOrderedIds(_ first: [String], _ second: [String]) -> [String] {
      var out: [String] = []
      for raw in first + second {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty && !out.contains(clean) {
          out.append(clean)
        }
      }
      return out
    }

    func topicEpoch(forGroup groupId: String) -> Int {
      topicEpochsByGroup[groupId] ?? 0
    }

    @discardableResult
    mutating func advanceTopicEpoch(
      forGroup groupId: String,
      persist: (GroupThreadLedgerSnapshot) -> Bool = { _ in true }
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
      for (lk, var lease) in runtimeLeases where lease.slot.groupId == groupId && lease.slot.topicEpoch <= oldEpoch {
        lease.exclusiveViewUnbroken = false
        runtimeLeases.removeValue(forKey: lk)
      }
      guard persist(snapshot()) else {
        topicEpochsByGroup = prevTopics
        threadsByKey = prevThreads
        placeholderBySlot = prevPlaceholders
        return false
      }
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

    func confirmedTurn(forSlot slot: SlotKey, formalThreadId: String, jobId: String) -> ConfirmedBoundary? {
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let state = threadsByKey[FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)],
            !state.retired,
            state.ownerGroupId == slot.groupId,
            state.ownerTopicEpoch == slot.topicEpoch,
            let b = state.confirmedBoundary,
            b.jobId == jobId else { return nil }
      return b
    }

    func isExclusiveLeaseIntact(jobId: String, attemptSeq: Int, currentSource: Source?, currentAccountGen: Int, expectedSessionGen: Int) -> Bool {
      guard let currentSource,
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
    }

    mutating func noteViewNavigation(accountId: String) {
      for (k, var lease) in runtimeLeases where lease.accountId == accountId {
        lease.exclusiveViewUnbroken = false
        runtimeLeases[k] = lease
      }
    }

    /// Revokes runtime execution leases when an account generation changes
    /// (configuration edit, expiry, cookie replacement) WITHOUT discarding
    /// persisted formal-thread ownership, confirmed boundaries, or unsettled pending markers.
    mutating func revokeRuntimeExecution(forAccount accountId: String) {
      runtimeLeases = runtimeLeases.filter { $0.value.accountId != accountId }
    }

    /// Discards an account's records ONLY when the account itself is deleted.
    mutating func discardAccount(_ accountId: String) {
      threadsByKey = threadsByKey.filter { $0.key.accountId != accountId }
      placeholderBySlot = placeholderBySlot.filter { $0.key.accountId != accountId }
      runtimeLeases = runtimeLeases.filter { $0.value.accountId != accountId }
      jobLockedThread = jobLockedThread.filter { $0.value.accountId != accountId }
    }

    /// Retires a deleted group's threads so another group on the same account
    /// can never adopt the deleted group's formal thread ID.
    mutating func retireGroup(_ groupId: String) {
      topicEpochsByGroup.removeValue(forKey: groupId)
      placeholderBySlot = placeholderBySlot.filter { $0.key.groupId != groupId }
      runtimeLeases = runtimeLeases.filter { $0.value.slot.groupId != groupId }
      for (k, var state) in threadsByKey where state.ownerGroupId == groupId {
        state.retired = true
        state.pendingAttempt = nil
        threadsByKey[k] = state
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

    mutating func verifyOrBindFormalThread(
      slot: SlotKey,
      threadId: String,
      mainChatThreadIds: Set<String> = [],
      persist: ((GroupThreadLedgerSnapshot) -> Bool)? = nil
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
      if let persist, !persist(snapshot()) {
        threadsByKey = prevThreads
        return false
      }
      return true
    }

    mutating func checkBeforeSend(
      slot: SlotKey,
      boundFormalThreadId: String?,
      mainChatThreadIds: Set<String> = []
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
        if !verifyOrBindFormalThread(slot: slot, threadId: cleanRequested, mainChatThreadIds: mainChatThreadIds) {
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
        return .allow(
          formalThreadId: tid,
          priorRowId: state.confirmedBoundary?.tailId ?? "",
          priorRowRole: state.confirmedBoundary?.tailRole ?? "",
          requiredBaselineIds: state.confirmedBoundary?.requiredBaselineIds ?? []
        )
      }
      return .allow(formalThreadId: nil, priorRowId: "", priorRowRole: "", requiredBaselineIds: [])
    }

    mutating func applyFormalReconciliation(
      slot: SlotKey,
      formalThreadId: String,
      jobId: String,
      observation: PageObservation,
      currentSource: Source?,
      currentAccountGen: Int,
      persist: (GroupThreadLedgerSnapshot) -> Bool = { _ in true }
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
      switch observation {
      case .revokedBeforeSubmit:
        guard let currentSource,
              pending.sessionGen == currentAccountGen,
              let lease = runtimeLeases[leaseKey(pending.jobId, pending.attemptSeq)],
              lease.sendSource == currentSource else {
          return .blockedUnsettled
        }
        state.pendingAttempt = nil
        threadsByKey[key] = state
        guard persist(snapshot()) else {
          threadsByKey = prevThreads
          return .blockedUnsettled
        }
        runtimeLeases.removeValue(forKey: leaseKey(pending.jobId, pending.attemptSeq))
        return .allow(
          formalThreadId: cleanTid,
          priorRowId: state.confirmedBoundary?.tailId ?? "",
          priorRowRole: state.confirmedBoundary?.tailRole ?? "",
          requiredBaselineIds: state.confirmedBoundary?.requiredBaselineIds ?? []
        )

      case .confirmedUserTurn(let userId, let firstAssistantId, let tailRowId, let tailRowRole, let observedTid):
        let cleanObsTid = (observedTid ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanObsTid == cleanTid else {
          return .blockedUnsettled
        }
        let cleanUser = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbiddenIds = Set(Self.mergeOrderedIds(pending.baselineIds, state.confirmedBoundary?.requiredBaselineIds ?? []))
        guard !cleanUser.isEmpty, !forbiddenIds.contains(cleanUser) else {
          return .blockedUnsettled
        }
        let cleanTail = tailRowId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFirstAsst = (firstAssistantId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let tailIsAsst = tailRowRole == "assistant" && !cleanTail.isEmpty && cleanTail != cleanUser && !forbiddenIds.contains(cleanTail)
        if !cleanFirstAsst.isEmpty && forbiddenIds.contains(cleanFirstAsst) {
          return .blockedUnsettled
        }
        let effTailId = tailIsAsst ? cleanTail : cleanUser
        let effTailRole = tailIsAsst ? "assistant" : "user"
        let effFirstAsst: String? = tailIsAsst ? (cleanFirstAsst.isEmpty ? cleanTail : cleanFirstAsst) : nil
        let boundary = ConfirmedBoundary(
          jobId: pending.jobId,
          userId: cleanUser,
          firstAssistantId: effFirstAsst,
          tailId: effTailId,
          tailRole: effTailRole
        )
        state.confirmedBoundary = boundary
        state.pendingAttempt = nil
        threadsByKey[key] = state
        guard persist(snapshot()) else {
          threadsByKey = prevThreads
          return .blockedUnsettled
        }
        jobLockedThread[pending.jobId] = key
        runtimeLeases.removeValue(forKey: leaseKey(pending.jobId, pending.attemptSeq))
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

    /// Reconciles an unsettled placeholder (`/c/new`) creation attempt.
    /// Never adopts a formal thread ID from whatever page is currently open:
    /// only an unbroken same-document pre-submit revocation can release the marker.
    mutating func applyPlaceholderReconciliation(
      slot: SlotKey,
      jobId: String,
      observation: PageObservation,
      currentSource: Source?,
      currentAccountGen: Int,
      persist: (GroupThreadLedgerSnapshot) -> Bool = { _ in true }
    ) -> PreSendDecision {
      guard let ph = placeholderBySlot[slot], ph.jobId == jobId else {
        return .blockedUnsettled
      }
      guard observation == .revokedBeforeSubmit,
            ph.observedUserId == nil,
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
      guard persist(snapshot()) else {
        placeholderBySlot = prevPlaceholders
        return .blockedUnsettled
      }
      runtimeLeases.removeValue(forKey: leaseKey(ph.jobId, ph.attemptSeq))
      return .allow(formalThreadId: nil, priorRowId: "", priorRowRole: "", requiredBaselineIds: [])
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
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      let prevThreads = threadsByKey
      guard verifyOrBindFormalThread(slot: slot, threadId: cleanTid, mainChatThreadIds: mainChatThreadIds) else {
        threadsByKey = prevThreads
        return false
      }
      let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)
      guard var state = threadsByKey[key] else {
        threadsByKey = prevThreads
        return false
      }
      if let existingPending = state.pendingAttempt, existingPending.jobId != jobId {
        threadsByKey = prevThreads
        return false
      }
      let mergedBase = Self.mergeOrderedIds(state.confirmedBoundary?.requiredBaselineIds ?? [], baselineIds)
      state.pendingAttempt = PendingAttempt(
        jobId: jobId,
        attemptSeq: attemptSeq,
        sessionGen: sessionGen,
        baselineIds: mergedBase,
        knownEmptyThread: knownEmptyThread && mergedBase.isEmpty && state.confirmedBoundary == nil
      )
      threadsByKey[key] = state
      guard persist(snapshot()) else {
        threadsByKey = prevThreads
        return false
      }
      if let sendSource {
        runtimeLeases[leaseKey(jobId, attemptSeq)] = RuntimeLease(
          accountId: slot.accountId,
          slot: slot,
          jobId: jobId,
          attemptSeq: attemptSeq,
          sendSource: sendSource,
          exclusiveViewUnbroken: true
        )
      }
      return true
    }

    mutating func beginPlaceholderSendAttempt(
      slot: SlotKey,
      jobId: String,
      attemptSeq: Int,
      sessionGen: Int,
      beforeThreadId: String?,
      sendSource: Source?,
      persist: (GroupThreadLedgerSnapshot) -> Bool
    ) -> Bool {
      guard activeFormalThreadId(for: slot) == nil else { return false }
      if let existing = placeholderBySlot[slot], (existing.jobId != jobId || existing.observedUserId != nil) {
        return false
      }
      let prevPlaceholders = placeholderBySlot
      let cleanBefore = beforeThreadId?.trimmingCharacters(in: .whitespacesAndNewlines)
      placeholderBySlot[slot] = PlaceholderCreate(
        slot: slot,
        jobId: jobId,
        attemptSeq: attemptSeq,
        sessionGen: sessionGen,
        beforeThreadId: (cleanBefore?.isEmpty == false) ? cleanBefore : nil,
        observedUserId: nil,
        observedFirstAssistantId: nil,
        observedTailId: nil,
        observedTailRole: nil
      )
      guard persist(snapshot()) else {
        placeholderBySlot = prevPlaceholders
        return false
      }
      if let sendSource {
        runtimeLeases[leaseKey(jobId, attemptSeq)] = RuntimeLease(
          accountId: slot.accountId,
          slot: slot,
          jobId: jobId,
          attemptSeq: attemptSeq,
          sendSource: sendSource,
          exclusiveViewUnbroken: true
        )
      }
      return true
    }

    @discardableResult
    mutating func revokeExplicitlyUnsubmitted(
      slot: SlotKey,
      formalThreadId: String?,
      jobId: String,
      attemptSeq: Int,
      persist: (GroupThreadLedgerSnapshot) -> Bool = { _ in true }
    ) -> Bool {
      runtimeLeases.removeValue(forKey: leaseKey(jobId, attemptSeq))
      let cleanTid = formalThreadId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if !cleanTid.isEmpty {
        let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)
        guard var state = threadsByKey[key],
              !state.retired,
              state.ownerGroupId == slot.groupId,
              state.ownerTopicEpoch == slot.topicEpoch,
              let pending = state.pendingAttempt,
              pending.jobId == jobId,
              pending.attemptSeq == attemptSeq else {
          return false
        }
        let prevThreads = threadsByKey
        state.pendingAttempt = nil
        threadsByKey[key] = state
        guard persist(snapshot()) else {
          threadsByKey = prevThreads
          return false
        }
        return true
      }
      guard let ph = placeholderBySlot[slot],
            ph.jobId == jobId,
            ph.attemptSeq == attemptSeq,
            ph.observedUserId == nil else {
        return false
      }
      let prevPlaceholders = placeholderBySlot
      placeholderBySlot.removeValue(forKey: slot)
      guard persist(snapshot()) else {
        placeholderBySlot = prevPlaceholders
        return false
      }
      return true
    }

    @discardableResult
    mutating func updateFormalSubmittedBaseline(
      slot: SlotKey,
      formalThreadId: String,
      jobId: String,
      attemptSeq: Int,
      baselineIds: [String],
      persist: (GroupThreadLedgerSnapshot) -> Bool = { _ in true }
    ) -> Bool {
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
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
      let prevThreads = threadsByKey
      pending.baselineIds = Self.mergeOrderedIds(state.confirmedBoundary?.requiredBaselineIds ?? [], Self.mergeOrderedIds(pending.baselineIds, baselineIds))
      if !pending.baselineIds.isEmpty {
        pending.knownEmptyThread = false
      }
      state.pendingAttempt = pending
      threadsByKey[key] = state
      guard persist(snapshot()) else {
        threadsByKey = prevThreads
        return false
      }
      return true
    }

    /// Records user/assistant row IDs observed while a live creation turn is still
    /// on a placeholder path (`/c/new`), enforcing strict monotonicity while keeping
    /// the placeholder creation association pending until a formal thread ID is proven.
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
      persist: (GroupThreadLedgerSnapshot) -> Bool = { _ in true }
    ) -> Bool {
      let cleanUser = pinnedUserId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanUser.isEmpty,
            var ph = placeholderBySlot[slot],
            ph.jobId == jobId,
            isExclusiveLeaseIntact(
              jobId: ph.jobId,
              attemptSeq: ph.attemptSeq,
              currentSource: currentSource,
              currentAccountGen: currentAccountGen,
              expectedSessionGen: ph.sessionGen
            ) else {
        return false
      }
      if let prevUser = ph.observedUserId, prevUser != cleanUser {
        return false
      }
      let cleanTail = tailRowId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanFirstAsst = (firstAssistantId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let incomingIsAsst = tailRowRole == "assistant" && !cleanTail.isEmpty && cleanTail != cleanUser
      if ph.observedTailRole == "assistant" && !incomingIsAsst {
        return false
      }
      let effFirstAsst: String? = incomingIsAsst ? (cleanFirstAsst.isEmpty ? cleanTail : cleanFirstAsst) : nil
      if let prevFirst = ph.observedFirstAssistantId, effFirstAsst != prevFirst {
        return false
      }
      let nextPh = PlaceholderCreate(
        slot: slot,
        jobId: ph.jobId,
        attemptSeq: ph.attemptSeq,
        sessionGen: ph.sessionGen,
        beforeThreadId: ph.beforeThreadId,
        observedUserId: cleanUser,
        observedFirstAssistantId: effFirstAsst ?? ph.observedFirstAssistantId,
        observedTailId: incomingIsAsst ? cleanTail : cleanUser,
        observedTailRole: incomingIsAsst ? "assistant" : "user"
      )
      if nextPh == ph { return true }
      let prevPlaceholders = placeholderBySlot
      ph = nextPh
      placeholderBySlot[slot] = ph
      guard persist(snapshot()) else {
        placeholderBySlot = prevPlaceholders
        return false
      }
      return true
    }

    /// Promotes an active placeholder creation (`/c/new`) to a formal thread binding
    /// ONLY when the live creation lease in the exact same document is unbroken and
    /// the formal thread ID is unclaimed and excluded from main chat & other groups.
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
      persist: (GroupThreadLedgerSnapshot) -> Bool = { _ in true }
    ) -> Bool {
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanUser = pinnedUserId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanUser.isEmpty,
            let ph = placeholderBySlot[slot],
            ph.jobId == jobId,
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
      if let prevUser = ph.observedUserId, prevUser != cleanUser {
        return false
      }
      let cleanTail = tailRowId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanFirstAsst = (firstAssistantId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let incomingIsAsst = tailRowRole == "assistant" && !cleanTail.isEmpty && cleanTail != cleanUser
      if ph.observedTailRole == "assistant" && !incomingIsAsst {
        return false
      }
      let effFirstAsst: String? = incomingIsAsst ? (cleanFirstAsst.isEmpty ? cleanTail : cleanFirstAsst) : nil
      if let prevFirst = ph.observedFirstAssistantId, effFirstAsst != prevFirst {
        return false
      }
      let key = FormalThreadKey(accountId: slot.accountId, threadId: cleanTid)
      let boundary = ConfirmedBoundary(
        jobId: jobId,
        userId: cleanUser,
        firstAssistantId: effFirstAsst ?? ph.observedFirstAssistantId,
        tailId: incomingIsAsst ? cleanTail : cleanUser,
        tailRole: incomingIsAsst ? "assistant" : "user"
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
      guard persist(snapshot()) else {
        threadsByKey = prevThreads
        placeholderBySlot = prevPlaceholders
        return false
      }
      jobLockedThread[jobId] = key
      runtimeLeases.removeValue(forKey: leaseKey(ph.jobId, ph.attemptSeq))
      return true
    }

    /// Settles and monotonically updates the confirmed turn boundary on a formal thread.
    /// Rejects any user-row swap, assistant-row swap, thread swap, or assistant -> user tail regression.
    @discardableResult
    mutating func notePollConfirmed(
      slot: SlotKey,
      formalThreadId: String,
      jobId: String,
      pinnedUserId: String,
      firstAssistantId: String? = nil,
      tailRowId: String,
      tailRowRole: String,
      persist: (GroupThreadLedgerSnapshot) -> Bool = { _ in true }
    ) -> Bool {
      let cleanTid = formalThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanUser = pinnedUserId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !Self.isPlaceholderSegment(cleanTid), !cleanUser.isEmpty, !jobId.isEmpty else {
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
      let cleanTail = tailRowId.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanFirstAsst = (firstAssistantId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let incomingIsAsst = tailRowRole == "assistant" && !cleanTail.isEmpty && cleanTail != cleanUser
      let effFirstAsst: String? = incomingIsAsst ? (cleanFirstAsst.isEmpty ? cleanTail : cleanFirstAsst) : nil
      let effTailId = incomingIsAsst ? cleanTail : cleanUser
      let effTailRole = incomingIsAsst ? "assistant" : "user"

      if let pending = state.pendingAttempt {
        guard pending.jobId == jobId else { return false }
        let baseSet = Set(pending.baselineIds)
        if baseSet.contains(cleanUser) { return false }
        if incomingIsAsst && (baseSet.contains(effTailId) || (effFirstAsst != nil && baseSet.contains(effFirstAsst!))) {
          return false
        }
      }

      if let prev = state.confirmedBoundary {
        if prev.jobId == jobId {
          guard cleanUser == prev.userId else { return false }
          if prev.tailRole == "assistant" && !incomingIsAsst {
            return false
          }
          if let lockedFirst = prev.firstAssistantId, effFirstAsst != lockedFirst {
            return false
          }
        } else {
          let prevIds = Set(prev.requiredBaselineIds)
          if prevIds.contains(cleanUser) { return false }
          if incomingIsAsst && (prevIds.contains(effTailId) || (effFirstAsst != nil && prevIds.contains(effFirstAsst!))) {
            return false
          }
        }
      }

      let nextBoundary = ConfirmedBoundary(
        jobId: jobId,
        userId: cleanUser,
        firstAssistantId: effFirstAsst,
        tailId: effTailId,
        tailRole: effTailRole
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
      guard persist(snapshot()) else {
        threadsByKey = prevThreads
        return false
      }
      jobLockedThread[jobId] = key
      if let clearedPending {
        runtimeLeases.removeValue(forKey: leaseKey(clearedPending.jobId, clearedPending.attemptSeq))
      }
      return true
    }
  }

  // MARK: - Explicit Stop Action & Receipt State Machine

  enum StopMode: String, Equatable, Decodable {
    case none
    case currentTurn = "current_turn"
    case abortStream = "abort_stream"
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
