// Pure host-side tests for the command-attempt dedupe cache (1.2.3).
// Runtime: Node's built-in test runner + type stripping (node --test test/).
import test from "node:test";
import assert from "node:assert/strict";
import { CommandAttemptCache } from "../src/work/command-attempts.ts";

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

test("in-flight retries share one execution and one outcome", async () => {
  const cache = new CommandAttemptCache({ ttlMs: 60_000, maxEntries: 8 });
  let calls = 0;
  const gate = deferred();
  const first = cache.run("k", () => {
    calls += 1;
    return gate.promise;
  });
  const retry = cache.run("k", () => {
    calls += 1;
    return Promise.resolve({ ok: true });
  });
  await Promise.resolve();
  assert.equal(calls, 1, "only the first caller may execute");

  const outcome = { ok: true, data: { commandId: "cmd-1" } };
  gate.resolve(outcome);
  const [a, b] = await Promise.all([first, retry]);
  assert.equal(a, outcome);
  assert.equal(b, outcome);
  assert.equal(calls, 1);
  assert.equal(cache.size, 1);
});

test("a settled SUCCESS replays inside the TTL and expires after it", async () => {
  let now = 1_000;
  const cache = new CommandAttemptCache({ ttlMs: 1_000, maxEntries: 8, now: () => now });
  let calls = 0;
  const executor = async () => ({ ok: true, data: { attempt: (calls += 1) } });

  const first = await cache.run("k", executor);
  assert.equal(first.data.attempt, 1);

  now = 2_000; // age == ttl → still replayable (the window is strict >)
  const replay = await cache.run("k", executor);
  assert.equal(replay, first);
  assert.equal(calls, 1);

  now = 2_001; // age > ttl → a real re-execution
  const fresh = await cache.run("k", executor);
  assert.equal(fresh.data.attempt, 2);
  assert.equal(calls, 2);
});

test("a settled FAILURE is dropped immediately so an explicit retry re-executes", async () => {
  const cache = new CommandAttemptCache({ ttlMs: 60_000, maxEntries: 8 });
  let calls = 0;
  const failed = await cache.run("k", async () => {
    calls += 1;
    return { ok: false, reason: "transient host error" };
  });
  assert.equal(failed.ok, false);
  assert.equal(cache.has("k"), false, "failure must not linger for 15 minutes");

  const retried = await cache.run("k", async () => {
    calls += 1;
    return { ok: true, data: { commandId: "cmd-2" } };
  });
  assert.equal(retried.ok, true);
  assert.equal(calls, 2);
});

test("concurrent waiters on a failing attempt still share one execution", async () => {
  const cache = new CommandAttemptCache({ ttlMs: 60_000, maxEntries: 8 });
  let calls = 0;
  const gate = deferred();
  const first = cache.run("k", () => {
    calls += 1;
    return gate.promise;
  });
  const retry = cache.run("k", () => {
    calls += 1;
    return Promise.resolve({ ok: true });
  });
  await Promise.resolve();
  assert.equal(calls, 1);

  gate.resolve({ ok: false, reason: "boom" });
  const [a, b] = await Promise.all([first, retry]);
  assert.equal(a.ok, false);
  assert.equal(b.ok, false);
  assert.equal(cache.has("k"), false);
});

test("cap evicts the oldest settled success", async () => {
  const cache = new CommandAttemptCache({ ttlMs: 60_000, maxEntries: 2 });
  let calls = 0;
  const executor = async () => ({ ok: true, data: { attempt: (calls += 1) } });
  await cache.run("a", executor);
  await cache.run("b", executor);
  await cache.run("c", executor);

  assert.equal(cache.size, 2);
  assert.equal(cache.has("a"), false);
  assert.equal(cache.has("b"), true);
  assert.equal(cache.has("c"), true);

  const again = await cache.run("a", executor);
  assert.equal(again.data.attempt, 4, "an evicted key executes again");
});

test("cap never evicts an in-flight attempt", async () => {
  const cache = new CommandAttemptCache({ ttlMs: 60_000, maxEntries: 1 });
  const gate = deferred();
  const inFlight = cache.run("inflight", () => gate.promise);
  await Promise.resolve();

  await cache.run("done", async () => ({ ok: true }));
  assert.equal(cache.has("inflight"), true, "in-flight entry must survive the cap");
  assert.equal(cache.has("done"), false, "the completed entry is evicted instead");

  gate.resolve({ ok: true });
  await inFlight;
});

test("an executor rejection reaches the caller and drops the entry", async () => {
  const cache = new CommandAttemptCache({ ttlMs: 60_000, maxEntries: 4 });
  let calls = 0;
  await assert.rejects(
    cache.run("k", async () => {
      calls += 1;
      throw new Error("executor exploded");
    }),
    /executor exploded/,
  );
  assert.equal(cache.has("k"), false);

  const retried = await cache.run("k", async () => {
    calls += 1;
    return { ok: true };
  });
  assert.equal(retried.ok, true);
  assert.equal(calls, 2);
});

test("distinct keys never share an execution; clear() empties the cache", async () => {
  const cache = new CommandAttemptCache({ ttlMs: 60_000, maxEntries: 4 });
  let calls = 0;
  const executor = async () => ({ ok: true, data: { attempt: (calls += 1) } });
  await cache.run("a", executor);
  await cache.run("b", executor);
  assert.equal(calls, 2);
  assert.equal(cache.size, 2);

  cache.clear();
  assert.equal(cache.size, 0);
  await cache.run("a", executor);
  assert.equal(calls, 3);
});
