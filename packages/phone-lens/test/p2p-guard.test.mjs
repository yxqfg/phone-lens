// 1.3.7 P2P-only guard pure tests: IP normalization, easytier-cli output
// parsing (JSON single/multi instance + text-table fallback) and P2pGuard
// verdicts with an injected runCli.
import test from "node:test";
import assert from "node:assert/strict";

import { normalizeSourceIp, parsePeerCosts, P2pGuard } from "../src/server/p2p-guard.ts";

test("normalizeSourceIp: strips brackets, ::ffff: prefix, %zone and whitespace", () => {
  assert.equal(normalizeSourceIp("  10.144.144.3 "), "10.144.144.3");
  assert.equal(normalizeSourceIp("::ffff:10.144.144.4"), "10.144.144.4");
  assert.equal(normalizeSourceIp("::FFFF:10.144.144.4"), "10.144.144.4");
  assert.equal(normalizeSourceIp("[2408:8207::1]"), "2408:8207::1");
  assert.equal(normalizeSourceIp("fe80::1%eth0"), "fe80::1");
  assert.equal(normalizeSourceIp("[fe80::1%eth0]"), "fe80::1");
  assert.equal(normalizeSourceIp("::ffff:10.144.144.4%utun3"), "10.144.144.4");
});

const singleInstanceJson = JSON.stringify([
  { ipv4: "10.144.144.3", hostname: "node-a", cost: "p2p", tunnel_proto: "tcp", lat_ms: 1.2 },
  { ipv4: "10.144.144.4", hostname: "node-b", cost: "relay(2)", tunnel_proto: "udp", lat_ms: 15.0 },
  { ipv4: "10.144.144.5", hostname: "me", cost: "Local", tunnel_proto: "udp", lat_ms: 0 },
]);

const multiInstanceJson = JSON.stringify([
  {
    instance_id: "default",
    instance_name: "default",
    result: [
      { ipv4: "10.144.144.3", cost: "p2p" },
      { ipv4: "10.144.144.4", cost: "relay(2)" },
    ],
  },
  { instance_id: "other", instance_name: "other", result: [{ ipv4: "10.144.145.2", cost: "ring" }] },
]);

test("parsePeerCosts: single-instance JSON array", () => {
  const map = parsePeerCosts(singleInstanceJson);
  assert.ok(map);
  assert.equal(map.get("10.144.144.3"), "p2p");
  assert.equal(map.get("10.144.144.4"), "relay(2)");
  assert.equal(map.get("10.144.144.5"), "Local");
});

test("parsePeerCosts: multi-instance JSON ({instance_id,result:[...]})", () => {
  const map = parsePeerCosts(multiInstanceJson);
  assert.ok(map);
  assert.equal(map.get("10.144.144.3"), "p2p");
  assert.equal(map.get("10.144.144.4"), "relay(2)");
  assert.equal(map.get("10.144.145.2"), "ring");
});

test("parsePeerCosts: table text fallback (header ipv4 + cost, column aligned)", () => {
  const table = [
    "ipv4          hostname   cost      lat_ms",
    "------------  ---------  --------  ------",
    "10.144.144.3  node-a     p2p       1.2",
    "10.144.144.4  node-b     relay(2)  15.0",
  ].join("\n");
  const map = parsePeerCosts(table);
  assert.ok(map);
  assert.equal(map.get("10.144.144.3"), "p2p");
  assert.equal(map.get("10.144.144.4"), "relay(2)");
});

test("parsePeerCosts: garbage input → null", () => {
  assert.equal(parsePeerCosts(""), null);
  assert.equal(parsePeerCosts("   "), null);
  assert.equal(parsePeerCosts("not json at all"), null);
  assert.equal(parsePeerCosts("{}"), null);
  assert.equal(parsePeerCosts("[1,2,3]"), null);
});

test("P2pGuard: evaluates peers by cost and reports relayIps + calls onTick", async () => {
  const logs = [];
  let ticks = 0;
  const guard = new P2pGuard(
    { enabled: true, cliPath: "easytier-cli", rpcPortal: "127.0.0.1:15888", intervalMs: 20 },
    (level, msg) => logs.push([level, msg]),
    { runCli: async () => singleInstanceJson },
  );
  guard.onTick = () => {
    ticks++;
  };
  try {
    await guard.start();
    assert.equal(guard.evaluate("10.144.144.3"), "allow");
    assert.equal(guard.evaluate("10.144.144.5"), "allow"); // Local = direct
    assert.equal(guard.evaluate("10.144.144.4"), "relay");
    assert.equal(guard.evaluate("::ffff:10.144.144.4"), "relay");
    assert.equal(guard.evaluate("192.168.1.9"), "allow"); // not an EasyTier peer
    const st = guard.status();
    assert.equal(st.enabled, true);
    assert.equal(st.available, true);
    assert.ok(st.checkedAt > 0);
    assert.ok(st.relayIps.includes("10.144.144.4"));
    assert.ok(!st.relayIps.includes("10.144.144.3"));
    assert.ok(ticks >= 1);
    assert.ok(logs.length >= 1);
  } finally {
    guard.stop();
  }
});

test("P2pGuard: runCli failure → unknown, unavailable, start() never throws", async () => {
  const logs = [];
  const guard = new P2pGuard(
    { enabled: true, cliPath: "missing-cli", rpcPortal: "127.0.0.1:15888", intervalMs: 20 },
    (level, msg) => logs.push([level, msg]),
    {
      runCli: async () => {
        throw new Error("spawn missing-cli ENOENT");
      },
    },
  );
  try {
    await guard.start();
    assert.equal(guard.evaluate("10.144.144.4"), "unknown");
    const st = guard.status();
    assert.equal(st.available, false);
    assert.equal(st.checkedAt > 0, true);
    assert.match(st.error ?? "", /ENOENT/);
    assert.ok(logs.some(([level]) => level === "warn"));
  } finally {
    guard.stop();
  }
});

test("P2pGuard: enabled=false → always allow and never runs the CLI", async () => {
  let calls = 0;
  const guard = new P2pGuard(
    { enabled: false, cliPath: "easytier-cli", rpcPortal: "127.0.0.1:15888", intervalMs: 20 },
    () => {},
    {
      runCli: async () => {
        calls++;
        return singleInstanceJson;
      },
    },
  );
  await guard.start();
  try {
    assert.equal(guard.evaluate("10.144.144.4"), "allow");
    assert.equal(guard.evaluate("anything"), "allow");
    assert.equal(calls, 0);
    assert.equal(guard.status().enabled, false);
  } finally {
    guard.stop();
  }
});
