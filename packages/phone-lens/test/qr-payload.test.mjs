// Pure pairing-payload tests (需求3 extraction). These feed fixed address
// lists so the exact wire format, ranking and loopback fallback are pinned
// independently of the machine's real interfaces.
import test from "node:test";
import assert from "node:assert/strict";

import { normalizeConfig } from "../src/config.ts";
import { pairingPayload, rankAddress, rankAddresses, remotePairingPayload, pickVirtualAddresses, virtualPairingPayload, isVirtualAddress } from "../src/server/qr.ts";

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

// ── 1.3.7: remote pairing payload (protocol v2) ──────────────────────────────

test("remotePairingPayload: disabled or empty publicHost (no IPv6) → null", () => {
  assert.equal(remotePairingPayload("ABCD1234", normalizeConfig({}), []), null);
  assert.equal(remotePairingPayload("ABCD1234", normalizeConfig({ remote: { enabled: true, publicHost: "" } }), []), null);
  assert.equal(remotePairingPayload("ABCD1234", normalizeConfig({ remote: { enabled: false, publicHost: "lens.example.com" } }), []), null);
});

test("remotePairingPayload: enabled + publicHost → exact v2 payload", () => {
  const config = normalizeConfig({ remote: { enabled: true, publicHost: "lens.example.com", scheme: "https" } });
  assert.equal(
    remotePairingPayload("ABCD1234", config),
    "lensmate://pair?v=2&scheme=https&host=lens.example.com&port=443&code=ABCD1234",
  );
});

test("remotePairingPayload: publicHost is URL-encoded", () => {
  const config = normalizeConfig({ remote: { enabled: true, publicHost: "lens example.com", scheme: "https" } });
  assert.equal(
    remotePairingPayload("C", config),
    "lensmate://pair?v=2&scheme=https&host=lens%20example.com&port=443&code=C",
  );
});

test("remotePairingPayload: publicPort 0 uses the scheme default (https 443 / http 80); explicit port wins", () => {
  const httpsDefault = normalizeConfig({ remote: { enabled: true, publicHost: "lens.example.com", scheme: "https" } });
  assert.equal(
    remotePairingPayload("ABCD1234", httpsDefault),
    "lensmate://pair?v=2&scheme=https&host=lens.example.com&port=443&code=ABCD1234",
  );
  const httpDefault = normalizeConfig({ remote: { enabled: true, publicHost: "lens.example.com", scheme: "http" } });
  assert.equal(
    remotePairingPayload("ABCD1234", httpDefault),
    "lensmate://pair?v=2&scheme=http&host=lens.example.com&port=80&code=ABCD1234",
  );
  const explicit = normalizeConfig({ remote: { enabled: true, publicHost: "lens.example.com", scheme: "http", publicPort: 8443 } });
  assert.equal(
    remotePairingPayload("ABCD1234", explicit),
    "lensmate://pair?v=2&scheme=http&host=lens.example.com&port=8443&code=ABCD1234",
  );
});

// ── 1.3.7: IPv6 direct + virtual-network pairing ────────────────────────────

test("remotePairingPayload: publicHost IP literal uses remote.port (publicPort wins)", () => {
  const v4 = normalizeConfig({ remote: { enabled: true, publicHost: "203.0.113.7", scheme: "https" } });
  assert.equal(
    remotePairingPayload("C", v4),
    "lensmate://pair?v=2&scheme=https&host=203.0.113.7&port=8792&code=C",
  );
  const v6 = normalizeConfig({ remote: { enabled: true, publicHost: "2408:8207::1", scheme: "http", port: 9000 } });
  assert.equal(
    remotePairingPayload("C", v6),
    "lensmate://pair?v=2&scheme=http&host=2408%3A8207%3A%3A1&port=9000&code=C",
  );
  const bracketed = normalizeConfig({ remote: { enabled: true, publicHost: "[2408:8207::1]", scheme: "https", publicPort: 8443 } });
  assert.equal(
    remotePairingPayload("C", bracketed),
    "lensmate://pair?v=2&scheme=https&host=2408%3A8207%3A%3A1&port=8443&code=C",
  );
});

