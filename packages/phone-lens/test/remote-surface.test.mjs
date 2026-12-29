// 1.3.7: remote-access surface + video upload pure-function tests.
// Config defaults/parsing, Host allowlist, proxy client key, MP4 sniff.
import test from "node:test";
import assert from "node:assert/strict";

import { normalizeConfig } from "../src/config.ts";
import { clientKeyWithProxy, isAllowedHost, isAllowedHostWith } from "../src/server/auth.ts";
import { isMp4 } from "../src/inject/admit.ts";

const reqWith = (headers) => ({ headers, socket: { remoteAddress: "10.0.0.9" } });

// ── normalizeConfig ─────────────────────────────────────────────────────────

test("normalizeConfig: remote defaults are off and loopback-only; maxVideoUploadBytes defaults to 100MB", () => {
  const { remote, limits } = normalizeConfig({});
  assert.deepEqual(remote, {
    enabled: false,
    host: "127.0.0.1",
    port: 8792,
    publicHost: "",
    publicPort: 0,
    scheme: "https",
    hostAllowlist: [],
    trustProxy: false,
  });
  assert.equal(limits.maxVideoUploadBytes, 100 * 1024 * 1024);
});

test("normalizeConfig: remote overrides parse correctly", () => {
  const { remote } = normalizeConfig({
    remote: { enabled: true, publicHost: "Lens.Example.com", hostAllowlist: ["a.com"], publicPort: 8443, scheme: "http" },
  });
  assert.equal(remote.enabled, true);
  assert.equal(remote.host, "127.0.0.1");
  assert.equal(remote.port, 8792);
  assert.equal(remote.publicHost, "Lens.Example.com");
  assert.equal(remote.publicPort, 8443);
  assert.equal(remote.scheme, "http");
  assert.deepEqual(remote.hostAllowlist, ["a.com"]);
  assert.equal(remote.trustProxy, false);
});

test("normalizeConfig: scheme only accepts https/http, allowlist is normalized, bad ports fall back", () => {
  const { remote, limits } = normalizeConfig({
    remote: { scheme: "ftp", port: -1, publicPort: -5, hostAllowlist: [" A.COM ", "", 42, "b.com"] },
    limits: { maxVideoUploadBytes: 4096 },
  });
  assert.equal(remote.scheme, "https");
  assert.equal(remote.port, 8792);
  assert.equal(remote.publicPort, 0);
  assert.deepEqual(remote.hostAllowlist, ["a.com", "b.com"]);
  assert.equal(limits.maxVideoUploadBytes, 4096);
  // the image limit keeps its own default — the two caps are independent
  assert.equal(limits.maxUploadBytes, 10 * 1024 * 1024);
});

test("normalizeConfig: p2pGuard defaults (enabled true, easytier-cli, 127.0.0.1:15888, 3000ms)", () => {
  const { p2pGuard } = normalizeConfig({});
  assert.deepEqual(p2pGuard, {
    enabled: true,
    cliPath: "easytier-cli",
    rpcPortal: "127.0.0.1:15888",
    intervalMs: 3000,
  });
});

test("normalizeConfig: p2pGuard overrides, disabled, interval floor 500ms, bad values fall back", () => {
  const custom = normalizeConfig({
    p2pGuard: { enabled: false, cliPath: " C:/tools/easytier-cli.exe ", rpcPortal: " 127.0.0.1:15889 ", intervalMs: 100 },
  }).p2pGuard;
  assert.deepEqual(custom, {
    enabled: false,
    cliPath: "C:/tools/easytier-cli.exe",
    rpcPortal: "127.0.0.1:15889",
    intervalMs: 500,
  });
  const bad = normalizeConfig({ p2pGuard: { cliPath: "  ", rpcPortal: "", intervalMs: "fast" } }).p2pGuard;
  assert.equal(bad.enabled, true);
  assert.equal(bad.cliPath, "easytier-cli");
  assert.equal(bad.rpcPortal, "127.0.0.1:15888");
  assert.equal(bad.intervalMs, 3000);
});

