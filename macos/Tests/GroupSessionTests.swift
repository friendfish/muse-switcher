import Foundation

/// Account transitions and synthetic store round trips. Native view callbacks and feature-flag routing live in AppController.
@main
enum GroupSessionTests {
  private struct Failure: Error {
    let line: Int
  }

  private static func check(_ condition: Bool, line: Int = #line) throws {
    if !condition { throw Failure(line: line) }
  }

  static func main() {
    var total = 0
    var failed = 0
    func test(_ name: String, _ body: () throws -> Void) {
      total += 1
      do {
        try body()
        print("PASS \(name)")
      } catch {
        failed += 1
        print("FAIL \(name) \(error)")
      }
    }

    let view = NSObject()
    let document = UUID()

    test("alternating foreground and background reports revoke once") {
      var session = GroupSession()
      try check(session.generation == 0 && !session.awaitingRecovery)
      // Both observers report automatic expiry through the same entry point.
      try check(session.revoke(.expiry))
      let foreground = session.source(view: view, document: document)
      let backgroundView = NSObject()
      let background = session.source(view: backgroundView, document: UUID())
      for observer in [background, foreground, background] {
        try check(!session.recover(started: observer, current: observer, verified: false))
        try check(!session.revoke(.expiry))
        try check(session.generation == 1 && session.awaitingRecovery)
      }
      let current = session.source(view: view, document: document)
      try check(session.recover(started: foreground, current: current, verified: true))
      try check(session.generation == 1 && !session.awaitingRecovery)
    }

    test("verified recovery allows a second expiry without reviving the first generation") {
      var session = GroupSession()
      try check(session.revoke(.expiry))
      let proof = session.source(view: view, document: document)
      try check(session.recover(started: proof, current: proof, verified: true))
      try check(!session.recover(started: proof, current: proof, verified: true))
      try check(session.revoke(.expiry))
      try check(!session.recover(started: proof, current: proof, verified: true))
      try check(!session.revoke(.expiry))
      try check(session.generation == 2 && session.awaitingRecovery)
    }

    test("a request started before revocation stays stale on the same page") {
      var session = GroupSession()
      let old = session.source(view: view, document: document)
      try check(session.revoke(.expiry))
      let current = session.source(view: view, document: document)
      try check(old.generation == 0 && current.generation == 1)
      try check(!session.recover(started: old, current: current, verified: true))
      try check(!session.recover(started: old, current: old, verified: true))
      try check(session.awaitingRecovery)
      try check(session.recover(started: current, current: current, verified: true))
    }

    test("a new document in the same view rejects the old response") {
      var session = GroupSession()
      try check(session.revoke(.expiry))
      let started = session.source(view: view, document: document)
      let reloaded = session.source(view: view, document: UUID())
      try check(!session.recover(started: started, current: reloaded, verified: true))
      try check(session.generation == 1 && session.awaitingRecovery)
      try check(session.recover(started: reloaded, current: reloaded, verified: true))
    }

    test("a removed or replaced view cannot supply recovery") {
      var session = GroupSession()
      try check(session.revoke(.expiry))
      let started = session.source(view: view, document: document)
      let replacement = NSObject()
      let current = session.source(view: replacement, document: document)
      try check(!session.recover(started: started, current: nil, verified: true))
      try check(!session.recover(started: started, current: current, verified: true))
      try check(session.generation == 1 && session.awaitingRecovery)
      try check(session.recover(started: current, current: current, verified: true))
    }

    test("unverified observations keep the episode open") {
      var session = GroupSession()
      try check(session.revoke(.expiry))
      let source = session.source(view: view, document: document)
      try check(!session.recover(started: source, current: source, verified: false))
      try check(!session.revoke(.expiry))
      try check(session.generation == 1 && session.awaitingRecovery)
      try check(session.recover(started: source, current: source, verified: true))
    }

    test("explicit changes bypass automatic expiry deduplication") {
      var session = GroupSession()
      try check(session.revoke(.expiry))
      let pending = session.source(view: view, document: document)
      try check(session.revoke(.configuration))
      try check(session.generation == 2 && session.awaitingRecovery)
      try check(!session.revoke(.expiry))
      try check(!session.recover(started: pending, current: pending, verified: true))
      let current = session.source(view: view, document: document)
      try check(session.recover(started: current, current: current, verified: true))
      try check(session.revoke(.expiry))
      try check(session.generation == 3 && session.awaitingRecovery)
    }

    test("replaced login data blocks work until verified, even on repeated imports") {
      var session = GroupSession()
      try check(session.revoke(.replacement))
      let pending = session.source(view: view, document: document)
      try check(session.revoke(.replacement))
      try check(session.generation == 2 && session.awaitingRecovery)
      let current = session.source(view: view, document: document)
      try check(!session.recover(started: pending, current: current, verified: true))
      try check(session.recover(started: current, current: current, verified: true))
      try check(!session.awaitingRecovery)
    }

    test("queued and in-flight turns retire once and remain errors on disk") {
      var store = StorePersistence.createDefaultStore()
      let sample = #"""
      [{"id":"one","messages":[
        {"id":"q","sender":{"kind":"muse","id":"a"},"status":"queued"},
        {"id":"s","sender":{"kind":"muse","id":"a"},"status":"sending"},
        {"id":"other","sender":{"kind":"muse","id":"b"},"status":"sending"},
        {"id":"done","sender":{"kind":"muse","id":"a"},"status":"done"}
      ]},{"id":"two","messages":[
        {"id":"r","sender":{"kind":"muse","id":"a"},"status":"streaming","content":"partial"},
        {"id":"different","sender":{"kind":"api","id":"a"},"status":"queued"}
      ]}]
      """#
      store.groupChats = try JSONDecoder().decode([GroupChatRecord].self, from: Data(sample.utf8))
      var generations = ["r": 3]
      let retired = GroupSession.retireTurns(for: "a", in: &store.groupChats, generations: &generations)
      try check(retired == ["q", "s", "r"])
      try check(GroupSession.retireTurns(for: "a", in: &store.groupChats, generations: &generations).isEmpty)
      try check(generations == ["q": 1, "s": 1, "r": 4])

      let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: file) }
      StorePersistence.saveAtomic(store, to: file)
      let saved = StorePersistence.load(from: file).groupChats.flatMap(\.messages)
      try check(saved.map(\.status) == ["error", "error", "sending", "done", "error", "queued"])
      try check(saved[4].content == "partial")
      try check(saved.filter { $0.error != nil }.map(\.id) == retired)
    }

    test("explicit changes advance independently when automatic observation is disabled") {
      var session = GroupSession()
      for generation in 1...3 {
        let before = session.source(view: view, document: document)
        try check(session.revoke(.configuration))
        let after = session.source(view: view, document: document)
        try check(before.generation == generation - 1 && after.generation == generation)
        try check(!session.awaitingRecovery)
        try check(!session.recover(started: after, current: after, verified: true))
      }
    }

    print("GroupSession: \(total - failed)/\(total) passed")
    if failed > 0 { exit(1) }
  }
}
