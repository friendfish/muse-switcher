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

    print("GroupSession: \(total - failed)/\(total) passed")
    if failed > 0 { exit(1) }
  }
}
