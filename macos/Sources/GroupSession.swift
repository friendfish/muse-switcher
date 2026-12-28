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

  func source(view: AnyObject, document: UUID) -> Source {
    Source(view: ObjectIdentifier(view), document: document, generation: generation)
  }

  enum Change {
    case expiry, configuration, replacement
  }

  /// A configuration edit revokes independently, but can't prove a login.
  /// Changed login data needs verification even after a previously healthy session.
  mutating func revoke(_ change: Change) -> Bool {
    if change == .expiry && awaitingRecovery { return false }
    generation += 1
    if change != .configuration { awaitingRecovery = true }
    return true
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
    return true
  }
}
