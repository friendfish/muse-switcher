import Foundation

/// Account transitions, stop receipt state machine, cold recovery queue, and store round trips.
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

    test("stop receipt state machine keeps identical memory and disk state across receipt-first, receipt-second, and receipt-missing orderings") {
      let baseJson = #"""
      [{"id":"g1","createdAtMs":1700000000000,"messages":[
        {"id":"u1","role":"user","content":"开始分析","createdAtMs":1700000000100,"status":"done"},
        {"id":"m1","role":"assistant","sender":{"kind":"muse","id":"a"},"status":"streaming","content":"疑似卡在传送中，正在重载确认…","createdAtMs":1700000000200},
        {"id":"q1","role":"assistant","sender":{"kind":"muse","id":"b"},"status":"queued","content":"","createdAtMs":1700000000300}
      ]}]
      """#
      let baseChats = try JSONDecoder().decode([GroupChatRecord].self, from: Data(baseJson.utf8))
      let receiptJson = #"{"clicked":true,"cancelledJobs":0,"blocked":"","target":"current_turn","mode":"current_turn","abortedStreams":0}"#
      let receipt = try JSONDecoder().decode(GroupSession.StopReceipt.self, from: Data(receiptJson.utf8))
      let session = GroupSession()
      let src = session.source(view: view, document: document)
      let gens = ["m1": 2]

      // 1. Receipt arrives BEFORE cancelled poll flushes sampled reply text ("回执先到")
      var storeFirst = StorePersistence.createDefaultStore()
      storeFirst.groupChats = baseChats
      let initNotice1 = GroupSession.beginStop(groupId: "g1", pocEnabled: true, in: &storeFirst.groupChats)
      try check(initNotice1 == GroupSession.unconfirmedStopNotice)
      try check(storeFirst.groupChats[0].messages[1].error == GroupSession.unconfirmedStopMessageError)
      try check(storeFirst.groupChats[0].messages[2].status == "stopped" && storeFirst.groupChats[0].messages[2].error == nil)

      let receiptNotice1 = GroupSession.applyStopReceipt(
        receipt,
        requestedMode: .currentTurn,
        groupId: "g1",
        messageId: "m1",
        expectedRunGen: 5,
        currentRunGen: 5,
        expectedMsgGen: 2,
        generations: gens,
        expectedSource: src,
        currentSource: src,
        in: &storeFirst.groupChats
      )
      try check(receiptNotice1 != nil && !(receiptNotice1 ?? "").isEmpty)
      // Cancelled poll wakes AFTER receipt and flushes sampled text without overwriting receipt error
      try check(GroupSession.preserveStoppedContent(
        groupId: "g1",
        messageId: "m1",
        content: "已采集到的半截真实回复",
        expectedMsgGen: 2,
        generations: gens,
        in: &storeFirst.groupChats
      ))

      let file1 = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: file1) }
      StorePersistence.saveAtomic(storeFirst, to: file1)
      let diskFirst = StorePersistence.load(from: file1).groupChats[0].messages[1]

      // 2. Cancelled poll flushes sampled reply text BEFORE receipt arrives ("回执后到")
      var storeSecond = StorePersistence.createDefaultStore()
      storeSecond.groupChats = baseChats
      let initNotice2 = GroupSession.beginStop(groupId: "g1", pocEnabled: true, in: &storeSecond.groupChats)
      try check(initNotice2 == GroupSession.unconfirmedStopNotice)
      try check(GroupSession.preserveStoppedContent(
        groupId: "g1",
        messageId: "m1",
        content: "已采集到的半截真实回复",
        expectedMsgGen: 2,
        generations: gens,
        in: &storeSecond.groupChats
      ))
      try check(storeSecond.groupChats[0].messages[1].error == GroupSession.unconfirmedStopMessageError)
      let receiptNotice2 = GroupSession.applyStopReceipt(
        receipt,
        requestedMode: .currentTurn,
        groupId: "g1",
        messageId: "m1",
        expectedRunGen: 5,
        currentRunGen: 5,
        expectedMsgGen: 2,
        generations: gens,
        expectedSource: src,
        currentSource: src,
        in: &storeSecond.groupChats
      )

      let file2 = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: file2) }
      StorePersistence.saveAtomic(storeSecond, to: file2)
      let diskSecond = StorePersistence.load(from: file2).groupChats[0].messages[1]

      try check(receiptNotice1 == receiptNotice2)
      try check(storeFirst.groupChats[0].messages[1] == storeSecond.groupChats[0].messages[1])
      try check(diskFirst == diskSecond)
      try check(diskFirst.content == "已采集到的半截真实回复")
      try check(diskFirst.error == receiptNotice1)

      // 3. Receipt missing or stale ("回执缺失"): stays neutral unconfirmed on both memory and disk
      var storeMissing = StorePersistence.createDefaultStore()
      storeMissing.groupChats = baseChats
      let initNotice3 = GroupSession.beginStop(groupId: "g1", pocEnabled: true, in: &storeMissing.groupChats)
      try check(GroupSession.preserveStoppedContent(
        groupId: "g1",
        messageId: "m1",
        content: "已采集到的半截真实回复",
        expectedMsgGen: 2,
        generations: gens,
        in: &storeMissing.groupChats
      ))
      // Stale source, stale msgGen, or mismatched requestedMode must be rejected
      let staleSource = session.source(view: view, document: UUID())
      try check(GroupSession.applyStopReceipt(
        receipt, requestedMode: .currentTurn, groupId: "g1", messageId: "m1",
        expectedRunGen: 5, currentRunGen: 5, expectedMsgGen: 2, generations: gens,
        expectedSource: src, currentSource: staleSource, in: &storeMissing.groupChats
      ) == nil)
      try check(GroupSession.applyStopReceipt(
        receipt, requestedMode: .none, groupId: "g1", messageId: "m1",
        expectedRunGen: 5, currentRunGen: 5, expectedMsgGen: 2, generations: gens,
        expectedSource: src, currentSource: src, in: &storeMissing.groupChats
      ) == nil)

      let file3 = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: file3) }
      StorePersistence.saveAtomic(storeMissing, to: file3)
      let diskMissing = StorePersistence.load(from: file3).groupChats[0].messages[1]
      try check(initNotice3 == GroupSession.unconfirmedStopNotice)
      try check(diskMissing.content == "已采集到的半截真实回复")
      try check(diskMissing.error == GroupSession.unconfirmedStopMessageError)
    }

    test("multi-member stop receipt summary notice stays consistent with per-message outcomes") {
      let multiJson = #"""
      [{"id":"g2","createdAtMs":1700000001000,"messages":[
        {"id":"u1","role":"user","content":"双成员并发提问","createdAtMs":1700000001100,"status":"done"},
        {"id":"m1","role":"assistant","sender":{"kind":"muse","id":"a"},"status":"streaming","content":"A","createdAtMs":1700000001200},
        {"id":"m2","role":"assistant","sender":{"kind":"muse","id":"b"},"status":"sending","content":"","createdAtMs":1700000001300}
      ]}]
      """#
      var chats = try JSONDecoder().decode([GroupChatRecord].self, from: Data(multiJson.utf8))
      let s = GroupSession()
      let srcA = s.source(view: NSObject(), document: UUID())
      let srcB = s.source(view: NSObject(), document: UUID())
      let gens = ["m1": 0, "m2": 0]

      let startNotice = GroupSession.beginStop(groupId: "g2", pocEnabled: true, in: &chats)
      try check(startNotice == GroupSession.unconfirmedStopNotice)

      let abortedReceipt = try JSONDecoder().decode(
        GroupSession.StopReceipt.self,
        from: Data(#"{"clicked":false,"cancelledJobs":0,"target":"current_turn","mode":"abort_stream","abortedStreams":1}"#.utf8)
      )
      let partialNotice = GroupSession.applyStopReceipt(
        abortedReceipt, requestedMode: .abortStream, groupId: "g2", messageId: "m1",
        expectedRunGen: 1, currentRunGen: 1, expectedMsgGen: 0, generations: gens,
        expectedSource: srcA, currentSource: srcA, in: &chats
      )
      try check(partialNotice == "已停止本地采集；部分旁聊已尝试远端停止，其余远端状态仍待确认")

      let missedReceipt = try JSONDecoder().decode(
        GroupSession.StopReceipt.self,
        from: Data(#"{"clicked":false,"cancelledJobs":0,"target":"unavailable","mode":"abort_stream","abortedStreams":0}"#.utf8)
      )
      let finalNotice = GroupSession.applyStopReceipt(
        missedReceipt, requestedMode: .abortStream, groupId: "g2", messageId: "m2",
        expectedRunGen: 1, currentRunGen: 1, expectedMsgGen: 0, generations: gens,
        expectedSource: srcB, currentSource: srcB, in: &chats
      )
      try check(finalNotice == "已停止本地采集；1/2 个旁聊已尝试远端停止，服务端是否中断仍待刷新确认")
    }

    test("P08 cold recovery scheduling: prior logged_out import, mid-batch newer generation, and cooldown-aligned bounded retry") {
      let t0 = ContinuousClock.now
      var queue = GroupSession.RecoveryQueue()

      // Order 1: Account previously marked logged_out receives newly imported login data
      var accASession = GroupSession()
      var accAAuthState = "logged_out"
      try check(accASession.revoke(.expiry))
      try check(!accASession.isAccountEligible(authState: accAAuthState, hasPageError: false))

      // Importing new cookies revokes with .replacement (gen 2) and enqueues cold check despite old logged_out state
      try check(accASession.revoke(.replacement))
      try check(accASession.generation == 2 && accASession.awaitingRecovery)
      // Even if caller sets authState="authenticated" optimistically, awaitingRecovery blocks eligibility until verified
      try check(!accASession.isAccountEligible(authState: "authenticated", hasPageError: false))
      try check(queue.enqueue(accountId: "accA", generation: accASession.generation, now: t0))
      try check(queue.beginDrain())
      try check(!queue.beginDrain())

      var accBSession = GroupSession()
      try check(accBSession.revoke(.replacement))
      try check(queue.enqueue(accountId: "accB", generation: accBSession.generation, now: t0))

      // Pop accA (gen 2)
      let step1 = queue.nextStep(now: t0) { _ in true }
      try check(step1 == .run(GroupSession.RecoveryQueue.Ticket(
        accountId: "accA", generation: 2, attempt: 0, notBefore: t0
      )))

      // Order 2: While batch is active (accA gen 2 already popped), accA imports newer login data (gen 3)
      try check(accASession.revoke(.replacement))
      try check(accASession.generation == 3)
      try check(queue.enqueue(accountId: "accA", generation: 3, now: t0))
      // Older or duplicate generation enqueue is coalesced/ignored
      try check(!queue.enqueue(accountId: "accA", generation: 2, now: t0))
      try check(!queue.enqueue(accountId: "accA", generation: 3, now: t0))
      // Stale retry from popped gen 2 attempt must be rejected because currentGeneration is now 3
      try check(!queue.scheduleRetry(
        for: GroupSession.RecoveryQueue.Ticket(accountId: "accA", generation: 2, attempt: 0, notBefore: t0),
        retryAt: t0.advanced(by: .seconds(15)),
        currentGeneration: accASession.generation,
        stillAwaitingRecovery: accASession.awaitingRecovery,
        hasWarmView: false
      ))

      // Batch next processes accB (gen 1)
      let step2 = queue.nextStep(now: t0) { _ in true }
      guard case .run(let ticketB0) = step2 else { throw Failure(line: #line) }
      try check(ticketB0.accountId == "accB" && ticketB0.generation == 1 && ticketB0.attempt == 0)

      // Order 3: accB fails a bound verification transiently -> schedules retry aligned to 15s cooldown
      let retryDeadline = t0.advanced(by: .seconds(15))
      try check(queue.scheduleRetry(
        for: ticketB0,
        retryAt: retryDeadline,
        currentGeneration: accBSession.generation,
        stillAwaitingRecovery: accBSession.awaitingRecovery,
        hasWarmView: false
      ))

      // Ready mid-batch accA (gen 3) runs immediately without waiting for accB's 15s cooldown!
      let step3 = queue.nextStep(now: t0.advanced(by: .seconds(1))) { _ in true }
      guard case .run(let ticketA3) = step3 else { throw Failure(line: #line) }
      try check(ticketA3.accountId == "accA" && ticketA3.generation == 3 && ticketA3.attempt == 0)
      queue.finishInFlight(ticketA3)

      // Verify accA (gen 3) recovery: now eligible for new tasks!
      let coldViewA = NSObject()
      let coldSourceA = accASession.source(view: coldViewA, document: UUID())
      try check(accASession.recover(started: coldSourceA, current: coldSourceA, verified: true))
      accAAuthState = "authenticated"
      try check(accASession.isAccountEligible(authState: accAAuthState, hasPageError: false))
      try check(!accASession.isAccountEligible(authState: accAAuthState, hasPageError: true))

      // Before 15s deadline, queue yields .waitUntil(retryDeadline) instead of spinning or dropping accB
      let step4 = queue.nextStep(now: t0.advanced(by: .seconds(5))) { _ in true }
      try check(step4 == .waitUntil(retryDeadline) && queue.draining)

      // At 15s deadline, accB attempt 1 runs; retry budget caps at maxAttempts (3 total attempts: 0, 1, 2)
      let step5 = queue.nextStep(now: retryDeadline) { _ in true }
      guard case .run(let ticketB1) = step5 else { throw Failure(line: #line) }
      try check(ticketB1.accountId == "accB" && ticketB1.attempt == 1)

      let retryDeadline2 = retryDeadline.advanced(by: .seconds(15))
      try check(queue.scheduleRetry(
        for: ticketB1,
        retryAt: retryDeadline2,
        currentGeneration: accBSession.generation,
        stillAwaitingRecovery: accBSession.awaitingRecovery,
        hasWarmView: false
      ))
      guard case .run(let ticketB2) = queue.nextStep(now: retryDeadline2, isStillNeeded: { _ in true }) else {
        throw Failure(line: #line)
      }
      try check(ticketB2.attempt == 2)
      // Attempt 2 was the 3rd attempt -> scheduleRetry refuses unbounded retries
      try check(!queue.scheduleRetry(
        for: ticketB2,
        retryAt: retryDeadline2.advanced(by: .seconds(15)),
        currentGeneration: accBSession.generation,
        stillAwaitingRecovery: accBSession.awaitingRecovery,
        hasWarmView: false
      ))
      try check(queue.nextStep(now: retryDeadline2, isStillNeeded: { _ in true }) == .empty)
      try check(!queue.draining)
    }

    test("warm view takeover discards cold recovery ticket and prevents retry") {
      let t0 = ContinuousClock.now
      var queue = GroupSession.RecoveryQueue()
      var session = GroupSession()
      try check(session.revoke(.replacement))
      try check(queue.enqueue(accountId: "accW", generation: session.generation, now: t0))
      try check(queue.beginDrain())
      queue.discard(accountId: "accW")
      try check(queue.isEmpty)
      try check(queue.nextStep(now: t0, isStillNeeded: { _ in true }) == .empty)
      try check(!queue.draining)
    }

    test("multi-round dispatch generation isolation blocks recovered Muse member in old follow-up rounds while keeping peers and new sends active") {
      var sessions: [String: GroupSession] = [
        "museM": GroupSession(),
        "musePeer": GroupSession()
      ]
      // User initiates a 2-round group discussion capturing account generations at dispatch time:
      let dispatchAccountGens: [String: Int] = [
        "museM": sessions["museM"]!.generation,
        "musePeer": sessions["musePeer"]!.generation
      ]
      try check(GroupSession.isMuseDispatchValid(
        accountId: "museM",
        dispatchGenerations: dispatchAccountGens,
        sessions: sessions,
        authState: "authenticated",
        hasPageError: false
      ))

      // During Round 1 (while an external/placeholder peer continues), museM expires and then recovers:
      try check(sessions["museM"]!.revoke(.expiry))
      let recoveryProof = sessions["museM"]!.source(view: view, document: document)
      try check(sessions["museM"]!.recover(started: recoveryProof, current: recoveryProof, verified: true))
      try check(sessions["museM"]!.generation == 1 && !sessions["museM"]!.awaitingRecovery)
      try check(sessions["museM"]!.isAccountEligible(authState: "authenticated", hasPageError: false))

      // Old dispatch enters Round 2 / Commander Stage 3 / A2A hop:
      // museM's generation is now 1 != dispatchAccountGens["museM"] (0), so old dispatch MUST NOT schedule museM!
      try check(!GroupSession.isMuseDispatchValid(
        accountId: "museM",
        dispatchGenerations: dispatchAccountGens,
        sessions: sessions,
        authState: "authenticated",
        hasPageError: false
      ))
      // Unexpired Muse peer from the same dispatch remains valid in Round 2:
      try check(GroupSession.isMuseDispatchValid(
        accountId: "musePeer",
        dispatchGenerations: dispatchAccountGens,
        sessions: sessions,
        authState: "authenticated",
        hasPageError: false
      ))

      // A brand-new user send captures current generations (["museM": 1]) and succeeds cleanly:
      let freshDispatchGens: [String: Int] = [
        "museM": sessions["museM"]!.generation,
        "musePeer": sessions["musePeer"]!.generation
      ]
      try check(GroupSession.isMuseDispatchValid(
        accountId: "museM",
        dispatchGenerations: freshDispatchGens,
        sessions: sessions,
        authState: "authenticated",
        hasPageError: false
      ))
    }

    test("proxy or timezone configuration edit preserves pending cold login verification onto new generation without flagging ordinary expired accounts") {
      let t0 = ContinuousClock.now
      var queue = GroupSession.RecoveryQueue()

      // 1. Ordinary expired account without newly imported login data: proxy/timezone edit must NOT set pendingLoginVerification
      var expiredOnly = GroupSession()
      try check(expiredOnly.revoke(.expiry))
      try check(expiredOnly.awaitingRecovery && !expiredOnly.pendingLoginVerification)
      try check(expiredOnly.revoke(.configuration))
      try check(expiredOnly.generation == 2 && expiredOnly.awaitingRecovery && !expiredOnly.pendingLoginVerification)

      // 2. Account with newly imported login cookies: proxy/timezone edit migrates pendingLoginVerification onto gen 2
      var importedCold = GroupSession()
      try check(importedCold.revoke(.replacement))
      importedCold.noteLoginDataWritten()
      try check(importedCold.generation == 1 && importedCold.awaitingRecovery && importedCold.pendingLoginVerification)
      try check(queue.enqueue(accountId: "accProxyFix", generation: importedCold.generation, now: t0))

      // Pop gen 1 into in-flight execution, then user edits broken proxy before gen 1 finishes:
      guard case .run(let ticketGen1) = queue.nextStep(now: t0, isStillNeeded: { _ in true }) else {
        throw Failure(line: #line)
      }
      try check(ticketGen1.generation == 1 && queue.isInFlight(accountId: "accProxyFix", generation: 1))

      try check(importedCold.revoke(.configuration))
      try check(importedCold.generation == 2 && importedCold.awaitingRecovery && importedCold.pendingLoginVerification)
      queue.discard(accountId: "accProxyFix", throughGeneration: 1)
      try check(queue.enqueue(accountId: "accProxyFix", generation: importedCold.generation, now: t0))

      guard case .run(let ticketGen2) = queue.nextStep(now: t0, isStillNeeded: { _ in true }) else {
        throw Failure(line: #line)
      }
      try check(ticketGen2.generation == 2 && ticketGen2.attempt == 0)
      queue.finishInFlight(ticketGen2)

      // 3. Verified recovery clears both awaitingRecovery and pendingLoginVerification
      let src2 = importedCold.source(view: view, document: document)
      try check(importedCold.recover(started: src2, current: src2, verified: true))
      try check(!importedCold.awaitingRecovery && !importedCold.pendingLoginVerification)
    }

    test("in-flight cold verification coalesces concurrent refresh enqueues and preserves 15s cooldown across manual refreshes") {
      let t0 = ContinuousClock.now
      var queue = GroupSession.RecoveryQueue()

      try check(queue.enqueue(accountId: "accCold", generation: 1, now: t0))
      try check(queue.beginDrain())
      guard case .run(let run0) = queue.nextStep(now: t0, isStillNeeded: { _ in true }) else {
        throw Failure(line: #line)
      }
      try check(run0.attempt == 0 && queue.isInFlight(accountId: "accCold", generation: 1))

      // Concurrent refresh while run0 is actively executing must coalesce (returning false) instead of re-inserting attempt 0
      try check(!queue.enqueue(accountId: "accCold", generation: 1, now: t0.advanced(by: .seconds(2))))

      // Transient failure schedules attempt 1 at t0 + 15s
      let cd1 = t0.advanced(by: .seconds(15))
      try check(queue.scheduleRetry(
        for: run0,
        retryAt: cd1,
        currentGeneration: 1,
        stillAwaitingRecovery: true,
        hasWarmView: false
      ))
      try check(!queue.isInFlight(accountId: "accCold"))
      try check(queue.ticket(for: "accCold")?.attempt == 1 && queue.ticket(for: "accCold")?.notBefore == cd1)

      // Refresh during cooldown must NOT reset attempt or shorten notBefore
      try check(!queue.enqueue(accountId: "accCold", generation: 1, now: t0.advanced(by: .seconds(4))))
      try check(queue.ticket(for: "accCold")?.attempt == 1 && queue.ticket(for: "accCold")?.notBefore == cd1)

      // Exhaust remaining attempts 1 and 2
      guard case .run(let run1) = queue.nextStep(now: cd1, isStillNeeded: { _ in true }) else {
        throw Failure(line: #line)
      }
      let cd2 = cd1.advanced(by: .seconds(15))
      try check(queue.scheduleRetry(for: run1, retryAt: cd2, currentGeneration: 1, stillAwaitingRecovery: true, hasWarmView: false))
      guard case .run(let run2) = queue.nextStep(now: cd2, isStillNeeded: { _ in true }) else {
        throw Failure(line: #line)
      }
      let cd3 = cd2.advanced(by: .seconds(15))
      try check(!queue.scheduleRetry(for: run2, retryAt: cd3, currentGeneration: 1, stillAwaitingRecovery: true, hasWarmView: false))
      queue.finishInFlight(run2, cooldownUntil: cd3)
      try check(queue.nextStep(now: cd2, isStillNeeded: { _ in true }) == .empty)

      // Manual refresh 3s after exhaustion (still inside cd3 cooldown) re-enqueues for user retry,
      // while preserving cd3 cooldown deadline so observer lock is respected!
      let manualRefreshNow = cd2.advanced(by: .seconds(3))
      try check(queue.enqueue(accountId: "accCold", generation: 1, now: manualRefreshNow))
      try check(queue.ticket(for: "accCold")?.notBefore == cd3)
      try check(queue.beginDrain())
      try check(queue.nextStep(now: manualRefreshNow, isStillNeeded: { _ in true }) == .waitUntil(cd3))

      // New generation (e.g. fresh cookie import or proxy fix) clears old generation's cooldown and runs immediately!
      try check(queue.enqueue(accountId: "accCold", generation: 2, now: manualRefreshNow))
      guard case .run(let runGen2) = queue.nextStep(now: manualRefreshNow, isStillNeeded: { _ in true }) else {
        throw Failure(line: #line)
      }
      try check(runGen2.generation == 2 && runGen2.notBefore == manualRefreshNow)
      queue.finishInFlight(runGen2)
    }

    var nextSeedSeq = 1
    func seedVerifiedEmptyFormalThread(
      ledger: inout GroupSession.PendingTurnLedger,
      slot: GroupSession.PendingTurnLedger.SlotKey,
      threadId: String,
      source: GroupSession.Source,
      sessionGen: Int,
      book: GroupSession.MockSiteEvidenceBook? = nil,
      persist: ((GroupThreadLedgerSnapshot) -> Bool)? = nil
    ) throws {
      let localBook = book ?? GroupSession.MockSiteEvidenceBook()
      let actId = "seed_create_\(nextSeedSeq)"
      nextSeedSeq += 1
      let createOp = GroupSession.CreateOperationKey(
        accountId: slot.accountId,
        groupId: slot.groupId,
        topicEpoch: slot.topicEpoch,
        sessionGen: sessionGen,
        createActionId: actId,
        source: source
      )
      localBook.recordDirectCreation(operation: createOp, formalThreadId: threadId)
      let decision: GroupSession.PendingTurnLedger.CreationGateDecision
      if let persist {
        decision = ledger.evaluateCreationGate(
          slot: slot,
          operation: createOp,
          currentSource: source,
          currentAccountGen: sessionGen,
          currentPathname: "/thread/\(threadId)",
          candidateFormalThreadId: threadId,
          beforeThreadId: nil,
          evidenceProvider: localBook.provider,
          persist: persist
        )
      } else {
        decision = ledger.evaluateCreationGate(
          slot: slot,
          operation: createOp,
          currentSource: source,
          currentAccountGen: sessionGen,
          currentPathname: "/thread/\(threadId)",
          candidateFormalThreadId: threadId,
          beforeThreadId: nil,
          evidenceProvider: localBook.provider
        )
      }
      try check(decision == .boundDirectFormalThread(threadId: threadId))
    }

    func seedConfirmedFormalThread(
      ledger: inout GroupSession.PendingTurnLedger,
      slot: GroupSession.PendingTurnLedger.SlotKey,
      threadId: String,
      source: GroupSession.Source,
      sessionGen: Int,
      seedUserId: String,
      seedAssistantId: String,
      persist: ((GroupThreadLedgerSnapshot) -> Bool)? = nil
    ) throws {
      let seedBook = GroupSession.MockSiteEvidenceBook()
      try seedVerifiedEmptyFormalThread(
        ledger: &ledger,
        slot: slot,
        threadId: threadId,
        source: source,
        sessionGen: sessionGen,
        book: seedBook,
        persist: persist
      )
      let seedJobId = "job_seed_\(nextSeedSeq)"
      nextSeedSeq += 1
      let persistFn = persist ?? { _ in true }
      try check(ledger.beginFormalSendAttempt(
        slot: slot,
        formalThreadId: threadId,
        jobId: seedJobId,
        attemptSeq: 0,
        sessionGen: sessionGen,
        baselineIds: [],
        knownEmptyThread: true,
        sendSource: source,
        persist: persistFn
      ))
      let seedOp = GroupSession.SubmitOperationKey(
        accountId: slot.accountId,
        groupId: slot.groupId,
        topicEpoch: slot.topicEpoch,
        sessionGen: sessionGen,
        jobId: seedJobId,
        attemptSeq: 0
      )
      seedBook.recordSubmission(operation: seedOp, formalThreadId: threadId, userId: seedUserId)
      if let persist {
        try check(ledger.notePollConfirmed(
          slot: slot,
          formalThreadId: threadId,
          operation: seedOp,
          currentSource: source,
          currentAccountGen: sessionGen,
          pinnedUserId: seedUserId,
          firstAssistantId: seedAssistantId,
          tailRowId: seedAssistantId,
          tailRowRole: "assistant",
          turnAssistantIds: [seedAssistantId],
          evidenceProvider: seedBook.provider,
          persist: persist
        ))
      } else {
        try check(ledger.notePollConfirmed(
          slot: slot,
          formalThreadId: threadId,
          operation: seedOp,
          currentSource: source,
          currentAccountGen: sessionGen,
          pinnedUserId: seedUserId,
          firstAssistantId: seedAssistantId,
          tailRowId: seedAssistantId,
          tailRowRole: "assistant",
          turnAssistantIds: [seedAssistantId],
          evidenceProvider: seedBook.provider
        ))
      }
    }

    test("P04/P05b pending turn ledger blocks unsettled retries across stop and reload, accepts same-document pre-submit revocation, and promotes confirmed user rows into required baseline") {
      var ledger = GroupSession.PendingTurnLedger()
      let session = GroupSession()
      let slot = GroupSession.PendingTurnLedger.SlotKey(
        accountId: "accA",
        groupId: "g1",
        topicEpoch: 0
      )
      let doc1 = UUID()
      let doc2 = UUID()
      let src1 = session.source(view: view, document: doc1)
      let src2 = session.source(view: view, document: doc2)

      try seedConfirmedFormalThread(
        ledger: &ledger,
        slot: slot,
        threadId: "side_1",
        source: src1,
        sessionGen: session.generation,
        seedUserId: "hq",
        seedAssistantId: "ha"
      )

      // Confirmed side-chat allows sending with verified prior boundary ["hq", "ha"]
      try check(ledger.checkBeforeSend(slot: slot, boundFormalThreadId: "side_1") == .allow(
        formalThreadId: "side_1",
        priorRowId: "ha",
        priorRowRole: "assistant",
        requiredBaselineIds: ["hq", "ha"]
      ))

      // 1. Revoked before submit on the SAME document source -> allowed immediately
      try check(ledger.beginFormalSendAttempt(
        slot: slot,
        formalThreadId: "side_1",
        jobId: "job_revoked",
        attemptSeq: 0,
        sessionGen: session.generation,
        baselineIds: ["hq", "ha"],
        knownEmptyThread: false,
        sendSource: src1,
        persist: { _ in true }
      ))
      guard case .needsFormalReconciliation(let tid1, let rec1, _) = ledger.checkBeforeSend(slot: slot, boundFormalThreadId: "side_1") else {
        throw Failure(line: #line)
      }
      try check(tid1 == "side_1" && rec1.jobId == "job_revoked")
      // After a reload (src2 != src1), revokedBeforeSubmit MUST be rejected and remain blocked!
      try check(ledger.applyFormalReconciliation(
        slot: slot,
        formalThreadId: "side_1",
        jobId: "job_revoked",
        observation: .revokedBeforeSubmit,
        currentSource: src2,
        currentAccountGen: session.generation
      ) == .blockedUnsettled)
      // On the exact same document source (src1), revokedBeforeSubmit settles cleanly:
      try check(ledger.applyFormalReconciliation(
        slot: slot,
        formalThreadId: "side_1",
        jobId: "job_revoked",
        observation: .revokedBeforeSubmit,
        currentSource: src1,
        currentAccountGen: session.generation
      ) == .allow(formalThreadId: "side_1", priorRowId: "ha", priorRowRole: "assistant", requiredBaselineIds: ["hq", "ha"]))

      // 2. Submitted turn whose user row has not appeared yet (迟到 / 一直缺失) -> stays blocked until oldq is confirmed
      try check(ledger.beginFormalSendAttempt(
        slot: slot,
        formalThreadId: "side_1",
        jobId: "job_late",
        attemptSeq: 0,
        sessionGen: session.generation,
        baselineIds: ["hq", "ha"],
        knownEmptyThread: false,
        sendSource: src1,
        persist: { _ in true }
      ))
      try check(ledger.applyFormalReconciliation(
        slot: slot,
        formalThreadId: "side_1",
        jobId: "job_late",
        observation: .unsettled,
        currentSource: src1,
        currentAccountGen: session.generation
      ) == .blockedUnsettled)
      // Baseline IDs ("hq" / "ha") cannot masquerade as the new turn's user row:
      try check(ledger.applyFormalReconciliation(
        slot: slot,
        formalThreadId: "side_1",
        jobId: "job_late",
        observation: .confirmedUserTurn(userId: "hq", firstAssistantId: "ha", tailRowId: "ha", tailRowRole: "assistant", threadId: "side_1"),
        currentSource: src1,
        currentAccountGen: session.generation
      ) == .blockedUnsettled)
      // Wrong thread ID cannot settle side_1:
      try check(ledger.applyFormalReconciliation(
        slot: slot,
        formalThreadId: "side_1",
        jobId: "job_late",
        observation: .confirmedUserTurn(userId: "oldq", firstAssistantId: "olda", tailRowId: "olda", tailRowRole: "assistant", threadId: "other_side"),
        currentSource: src2,
        currentAccountGen: session.generation
      ) == .blockedUnsettled)
      // Without independent site submission evidence (.unknown default), even a new user row on side_1 stays blocked:
      try check(ledger.applyFormalReconciliation(
        slot: slot,
        formalThreadId: "side_1",
        jobId: "job_late",
        observation: .confirmedUserTurn(userId: "oldq", firstAssistantId: "olda", tailRowId: "olda", tailRowRole: "assistant", threadId: "side_1"),
        currentSource: src2,
        currentAccountGen: session.generation
      ) == .blockedUnsettled)
      // Once independent submission evidence confirms (job_late, attemptSeq: 0) -> ("side_1", "oldq"), both enter requiredBaselineIds:
      let evidenceBook = GroupSession.MockSiteEvidenceBook()
      evidenceBook.recordSubmission(
        operation: GroupSession.SubmitOperationKey(
          accountId: "accA",
          groupId: "g1",
          topicEpoch: 0,
          sessionGen: session.generation,
          jobId: "job_late",
          attemptSeq: 0
        ),
        formalThreadId: "side_1",
        userId: "oldq"
      )
      try check(ledger.applyFormalReconciliation(
        slot: slot,
        formalThreadId: "side_1",
        jobId: "job_late",
        observation: .confirmedUserTurn(userId: "oldq", firstAssistantId: "olda", tailRowId: "olda", tailRowRole: "assistant", threadId: "side_1"),
        currentSource: src2,
        currentAccountGen: session.generation,
        evidenceProvider: evidenceBook.provider
      ) == .allow(
        formalThreadId: "side_1",
        priorRowId: "olda",
        priorRowRole: "assistant",
        requiredBaselineIds: ["oldq", "olda"]
      ))
      try check(ledger.threadState(accountId: "accA", threadId: "side_1")?.pendingAttempt == nil)
    }

    test("P08 delete and same-ID backup restore advances generation monotonically (1 -> 2 -> 3) and blocks old continuations while preserving peers and new sends") {
      let keyM = MemberKey(kind: "muse", id: "accM")
      let keyP = MemberKey(kind: "muse", id: "accPeer")
      let keyExt = MemberKey(kind: "api", id: "ext1")

      var sessions: [String: GroupSession] = [
        "accM": GroupSession(),
        "accPeer": GroupSession()
      ]
      // Seed accM at generation 1 (verified after initial login/import):
      try check(sessions["accM"]!.revoke(.replacement))
      let initSrc = sessions["accM"]!.source(view: view, document: document)
      try check(sessions["accM"]!.recover(started: initSrc, current: initSrc, verified: true))
      try check(sessions["accM"]!.generation == 1 && !sessions["accM"]!.awaitingRecovery)

      let accMRecord = MuseAccountRecord(
        id: "accM", alias: "M", email: nil, displayName: nil, note: "",
        createdAtMs: 1700000000000, autoAlias: false, proxyUrl: nil, timezone: nil,
        avatarUrl: nil, quotaText: nil, quotaPercent: nil, quotaDetail: nil,
        authState: "authenticated", cookieExpiresAtMs: nil, cookieSessionOnly: false, lastSyncedAtMs: nil
      )
      let accPeerRecord = MuseAccountRecord(
        id: "accPeer", alias: "Peer", email: nil, displayName: nil, note: "",
        createdAtMs: 1700000000000, autoAlias: false, proxyUrl: nil, timezone: nil,
        avatarUrl: nil, quotaText: nil, quotaPercent: nil, quotaDetail: nil,
        authState: "authenticated", cookieExpiresAtMs: nil, cookieSessionOnly: false, lastSyncedAtMs: nil
      )
      var accounts = [accMRecord, accPeerRecord]
      var groupMembers = [keyM, keyP, keyExt]
      var extIds: Set<String> = ["ext1"]
      var extGens: [String: Int] = ["ext1": 0]

      // Capture dispatch snapshot at Round 1 start (accM=1, accPeer=0, ext1=0):
      let dispatchMuseGens = ["accM": sessions["accM"]!.generation, "accPeer": sessions["accPeer"]!.generation]
      let dispatchExtGens = ["ext1": extGens["ext1"]!]

      // Round 1: accM completes first; before peer finishes Round 1, user deletes accM (1 -> 2 tombstone):
      try check(sessions["accM"]!.revoke(.configuration))
      sessions["accM"]!.clearRecoveryForDeletion()
      accounts.removeAll { $0.id == "accM" }
      groupMembers.removeAll { $0 == keyM }
      try check(sessions["accM"]!.generation == 2 && !sessions["accM"]!.awaitingRecovery && !sessions["accM"]!.pendingLoginVerification)

      // Same-ID accM is restored from backup (2 -> 3) and verified before Round 1 finishes:
      accounts.append(accMRecord)
      try check(sessions["accM"]!.revoke(.replacement))
      try check(sessions["accM"]!.generation == 3 && sessions["accM"]!.awaitingRecovery)
      let restoredSrc = sessions["accM"]!.source(view: view, document: UUID())
      try check(sessions["accM"]!.recover(started: restoredSrc, current: restoredSrc, verified: true))
      try check(sessions["accM"]!.generation == 3 && !sessions["accM"]!.awaitingRecovery)

      // 1 -> 2 -> 3: Old dispatch enters Round 2 while accM is out of group -> 0 tasks, 0 pass pre-send check!
      try check(!GroupSession.isContinuationMemberValid(
        memberKey: keyM, groupMembers: groupMembers, pocEnabled: true,
        accounts: accounts, accountErrors: [:], sessions: sessions,
        dispatchMuseGenerations: dispatchMuseGens, externalAgentIds: extIds,
        currentExternalGenerations: extGens, dispatchExternalGenerations: dispatchExtGens
      ))
      try check(!GroupSession.isMuseDispatchValid(
        accountId: "accM", dispatchGenerations: dispatchMuseGens, sessions: sessions,
        authState: "authenticated", hasPageError: false
      ))

      // Even if user re-adds accM to groupMembers before Round 1 finishes, old dispatch Round 2 STILL rejects accM (3 != 1)!
      groupMembers.append(keyM)
      try check(!GroupSession.isContinuationMemberValid(
        memberKey: keyM, groupMembers: groupMembers, pocEnabled: true,
        accounts: accounts, accountErrors: [:], sessions: sessions,
        dispatchMuseGenerations: dispatchMuseGens, externalAgentIds: extIds,
        currentExternalGenerations: extGens, dispatchExternalGenerations: dispatchExtGens
      ))

      // Unexpired peer continues Round 2 normally:
      try check(GroupSession.isContinuationMemberValid(
        memberKey: keyP, groupMembers: groupMembers, pocEnabled: true,
        accounts: accounts, accountErrors: [:], sessions: sessions,
        dispatchMuseGenerations: dispatchMuseGens, externalAgentIds: extIds,
        currentExternalGenerations: extGens, dispatchExternalGenerations: dispatchExtGens
      ))

      // External agent delete + same-ID restore (0 -> 1 -> 2) also blocks old continuation:
      extGens["ext1", default: 0] += 1 // delete
      extIds.remove("ext1")
      extIds.insert("ext1")
      extGens["ext1", default: 0] += 1 // restore
      try check(!GroupSession.isContinuationMemberValid(
        memberKey: keyExt, groupMembers: groupMembers, pocEnabled: true,
        accounts: accounts, accountErrors: [:], sessions: sessions,
        dispatchMuseGenerations: dispatchMuseGens, externalAgentIds: extIds,
        currentExternalGenerations: extGens, dispatchExternalGenerations: dispatchExtGens
      ))

      // After re-joining the group, a brand-new user send captures gen 3 and passes once!
      let freshMuseGens = ["accM": sessions["accM"]!.generation, "accPeer": sessions["accM"]!.generation >= 0 ? sessions["accPeer"]!.generation : 0]
      let freshExtGens = ["ext1": extGens["ext1"]!]
      try check(GroupSession.isContinuationMemberValid(
        memberKey: keyM, groupMembers: groupMembers, pocEnabled: true,
        accounts: accounts, accountErrors: [:], sessions: sessions,
        dispatchMuseGenerations: freshMuseGens, externalAgentIds: extIds,
        currentExternalGenerations: extGens, dispatchExternalGenerations: freshExtGens
      ))
      try check(GroupSession.isMuseDispatchValid(
        accountId: "accM", dispatchGenerations: freshMuseGens, sessions: sessions,
        authState: "authenticated", hasPageError: false
      ))
    }

    test("cold refresh filter skips ordinary logged_out accounts without pending login data while verifying newly imported cold accounts") {
      var ordinaryExpired = GroupSession()
      try check(ordinaryExpired.revoke(.expiry))
      try check(ordinaryExpired.awaitingRecovery && !ordinaryExpired.pendingLoginVerification)
      try check(!ordinaryExpired.needsColdRecoveryCheck(authState: "logged_out"))

      var importedOnLoggedOut = GroupSession()
      try check(importedOnLoggedOut.revoke(.expiry))
      try check(importedOnLoggedOut.revoke(.replacement))
      importedOnLoggedOut.noteLoginDataWritten()
      try check(importedOnLoggedOut.needsColdRecoveryCheck(authState: "logged_out"))
      try check(importedOnLoggedOut.needsColdRecoveryCheck(authState: "authenticated"))

      // If cold check confirms the imported cookies are also expired, clearPendingLoginVerification prevents repeat cold probes
      importedOnLoggedOut.clearPendingLoginVerification()
      try check(!importedOnLoggedOut.needsColdRecoveryCheck(authState: "logged_out"))
    }

    test("P03/P04 Row 1: placeholder /c/new creation association stays isolated from other groups, main chat, and retired topics until unbroken creation lease and independent site evidence prove formal ID") {
      var ledger = GroupSession.PendingTurnLedger()
      let session = GroupSession()
      let evidenceBook = GroupSession.MockSiteEvidenceBook()
      let slotA = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "groupA", topicEpoch: 0)
      let slotB = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "groupB", topicEpoch: 0)
      let srcA = session.source(view: view, document: UUID())

      // Path aliases resolve to the exact same formal ID while placeholders resolve to nil
      try check(GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: "https://muse.ai/c/new") == nil)
      try check(GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: "/thread/draft") == nil)
      try check(GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: "https://muse.ai/c/side_99") == "side_99")
      try check(GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: "/thread/side_99") == "side_99")
      try check(GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: "/chat/side_99") == "side_99")
      try check(GroupSession.PendingTurnLedger.formalThreadId(fromUrlOrPath: "/s/side_99") == "side_99")

      // Without independent creation evidence, placeholder send is blocked (0 sends):
      ledger.noteDedicatedViewAcquired(accountId: "acc1", groupId: "groupA", topicEpoch: 0)
      try check(!ledger.beginPlaceholderSendAttempt(
        slot: slotA,
        jobId: "job_no_permit",
        attemptSeq: 0,
        sessionGen: session.generation,
        beforeThreadId: "old_before",
        sendSource: srcA,
        persist: { _ in true }
      ))

      // Record independent placeholder creation evidence for Group A and grant 1-shot first-send permit:
      let createOpA = GroupSession.CreateOperationKey(
        accountId: "acc1",
        groupId: "groupA",
        topicEpoch: 0,
        sessionGen: session.generation,
        createActionId: "act_a1",
        source: srcA
      )
      evidenceBook.recordPlaceholderCreation(operation: createOpA)
      try check(ledger.evaluateCreationGate(
        slot: slotA,
        operation: createOpA,
        currentSource: srcA,
        currentAccountGen: session.generation,
        currentPathname: "/c/new",
        candidateFormalThreadId: nil,
        beforeThreadId: "old_before",
        evidenceProvider: evidenceBook.provider
      ) == .permittedDedicatedPlaceholder(createActionId: "act_a1"))

      try check(ledger.beginPlaceholderSendAttempt(
        slot: slotA,
        createActionId: "act_a1",
        jobId: "job_a1",
        attemptSeq: 0,
        sessionGen: session.generation,
        beforeThreadId: "old_before",
        sendSource: srcA,
        persist: { _ in true }
      ))
      ledger.consumeFirstSendPermit(slot: slotA)

      let subOpA = GroupSession.SubmitOperationKey(
        accountId: "acc1",
        groupId: "groupA",
        topicEpoch: 0,
        sessionGen: session.generation,
        jobId: "job_a1",
        attemptSeq: 0
      )
      // Without submission evidence (.unknown), placeholder observation is rejected:
      try check(!ledger.notePlaceholderPollObserved(
        slot: slotA,
        jobId: "job_a1",
        currentSource: srcA,
        currentAccountGen: session.generation,
        pinnedUserId: "u_a1",
        tailRowId: "u_a1",
        tailRowRole: "user"
      ))
      evidenceBook.recordSubmission(
        operation: subOpA,
        formalThreadId: "pending_side_a1",
        userId: "u_a1",
        createActionId: "act_a1"
      )
      // Even when user row appears on /c/new before formal thread ID, placeholder association MUST remain pending:
      try check(ledger.notePlaceholderPollObserved(
        slot: slotA,
        jobId: "job_a1",
        currentSource: srcA,
        currentAccountGen: session.generation,
        pinnedUserId: "u_a1",
        tailRowId: "u_a1",
        tailRowRole: "user",
        evidenceProvider: evidenceBook.provider
      ))
      try check(ledger.placeholder(for: slotA)?.observedUserId == "u_a1")
      try check(ledger.activeFormalThreadId(for: slotA) == nil)

      // Cannot claim mainChatThreadIds or beforeThreadId even while lease is intact:
      try check(!ledger.claimFormalThreadFromPlaceholder(
        slot: slotA,
        jobId: "job_a1",
        formalThreadId: "main_chat_1",
        currentSource: srcA,
        currentAccountGen: session.generation,
        mainChatThreadIds: ["main_chat_1"],
        pinnedUserId: "u_a1",
        tailRowId: "u_a1",
        tailRowRole: "user",
        evidenceProvider: evidenceBook.provider
      ))
      try check(!ledger.claimFormalThreadFromPlaceholder(
        slot: slotA,
        jobId: "job_a1",
        formalThreadId: "old_before",
        currentSource: srcA,
        currentAccountGen: session.generation,
        pinnedUserId: "u_a1",
        tailRowId: "u_a1",
        tailRowRole: "user",
        evidenceProvider: evidenceBook.provider
      ))

      // Dedicated view switches to Group B's formal side chat "side_b": breaks Group A's runtime creation lease!
      let srcB = session.source(view: view, document: UUID())
      ledger.noteDedicatedViewAcquired(accountId: "acc1", groupId: "groupB", topicEpoch: 0)
      try seedVerifiedEmptyFormalThread(
        ledger: &ledger,
        slot: slotB,
        threadId: "side_b",
        source: srcB,
        sessionGen: session.generation,
        book: evidenceBook
      )

      // Group A retries: checkBeforeSend demands placeholder reconciliation and refuses to adopt Group B's thread or clear the unsettled creation!
      guard case .needsPlaceholderReconciliation(let phA) = ledger.checkBeforeSend(slot: slotA, boundFormalThreadId: nil) else {
        throw Failure(line: #line)
      }
      try check(phA.jobId == "job_a1" && phA.observedUserId == "u_a1")
      try check(ledger.applyPlaceholderReconciliation(
        slot: slotA,
        jobId: "job_a1",
        observation: .revokedBeforeSubmit,
        currentSource: srcA,
        currentAccountGen: session.generation,
        evidenceProvider: evidenceBook.provider
      ) == .blockedUnsettled)
      try check(!ledger.claimFormalThreadFromPlaceholder(
        slot: slotA,
        jobId: "job_a1",
        formalThreadId: "side_b",
        currentSource: srcA,
        currentAccountGen: session.generation,
        pinnedUserId: "u_a1",
        tailRowId: "u_a1",
        tailRowRole: "user",
        evidenceProvider: evidenceBook.provider
      ))
      try check(!ledger.canClaimNewFormalThread(slot: slotA, threadId: "side_b", beforeThreadId: nil))
      try check(!ledger.canReuseFormalThreadForSend(slot: slotA, formalThreadId: "side_b", currentSource: srcA, currentAccountGen: session.generation))
      try check(ledger.activeFormalThreadId(for: slotA) == nil)

      // Positive: Group A advances to a new topic (epoch 1) and completes a normal first send under unbroken lease + verified evidence -> claims "side_a_epoch1"
      try check(ledger.advanceTopicEpoch(forGroup: "groupA"))
      let slotA1 = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "groupA", topicEpoch: ledger.topicEpoch(forGroup: "groupA"))
      let srcA1 = session.source(view: view, document: UUID())
      ledger.noteDedicatedViewAcquired(accountId: "acc1", groupId: "groupA", topicEpoch: slotA1.topicEpoch)
      let createOpA1 = GroupSession.CreateOperationKey(
        accountId: "acc1",
        groupId: "groupA",
        topicEpoch: slotA1.topicEpoch,
        sessionGen: session.generation,
        createActionId: "act_a_ok",
        source: srcA1
      )
      evidenceBook.recordPlaceholderCreation(operation: createOpA1)
      try check(ledger.evaluateCreationGate(
        slot: slotA1,
        operation: createOpA1,
        currentSource: srcA1,
        currentAccountGen: session.generation,
        currentPathname: "/c/new",
        candidateFormalThreadId: nil,
        beforeThreadId: "side_b",
        evidenceProvider: evidenceBook.provider
      ) == .permittedDedicatedPlaceholder(createActionId: "act_a_ok"))
      try check(ledger.beginPlaceholderSendAttempt(
        slot: slotA1,
        createActionId: "act_a_ok",
        jobId: "job_a_ok",
        attemptSeq: 0,
        sessionGen: session.generation,
        beforeThreadId: "side_b",
        sendSource: srcA1,
        persist: { _ in true }
      ))
      ledger.consumeFirstSendPermit(slot: slotA1)
      evidenceBook.recordSubmission(
        operation: GroupSession.SubmitOperationKey(
          accountId: "acc1",
          groupId: "groupA",
          topicEpoch: slotA1.topicEpoch,
          sessionGen: session.generation,
          jobId: "job_a_ok",
          attemptSeq: 0
        ),
        formalThreadId: "side_a_epoch1",
        userId: "u_ok",
        createActionId: "act_a_ok"
      )
      try check(ledger.claimFormalThreadFromPlaceholder(
        slot: slotA1,
        jobId: "job_a_ok",
        formalThreadId: "side_a_epoch1",
        currentSource: srcA1,
        currentAccountGen: session.generation,
        mainChatThreadIds: ["main_chat_1"],
        pinnedUserId: "u_ok",
        firstAssistantId: "a_ok",
        tailRowId: "a_ok",
        tailRowRole: "assistant",
        evidenceProvider: evidenceBook.provider
      ))
      try check(ledger.activeFormalThreadId(for: slotA1) == "side_a_epoch1")
      // Group B (or any other unbound group C) cannot steal Group A's newly claimed thread:
      try check(!ledger.canClaimNewFormalThread(slot: slotB, threadId: "side_a_epoch1", beforeThreadId: nil))
      try check(ledger.checkBeforeSend(slot: slotB, boundFormalThreadId: "side_a_epoch1", currentSource: srcB, currentAccountGen: session.generation) == .blockedOwnershipConflict(reason: "当前群聊话题已绑定另一正式旁聊，禁止自动换绑"))
      let slotC = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "groupC", topicEpoch: 0)
      try check(ledger.checkBeforeSend(slot: slotC, boundFormalThreadId: "side_a_epoch1", currentSource: srcB, currentAccountGen: session.generation) == .blockedOwnershipConflict(reason: "目标旁聊已被其他群聊或旧话题占用，禁止跨群绑定"))
    }

    test("P04/P05b Row 2: notePollConfirmed strictly locks user/assistant IDs with independent submission evidence and rejects assistant -> user tail regression on partial reload") {
      var ledger = GroupSession.PendingTurnLedger()
      let session = GroupSession()
      let evidenceBook = GroupSession.MockSiteEvidenceBook()
      let slot = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "g1", topicEpoch: 0)
      let src = session.source(view: view, document: UUID())
      let op1 = GroupSession.SubmitOperationKey(
        accountId: "acc1",
        groupId: "g1",
        topicEpoch: 0,
        sessionGen: session.generation,
        jobId: "job_1",
        attemptSeq: 0
      )

      try seedVerifiedEmptyFormalThread(
        ledger: &ledger,
        slot: slot,
        threadId: "side_1",
        source: src,
        sessionGen: session.generation,
        book: evidenceBook
      )
      try check(ledger.beginFormalSendAttempt(
        slot: slot,
        formalThreadId: "side_1",
        jobId: "job_1",
        attemptSeq: 0,
        sessionGen: session.generation,
        baselineIds: [],
        knownEmptyThread: true,
        sendSource: src,
        persist: { _ in true }
      ))
      // Rejects confirmation when independent submission evidence is missing (.unknown):
      try check(!ledger.notePollConfirmed(
        slot: slot,
        formalThreadId: "side_1",
        operation: op1,
        currentSource: src,
        currentAccountGen: session.generation,
        pinnedUserId: "u1",
        firstAssistantId: "a1",
        tailRowId: "a1",
        tailRowRole: "assistant"
      ))
      evidenceBook.recordSubmission(operation: op1, formalThreadId: "side_1", userId: "u1")
      try check(ledger.notePollConfirmed(
        slot: slot,
        formalThreadId: "side_1",
        operation: op1,
        currentSource: src,
        currentAccountGen: session.generation,
        pinnedUserId: "u1",
        firstAssistantId: "a1",
        tailRowId: "a1",
        tailRowRole: "assistant",
        evidenceProvider: evidenceBook.provider
      ))
      try check(ledger.confirmedTurn(forSlot: slot, formalThreadId: "side_1", jobId: "job_1")?.requiredBaselineIds == ["u1", "a1"])

      // Partial reload showing only u1 MUST NOT regress confirmed assistant tail back to user!
      try check(!ledger.notePollConfirmed(
        slot: slot,
        formalThreadId: "side_1",
        operation: op1,
        currentSource: src,
        currentAccountGen: session.generation,
        pinnedUserId: "u1",
        tailRowId: "u1",
        tailRowRole: "user",
        evidenceProvider: evidenceBook.provider
      ))
      // Swapped user row u2 or swapped first assistant row a2 for the same job MUST be rejected!
      try check(!ledger.notePollConfirmed(
        slot: slot,
        formalThreadId: "side_1",
        operation: op1,
        currentSource: src,
        currentAccountGen: session.generation,
        pinnedUserId: "u2",
        firstAssistantId: "a2",
        tailRowId: "a2",
        tailRowRole: "assistant",
        evidenceProvider: evidenceBook.provider
      ))
      try check(!ledger.notePollConfirmed(
        slot: slot,
        formalThreadId: "side_1",
        operation: op1,
        currentSource: src,
        currentAccountGen: session.generation,
        pinnedUserId: "u1",
        firstAssistantId: "a2",
        tailRowId: "a2",
        tailRowRole: "assistant",
        evidenceProvider: evidenceBook.provider
      ))
      // Confirmed boundary remains strictly ["u1", "a1"]:
      try check(ledger.checkBeforeSend(slot: slot, boundFormalThreadId: "side_1") == .allow(
        formalThreadId: "side_1",
        priorRowId: "a1",
        priorRowRole: "assistant",
        requiredBaselineIds: ["u1", "a1"]
      ))
    }

    test("P04/P05b Rows 3 & 4: prose-free disk persistence survives config bump & process restart, atomic save failure aborts pre-send, and explicit unsubmitted revocation preserves prior boundary") {
      let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("muse-ledger-test-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tmpDir) }
      let storeFileUrl = tmpDir.appendingPathComponent("store.json")

      var session = GroupSession()
      let evidenceBook = GroupSession.MockSiteEvidenceBook()
      let src1 = session.source(view: view, document: UUID())
      let slot = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "g1", topicEpoch: 0)
      var ledger = GroupSession.PendingTurnLedger()
      var store = StorePersistence.createDefaultStore()

      let persistOk: (GroupThreadLedgerSnapshot) -> Bool = { snap in
        store.groupThreadLedger = snap
        return StorePersistence.saveAtomic(store, to: storeFileUrl)
      }

      // 1. Atomic save failure during creation gate OR before send stops immediately and rolls back ledger state:
      let failCreateOp = GroupSession.CreateOperationKey(
        accountId: "acc1",
        groupId: "g1",
        topicEpoch: 0,
        sessionGen: session.generation,
        createActionId: "act_fail_save",
        source: src1
      )
      evidenceBook.recordDirectCreation(operation: failCreateOp, formalThreadId: "side_persist")
      if case .rejected = ledger.evaluateCreationGate(
        slot: slot,
        operation: failCreateOp,
        currentSource: src1,
        currentAccountGen: session.generation,
        currentPathname: "/thread/side_persist",
        candidateFormalThreadId: "side_persist",
        beforeThreadId: nil,
        evidenceProvider: evidenceBook.provider,
        persist: { _ in false }
      ) {
        try check(ledger.threadState(accountId: "acc1", threadId: "side_persist") == nil)
      } else {
        throw Failure(line: #line)
      }
      try seedVerifiedEmptyFormalThread(
        ledger: &ledger,
        slot: slot,
        threadId: "side_persist",
        source: src1,
        sessionGen: session.generation,
        book: evidenceBook,
        persist: persistOk
      )
      try check(!ledger.beginFormalSendAttempt(
        slot: slot,
        formalThreadId: "side_persist",
        jobId: "job_fail_save",
        attemptSeq: 0,
        sessionGen: session.generation,
        baselineIds: [],
        knownEmptyThread: true,
        sendSource: src1,
        persist: { _ in false }
      ))
      try check(ledger.threadState(accountId: "acc1", threadId: "side_persist")?.pendingAttempt == nil)

      // 2. Establish Turn 1 confirmed boundary (u1, a1) on disk:
      let opT1 = GroupSession.SubmitOperationKey(
        accountId: "acc1",
        groupId: "g1",
        topicEpoch: 0,
        sessionGen: session.generation,
        jobId: "job_t1",
        attemptSeq: 0
      )
      evidenceBook.recordSubmission(operation: opT1, formalThreadId: "side_persist", userId: "u1")
      try check(ledger.beginFormalSendAttempt(
        slot: slot,
        formalThreadId: "side_persist",
        jobId: "job_t1",
        attemptSeq: 0,
        sessionGen: session.generation,
        baselineIds: [],
        knownEmptyThread: true,
        sendSource: src1,
        persist: persistOk
      ))
      try check(ledger.notePollConfirmed(
        slot: slot,
        formalThreadId: "side_persist",
        operation: opT1,
        currentSource: src1,
        currentAccountGen: session.generation,
        pinnedUserId: "u1",
        firstAssistantId: "a1",
        tailRowId: "a1",
        tailRowRole: "assistant",
        evidenceProvider: evidenceBook.provider,
        persist: persistOk
      ))

      // 3. Row 4: Turn 2 attempt 0 hits no_composer / retry_soon and stops during 500ms wait ->
      // revoking (job_t2, attemptSeq: 0) clears pending marker immediately while preserving (u1, a1)!
      try check(ledger.beginFormalSendAttempt(
        slot: slot,
        formalThreadId: "side_persist",
        jobId: "job_t2_wait",
        attemptSeq: 0,
        sessionGen: session.generation,
        baselineIds: ["u1", "a1"],
        knownEmptyThread: false,
        sendSource: src1,
        persist: persistOk
      ))
      // Wrong attemptSeq cannot revoke:
      try check(!ledger.revokeExplicitlyUnsubmitted(slot: slot, formalThreadId: "side_persist", jobId: "job_t2_wait", attemptSeq: 1, persist: persistOk))
      // Exact (jobId, attemptSeq) revokes cleanly and preserves prior confirmed boundary ["u1", "a1"]:
      try check(ledger.revokeExplicitlyUnsubmitted(slot: slot, formalThreadId: "side_persist", jobId: "job_t2_wait", attemptSeq: 0, persist: persistOk))
      try check(ledger.checkBeforeSend(slot: slot, boundFormalThreadId: "side_persist") == .allow(
        formalThreadId: "side_persist",
        priorRowId: "a1",
        priorRowRole: "assistant",
        requiredBaselineIds: ["u1", "a1"]
      ))

      // 4. Row 3: Turn 2 submits before u2 appears, then config generation bumps AND process restarts from disk:
      try check(ledger.beginFormalSendAttempt(
        slot: slot,
        formalThreadId: "side_persist",
        jobId: "job_unsettled",
        attemptSeq: 0,
        sessionGen: session.generation,
        baselineIds: ["u1", "a1"],
        knownEmptyThread: false,
        sendSource: src1,
        persist: persistOk
      ))
      let rawJson = try String(contentsOf: storeFileUrl, encoding: .utf8)
      try check(!rawJson.contains("promptText"))

      // Config generation bump revokes runtime execution lease without discarding unsettled facts:
      try check(session.revoke(.configuration))
      ledger.revokeRuntimeExecution(forAccount: "acc1")
      try check(!ledger.isExclusiveLeaseIntact(
        jobId: "job_unsettled",
        attemptSeq: 0,
        currentSource: src1,
        currentAccountGen: session.generation,
        expectedSessionGen: 0
      ))
      guard case .needsFormalReconciliation(_, let pendingAfterCfg, let boundaryAfterCfg) = ledger.checkBeforeSend(slot: slot, boundFormalThreadId: "side_persist") else {
        throw Failure(line: #line)
      }
      try check(pendingAfterCfg.jobId == "job_unsettled" && boundaryAfterCfg?.requiredBaselineIds == ["u1", "a1"])

      // Simulated process restart loads store from disk with unsettled pendingAttempt & prior boundary intact, and zero runtime leases:
      let reloadedStore = StorePersistence.load(from: storeFileUrl)
      var restartedLedger = GroupSession.PendingTurnLedger(restoring: reloadedStore.groupThreadLedger, existingGroups: reloadedStore.groupChats)
      guard case .needsFormalReconciliation(let rTid, let rPending, let rBoundary) = restartedLedger.checkBeforeSend(slot: slot, boundFormalThreadId: "side_persist") else {
        throw Failure(line: #line)
      }
      try check(rTid == "side_persist" && rPending.jobId == "job_unsettled" && rPending.baselineIds == ["u1", "a1"])
      try check(rBoundary?.requiredBaselineIds == ["u1", "a1"])
      // Pre-submit revocation is forbidden after restart; unsettled stays blocked until u2/a2 appears:
      try check(restartedLedger.applyFormalReconciliation(
        slot: slot,
        formalThreadId: "side_persist",
        jobId: "job_unsettled",
        observation: .revokedBeforeSubmit,
        currentSource: src1,
        currentAccountGen: session.generation
      ) == .blockedUnsettled)
      try check(restartedLedger.applyFormalReconciliation(
        slot: slot,
        formalThreadId: "side_persist",
        jobId: "job_unsettled",
        observation: .unsettled,
        currentSource: src1,
        currentAccountGen: session.generation
      ) == .blockedUnsettled)
    }

    test("Section 2: retireMemberTurns scopes member removal to one group and external agent deletion across all groups, retiring queued/sending/streaming rows and bumping messageTurnGen") {
      let museA = MemberKey(kind: "muse", id: "accA")
      let peerM = MemberKey(kind: "muse", id: "accPeer")
      let ext1Api = MemberKey(kind: "api", id: "ext1")
      let ext1Cli = MemberKey(kind: "cli", id: "ext1")
      let extBackup = MemberKey(kind: "api", id: "ext2")

      func msg(_ id: String, _ sender: MemberKey, _ status: String) -> GroupChatMessage {
        GroupChatMessage(
          id: id, role: "assistant", sender: sender, senderName: sender.id,
          content: status == "streaming" ? "partial" : "", createdAtMs: 1,
          status: status, targets: [], error: nil, stageLabel: nil, hopDepth: 0, autoRoutedChannel: "api"
        )
      }

      var chats = [
        GroupChatRecord(
          id: "g1", name: "Group 1", members: [museA, peerM, ext1Api, extBackup], createdAtMs: 1,
          messages: [
            msg("g1_museA_queued", museA, "queued"),
            msg("g1_peer_streaming", peerM, "streaming"),
            msg("g1_ext1_streaming", ext1Api, "streaming"),
            msg("g1_museA_done", museA, "done")
          ],
          sharedContext: "",
          sharedSkills: [],
          memberRoles: [],
          workflowMode: "parallel",
          maxRelayHops: 2,
          threadBindings: []
        ),
        GroupChatRecord(
          id: "g2", name: "Group 2", members: [museA, ext1Cli], createdAtMs: 1,
          messages: [
            msg("g2_museA_sending", museA, "sending"),
            msg("g2_ext1_queued", ext1Cli, "queued")
          ],
          sharedContext: "",
          sharedSkills: [],
          memberRoles: [],
          workflowMode: "parallel",
          maxRelayHops: 2,
          threadBindings: []
        )
      ]
      var msgGens: [String: Int] = [:]

      // 1. Removing museA from g1 ONLY retires g1's queued/sending/streaming rows for museA (leaving g1 done row, g1 peer, and g2 museA untouched):
      let retiredRemoval = GroupSession.retireMemberTurns(
        for: [museA],
        inGroupId: "g1",
        reason: "成员已移出当前群聊，已终止本轮调度",
        in: &chats,
        generations: &msgGens
      )
      try check(retiredRemoval.map(\.messageId) == ["g1_museA_queued"])
      try check(chats[0].messages[0].status == "error" && msgGens["g1_museA_queued"] == 1)
      try check(chats[0].messages[1].status == "streaming" && (msgGens["g1_peer_streaming"] ?? 0) == 0)
      try check(chats[0].messages[3].status == "done" && (msgGens["g1_museA_done"] ?? 0) == 0)
      try check(chats[1].messages[0].status == "sending" && (msgGens["g2_museA_sending"] ?? 0) == 0)

      // 2. Deleting external agent ext1 retires streaming & queued rows across ALL affected groups and bumps messageTurnGen (blocking late progress & failover):
      let retiredExtDelete = GroupSession.retireMemberTurns(
        for: [ext1Api, ext1Cli],
        inGroupId: nil,
        reason: "外部成员已删除，已停止本轮输出",
        in: &chats,
        generations: &msgGens
      )
      try check(Set(retiredExtDelete.map(\.messageId)) == ["g1_ext1_streaming", "g2_ext1_queued"])
      try check(chats[0].messages[2].status == "error" && msgGens["g1_ext1_streaming"] == 1)
      try check(chats[1].messages[1].status == "error" && msgGens["g2_ext1_queued"] == 1)
      // Peer member in g1 continues unaffected:
      try check(chats[0].messages[1].status == "streaming" && (msgGens["g1_peer_streaming"] ?? 0) == 0)
    }

    test("Review #6548950242 Rule 1: 4-branch creation gate separates placeholder first-send permit from formal binding and retains empty-thread permit across explicit pre-submit failures only on identical source") {
      var ledger = GroupSession.PendingTurnLedger()
      var session = GroupSession()
      let evidenceBook = GroupSession.MockSiteEvidenceBook()
      let slot = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "gDirect", topicEpoch: 0)
      let src1 = session.source(view: view, document: UUID())

      // 1. Unknown creation evidence -> .waitReadOnly, 0 bindings, 0 permits:
      let opUnknown = GroupSession.CreateOperationKey(
        accountId: "acc1", groupId: "gDirect", topicEpoch: 0,
        sessionGen: session.generation, createActionId: "act_unknown", source: src1
      )
      try check(ledger.evaluateCreationGate(
        slot: slot, operation: opUnknown, currentSource: src1, currentAccountGen: session.generation,
        currentPathname: "/thread/legacy_side", candidateFormalThreadId: "legacy_side",
        beforeThreadId: nil, evidenceProvider: evidenceBook.provider
      ) == .waitReadOnly)
      try check(ledger.activeFormalThreadId(for: slot) == nil)
      try check(!ledger.hasValidFirstSendPermit(slot: slot, target: .directFormalThread("legacy_side"), currentSource: src1, currentAccountGen: session.generation))

      // 2. Main-chat / beforeThread exclusion blocks direct formal binding even with creation record:
      let opMain = GroupSession.CreateOperationKey(
        accountId: "acc1", groupId: "gDirect", topicEpoch: 0,
        sessionGen: session.generation, createActionId: "act_main", source: src1
      )
      evidenceBook.recordDirectCreation(operation: opMain, formalThreadId: "main_1")
      if case .rejected = ledger.evaluateCreationGate(
        slot: slot, operation: opMain, currentSource: src1, currentAccountGen: session.generation,
        currentPathname: "/thread/main_1", candidateFormalThreadId: "main_1",
        beforeThreadId: nil, mainChatThreadIds: ["main_1"], evidenceProvider: evidenceBook.provider
      ) {
        // expected
      } else {
        throw Failure(line: #line)
      }
      try check(ledger.activeFormalThreadId(for: slot) == nil)

      // 3. Verified direct empty formal thread -> binds & grants 1-shot permit; survives no_composer/retry_soon revocation on same source:
      let opDirect = GroupSession.CreateOperationKey(
        accountId: "acc1", groupId: "gDirect", topicEpoch: 0,
        sessionGen: session.generation, createActionId: "act_direct_ok", source: src1
      )
      evidenceBook.recordDirectCreation(operation: opDirect, formalThreadId: "fresh_direct")
      try check(ledger.evaluateCreationGate(
        slot: slot, operation: opDirect, currentSource: src1, currentAccountGen: session.generation,
        currentPathname: "/thread/fresh_direct", candidateFormalThreadId: "fresh_direct",
        beforeThreadId: "main_1", mainChatThreadIds: ["main_1"], evidenceProvider: evidenceBook.provider
      ) == .boundDirectFormalThread(threadId: "fresh_direct"))
      try check(ledger.hasValidFirstSendPermit(slot: slot, target: .directFormalThread("fresh_direct"), currentSource: src1, currentAccountGen: session.generation))

      try check(ledger.beginFormalSendAttempt(
        slot: slot, formalThreadId: "fresh_direct", jobId: "job_empty_0", attemptSeq: 0,
        sessionGen: session.generation, baselineIds: [], knownEmptyThread: true,
        sendSource: src1, persist: { _ in true }
      ))
      try check(ledger.threadState(accountId: "acc1", threadId: "fresh_direct")?.pendingAttempt?.knownEmptyThread == true)
      // Explicit pre-submit revocation (no_composer / retry_soon) preserves the empty-thread permit on src1:
      try check(ledger.revokeExplicitlyUnsubmitted(slot: slot, formalThreadId: "fresh_direct", jobId: "job_empty_0", attemptSeq: 0))
      try check(ledger.hasValidFirstSendPermit(slot: slot, target: .directFormalThread("fresh_direct"), currentSource: src1, currentAccountGen: session.generation))

      // Different document source cannot use src1's permit:
      let srcReloaded = session.source(view: view, document: UUID())
      try check(!ledger.hasValidFirstSendPermit(slot: slot, target: .directFormalThread("fresh_direct"), currentSource: srcReloaded, currentAccountGen: session.generation))

      // Same-source retry succeeds once, and delivery_unknown / sent immediately consumes the permit:
      try check(ledger.beginFormalSendAttempt(
        slot: slot, formalThreadId: "fresh_direct", jobId: "job_empty_1", attemptSeq: 0,
        sessionGen: session.generation, baselineIds: [], knownEmptyThread: true,
        sendSource: src1, persist: { _ in true }
      ))
      ledger.markAttemptDeliveryUnknown(slot: slot, jobId: "job_empty_1", attemptSeq: 0)
      try check(!ledger.hasValidFirstSendPermit(slot: slot, target: .directFormalThread("fresh_direct"), currentSource: src1, currentAccountGen: session.generation))
      try check(!ledger.isExclusiveLeaseIntact(jobId: "job_empty_1", attemptSeq: 0, currentSource: src1, currentAccountGen: session.generation, expectedSessionGen: session.generation))

      // Generation bump also clears any remaining permits:
      try check(session.revoke(.configuration))
      ledger.revokeRuntimeExecution(forAccount: "acc1")
      try check(!ledger.hasValidFirstSendPermit(slot: slot, target: .directFormalThread("fresh_direct"), currentSource: src1, currentAccountGen: session.generation))
    }

    test("Review #6548950242 Rule 2: settles old turn across 134 -> 9 UTF-8 byte context-synced retry without requiring retry prose equality, rejects swapped jobId on same attemptSeq, and gates canExecuteTargetedStop") {
      var ledger = GroupSession.PendingTurnLedger()
      let session = GroupSession()
      let evidenceBook = GroupSession.MockSiteEvidenceBook()
      let slot = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "gCtx", topicEpoch: 0)
      let src = session.source(view: view, document: UUID())
      try seedConfirmedFormalThread(
        ledger: &ledger,
        slot: slot,
        threadId: "side_ctx",
        source: src,
        sessionGen: session.generation,
        seedUserId: "hQ",
        seedAssistantId: "hA"
      )

      let prompt134 = "[共享上下文]\n测试背景A\n\n[当前问题]\n同一问\n\n（请直接回答「当前问题」，不要复述上方方括号标题）"
      let retryPrompt9 = "同一问"
      try check(prompt134.utf8.count == 134 && retryPrompt9.utf8.count == 9)

      // Turn 1 sends 134-byte context-wrapped prompt and stops before rendering:
      try check(ledger.beginFormalSendAttempt(
        slot: slot, formalThreadId: "side_ctx", jobId: "job_ctx_1", attemptSeq: 0,
        sessionGen: session.generation, baselineIds: ["hQ", "hA"], knownEmptyThread: false,
        sendSource: src, inMemorySentPrompt: prompt134, persist: { _ in true }
      ))
      try check(ledger.updateFormalSubmittedBaseline(
        slot: slot, formalThreadId: "side_ctx", jobId: "job_ctx_1", attemptSeq: 0,
        baselineIds: ["hQ", "hA"]
      ))

      // 1. Out-of-band different question X or swapped jobId on same attemptSeq=0 MUST NOT settle job_ctx_1:
      let swappedOp = GroupSession.SubmitOperationKey(
        accountId: "acc1", groupId: "gCtx", topicEpoch: 0,
        sessionGen: session.generation, jobId: "job_SWAPPED", attemptSeq: 0
      )
      evidenceBook.recordSubmission(operation: swappedOp, formalThreadId: "side_ctx", userId: "u_X")
      let op1 = GroupSession.SubmitOperationKey(
        accountId: "acc1", groupId: "gCtx", topicEpoch: 0,
        sessionGen: session.generation, jobId: "job_ctx_1", attemptSeq: 0
      )
      try check(ledger.evaluateSubmissionEvidence(operation: op1, expectedFormalThreadId: "side_ctx", provider: evidenceBook.provider) == .mismatch)
      try check(ledger.applyFormalReconciliation(
        slot: slot, formalThreadId: "side_ctx", jobId: "job_ctx_1",
        observation: .confirmedUserTurn(userId: "u_X", firstAssistantId: "a_X", tailRowId: "a_X", tailRowRole: "assistant", threadId: "side_ctx", turnAssistantIds: ["a_X"], observedUserText: "完全不同的旧问 X"),
        currentSource: src, currentAccountGen: session.generation, evidenceProvider: evidenceBook.provider
      ) == .blockedUnsettled)

      // 2. Clear conflicting mock entry and record exact op1 -> u1; retry with 9-byte prompt settles 134-byte original turn cleanly!
      evidenceBook.clearSubmissions()
      evidenceBook.recordSubmission(operation: op1, formalThreadId: "side_ctx", userId: "u1")
      // Comparable prose mismatch against original in-memory 134-byte text still excludes a wrong candidate:
      try check(ledger.applyFormalReconciliation(
        slot: slot, formalThreadId: "side_ctx", jobId: "job_ctx_1",
        observation: .confirmedUserTurn(userId: "u1", firstAssistantId: "a1", tailRowId: "a1", tailRowRole: "assistant", threadId: "side_ctx", turnAssistantIds: ["a1"], observedUserText: "完全不同的旧问 X"),
        currentSource: src, currentAccountGen: session.generation, evidenceProvider: evidenceBook.provider
      ) == .blockedUnsettled)
      // Matching original 134-byte text (or missing original text after disk restart) settles cleanly for the 9-byte retry:
      try check(ledger.applyFormalReconciliation(
        slot: slot, formalThreadId: "side_ctx", jobId: "job_ctx_1",
        observation: .confirmedUserTurn(userId: "u1", firstAssistantId: "a1", tailRowId: "a1", tailRowRole: "assistant", threadId: "side_ctx", turnAssistantIds: ["a1"], observedUserText: prompt134),
        currentSource: src, currentAccountGen: session.generation, evidenceProvider: evidenceBook.provider
      ) == .allow(formalThreadId: "side_ctx", priorRowId: "a1", priorRowRole: "assistant", requiredBaselineIds: ["u1", "a1"]))

      // 3. Turn 2 sends 9-byte retry and checks canExecuteTargetedStop across missing / mismatch / verified:
      let op2 = GroupSession.SubmitOperationKey(
        accountId: "acc1", groupId: "gCtx", topicEpoch: 0,
        sessionGen: session.generation, jobId: "job_ctx_2", attemptSeq: 0
      )
      try check(ledger.beginFormalSendAttempt(
        slot: slot, formalThreadId: "side_ctx", jobId: "job_ctx_2", attemptSeq: 0,
        sessionGen: session.generation, baselineIds: ["hQ", "hA", "u1", "a1"], knownEmptyThread: false,
        sendSource: src, inMemorySentPrompt: retryPrompt9, persist: { _ in true }
      ))
      // Missing evidence -> cannot confirm poll, cannot execute targeted stop:
      try check(!ledger.canExecuteTargetedStop(slot: slot, formalThreadId: "side_ctx", operation: op2, currentSource: src, currentAccountGen: session.generation, evidenceProvider: evidenceBook.provider))
      evidenceBook.recordSubmission(operation: op2, formalThreadId: "side_ctx", userId: "u2")
      try check(ledger.notePollConfirmed(
        slot: slot, formalThreadId: "side_ctx", operation: op2,
        currentSource: src, currentAccountGen: session.generation,
        pinnedUserId: "u2", firstAssistantId: "a2", tailRowId: "a2", tailRowRole: "assistant",
        turnAssistantIds: ["a2"], evidenceProvider: evidenceBook.provider
      ))
      try check(ledger.canExecuteTargetedStop(slot: slot, formalThreadId: "side_ctx", operation: op2, currentSource: src, currentAccountGen: session.generation, evidenceProvider: evidenceBook.provider))
      // Mismatched evidence immediately revokes targeted stop eligibility:
      evidenceBook.recordSubmissionMismatch(forJobId: "job_ctx_2")
      try check(!ledger.canExecuteTargetedStop(slot: slot, formalThreadId: "side_ctx", operation: op2, currentSource: src, currentAccountGen: session.generation, evidenceProvider: evidenceBook.provider))
    }

    test("Review #6548950242 Rule 3a: preserves exact page order [hQ, hA, u1, a1] on disk across attemptSeq 0 -> 1 without prepending requiredBaselineIds and keeps pendingAttempt unsettled if post-submit receipt save fails") {
      let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("muse-order-test-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tmpDir) }
      let storeFileUrl = tmpDir.appendingPathComponent("store.json")

      let session = GroupSession()
      let evidenceBook = GroupSession.MockSiteEvidenceBook()
      let src = session.source(view: view, document: UUID())
      let slot = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "gOrder", topicEpoch: 0)
      var ledger = GroupSession.PendingTurnLedger()
      var store = StorePersistence.createDefaultStore()

      let persistToDisk: (GroupThreadLedgerSnapshot) -> Bool = { snap in
        store.groupThreadLedger = snap
        return StorePersistence.saveAtomic(store, to: storeFileUrl)
      }

      // Turn 1 confirms [u1, a1] after existing history [hQ, hA]:
      try seedConfirmedFormalThread(
        ledger: &ledger,
        slot: slot,
        threadId: "side_order",
        source: src,
        sessionGen: session.generation,
        seedUserId: "hQ",
        seedAssistantId: "hA",
        persist: persistToDisk
      )
      let op1 = GroupSession.SubmitOperationKey(
        accountId: "acc1", groupId: "gOrder", topicEpoch: 0,
        sessionGen: session.generation, jobId: "job_o1", attemptSeq: 0
      )
      evidenceBook.recordSubmission(operation: op1, formalThreadId: "side_order", userId: "u1")
      try check(ledger.beginFormalSendAttempt(
        slot: slot, formalThreadId: "side_order", jobId: "job_o1", attemptSeq: 0,
        sessionGen: session.generation, baselineIds: ["hQ", "hA"], knownEmptyThread: false,
        sendSource: src, persist: persistToDisk
      ))
      try check(ledger.notePollConfirmed(
        slot: slot, formalThreadId: "side_order", operation: op1,
        currentSource: src, currentAccountGen: session.generation,
        pinnedUserId: "u1", firstAssistantId: "a1", tailRowId: "a1", tailRowRole: "assistant",
        turnAssistantIds: ["a1"], evidenceProvider: evidenceBook.provider, persist: persistToDisk
      ))

      // Duplicate IDs in page probe are rejected before send:
      try check(GroupSession.PendingTurnLedger.sanitizePageOrderIds(["hQ", "hA", "hQ"]) == nil)

      // Turn 2 attempt 0 probes partial [hQ, hA, u1] -> sendJs returns retry_soon -> revokeExplicitlyUnsubmitted:
      try check(ledger.beginFormalSendAttempt(
        slot: slot, formalThreadId: "side_order", jobId: "job_o2", attemptSeq: 0,
        sessionGen: session.generation, baselineIds: ["hQ", "hA", "u1"], knownEmptyThread: false,
        sendSource: src, persist: persistToDisk
      ))
      try check(ledger.revokeExplicitlyUnsubmitted(slot: slot, formalThreadId: "side_order", jobId: "job_o2", attemptSeq: 0, persist: persistToDisk))

      // Turn 2 attempt 1 re-probes restored [hQ, hA, u1, a1], persists before input, then script return is dropped:
      try check(ledger.beginFormalSendAttempt(
        slot: slot, formalThreadId: "side_order", jobId: "job_o2", attemptSeq: 1,
        sessionGen: session.generation, baselineIds: ["hQ", "hA", "u1", "a1"], knownEmptyThread: false,
        sendSource: src, persist: persistToDisk
      ))
      ledger.markAttemptDeliveryUnknown(slot: slot, jobId: "job_o2", attemptSeq: 1)

      // Assert disk snapshot equals EXACT ["hQ", "hA", "u1", "a1"] with attemptSeq == 1:
      let loaded = StorePersistence.load(from: storeFileUrl)
      let diskRec = loaded.groupThreadLedger.threads.first { $0.threadId == "side_order" }
      try check(diskRec?.pendingAttempt?.attemptSeq == 1)
      try check(diskRec?.pendingAttempt?.baselineIds == ["hQ", "hA", "u1", "a1"])

      // Also verify post-submit receipt save failure keeps pre-send pendingAttempt unsettled:
      try check(!ledger.updateFormalSubmittedBaseline(
        slot: slot, formalThreadId: "side_order", jobId: "job_o2", attemptSeq: 1,
        baselineIds: ["hQ", "hA", "u1", "a1"], persist: { _ in false }
      ))
      try check(ledger.threadState(accountId: "acc1", threadId: "side_order")?.pendingAttempt?.baselineIds == ["hQ", "hA", "u1", "a1"])
    }

    test("Review #6548950242 Rule 3b: multi-row contiguous assistant chain [u1, a1, a2] blocks [u1, a1], [u1, a1, x], and cross-question [u1, a1, u2, a2], while advancing cleanly on [u1, a1, a2, a3]") {
      var ledger = GroupSession.PendingTurnLedger()
      let session = GroupSession()
      let evidenceBook = GroupSession.MockSiteEvidenceBook()
      let slot = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "gChain", topicEpoch: 0)
      let src = session.source(view: view, document: UUID())

      try seedVerifiedEmptyFormalThread(
        ledger: &ledger,
        slot: slot,
        threadId: "side_chain",
        source: src,
        sessionGen: session.generation,
        book: evidenceBook
      )
      let op1 = GroupSession.SubmitOperationKey(
        accountId: "acc1", groupId: "gChain", topicEpoch: 0,
        sessionGen: session.generation, jobId: "job_c1", attemptSeq: 0
      )
      evidenceBook.recordSubmission(operation: op1, formalThreadId: "side_chain", userId: "u1")
      try check(ledger.beginFormalSendAttempt(
        slot: slot, formalThreadId: "side_chain", jobId: "job_c1", attemptSeq: 0,
        sessionGen: session.generation, baselineIds: [], knownEmptyThread: true,
        sendSource: src, persist: { _ in true }
      ))
      try check(ledger.notePollConfirmed(
        slot: slot, formalThreadId: "side_chain", operation: op1,
        currentSource: src, currentAccountGen: session.generation,
        pinnedUserId: "u1", firstAssistantId: "a1", tailRowId: "a2", tailRowRole: "assistant",
        turnAssistantIds: ["a1", "a2"], evidenceProvider: evidenceBook.provider
      ))
      guard let b2 = ledger.confirmedTurn(forSlot: slot, formalThreadId: "side_chain", jobId: "job_c1") else {
        throw Failure(line: #line)
      }
      try check(b2.assistantChainIds == ["a1", "a2"] && b2.tailId == "a2")

      // Shrinking to [u1, a1] or mutating tail to [u1, a1, x] MUST be rejected and preserve tailId == "a2":
      try check(!ledger.notePollConfirmed(
        slot: slot, formalThreadId: "side_chain", operation: op1,
        currentSource: src, currentAccountGen: session.generation,
        pinnedUserId: "u1", firstAssistantId: "a1", tailRowId: "a1", tailRowRole: "assistant",
        turnAssistantIds: ["a1"], evidenceProvider: evidenceBook.provider
      ))
      try check(!ledger.notePollConfirmed(
        slot: slot, formalThreadId: "side_chain", operation: op1,
        currentSource: src, currentAccountGen: session.generation,
        pinnedUserId: "u1", firstAssistantId: "a1", tailRowId: "x", tailRowRole: "assistant",
        turnAssistantIds: ["a1", "x"], evidenceProvider: evidenceBook.provider
      ))
      try check(ledger.confirmedTurn(forSlot: slot, formalThreadId: "side_chain", jobId: "job_c1")?.tailId == "a2")

      // Cross-question [u1, a1, u2, a2] MUST fail pre-send DOM validation even though [u1, a1, a2] is a whole-page subsequence:
      typealias Row = GroupSession.PendingTurnLedger.DomRow
      try check(!GroupSession.PendingTurnLedger.validatePreSendDomHistory(
        rows: [Row(id: "u1", role: "user"), Row(id: "a1", role: "assistant"), Row(id: "u2", role: "user"), Row(id: "a2", role: "assistant")],
        requiredBoundary: b2,
        allowKnownEmpty: false
      ))
      // Restored contiguous [u1, a1, a2] passes pre-send DOM validation:
      try check(GroupSession.PendingTurnLedger.validatePreSendDomHistory(
        rows: [Row(id: "u1", role: "user"), Row(id: "a1", role: "assistant"), Row(id: "a2", role: "assistant")],
        requiredBoundary: b2,
        allowKnownEmpty: false
      ))

      // Monotonic append [u1, a1, a2, a3] advances confirmed tail to a3:
      try check(ledger.notePollConfirmed(
        slot: slot, formalThreadId: "side_chain", operation: op1,
        currentSource: src, currentAccountGen: session.generation,
        pinnedUserId: "u1", firstAssistantId: "a1", tailRowId: "a3", tailRowRole: "assistant",
        turnAssistantIds: ["a1", "a2", "a3"], evidenceProvider: evidenceBook.provider
      ))
      try check(ledger.confirmedTurn(forSlot: slot, formalThreadId: "side_chain", jobId: "job_c1")?.assistantChainIds == ["a1", "a2", "a3"])
    }

    test("Review #6556286925 Item 3: requiredBaselineIds unifies [userId] + assistantChainIds and rejects missing middle segment [u1, a1, a3] across pre-send validation and settlement") {
      var ledger = GroupSession.PendingTurnLedger()
      let session = GroupSession()
      let evidenceBook = GroupSession.MockSiteEvidenceBook()
      let slot = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "gMid", topicEpoch: 0)
      let src = session.source(view: view, document: UUID())

      try seedVerifiedEmptyFormalThread(
        ledger: &ledger,
        slot: slot,
        threadId: "side_mid",
        source: src,
        sessionGen: session.generation,
        book: evidenceBook
      )
      let op1 = GroupSession.SubmitOperationKey(
        accountId: "acc1", groupId: "gMid", topicEpoch: 0,
        sessionGen: session.generation, jobId: "job_m1", attemptSeq: 0
      )
      evidenceBook.recordSubmission(operation: op1, formalThreadId: "side_mid", userId: "u1")
      try check(ledger.beginFormalSendAttempt(
        slot: slot, formalThreadId: "side_mid", jobId: "job_m1", attemptSeq: 0,
        sessionGen: session.generation, baselineIds: [], knownEmptyThread: true,
        sendSource: src, persist: { _ in true }
      ))
      try check(ledger.notePollConfirmed(
        slot: slot, formalThreadId: "side_mid", operation: op1,
        currentSource: src, currentAccountGen: session.generation,
        pinnedUserId: "u1", firstAssistantId: "a1", tailRowId: "a3", tailRowRole: "assistant",
        turnAssistantIds: ["a1", "a2", "a3"], evidenceProvider: evidenceBook.provider
      ))
      guard let boundary = ledger.confirmedBoundary(forSlot: slot, formalThreadId: "side_mid") else {
        throw Failure(line: #line)
      }
      try check(boundary.requiredBaselineIds == ["u1", "a1", "a2", "a3"])

      if case .allow(_, _, _, let reqIds) = ledger.checkBeforeSend(slot: slot, boundFormalThreadId: "side_mid") {
        try check(reqIds == ["u1", "a1", "a2", "a3"])
      } else {
        throw Failure(line: #line)
      }

      typealias Row = GroupSession.PendingTurnLedger.DomRow
      // Missing middle `a2` ([u1, a1, a3]) or unhydrated role MUST fail pre-send DOM history validation:
      try check(!GroupSession.PendingTurnLedger.validatePreSendDomHistory(
        rows: [Row(id: "u1", role: "user"), Row(id: "a1", role: "assistant"), Row(id: "a3", role: "assistant")],
        requiredBoundary: boundary,
        allowKnownEmpty: false
      ))
      try check(!GroupSession.PendingTurnLedger.validatePreSendDomHistory(
        rows: [Row(id: "u1", role: "user"), Row(id: "a1", role: ""), Row(id: "a2", role: "assistant"), Row(id: "a3", role: "assistant")],
        requiredBoundary: boundary,
        allowKnownEmpty: false
      ))
      // Restored [u1, a1, a2, a3] passes pre-send validation and settles Turn 2 via independent evidence even if script return dropped:
      try check(GroupSession.PendingTurnLedger.validatePreSendDomHistory(
        rows: [Row(id: "u1", role: "user"), Row(id: "a1", role: "assistant"), Row(id: "a2", role: "assistant"), Row(id: "a3", role: "assistant")],
        requiredBoundary: boundary,
        allowKnownEmpty: false
      ))
      let op2 = GroupSession.SubmitOperationKey(
        accountId: "acc1", groupId: "gMid", topicEpoch: 0,
        sessionGen: session.generation, jobId: "job_m2", attemptSeq: 0
      )
      try check(ledger.beginFormalSendAttempt(
        slot: slot, formalThreadId: "side_mid", jobId: "job_m2", attemptSeq: 0,
        sessionGen: session.generation, baselineIds: ["u1", "a1", "a2", "a3"], knownEmptyThread: false,
        sendSource: src, persist: { _ in true }
      ))
      ledger.markAttemptDeliveryUnknown(slot: slot, jobId: "job_m2", attemptSeq: 0)
      evidenceBook.recordSubmission(operation: op2, formalThreadId: "side_mid", userId: "u2")
      let reconcileDecision = ledger.applyFormalReconciliation(
        slot: slot, formalThreadId: "side_mid", jobId: "job_m2",
        observation: .confirmedUserTurn(
          userId: "u2", firstAssistantId: "b1",
          tailRowId: "b1", tailRowRole: "assistant",
          threadId: "side_mid", turnAssistantIds: ["b1"],
          observedUserText: "第二问"
        ),
        currentSource: src, currentAccountGen: session.generation,
        evidenceProvider: evidenceBook.provider
      )
      if case .allow(let tid, let pId, _, let req2) = reconcileDecision {
        try check(tid == "side_mid" && pId == "b1" && req2 == ["u2", "b1"])
      } else {
        throw Failure(line: #line)
      }
    }

    test("Review #6556286925 Item 4: beginCreateAction pre-registers action & initial source before click, waits read-only on delayed route/evidence, and aborts on source change or mismatch") {
      var ledger = GroupSession.PendingTurnLedger()
      let session = GroupSession()
      let evidenceBook = GroupSession.MockSiteEvidenceBook()
      let slot = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "gPreClick", topicEpoch: 0)
      let src1 = session.source(view: view, document: UUID())

      let op = GroupSession.CreateOperationKey(
        accountId: "acc1", groupId: "gPreClick", topicEpoch: 0,
        sessionGen: session.generation, createActionId: "act_pre_1", source: src1
      )
      try check(ledger.beginCreateAction(slot: slot, operation: op, currentAccountGen: session.generation))
      try check(ledger.activeCreateAction(for: slot) == op)
      // Duplicate create registration on same slot while pending is rejected AND preserves `op`:
      let opDup = GroupSession.CreateOperationKey(
        accountId: "acc1", groupId: "gPreClick", topicEpoch: 0,
        sessionGen: session.generation, createActionId: "act_pre_2", source: src1
      )
      try check(!ledger.beginCreateAction(slot: slot, operation: opDup, currentAccountGen: session.generation))
      try check(ledger.activeCreateAction(for: slot) == op)

      // Late/other action (`opDup`) probing or clearing MUST NOT clear the active valid registration `op`:
      evidenceBook.recordDirectCreation(operation: opDup, formalThreadId: "side_intruder")
      if case .rejected = ledger.evaluateCreationGate(
        slot: slot, operation: opDup, currentSource: src1, currentAccountGen: session.generation,
        currentPathname: "/thread/side_intruder", candidateFormalThreadId: "side_intruder",
        beforeThreadId: "main_1", mainChatThreadIds: ["main_1"], evidenceProvider: evidenceBook.provider
      ) {
        try check(ledger.activeCreateAction(for: slot) == op)
      } else {
        throw Failure(line: #line)
      }
      ledger.clearCreateAction(slot: slot, matching: opDup)
      try check(ledger.activeCreateAction(for: slot) == op)

      // Delayed route transition (candidateFormalThreadId still nil after recordDirectCreation) stays .waitReadOnly instead of mismatch:
      evidenceBook.recordDirectCreation(operation: op, formalThreadId: "side_delayed")
      try check(ledger.evaluateCreationGate(
        slot: slot, operation: op, currentSource: src1, currentAccountGen: session.generation,
        currentPathname: "/thread/main_1", candidateFormalThreadId: nil,
        beforeThreadId: "main_1", mainChatThreadIds: ["main_1"], evidenceProvider: evidenceBook.provider
      ) == .waitReadOnly)

      // Once SPA route arrives on /thread/side_delayed on the same source, gate binds once and clears pending create action:
      try check(ledger.evaluateCreationGate(
        slot: slot, operation: op, currentSource: src1, currentAccountGen: session.generation,
        currentPathname: "/thread/side_delayed", candidateFormalThreadId: "side_delayed",
        beforeThreadId: "main_1", mainChatThreadIds: ["main_1"], evidenceProvider: evidenceBook.provider
      ) == .boundDirectFormalThread(threadId: "side_delayed"))
      try check(ledger.activeCreateAction(for: slot) == nil)
      // Duplicate create registration after formal binding is also rejected:
      try check(!ledger.beginCreateAction(slot: slot, operation: opDup, currentAccountGen: session.generation))

      // Source change mid-wait on another slot immediately rejects and clears pending create action:
      let slotNav = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "gPreNav", topicEpoch: 0)
      let opNav = GroupSession.CreateOperationKey(
        accountId: "acc1", groupId: "gPreNav", topicEpoch: 0,
        sessionGen: session.generation, createActionId: "act_nav", source: src1
      )
      try check(ledger.beginCreateAction(slot: slotNav, operation: opNav, currentAccountGen: session.generation))
      let src2 = session.source(view: view, document: UUID())
      if case .rejected = ledger.evaluateCreationGate(
        slot: slotNav, operation: opNav, currentSource: src2, currentAccountGen: session.generation,
        currentPathname: "/thread/new_after_nav", candidateFormalThreadId: "new_after_nav",
        beforeThreadId: nil, evidenceProvider: evidenceBook.provider
      ) {
        try check(ledger.activeCreateAction(for: slotNav) == nil)
      } else {
        throw Failure(line: #line)
      }
    }

    test("Review #6556286925 Item 5, #6559232149 & #6559607645: unsubmitted cleanup latch survives pure in-memory mutations and failed saves, confirms once on real write + file restore without restoring old privileges, and keeps delivery_unknown blocked") {
      var ledger = GroupSession.PendingTurnLedger()
      let session = GroupSession()
      let evidenceBook = GroupSession.MockSiteEvidenceBook()
      let slot = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "gLatch", topicEpoch: 0)
      let src1 = session.source(view: view, document: UUID())

      let createOp = GroupSession.CreateOperationKey(
        accountId: "acc1", groupId: "gLatch", topicEpoch: 0,
        sessionGen: session.generation, createActionId: "act_latch", source: src1
      )
      evidenceBook.recordDirectCreation(operation: createOp, formalThreadId: "side_latch")
      try check(ledger.evaluateCreationGate(
        slot: slot, operation: createOp, currentSource: src1, currentAccountGen: session.generation,
        currentPathname: "/thread/side_latch", candidateFormalThreadId: "side_latch",
        beforeThreadId: nil, evidenceProvider: evidenceBook.provider
      ) == .boundDirectFormalThread(threadId: "side_latch"))

      // 1. In-process empty thread: attempt 0 writes pendingAttempt, hits explicit pre-submit `no_composer` while cleanup save fails:
      try check(ledger.beginFormalSendAttempt(
        slot: slot, formalThreadId: "side_latch", jobId: "job_nc_0", attemptSeq: 0,
        sessionGen: session.generation, baselineIds: [], knownEmptyThread: true,
        sendSource: src1, persist: { _ in true }
      ))
      try check(!ledger.revokeExplicitlyUnsubmitted(
        slot: slot, formalThreadId: "side_latch", jobId: "job_nc_0", attemptSeq: 0,
        persist: { _ in false }
      ))
      try check(ledger.hasPendingUnsubmittedCleanup(slot: slot, formalThreadId: "side_latch"))

      // While disk save still fails, new send attempts and reconciliation are strictly blocked:
      try check(!ledger.beginFormalSendAttempt(
        slot: slot, formalThreadId: "side_latch", jobId: "job_nc_1", attemptSeq: 0,
        sessionGen: session.generation, baselineIds: [], knownEmptyThread: true,
        sendSource: src1, persist: { _ in true }
      ))
      try check(ledger.applyFormalReconciliation(
        slot: slot, formalThreadId: "side_latch", jobId: "job_nc_0",
        observation: .unsettled, currentSource: src1, currentAccountGen: session.generation,
        persist: { _ in false }
      ) == .blockedUnsettled)

      // Once storage recovers in-process, reconciliation cleans up the unsubmitted record and preserves same-source 1-shot FirstSendPermit:
      if case .allow = ledger.applyFormalReconciliation(
        slot: slot, formalThreadId: "side_latch", jobId: "job_nc_0",
        observation: .unsettled, currentSource: src1, currentAccountGen: session.generation,
        persist: { _ in true }
      ) {
        try check(!ledger.hasPendingUnsubmittedCleanup(slot: slot, formalThreadId: "side_latch"))
      } else {
        throw Failure(line: #line)
      }
      let src2 = session.source(view: view, document: UUID())
      try check(!ledger.hasValidFirstSendPermit(slot: slot, target: .directFormalThread("side_latch"), currentSource: src2, currentAccountGen: session.generation))
      try check(ledger.hasValidFirstSendPermit(slot: slot, target: .directFormalThread("side_latch"), currentSource: src1, currentAccountGen: session.generation))
      try check(ledger.beginFormalSendAttempt(
        slot: slot, formalThreadId: "side_latch", jobId: "job_nc_recovered", attemptSeq: 0,
        sessionGen: session.generation, baselineIds: [], knownEmptyThread: true,
        sendSource: src1, persist: { _ in true }
      ))

      // Confirm non-empty Turn 1 history `[u1, a1]` on `side_latch`:
      let opHist = GroupSession.SubmitOperationKey(
        accountId: "acc1", groupId: "gLatch", topicEpoch: 0,
        sessionGen: session.generation, jobId: "job_nc_recovered", attemptSeq: 0
      )
      evidenceBook.recordSubmission(operation: opHist, formalThreadId: "side_latch", userId: "u1")
      try check(ledger.notePollConfirmed(
        slot: slot, formalThreadId: "side_latch", operation: opHist,
        currentSource: src1, currentAccountGen: session.generation,
        pinnedUserId: "u1", firstAssistantId: "a1", tailRowId: "a1", tailRowRole: "assistant",
        turnAssistantIds: ["a1"], evidenceProvider: evidenceBook.provider
      ))

      // 2. Review #6559232149 & #6559607645: pure in-memory mutations on other groups (e.g. `advanceTopicEpoch(forGroup: "gOtherMem")`
      //    without writing a file) and failed writes MUST preserve `hasPendingUnsubmittedCleanup == true` on `side_latch`!
      let slotUnknown = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "gUnknownCtrl", topicEpoch: 0)
      try seedConfirmedFormalThread(
        ledger: &ledger,
        slot: slotUnknown,
        threadId: "side_unknown_ctrl",
        source: src1,
        sessionGen: session.generation,
        seedUserId: "hu1",
        seedAssistantId: "ha1"
      )
      try check(ledger.beginFormalSendAttempt(
        slot: slotUnknown, formalThreadId: "side_unknown_ctrl", jobId: "job_unk_0", attemptSeq: 0,
        sessionGen: session.generation, baselineIds: ["hu1", "ha1"], knownEmptyThread: false,
        sendSource: src1, persist: { _ in true }
      ))
      ledger.markAttemptDeliveryUnknown(slot: slotUnknown, jobId: "job_unk_0", attemptSeq: 0)

      try check(ledger.beginFormalSendAttempt(
        slot: slot, formalThreadId: "side_latch", jobId: "job_turn2_unsub", attemptSeq: 0,
        sessionGen: session.generation, baselineIds: ["u1", "a1"], knownEmptyThread: false,
        sendSource: src1, persist: { _ in true }
      ))
      try check(!ledger.revokeExplicitlyUnsubmitted(
        slot: slot, formalThreadId: "side_latch", jobId: "job_turn2_unsub", attemptSeq: 0,
        persist: { _ in false }
      ))
      try check(ledger.hasPendingUnsubmittedCleanup(slot: slot, formalThreadId: "side_latch"))

      // Pure in-memory mutations (no `persist:` closure) and failed durable writes MUST NOT clear `side_latch`'s cleanup latch:
      try check(ledger.advanceTopicEpoch(forGroup: "gOtherInMemory"))
      try check(ledger.hasPendingUnsubmittedCleanup(slot: slot, formalThreadId: "side_latch"))
      let slotOtherMem = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc1", groupId: "gOtherInMemory", topicEpoch: 1)
      try seedVerifiedEmptyFormalThread(
        ledger: &ledger,
        slot: slotOtherMem,
        threadId: "side_other_mem",
        source: src1,
        sessionGen: session.generation
      )
      try check(ledger.hasPendingUnsubmittedCleanup(slot: slot, formalThreadId: "side_latch"))
      try check(ledger.applyFormalReconciliation(
        slot: slot, formalThreadId: "side_latch", jobId: "job_turn2_unsub",
        observation: .unsettled, currentSource: src1, currentAccountGen: session.generation
      ) == .blockedUnsettled)
      try check(ledger.hasPendingUnsubmittedCleanup(slot: slot, formalThreadId: "side_latch"))
      try check(!ledger.advanceTopicEpoch(forGroup: "gOtherFailWrite", persist: { _ in false }))
      try check(ledger.hasPendingUnsubmittedCleanup(slot: slot, formalThreadId: "side_latch"))

      // Storage recovers: a real durable write confirms ONCE, clears the cleanup latch, writes the snapshot file,
      // and `PendingTurnLedger(restoring:)` reconstructs cleanly:
      let tempFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("muse-ledger-restore-\(UUID().uuidString).json")
      defer { try? FileManager.default.removeItem(at: tempFile) }
      var durableWriteCalls = 0
      try check(ledger.advanceTopicEpoch(forGroup: "gOtherDurableWrite", persist: { snap in
        durableWriteCalls += 1
        do {
          let data = try JSONEncoder().encode(snap)
          try data.write(to: tempFile, options: .atomic)
          return true
        } catch {
          return false
        }
      }))
      try check(durableWriteCalls == 1)
      try check(!ledger.hasPendingUnsubmittedCleanup(slot: slot, formalThreadId: "side_latch"))

      let decodedFromDisk = try JSONDecoder().decode(GroupThreadLedgerSnapshot.self, from: Data(contentsOf: tempFile))
      var restored = GroupSession.PendingTurnLedger(restoring: decodedFromDisk)

      // Old execution leases and FirstSendPermits MUST NOT be restored after reconstruction:
      try check(!restored.isExclusiveLeaseIntact(
        jobId: "job_turn2_unsub", attemptSeq: 0,
        currentSource: src1, currentAccountGen: session.generation, expectedSessionGen: session.generation
      ))
      try check(!restored.hasValidFirstSendPermit(
        slot: slot, target: .directFormalThread("side_latch"),
        currentSource: src1, currentAccountGen: session.generation
      ))

      // Reconstructed `side_latch` preserves `[u1, a1]` and allows the user to initiate a new send attempt:
      if case .allow(let tid, let pId, let pRole, let reqIds) = restored.checkBeforeSend(slot: slot, boundFormalThreadId: "side_latch") {
        try check(tid == "side_latch" && pId == "a1" && pRole == "assistant" && reqIds == ["u1", "a1"])
      } else {
        throw Failure(line: #line)
      }
      let srcAfterRestart = session.source(view: view, document: UUID())
      try check(restored.beginFormalSendAttempt(
        slot: slot, formalThreadId: "side_latch", jobId: "job_turn2_user_retry", attemptSeq: 0,
        sessionGen: session.generation, baselineIds: ["u1", "a1"], knownEmptyThread: false,
        sendSource: srcAfterRestart, persist: { _ in true }
      ))

      // Control: `delivery_unknown` on `slotUnknown` remains unsettled and continues returning `.blockedUnsettled`!
      if case .needsFormalReconciliation(let unkTid, let unkPending, _) = restored.checkBeforeSend(slot: slotUnknown, boundFormalThreadId: "side_unknown_ctrl") {
        try check(unkTid == "side_unknown_ctrl" && unkPending.jobId == "job_unk_0")
        try check(restored.applyFormalReconciliation(
          slot: slotUnknown, formalThreadId: "side_unknown_ctrl", jobId: "job_unk_0",
          observation: .unsettled, currentSource: srcAfterRestart, currentAccountGen: session.generation
        ) == .blockedUnsettled)
      } else {
        throw Failure(line: #line)
      }
    }

    test("LiveSiteEvidenceBook: unrecorded .unknown, verified direct/placeholder ingestion, and monotonic conflict latching") {
      final class DummyView {}
      let view = DummyView()
      let session = GroupSession()
      let doc1 = UUID()
      let doc2 = UUID()
      let src1 = session.source(view: view, document: doc1)
      let src2 = session.source(view: view, document: doc2)
      let liveBook = GroupSession.LiveSiteEvidenceBook()
      let provider = liveBook.provider

      let createOp1 = GroupSession.CreateOperationKey(
        accountId: "acc_live",
        groupId: "g_live",
        topicEpoch: 0,
        sessionGen: session.generation,
        createActionId: "act_direct_1",
        source: src1
      )
      let submitOp1 = GroupSession.SubmitOperationKey(
        accountId: "acc_live",
        groupId: "g_live",
        topicEpoch: 0,
        sessionGen: session.generation,
        jobId: "job_live_1",
        attemptSeq: 0
      )

      // 1. Unrecorded queries MUST return `.unknown`:
      try check(provider.readCreation(GroupSession.CreationEvidenceQuery(
        operation: createOp1,
        currentSource: src1,
        currentPathname: "/thread/side_live_1",
        candidateFormalThreadId: "side_live_1"
      )) == .unknown)
      try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
        operation: submitOp1,
        expectedFormalThreadId: "side_live_1",
        expectedCreateActionId: nil
      )) == .unknown)

      // 2. Reject wrong accountId, wrong documentBinding, or stale sessionGen:
      try check(!liveBook.ingestPageMessage(
        [
          "kind": "creation_verified",
          "accountId": "wrong_acc",
          "groupId": "g_live",
          "topicEpoch": 0,
          "sessionGen": session.generation,
          "createActionId": "act_direct_1",
          "documentBinding": doc1.uuidString,
          "targetKind": "direct_formal",
          "formalThreadId": "side_live_1"
        ],
        accountId: "acc_live",
        currentGeneration: session.generation,
        verifiedSource: src1,
        expectedDocumentBinding: doc1.uuidString
      ))
      try check(!liveBook.ingestPageMessage(
        [
          "kind": "creation_verified",
          "accountId": "acc_live",
          "groupId": "g_live",
          "topicEpoch": 0,
          "sessionGen": session.generation,
          "createActionId": "act_direct_1",
          "documentBinding": doc2.uuidString,
          "targetKind": "direct_formal",
          "formalThreadId": "side_live_1"
        ],
        accountId: "acc_live",
        currentGeneration: session.generation,
        verifiedSource: src1,
        expectedDocumentBinding: doc1.uuidString
      ))

      // 3. Valid direct formal creation + idempotent duplicate:
      try check(liveBook.ingestPageMessage(
        [
          "kind": "creation_verified",
          "accountId": "acc_live",
          "groupId": "g_live",
          "topicEpoch": 0,
          "sessionGen": session.generation,
          "createActionId": "act_direct_1",
          "documentBinding": doc1.uuidString,
          "targetKind": "direct_formal",
          "formalThreadId": "side_live_1"
        ],
        accountId: "acc_live",
        currentGeneration: session.generation,
        verifiedSource: src1,
        expectedDocumentBinding: doc1.uuidString
      ))
      try check(provider.readCreation(GroupSession.CreationEvidenceQuery(
        operation: createOp1,
        currentSource: src1,
        currentPathname: "/thread/side_live_1",
        candidateFormalThreadId: "side_live_1"
      )) == .verified(operation: createOp1, target: .directFormalThread("side_live_1")))
      // Querying from rotated document `src2` must return `.mismatch`:
      try check(provider.readCreation(GroupSession.CreationEvidenceQuery(
        operation: createOp1,
        currentSource: src2,
        currentPathname: "/thread/side_live_1",
        candidateFormalThreadId: "side_live_1"
      )) == .mismatch)

      // Conflicting second creation receipt for same `act_direct_1` monotonically latches `.mismatch`:
      try check(!liveBook.ingestPageMessage(
        [
          "kind": "creation_verified",
          "accountId": "acc_live",
          "groupId": "g_live",
          "topicEpoch": 0,
          "sessionGen": session.generation,
          "createActionId": "act_direct_1",
          "documentBinding": doc1.uuidString,
          "targetKind": "direct_formal",
          "formalThreadId": "side_live_conflict"
        ],
        accountId: "acc_live",
        currentGeneration: session.generation,
        verifiedSource: src1,
        expectedDocumentBinding: doc1.uuidString
      ))
      try check(provider.readCreation(GroupSession.CreationEvidenceQuery(
        operation: createOp1,
        currentSource: src1,
        currentPathname: "/thread/side_live_1",
        candidateFormalThreadId: "side_live_1"
      )) == .mismatch)

      // 4. Dedicated placeholder creation + first-send submission promotion:
      let phOp = GroupSession.CreateOperationKey(
        accountId: "acc_live",
        groupId: "g_live",
        topicEpoch: 1,
        sessionGen: session.generation,
        createActionId: "act_ph_1",
        source: src1
      )
      try check(liveBook.ingestPageMessage(
        [
          "kind": "creation_verified",
          "accountId": "acc_live",
          "groupId": "g_live",
          "topicEpoch": 1,
          "sessionGen": session.generation,
          "createActionId": "act_ph_1",
          "documentBinding": doc1.uuidString,
          "targetKind": "dedicated_placeholder",
          "formalThreadId": ""
        ],
        accountId: "acc_live",
        currentGeneration: session.generation,
        verifiedSource: src1,
        expectedDocumentBinding: doc1.uuidString
      ))
      try check(provider.readCreation(GroupSession.CreationEvidenceQuery(
        operation: phOp,
        currentSource: src1,
        currentPathname: "/thread/new",
        candidateFormalThreadId: nil
      )) == .verified(operation: phOp, target: .dedicatedPlaceholder))

      let phSubmitOp = GroupSession.SubmitOperationKey(
        accountId: "acc_live",
        groupId: "g_live",
        topicEpoch: 1,
        sessionGen: session.generation,
        jobId: "job_ph_1",
        attemptSeq: 0
      )
      try check(liveBook.ingestPageMessage(
        [
          "kind": "submission_verified",
          "accountId": "acc_live",
          "groupId": "g_live",
          "topicEpoch": 1,
          "sessionGen": session.generation,
          "jobId": "job_ph_1",
          "attemptSeq": 0,
          "createActionId": "act_ph_1",
          "documentBinding": doc1.uuidString,
          "formalThreadId": "side_promoted_1",
          "userId": "u_prom_1"
        ],
        accountId: "acc_live",
        currentGeneration: session.generation,
        verifiedSource: src1,
        expectedDocumentBinding: doc1.uuidString
      ))
      try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
        operation: phSubmitOp,
        expectedFormalThreadId: "side_promoted_1",
        expectedCreateActionId: "act_ph_1"
      )) == .verified(GroupSession.VerifiedSubmission(
        operation: phSubmitOp,
        formalThreadId: "side_promoted_1",
        userId: "u_prom_1",
        createActionId: "act_ph_1"
      )))
      try check(provider.readCreation(GroupSession.CreationEvidenceQuery(
        operation: phOp,
        currentSource: src1,
        currentPathname: "/thread/side_promoted_1",
        candidateFormalThreadId: "side_promoted_1"
      )) == .verified(operation: phOp, target: .directFormalThread("side_promoted_1")))

      // Conflicting second submission receipt for `job_ph_1` monotonically latches `.mismatch`:
      try check(!liveBook.ingestPageMessage(
        [
          "kind": "submission_verified",
          "accountId": "acc_live",
          "groupId": "g_live",
          "topicEpoch": 1,
          "sessionGen": session.generation,
          "jobId": "job_ph_1",
          "attemptSeq": 0,
          "createActionId": "act_ph_1",
          "documentBinding": doc1.uuidString,
          "formalThreadId": "side_promoted_1",
          "userId": "u_conflict"
        ],
        accountId: "acc_live",
        currentGeneration: session.generation,
        verifiedSource: src1,
        expectedDocumentBinding: doc1.uuidString
      ))
      try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
        operation: phSubmitOp,
        expectedFormalThreadId: "side_promoted_1",
        expectedCreateActionId: "act_ph_1"
      )) == .mismatch)

      liveBook.purgeAccount("acc_live")
      try check(provider.readCreation(GroupSession.CreationEvidenceQuery(
        operation: createOp1,
        currentSource: src1,
        currentPathname: "/thread/side_live_1",
        candidateFormalThreadId: "side_live_1"
      )) == .unknown)
      try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
        operation: phSubmitOp,
        expectedFormalThreadId: "side_promoted_1",
        expectedCreateActionId: "act_ph_1"
      )) == .unknown)
    }

    test("Review #6563938981 Item 2: LiveSiteEvidenceBook supports consecutive turns A -> B -> C on same slot with attemptSeq 0 across both query/write orders, keeps prior verified records intact, blocks wrong-task settlement, and rejects cross-turn aliasing") {
      var ledger = GroupSession.PendingTurnLedger()
      let session = GroupSession()
      let doc = UUID()
      let src = session.source(view: view, document: doc)
      let liveBook = GroupSession.LiveSiteEvidenceBook()
      let provider = liveBook.provider
      let slot = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc_seq", groupId: "g_seq", topicEpoch: 0)

      try seedConfirmedFormalThread(
        ledger: &ledger,
        slot: slot,
        threadId: "side_seq",
        source: src,
        sessionGen: session.generation,
        seedUserId: "hQ",
        seedAssistantId: "hA",
        persist: { _ in true }
      )

      let prompt134 = String(repeating: "a", count: 125) + "同一问"
      let retryPrompt9 = "同一问"
      try check(prompt134.utf8.count == 134 && retryPrompt9.utf8.count == 9)

      // Turn A (first attempt `attemptSeq: 0`, 134-byte wrapped prompt):
      let opA = GroupSession.SubmitOperationKey(
        accountId: "acc_seq",
        groupId: "g_seq",
        topicEpoch: 0,
        sessionGen: session.generation,
        jobId: "job_seq_A",
        attemptSeq: 0
      )
      try check(ledger.beginFormalSendAttempt(
        slot: slot,
        formalThreadId: "side_seq",
        jobId: "job_seq_A",
        attemptSeq: 0,
        sessionGen: session.generation,
        baselineIds: ["hQ", "hA"],
        knownEmptyThread: false,
        sendSource: src,
        inMemorySentPrompt: prompt134,
        persist: { _ in true }
      ))
      try check(ledger.updateFormalSubmittedBaseline(
        slot: slot,
        formalThreadId: "side_seq",
        jobId: "job_seq_A",
        attemptSeq: 0,
        baselineIds: ["hQ", "hA"]
      ))

      // Wrong task (`job_WRONG`, `attemptSeq: 0`) recorded on another thread MUST NOT settle `job_seq_A`:
      try check(liveBook.ingestPageMessage(
        [
          "kind": "submission_verified",
          "accountId": "acc_seq",
          "groupId": "g_other",
          "topicEpoch": 0,
          "sessionGen": session.generation,
          "jobId": "job_WRONG",
          "attemptSeq": 0,
          "documentBinding": doc.uuidString,
          "formalThreadId": "side_other",
          "userId": "u_wrong"
        ],
        accountId: "acc_seq",
        currentGeneration: session.generation,
        verifiedSource: src,
        expectedDocumentBinding: doc.uuidString
      ))
      try check(ledger.evaluateSubmissionEvidence(operation: opA, expectedFormalThreadId: "side_seq", provider: provider) == .unknown)
      try check(ledger.applyFormalReconciliation(
        slot: slot,
        formalThreadId: "side_seq",
        jobId: "job_seq_A",
        observation: .confirmedUserTurn(
          userId: "u_wrong",
          firstAssistantId: "a_wrong",
          tailRowId: "a_wrong",
          tailRowRole: "assistant",
          threadId: "side_seq",
          turnAssistantIds: ["a_wrong"],
          observedUserText: prompt134
        ),
        currentSource: src,
        currentAccountGen: session.generation,
        evidenceProvider: provider
      ) == .blockedUnsettled)

      // Ingest Turn A's real submission receipt (`job_seq_A`, `attemptSeq: 0` -> `u_A`) WITHOUT clearing cache:
      try check(liveBook.ingestPageMessage(
        [
          "kind": "submission_verified",
          "accountId": "acc_seq",
          "groupId": "g_seq",
          "topicEpoch": 0,
          "sessionGen": session.generation,
          "jobId": "job_seq_A",
          "attemptSeq": 0,
          "documentBinding": doc.uuidString,
          "formalThreadId": "side_seq",
          "userId": "u_A"
        ],
        accountId: "acc_seq",
        currentGeneration: session.generation,
        verifiedSource: src,
        expectedDocumentBinding: doc.uuidString
      ))
      // Comparable prose mismatch still blocks settlement:
      try check(ledger.applyFormalReconciliation(
        slot: slot,
        formalThreadId: "side_seq",
        jobId: "job_seq_A",
        observation: .confirmedUserTurn(
          userId: "u_A",
          firstAssistantId: "a_A",
          tailRowId: "a_A",
          tailRowRole: "assistant",
          threadId: "side_seq",
          turnAssistantIds: ["a_A"],
          observedUserText: "完全不同的旧问 X"
        ),
        currentSource: src,
        currentAccountGen: session.generation,
        evidenceProvider: provider
      ) == .blockedUnsettled)
      // Settle Turn A cleanly:
      try check(ledger.applyFormalReconciliation(
        slot: slot,
        formalThreadId: "side_seq",
        jobId: "job_seq_A",
        observation: .confirmedUserTurn(
          userId: "u_A",
          firstAssistantId: "a_A",
          tailRowId: "a_A",
          tailRowRole: "assistant",
          threadId: "side_seq",
          turnAssistantIds: ["a_A"],
          observedUserText: prompt134
        ),
        currentSource: src,
        currentAccountGen: session.generation,
        evidenceProvider: provider
      ) == .allow(formalThreadId: "side_seq", priorRowId: "a_A", priorRowRole: "assistant", requiredBaselineIds: ["u_A", "a_A"]))

      // Turn B on the SAME `liveBook` and `ledger` (no rebuild, no cache clear, `attemptSeq: 0`),
      // Order 1: Query B BEFORE B's receipt arrives!
      let opB = GroupSession.SubmitOperationKey(
        accountId: "acc_seq",
        groupId: "g_seq",
        topicEpoch: 0,
        sessionGen: session.generation,
        jobId: "job_seq_B",
        attemptSeq: 0
      )
      try check(ledger.beginFormalSendAttempt(
        slot: slot,
        formalThreadId: "side_seq",
        jobId: "job_seq_B",
        attemptSeq: 0,
        sessionGen: session.generation,
        baselineIds: ["hQ", "hA", "u_A", "a_A"],
        knownEmptyThread: false,
        sendSource: src,
        inMemorySentPrompt: retryPrompt9,
        persist: { _ in true }
      ))
      // While B's receipt has NOT arrived yet, querying B MUST return `.unknown` (wait), NEVER `.mismatch`!
      try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
        operation: opB,
        expectedFormalThreadId: "side_seq",
        expectedCreateActionId: nil
      )) == .unknown)
      try check(ledger.evaluateSubmissionEvidence(operation: opB, expectedFormalThreadId: "side_seq", provider: provider) == .unknown)
      try check(!ledger.canExecuteTargetedStop(
        slot: slot,
        formalThreadId: "side_seq",
        operation: opB,
        currentSource: src,
        currentAccountGen: session.generation,
        evidenceProvider: provider
      ))
      // Completed A's cached record MUST NOT allow settling pending B:
      try check(!ledger.notePollConfirmed(
        slot: slot,
        formalThreadId: "side_seq",
        operation: opB,
        currentSource: src,
        currentAccountGen: session.generation,
        pinnedUserId: "u_B",
        firstAssistantId: "a_B",
        tailRowId: "a_B",
        tailRowRole: "assistant",
        turnAssistantIds: ["a_B"],
        evidenceProvider: provider
      ))
      // Now B's receipt arrives (`job_seq_B`, `attemptSeq: 0` -> `u_B`):
      try check(liveBook.ingestPageMessage(
        [
          "kind": "submission_verified",
          "accountId": "acc_seq",
          "groupId": "g_seq",
          "topicEpoch": 0,
          "sessionGen": session.generation,
          "jobId": "job_seq_B",
          "attemptSeq": 0,
          "documentBinding": doc.uuidString,
          "formalThreadId": "side_seq",
          "userId": "u_B"
        ],
        accountId: "acc_seq",
        currentGeneration: session.generation,
        verifiedSource: src,
        expectedDocumentBinding: doc.uuidString
      ))
      try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
        operation: opB,
        expectedFormalThreadId: "side_seq",
        expectedCreateActionId: nil
      )) == .verified(GroupSession.VerifiedSubmission(
        operation: opB,
        formalThreadId: "side_seq",
        userId: "u_B",
        createActionId: nil
      )))
      // Turn A's record MUST remain unchanged:
      try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
        operation: opA,
        expectedFormalThreadId: "side_seq",
        expectedCreateActionId: nil
      )) == .verified(GroupSession.VerifiedSubmission(
        operation: opA,
        formalThreadId: "side_seq",
        userId: "u_A",
        createActionId: nil
      )))
      try check(ledger.notePollConfirmed(
        slot: slot,
        formalThreadId: "side_seq",
        operation: opB,
        currentSource: src,
        currentAccountGen: session.generation,
        pinnedUserId: "u_B",
        firstAssistantId: "a_B",
        tailRowId: "a_B",
        tailRowRole: "assistant",
        turnAssistantIds: ["a_B"],
        evidenceProvider: provider
      ))
      try check(ledger.canExecuteTargetedStop(
        slot: slot,
        formalThreadId: "side_seq",
        operation: opB,
        currentSource: src,
        currentAccountGen: session.generation,
        evidenceProvider: provider
      ))

      // Turn C on the SAME `liveBook` and `ledger` (`attemptSeq: 0`),
      // Order 2: Write C's receipt FIRST before any query for C!
      let opC = GroupSession.SubmitOperationKey(
        accountId: "acc_seq",
        groupId: "g_seq",
        topicEpoch: 0,
        sessionGen: session.generation,
        jobId: "job_seq_C",
        attemptSeq: 0
      )
      try check(ledger.beginFormalSendAttempt(
        slot: slot,
        formalThreadId: "side_seq",
        jobId: "job_seq_C",
        attemptSeq: 0,
        sessionGen: session.generation,
        baselineIds: ["hQ", "hA", "u_A", "a_A", "u_B", "a_B"],
        knownEmptyThread: false,
        sendSource: src,
        inMemorySentPrompt: "第三问",
        persist: { _ in true }
      ))
      try check(liveBook.ingestPageMessage(
        [
          "kind": "submission_verified",
          "accountId": "acc_seq",
          "groupId": "g_seq",
          "topicEpoch": 0,
          "sessionGen": session.generation,
          "jobId": "job_seq_C",
          "attemptSeq": 0,
          "documentBinding": doc.uuidString,
          "formalThreadId": "side_seq",
          "userId": "u_C"
        ],
        accountId: "acc_seq",
        currentGeneration: session.generation,
        verifiedSource: src,
        expectedDocumentBinding: doc.uuidString
      ))
      // C settles cleanly while BOTH A and B remain `.verified` and unchanged!
      try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
        operation: opC,
        expectedFormalThreadId: "side_seq",
        expectedCreateActionId: nil
      )) == .verified(GroupSession.VerifiedSubmission(
        operation: opC,
        formalThreadId: "side_seq",
        userId: "u_C",
        createActionId: nil
      )))
      try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
        operation: opA,
        expectedFormalThreadId: "side_seq",
        expectedCreateActionId: nil
      )) == .verified(GroupSession.VerifiedSubmission(
        operation: opA,
        formalThreadId: "side_seq",
        userId: "u_A",
        createActionId: nil
      )))
      try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
        operation: opB,
        expectedFormalThreadId: "side_seq",
        expectedCreateActionId: nil
      )) == .verified(GroupSession.VerifiedSubmission(
        operation: opB,
        formalThreadId: "side_seq",
        userId: "u_B",
        createActionId: nil
      )))
      try check(ledger.notePollConfirmed(
        slot: slot,
        formalThreadId: "side_seq",
        operation: opC,
        currentSource: src,
        currentAccountGen: session.generation,
        pinnedUserId: "u_C",
        firstAssistantId: "a_C",
        tailRowId: "a_C",
        tailRowRole: "assistant",
        turnAssistantIds: ["a_C"],
        evidenceProvider: provider
      ))
      try check(ledger.canExecuteTargetedStop(
        slot: slot,
        formalThreadId: "side_seq",
        operation: opC,
        currentSource: src,
        currentAccountGen: session.generation,
        evidenceProvider: provider
      ))

      // Contradictory receipt for the SAME operation `opC` latches `opC` as `.mismatch` and revokes targeted stop,
      // WITHOUT poisoning already-completed A or B:
      try check(!liveBook.ingestPageMessage(
        [
          "kind": "submission_verified",
          "accountId": "acc_seq",
          "groupId": "g_seq",
          "topicEpoch": 0,
          "sessionGen": session.generation,
          "jobId": "job_seq_C",
          "attemptSeq": 0,
          "documentBinding": doc.uuidString,
          "formalThreadId": "side_seq",
          "userId": "u_C_contradict"
        ],
        accountId: "acc_seq",
        currentGeneration: session.generation,
        verifiedSource: src,
        expectedDocumentBinding: doc.uuidString
      ))
      try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
        operation: opC,
        expectedFormalThreadId: "side_seq",
        expectedCreateActionId: nil
      )) == .mismatch)
      try check(!ledger.canExecuteTargetedStop(
        slot: slot,
        formalThreadId: "side_seq",
        operation: opC,
        currentSource: src,
        currentAccountGen: session.generation,
        evidenceProvider: provider
      ))

      // Turn D (`job_seq_D`, `attemptSeq: 0`) whose result ERRONEOUSLY points to Turn A (`u_A`) MUST be rejected
      // and latched as `.mismatch` for D, while Turn A and Turn B remain `.verified`!
      let opD = GroupSession.SubmitOperationKey(
        accountId: "acc_seq",
        groupId: "g_seq",
        topicEpoch: 0,
        sessionGen: session.generation,
        jobId: "job_seq_D",
        attemptSeq: 0
      )
      try check(!liveBook.ingestPageMessage(
        [
          "kind": "submission_verified",
          "accountId": "acc_seq",
          "groupId": "g_seq",
          "topicEpoch": 0,
          "sessionGen": session.generation,
          "jobId": "job_seq_D",
          "attemptSeq": 0,
          "documentBinding": doc.uuidString,
          "formalThreadId": "side_seq",
          "userId": "u_A"
        ],
        accountId: "acc_seq",
        currentGeneration: session.generation,
        verifiedSource: src,
        expectedDocumentBinding: doc.uuidString
      ))
      try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
        operation: opD,
        expectedFormalThreadId: "side_seq",
        expectedCreateActionId: nil
      )) == .mismatch)
      // Querying `job_seq_A` with wrong `attemptSeq: 1` returns `.mismatch`, while `opA` (`attemptSeq: 0`) and `opB` remain `.verified`:
      let opAWrongAttempt = GroupSession.SubmitOperationKey(
        accountId: "acc_seq",
        groupId: "g_seq",
        topicEpoch: 0,
        sessionGen: session.generation,
        jobId: "job_seq_A",
        attemptSeq: 1
      )
      try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
        operation: opAWrongAttempt,
        expectedFormalThreadId: "side_seq",
        expectedCreateActionId: nil
      )) == .mismatch)
      try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
        operation: opA,
        expectedFormalThreadId: "side_seq",
        expectedCreateActionId: nil
      )) == .verified(GroupSession.VerifiedSubmission(
        operation: opA,
        formalThreadId: "side_seq",
        userId: "u_A",
        createActionId: nil
      )))
      try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
        operation: opB,
        expectedFormalThreadId: "side_seq",
        expectedCreateActionId: nil
      )) == .verified(GroupSession.VerifiedSubmission(
        operation: opB,
        formalThreadId: "side_seq",
        userId: "u_B",
        createActionId: nil
      )))
    }

    test("Review #6563938981 Item 3: LiveSiteEvidenceBook per-account purge removes both verified and mismatch creation/submission states only for deleted account and is idempotent") {
      let session = GroupSession()
      let docAlpha = UUID()
      let docBeta = UUID()
      let srcAlpha = session.source(view: view, document: docAlpha)
      let srcBeta = session.source(view: view, document: docBeta)
      let liveBook = GroupSession.LiveSiteEvidenceBook()
      let provider = liveBook.provider

      func seedAccount(
        _ acc: String,
        doc: UUID,
        src: GroupSession.Source
      ) throws -> (
        crOk: GroupSession.CreateOperationKey,
        crConflict: GroupSession.CreateOperationKey,
        crDirectMismatch: GroupSession.CreateOperationKey,
        subOk: GroupSession.SubmitOperationKey,
        subConflict: GroupSession.SubmitOperationKey,
        subDirectMismatch: GroupSession.SubmitOperationKey
      ) {
        let crOk = GroupSession.CreateOperationKey(
          accountId: acc, groupId: "g_ok", topicEpoch: 0, sessionGen: session.generation,
          createActionId: "act_\(acc)_ok", source: src
        )
        let crConflict = GroupSession.CreateOperationKey(
          accountId: acc, groupId: "g_cf", topicEpoch: 0, sessionGen: session.generation,
          createActionId: "act_\(acc)_cf", source: src
        )
        let crDirectMismatch = GroupSession.CreateOperationKey(
          accountId: acc, groupId: "g_dm", topicEpoch: 0, sessionGen: session.generation,
          createActionId: "act_\(acc)_dm", source: src
        )
        let subOk = GroupSession.SubmitOperationKey(
          accountId: acc, groupId: "g_ok", topicEpoch: 0, sessionGen: session.generation,
          jobId: "job_\(acc)_ok", attemptSeq: 0
        )
        let subConflict = GroupSession.SubmitOperationKey(
          accountId: acc, groupId: "g_cf", topicEpoch: 0, sessionGen: session.generation,
          jobId: "job_\(acc)_cf", attemptSeq: 0
        )
        let subDirectMismatch = GroupSession.SubmitOperationKey(
          accountId: acc, groupId: "g_dm", topicEpoch: 0, sessionGen: session.generation,
          jobId: "job_\(acc)_dm", attemptSeq: 0
        )

        // Verified creation:
        try check(liveBook.ingestPageMessage([
          "kind": "creation_verified", "accountId": acc, "groupId": "g_ok", "topicEpoch": 0,
          "sessionGen": session.generation, "createActionId": crOk.createActionId,
          "documentBinding": doc.uuidString, "targetKind": "direct_formal", "formalThreadId": "tid_\(acc)_ok"
        ], accountId: acc, currentGeneration: session.generation, verifiedSource: src, expectedDocumentBinding: doc.uuidString))

        // Conflict-latched creation (.verified -> .mismatch):
        try check(liveBook.ingestPageMessage([
          "kind": "creation_verified", "accountId": acc, "groupId": "g_cf", "topicEpoch": 0,
          "sessionGen": session.generation, "createActionId": crConflict.createActionId,
          "documentBinding": doc.uuidString, "targetKind": "direct_formal", "formalThreadId": "tid_\(acc)_cf_1"
        ], accountId: acc, currentGeneration: session.generation, verifiedSource: src, expectedDocumentBinding: doc.uuidString))
        try check(!liveBook.ingestPageMessage([
          "kind": "creation_verified", "accountId": acc, "groupId": "g_cf", "topicEpoch": 0,
          "sessionGen": session.generation, "createActionId": crConflict.createActionId,
          "documentBinding": doc.uuidString, "targetKind": "direct_formal", "formalThreadId": "tid_\(acc)_cf_2"
        ], accountId: acc, currentGeneration: session.generation, verifiedSource: src, expectedDocumentBinding: doc.uuidString))

        // Direct creation_mismatch without prior verified record:
        try check(liveBook.ingestPageMessage([
          "kind": "creation_mismatch", "accountId": acc, "sessionGen": session.generation,
          "createActionId": crDirectMismatch.createActionId, "documentBinding": doc.uuidString
        ], accountId: acc, currentGeneration: session.generation, verifiedSource: src, expectedDocumentBinding: doc.uuidString))

        // Verified submission:
        try check(liveBook.ingestPageMessage([
          "kind": "submission_verified", "accountId": acc, "groupId": "g_ok", "topicEpoch": 0,
          "sessionGen": session.generation, "jobId": subOk.jobId, "attemptSeq": 0,
          "documentBinding": doc.uuidString, "formalThreadId": "tid_\(acc)_ok", "userId": "u_\(acc)_ok"
        ], accountId: acc, currentGeneration: session.generation, verifiedSource: src, expectedDocumentBinding: doc.uuidString))

        // Conflict-latched submission (.verified -> .mismatch):
        try check(liveBook.ingestPageMessage([
          "kind": "submission_verified", "accountId": acc, "groupId": "g_cf", "topicEpoch": 0,
          "sessionGen": session.generation, "jobId": subConflict.jobId, "attemptSeq": 0,
          "documentBinding": doc.uuidString, "formalThreadId": "tid_\(acc)_sub_cf", "userId": "u_\(acc)_cf1"
        ], accountId: acc, currentGeneration: session.generation, verifiedSource: src, expectedDocumentBinding: doc.uuidString))
        try check(!liveBook.ingestPageMessage([
          "kind": "submission_verified", "accountId": acc, "groupId": "g_cf", "topicEpoch": 0,
          "sessionGen": session.generation, "jobId": subConflict.jobId, "attemptSeq": 0,
          "documentBinding": doc.uuidString, "formalThreadId": "tid_\(acc)_sub_cf", "userId": "u_\(acc)_cf2"
        ], accountId: acc, currentGeneration: session.generation, verifiedSource: src, expectedDocumentBinding: doc.uuidString))

        // Direct submission_mismatch without prior verified record:
        try check(liveBook.ingestPageMessage([
          "kind": "submission_mismatch", "accountId": acc, "sessionGen": session.generation,
          "jobId": subDirectMismatch.jobId, "documentBinding": doc.uuidString
        ], accountId: acc, currentGeneration: session.generation, verifiedSource: src, expectedDocumentBinding: doc.uuidString))

        return (crOk, crConflict, crDirectMismatch, subOk, subConflict, subDirectMismatch)
      }

      let alpha = try seedAccount("acc_alpha", doc: docAlpha, src: srcAlpha)
      let beta = try seedAccount("acc_beta", doc: docBeta, src: srcBeta)

      func assertPopulated(
        _ acc: String,
        src: GroupSession.Source,
        keys: (
          crOk: GroupSession.CreateOperationKey,
          crConflict: GroupSession.CreateOperationKey,
          crDirectMismatch: GroupSession.CreateOperationKey,
          subOk: GroupSession.SubmitOperationKey,
          subConflict: GroupSession.SubmitOperationKey,
          subDirectMismatch: GroupSession.SubmitOperationKey
        )
      ) throws {
        try check(provider.readCreation(GroupSession.CreationEvidenceQuery(
          operation: keys.crOk, currentSource: src, currentPathname: "/thread/tid_\(acc)_ok", candidateFormalThreadId: "tid_\(acc)_ok"
        )) == .verified(operation: keys.crOk, target: .directFormalThread("tid_\(acc)_ok")))
        try check(provider.readCreation(GroupSession.CreationEvidenceQuery(
          operation: keys.crConflict, currentSource: src, currentPathname: "/thread/tid_\(acc)_cf_1", candidateFormalThreadId: "tid_\(acc)_cf_1"
        )) == .mismatch)
        try check(provider.readCreation(GroupSession.CreationEvidenceQuery(
          operation: keys.crDirectMismatch, currentSource: src, currentPathname: "/thread/tid_\(acc)_dm", candidateFormalThreadId: "tid_\(acc)_dm"
        )) == .mismatch)
        try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
          operation: keys.subOk, expectedFormalThreadId: "tid_\(acc)_ok", expectedCreateActionId: nil
        )) == .verified(GroupSession.VerifiedSubmission(
          operation: keys.subOk, formalThreadId: "tid_\(acc)_ok", userId: "u_\(acc)_ok", createActionId: nil
        )))
        try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
          operation: keys.subConflict, expectedFormalThreadId: "tid_\(acc)_sub_cf", expectedCreateActionId: nil
        )) == .mismatch)
        try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
          operation: keys.subDirectMismatch, expectedFormalThreadId: "tid_\(acc)_dm", expectedCreateActionId: nil
        )) == .mismatch)
      }

      try assertPopulated("acc_alpha", src: srcAlpha, keys: alpha)
      try assertPopulated("acc_beta", src: srcBeta, keys: beta)

      // Purge acc_alpha once and then a second time (idempotent repeat cleanup):
      for _ in 0..<2 {
        liveBook.purgeAccount("acc_alpha")
        try check(provider.readCreation(GroupSession.CreationEvidenceQuery(
          operation: alpha.crOk, currentSource: srcAlpha, currentPathname: "/thread/tid_acc_alpha_ok", candidateFormalThreadId: "tid_acc_alpha_ok"
        )) == .unknown)
        try check(provider.readCreation(GroupSession.CreationEvidenceQuery(
          operation: alpha.crConflict, currentSource: srcAlpha, currentPathname: "/thread/tid_acc_alpha_cf_1", candidateFormalThreadId: "tid_acc_alpha_cf_1"
        )) == .unknown)
        try check(provider.readCreation(GroupSession.CreationEvidenceQuery(
          operation: alpha.crDirectMismatch, currentSource: srcAlpha, currentPathname: "/thread/tid_acc_alpha_dm", candidateFormalThreadId: "tid_acc_alpha_dm"
        )) == .unknown)
        try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
          operation: alpha.subOk, expectedFormalThreadId: "tid_acc_alpha_ok", expectedCreateActionId: nil
        )) == .unknown)
        try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
          operation: alpha.subConflict, expectedFormalThreadId: "tid_acc_alpha_sub_cf", expectedCreateActionId: nil
        )) == .unknown)
        try check(provider.readSubmission(GroupSession.SubmissionEvidenceQuery(
          operation: alpha.subDirectMismatch, expectedFormalThreadId: "tid_acc_alpha_dm", expectedCreateActionId: nil
        )) == .unknown)

        // acc_beta verified and mismatch records MUST remain completely unchanged:
        try assertPopulated("acc_beta", src: srcBeta, keys: beta)
      }
    }

    test("Review #6569963783 Item 1 & 2: PendingTurnLedger reuses one-time stop request across [a1]->[a1,a2]->[a1,a2,a3], gates allowComposerStop to unbroken send Source, and atomically consumes/tombstones once") {
      let session = GroupSession()
      let doc1 = UUID()
      let doc2 = UUID()
      let src1 = session.source(view: view, document: doc1)
      let src2 = session.source(view: view, document: doc2)
      var ledger = GroupSession.PendingTurnLedger()
      let book = GroupSession.LiveSiteEvidenceBook()
      let provider = book.provider
      let slot = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc_stop", groupId: "g_stop", topicEpoch: 0)

      try seedConfirmedFormalThread(
        ledger: &ledger,
        slot: slot,
        threadId: "side_stop",
        source: src1,
        sessionGen: session.generation,
        seedUserId: "hq",
        seedAssistantId: "ha",
        persist: { _ in true }
      )
      let op1 = GroupSession.SubmitOperationKey(
        accountId: "acc_stop",
        groupId: "g_stop",
        topicEpoch: 0,
        sessionGen: session.generation,
        jobId: "job_stop_1",
        attemptSeq: 0
      )
      try check(ledger.beginFormalSendAttempt(
        slot: slot,
        formalThreadId: "side_stop",
        jobId: op1.jobId,
        attemptSeq: op1.attemptSeq,
        sessionGen: op1.sessionGen,
        baselineIds: ["hq", "ha"],
        knownEmptyThread: false,
        sendSource: src1,
        persist: { _ in true }
      ))
      try check(book.recordVerifiedSubmission(operation: op1, formalThreadId: "side_stop", userId: "u_stop_1", verifiedSource: src1))

      // Frame 0: only u_stop_1 confirmed (no assistant row yet) -> request created with allowComposerStop == false:
      try check(ledger.notePollConfirmed(
        slot: slot,
        formalThreadId: "side_stop",
        operation: op1,
        currentSource: src1,
        currentAccountGen: session.generation,
        pinnedUserId: "u_stop_1",
        firstAssistantId: nil,
        tailRowId: "u_stop_1",
        tailRowRole: "user",
        turnAssistantIds: [],
        evidenceProvider: provider,
        persist: { _ in true }
      ))
      let snap0 = ledger.refreshTargetedStopRequest(
        slot: slot,
        formalThreadId: "side_stop",
        operation: op1,
        currentSource: src1,
        currentAccountGen: session.generation,
        baselineIds: ["hq", "ha"],
        composerStopEligibleOnPage: true,
        evidenceProvider: provider
      )
      try check(snap0 != nil && snap0?.allowComposerStop == false && snap0?.tailRowRole == "user")

      // Frame 1: [a1] confirmed on unbroken initial send Source -> SAME requestId reused, allowComposerStop == true!
      try check(ledger.notePollConfirmed(
        slot: slot,
        formalThreadId: "side_stop",
        operation: op1,
        currentSource: src1,
        currentAccountGen: session.generation,
        pinnedUserId: "u_stop_1",
        firstAssistantId: "a1",
        tailRowId: "a1",
        tailRowRole: "assistant",
        turnAssistantIds: ["a1"],
        evidenceProvider: provider,
        persist: { _ in true }
      ))
      let snap1 = ledger.refreshTargetedStopRequest(
        slot: slot,
        formalThreadId: "side_stop",
        operation: op1,
        currentSource: src1,
        currentAccountGen: session.generation,
        baselineIds: ["hq", "ha"],
        composerStopEligibleOnPage: true,
        evidenceProvider: provider
      )
      try check(
        snap1?.requestId == snap0?.requestId &&
        snap1?.documentBinding == doc1.uuidString &&
        snap1?.assistantIds == ["a1"] &&
        snap1?.tailRowId == "a1" &&
        snap1?.allowComposerStop == true
      )

      // Frame 2 & 3: multi-segment assistant growth [a1, a2] -> [a1, a2, a3] reuses the EXACT SAME requestId:
      for chain in [["a1", "a2"], ["a1", "a2", "a3"]] {
        let lastId = chain.last!
        try check(ledger.notePollConfirmed(
          slot: slot,
          formalThreadId: "side_stop",
          operation: op1,
          currentSource: src1,
          currentAccountGen: session.generation,
          pinnedUserId: "u_stop_1",
          firstAssistantId: "a1",
          tailRowId: lastId,
          tailRowRole: "assistant",
          turnAssistantIds: chain,
          evidenceProvider: provider,
          persist: { _ in true }
        ))
        let refreshed = ledger.refreshTargetedStopRequest(
          slot: slot,
          formalThreadId: "side_stop",
          operation: op1,
          currentSource: src1,
          currentAccountGen: session.generation,
          baselineIds: ["hq", "ha"],
          composerStopEligibleOnPage: true,
          evidenceProvider: provider
        )
        try check(
          refreshed?.requestId == snap0?.requestId &&
          refreshed?.firstAssistantId == "a1" &&
          refreshed?.assistantIds == chain &&
          refreshed?.tailRowId == lastId &&
          refreshed?.allowComposerStop == true
        )
      }

      // Atomic consumeTargetedStopRequest ("取出并作废请求"): first consume returns snapshot, second consume & future refresh return nil!
      let consumed1 = ledger.consumeTargetedStopRequest(
        slot: slot,
        formalThreadId: "side_stop",
        operation: op1,
        currentSource: src1,
        currentAccountGen: session.generation,
        evidenceProvider: provider
      )
      try check(
        consumed1?.requestId == snap0?.requestId &&
        consumed1?.assistantIds == ["a1", "a2", "a3"] &&
        consumed1?.tailRowId == "a3" &&
        consumed1?.allowComposerStop == true
      )
      try check(ledger.activeTargetedStopRequest(forOperation: op1) == nil)
      try check(ledger.consumeTargetedStopRequest(
        slot: slot,
        formalThreadId: "side_stop",
        operation: op1,
        currentSource: src1,
        currentAccountGen: session.generation,
        evidenceProvider: provider
      ) == nil)
      try check(ledger.refreshTargetedStopRequest(
        slot: slot,
        formalThreadId: "side_stop",
        operation: op1,
        currentSource: src1,
        currentAccountGen: session.generation,
        baselineIds: ["hq", "ha"],
        composerStopEligibleOnPage: true,
        evidenceProvider: provider
      ) == nil)

      // Turn 2: verify composerDisqualified latch & post-reload Source change (`src2 != src1`) disallowing composer stop,
      // plus permanent invalidation preventing any future stop request on that operation:
      let op2 = GroupSession.SubmitOperationKey(
        accountId: "acc_stop",
        groupId: "g_stop",
        topicEpoch: 0,
        sessionGen: session.generation,
        jobId: "job_stop_2",
        attemptSeq: 0
      )
      try check(ledger.beginFormalSendAttempt(
        slot: slot,
        formalThreadId: "side_stop",
        jobId: op2.jobId,
        attemptSeq: op2.attemptSeq,
        sessionGen: op2.sessionGen,
        baselineIds: ["hq", "ha", "u_stop_1", "a1", "a2", "a3"],
        knownEmptyThread: false,
        sendSource: src1,
        persist: { _ in true }
      ))
      try check(book.recordVerifiedSubmission(operation: op2, formalThreadId: "side_stop", userId: "u_stop_2", verifiedSource: src1))
      try check(ledger.notePollConfirmed(
        slot: slot,
        formalThreadId: "side_stop",
        operation: op2,
        currentSource: src1,
        currentAccountGen: session.generation,
        pinnedUserId: "u_stop_2",
        firstAssistantId: "b1",
        tailRowId: "b1",
        tailRowRole: "assistant",
        turnAssistantIds: ["b1"],
        evidenceProvider: provider,
        persist: { _ in true }
      ))
      let t2Initial = ledger.refreshTargetedStopRequest(
        slot: slot,
        formalThreadId: "side_stop",
        operation: op2,
        currentSource: src1,
        currentAccountGen: session.generation,
        baselineIds: ["hq", "ha", "u_stop_1", "a1", "a2", "a3"],
        composerStopEligibleOnPage: true,
        evidenceProvider: provider
      )
      try check(t2Initial?.allowComposerStop == true)

      // Once composer eligibility drops on a frame, composerDisqualified latches even if page later claims eligible:
      let t2Dropped = ledger.refreshTargetedStopRequest(
        slot: slot,
        formalThreadId: "side_stop",
        operation: op2,
        currentSource: src1,
        currentAccountGen: session.generation,
        baselineIds: ["hq", "ha", "u_stop_1", "a1", "a2", "a3"],
        composerStopEligibleOnPage: false,
        evidenceProvider: provider
      )
      try check(t2Dropped?.requestId == t2Initial?.requestId && t2Dropped?.allowComposerStop == false)
      let t2Reclaimed = ledger.refreshTargetedStopRequest(
        slot: slot,
        formalThreadId: "side_stop",
        operation: op2,
        currentSource: src1,
        currentAccountGen: session.generation,
        baselineIds: ["hq", "ha", "u_stop_1", "a1", "a2", "a3"],
        composerStopEligibleOnPage: true,
        evidenceProvider: provider
      )
      try check(t2Reclaimed?.requestId == t2Initial?.requestId && t2Reclaimed?.allowComposerStop == false)

      // After in-place reload (`src2 != src1`), old doc request is invalidated and refreshed request on `src2` keeps allowComposerStop == false:
      ledger.noteViewNavigation(accountId: "acc_stop")
      try check(ledger.activeTargetedStopRequest(forOperation: op2) == nil)
      let t2AfterReload = ledger.refreshTargetedStopRequest(
        slot: slot,
        formalThreadId: "side_stop",
        operation: op2,
        currentSource: src2,
        currentAccountGen: session.generation,
        baselineIds: ["hq", "ha", "u_stop_1", "a1", "a2", "a3"],
        composerStopEligibleOnPage: true,
        evidenceProvider: provider
      )
      try check(t2AfterReload != nil && t2AfterReload?.requestId != t2Initial?.requestId && t2AfterReload?.allowComposerStop == false)

      // Permanent invalidation (e.g. route_departed / regenerated / busy_idle_busy) kills the request permanently:
      ledger.invalidateTargetedStopRequest(forOperation: op2, permanent: true)
      try check(ledger.activeTargetedStopRequest(forOperation: op2) == nil)
      try check(ledger.consumeTargetedStopRequest(
        slot: slot,
        formalThreadId: "side_stop",
        operation: op2,
        currentSource: src2,
        currentAccountGen: session.generation,
        evidenceProvider: provider
      ) == nil)
      try check(ledger.refreshTargetedStopRequest(
        slot: slot,
        formalThreadId: "side_stop",
        operation: op2,
        currentSource: src2,
        currentAccountGen: session.generation,
        baselineIds: ["hq", "ha", "u_stop_1", "a1", "a2", "a3"],
        composerStopEligibleOnPage: true,
        evidenceProvider: provider
      ) == nil)
    }

    test("Review #6569963783 Item 3: beginStop & applyStopReceipt preserve 本地已停、远端未确认 semantics and reject stale stop callbacks after new turn starts") {
      let session = GroupSession()
      let doc1 = UUID()
      let doc2 = UUID()
      let src1 = session.source(view: view, document: doc1)
      let src2 = session.source(view: view, document: doc2)
      let member = MemberKey(kind: "muse", id: "acc_1")

      var chats = [
        GroupChatRecord(
          id: "g_stop_sem",
          name: "Stop Semantics",
          members: [member],
          createdAtMs: 1_700_000_000_000,
          messages: [
            GroupChatMessage(
              id: "u_round_1",
              role: "user",
              sender: nil,
              senderName: "User",
              content: "问题 1",
              createdAtMs: 1_700_000_000_001,
              status: "done",
              targets: [member],
              error: nil,
              stageLabel: nil,
              hopDepth: 0,
              autoRoutedChannel: nil
            ),
            GroupChatMessage(
              id: "m_round_1",
              role: "assistant",
              sender: member,
              senderName: "Muse",
              content: "已采集到第 51 行",
              createdAtMs: 1_700_000_000_002,
              status: "streaming",
              targets: [member],
              error: nil,
              stageLabel: nil,
              hopDepth: 0,
              autoRoutedChannel: nil
            )
          ],
          sharedContext: "",
          sharedSkills: [],
          memberRoles: [],
          workflowMode: "parallel",
          maxRelayHops: 2,
          threadBindings: []
        )
      ]

      let initNotice = GroupSession.beginStop(groupId: "g_stop_sem", pocEnabled: true, in: &chats)
      try check(initNotice == GroupSession.unconfirmedStopNotice)
      try check(chats[0].messages[1].status == "stopped")
      try check(chats[0].messages[1].error == GroupSession.unconfirmedStopMessageError)

      let clickedJson = #"{"clicked":true,"cancelledJobs":0,"target":"current_turn","mode":"current_turn","abortedStreams":0}"#
      let clickedReceipt = try JSONDecoder().decode(GroupSession.StopReceipt.self, from: Data(clickedJson.utf8))
      let appliedNotice = GroupSession.applyStopReceipt(
        clickedReceipt,
        requestedMode: .currentTurn,
        groupId: "g_stop_sem",
        messageId: "m_round_1",
        expectedRunGen: 1,
        currentRunGen: 1,
        expectedMsgGen: 0,
        generations: ["m_round_1": 0],
        expectedSource: src1,
        currentSource: src1,
        in: &chats
      )
      let expectedTriggeredWording = "已停止本地采集；已触发本轮停止控件（current_turn），服务端是否中断仍待刷新确认"
      try check(appliedNotice == expectedTriggeredWording)
      try check(chats[0].messages[1].error == expectedTriggeredWording)
      try check(chats[0].messages[1].content == "已采集到第 51 行")

      // Non-clicked classifications (`unscoped` / `ambiguous`) keep unconfirmed remote wording as well:
      for targetStr in ["unscoped", "ambiguous"] {
        let noClickJson = "{\"clicked\":false,\"cancelledJobs\":0,\"target\":\"\(targetStr)\",\"mode\":\"current_turn\",\"abortedStreams\":0}"
        let noClickReceipt = try JSONDecoder().decode(GroupSession.StopReceipt.self, from: Data(noClickJson.utf8))
        let noClickNotice = GroupSession.applyStopReceipt(
          noClickReceipt,
          requestedMode: .currentTurn,
          groupId: "g_stop_sem",
          messageId: "m_round_1",
          expectedRunGen: 1,
          currentRunGen: 1,
          expectedMsgGen: 0,
          generations: ["m_round_1": 0],
          expectedSource: src1,
          currentSource: src1,
          in: &chats
        )
        let expectedUnclicked = "已停止本地采集；未触发停止控件（target=\(targetStr)），远端旁聊可能仍在生成"
        try check(noClickNotice == expectedUnclicked && chats[0].messages[1].error == expectedUnclicked)
      }

      // Start a new turn (or retry `m_round_1` with bumped runGen / msgGen / streaming status):
      // Any late stop callback from the old turn MUST be rejected (`nil`) and MUST NOT overwrite the new turn!
      chats[0].messages[1].status = "streaming"
      chats[0].messages[1].content = "新一轮正在生成的回复"
      chats[0].messages[1].error = nil

      // Reject on bumped runGen:
      try check(GroupSession.applyStopReceipt(
        clickedReceipt,
        requestedMode: .currentTurn,
        groupId: "g_stop_sem",
        messageId: "m_round_1",
        expectedRunGen: 1,
        currentRunGen: 2,
        expectedMsgGen: 0,
        generations: ["m_round_1": 0],
        expectedSource: src1,
        currentSource: src1,
        in: &chats
      ) == nil)
      // Reject on bumped msgGen even if status were stopped:
      try check(GroupSession.applyStopReceipt(
        clickedReceipt,
        requestedMode: .currentTurn,
        groupId: "g_stop_sem",
        messageId: "m_round_1",
        expectedRunGen: 2,
        currentRunGen: 2,
        expectedMsgGen: 0,
        generations: ["m_round_1": 1],
        expectedSource: src1,
        currentSource: src1,
        in: &chats
      ) == nil)
      // Reject on changed Source (`src2 != src1`):
      try check(GroupSession.applyStopReceipt(
        clickedReceipt,
        requestedMode: .currentTurn,
        groupId: "g_stop_sem",
        messageId: "m_round_1",
        expectedRunGen: 2,
        currentRunGen: 2,
        expectedMsgGen: 1,
        generations: ["m_round_1": 1],
        expectedSource: src1,
        currentSource: src2,
        in: &chats
      ) == nil)
      try check(chats[0].messages[1].status == "streaming")
      try check(chats[0].messages[1].content == "新一轮正在生成的回复")
      try check(chats[0].messages[1].error == nil)

      // Also reject late receipt on an earlier stopped row when a newer assistant row for the same member already exists ("换轮"):
      chats[0].messages[1].status = "stopped"
      chats[0].messages[1].error = GroupSession.unconfirmedStopMessageError
      chats[0].messages.append(
        GroupChatMessage(
          id: "m_round_2",
          role: "assistant",
          sender: member,
          senderName: "Muse",
          content: "",
          createdAtMs: 1_700_000_000_099,
          status: "queued",
          targets: [member],
          error: nil,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      try check(GroupSession.applyStopReceipt(
        clickedReceipt,
        requestedMode: .currentTurn,
        groupId: "g_stop_sem",
        messageId: "m_round_1",
        expectedRunGen: 1,
        currentRunGen: 1,
        expectedMsgGen: 0,
        generations: ["m_round_1": 0],
        expectedSource: src1,
        currentSource: src1,
        in: &chats
      ) == nil)
      try check(chats[0].messages[1].error == GroupSession.unconfirmedStopMessageError)

      // Independent consecutive questions each preceded by a unique `role: "user"` row keep single-turn wording,
      // whereas multiple members sharing the same `role: "user"` row summarize across that round (`1/2` -> `2/2`):
      let peerMember = MemberKey(kind: "muse", id: "acc_stop_sem_2")
      chats[0].messages.append(
        GroupChatMessage(
          id: "u_round_single_2",
          role: "user",
          sender: nil,
          senderName: "我",
          content: "第二轮独立单成员提问",
          createdAtMs: 1_700_000_000_110,
          status: "done",
          targets: [member],
          error: nil,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      chats[0].messages.append(
        GroupChatMessage(
          id: "m_round_single_2",
          role: "assistant",
          sender: member,
          senderName: "Muse",
          content: "第二轮已采集正文",
          createdAtMs: 1_700_000_000_111,
          status: "stopped",
          targets: [member],
          error: GroupSession.unconfirmedStopMessageError,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      let singleTurnNotice2 = GroupSession.applyStopReceipt(
        clickedReceipt,
        requestedMode: .currentTurn,
        groupId: "g_stop_sem",
        messageId: "m_round_single_2",
        expectedRunGen: 3,
        currentRunGen: 3,
        expectedMsgGen: 0,
        generations: ["m_round_single_2": 0],
        expectedSource: src1,
        currentSource: src1,
        in: &chats
      )
      try check(singleTurnNotice2 == expectedTriggeredWording)

      chats[0].messages.append(
        GroupChatMessage(
          id: "u_round_multi_3",
          role: "user",
          sender: nil,
          senderName: "我",
          content: "第三轮同一提问发给两个成员",
          createdAtMs: 1_700_000_000_120,
          status: "done",
          targets: [member, peerMember],
          error: nil,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      chats[0].messages.append(
        GroupChatMessage(
          id: "m_round_multi_3a",
          role: "assistant",
          sender: member,
          senderName: "Muse",
          content: "成员 A 部分正文",
          createdAtMs: 1_700_000_000_121,
          status: "stopped",
          targets: [member, peerMember],
          error: GroupSession.unconfirmedStopMessageError,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      chats[0].messages.append(
        GroupChatMessage(
          id: "m_round_multi_3b",
          role: "assistant",
          sender: peerMember,
          senderName: "Muse 2",
          content: "成员 B 部分正文",
          createdAtMs: 1_700_000_000_122,
          status: "stopped",
          targets: [member, peerMember],
          error: GroupSession.unconfirmedStopMessageError,
          stageLabel: nil,
          hopDepth: 0,
          autoRoutedChannel: nil
        )
      )
      let multiNoticePartial = GroupSession.applyStopReceipt(
        clickedReceipt,
        requestedMode: .currentTurn,
        groupId: "g_stop_sem",
        messageId: "m_round_multi_3a",
        expectedRunGen: 4,
        currentRunGen: 4,
        expectedMsgGen: 0,
        generations: ["m_round_multi_3a": 0, "m_round_multi_3b": 0],
        expectedSource: src1,
        currentSource: src1,
        in: &chats
      )
      try check(multiNoticePartial == "已停止本地采集；部分旁聊已尝试远端停止，其余远端状态仍待确认")
      let multiNoticeAll = GroupSession.applyStopReceipt(
        clickedReceipt,
        requestedMode: .currentTurn,
        groupId: "g_stop_sem",
        messageId: "m_round_multi_3b",
        expectedRunGen: 4,
        currentRunGen: 4,
        expectedMsgGen: 0,
        generations: ["m_round_multi_3a": 0, "m_round_multi_3b": 0],
        expectedSource: src1,
        currentSource: src1,
        in: &chats
      )
      try check(multiNoticeAll == "已停止本地采集；2/2 个旁聊已尝试远端停止，服务端是否中断仍待刷新确认")
    }

    test("Review #6570844391 Item 1: LiveSiteEvidenceBook.strictInt & ingestPageMessage accept NSNumber 0/1/2 and reject CFBoolean true/false, decimals, strings, and null") {
      try check(GroupSession.LiveSiteEvidenceBook.strictInt(NSNumber(value: 0)) == 0)
      try check(GroupSession.LiveSiteEvidenceBook.strictInt(NSNumber(value: 1)) == 1)
      try check(GroupSession.LiveSiteEvidenceBook.strictInt(NSNumber(value: 2)) == 2)
      try check(GroupSession.LiveSiteEvidenceBook.strictInt(0) == 0)
      try check(GroupSession.LiveSiteEvidenceBook.strictInt(1) == 1)
      try check(GroupSession.LiveSiteEvidenceBook.strictInt(2) == 2)
      try check(GroupSession.LiveSiteEvidenceBook.strictInt(NSNumber(value: true)) == nil)
      try check(GroupSession.LiveSiteEvidenceBook.strictInt(NSNumber(value: false)) == nil)
      try check(GroupSession.LiveSiteEvidenceBook.strictInt(true) == nil)
      try check(GroupSession.LiveSiteEvidenceBook.strictInt(false) == nil)
      try check(GroupSession.LiveSiteEvidenceBook.strictInt(NSNumber(value: 1.5)) == nil)
      try check(GroupSession.LiveSiteEvidenceBook.strictInt("0") == nil)
      try check(GroupSession.LiveSiteEvidenceBook.strictInt("1") == nil)
      try check(GroupSession.LiveSiteEvidenceBook.strictInt(NSNull()) == nil)
      try check(GroupSession.LiveSiteEvidenceBook.strictInt(nil) == nil)

      var session = GroupSession()
      let doc0 = UUID()
      let src0 = session.source(view: view, document: doc0)
      let book = GroupSession.LiveSiteEvidenceBook()

      // Bridged NSNumber(0) and NSNumber(1) payloads (matching real WKScriptMessage bridge behavior):
      let okCreate0 = book.ingestPageMessage(
        [
          "kind": "creation_verified",
          "accountId": "acc_nsnum",
          "groupId": "g_nsnum",
          "topicEpoch": NSNumber(value: 0),
          "sessionGen": NSNumber(value: 0),
          "documentBinding": doc0.uuidString,
          "createActionId": "act_ns_0",
          "targetKind": "direct_formal",
          "formalThreadId": "side_ns_0"
        ],
        accountId: "acc_nsnum",
        currentGeneration: 0,
        verifiedSource: src0,
        expectedDocumentBinding: doc0.uuidString
      )
      try check(okCreate0)

      // Boolean true/false bridged as NSNumber(value: true/false), fractional 1.5, string "0", and NSNull must all be rejected:
      for badVal: Any in [NSNumber(value: true), NSNumber(value: false), NSNumber(value: 1.5), "0", NSNull()] {
        let rejected = book.ingestPageMessage(
          [
            "kind": "creation_verified",
            "accountId": "acc_nsnum",
            "groupId": "g_nsnum",
            "topicEpoch": badVal,
            "sessionGen": NSNumber(value: 0),
            "documentBinding": doc0.uuidString,
            "createActionId": "act_bad",
            "targetKind": "direct_formal",
            "formalThreadId": "side_bad"
          ],
          accountId: "acc_nsnum",
          currentGeneration: 0,
          verifiedSource: src0,
          expectedDocumentBinding: doc0.uuidString
        )
        try check(!rejected)
      }

      _ = session.revoke(.configuration)
      let doc1 = UUID()
      let src1 = session.source(view: view, document: doc1)

      // Submitting under topicEpoch=1 to topicEpoch=0's `side_ns_0` MUST be rejected by cross-topic conflict protection:
      let crossTopicSub0 = book.ingestPageMessage(
        [
          "kind": "submission_verified",
          "accountId": "acc_nsnum",
          "groupId": "g_nsnum",
          "topicEpoch": NSNumber(value: 1),
          "sessionGen": NSNumber(value: 1),
          "attemptSeq": NSNumber(value: 2),
          "documentBinding": doc1.uuidString,
          "jobId": "job_ns_cross_topic_conflict",
          "formalThreadId": "side_ns_0",
          "userId": "u_ns_conflict"
        ],
        accountId: "acc_nsnum",
        currentGeneration: 1,
        verifiedSource: src1,
        expectedDocumentBinding: doc1.uuidString
      )
      try check(!crossTopicSub0)
      let conflictOp = GroupSession.SubmitOperationKey(
        accountId: "acc_nsnum",
        groupId: "g_nsnum",
        topicEpoch: 1,
        sessionGen: 1,
        jobId: "job_ns_cross_topic_conflict",
        attemptSeq: 2
      )
      try check(
        book.provider.readSubmission(
          GroupSession.SubmissionEvidenceQuery(
            operation: conflictOp,
            expectedFormalThreadId: "side_ns_0",
            expectedCreateActionId: nil
          )
        ) == .mismatch
      )

      // Independent job with the same bridged numeric values (1, 1, 2) targeting topic 1's own `side_ns_1` MUST succeed:
      let okSub1 = book.ingestPageMessage(
        [
          "kind": "submission_verified",
          "accountId": "acc_nsnum",
          "groupId": "g_nsnum",
          "topicEpoch": NSNumber(value: 1),
          "sessionGen": NSNumber(value: 1),
          "attemptSeq": NSNumber(value: 2),
          "documentBinding": doc1.uuidString,
          "jobId": "job_ns_1",
          "formalThreadId": "side_ns_1",
          "userId": "u_ns_1"
        ],
        accountId: "acc_nsnum",
        currentGeneration: 1,
        verifiedSource: src1,
        expectedDocumentBinding: doc1.uuidString
      )
      try check(okSub1)
      let validOp = GroupSession.SubmitOperationKey(
        accountId: "acc_nsnum",
        groupId: "g_nsnum",
        topicEpoch: 1,
        sessionGen: 1,
        jobId: "job_ns_1",
        attemptSeq: 2
      )
      if case .verified(let vSub) = book.provider.readSubmission(
        GroupSession.SubmissionEvidenceQuery(
          operation: validOp,
          expectedFormalThreadId: "side_ns_1",
          expectedCreateActionId: nil
        )
      ) {
        try check(vSub.formalThreadId == "side_ns_1" && vSub.userId == "u_ns_1")
      } else {
        try check(false)
      }
    }

    test("Review #6583614172: restore and snapshot never synthesize or persist bare URLs as confirmed ownership, all reuse entry points share canReuseFormalThreadForSend, and unsettled Turn 1 still enters read-only reconciliation") {
      let session = GroupSession()
      let doc1 = UUID()
      let doc2 = UUID()
      let src1 = session.source(view: view, document: doc1)
      let src2 = session.source(view: view, document: doc2)
      let member = MemberKey(kind: "muse", id: "acc_legacy")
      let legacyBinding = GroupThreadBinding(
        member: member,
        threadUrl: "https://muse.ai/thread/main_legacy_a",
        updatedAtMs: 1_700_000_000_000
      )
      let legacyGroup = GroupChatRecord(
        id: "g_legacy",
        name: "Legacy Group",
        members: [member],
        createdAtMs: 1_700_000_000_000,
        messages: [],
        sharedContext: "",
        sharedSkills: [],
        memberRoles: [],
        workflowMode: "parallel",
        maxRelayHops: 2,
        threadBindings: [legacyBinding]
      )
      let pollutedSnapshot = GroupThreadLedgerSnapshot(
        topicEpochs: ["g_legacy": 0, "g_unsettled_t1": 0, "g_confirmed": 0, "g_retired": 1],
        threads: [
          // Bare unverified non-retired record (confirmedBoundary == nil && pendingAttempt == nil) MUST be dropped:
          PersistedFormalThreadRecord(
            accountId: "acc_legacy",
            threadId: "bare_polluted_url",
            ownerGroupId: "g_legacy",
            ownerTopicEpoch: 0,
            retired: false,
            confirmedBoundary: nil,
            pendingAttempt: nil
          ),
          // Unsettled Turn 1 (confirmedBoundary == nil && pendingAttempt != nil) MUST be preserved for read-only reconciliation:
          PersistedFormalThreadRecord(
            accountId: "acc_legacy",
            threadId: "side_unsettled_t1",
            ownerGroupId: "g_unsettled_t1",
            ownerTopicEpoch: 0,
            retired: false,
            confirmedBoundary: nil,
            pendingAttempt: PersistedPendingAttempt(
              jobId: "job_t1_unknown",
              attemptSeq: 0,
              sessionGen: 0,
              baselineIds: [],
              knownEmptyThread: true
            )
          ),
          // Confirmed side chat MUST be preserved:
          PersistedFormalThreadRecord(
            accountId: "acc_legacy",
            threadId: "side_confirmed_ok",
            ownerGroupId: "g_confirmed",
            ownerTopicEpoch: 0,
            retired: false,
            confirmedBoundary: PersistedConfirmedBoundary(
              jobId: "job_ok_1",
              userId: "u_ok_1",
              firstAssistantId: "a_ok_1",
              tailId: "a_ok_1",
              tailRole: "assistant",
              assistantIds: ["a_ok_1"]
            ),
            pendingAttempt: nil
          ),
          // Retired tombstone MUST be preserved:
          PersistedFormalThreadRecord(
            accountId: "acc_legacy",
            threadId: "side_retired_old",
            ownerGroupId: "g_retired",
            ownerTopicEpoch: 0,
            retired: true,
            confirmedBoundary: nil,
            pendingAttempt: nil
          )
        ],
        placeholders: []
      )

      var restored = GroupSession.PendingTurnLedger(
        restoring: pollutedSnapshot,
        existingGroups: [legacyGroup]
      )
      let slotLegacy = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc_legacy", groupId: "g_legacy", topicEpoch: 0)
      let slotUnsettledT1 = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc_legacy", groupId: "g_unsettled_t1", topicEpoch: 0)
      let slotConfirmed = GroupSession.PendingTurnLedger.SlotKey(accountId: "acc_legacy", groupId: "g_confirmed", topicEpoch: 0)

      // 1. Neither `existingGroups.threadBindings` (`main_legacy_a`) nor bare polluted record (`bare_polluted_url`) is owned or re-persisted:
      try check(restored.threadState(accountId: "acc_legacy", threadId: "main_legacy_a") == nil)
      try check(restored.threadState(accountId: "acc_legacy", threadId: "bare_polluted_url") == nil)
      try check(restored.activeFormalThreadId(for: slotLegacy) == nil)
      let savedIds = Set(restored.snapshot().threads.map(\.threadId))
      try check(savedIds == ["side_unsettled_t1", "side_confirmed_ok", "side_retired_old"])

      // 2. Across all 3 main-window states (showing A, uncreated `[]`, showing B), `checkBeforeSend` & `beginFormalSendAttempt` block `main_legacy_a`:
      try check(restored.checkBeforeSend(
        slot: slotLegacy,
        boundFormalThreadId: "main_legacy_a",
        mainChatThreadIds: ["main_legacy_a"],
        currentSource: src1,
        currentAccountGen: session.generation
      ) == .blockedOwnershipConflict(reason: "目标线程属于主聊天，禁止旁聊复用"))
      try check(restored.checkBeforeSend(
        slot: slotLegacy,
        boundFormalThreadId: "main_legacy_a",
        mainChatThreadIds: [],
        currentSource: src1,
        currentAccountGen: session.generation
      ) == .blockedOwnershipConflict(reason: GroupSession.unverifiedHistoricalBindingError))
      try check(restored.checkBeforeSend(
        slot: slotLegacy,
        boundFormalThreadId: "main_legacy_a",
        mainChatThreadIds: ["main_other_b"],
        currentSource: src1,
        currentAccountGen: session.generation
      ) == .blockedOwnershipConflict(reason: GroupSession.unverifiedHistoricalBindingError))
      try check(!restored.canReuseFormalThreadForSend(
        slot: slotLegacy,
        formalThreadId: "main_legacy_a",
        currentSource: src1,
        currentAccountGen: session.generation,
        mainChatThreadIds: []
      ))
      try check(!restored.beginFormalSendAttempt(
        slot: slotLegacy,
        formalThreadId: "main_legacy_a",
        jobId: "job_legacy_blocked",
        attemptSeq: 0,
        sessionGen: session.generation,
        baselineIds: ["u_main", "a_main"],
        knownEmptyThread: false,
        sendSource: src1,
        persist: { _ in true }
      ))
      // Still 0 ownership synthesized after rejected checks:
      try check(restored.threadState(accountId: "acc_legacy", threadId: "main_legacy_a") == nil)

      // 3. `validatePreSendDomHistory` rejects non-empty pre-existing DOM rows whenever `requiredBoundary == nil`:
      typealias Row = GroupSession.PendingTurnLedger.DomRow
      try check(!GroupSession.PendingTurnLedger.validatePreSendDomHistory(
        rows: [Row(id: "u_main", role: "user"), Row(id: "a_main", role: "assistant")],
        requiredBoundary: nil,
        allowKnownEmpty: false
      ))
      try check(!GroupSession.PendingTurnLedger.validatePreSendDomHistory(
        rows: [Row(id: "u_main", role: "user"), Row(id: "a_main", role: "assistant")],
        requiredBoundary: nil,
        allowKnownEmpty: true
      ))

      // 4. Unsettled Turn 1 (`confirmedBoundary == nil && pendingAttempt != nil`) STILL goes to `.needsFormalReconciliation` (0 resends):
      if case .needsFormalReconciliation(let tidUnk, let pUnk, let cUnk) = restored.checkBeforeSend(
        slot: slotUnsettledT1,
        boundFormalThreadId: "side_unsettled_t1",
        mainChatThreadIds: [],
        currentSource: src1,
        currentAccountGen: session.generation
      ) {
        try check(tidUnk == "side_unsettled_t1" && pUnk.jobId == "job_t1_unknown" && cUnk == nil)
        try check(restored.applyFormalReconciliation(
          slot: slotUnsettledT1,
          formalThreadId: "side_unsettled_t1",
          jobId: "job_t1_unknown",
          observation: .unsettled,
          currentSource: src1,
          currentAccountGen: session.generation
        ) == .blockedUnsettled)
      } else {
        throw Failure(line: #line)
      }

      // 5. Confirmed side chat (`side_confirmed_ok`) reopens cleanly after restart even when main window is uncreated or on B:
      try check(restored.checkBeforeSend(
        slot: slotConfirmed,
        boundFormalThreadId: "side_confirmed_ok",
        mainChatThreadIds: ["main_other_b"],
        currentSource: src1,
        currentAccountGen: session.generation
      ) == .allow(
        formalThreadId: "side_confirmed_ok",
        priorRowId: "a_ok_1",
        priorRowRole: "assistant",
        requiredBaselineIds: ["u_ok_1", "a_ok_1"]
      ))

      // 6. Newly created direct formal thread is NOT persisted as bare URL in `snapshot().threads` before Turn 1 send,
      //    allows Turn 1 on same `src1`, and blocks with `unverifiedHistoricalBindingError` if document reloads to `src2` before send:
      let createBook = GroupSession.MockSiteEvidenceBook()
      try seedVerifiedEmptyFormalThread(
        ledger: &restored,
        slot: slotLegacy,
        threadId: "side_fresh_new",
        source: src1,
        sessionGen: session.generation,
        book: createBook
      )
      try check(!restored.snapshot().threads.contains { $0.threadId == "side_fresh_new" })
      try check(restored.checkBeforeSend(
        slot: slotLegacy,
        boundFormalThreadId: "side_fresh_new",
        mainChatThreadIds: [],
        currentSource: src1,
        currentAccountGen: session.generation
      ) == .allow(formalThreadId: "side_fresh_new", priorRowId: "", priorRowRole: "", requiredBaselineIds: []))
      try check(restored.checkBeforeSend(
        slot: slotLegacy,
        boundFormalThreadId: "side_fresh_new",
        mainChatThreadIds: [],
        currentSource: src2,
        currentAccountGen: session.generation
      ) == .blockedOwnershipConflict(reason: GroupSession.unverifiedHistoricalBindingError))
      try check(!restored.beginFormalSendAttempt(
        slot: slotLegacy,
        formalThreadId: "side_fresh_new",
        jobId: "job_wrong_src",
        attemptSeq: 0,
        sessionGen: session.generation,
        baselineIds: [],
        knownEmptyThread: true,
        sendSource: src2,
        persist: { _ in true }
      ))
    }

    test("Review #6584226577: candidate build defaults ordinary startup to dedicated group WebView while keeping release default OFF and explicit env overrides") {
      // 1. Release build (`candidateBuildDefault: false`): ordinary launch stays OFF; explicit 1/true/yes turns ON:
      try check(!GroupSession.resolveDefaultPocGroupWebViewEnabled(environment: [:], candidateBuildDefault: false))
      try check(!GroupSession.resolveDefaultPocGroupWebViewEnabled(environment: ["MUSE_SWITCHER_POC_GROUP_WEBVIEW": ""], candidateBuildDefault: false))
      try check(!GroupSession.resolveDefaultPocGroupWebViewEnabled(environment: ["MUSE_SWITCHER_POC_GROUP_WEBVIEW": "  "], candidateBuildDefault: false))
      for onVal in ["1", "true", "TRUE", "yes", " YES "] {
        try check(GroupSession.resolveDefaultPocGroupWebViewEnabled(
          environment: ["MUSE_SWITCHER_POC_GROUP_WEBVIEW": onVal],
          candidateBuildDefault: false
        ))
      }

      // 2. Candidate build (`candidateBuildDefault: true`): ordinary launch (no mode param, no env var) defaults ON;
      //    explicit 0/false/no disables PoC for baseline comparison:
      try check(GroupSession.resolveDefaultPocGroupWebViewEnabled(environment: [:], candidateBuildDefault: true))
      try check(GroupSession.resolveDefaultPocGroupWebViewEnabled(environment: ["MUSE_SWITCHER_POC_GROUP_WEBVIEW": ""], candidateBuildDefault: true))
      for offVal in ["0", "false", "FALSE", "no", " 0 "] {
        try check(!GroupSession.resolveDefaultPocGroupWebViewEnabled(
          environment: ["MUSE_SWITCHER_POC_GROUP_WEBVIEW": offVal],
          candidateBuildDefault: true
        ))
      }

      // 3. Opt-in P05b stop mode follows resolved `pocEnabled` even when `MUSE_SWITCHER_POC_GROUP_WEBVIEW` is unset:
      try check(GroupSession.resolveConfiguredPocStopMode(
        pocEnabled: true,
        environment: ["MUSE_SWITCHER_POC_STOP_MODE": "current_turn"]
      ) == .currentTurn)
      try check(GroupSession.resolveConfiguredPocStopMode(
        pocEnabled: true,
        environment: ["MUSE_SWITCHER_POC_STOP_MODE": "abort_stream"]
      ) == .abortStream)
      try check(GroupSession.resolveConfiguredPocStopMode(
        pocEnabled: false,
        environment: ["MUSE_SWITCHER_POC_STOP_MODE": "current_turn"]
      ) == .none)
    }

    test("Review #6587823773: creation-wait diagnostics name the stopping stage, keep explicit rejections verbatim and stay category/count-only") {
      typealias Diag = GroupSession.CreationWaitDiagnostics

      // 1. Page refused to arm -> never clicked, explicit stage, zero bind/input/send wording.
      var armed = Diag()
      armed.clickAttempts = 1
      armed.clickResult = .armRejected
      try check(armed.stage(hasExplicitReason: false) == .armRejected)
      try check(armed.failureReason(hasExplicitReason: false)?.contains("停在「登记新建」") == true)
      try check(armed.failureReason(hasExplicitReason: false)?.contains("零绑定、零输入、零发送") == true)

      // 2. New-chat entry never found.
      var notFound = Diag()
      notFound.clickAttempts = 8
      notFound.clickResult = .notFound
      try check(notFound.stage(hasExplicitReason: false) == .clickNotTriggered)
      try check(notFound.failureReason(hasExplicitReason: false)?.contains("停在「点击新建」") == true)

      // 3. Clicked, but no page read ever succeeded -> "page unreadable" (distinct from "read but unconfirmed").
      var unreadable = Diag()
      unreadable.clickAttempts = 1
      unreadable.clickResult = .clicked
      unreadable.polls = 12
      unreadable.probeFail = 12
      try check(unreadable.stage(hasExplicitReason: false) == .pageUnreadable)
      let unreadableReason = unreadable.failureReason(hasExplicitReason: false) ?? ""
      try check(unreadableReason.contains("停在「读取页面」") && unreadableReason.contains("12 次页面读取均未成功"))
      try check(unreadableReason.contains("站点侧诊断不可读"))

      // 4. Clicked, pages read, gate kept waiting -> "read but unconfirmed" with site categories.
      var waiting = Diag()
      waiting.clickAttempts = 1
      waiting.clickResult = .clicked
      waiting.polls = 12
      waiting.probeOk = 12
      waiting.placeholderPathReads = 11
      waiting.recordGate(.waitReadOnly)
      waiting.site = Diag.SiteCreationDiag(json: [
        "available": true, "armed": true, "createPost": 0, "createRscGet": 1, "resp2xx": 1,
        "respNon2xx": 0, "unclassifiedPost": 2, "unclassifiedRscGet": 0, "deniedPost": 3,
        "outcome": "no_marker_get"
      ])
      try check(waiting.stage(hasExplicitReason: false) == .readButUnconfirmed)
      let waitingReason = waiting.failureReason(hasExplicitReason: false) ?? ""
      try check(waitingReason.contains("停在「确认新建」") && waitingReason.contains("12/12"))
      try check(waitingReason.contains("占位路径 11 次") && waitingReason.contains("新建页 RSC 1"))
      try check(waitingReason.contains("未归类同源 POST 2") && waitingReason.contains("新建页 RSC 响应无新建标记"))
      try check(waitingReason.contains("零绑定、零输入、零发送"))
      let line = waiting.logLine(hasExplicitReason: false)
      try check(line.hasPrefix("MuseGroupPoC create_wait stage=read_but_unconfirmed "))
      try check(line.contains("probe_ok=12") && line.contains("last_gate=wait_read_only") && line.contains("site_outcome=no_marker_get"))

      // 5. Explicit ledger/source rejection is kept verbatim (no stage override).
      var rejected = Diag()
      rejected.clickResult = .clicked
      rejected.probeOk = 3
      rejected.recordGate(.rejected(reason: "站点创建凭据与当前操作不匹配"))
      try check(rejected.stage(hasExplicitReason: true) == .explicitStop)
      try check(rejected.failureReason(hasExplicitReason: true) == nil)
      var sourceChanged = Diag()
      sourceChanged.clickResult = .clicked
      try check(sourceChanged.failureReason(hasExplicitReason: true) == nil)

      // 6. Confirmed creation produces no failure reason.
      var confirmed = Diag()
      confirmed.clickResult = .clicked
      confirmed.recordGate(.permittedDedicatedPlaceholder(createActionId: "create_x"))
      try check(confirmed.stage(hasExplicitReason: false) == .confirmed)
      try check(confirmed.failureReason(hasExplicitReason: false) == nil)

      // 7. Site snapshot is whitelisted: unknown/free-form outcome text and ids never reach output.
      let hostile = Diag.SiteCreationDiag(json: [
        "available": true, "outcome": "thread_secret_123 /thread/abc", "createPost": -5, "resp2xx": 99_999
      ])
      try check(hostile?.outcome == "pending" && hostile?.createPost == 0 && hostile?.resp2xx == 9_999)
      try check(Diag.SiteCreationDiag(json: ["available": false]) == nil)
      try check(Diag.SiteCreationDiag(json: nil) == nil)
      var leak = waiting
      leak.site = hostile
      let leakText = leak.logLine(hasExplicitReason: false) + (leak.failureReason(hasExplicitReason: false) ?? "")
      try check(!leakText.contains("thread_secret_123") && !leakText.contains("/thread/abc"))
    }

    print("GroupSession: \(total - failed)/\(total) passed")
    if failed > 0 { exit(1) }
  }
}