test("normalizeConfig: pairing.extraHosts trims and drops empty/non-string entries (default [])", () => {
  assert.deepEqual(normalizeConfig({}).pairing.extraHosts, []);
  assert.deepEqual(
    normalizeConfig({ pairing: { extraHosts: [" 10.144.144.3 ", "", "   ", 42, "peer.example.ts.net"] } }).pairing.extraHosts,
    ["10.144.144.3", "peer.example.ts.net"],
  );
  assert.deepEqual(normalizeConfig({ pairing: { extraHosts: "nope" } }).pairing.extraHosts, []);
});

// ── Host allowlist ──────────────────────────────────────────────────────────

test("isAllowedHostWith: IP literals / localhost keep the old pass behaviour", () => {
  for (const host of ["192.168.1.5:8791", "localhost:8791", "[::1]:8791", "127.0.0.1"]) {
    assert.equal(isAllowedHostWith(reqWith({ host }), []), true, `${host} must pass with no extra hosts`);
  }
  assert.equal(isAllowedHostWith(reqWith({ host: "lens.example.com:8443" }), []), false);
});

test("isAllowedHostWith: configured domain passes case-insensitively and with a port", () => {
  assert.equal(isAllowedHostWith(reqWith({ host: "lens.example.com:8443" }), ["lens.example.com"]), true);
  assert.equal(isAllowedHostWith(reqWith({ host: "Lens.Example.com" }), ["lens.example.com"]), true);
  assert.equal(isAllowedHostWith(reqWith({ host: "lens.example.com" }), ["  LENS.EXAMPLE.COM "]), true);
});

test("isAllowedHostWith: unconfigured / missing Host domains are refused", () => {
  assert.equal(isAllowedHostWith(reqWith({ host: "other.example.com" }), ["lens.example.com"]), false);
  assert.equal(isAllowedHostWith(reqWith({ host: "evil-lens.example.com" }), ["lens.example.com"]), false);
  assert.equal(isAllowedHostWith(reqWith({}), ["lens.example.com"]), false);
  assert.equal(isAllowedHostWith(reqWith({ host: "" }), ["lens.example.com"]), false);
});

test("isAllowedHost: domain hosts are still refused (base rule unchanged)", () => {
  assert.equal(isAllowedHost(reqWith({ host: "lens.example.com:8443" })), false);
  assert.equal(isAllowedHost(reqWith({ host: "192.168.1.5:8791" })), true);
  assert.equal(isAllowedHost(reqWith({ host: "localhost:8791" })), true);
});

// ── proxy client key ────────────────────────────────────────────────────────

test("clientKeyWithProxy: CF-Connecting-IP, then first X-Forwarded-For hop, else socket address", () => {
  assert.equal(
    clientKeyWithProxy(reqWith({ "cf-connecting-ip": "203.0.113.7", "x-forwarded-for": "198.51.100.1, 10.0.0.1" })),
    "203.0.113.7",
  );
  assert.equal(clientKeyWithProxy(reqWith({ "x-forwarded-for": " 198.51.100.2 , 10.0.0.1" })), "198.51.100.2");
  assert.equal(clientKeyWithProxy(reqWith({})), "10.0.0.9");
});

// ── MP4 magic sniff ─────────────────────────────────────────────────────────

const mp4Header = Buffer.concat([
  Buffer.from([0x00, 0x00, 0x00, 0x18]), // box size (24)
  Buffer.from("ftyp", "latin1"), // box type at bytes 4..8
  Buffer.from("isom", "latin1"),
]);

test("isMp4: real ftyp box passes; JPEG, short and misaligned buffers fail", () => {
  assert.equal(isMp4(mp4Header), true);
  const jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01]);
  assert.equal(isMp4(jpeg), false);
  // "ftyp" present but the whole buffer is shorter than 12 bytes
  assert.equal(isMp4(Buffer.from([0x00, 0x00, 0x00, 0x0c, 0x66, 0x74, 0x79, 0x70])), false);
  assert.equal(isMp4(Buffer.alloc(0)), false);
  // "ftyp" at the wrong offset
  assert.equal(isMp4(Buffer.from("ftyp12345678", "latin1")), false);
});
