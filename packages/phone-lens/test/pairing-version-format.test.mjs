// Host version vocabulary (H2). Sources disagree on shape: the Gitee release
// tag already carries a leading "v" (v1.2.3), package.json does not (1.2.3),
// and builds may append "+sha". These pure helpers are the ONE source of
// truth the web UI mirrors (client.js verKey/verLabel) — a regression here
// rendered "vv1.2.3" in the floating panel.
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { compareVersions, formatVersion, normalizeVersion, pickLatestTag } from "../src/server/update-check.ts";

test("normalizeVersion strips the leading v/V and build metadata", () => {
  assert.equal(normalizeVersion("v1.2.3"), "1.2.3");
  assert.equal(normalizeVersion("V1.2.3"), "1.2.3");
  assert.equal(normalizeVersion("  v1.2.3  "), "1.2.3");
  assert.equal(normalizeVersion("1.2.3+sha.abc"), "1.2.3");
  assert.equal(normalizeVersion("v1.2.3+build7"), "1.2.3");
});

test("normalizeVersion pads to three segments and drops the rest", () => {
  assert.equal(normalizeVersion("1"), "1.0.0");
  assert.equal(normalizeVersion("1.2"), "1.2.0");
  assert.equal(normalizeVersion("1.2.3.4"), "1.2.3");
  assert.equal(normalizeVersion("1.2.3.4.5"), "1.2.3");
});

test("normalizeVersion maps non-numeric segments to 0", () => {
  assert.equal(normalizeVersion("1.x.3"), "1.0.3");
  assert.equal(normalizeVersion("1..3"), "1.0.3");
  assert.equal(normalizeVersion("1.2.3-beta"), "1.2.0");
  assert.equal(normalizeVersion(""), "0.0.0");
  assert.equal(normalizeVersion("v"), "0.0.0");
});

test("normalizeVersion strips leading zeros without numeric overflow", () => {
  assert.equal(normalizeVersion("v01.002.0003"), "1.2.3");
  assert.equal(normalizeVersion("0.0.0"), "0.0.0");
});

test("formatVersion adds exactly one v and keeps the empty case empty", () => {
  assert.equal(formatVersion(""), "");
  assert.equal(formatVersion("   "), "");
  assert.equal(formatVersion("1.2.3"), "v1.2.3");
  assert.equal(formatVersion("v1.2.3"), "v1.2.3");
  assert.equal(formatVersion("V1.2"), "v1.2.0");
  assert.equal(formatVersion("v1.2.3+sha"), "v1.2.3");
  // the H2 regression: never "vv..."
  assert.ok(!formatVersion("v1.2.3").includes("vv"));
});

test("compareVersions uses the same normalization (v-prefix / missing segments)", () => {
  assert.equal(compareVersions("v1.2.3", "1.2.3"), 0);
  assert.equal(compareVersions("1.2", "1.2.0"), 0);
  assert.equal(compareVersions("1.2.10", "1.2.9"), 1);
  assert.equal(compareVersions("1.2.9", "1.2.10"), -1);
  assert.equal(compareVersions("0.9.9", "1.0.0"), -1);
  assert.equal(compareVersions("1.2.3", "1.2.3+build"), 0);
});

test("pickLatestTag only accepts plain dotted tags and returns a normalized max", () => {
  assert.equal(pickLatestTag(["v1.2.3", "1.2.4"]), "1.2.4");
  assert.equal(pickLatestTag(["v1.2.3", "v1.10.0", "v1.9.9"]), "1.10.0");
  assert.equal(pickLatestTag(["  v1.2.3  "]), "1.2.3");
  assert.equal(pickLatestTag(["v1.2.3.4"]), "1.2.3");
  assert.equal(pickLatestTag([]), null);
});

test("pickLatestTag skips prerelease and non-version tags instead of downgrading", () => {
  // 整合裁决⑦:预发布 tag 一律跳过,不参与 compare
  assert.equal(pickLatestTag(["v1.2.3-beta", "v1.2.2"]), "1.2.2");
  assert.equal(pickLatestTag(["v1.2.3-beta"]), null);
  assert.equal(pickLatestTag(["nightly", "latest"]), null);
  assert.equal(pickLatestTag(["v1.2.3-beta", "v2.0.0-rc.1"]), null);
});

test("checkHostUpdate publishes the normalized latest plus the raw tag", () => {
  // HostUpdateInfo is a compile-time type; this guards the wire shape the
  // client relies on (latest has no "v", latestRaw keeps the release tag).
  const src = readFileSync(new URL("../src/server/update-check.ts", import.meta.url), "utf8");
  assert.match(src, /latestRaw\?: string/);
  assert.match(src, /latest:\s*picked\.latest/);
  assert.match(src, /latestRaw:\s*picked\.raw/);
  assert.match(src, /compareVersions\(picked\.latest, current\)/);
});