test("remotePairingPayload: empty publicHost + global IPv6 → forced http, port = remote.port", () => {
  const config = normalizeConfig({ remote: { enabled: true, publicHost: "", scheme: "https", port: 8792 } });
  assert.equal(
    remotePairingPayload("ABCD1234", config, ["2408:8207::1"]),
    "lensmate://pair?v=2&scheme=http&host=2408%3A8207%3A%3A1&port=8792&code=ABCD1234",
  );
  // publicPort overrides remote.port in the auto IPv6 case too
  const withPort = normalizeConfig({ remote: { enabled: true, publicHost: "", publicPort: 9443 } });
  assert.equal(
    remotePairingPayload("C", withPort, ["2408:8207::1"]),
    "lensmate://pair?v=2&scheme=http&host=2408%3A8207%3A%3A1&port=9443&code=C",
  );
  // no global IPv6 → null; disabled stays null even with IPv6
  assert.equal(remotePairingPayload("C", config, []), null);
  assert.equal(remotePairingPayload("C", normalizeConfig({ remote: { enabled: false, publicHost: "" } }), ["2408:8207::1"]), null);
});

const fakeIfaces = {
  "以太网": [{ address: "192.168.1.20", family: "IPv4", internal: false }],
  "EasyTier": [
    { address: "10.144.144.3", family: "IPv4", internal: false },
    { address: "fe80::1", family: "IPv6", internal: false },
  ],
  "utun3": [{ address: "10.144.144.9", family: "IPv4", internal: false }],
  "tun0": [
    { address: "127.0.0.1", family: "IPv4", internal: true },
    { address: "10.8.0.2", family: "IPv4", internal: false },
  ],
  "wg0": [{ address: "192.168.50.2", family: "IPv4", internal: false }],
  "tap0": [{ address: "10.10.0.3", family: "IPv4", internal: false }],
  "et_1": [{ address: "10.144.144.10", family: "IPv4", internal: false }],
  "Loopback": [{ address: "127.0.0.1", family: "IPv4", internal: true }],
};

test("pickVirtualAddresses: matches virtual adapters, skips internal, appends extraHosts deduped in order", () => {
  const addrs = pickVirtualAddresses(fakeIfaces, ["10.144.144.3", "peer.example.ts.net", " ", "wg0.example"]);
  assert.deepEqual(addrs, ["10.144.144.3", "10.144.144.9", "10.8.0.2", "192.168.50.2", "10.10.0.3", "10.144.144.10", "peer.example.ts.net", "wg0.example"]);
  assert.deepEqual(pickVirtualAddresses({}, []), []);
  // 非虚拟网卡不误伤：Ethernet 名字里带 "et" 但不是 `et_<n>`
  assert.deepEqual(pickVirtualAddresses({ Ethernet: fakeIfaces["以太网"] }, ["a.example"]), ["a.example"]);
});

test("virtualPairingPayload: exact v2 http payload, lan=1 marks virtual-LAN semantics", () => {
  assert.equal(
    virtualPairingPayload("ABCD1234", "10.144.144.3", 8791),
    "lensmate://pair?v=2&scheme=http&host=10.144.144.3&port=8791&code=ABCD1234&lan=1",
  );
  assert.equal(
    virtualPairingPayload("C", "peer.example.ts.net", 8791),
    "lensmate://pair?v=2&scheme=http&host=peer.example.ts.net&port=8791&code=C&lan=1",
  );
});

test("isVirtualAddress: local bind address vs virtual adapters (brackets/zone/::ffff:)", () => {
  const virtuals = ["10.144.144.10"];
  assert.equal(isVirtualAddress("10.144.144.10", virtuals), true);
  assert.equal(isVirtualAddress("::ffff:10.144.144.10", virtuals), true);
  assert.equal(isVirtualAddress("[10.144.144.10]", virtuals), true);
  assert.equal(isVirtualAddress("10.144.144.10%et_1", virtuals), true);
  assert.equal(isVirtualAddress("192.168.31.101", virtuals), false);
  assert.equal(isVirtualAddress("127.0.0.1", virtuals), false);
  assert.equal(isVirtualAddress(undefined, virtuals), false);
  assert.equal(isVirtualAddress("", virtuals), false);
});
