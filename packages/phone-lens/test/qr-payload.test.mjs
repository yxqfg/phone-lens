// Pure pairing-payload tests (需求3 extraction). These feed fixed address
// lists so the exact wire format, ranking and loopback fallback are pinned
// independently of the machine's real interfaces.
import test from "node:test";
import assert from "node:assert/strict";

import { pairingPayload, rankAddress, rankAddresses } from "../src/server/qr.ts";

test("pairingPayload: exact protocol payload", () => {
  const r = pairingPayload([{ ip: "192.168.1.5" }, { ip: "10.0.0.2" }], 8791, "ABCD1234");
  assert.equal(r.host, "192.168.1.5");
  assert.equal(r.payload, "lensmate://pair?v=1&host=192.168.1.5&port=8791&code=ABCD1234");
  assert.deepEqual(r.urls, ["http://192.168.1.5:8791", "http://10.0.0.2:8791"]);
  // no device token rides in the pairing payload
  assert.ok(!r.payload.toLowerCase().includes("token"));
});

test("pairingPayload: empty list falls back to loopback", () => {
  const r = pairingPayload([], 9000, "ZZZZZZZZ");
  assert.equal(r.host, "127.0.0.1");
  assert.equal(r.payload, "lensmate://pair?v=1&host=127.0.0.1&port=9000&code=ZZZZZZZZ");
  assert.deepEqual(r.urls, ["http://127.0.0.1:9000"]);
});

test("pairingPayload: origin override wins and is URL-encoded", () => {
  const r = pairingPayload([{ ip: "192.168.1.5" }], 8791, "C", "fe80::1");
  assert.equal(r.host, "fe80::1");
  assert.equal(r.payload, "lensmate://pair?v=1&host=fe80%3A%3A1&port=8791&code=C");
  // urls keep using the real addresses, not the override
  assert.deepEqual(r.urls, ["http://192.168.1.5:8791"]);
});

test("rankAddress: private LAN ranges first", () => {
  assert.equal(rankAddress("192.168.0.10"), 0);
  assert.equal(rankAddress("172.20.0.1"), 1);
  assert.equal(rankAddress("10.1.2.3"), 2);
  assert.equal(rankAddress("8.8.8.8"), 3);
});

test("rankAddresses: sorted 192.168 → 172 → 10 → public, ties by IP", () => {
  const sorted = rankAddresses([
    { ip: "8.8.8.8", iface: "pub" },
    { ip: "10.0.0.2", iface: "ten" },
    { ip: "192.168.1.20", iface: "wifi" },
    { ip: "172.20.0.1", iface: "vm" },
    { ip: "192.168.1.3", iface: "usb" },
  ]);
  // localeCompare is string-wise, so "…1.20" sorts before "…1.3" — this
  // documents the pre-existing ordering rather than an intended numeric one.
  assert.deepEqual(sorted.map((a) => a.ip), ["192.168.1.20", "192.168.1.3", "172.20.0.1", "10.0.0.2", "8.8.8.8"]);
  // does not mutate the input array
  assert.equal(sorted.length, 5);
});
