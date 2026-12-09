/**
 * Host-side plugin update check: compare the running version against the
 * latest Gitee release tag (same feed the phone App uses). The result surfaces
 * as a one-line colored hint in the floating panel — never a dialog.
 *
 * Mirrors apk-link.ts's hygiene: constant https://gitee.com API URL, short
 * abort timeout, success-only caching with a longer TTL, and in-flight
 * dedupe. Failures stay silent (the hint simply doesn't render).
 */
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

// List endpoint + client-side compare, NOT /releases/latest: Gitee's "latest"
// endpoint returns the most-recently-EDITED release, so merely touching an old
// release (rename, note reformat) advertises a stale version as latest — hit
// for real on 2026-11-04 (edit bumped an old release's updated time and the
// App/host all reported v1.0.0 as newest). The list endpoint is ordered by
// creation date; picking the highest tag client-side is immune to that.
const GITEE_RELEASES_API = "https://gitee.com/api/v5/repos/qianfengbingtang/phone-lens/releases?per_page=100&direction=desc";
/** A fresh result suppresses further API calls for 12h (host sits open all day). */
const OK_TTL_MS = 12 * 60 * 60 * 1000;
/** A failed check retries after 30min instead of hammering the API per panel-open. */
const FAIL_TTL_MS = 30 * 60 * 1000;
const TIMEOUT_MS = 6_000;

export interface HostUpdateInfo {
  current: string;
  /** Normalized latest version WITHOUT a leading "v" (display adds it). */
  latest: string;
  /** Raw Gitee release tag the comparison came from (e.g. "v1.2.3"). */
  latestRaw?: string;
  updateAvailable: boolean;
  checkedAt: number;
}

let cached: { info: HostUpdateInfo | null; at: number } | null = null;
let inflight: Promise<HostUpdateInfo | null> | null = null;

/** Running plugin version. `../package.json` matches http.ts's hostVersion():
 * tsdown flattens every entry into lib/*.js, so ONE level up is the package
 * root in BOTH bundle shapes (lib/index.js, lib/dev.js). A failed read (or
 * "0.0.0") makes the caller report null — never a bogus "update available". */
function ownVersion(): string {
  try {
    const pkg = JSON.parse(readFileSync(fileURLToPath(new URL("../package.json", import.meta.url)), "utf8")) as { version?: string };
    return typeof pkg.version === "string" && pkg.version ? pkg.version : "0.0.0";
  } catch {
    return "0.0.0";
  }
}

/**
 * ONE version vocabulary for the whole host side. Sources disagree on shape:
 * the Gitee release tag already carries a leading "v" (v1.2.3), package.json
 * does not (1.2.3), and build metadata may ride a "+sha" suffix. Normalize to
 * a bare three-segment x.y.z (missing/non-numeric segments = 0) so display and
 * comparison never drift apart — the web UI mirrors this exact rule in
 * client.js (verKey/verLabel); keep the two in lockstep.
 */
export function normalizeVersion(v: string): string {
  const raw = (v ?? "").trim().replace(/^[vV]/, "").split("+")[0] ?? "";
  const seg = raw
    .split(".")
    .slice(0, 3)
    .map((s) => (/^\d+$/.test(s) ? s.replace(/^0+(?=\d)/, "") : "0"));
  while (seg.length < 3) seg.push("0");
  return seg.join(".");
}

/** Display form: "" stays "" (nothing to show), everything else gets one "v". */
export function formatVersion(v: string): string {
  if (!v || !v.trim()) return "";
  return `v${normalizeVersion(v)}`;
}

/** Three-segment x.y.z compare over the normalized form (missing segments = 0). */
export function compareVersions(a: string, b: string): number {
  const pa = normalizeVersion(a).split(".").map((s) => Number.parseInt(s, 10) || 0);
  const pb = normalizeVersion(b).split(".").map((s) => Number.parseInt(s, 10) || 0);
  for (let i = 0; i < 3; i++) {
    const av = pa[i] ?? 0;
    const bv = pb[i] ?? 0;
    if (av !== bv) return av < bv ? -1 : 1;
  }
  return 0;
}

/**
 * A release tag we can actually compare: optional leading v/V + plain dotted
 * digits. Prerelease/named tags ("v1.2.3-beta", "nightly") are NOT downgraded
 * inside compareVersions — they are skipped here so a beta tag can never be
 * advertised as the latest stable release.
 */
const VERSION_TAG_RE = /^[vV]?[0-9]+([.][0-9]+)*$/;

/** Highest comparable tag + the raw tag it came from (null when none qualify). */
function pickLatestTagEntry(tags: readonly string[]): { latest: string; raw: string } | null {
  let best: { latest: string; raw: string } | null = null;
  for (const tag of tags) {
    if (typeof tag !== "string") continue;
    const raw = tag.trim();
    if (!VERSION_TAG_RE.test(raw)) continue;
    const latest = normalizeVersion(raw);
    if (best === null || compareVersions(latest, best.latest) > 0) best = { latest, raw };
  }
  return best;
}

/** Highest dotted-version tag across `tags`, normalized (no leading "v"). */
export function pickLatestTag(tags: string[]): string | null {
  return pickLatestTagEntry(tags)?.latest ?? null;
}

/** Highest release tag across the first page of the trusted Gitee feed, or
 *  null on any failure. Client-side max() over tag_name, so a stale-but-recently
 *  edited release can never shadow the real newest version. */
async function fetchLatestGiteeTag(): Promise<{ latest: string; raw: string } | null> {
  try {
    const url = new URL(GITEE_RELEASES_API);
    // request-URL hygiene: only https on the trusted release host
    if (url.protocol !== "https:" || url.host !== "gitee.com") return null;
    const res = await fetch(url, { signal: AbortSignal.timeout(TIMEOUT_MS) });
    if (!res.ok) return null;
    const data = (await res.json()) as unknown;
    if (!Array.isArray(data)) return null;
    const tags: string[] = [];
    for (const row of data) {
      const tag = (row as { tag_name?: unknown } | null)?.tag_name;
      if (typeof tag === "string" && tag.trim()) tags.push(tag);
    }
    return pickLatestTagEntry(tags);
  } catch {
    return null;
  }
}

/**
 * Check for a host-side plugin update (cached; called per panel-open).
 * Returns null when the feed is unreachable — the UI then shows nothing.
 */
export async function checkHostUpdate(): Promise<HostUpdateInfo | null> {
  if (cached && Date.now() - cached.at < (cached.info ? OK_TTL_MS : FAIL_TTL_MS)) return cached.info;
  if (inflight) return inflight;
  inflight = (async () => {
    const current = ownVersion();
    let info: HostUpdateInfo | null = null;
    const picked = current === "0.0.0" ? null : await fetchLatestGiteeTag();
    if (picked && current !== "0.0.0") {
      // `latest` is normalized (no "v") for comparison/display; `latestRaw`
      // keeps the release tag verbatim for diagnostics
      info = { current, latest: picked.latest, latestRaw: picked.raw, updateAvailable: compareVersions(picked.latest, current) > 0, checkedAt: Date.now() };
    }
    cached = { info, at: Date.now() };
    return info;
  })().finally(() => {
    inflight = null;
  });
  return inflight;
}
