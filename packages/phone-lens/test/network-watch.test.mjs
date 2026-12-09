// 需求3: LAN address watcher regression tests. The time-based loop runs on a
// tiny injected interval; the confirmation state machine is also tested as a
// pure function so no test depends on a real 5s clock.
import test from "node:test";
import assert from "node:assert/strict";

import { networkSignature, observe, startNetworkWatcher } from "../src/server/network-watch.ts";

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

test("networkSignature: port + ordered IPs fully determine the signature", () => {
  assert.equal(networkSignature([{ ip: "192.168.1.5" }, { ip: "10.0.0.2" }], 8791), "8791|192.168.1.5,10.0.0.2");
  assert.equal(networkSignature([], 8791), "8791|");
  // stability: identical input → identical signature
  assert.equal(networkSignature([{ ip: "192.168.1.5" }], 8791), networkSignature([{ ip: "192.168.1.5" }], 8791));
  // port change
  assert.notEqual(networkSignature([{ ip: "192.168.1.5" }], 8791), networkSignature([{ ip: "192.168.1.5" }], 8792));
  // address change
  assert.notEqual(networkSignature([{ ip: "192.168.1.5" }], 8791), networkSignature([{ ip: "192.168.1.6" }], 8791));
  // order matters (lanAddresses is sorted, and the first entry is the QR host)
  assert.notEqual(
    networkSignature([{ ip: "10.0.0.2" }, { ip: "192.168.1.5" }], 8791),
    networkSignature([{ ip: "192.168.1.5" }, { ip: "10.0.0.2" }], 8791),
  );
});

test("observe: a new signature must be seen twice before firing", () => {
  let s = observe("A", "B", 0, 2);
  assert.equal(s.fire, false);
  assert.equal(s.count, 1);
  assert.equal(s.candidate, "B");
  assert.equal(s.prev, "A");

  s = observe(s.prev, "B", s.count, 2, s.candidate);
  assert.equal(s.fire, true);
  assert.equal(s.prev, "B");
  assert.equal(s.count, 0);
  assert.equal(s.candidate, null);

  // a third identical reading is a no-op (baseline already moved)
  s = observe(s.prev, "B", s.count, 2, s.candidate);
  assert.equal(s.fire, false);
});

test("observe: A→B→A flapping never fires", () => {
  let prev = "A";
  let count = 0;
  let candidate = null;
  let fired = false;
  for (const next of ["B", "A", "B", "A", "B", "A"]) {
    const r = observe(prev, next, count, 2, candidate);
    fired = fired || r.fire;
    prev = r.prev;
    count = r.count;
    candidate = r.candidate;
  }
  assert.equal(fired, false);
  assert.equal(prev, "A");
});

test("observe: the classic 4-argument form fires on two consecutive differing reads", () => {
  let s = observe("A", "B", 0, 2);
  assert.equal(s.fire, false);
  s = observe("A", "B", 1, 2);
  assert.equal(s.fire, true);
});

test("startNetworkWatcher: initial snapshot never fires, a confirmed change fires once", async () => {
  let sig = "8791|192.168.1.5";
  const hits = [];
  const stop = startNetworkWatcher({
    snapshot: () => sig,
    onChange: (next) => hits.push(next),
    intervalMs: 5,
    confirmations: 2,
  });
  try {
    await sleep(30);
    assert.equal(hits.length, 0, "priming the baseline must not fire");

    sig = "8791|192.168.1.6";
    for (let i = 0; i < 200 && hits.length === 0; i++) await sleep(5);
    assert.equal(hits.length, 1);
    assert.equal(hits[0], "8791|192.168.1.6");

    await sleep(30);
    assert.equal(hits.length, 1, "one change → exactly one broadcast");
  } finally {
    stop();
  }
});

test("startNetworkWatcher: dispose stops polling", async () => {
  let sig = "8791|192.168.1.5";
  const hits = [];
  const stop = startNetworkWatcher({ snapshot: () => sig, onChange: (next) => hits.push(next), intervalMs: 5, confirmations: 2 });
  await sleep(20);
  stop();
  sig = "8791|192.168.1.9";
  await sleep(40);
  assert.equal(hits.length, 0);
});

test("startNetworkWatcher: a throwing snapshot or onChange never crashes the watcher", async () => {
  let sig = "8791|10.0.0.1";
  let calls = 0;
  const hits = [];
  const stop = startNetworkWatcher({
    // every 5th read mimics a transient enumeration failure
    snapshot: () => {
      calls += 1;
      if (calls % 5 === 0) throw new Error("interface enumeration failed");
      return sig;
    },
    onChange: () => {
      hits.push(1);
      throw new Error("consumer exploded");
    },
    intervalMs: 3,
    confirmations: 2,
  });
  try {
    await sleep(15);
    sig = "8791|10.0.0.2";
    await sleep(60);
    assert.ok(hits.length >= 1, "the change was still detected");
    assert.ok(calls > 5, `watcher kept polling after throws (calls=${calls})`);
  } finally {
    stop();
  }
});

test("startNetworkWatcher: a throwing initial snapshot adopts the first good reading as baseline", async () => {
  let calls = 0;
  const hits = [];
  const stop = startNetworkWatcher({
    snapshot: () => {
      calls += 1;
      if (calls === 1) throw new Error("boot race");
      return "8791|192.168.1.5";
    },
    onChange: (next) => hits.push(next),
    intervalMs: 5,
    confirmations: 2,
  });
  try {
    await sleep(50);
    assert.equal(hits.length, 0, "the first successful read is the baseline, not a change");
  } finally {
    stop();
  }
});
