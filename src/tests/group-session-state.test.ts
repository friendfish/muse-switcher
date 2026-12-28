import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import vm from "node:vm";

const swift = fs.readFileSync(path.resolve(__dirname, "../../macos/Sources/MuseScripts.swift"), "utf8");
const init = swift.match(/static let groupSessionInitJs\s*=\s*#"""([\s\S]*?)"""#/);
assert.ok(init, "groupSessionInitJs template found");
const script = new vm.Script(init[1]);

interface Session {
  readonly binding: string;
  readonly blocked: boolean;
  readonly revision: number;
  readonly epoch: number;
  bind(key: string): void;
  expire(): void;
}

function page(jobs?: Record<string, { strictGuard: boolean; submitted: boolean; cancelled: boolean }>) {
  const messages: string[] = [];
  const museGroupSession = { postMessage: (key: string) => messages.push(key) };
  const window = {
    __museGroupSession: undefined as Session | undefined,
    __museGroupJobs: jobs,
    webkit: { messageHandlers: { museGroupSession } }
  };
  Object.assign(window, { top: window });
  script.runInNewContext({ window, location: { protocol: "https:", hostname: "fixture.muse.ai" } });
  const session = window.__museGroupSession;
  assert.ok(session);
  return { session, messages };
}

describe("group session state", () => {
  it("keeps the initial epoch on an empty document until the binding changes", () => {
    const { session, messages } = page();
    assert.equal(session.binding, "");
    assert.equal(session.blocked, false);
    assert.equal(session.revision, 0);
    assert.equal(session.epoch, 0);
    session.bind("first");
    assert.equal(session.binding, "first");
    assert.equal(session.epoch, 0);
    session.bind("first");
    assert.equal(session.epoch, 0);
    session.bind("second");
    assert.equal(session.epoch, 1);
    assert.equal(session.blocked, false);
    assert.deepEqual(messages, []);
  });

  it("retains a loss before the first binding and reports it once", () => {
    const { session, messages } = page();
    session.expire();
    session.expire();
    assert.equal(session.blocked, true);
    assert.equal(session.revision, 2);
    assert.deepEqual(messages, []);
    session.bind("first");
    session.bind("first");
    assert.equal(session.epoch, 0);
    assert.equal(session.blocked, true);
    assert.deepEqual(messages, ["first"]);
  });

  it("deduplicates notifications until a new binding acknowledges the loss", () => {
    const { session, messages } = page();
    session.bind("first");
    session.expire();
    session.bind("first");
    session.expire();
    assert.equal(session.blocked, true);
    assert.deepEqual(messages, ["first"]);
    session.bind("second");
    assert.equal(session.blocked, false);
    assert.equal(session.epoch, 1);
    session.expire();
    assert.equal(session.revision, 3);
    assert.deepEqual(messages, ["first", "second"]);
  });

  it("cancels only pending strict jobs, even before the first binding", () => {
    const pending = { strictGuard: true, submitted: false, cancelled: false };
    const submitted = { ...pending, submitted: true };
    const ordinary = { ...pending, strictGuard: false };
    const { session } = page({ pending, submitted, ordinary });
    session.expire();
    assert.equal(pending.cancelled, true);
    session.bind("first");
    session.bind("second");
    assert.equal(pending.cancelled, true);
    assert.equal(submitted.cancelled, false);
    assert.equal(ordinary.cancelled, false);
  });
});
