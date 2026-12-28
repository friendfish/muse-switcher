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

  /// Retire only outstanding turns of this account, including jobs which
  /// have not acquired a dedicated view. Return ids for removing live handles.
  static func retireTurns(for account: String, in chats: inout [GroupChatRecord],
                          generations: inout [String: Int]) -> [String] {
    var retired: [String] = []
    for g in chats.indices {
      for i in chats[g].messages.indices {
        let message = chats[g].messages[i]
        guard message.role == "assistant", message.sender == MemberKey(kind: "muse", id: account),
              ["queued", "sending", "streaming"].contains(message.status) else { continue }
        chats[g].messages[i].status = "error"
        chats[g].messages[i].error = "账号会话已失效，已停止本地采集。远端旁聊可能仍在生成"
        generations[message.id, default: 0] += 1
        retired.append(message.id)
      }
    }
    return retired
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
