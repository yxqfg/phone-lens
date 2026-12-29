import { basename, dirname, join, resolve, sep } from "node:path";
import { appendFileSync, closeSync, existsSync, mkdirSync, openSync, readFileSync, renameSync, statSync, writeFileSync, writeSync } from "node:fs";
import { Service } from "@deepseek-ai/cordis";
import z from "@deepseek-ai/schemastery";
import { createUserMessage } from "@deepseek-ai/dsh-llm";
import { defineTool } from "@deepseek-ai/dsh-tools";
import { createHash, randomBytes, randomInt, randomUUID, timingSafeEqual } from "node:crypto";
import { createServer } from "node:http";
import { open, readFile, readdir, realpath, rm, stat, unlink } from "node:fs/promises";
import * as os from "node:os";
import { homedir } from "node:os";
import { WebSocketServer } from "ws";
import QRCode from "qrcode";
import { fileURLToPath } from "node:url";
import { isIP } from "node:net";
import { execFile } from "node:child_process";
import { env } from "node:process";

//#region src/config.ts
/**

* Offline fallback for the Gitee APK download link. Since v1.0.2 the actual

* link is resolved from Gitee's public latest-release API at runtime (see

* server/apk-link.ts), so this constant needs NO per-release bump anymore —

* it only serves when the API is unreachable, and deliberately points at a

* release known to exist (pointing it at a future tag would 404 until that

* release is actually published).

*/
const GITEE_APK_DEFAULT = "https://gitee.com/qianfengbingtang/phone-lens/releases/download/v1.1.0/app-release.apk";
/** Coerce an unknown config object (cordis patch row / CLI overrides) into LensConfig. */
function normalizeConfig(raw) {
	const r = raw ?? {};
	const server = r.server ?? {};
	const limits = r.limits ?? {};
	const pairing = r.pairing ?? {};
	const preview = r.preview ?? {};
	const target = r.target ?? {};
	const remote = r.remote ?? {};
	const p2pGuard = r.p2pGuard ?? {};
	const app = r.app ?? {};
	const GITHUB_APK = "https://github.com/yxqfg/phone-lens/releases/latest/download/app-release.apk";
	const giteeUrl = typeof app.giteeUrl === "string" && app.giteeUrl ? app.giteeUrl : GITEE_APK_DEFAULT;
	const allowed = Array.isArray(limits.allowedTypes) ? limits.allowedTypes.filter((t) => typeof t === "string") : void 0;
	return {
		server: {
			host: typeof server.host === "string" && server.host ? server.host : "0.0.0.0",
			port: Number.isInteger(server.port) && server.port > 0 && server.port < 65536 ? server.port : 8791
		},
		limits: {
			maxUploadBytes: positiveInt(limits.maxUploadBytes, 10 * 1024 * 1024),
			maxVideoUploadBytes: positiveInt(limits.maxVideoUploadBytes, 100 * 1024 * 1024),
			allowedTypes: allowed && allowed.length > 0 ? allowed : ["image/jpeg", "image/png"],
			previewFrameMaxBytes: positiveInt(limits.previewFrameMaxBytes, 512 * 1024),
			maxStoredUploads: positiveInt(limits.maxStoredUploads, 200)
		},
		pairing: {
			codeTtlMs: positiveInt(pairing.codeTtlMs, 15 * 60 * 1e3),
			extraHosts: Array.isArray(pairing.extraHosts) ? pairing.extraHosts.filter((h) => typeof h === "string").map((h) => h.trim()).filter((h) => h.length > 0) : []
		},
		preview: {
			maxWidth: positiveInt(preview.maxWidth, 854),
			maxHeight: positiveInt(preview.maxHeight, 480),
			fps: clampInt(preview.fps, 1, 30, 10),
			jpegQuality: clampInt(preview.jpegQuality, 20, 95, 70)
		},
		target: {
			mode: target.mode === "pinned" ? "pinned" : "latest",
			pinnedSessionId: typeof target.pinnedSessionId === "string" && target.pinnedSessionId ? target.pinnedSessionId : null
		},
		remote: {
			enabled: remote.enabled === true,
			host: typeof remote.host === "string" && remote.host ? remote.host : "127.0.0.1",
			port: positiveInt(remote.port, 8792),
			publicHost: typeof remote.publicHost === "string" ? remote.publicHost.trim() : "",
			publicPort: nonNegativeInt(remote.publicPort, 0),
			scheme: remote.scheme === "http" ? "http" : "https",
			hostAllowlist: Array.isArray(remote.hostAllowlist) ? remote.hostAllowlist.filter((h) => typeof h === "string").map((h) => h.trim().toLowerCase()).filter((h) => h.length > 0) : [],
			trustProxy: remote.trustProxy === true
		},
		p2pGuard: {
			enabled: p2pGuard.enabled !== false,
			cliPath: typeof p2pGuard.cliPath === "string" && p2pGuard.cliPath.trim() ? p2pGuard.cliPath.trim() : "easytier-cli",
			rpcPortal: typeof p2pGuard.rpcPortal === "string" && p2pGuard.rpcPortal.trim() ? p2pGuard.rpcPortal.trim() : "127.0.0.1:15888",
			intervalMs: typeof p2pGuard.intervalMs === "number" && Number.isFinite(p2pGuard.intervalMs) ? Math.max(500, Math.floor(p2pGuard.intervalMs)) : 3e3
		},
		app: {
			giteeUrl,
			githubUrl: typeof app.githubUrl === "string" && app.githubUrl ? app.githubUrl : GITHUB_APK,
			downloadUrl: typeof app.downloadUrl === "string" && app.downloadUrl ? app.downloadUrl : giteeUrl
		}
	};
}
function positiveInt(value, fallback) {
	return Number.isInteger(value) && value > 0 ? value : fallback;
}
function nonNegativeInt(value, fallback) {
	return Number.isInteger(value) && value >= 0 ? value : fallback;
}
function clampInt(value, min, max, fallback) {
	if (!Number.isInteger(value)) return fallback;
	const n = value;
	return Math.min(max, Math.max(min, n));
}

//#endregion
//#region src/inject/target.ts
/**

* Resolves the session an upload should be injected into.

*

* Phase 1: pure config view, no live agents (the agent-event wiring that

* feeds `latest` lands in Phase 2 — see architecture.md §2 D4).

*/
var TargetTracker = class {
	constructor(config) {
		this.config = config;
	}
	/** The session an incoming image would target right now, if any. */
	resolve() {
		if (this.config.target.mode === "pinned" && this.config.target.pinnedSessionId) return {
			sessionId: this.config.target.pinnedSessionId,
			title: "(pinned)",
			active: true,
			running: false
		};
		return null;
	}
	/** Choosable targets for GET /targets. */
	list() {
		const pinned = this.resolve();
		return pinned ? [pinned] : [];
	}
	mode() {
		return this.config.target.mode;
	}
};

//#endregion
//#region src/store/pairing.ts
/** One-shot pairing-code lifecycle: create / verify / burn, with TTL. */
var PairingStore = class {
	code = null;
	createdAt = 0;
	expiresAt = 0;
	used = false;
	constructor(ttlMs) {
		this.ttlMs = ttlMs;
	}
	/** Current live code, or a freshly minted one. */
	current() {
		const now = Date.now();
		if (this.code === null || this.used || now >= this.expiresAt) this.mint(now);
		return {
			code: this.code,
			expiresAt: this.expiresAt
		};
	}
	/** Force a fresh code (manual refresh). Invalidates the previous one. */
	refresh() {
		this.mint(Date.now());
		return {
			code: this.code,
			expiresAt: this.expiresAt
		};
	}
	/**
	
	* Verify a submitted code and burn it on success.
	
	* Constant-time compare; expired codes read as invalid.
	
	*/
	verify(submitted) {
		if (this.code === null || this.used) return {
			ok: false,
			reason: "invalid"
		};
		const now = Date.now();
		if (now >= this.expiresAt) return {
			ok: false,
			reason: "expired"
		};
		const a = Buffer.from(submitted);
		const b = Buffer.from(this.code);
		const same = a.length === b.length && timingSafeEqual(a, b);
		if (!same) return {
			ok: false,
			reason: "invalid"
		};
		this.used = true;
		return { ok: true };
	}
	mint(now) {
		this.code = String(randomInt(0, 1e8)).padStart(8, "0");
		this.createdAt = now;
		this.expiresAt = now + this.ttlMs;
		this.used = false;
	}
};
/** Mint a per-device token. Only its SHA-256 may be persisted. */
function mintDeviceToken() {
	return randomBytes(32).toString("hex");
}
function hashToken(token) {
	return createHash("sha256").update(token).digest("hex");
}
/** Constant-time token-hash comparison. */
function tokenHashMatches(recordHash, presentedToken) {
	const a = Buffer.from(recordHash, "hex");
	const b = Buffer.from(hashToken(presentedToken), "hex");
	return a.length === b.length && a.length > 0 && timingSafeEqual(a, b);
}

//#endregion
//#region src/store/devices.ts
/**

* Paired-device registry, persisted as JSON under the plugin data dir.

* Records carry token HASHES only; the raw token exists solely in the

* pairing response and the phone's secure storage.

*/
var DeviceStore = class {
	devices = new Map();
	file;
	constructor(dataDir) {
		mkdirSync(dataDir, { recursive: true });
		this.file = join(dataDir, "devices.json");
		this.load();
	}
	load() {
		if (!existsSync(this.file)) return;
		try {
			const raw = JSON.parse(readFileSync(this.file, "utf8"));
			for (const d of raw.devices ?? []) if (typeof d?.deviceId === "string" && typeof d?.tokenHash === "string") this.devices.set(d.deviceId, {
				...d,
				name: d.name ?? "unknown",
				model: d.model ?? "",
				firstPairedAt: d.firstPairedAt ?? Date.now(),
				lastSeenAt: d.lastSeenAt ?? 0
			});
		} catch {}
	}
	persist() {
		try {
			const tmp = `${this.file}.tmp`;
			writeFileSync(tmp, JSON.stringify({
				version: 1,
				devices: [...this.devices.values()]
			}, null, 2), "utf8");
			renameSync(tmp, this.file);
		} catch {}
	}
	/** Register/re-register a device, uniquifying the name against others. */
	upsert(record) {
		const prior = this.devices.get(record.deviceId);
		const full = {
			...record,
			name: this.uniquifyName(record.deviceId, record.name),
			firstPairedAt: prior?.firstPairedAt ?? Date.now(),
			lastSeenAt: Date.now()
		};
		this.devices.set(record.deviceId, full);
		this.persist();
		return full;
	}
	/** Make a display name unique among other devices (x, x (2), x (3), …). */
	uniquifyName(deviceId, name) {
		const others = [...this.devices.values()].map((d) => d.name).filter((n, i, arr) => arr.indexOf(n) === i);
		const base = name.trim() || "Android 设备";
		if (!others.includes(base)) return base;
		for (let n = 2;; n++) {
			const candidate = `${base} (${n})`;
			if (!others.includes(candidate)) return candidate;
		}
	}
	/** Rename a device (user-editable in the web UI); returns the updated record. */
	rename(deviceId, name) {
		const record = this.devices.get(deviceId);
		if (!record) return null;
		record.name = name.trim() || record.name;
		this.persist();
		return record;
	}
	/** Authenticate deviceId + token; refreshes lastSeenAt on success. */
	authenticate(deviceId, token) {
		const record = this.devices.get(deviceId);
		if (!record) return null;
		if (!tokenHashMatches(record.tokenHash, token)) return null;
		if (Date.now() - record.lastSeenAt > 6e4) {
			record.lastSeenAt = Date.now();
			this.persist();
		} else record.lastSeenAt = Date.now();
		return record;
	}
	remove(deviceId) {
		const had = this.devices.delete(deviceId);
		if (had) this.persist();
		return had;
	}
	list() {
		return [...this.devices.values()].sort((a, b) => b.lastSeenAt - a.lastSeenAt);
	}
	count() {
		return this.devices.size;
	}
};

//#endregion
//#region src/store/settings.ts
const SAVE_MODES = [
	"composer",
	"folder",
	"both"
];
/**

* User-facing capture settings, persisted as JSON under the plugin data dir.

* Stored host-side on purpose: the folder save happens on this machine, and

* every loopback view (overlay, /view.html) must see the same mode.

*/
var AppSettingsStore = class {
	data;
	constructor(file, defaultSaveDir) {
		this.file = file;
		this.defaultSaveDir = defaultSaveDir;
		this.data = {
			saveToComposer: true,
			saveToFolder: false,
			saveDir: "",
			modelToolsEnabled: true,
			modelToolsConfirmFree: false,
			workBetaEnabled: false
		};
		this.load();
	}
	load() {
		if (!existsSync(this.file)) return;
		try {
			const raw = JSON.parse(readFileSync(this.file, "utf8"));
			const hasComposer = typeof raw.saveToComposer === "boolean";
			const hasFolder = typeof raw.saveToFolder === "boolean";
			if (hasComposer) this.data.saveToComposer = raw.saveToComposer;
			if (hasFolder) this.data.saveToFolder = raw.saveToFolder;
			if (!hasComposer && !hasFolder && SAVE_MODES.includes(raw.saveMode)) {
				const mode = raw.saveMode;
				this.data.saveToComposer = mode !== "folder";
				this.data.saveToFolder = mode !== "composer";
			}
			if (typeof raw.saveDir === "string") this.data.saveDir = raw.saveDir;
			if (typeof raw.modelToolsEnabled === "boolean") this.data.modelToolsEnabled = raw.modelToolsEnabled;
			if (typeof raw.modelToolsConfirmFree === "boolean") this.data.modelToolsConfirmFree = raw.modelToolsConfirmFree;
			if (typeof raw.workBetaEnabled === "boolean") this.data.workBetaEnabled = raw.workBetaEnabled;
		} catch {}
	}
	get() {
		return { ...this.data };
	}
	/** Effective absolute folder (resolved default when unset). */
	effectiveSaveDir() {
		return this.data.saveDir.trim() || this.defaultSaveDir;
	}
	/** Tri-state projection for the legacy HTTP field (older Web UI pages). */
	legacySaveMode() {
		if (this.data.saveToComposer && this.data.saveToFolder) return "both";
		if (this.data.saveToFolder) return "folder";
		return "composer";
	}
	set(patch) {
		if (typeof patch.saveToComposer === "boolean") this.data.saveToComposer = patch.saveToComposer;
		if (typeof patch.saveToFolder === "boolean") this.data.saveToFolder = patch.saveToFolder;
		if (patch.saveMode && SAVE_MODES.includes(patch.saveMode) && typeof patch.saveToComposer !== "boolean" && typeof patch.saveToFolder !== "boolean") {
			this.data.saveToComposer = patch.saveMode !== "folder";
			this.data.saveToFolder = patch.saveMode !== "composer";
		}
		if (typeof patch.saveDir === "string") this.data.saveDir = patch.saveDir.replace(/^["']|["']$/g, "").trim();
		if (typeof patch.modelToolsEnabled === "boolean") this.data.modelToolsEnabled = patch.modelToolsEnabled;
		if (typeof patch.modelToolsConfirmFree === "boolean") this.data.modelToolsConfirmFree = patch.modelToolsConfirmFree;
		if (typeof patch.workBetaEnabled === "boolean") this.data.workBetaEnabled = patch.workBetaEnabled;
		this.persist();
		return this.get();
	}
	persist() {
		try {
			mkdirSync(join(this.file, ".."), { recursive: true });
			const tmp = `${this.file}.tmp`;
			writeFileSync(tmp, JSON.stringify(this.data, null, 2), "utf8");
			renameSync(tmp, this.file);
		} catch {}
	}
};

//#endregion
//#region src/types.ts
const ERROR_CODES = {
	AUTH_REQUIRED: "AUTH_REQUIRED",
	PAIR_CODE_INVALID: "PAIR_CODE_INVALID",
	PAIR_CODE_EXPIRED: "PAIR_CODE_EXPIRED",
	RATE_LIMITED: "RATE_LIMITED",
	TYPE_NOT_ALLOWED: "TYPE_NOT_ALLOWED",
	TOO_LARGE: "TOO_LARGE",
	BAD_MAGIC: "BAD_MAGIC",
	STORE_FAILED: "STORE_FAILED",
	NO_CAMERA: "NO_CAMERA",
	CAPTURE_TIMEOUT: "CAPTURE_TIMEOUT",
	LOOPBACK_ONLY: "LOOPBACK_ONLY",
	BAD_HOST: "BAD_HOST",
	BAD_REQUEST: "BAD_REQUEST",
	P2P_RELAY_BLOCKED: "P2P_RELAY_BLOCKED",
	INTERNAL: "INTERNAL"
};

//#endregion
//#region src/server/update-check.ts
const GITEE_RELEASES_API$1 = "https://gitee.com/api/v5/repos/qianfengbingtang/phone-lens/releases?per_page=100&direction=desc";
/** A fresh result suppresses further API calls for 12h (host sits open all day). */
const OK_TTL_MS = 12 * 60 * 60 * 1e3;
/** A failed check retries after 30min instead of hammering the API per panel-open. */
const FAIL_TTL_MS = 30 * 60 * 1e3;
const TIMEOUT_MS = 6e3;
let cached$1 = null;
let inflight$1 = null;
/** Running plugin version. `../package.json` matches http.ts's hostVersion():

* tsdown flattens every entry into lib/*.js, so ONE level up is the package

* root in BOTH bundle shapes (lib/index.js, lib/dev.js). A failed read (or

* "0.0.0") makes the caller report null — never a bogus "update available". */
function ownVersion$1() {
	try {
		const pkg = JSON.parse(readFileSync(fileURLToPath(new URL("../package.json", import.meta.url)), "utf8"));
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
function normalizeVersion(v) {
	const raw = (v ?? "").trim().replace(/^[vV]/, "").split("+")[0] ?? "";
	const seg = raw.split(".").slice(0, 3).map((s) => /^\d+$/.test(s) ? s.replace(/^0+(?=\d)/, "") : "0");
	while (seg.length < 3) seg.push("0");
	return seg.join(".");
}
/** Three-segment x.y.z compare over the normalized form (missing segments = 0). */
function compareVersions(a, b) {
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
function pickLatestTagEntry(tags) {
	let best = null;
	for (const tag of tags) {
		if (typeof tag !== "string") continue;
		const raw = tag.trim();
		if (!VERSION_TAG_RE.test(raw)) continue;
		const latest = normalizeVersion(raw);
		if (best === null || compareVersions(latest, best.latest) > 0) best = {
			latest,
			raw
		};
	}
	return best;
}
/** Highest release tag across the first page of the trusted Gitee feed, or

*  null on any failure. Client-side max() over tag_name, so a stale-but-recently

*  edited release can never shadow the real newest version. */
async function fetchLatestGiteeTag() {
	try {
		const url = new URL(GITEE_RELEASES_API$1);
		if (url.protocol !== "https:" || url.host !== "gitee.com") return null;
		const res = await fetch(url, { signal: AbortSignal.timeout(TIMEOUT_MS) });
		if (!res.ok) return null;
		const data = await res.json();
		if (!Array.isArray(data)) return null;
		const tags = [];
		for (const row of data) {
			const tag = row?.tag_name;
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
async function checkHostUpdate() {
	if (cached$1 && Date.now() - cached$1.at < (cached$1.info ? OK_TTL_MS : FAIL_TTL_MS)) return cached$1.info;
	if (inflight$1) return inflight$1;
	inflight$1 = (async () => {
		const current = ownVersion$1();
		let info = null;
		const picked = current === "0.0.0" ? null : await fetchLatestGiteeTag();
		if (picked && current !== "0.0.0") info = {
			current,
			latest: picked.latest,
			latestRaw: picked.raw,
			updateAvailable: compareVersions(picked.latest, current) > 0,
			checkedAt: Date.now()
		};
		cached$1 = {
			info,
			at: Date.now()
		};
		return info;
	})().finally(() => {
		inflight$1 = null;
	});
	return inflight$1;
}

//#endregion
//#region src/inject/admit.ts
/** Magic-byte whitelist check — never trust Content-Type alone. */
function magicMatches(mediaType, head) {
	if (mediaType === "image/jpeg") return head.length >= 3 && head[0] === 255 && head[1] === 216 && head[2] === 255;
	if (mediaType === "image/png") return head.length >= 4 && head[0] === 137 && head[1] === 80 && head[2] === 78 && head[3] === 71;
	return false;
}
/**

* MP4 container sniff (1.3.7, POST /upload-video): an ISOBMFF file starts with

* a box whose 4-byte big-endian size is followed by the `ftyp` box type.

* Enforced on top of the declared Content-Type, never instead of it.

*/
function isMp4(buf) {
	return buf.length >= 12 && buf.toString("latin1", 4, 8) === "ftyp";
}
/**

* Persist one image through the durable attachment seam.

* Falls back to a content-addressed file when the dsh attachments service is

* not mounted (standalone dev / unusual profile), so uploads never vanish.

*/
async function admitImage(input, attachments, fallbackDir) {
	if (attachments) {
		const refs = await attachments.saveImages([{
			data: input.data,
			mediaType: input.mediaType,
			name: input.name
		}]);
		const ref = refs[0];
		if (!ref) throw new Error("attachment store returned no reference");
		return {
			ref,
			storage: "attachments"
		};
	}
	const ext = input.mediaType === "image/png" ? "png" : "jpg";
	const digest = createHash("sha1").update(input.data).digest("hex").slice(0, 16);
	mkdirSync(fallbackDir, { recursive: true });
	const filePath = join(fallbackDir, `${digest}-${input.name.replace(/[^\w.-]+/g, "_") || "image"}.${ext}`);
	writeFileSync(filePath, input.data);
	return {
		ref: {
			attachmentId: `file:${digest}`,
			mediaType: input.mediaType,
			bytes: input.data.byteLength,
			width: 0,
			height: 0,
			name: input.name
		},
		storage: "file",
		filePath
	};
}

//#endregion
//#region src/server/apk-link.ts
const GITEE_RELEASES_API = "https://gitee.com/api/v5/repos/qianfengbingtang/phone-lens/releases?per_page=100&direction=desc";
const CACHE_TTL_MS = 10 * 60 * 1e3;
const REQUEST_TIMEOUT_MS = 6e3;
let cached = null;
let inflight = null;
/** The asset URL comes from an external API response, so re-validate it before

*  it ever reaches a QR code: https only, and only the expected release host —

*  never localhost/loopback/private addresses or any other origin. */
function isTrustedGiteeAsset(raw) {
	if (typeof raw !== "string" || !raw.startsWith("https://")) return false;
	try {
		const u = new URL(raw);
		return u.protocol === "https:" && u.host === "gitee.com";
	} catch {
		return false;
	}
}
async function fetchLatestGiteeApk() {
	const ctrl = new AbortController();
	const timer = setTimeout(() => ctrl.abort(), REQUEST_TIMEOUT_MS);
	try {
		const resp = await fetch(GITEE_RELEASES_API, {
			signal: ctrl.signal,
			headers: { accept: "application/json" }
		});
		if (!resp.ok) return null;
		const data = await resp.json();
		if (!Array.isArray(data)) return null;
		const rows = data.filter((row) => typeof row?.tag_name === "string" && !!row.tag_name.trim()).sort((a, b) => compareVersions(b.tag_name.trim(), a.tag_name.trim()));
		const newest = rows[0];
		if (!newest || !Array.isArray(newest.assets)) return null;
		for (const asset of newest.assets) {
			const row = asset;
			if (typeof row.name === "string" && row.name.startsWith("app-release.apk") && isTrustedGiteeAsset(row.browser_download_url)) return row.browser_download_url;
		}
		return null;
	} catch {
		return null;
	} finally {
		clearTimeout(timer);
	}
}
/** Resolve the latest APK URL (cached 10 min, in-flight deduped).

*  Resolves null when the API is unreachable or carries no trusted asset. */
function resolveLatestGiteeApk() {
	if (cached && Date.now() - cached.at < CACHE_TTL_MS) return Promise.resolve(cached.url);
	if (inflight) return inflight;
	inflight = fetchLatestGiteeApk().then((url) => {
		if (url) cached = {
			url,
			at: Date.now()
		};
		return url;
	}).finally(() => {
		inflight = null;
	});
	return inflight;
}
/**

* Refresh config.app download links in place, but only while they still carry

* the built-in defaults — an explicit user config always wins. Mutating the

* shared config object lets the QR endpoints keep reading the plain fields.

*/
async function refreshAppApkLinks(config) {
	if (config.app.giteeUrl !== GITEE_APK_DEFAULT) return;
	const url = await resolveLatestGiteeApk();
	if (!url) return;
	config.app.giteeUrl = url;
	if (config.app.downloadUrl === GITEE_APK_DEFAULT) config.app.downloadUrl = url;
}

//#endregion
//#region src/server/qr.ts
/** Rank an IPv4 candidate: private LAN ranges first, virtual/tethering included. */
function rankAddress(ip) {
	if (ip.startsWith("192.168.")) return 0;
	if (ip.startsWith("172.")) return 1;
	if (ip.startsWith("10.")) return 2;
	return 3;
}
/**

* Sort addresses so the most useful LAN candidate is first. Extracted from

* lanAddresses() (behaviour unchanged) so the payload tests can feed a fixed

* list instead of the machine's real interfaces.

*/
function rankAddresses(addrs) {
	return [...addrs].sort((a, b) => rankAddress(a.ip) - rankAddress(b.ip) || a.ip.localeCompare(b.ip));
}
/** Enumerate LAN IPv4 candidates: private ranges first, virtual/tethering included. */
function lanAddresses() {
	const out = [];
	for (const [iface, addrs] of Object.entries(os.networkInterfaces())) for (const addr of addrs ?? []) {
		if (addr.family !== "IPv4" || addr.internal) continue;
		out.push({
			ip: addr.address,
			iface
		});
	}
	return rankAddresses(out);
}
/**

* 本机全局 IPv6(Global Unicast 2000::/3,排除 link-local fe80::/10、

* ULA fc00::/7、回环、IPv4 映射 ::ffff:)。用于 1.3.7 远程 IPv6 自动直连码。

*/
function globalIpv6Addresses() {
	const seen = new Set();
	for (const addrs of Object.values(os.networkInterfaces())) for (const addr of addrs ?? []) {
		if (addr.family !== "IPv6" || addr.internal) continue;
		const ip = (addr.address.split("%")[0] ?? "").toLowerCase();
		if (!ip) continue;
		const first = parseInt(ip.split(":")[0] ?? "", 16);
		if (!Number.isFinite(first) || first < 8192 || first > 16383) continue;
		seen.add(ip);
	}
	return [...seen];
}
/** 1.3.7: virtual-network interface name pattern (EasyTier / TUN / TAP / WireGuard …).

* Windows EasyTier 的 wintun 网卡叫 `et_1` / `et_2`（不叫 EasyTier，Node 的

* os.networkInterfaces() 只给友好名）→ 用 `^et_\d+$` 兜住这个平台差异。 */
const VIRTUAL_IFACE_RE = /easy|tier|tun|tap|utun|wg|wireguard|^et_\d+$/i;
/**

* 从网卡表里挑虚拟网/组网地址:接口名匹配 /easy|tier|tun|tap|utun|wg|wireguard|^et_\d+$/i

* 的非内部 IPv4,再加 extraHosts(去重保序)。

*/
function pickVirtualAddresses(ifaces = os.networkInterfaces(), extraHosts = []) {
	const out = [];
	const seen = new Set();
	for (const [iface, addrs] of Object.entries(ifaces)) {
		if (!VIRTUAL_IFACE_RE.test(iface)) continue;
		for (const addr of addrs ?? []) {
			if (addr.family !== "IPv4" || addr.internal) continue;
			if (seen.has(addr.address)) continue;
			seen.add(addr.address);
			out.push(addr.address);
		}
	}
	for (const raw of extraHosts) {
		const host = typeof raw === "string" ? raw.trim() : "";
		if (!host || seen.has(host)) continue;
		seen.add(host);
		out.push(host);
	}
	return out;
}
/**

* 1.3.7: 判断一条连接的本端地址（req.socket.localAddress）是否落在虚拟网卡

* IPv4 上 —— 即这条请求是经 EasyTier 等虚拟网进来的。/status 用它给出

* `viaVirtual`，App 据此给已有/手动输入的虚拟网记录补上「远程(虚拟网)」标志。

*/
function isVirtualAddress(local, virtualAddrs = pickVirtualAddresses()) {
	let s = String(local ?? "").trim().toLowerCase();
	if (s.startsWith("[")) {
		const end = s.indexOf("]");
		s = end > 0 ? s.slice(1, end) : s.slice(1);
	}
	const zone = s.indexOf("%");
	if (zone >= 0) s = s.slice(0, zone);
	if (s.startsWith("::ffff:")) s = s.slice(7);
	if (!s) return false;
	return virtualAddrs.some((a) => String(a).trim().toLowerCase() === s);
}
/** 1.3.7: virtual-network pairing payload (protocol v2, always plain http).

* `lan=1` marks it as a virtual-LAN record on the App side: scanning needs

* no remote-access toggle and stores transport=lan (preview streaming stays

* allowed — the virtual network is a direct peer link, not a slow relay). */
function virtualPairingPayload(code, host, port) {
	return `lensmate://pair?v=2&scheme=http&host=${encodeURIComponent(host)}&port=${port}&code=${code}&lan=1`;
}
/**

* 1.3.7 remote pairing payload (protocol v2): points at the public

* scheme/host/port of the remote-access surface.

*

* Rules:

* - remote disabled → null.

* - explicit publicHost (trimmed, outer [] stripped): IP literal → port is

*   publicPort || remote.port; domain → port is publicPort || scheme default

*   (https 443 / http 80). Scheme = remote.scheme.

* - no publicHost → auto IPv6 direct: first global IPv6 address with scheme

*   forced to "http" (an IP literal has no certificate) and port

*   publicPort || remote.port; no global IPv6 → null.

*/
function remotePairingPayload(code, config, ipv6Addrs = globalIpv6Addresses()) {
	const r = config.remote;
	if (!r || !r.enabled) return null;
	let publicHost = (r.publicHost ?? "").trim();
	publicHost = publicHost.replace(/^\[/, "").replace(/\]$/, "").trim();
	if (publicHost) {
		const scheme = r.scheme === "http" ? "http" : "https";
		const port$1 = r.publicPort > 0 ? r.publicPort : isIP(publicHost) !== 0 ? r.port : scheme === "https" ? 443 : 80;
		return `lensmate://pair?v=2&scheme=${scheme}&host=${encodeURIComponent(publicHost)}&port=${port$1}&code=${code}`;
	}
	const auto = (ipv6Addrs ?? []).map((a) => String(a ?? "").trim().replace(/^\[/, "").replace(/\]$/, "")).find((a) => a.length > 0);
	if (!auto) return null;
	const port = r.publicPort > 0 ? r.publicPort : r.port;
	return `lensmate://pair?v=2&scheme=http&host=${encodeURIComponent(auto)}&port=${port}&code=${code}`;
}
/**

* Pure pairing payload builder. `host` follows the exact historical rule:

* explicit override, else the highest-ranked LAN address, else loopback.

*/
function pairingPayload(addrs, port, code, originOverride) {
	const host = originOverride ?? addrs[0]?.ip ?? "127.0.0.1";
	const urls = (addrs.length > 0 ? addrs : [{ ip: "127.0.0.1" }]).map((a) => `http://${a.ip}:${port}`);
	const payload = `lensmate://pair?v=1&host=${encodeURIComponent(host)}&port=${port}&code=${code}`;
	return {
		payload,
		urls,
		host
	};
}
/** Build the full pairing payload + rendered QR (data URL for browsers, ASCII for terminals). */
async function buildPairingQr(code, expiresAt, config, originOverride) {
	const addrs = lanAddresses();
	const port = config.server.port;
	const { payload, urls } = pairingPayload(addrs, port, code, originOverride);
	const [pngDataUrl, ascii] = await Promise.all([QRCode.toDataURL(payload, {
		errorCorrectionLevel: "M",
		margin: 2,
		width: 320
	}), QRCode.toString(payload, {
		type: "terminal",
		small: true
	})]);
	const remotePayload = remotePairingPayload(code, config);
	let remotePngDataUrl = null;
	let remoteAscii = null;
	if (remotePayload) [remotePngDataUrl, remoteAscii] = await Promise.all([QRCode.toDataURL(remotePayload, {
		errorCorrectionLevel: "M",
		margin: 2,
		width: 320
	}), QRCode.toString(remotePayload, {
		type: "terminal",
		small: true
	})]);
	const virtualHost = pickVirtualAddresses(void 0, config.pairing.extraHosts)[0] ?? null;
	const virtualPayload = virtualHost ? virtualPairingPayload(code, virtualHost, port) : null;
	let virtualPngDataUrl = null;
	let virtualAscii = null;
	if (virtualPayload) [virtualPngDataUrl, virtualAscii] = await Promise.all([QRCode.toDataURL(virtualPayload, {
		errorCorrectionLevel: "M",
		margin: 2,
		width: 320
	}), QRCode.toString(virtualPayload, {
		type: "terminal",
		small: true
	})]);
	return {
		code,
		expiresAt,
		payload,
		urls,
		pngDataUrl,
		ascii,
		remotePayload,
		remotePngDataUrl,
		remoteAscii,
		virtualPayload,
		virtualPngDataUrl,
		virtualAscii,
		virtualHost
	};
}

//#endregion
//#region src/server/p2p-guard.ts
/** A successful snapshot older than this is no longer trusted. */
const SNAPSHOT_STALE_MS = 3e4;
/** Poll delay after a failed refresh (avoids hammering a missing CLI). */
const FAILURE_BACKOFF_MS = 15e3;
/** CLI exec timeout (bounded so a wedged process cannot stall shutdown). */
const CLI_TIMEOUT_MS = 2500;
/**
* Normalize a peer/source IP: trim, strip outer [], strip a %zone suffix and
* unwrap an IPv4-mapped IPv6 prefix (::ffff:a.b.c.d → a.b.c.d).
*/
function normalizeSourceIp(raw) {
	let s = String(raw ?? "").trim();
	if (s.startsWith("[")) {
		const end = s.indexOf("]");
		s = end > 0 ? s.slice(1, end) : s.slice(1);
	}
	const zone = s.indexOf("%");
	if (zone >= 0) s = s.slice(0, zone);
	if (/^::ffff:/i.test(s)) s = s.slice(7);
	return s.trim().toLowerCase();
}
/**
* Parse `easytier-cli -p <rpcPortal> -o json peer` output into ip → cost.
* Supports both the single-instance JSON array ([{ipv4,cost,...}]) and the
* multi-instance shape ([{instance_id,instance_name,result:[...]}]).
* Falls back to fixed-width / whitespace table parsing when the output is not
* JSON. Returns null when nothing usable could be parsed.
*/
function parsePeerCosts(raw) {
	const text = String(raw ?? "").trim();
	if (!text) return null;
	let parsed;
	let jsonOk = true;
	try {
		parsed = JSON.parse(text);
	} catch {
		jsonOk = false;
	}
	if (jsonOk) return parseJsonPeers(parsed);
	return parseTablePeers(text);
}
function parseJsonPeers(parsed) {
	const peers = [];
	const collect = (item, allowInstance) => {
		if (!item || typeof item !== "object" || Array.isArray(item)) return false;
		const obj = item;
		if (allowInstance && Array.isArray(obj.result)) {
			for (const sub of obj.result) collect(sub, false);
			return true;
		}
		if (typeof obj.ipv4 === "string") {
			peers.push(obj);
			return true;
		}
		return false;
	};
	if (Array.isArray(parsed)) {
		if (parsed.length === 0) return new Map();
		let recognized = false;
		for (const item of parsed) recognized = collect(item, true) || recognized;
		if (!recognized) return null;
	} else if (parsed && typeof parsed === "object") {
		const obj = parsed;
		if (!collect(obj, true)) return null;
	} else return null;
	const map = new Map();
	for (const peer of peers) {
		const ip = normalizeSourceIp(String(peer.ipv4 ?? ""));
		if (!ip) continue;
		const cost = peer.cost === void 0 || peer.cost === null ? "" : String(peer.cost);
		map.set(ip, cost);
	}
	return map;
}
/**
* Best-effort fallback for the human table output of `easytier-cli peer`:
* locate a header row containing both `ipv4` and `cost`, then slice each
* subsequent row by the header column offsets. Returns null when no row could
* be parsed.
*/
function parseTablePeers(text) {
	const lines = text.split(/\r?\n/);
	const map = new Map();
	let headerCols = null;
	for (const line of lines) {
		const tokens = [];
		const re = /\S+/g;
		let m;
		while ((m = re.exec(line)) !== null) tokens.push({
			value: m[0],
			start: m.index,
			end: m.index + m[0].length
		});
		if (!headerCols) {
			const ipIdx = tokens.findIndex((t) => t.value.toLowerCase() === "ipv4");
			const costIdx = tokens.findIndex((t) => t.value.toLowerCase() === "cost");
			if (ipIdx >= 0 && costIdx >= 0) {
				const span = (idx) => ({
					start: tokens[idx].start,
					end: idx + 1 < tokens.length ? tokens[idx + 1].start : Number.POSITIVE_INFINITY
				});
				headerCols = {
					ip: span(ipIdx),
					cost: span(costIdx)
				};
			}
			continue;
		}
		if (line.trim() === "") continue;
		const ipSlice = line.slice(headerCols.ip.start, Number.isFinite(headerCols.ip.end) ? headerCols.ip.end : void 0).trim();
		const costSlice = line.slice(headerCols.cost.start, Number.isFinite(headerCols.cost.end) ? headerCols.cost.end : void 0).trim();
		if (!ipSlice || isIP(normalizeSourceIp(ipSlice)) === 0) continue;
		if (!costSlice) continue;
		map.set(normalizeSourceIp(ipSlice), costSlice);
	}
	return map.size > 0 ? map : null;
}
function isDirectCost(cost) {
	const c = cost.trim().toLowerCase();
	return c === "p2p" || c === "local";
}
function relayIpsOf(peers) {
	const out = [];
	for (const [ip, cost] of peers) if (!isDirectCost(cost)) out.push(ip);
	return out.sort();
}
function defaultRunCli(cfg) {
	const invoke = (file) => new Promise((resolve$1, reject) => {
		execFile(file, [
			"-p",
			cfg.rpcPortal,
			"-o",
			"json",
			"peer"
		], {
			timeout: CLI_TIMEOUT_MS,
			windowsHide: true,
			maxBuffer: 2 * 1024 * 1024,
			encoding: "utf8"
		}, (err, stdout) => {
			if (err) reject(err);
			else resolve$1(String(stdout ?? ""));
		});
	});
	return async () => {
		try {
			return await invoke(cfg.cliPath);
		} catch (err) {
			const code = err?.code;
			if (code === "ENOENT" && process.platform === "win32") return await invoke(`${cfg.cliPath}.exe`);
			throw err;
		}
	};
}
var P2pGuard = class {
	/** Called after every successful refresh (http.ts sweeps live p2pOnly sockets). */
	onTick;
	cfg;
	log;
	runCli;
	peers = null;
	lastSuccessAt = 0;
	lastCheckedAt = 0;
	error;
	timer = null;
	stopped = false;
	started = false;
	inFlight = false;
	/** Last logged state, so steady-state polling stays silent. */
	lastOk = null;
	lastRelayKey = null;
	constructor(cfg, log, deps) {
		this.cfg = cfg;
		this.log = log;
		this.runCli = deps?.runCli ?? defaultRunCli(cfg);
	}
	/** Immediately refresh once (bounded), then start polling. Never throws. */
	async start() {
		if (!this.cfg.enabled || this.started) return;
		this.started = true;
		await this.refreshOnce();
		if (this.stopped) return;
		this.schedule(this.lastOk === true ? this.cfg.intervalMs : FAILURE_BACKOFF_MS);
	}
	stop() {
		this.stopped = true;
		if (this.timer) {
			clearTimeout(this.timer);
			this.timer = null;
		}
	}
	evaluate(sourceIp) {
		if (!this.cfg.enabled) return "allow";
		if (!this.available()) return "unknown";
		const ip = normalizeSourceIp(sourceIp);
		if (!ip) return "allow";
		const cost = this.peers?.get(ip);
		if (cost === void 0) return "allow";
		return isDirectCost(cost) ? "allow" : "relay";
	}
	status() {
		const available = this.available();
		const status = {
			enabled: this.cfg.enabled,
			available,
			checkedAt: this.lastCheckedAt,
			relayIps: available && this.peers ? relayIpsOf(this.peers) : []
		};
		if (this.error) status.error = this.error;
		return status;
	}
	available(now = Date.now()) {
		return this.cfg.enabled && this.peers !== null && this.lastSuccessAt > 0 && now - this.lastSuccessAt <= SNAPSHOT_STALE_MS;
	}
	schedule(delayMs) {
		if (this.stopped) return;
		if (this.timer) clearTimeout(this.timer);
		this.timer = setTimeout(() => {
			this.timer = null;
			this.tick();
		}, delayMs);
		this.timer.unref?.();
	}
	async tick() {
		if (this.stopped) return;
		await this.refreshOnce();
		if (this.stopped) return;
		this.schedule(this.lastOk === true ? this.cfg.intervalMs : FAILURE_BACKOFF_MS);
	}
	async refreshOnce() {
		if (this.stopped || this.inFlight) return;
		this.inFlight = true;
		try {
			const raw = await this.runCli();
			const map = parsePeerCosts(raw);
			if (!map) throw new Error("无法解析 easytier-cli peer 输出");
			const now = Date.now();
			this.peers = map;
			this.lastSuccessAt = now;
			this.lastCheckedAt = now;
			this.error = void 0;
			if (this.lastOk !== true) this.log("info", `p2p guard: easytier peer 表已获取(${map.size} 个节点)`);
			this.lastOk = true;
			const relayKey = relayIpsOf(map).join(",");
			if (this.lastRelayKey !== relayKey) {
				const relays = relayIpsOf(map);
				if (relays.length > 0) this.log("warn", `p2p guard: 检测到经中转的节点: ${relays.join(", ")}`);
				else if (this.lastRelayKey !== null) this.log("info", "p2p guard: 所有节点均已直连(p2p)");
				this.lastRelayKey = relayKey;
			}
			try {
				this.onTick?.();
			} catch {}
		} catch (err) {
			const message = err instanceof Error ? err.message : String(err);
			const now = Date.now();
			this.lastCheckedAt = now;
			this.error = message;
			if (this.peers && now - this.lastSuccessAt > SNAPSHOT_STALE_MS) this.peers = null;
			if (this.lastOk !== false) this.log("warn", `p2p guard: 刷新 easytier peer 表失败: ${message}`);
			this.lastOk = false;
		} finally {
			this.inFlight = false;
		}
	}
};

//#endregion
//#region src/server/static-view.ts
/**

* The standalone fallback viewfinder page, served at /view.html (loopback only).

* Same protocol as the future Web UI overlay: WS /ws/view frames + capture control.

* Picture-in-Picture turns it into a true always-on-top mini window.

*/
const VIEW_HTML = `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>PhoneLens 直连取景</title>
<style>
  :root { color-scheme: dark; }
  * { box-sizing: border-box; }
  body { margin: 0; font: 13px/1.5 system-ui, "Segoe UI", "Microsoft YaHei", sans-serif;
         background: #101418; color: #dfe7ee; display: flex; flex-direction: column; height: 100vh; }
  header { display: flex; align-items: center; gap: 8px; padding: 8px 12px; background: #171d24; border-bottom: 1px solid #232c36; }
  header h1 { font-size: 13px; margin: 0; font-weight: 600; }
  #dot { width: 9px; height: 9px; border-radius: 50%; background: #e5484d; transition: background .2s; }
  #dot.on { background: #46a758; }
  #fps { margin-left: auto; color: #7d8da0; font-variant-numeric: tabular-nums; }
  main { flex: 1; display: flex; min-height: 0; }
  #stage { flex: 1; display: flex; align-items: center; justify-content: center; background: #0b0e11; position: relative; min-width: 0; }
  canvas { max-width: 100%; max-height: 100%; object-fit: contain; background: #000; }
  #hint { position: absolute; color: #7d8da0; }
  aside { width: 240px; border-left: 1px solid #232c36; padding: 12px; overflow: auto; }
  aside h2 { font-size: 12px; margin: 0 0 8px; color: #9fb0c3; text-transform: uppercase; letter-spacing: .08em; }
  #qrimg { width: 100%; image-rendering: pixelated; background: #fff; padding: 8px; border-radius: 8px; }
  .qr-tabs { display: flex; gap: 4px; margin: 0 0 8px; }
  .qr-tab { flex: 1; padding: 5px 4px; font-size: 12px; border-radius: 8px; background: #1f2937; border: 1px solid #2f3b48; color: #9fb0c3; cursor: pointer; }
  .qr-tab.active { background: #2a5d8f; border-color: #3b7cb5; color: #fff; font-weight: 600; }
  .row { display: flex; gap: 6px; align-items: center; margin: 6px 0; }
  .row code { background: #1d242d; padding: 2px 8px; border-radius: 6px; letter-spacing: .12em; font-size: 15px; }
  .row a { color: #3b7cb5; text-decoration: none; }
  .row a:hover { text-decoration: underline; }
  button { background: #1f2937; border: 1px solid #2f3b48; color: #dfe7ee; padding: 6px 10px; border-radius: 8px; cursor: pointer; font-size: 12px; }
  button:hover { background: #28323e; }
  button:disabled { opacity: .45; cursor: default; }
  #shoot { padding: 10px; font-size: 14px; background: #2a5d8f; border-color: #3b7cb5; }
  #pip { display: none; }
  #log { margin-top: 10px; font-size: 12px; color: #8fa1b5; max-height: 160px; overflow: auto; }
  #log div { padding: 2px 0; border-bottom: 1px dashed #202832; }
  #log .ok { color: #58b368; } #log .err { color: #e5696e; }
</style>
</head>
<body>
<header>
  <div id="dot"></div><h1>PhoneLens 直连取景</h1>
  <span id="dev"></span>
  <span id="fps"></span><span id="age"></span>
</header>
<main>
  <div id="stage"><canvas width="854" height="480"></canvas><div id="hint">等待手机连接…</div></div>
  <aside>
    <h2>配对</h2>
    <div id="qrtabs" class="qr-tabs" style="display:none">
      <button id="qr-tab-lan" class="qr-tab active">局域网</button>
      <button id="qr-tab-vpn" class="qr-tab">虚拟网</button>
      <button id="qr-tab-remote" class="qr-tab">远程</button>
    </div>
    <img id="qrimg" alt="配对二维码">
    <div class="row"><code id="paircode"></code><button id="refresh">刷新</button></div>
    <div class="row" id="urls"></div>
    <div class="row"><span id="qhint" style="color:#7d8da0;font-size:11px"></span></div>
    <div class="row"><a href="https://github.com/yxqfg/phone-lens/releases/latest/download/app-release.apk" target="_blank" rel="noopener">📱 手机还没装 App？点此下载（Android APK）</a></div>
    <h2 style="margin-top:14px">快门</h2>
    <div class="row">
      <button id="shoot" disabled>◉ 拍照</button>
      <button id="pip">置顶小窗</button>
    </div>
    <div id="log"></div>
  </aside>
</main>
<video id="pipvid" muted playsinline style="display:none"></video>
<script>
'use strict';
const $ = (id) => document.getElementById(id);
const canvas = $('stage').querySelector('canvas');
const ctx2d = canvas.getContext('2d');
const logEl = $('log');
let lastFrameAt = 0, frames = 0, fpsTimer = 0, pendingShot = null;
let streamRotation = 0;
// The newest transient-error log entry (capture declined / no camera / timeout).
// These describe a MOMENTARY condition — the moment the world recovers (stream
// back on, phone back online, photo actually landing) the stale complaint must
// go, instead of sitting in the log forever like a permanent failure.
let lastTransientErr = null;
function clearTransientErr() {
  if (lastTransientErr && lastTransientErr.isConnected) lastTransientErr.remove();
  lastTransientErr = null;
}
const TRANSIENT_ERR_CODES = new Set(['CAPTURE_DECLINED', 'NO_CAMERA', 'CAPTURE_TIMEOUT']);

function log(msg, cls) {
  const d = document.createElement('div');
  if (cls) d.className = cls;
  d.textContent = new Date().toLocaleTimeString() + ' ' + msg;
  logEl.prepend(d);
  while (logEl.childElementCount > 50) logEl.lastChild.remove();
}

// QR lifecycle mirrors the main client (client.js refreshQr + its effect):
// fetch on open, refresh right after the one-time code expires (+800ms grace),
// and a 30s drift/sleep safety net. These timers only ever READ /qr.json —
// no write endpoint is ever called automatically (AGENTS.md #22).
let qrExpireTimer = null;
let qrData = null;
let qrTab = 'lan';
const QR_TABS = ['lan', 'vpn', 'remote'];
function qrTabAvailable(j, t) {
  if (!j) return false;
  if (t === 'lan') return !!j.pngDataUrl;
  if (t === 'vpn') return !!j.virtualPngDataUrl;
  if (t === 'remote') return !!j.remotePngDataUrl;
  return false;
}
// 1.3.7: 只占一块二维码位；多个码（局域网/虚拟网/远程）用顶部切换条切换，
// 切换条只在可用码 >1 时显示、高度紧凑（不挤占取景/侧栏空间）。
function renderQr() {
  const j = qrData;
  if (!j) return;
  const avail = QR_TABS.filter((t) => qrTabAvailable(j, t));
  if (!avail.includes(qrTab)) qrTab = avail[0] || 'lan';
  $('qrtabs').style.display = avail.length > 1 ? 'flex' : 'none';
  for (const t of QR_TABS) {
    const b = $('qr-tab-' + t);
    if (!b) continue;
    b.style.display = avail.includes(t) ? '' : 'none';
    b.className = 'qr-tab' + (qrTab === t ? ' active' : '');
  }
  $('paircode').textContent = j.code || '';
  let src = '', hint = '', urls = [];
  if (qrTab === 'vpn') {
    src = j.virtualPngDataUrl || '';
    let vhost = j.virtualHost || '';
    if (!vhost && j.virtualPayload) {
      try { vhost = new URLSearchParams(String(j.virtualPayload).split('?')[1] || '').get('host') || ''; } catch (e) {}
    }
    hint = '虚拟网地址: ' + (vhost || '见二维码') + '（手机接入同一虚拟网(EasyTier 等)后扫码即可，按局域网处理）';
    if (vhost) urls = ['http://' + vhost + ':' + (location.port || '8791')];
  } else if (qrTab === 'remote') {
    src = j.remotePngDataUrl || '';
    let rurl = '';
    if (j.remotePayload) {
      try {
        const p = new URLSearchParams(String(j.remotePayload).split('?')[1] || '');
        const rhost = p.get('host') || '';
        const rscheme = p.get('scheme') || 'https';
        const rport = p.get('port') || '';
        if (rhost) rurl = rscheme + '://' + (rhost.indexOf(':') >= 0 ? '[' + rhost + ']' : rhost) + ':' + rport;
      } catch (e) {}
    }
    hint = '远程地址: ' + (rurl || '见二维码') + '（需在 App 开启「远程连接(实验)」后扫码）';
  } else {
    src = j.pngDataUrl || '';
    urls = j.urls || [];
  }
  $('qrimg').src = src;
  $('qhint').textContent = hint;
  $('qhint').parentElement.style.display = hint ? 'flex' : 'none';
  // R8-04: build the link rows via textContent — the innerHTML join let a
  // crafted url string inject markup into this page
  const urlsBox = $('urls');
  urlsBox.textContent = '';
  for (const u of urls) {
    const s = document.createElement('span');
    s.style.color = '#7d8da0';
    s.textContent = String(u);
    urlsBox.appendChild(s);
    urlsBox.appendChild(document.createElement('br'));
  }
}
for (const t of QR_TABS) {
  const b = $('qr-tab-' + t);
  if (b) b.addEventListener('click', () => { qrTab = t; renderQr(); });
}
async function refreshQr() {
  try {
    const r = await fetch('/qr.json');
    const j = await r.json();
    qrData = j;
    renderQr();
    // R8-03: rotate before the code dies — one-time codes burn after their
    // TTL, so a page left open used to show a dead QR forever
    if (typeof j.expiresAt === 'number' && j.expiresAt > 0) {
      if (qrExpireTimer) clearTimeout(qrExpireTimer);
      qrExpireTimer = setTimeout(() => { void refreshQr(); }, Math.max(j.expiresAt - Date.now(), 0) + 800);
    }
  } catch (e) { log('二维码加载失败: ' + e.message, 'err'); }
}
// drift/sleep safety net (same 30s cadence as the main client's effect)
setInterval(() => { void refreshQr(); }, 30_000);
$('refresh').onclick = () => { wsSend({ type: 'refresh_pairing' }); setTimeout(refreshQr, 150); };

function drawFrame(buf) {
  const blob = new Blob([buf], { type: 'image/jpeg' });
  const url = URL.createObjectURL(blob);
  const img = new Image();
  img.onload = () => {
    const r = ((streamRotation % 360) + 360) % 360;
    const swap = r === 90 || r === 270;
    const w = swap ? img.height : img.width;
    const h = swap ? img.width : img.height;
    if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
    ctx2d.save();
    ctx2d.translate(w / 2, h / 2);
    ctx2d.rotate(r * Math.PI / 180);
    ctx2d.drawImage(img, -img.width / 2, -img.height / 2);
    ctx2d.restore();
    URL.revokeObjectURL(url);
    $('hint').style.display = 'none';
    frames++;
    const now = performance.now();
    if (now - fpsTimer >= 1000) { $('fps').textContent = (frames * 1000 / (now - fpsTimer)).toFixed(1) + ' fps'; frames = 0; fpsTimer = now; }
    lastFrameAt = now;
  };
  // truncated/corrupt JPEG: onload never fires and the blob URL leaks —
  // revoke on error too (same fix the main client already has)
  img.onerror = () => URL.revokeObjectURL(url);
  img.src = url;
}

let ws = null;
function connect() {
  const proto = location.protocol === 'https:' ? 'wss' : 'ws';
  ws = new WebSocket(proto + '://' + location.host + '/ws/view');
  ws.binaryType = 'arraybuffer';
  ws.onopen = () => { log('已连接'); refreshQr(); };
  ws.onclose = () => { $('dot').className = ''; setTimeout(connect, 1500); };
  ws.onerror = () => {};
  ws.onmessage = (ev) => {
    if (ev.data instanceof ArrayBuffer) { drawFrame(ev.data); return; }
    // R8-04: a malformed text frame must not kill this handler with an
    // uncaught throw (same guard as the main client's onmessage)
    let m;
    try {
      m = JSON.parse(ev.data);
    } catch { return; }
    switch (m.type) {
      case 'meta':
        $('dot').className = m.camera.connected ? 'on' : '';
        $('dev').textContent = m.camera.name || (m.camera.connected ? '已连接' : '未连接');
        $('shoot').disabled = !m.camera.connected;
        if (m.camera.rotation !== undefined) streamRotation = m.camera.rotation;
        $('hint').style.display = m.camera.connected ? 'none' : '';
        if (m.camera.connected) clearTransientErr();
        break;
      case 'frame_meta':
        if (m.rotation !== undefined) streamRotation = m.rotation;
        break;
      case 'paired':
        // pairing consumed the one-time code: rotate the QR now, don't wait
        // for the uplink (this page keys off nothing else to trigger it)
        log('设备已配对' + (m.name ? ': ' + m.name : '') + ',二维码已更换', 'ok');
        void refreshQr();
        break;
      case 'network_changed':
        // 需求3: the host's LAN address changed — a read-only re-fetch, NOT a
        // pairing-code rotation (the code stays valid; only its host moves)
        log('网络地址已变化,正在更新二维码…');
        void refreshQr();
        break;
      case 'capture_pending':
        pendingShot = m.captureId;
        log('快门已触发' + (m.note ? '(' + m.note + ')' : '') + '…');
        break;
      // modern-protocol branches (this page previously only knew the retired
      // messages, so photos succeeded silently and preview-off was invisible)
      case 'pending_image':
        if (pendingShot) { pendingShot = null; log('照片已入库,已放入输入框' + (m.name ? ': ' + m.name : ''), 'ok'); }
        else log('照片已入库,已放入输入框' + (m.name ? ': ' + m.name : ''), 'ok');
        clearTransientErr();
        break;
      case 'upload_saved':
        if (pendingShot) pendingShot = null;
        log('已保存至 ' + (m.dir || '指定文件夹') + (m.name ? ' · ' + m.name : ''), 'ok');
        clearTransientErr();
        break;
      case 'preview_state':
        if (!m.on && m.reason === 'offline') { $('dev').textContent = '连接已断开'; $('hint').textContent = '等待手机连接…'; $('hint').style.display = ''; }
        else if (!m.on) { $('dev').textContent = '预览已关闭'; $('hint').textContent = '手机端已停止预览'; $('hint').style.display = ''; }
        else if (m.on) clearTransientErr();
        break;
      case 'devices': {
        const active = (m.devices || []).find((d) => d.active);
        $('dot').className = active ? 'on' : '';
        $('dev').textContent = active ? (active.name || '已连接') : '未连接';
        $('shoot').disabled = !active;
        $('hint').style.display = active ? 'none' : '';
        $('hint').textContent = '等待手机连接…';
        if (active) clearTransientErr();
        break;
      }
      case 'error': {
        // hub broadcasts carry a human-readable Chinese message now — show it
        // alone; the wire code is only a fallback for unknown/legacy types
        log(m.message || ('错误 ' + m.code), 'err');
        if (TRANSIENT_ERR_CODES.has(m.code)) lastTransientErr = logEl.firstElementChild;
        break;
      }
    }
  };
}
function wsSend(obj) { if (ws && ws.readyState === 1) ws.send(JSON.stringify(obj)); }

$('shoot').onclick = () => wsSend({ type: 'capture', note: '' });

// PiP: mirror the canvas into a video stream, then request Picture-in-Picture.
$('pip').onclick = async () => {
  try {
    const stream = canvas.captureStream(10);
    const v = $('pipvid');
    // stop the PREVIOUS stream's tracks before replacing srcObject — each
    // unchecked re-request used to leak one live MediaStream per click
    const old = v.srcObject;
    if (old instanceof MediaStream) old.getTracks().forEach((t) => t.stop());
    v.srcObject = stream;
    await v.play();
    await v.requestPictureInPicture();
  } catch (e) { log('画中画失败: ' + e.message, 'err'); }
};

setInterval(() => {
  if (document.pictureInPictureElement) return;
  if (performance.now() - lastFrameAt > 4000 && lastFrameAt > 0) $('hint').style.display = '';
  $('age').textContent = lastFrameAt > 0 ? ' · ' + ((performance.now() - lastFrameAt) / 1000).toFixed(1) + 's前' : '';
}, 1000);
if (document.pictureInPictureEnabled) $('pip').style.display = '';

connect();
</script>
</body>
</html>
`;

//#endregion
//#region src/server/auth.ts
/** Sliding-window rate limiter (in-memory; resets with the process). */
var RateLimiter = class {
	hits = new Map();
	constructor(windowMs, max) {
		this.windowMs = windowMs;
		this.max = max;
	}
	/** Record one hit and report whether the key is still within budget. */
	allow(key) {
		const now = Date.now();
		const cutoff = now - this.windowMs;
		const list = (this.hits.get(key) ?? []).filter((t) => t > cutoff);
		if (list.length === 0) this.hits.delete(key);
		if (list.length >= this.max) {
			this.hits.set(key, list);
			return false;
		}
		list.push(now);
		this.hits.set(key, list);
		return true;
	}
};
const LOOPBACK = new Set([
	"127.0.0.1",
	"::1",
	"::ffff:127.0.0.1"
]);
/** Whether the connection originates from this machine (loopback). */
function isLoopback(req) {
	const addr = req.socket.remoteAddress ?? "";
	return LOOPBACK.has(addr);
}
/**

* DNS-rebinding shield: a hostile page's domain re-binds to 127.0.0.1, so the

* connection LOOKS loopback and sails past isLoopback — but its Host header

* still carries the attacker's DOMAIN, never an address this server is dialed

* by. Every legitimate client (phone App, dsh web UI, desktop shell) connects

* to an address paired/typed as an IP literal or localhost, so anything else

* is refused. HTTP/1.0-style requests without a Host header fail the same way.

*/
function isAllowedHost(req) {
	const host = req.headers.host;
	if (typeof host !== "string" || host === "") return false;
	const hostname = host.startsWith("[") ? host.slice(1, host.indexOf("]")) : host.split(":")[0];
	return hostname.toLowerCase() === "localhost" || isIP(hostname) !== 0;
}
/**

* Same DNS-rebinding shield as isAllowedHost, plus an explicit domain

* allowlist (1.3.7 remote surface). The base rule is unchanged: IP literals

* and localhost still pass. Otherwise the Host header's hostname (port /

* brackets stripped, lowercased) must be present in `extraHosts` (each entry

* trimmed + lowercased). The LAN surface passes an empty list, so its

* behaviour is exactly isAllowedHost.

*/
function isAllowedHostWith(req, extraHosts) {
	if (isAllowedHost(req)) return true;
	const host = req.headers.host;
	if (typeof host !== "string" || host === "") return false;
	const hostname = (host.startsWith("[") ? host.slice(1, host.indexOf("]")) : host.split(":")[0] ?? "").toLowerCase();
	if (!hostname) return false;
	for (const extra of extraHosts) {
		const normalized = extra.trim().toLowerCase();
		if (normalized && normalized === hostname) return true;
	}
	return false;
}
/**

* Origin gate for the loopback token-free endpoints (R5-01: the DNS-rebinding

* Host shield above cannot see a hostile page that dials 127.0.0.1 directly —

* its Host header IS loopback — but every BROWSER request carries an Origin

* header naming the page it came from). When an Origin header is present:

*   - `dsh-app:` (the desktop shell's privileged scheme) passes — same

*     privilege class corsFor already echoes for;

*   - otherwise its host must be loopback (localhost / 127.0.0.1 / ::1), i.e.

*     the dsh Web UI page on another local port. Any other origin = a foreign

*     page reading pairing codes or pairing itself → refused.

* No Origin header = a non-browser client (the phone App, curl, the desktop

* HTTP probes) — allowed, unchanged from today.

*/
function isLoopbackOrigin(req) {
	const origin = req.headers.origin;
	if (typeof origin !== "string" || origin === "") return true;
	try {
		const u = new URL(origin);
		if (u.protocol === "dsh-app:") return true;
		if (u.protocol !== "http:" && u.protocol !== "https:") return false;
		const host = u.hostname.replace(/^\[|\]$/g, "").toLowerCase();
		return host === "localhost" || host === "127.0.0.1" || host === "::1" || host === "::ffff:127.0.0.1";
	} catch {
		return false;
	}
}
/**

* CORS for the dsh Web UI page (served on another loopback port, or the

* desktop shell's `dsh-app://` origin) so it can fetch /qr.json and /status

* from this receiver. Only same-machine origins are echoed — a foreign page

* must not read the pairing code, and its cross-origin JSON POST fails the

* preflight we never answer. `dsh-app:` is a privileged scheme registered by

* the desktop shell; only the shell's own renderer can ever present it.

*/
function corsFor(req) {
	const origin = req.headers.origin;
	if (typeof origin !== "string" || origin === "") return {};
	try {
		const u = new URL(origin);
		const host = u.hostname.replace(/^\[|\]$/g, "");
		if (u.protocol === "http:" && LOOPBACK.has(host) || u.protocol === "dsh-app:") return {
			"access-control-allow-origin": origin,
			"access-control-allow-methods": "GET, POST, OPTIONS",
			"access-control-allow-headers": "content-type, x-lm-device, x-lm-token",
			"access-control-max-age": "600"
		};
	} catch {}
	return {};
}
/** Extract a stable client key for rate limiting. */
function clientKey(req) {
	return req.socket.remoteAddress ?? "unknown";
}
/**

* Rate-limit key for requests arriving through a trusted reverse proxy /

* tunnel (1.3.7, remote surface only, gated by `remote.trustProxy`):

* CF-Connecting-IP first, then the first X-Forwarded-For segment, else the

* socket peer address. Only call this when the proxy is actually trusted —

* clients can forge both headers otherwise.

*/
function clientKeyWithProxy(req) {
	const cf = req.headers["cf-connecting-ip"];
	const cfValue = (Array.isArray(cf) ? cf[0] : cf)?.trim();
	if (cfValue) return cfValue;
	const xff = req.headers["x-forwarded-for"];
	const xffValue = Array.isArray(xff) ? xff[0] : xff;
	const first = xffValue?.split(",")[0]?.trim();
	if (first) return first;
	return clientKey(req);
}
/** Read the device auth headers, if present. */
function deviceAuth(req) {
	const deviceId = req.headers["x-lm-device"];
	const token = req.headers["x-lm-token"];
	if (typeof deviceId !== "string" || typeof token !== "string" || !deviceId || !token) return null;
	return {
		deviceId,
		token
	};
}
/** Query-string parser (URLSearchParams handles plus-encoding for notes). */
function queryOf(req) {
	const url = new URL(req.url ?? "/", "http://phone-lens.local");
	return url.searchParams;
}

//#endregion
//#region src/server/network-watch.ts
/**
* LAN address watcher (需求3): the pairing QR embeds `lanAddresses()[0]`, so a
* Wi-Fi switch / DHCP lease change silently invalidates every already-open
* panel's QR. The server binds 0.0.0.0 (no rebind needed), so the host can
* simply notice the address set changed and tell the views to re-fetch.
*
* Design constraints:
* - The snapshot is a pure signature string — same addresses + port = same QR
*   content, so compare signatures, never interface names.
* - DHCP / APIPA flaps produce transient one-off changes; require the new
*   signature to be observed `confirmations` times in a row (default 2) before
*   firing. An A→B→A flap never fires (B is never seen twice).
* - Every callback is contained: a throwing snapshot/onChange must never kill
*   the host (setInterval callback throws are fatal).
*/
/** Stable signature of everything the pairing payload depends on. */
function networkSignature(addrs, port) {
	return `${port}|${addrs.map((a) => a.ip).join(",")}`;
}
/**
* Pure confirmation state machine (exported so tests need no real 5s clock).
*
* `candidate` defaults to null, which keeps the classic 4-argument form
* (`observe(prev, next, count, confirmations)`) working: any two consecutive
* differing readings fire. The watcher passes its own candidate so a B→D→D
* sequence confirms D, while B→D→A does not fire at all.
*/
function observe(prev, next, count, confirmations = 2, candidate = null) {
	const need = Math.max(1, Math.floor(confirmations));
	if (next === prev) return {
		prev,
		candidate: null,
		count: 0,
		fire: false
	};
	const continued = candidate === null || candidate === next;
	const confirmed = continued ? count + 1 : 1;
	if (confirmed >= need) return {
		prev: next,
		candidate: null,
		count: 0,
		fire: true
	};
	return {
		prev,
		candidate: next,
		count: confirmed,
		fire: false
	};
}
/**
* Start polling the network signature. The first snapshot only primes the
* baseline (never fires). Returns a disposer; the interval is unref'd so a
* linked dev host can still exit on its own.
*/
function startNetworkWatcher(opts) {
	const intervalMs = opts.intervalMs ?? 5e3;
	const confirmations = opts.confirmations ?? 2;
	let prev = "";
	let primed = false;
	try {
		prev = opts.snapshot();
		primed = true;
	} catch {}
	let candidate = null;
	let count = 0;
	let stopped = false;
	const tick = () => {
		if (stopped) return;
		let next;
		try {
			next = opts.snapshot();
		} catch {
			return;
		}
		if (!primed) {
			prev = next;
			primed = true;
			return;
		}
		const result = observe(prev, next, count, confirmations, candidate);
		prev = result.prev;
		candidate = result.candidate;
		count = result.count;
		if (result.fire) try {
			opts.onChange(result.prev);
		} catch {}
	};
	const timer = setInterval(tick, intervalMs);
	const unref = timer.unref;
	if (typeof unref === "function") unref.call(timer);
	return () => {
		stopped = true;
		clearInterval(timer);
	};
}

//#endregion
//#region src/server/http.ts
/** Process-lifetime marker: surfaces service rebuilds via /status. */
const SERVER_BOOT_AT = Date.now();
/** Boot the receiver: HTTP routes + two websocket endpoints. */
let ownVersion = null;
function hostVersion() {
	if (ownVersion) return ownVersion;
	try {
		ownVersion = String(JSON.parse(readFileSync(new URL("../package.json", import.meta.url), "utf8")).version ?? "0.0.0");
	} catch {
		ownVersion = "0.0.0";
	}
	return ownVersion;
}
async function startLensServer(deps) {
	const { config, pairing, devices, hub, targets, log } = deps;
	const pairLimiter = new RateLimiter(6e4, 10);
	const uploadReplays = new Map();
	const guard = new P2pGuard(config.p2pGuard, log);
	await guard.start();
	const p2pSockets = new Set();
	guard.onTick = () => {
		for (const s of [...p2pSockets]) if (guard.evaluate(s.ip) === "relay") {
			p2pSockets.delete(s);
			try {
				s.ws.close(4009, "relay-blocked");
			} catch {}
		}
	};
	const requestHandler = (remote) => (req, res) => {
		handle(deps, req, res, {
			pairLimiter,
			uploadReplays,
			remote,
			guard
		}).catch((error) => {
			log("error", `request failed: ${String(error)}`);
			if (!res.headersSent) sendJson(res, 500, { error: {
				code: ERROR_CODES.INTERNAL,
				message: String(error)
			} });
			else res.destroy();
		});
	};
	const server = createServer(requestHandler(false));
	const wss = new WebSocketServer({
		noServer: true,
		maxPayload: config.limits.previewFrameMaxBytes * 4
	});
	const workWss = new WebSocketServer({
		noServer: true,
		maxPayload: 16 * 1024 * 1024
	});
	const upgradeTo = (req, socket, head, remote) => {
		const url = new URL(req.url ?? "/", "http://phone-lens.local");
		const done = (status, message) => {
			socket.write(`HTTP/1.1 ${status} ${message}\r\nConnection: close\r\n\r\n`);
			socket.destroy();
		};
		const remoteAllow = remote ? [config.remote.publicHost, ...config.remote.hostAllowlist].filter(Boolean) : [];
		if (!isAllowedHostWith(req, remoteAllow)) return done(403, "Forbidden");
		const wantsP2pOnly = url.searchParams.get("p2pOnly") === "1";
		const remoteIp = req.socket.remoteAddress ?? "";
		const relayBlocked = wantsP2pOnly && guard.evaluate(remoteIp) === "relay";
		const trackP2p = (ws) => {
			if (!wantsP2pOnly) return;
			const entry = {
				ws,
				ip: remoteIp
			};
			p2pSockets.add(entry);
			ws.on("close", () => {
				p2pSockets.delete(entry);
			});
		};
		if (url.pathname === "/ws/camera") {
			const q = url.searchParams;
			const deviceId = q.get("deviceId") ?? "";
			const token = q.get("token") ?? "";
			const record = devices.authenticate(deviceId, token);
			if (!record) return done(401, "Unauthorized");
			wss.handleUpgrade(req, socket, head, (ws) => {
				if (relayBlocked) {
					try {
						ws.close(4009, "relay-blocked");
					} catch {}
					return;
				}
				hub.attachCamera(record.deviceId, ws, record.name);
				trackP2p(ws);
			});
			return;
		}
		if (url.pathname === "/ws/view") {
			if (remote || !isLoopback(req) || !isLoopbackOrigin(req)) return done(403, "Forbidden");
			wss.handleUpgrade(req, socket, head, (ws) => hub.attachView(ws, {
				onRefreshPairing: () => pairing.refresh(),
				onRenameDevice: (deviceId, name) => {
					const updated = devices.rename(deviceId, name);
					if (updated) hub.renameDevice(deviceId, updated.name);
				}
			}));
			return;
		}
		if (url.pathname === "/ws/work") {
			if (!isLoopbackOrigin(req)) return done(403, "Forbidden");
			const q = url.searchParams;
			const deviceId = q.get("deviceId") ?? "";
			const token = q.get("token") ?? "";
			const record = devices.authenticate(deviceId, token);
			const loopBack = !remote && isLoopback(req);
			if (!record && !loopBack) return done(401, "Unauthorized");
			workWss.handleUpgrade(req, socket, head, (ws) => {
				if (relayBlocked) {
					try {
						ws.close(4009, "relay-blocked");
					} catch {}
					return;
				}
				deps.workBridge.attachClient(ws, record ? {
					deviceId: record.deviceId,
					name: record.name
				} : void 0);
				trackP2p(ws);
			});
			return;
		}
		done(404, "Not Found");
	};
	server.on("upgrade", (req, socket, head) => upgradeTo(req, socket, head, false));
	const heartbeat = setInterval(() => {
		hub.pingAll();
		deps.workBridge.pingAll();
	}, 2e4);
	const preferredPort = config.server.port;
	const candidates = [preferredPort, ...new Set([
		...Array.from({ length: 9 }, (_, i) => preferredPort + 1 + i),
		8791,
		8792,
		8793,
		8794,
		8795,
		8796,
		8797,
		8798,
		8799,
		8800
	].filter((p) => p !== preferredPort))];
	let boundPort = null;
	try {
		for (const port of candidates) {
			const ok = await new Promise((resolve$1, reject) => {
				const onError = reject;
				server.once("error", onError);
				server.listen(port, config.server.host, () => {
					server.removeListener("error", onError);
					server.on("error", (e) => log("warn", `http server error: ${String(e)}`));
					resolve$1(true);
				});
			}).catch((error) => {
				if (error?.code === "EADDRINUSE") return false;
				throw error;
			});
			if (ok) {
				boundPort = port;
				break;
			}
		}
	} catch (error) {
		clearInterval(heartbeat);
		for (const client of wss.clients) client.terminate();
		await new Promise((resolve$1) => wss.close(() => resolve$1()));
		for (const client of workWss.clients) client.terminate();
		await new Promise((resolve$1) => workWss.close(() => resolve$1()));
		throw error;
	}
	if (boundPort === null) throw new Error(`无可用端口: ${preferredPort}、其 +1~+9 及 8791~8800 均被占用`);
	if (boundPort !== preferredPort) {
		config.server.port = boundPort;
		log("warn", `port ${preferredPort} busy, fell back to ${boundPort}`);
	}
	log("info", `phone-lens listening on ${config.server.host}:${config.server.port} (paired devices: ${devices.count()})`);
	let remoteServer = null;
	let remotePort = null;
	if (config.remote.enabled) {
		const rs = createServer(requestHandler(true));
		rs.on("upgrade", (req, socket, head) => upgradeTo(req, socket, head, true));
		try {
			await new Promise((resolve$1, reject) => {
				const onError = (e) => reject(e);
				rs.once("error", onError);
				rs.listen(config.remote.port, config.remote.host, () => {
					rs.removeListener("error", onError);
					rs.on("error", (e) => log("warn", `remote http server error: ${String(e)}`));
					resolve$1();
				});
			});
			remoteServer = rs;
			remotePort = config.remote.port;
			log("info", `phone-lens remote surface listening on ${config.remote.host}:${config.remote.port}`);
		} catch (error) {
			log("warn", `remote surface disabled — failed to listen on ${config.remote.host}:${config.remote.port}: ${String(error)}`);
			try {
				rs.close();
			} catch {}
		}
	}
	let stopNetworkWatcher = null;
	try {
		stopNetworkWatcher = startNetworkWatcher({
			snapshot: () => networkSignature(lanAddresses(), config.server.port),
			onChange: () => {
				try {
					const addrs = lanAddresses();
					const port = config.server.port;
					const urls = (addrs.length > 0 ? addrs : [{ ip: "127.0.0.1" }]).map((a) => `http://${a.ip}:${port}`);
					log("info", `network changed — pairing QR address is now ${addrs[0]?.ip ?? "127.0.0.1"}:${port}`);
					if ((hub.viewCount?.() ?? 0) > 0) hub.broadcastToViews({
						type: "network_changed",
						host: addrs[0]?.ip,
						port,
						urls
					});
				} catch (error) {
					log("warn", `network watcher callback failed: ${String(error)}`);
				}
			}
		});
	} catch (error) {
		log("warn", `network watcher unavailable: ${String(error)}`);
	}
	pruneUploads(deps.fallbackDir, config.limits.maxStoredUploads).catch((error) => log("warn", `upload pruning failed: ${String(error)}`));
	prunePending(deps.pendingDir, PENDING_TTL_MS).catch(() => {});
	resolveLatestGiteeApk().then((url) => {
		if (url) log("info", `APK download link resolved from Gitee API: ${url}`);
	});
	return {
		port: config.server.port,
		remotePort,
		dispose: async () => {
			clearInterval(heartbeat);
			guard.stop();
			guard.onTick = void 0;
			try {
				stopNetworkWatcher?.();
			} catch {}
			stopNetworkWatcher = null;
			hub.dispose();
			hub.detachAll();
			deps.workBridge.dispose();
			for (const client of workWss.clients) client.terminate();
			for (const client of wss.clients) client.terminate();
			await new Promise((resolve$1) => server.close(() => resolve$1()));
			const rs = remoteServer;
			if (rs) await new Promise((resolve$1) => rs.close(() => resolve$1()));
		}
	};
}
/** Composer-staged photos older than this get swept (best effort). */
const PENDING_TTL_MS = 24 * 60 * 6e4;
/**
* Cache an idempotent 200 receipt for a phone retry. The 400 cap must be a
* HARD cap: within the 10min TTL a retry storm can keep the map full of
* fresh entries, so once expired ones are gone we still evict oldest-first
* (Map iteration order = insertion order).
*/
function rememberReplay(ctx, deviceId, uploadId, body) {
	if (!uploadId) return;
	if (ctx.uploadReplays.size > 400) {
		for (const [k, v] of ctx.uploadReplays) if (v.expires <= Date.now()) ctx.uploadReplays.delete(k);
		while (ctx.uploadReplays.size >= 400) {
			const oldest = ctx.uploadReplays.keys().next().value;
			if (oldest === void 0) break;
			ctx.uploadReplays.delete(oldest);
		}
	}
	ctx.uploadReplays.set(`${deviceId}:${uploadId}`, {
		expires: Date.now() + 10 * 6e4,
		body
	});
}
/** Best-effort TTL sweep for composer-staged photos (see the staging site). */
async function prunePending(dir, ttlMs) {
	const cutoff = Date.now() - ttlMs;
	for (const entry of await readdir(dir).catch(() => [])) {
		const p = join(dir, entry);
		const st = await stat(p).catch(() => null);
		if (st?.isFile() && st.mtimeMs < cutoff) await rm(p, { force: true }).catch(() => {});
	}
}
async function handle(deps, req, res, ctx) {
	const { config, pairing, devices, hub, targets, log } = deps;
	const url = new URL(req.url ?? "/", "http://phone-lens.local");
	const path = url.pathname.replace(/\/+$/, "") || "/";
	const method = req.method ?? "GET";
	const remoteAllow = ctx.remote ? [config.remote.publicHost, ...config.remote.hostAllowlist].filter(Boolean) : [];
	const allowedHost = isAllowedHostWith(req, remoteAllow);
	const loop = allowedHost && !ctx.remote && isLoopback(req);
	const cors = corsFor(req);
	if (!allowedHost) return sendError(res, 403, ERROR_CODES.BAD_HOST, "unrecognized Host header");
	if (req.headers["x-lm-p2p-only"] === "1" && ctx.guard.evaluate(req.socket.remoteAddress ?? "") === "relay") return sendError(res, 503, ERROR_CODES.P2P_RELAY_BLOCKED, "当前连接经中继转发（非 P2P 直连），已按设置断开");
	if (method === "OPTIONS") {
		res.writeHead(204, cors);
		res.end();
		return;
	}
	if (method === "GET" && path === "/info") return sendJson(res, 200, {
		name: "PhoneLens 直连取景",
		...loop ? { version: hostVersion() } : {},
		requiresPairing: true,
		serverPort: config.server.port
	}, cors);
	if (method === "GET" && path === "/update-check") {
		if (!loop) return sendError(res, 403, ERROR_CODES.LOOPBACK_ONLY, "update check is loopback-only");
		return sendJson(res, 200, await checkHostUpdate(), cors);
	}
	const loopbackSurface = path === "/" || path === "/view.html" || path === "/qr.json" || path === "/qr.png" || path === "/app-qr.json";
	if (loopbackSurface && (!loop || !isLoopbackOrigin(req))) return sendError(res, 403, ERROR_CODES.LOOPBACK_ONLY, "preview surface is loopback-only");
	if (method === "GET" && (path === "/" || path === "/view.html")) {
		res.writeHead(200, {
			"content-type": "text/html; charset=utf-8",
			"cache-control": "no-store"
		});
		res.end(VIEW_HTML);
		return;
	}
	if (method === "GET" && path === "/qr.json") {
		const { code, expiresAt } = pairing.current();
		const qr = await buildPairingQr(code, expiresAt, config);
		return sendJson(res, 200, {
			code: qr.code,
			expiresAt: qr.expiresAt,
			payload: qr.payload,
			urls: qr.urls,
			pngDataUrl: qr.pngDataUrl,
			remotePayload: qr.remotePayload,
			remotePngDataUrl: qr.remotePngDataUrl,
			virtualPayload: qr.virtualPayload,
			virtualPngDataUrl: qr.virtualPngDataUrl,
			virtualHost: qr.virtualHost
		}, {
			...cors,
			"cache-control": "no-store"
		});
	}
	if (method === "GET" && path === "/qr.png") {
		const { code, expiresAt } = pairing.current();
		const qr = await buildPairingQr(code, expiresAt, config);
		const b64 = qr.pngDataUrl.slice(qr.pngDataUrl.indexOf(",") + 1);
		res.writeHead(200, {
			"content-type": "image/png",
			"cache-control": "no-store"
		});
		res.end(Buffer.from(b64, "base64"));
		return;
	}
	if (method === "GET" && path === "/app-qr.json") {
		await refreshAppApkLinks(config);
		const target = config.app.downloadUrl || config.app.giteeUrl;
		const pngDataUrl = await QRCode.toDataURL(target, {
			errorCorrectionLevel: "M",
			margin: 2,
			width: 320
		});
		return sendJson(res, 200, {
			url: target,
			gitee: config.app.giteeUrl,
			github: config.app.githubUrl,
			pngDataUrl
		}, {
			...cors,
			"cache-control": "no-store"
		});
	}
	if (method === "POST" && path === "/pair") {
		if (!isLoopbackOrigin(req)) return sendError(res, 403, ERROR_CODES.BAD_REQUEST, "cross-origin pairing refused");
		const body = await readJsonBody(req, 4096);
		const code = str(body?.code);
		const device = body?.device ?? {};
		const deviceId = str(device.id);
		const model = str(device.model) ?? "";
		if (!code || !deviceId) return sendError(res, 400, ERROR_CODES.BAD_REQUEST, "code and device.id are required");
		if (!/^[A-Za-z0-9_-]{8,64}$/.test(deviceId)) return sendError(res, 400, ERROR_CODES.BAD_REQUEST, "device.id must be 8-64 chars of [A-Za-z0-9_-]");
		const name = (str(device.name) ?? "unnamed device").slice(0, 60);
		const verdict = pairing.verify(code);
		if (!verdict.ok) {
			const limiterKey = ctx.remote && config.remote.trustProxy ? clientKeyWithProxy(req) : clientKey(req);
			if (!ctx.pairLimiter.allow(limiterKey)) return sendError(res, 429, ERROR_CODES.RATE_LIMITED, "too many pairing attempts");
			return sendError(res, 401, verdict.reason === "expired" ? ERROR_CODES.PAIR_CODE_EXPIRED : ERROR_CODES.PAIR_CODE_INVALID, `pairing code ${verdict.reason}`);
		}
		const token = mintDeviceToken();
		devices.upsert({
			deviceId,
			name,
			model,
			tokenHash: hashToken(token)
		});
		log("info", `paired device "${name}" (${deviceId.slice(0, 8)})`);
		hub.broadcastToViews({
			type: "paired",
			name
		});
		return sendJson(res, 200, {
			token,
			serverInfo: {
				preview: config.preview,
				limits: config.limits
			}
		});
	}
	const auth = loop ? { ok: true } : deviceAuth(req) && devices.authenticate(deviceAuth(req).deviceId, deviceAuth(req).token) ? { ok: true } : { ok: false };
	if (!auth.ok) return sendError(res, 401, ERROR_CODES.AUTH_REQUIRED, "pair this device first");
	if (method === "POST" && path === "/upload-video") {
		const q = queryOf(req);
		const rawUploadId = q.get("uploadId") ?? "";
		const uploadId = /^[\w-]{8,64}$/.test(rawUploadId) ? rawUploadId : null;
		const replayDeviceId = loop ? "@loopback" : deviceAuth(req)?.deviceId ?? "";
		const replayKey = uploadId ? `${replayDeviceId}:${uploadId}` : null;
		if (replayKey) {
			const hit = ctx.uploadReplays.get(replayKey);
			if (hit && hit.expires > Date.now()) {
				log("info", `idempotent replay for video upload ${uploadId.slice(0, 8)}`);
				return sendJson(res, 200, hit.body);
			}
			ctx.uploadReplays.delete(replayKey);
		}
		const mediaType = (req.headers["content-type"] ?? "").split(";")[0].trim();
		if (mediaType !== "video/mp4") return sendError(res, 415, ERROR_CODES.TYPE_NOT_ALLOWED, "allowed: video/mp4");
		const declared = Number(req.headers["content-length"] ?? "0");
		if (declared > config.limits.maxVideoUploadBytes) return sendError(res, 413, ERROR_CODES.TOO_LARGE, `> ${config.limits.maxVideoUploadBytes} bytes`);
		const { buf, truncated } = await readRawBody(req, config.limits.maxVideoUploadBytes);
		if (truncated) return sendError(res, 413, ERROR_CODES.TOO_LARGE, `> ${config.limits.maxVideoUploadBytes} bytes`);
		if (!isMp4(buf)) return sendError(res, 415, ERROR_CODES.BAD_MAGIC, "bytes are not an MP4 container");
		const rawName = (q.get("name") ?? `video_${new Date().toISOString().replace(/[:.]/g, "-")}.mp4`).slice(0, 120);
		const name = ensureMp4Name(sanitizeFileName(rawName));
		const dir = deps.appSettings.effectiveSaveDir();
		let fileName;
		let savedPath;
		try {
			const written = writeUniqueFile(dir, name, buf);
			fileName = written.fileName;
			savedPath = written.path;
		} catch (error) {
			log("warn", `video save failed: ${String(error)}`);
			return sendError(res, 500, ERROR_CODES.STORE_FAILED, String(error));
		}
		log("info", `video saved: ${savedPath} (${buf.byteLength}B)`);
		hub.broadcastToViews({
			type: "upload_saved",
			name: fileName,
			dir
		});
		const body = {
			ok: true,
			bytes: buf.byteLength,
			width: 0,
			height: 0,
			storage: "file",
			deliverReason: "saved-to-folder",
			name: fileName,
			dir
		};
		rememberReplay(ctx, replayDeviceId, uploadId, body);
		return sendJson(res, 200, body);
	}
	if (method === "POST" && path === "/upload") {
		const q = queryOf(req);
		const rawUploadId = q.get("uploadId") ?? "";
		const uploadId = /^[\w-]{8,64}$/.test(rawUploadId) ? rawUploadId : null;
		const replayDeviceId = loop ? "@loopback" : deviceAuth(req)?.deviceId ?? "";
		const replayKey = uploadId ? `${replayDeviceId}:${uploadId}` : null;
		if (replayKey) {
			const hit = ctx.uploadReplays.get(replayKey);
			if (hit && hit.expires > Date.now()) {
				log("info", `idempotent replay for upload ${uploadId.slice(0, 8)}`);
				return sendJson(res, 200, hit.body);
			}
			ctx.uploadReplays.delete(replayKey);
		}
		const mediaType = (req.headers["content-type"] ?? "").split(";")[0].trim();
		if (!config.limits.allowedTypes.includes(mediaType)) return sendError(res, 415, ERROR_CODES.TYPE_NOT_ALLOWED, `allowed: ${config.limits.allowedTypes.join(", ")}`);
		const declared = Number(req.headers["content-length"] ?? "0");
		if (declared > config.limits.maxUploadBytes) return sendError(res, 413, ERROR_CODES.TOO_LARGE, `> ${config.limits.maxUploadBytes} bytes`);
		const { buf, truncated } = await readRawBody(req, config.limits.maxUploadBytes);
		if (truncated) return sendError(res, 413, ERROR_CODES.TOO_LARGE, `> ${config.limits.maxUploadBytes} bytes`);
		if (!magicMatches(mediaType, buf)) return sendError(res, 415, ERROR_CODES.BAD_MAGIC, "bytes do not match the declared type");
		const captureId = q.get("captureId");
		const pending = captureId ? hub.peekCapture(captureId) : null;
		const abandoned = captureId ? hub.isAbandonedDirect(captureId) : false;
		const note = q.get("note") ?? pending?.note;
		const rawName = (q.get("name") ?? `shot_${new Date().toISOString().replace(/[:.]/g, "-")}.${mediaType === "image/png" ? "png" : "jpg"}`).slice(0, 120);
		const name = sanitizeFileName(rawName);
		let admitted;
		try {
			admitted = await admitImage({
				data: buf,
				mediaType,
				name
			}, deps.attachments(), deps.fallbackDir);
		} catch (error) {
			log("error", `admit failed: ${String(error)}`);
			return sendError(res, 500, ERROR_CODES.STORE_FAILED, String(error));
		}
		log("info", `stored ${name} (${buf.byteLength}B) → ${admitted.storage}:${admitted.ref.attachmentId}`);
		if (pending) hub.consumeCapture(captureId);
		await pruneUploads(deps.fallbackDir, config.limits.maxStoredUploads).catch((error) => log("warn", `upload pruning failed: ${String(error)}`));
		prunePending(deps.pendingDir, PENDING_TTL_MS).catch(() => {});
		if (abandoned) {
			log("warn", `dropping late direct-capture photo: ${name} (${admitted.ref.attachmentId})`);
			const droppedBody = {
				ok: true,
				attachmentId: admitted.ref.attachmentId,
				width: admitted.ref.width,
				height: admitted.ref.height,
				bytes: admitted.ref.bytes,
				storage: admitted.storage,
				deliverReason: "dropped-late-direct"
			};
			rememberReplay(ctx, replayDeviceId, uploadId, droppedBody);
			return sendJson(res, 200, droppedBody);
		}
		if (pending?.direct && pending.onImage) {
			pending.onImage(admitted);
			log("info", `direct-to-model photo: ${name} (${admitted.ref.attachmentId})`);
			const directBody = {
				ok: true,
				attachmentId: admitted.ref.attachmentId,
				width: admitted.ref.width,
				height: admitted.ref.height,
				bytes: admitted.ref.bytes,
				storage: admitted.storage,
				deliverReason: "delivered-to-model"
			};
			rememberReplay(ctx, replayDeviceId, uploadId, directBody);
			return sendJson(res, 200, directBody);
		}
		const st = deps.appSettings.get();
		const wantFolder = st.saveToFolder;
		const wantComposer = st.saveToComposer || !st.saveToComposer && !st.saveToFolder;
		let savedDir = null;
		if (wantFolder) {
			const dir = deps.appSettings.effectiveSaveDir();
			try {
				const written = writeUniqueFile(dir, name, buf);
				savedDir = dir;
				log("info", `folder-mode saved: ${written.path}`);
			} catch (error) {
				log("warn", `folder save failed (${String(error)}) — falling back to composer staging`);
			}
		}
		const staged = wantComposer || wantFolder && !savedDir;
		if (staged) {
			const pendingPath = resolveUnder(deps.pendingDir, pendingFileName(admitted.ref.attachmentId));
			try {
				if (!pendingPath) throw new Error("resolved path escapes the pending directory");
				mkdirSync(deps.pendingDir, { recursive: true });
				writeFileSync(pendingPath, buf);
				log("info", `staged for composer: ${pendingPath}`);
			} catch (error) {
				log("warn", `staging failed: ${String(error)}`);
			}
			hub.broadcastToViews({
				type: "pending_image",
				attachmentId: admitted.ref.attachmentId,
				name
			});
		} else if (savedDir) hub.broadcastToViews({
			type: "upload_saved",
			name,
			dir: savedDir
		});
		else hub.broadcastToViews({
			type: "upload_received",
			name
		});
		{
			let deliverReason;
			if (savedDir && wantComposer) deliverReason = "saved-and-staged";
			else if (savedDir) deliverReason = "saved-to-folder";
			else if (wantComposer) deliverReason = "staged-in-composer";
			else if (staged) deliverReason = "folder-failed-staged";
			else deliverReason = "received-only";
			const replayBody = {
				ok: true,
				attachmentId: admitted.ref.attachmentId,
				width: admitted.ref.width,
				height: admitted.ref.height,
				bytes: admitted.ref.bytes,
				storage: admitted.storage,
				deliverReason
			};
			rememberReplay(ctx, replayDeviceId, uploadId, replayBody);
			return sendJson(res, 200, replayBody);
		}
	}
	if (method === "GET" && path.startsWith("/pending/") && loop) {
		const id = path.slice(9).split("/")[0] ?? "";
		const file = resolveUnder(deps.pendingDir, pendingFileName(id));
		if (!file) return sendError(res, 404, ERROR_CODES.BAD_REQUEST, "pending image not found");
		try {
			const data = await readFile(file);
			res.writeHead(200, {
				"content-type": imageContentType(data),
				"cache-control": "no-store",
				...cors
			});
			res.end(data);
			return;
		} catch {
			return sendError(res, 404, ERROR_CODES.BAD_REQUEST, "pending image not found");
		}
	}
	if (method === "GET" && path === "/status") {
		const online = hub.onlineDeviceIds();
		return sendJson(res, 200, {
			bootAt: SERVER_BOOT_AT,
			version: hostVersion(),
			devices: devices.list().map((d) => ({
				id: d.deviceId,
				name: d.name,
				model: d.model,
				online: online.has(d.deviceId),
				streaming: online.has(d.deviceId),
				lastSeenAt: d.lastSeenAt
			})),
			camera: hub.stats(),
			preview: config.preview,
			target: {
				mode: targets.mode(),
				sessionId: targets.resolve()?.sessionId ?? null
			},
			p2pGuard: ctx.guard.status(),
			viaVirtual: isVirtualAddress(req.socket.localAddress)
		}, cors);
	}
	if (method === "GET" && path === "/targets") return sendJson(res, 200, {
		targets: targets.list(),
		default: targets.resolve()?.sessionId ?? null
	}, cors);
	if (method === "GET" && path === "/app-settings") {
		const st = deps.appSettings.get();
		return sendJson(res, 200, {
			saveToComposer: st.saveToComposer,
			saveToFolder: st.saveToFolder,
			saveMode: deps.appSettings.legacySaveMode(),
			saveDir: st.saveDir,
			effectiveSaveDir: deps.appSettings.effectiveSaveDir(),
			modelToolsEnabled: st.modelToolsEnabled,
			modelToolsConfirmFree: st.modelToolsConfirmFree,
			workBetaEnabled: st.workBetaEnabled
		}, cors);
	}
	if (method === "GET" && path === "/fs/dirs") {
		if (!isLoopbackOrigin(req)) return sendError(res, 403, ERROR_CODES.BAD_REQUEST, "cross-origin folder browsing refused");
		return sendJson(res, 200, await listDirs(url.searchParams.get("path") ?? ""), cors);
	}
	if (method === "POST" && path === "/app-settings") {
		if (!isLoopbackOrigin(req)) return sendError(res, 403, ERROR_CODES.BAD_REQUEST, "cross-origin settings change refused");
		const body = await readJsonBody(req, 4096);
		if (!body) return sendError(res, 400, ERROR_CODES.BAD_REQUEST, "invalid JSON body");
		const patch = {};
		if (typeof body.saveToComposer === "boolean") patch.saveToComposer = body.saveToComposer;
		if (typeof body.saveToFolder === "boolean") patch.saveToFolder = body.saveToFolder;
		if (typeof body.saveMode === "string" && SAVE_MODES.includes(body.saveMode)) patch.saveMode = body.saveMode;
		if (typeof body.saveDir === "string") patch.saveDir = body.saveDir;
		if (typeof body.modelToolsEnabled === "boolean") patch.modelToolsEnabled = body.modelToolsEnabled;
		if (typeof body.modelToolsConfirmFree === "boolean") patch.modelToolsConfirmFree = body.modelToolsConfirmFree;
		if (typeof body.workBetaEnabled === "boolean") patch.workBetaEnabled = body.workBetaEnabled;
		const st = deps.appSettings.set(patch);
		if (typeof patch.workBetaEnabled === "boolean") deps.workBridge.setEnabled(patch.workBetaEnabled);
		const broadcast = {
			type: "app_settings",
			saveToComposer: st.saveToComposer,
			saveToFolder: st.saveToFolder,
			saveMode: deps.appSettings.legacySaveMode(),
			saveDir: st.saveDir,
			effectiveSaveDir: deps.appSettings.effectiveSaveDir()
		};
		hub.broadcastToViews(broadcast);
		hub.broadcastToDevices(broadcast);
		log("info", `app settings updated: inject=${st.saveToComposer} folder=${st.saveToFolder} dir=${st.saveDir ? JSON.stringify(st.saveDir) : "(default)"} modelTools=${st.modelToolsEnabled}/${st.modelToolsConfirmFree} workBeta=${st.workBetaEnabled}`);
		return sendJson(res, 200, {
			saveToComposer: st.saveToComposer,
			saveToFolder: st.saveToFolder,
			saveMode: deps.appSettings.legacySaveMode(),
			saveDir: st.saveDir,
			effectiveSaveDir: deps.appSettings.effectiveSaveDir(),
			modelToolsEnabled: st.modelToolsEnabled,
			modelToolsConfirmFree: st.modelToolsConfirmFree,
			workBetaEnabled: st.workBetaEnabled
		}, cors);
	}
	if (method === "POST" && path === "/devices/remove") {
		if (!loop || !isLoopbackOrigin(req)) return sendError(res, 403, ERROR_CODES.LOOPBACK_ONLY, "device removal is loopback-only");
		const body = await readJsonBody(req, 4096);
		const deviceId = str(body?.deviceId);
		if (!deviceId) return sendError(res, 400, ERROR_CODES.BAD_REQUEST, "deviceId is required");
		const removed = devices.remove(deviceId);
		if (removed) {
			hub.detachCamera(deviceId);
			log("info", `device removed: ${deviceId.slice(0, 8)}`);
		}
		return sendJson(res, 200, { ok: removed }, cors);
	}
	if (method === "POST" && path === "/capture" && loop) {
		const captureId = randomUUID();
		const ok = hub.requestCapture(captureId, queryOf(req).get("note") ?? void 0);
		if (!ok) return sendError(res, 409, ERROR_CODES.NO_CAMERA, "no camera uplink connected");
		return sendJson(res, 202, { captureId });
	}
	return sendError(res, 404, ERROR_CODES.BAD_REQUEST, `no route ${method} ${path}`);
}
/** Cached drive roots (win32: existing C:..Z:, probed once per process). */
let cachedRoots = null;
function listRoots() {
	if (cachedRoots) return cachedRoots;
	const roots = [];
	if (process.platform === "win32") for (let c = 67; c <= 90; c++) {
		const drive = `${String.fromCharCode(c)}:\\`;
		if (existsSync(drive)) roots.push(drive);
	}
	else roots.push("/");
	cachedRoots = roots;
	return roots;
}
/**
* Directory listing for the save-folder picker (loopback-only route).
* Directories only — no file names, no contents; a path the process cannot
* read yields an empty listing plus an error line so the picker shows WHY,
* never a hard failure the dialog can't recover from. An empty request path
* starts at the user's home (where the default save dir already lives).
*/
async function listDirs(wanted) {
	const home = homedir();
	const target = wanted.trim() === "" ? home : resolve(wanted.trim());
	const parent = dirname(target);
	const base = {
		path: target,
		parent: parent !== target ? parent : null,
		home,
		roots: listRoots()
	};
	let entries;
	try {
		entries = await readdir(target, { withFileTypes: true });
	} catch (error) {
		return {
			...base,
			dirs: [],
			error: `无法读取该文件夹(不存在或无权限): ${String(error.message || error).slice(0, 80)}`
		};
	}
	const dirs = entries.filter((e) => e.isDirectory() && e.name !== "." && e.name !== "..").map((e) => e.name).sort((a, b) => a.localeCompare(b, "zh"));
	return {
		...base,
		dirs
	};
}
/** Strip path separators / reserved characters so a phone-supplied upload
*  name can never escape the target directory or hide as a dotfile. Windows
*  extras (R5-06): reserved device names ("CON", "COM1"… — including with an
*  extension: "CON.txt" IS the console device) get an underscore prefix, and
*  trailing dots are peeled off (Windows silently drops them, which would
*  desync the existsSync probe in nextAvailableName from the real write). */
function sanitizeFileName(input) {
	let base = basename(input).replace(/[<>:"|?*\u0000-\u001F]/g, "_").replace(/^[\s.]+/, "").trim();
	if (/^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)/i.test(base)) base = `_${base}`;
	base = base.replace(/\.+$/, "");
	return base || "shot.jpg";
}
/** Pick `name`, then `name (2).ext`, `name (3).ext`, … — folder saves never overwrite. */
function nextAvailableName(dir, name) {
	if (!existsSync(join(dir, name))) return name;
	const dot = name.lastIndexOf(".");
	const stem = dot > 0 ? name.slice(0, dot) : name;
	const ext = dot > 0 ? name.slice(dot) : "";
	for (let n = 2;; n++) {
		const candidate = `${stem} (${n})${ext}`;
		if (!existsSync(join(dir, candidate))) return candidate;
	}
}
/**
* Write `buf` into `dir` under a collision-free name (shared by the folder
* save of /upload and the folder-only save of /upload-video). Creates the
* directory if needed and never overwrites an existing file: `wx` fails if
* the file appeared between the existsSync probe and this write (two devices
* racing the same second-resolution name) — retry with the next candidate.
* Returns the file name actually written + its resolved absolute path.
*/
function writeUniqueFile(dir, name, buf) {
	mkdirSync(dir, { recursive: true });
	let fileName = nextAvailableName(dir, name);
	for (let attempt = 0;; attempt++) {
		const target = resolveUnder(dir, fileName);
		if (!target) throw new Error("resolved path escapes the save directory");
		try {
			const fd = openSync(target, "wx");
			try {
				writeSync(fd, buf);
			} finally {
				closeSync(fd);
			}
			return {
				fileName,
				path: target
			};
		} catch (e) {
			if (attempt >= 4 || e?.code !== "EEXIST") throw e;
			fileName = nextAvailableName(dir, fileName);
		}
	}
}
/** Force a sanitized upload name to end with `.mp4` (1.3.7 video upload):
*  keep it when it already does, otherwise swap the extension, or append it
*  when the name carries no extension at all. */
function ensureMp4Name(name) {
	if (/\.mp4$/i.test(name)) return name;
	const dot = name.lastIndexOf(".");
	if (dot > 0) return `${name.slice(0, dot)}.mp4`;
	return `${name}.mp4`;
}
/** Pending-staging filename for an attachment id. Ids may be URN-ish
*  ("file:<digest>" without the dsh attachment service) and Windows forbids
*  ":" in filenames — flatten to a portable name, write and read alike. */
function pendingFileName(attachmentId) {
	return `${attachmentId.replace(/[^A-Za-z0-9._-]/g, "_")}.jpg`;
}
/** Content type for a staged/uploaded image buffer, decided by the bytes:
*  high-quality uploads pass original PNG (or WebP) through untouched, so a
*  `.jpg` filename may lie about the payload. */
function imageContentType(buf) {
	if (buf.length >= 8 && buf[0] === 137 && buf[1] === 80 && buf[2] === 78 && buf[3] === 71) return "image/png";
	if (buf.length >= 3 && buf[0] === 255 && buf[1] === 216) return "image/jpeg";
	if (buf.length >= 12 && buf.toString("latin1", 0, 4) === "RIFF" && buf.toString("latin1", 8, 12) === "WEBP") return "image/webp";
	if (buf.length >= 5 && buf.toString("latin1", 0, 5) === "GIF8") return "image/gif";
	return "application/octet-stream";
}
/** Resolve `name` under `baseDir` and refuse anything that escapes it
*  (defense in depth on top of sanitizeFileName — e.g. a crafted name that
*  survives sanitization but still resolves outside the base). */
function resolveUnder(baseDir, name) {
	const base = resolve(baseDir);
	const target = resolve(base, name);
	return target === base || target.startsWith(base + sep) ? target : null;
}
function sendJson(res, status, body, extraHeaders) {
	res.writeHead(status, {
		"content-type": "application/json; charset=utf-8",
		...extraHeaders ?? {}
	});
	res.end(JSON.stringify(body));
}
function sendError(res, status, code, message) {
	sendJson(res, status, { error: {
		code,
		message
	} });
}
function str(v) {
	return typeof v === "string" ? v : void 0;
}
async function readJsonBody(req, limit) {
	const { buf } = await readRawBody(req, limit);
	try {
		return JSON.parse(buf.toString("utf8"));
	} catch {
		return null;
	}
}
function readRawBody(req, maxBytes) {
	return new Promise((resolve$1, reject) => {
		const chunks = [];
		let size = 0;
		let truncated = false;
		req.on("data", (chunk) => {
			size += chunk.byteLength;
			if (size > maxBytes) {
				truncated = true;
				chunks.length = 0;
				req.destroy();
				resolve$1({
					buf: Buffer.alloc(0),
					truncated
				});
				return;
			}
			chunks.push(chunk);
		});
		req.on("end", () => resolve$1({
			buf: Buffer.concat(chunks),
			truncated
		}));
		req.on("error", reject);
	});
}
/** Delete the oldest files beyond `max` in a directory (mtime order). A
*  missing directory is a no-op: the production attachments mode never
*  creates uploads/, and warning about it on EVERY /upload just floods
*  boot.log. */
async function pruneUploads(dir, max) {
	if (max <= 0) return;
	const names = await readdir(dir).catch(() => []);
	if (names.length <= max) return;
	const entries = await Promise.all(names.map(async (name) => {
		let mtime = 0;
		try {
			mtime = (await stat(join(dir, name))).mtimeMs;
		} catch {
			mtime = 0;
		}
		return {
			name,
			mtime
		};
	}));
	entries.sort((a, b) => b.mtime - a.mtime);
	for (const entry of entries.slice(max)) await unlink(join(dir, entry.name)).catch(() => {});
}

//#endregion
//#region src/server/hub.ts
/**

* A camera uplink with NO inbound traffic for this long is presumed half-open

* (phone switched wifi / laptop slept mid-link): the OS keeps the socket

* "open" without a FIN, so we evict it ourselves. Generous vs the phone's own

* 30s app-level silence limit so the phone normally tears down first.

*/
const CAM_SILENCE_MS = 6e4;
/** Oldest phone App that understands the camera_zoom control (zoom tools).

* MUST track the release the zoom tools actually ship in — the app version

* itself is 1.1.2 (zoom rides a patch release), not 1.2.0. */
const ZOOM_MIN_APP = "1.1.2";
/** Oldest phone App that understands the camera_lens control (lens tool).

* The lens switch ships in 1.1.3 together with the app_info handshake. */
const LENS_MIN_APP = "1.1.3";
/** Oldest phone App that understands the camera_torch control (torch tool).

* The torch on/off/query ships in 1.1.6. */
const TORCH_MIN_APP = "1.1.6";
/** Oldest phone App that answers camera_idle/resume (the appVersion handshake

* landed together with the camera_state receipt in 1.0.4). */
const CAMSTATE_MIN_APP = "1.0.4";
/** How long a timed-out direct capture stays "abandoned" (late-photo guard). */
const ABANDON_DIRECT_TTL_MS = 5 * 6e4;
/**

* Panel flash is user-facing: map the phone's raw capture_result status/detail

* (see reportCapture on the app side) into plain Chinese instead of leaking

* wire strings like "phone reported declined: throttled".

*/
function captureDeclineText(status, detail) {
	if (status === "declined") {
		if (detail === "throttled") return "手机忙:刚拍过一张,稍候再试";
		if (detail === "busy") return "手机正在处理上一张";
		if (detail === "cancelled") return "拍照已取消";
		return "手机拒绝了本次拍摄";
	}
	if (status === "failed") return "拍摄失败:手机相机不可用";
	return `手机报告拍摄异常(${status ?? "未知"}${detail ? `: ${detail}` : ""})`;
}
/**

* Compare "1.2.0"-style dotted versions. Malformed/missing segments parse as

* 0, so "1.2" >= "1.2.0" and garbage never accidentally passes a floor.

*/
function versionAtLeast(v, need) {
	if (!v) return false;
	const seg = (s) => {
		const m = /^(\d+)/.exec(s.trim());
		return m ? Number(m[1]) : 0;
	};
	const a = v.split(".");
	const b = need.split(".");
	for (let i = 0; i < 3; i++) {
		const x = seg(a[i] ?? "");
		const y = seg(b[i] ?? "");
		if (x !== y) return x > y;
	}
	return true;
}
/**

* How long the ACTIVE device's stream may go silent before the hub starts

* DERIVING its state (see checkPreviewStall). The phone app never announces

* "preview off" — it just stops its frame pump while the WS stays up and the

* app-level keepalive ping (every 10s, independent of the preview state)

* keeps flowing. So the discriminator is INBOUND TRAFFIC: "frames stalled +

* keepalive still arriving" = user turned preview off (confirmed event-side

* in confirmPreviewOff the moment a ping lands during a stall); "frames

* stalled + keepalive dead" = the link itself died.

*/
const PREVIEW_STALL_MS = 3e3;
/**

* No frames AND no inbound traffic at all (no app ping, no ws pong, no

* control) for this long = the link is dead, e.g. the phone left the wifi

* while the OS keeps the TCP socket half-open without a FIN. 25s = 2.5× the

* app's 10s keepalive period, so ONE lost ping (worst-case inbound gap 20s)

* can NEVER trip it — offline is only ever declared on the COMBINATION

* "frames stalled + inbound silent past this floor". Single-condition

* verdicts are forbidden here: 宁可晚判,不可误判. The 60s CAM_SILENCE_MS

* terminate below still owns the actual eviction; this only corrects the

* UI semantics ~35s earlier.

*/
const OFFLINE_SILENCE_MS = 25e3;
/**

* The viewfinder hub: MULTIPLE camera uplinks (one per phone, keyed by

* deviceId), N loopback view downlinks. The "active" device is auto-selected

* as the last one to send a frame; the view side can switch it via

* `select_device`. Only the active device's frames are fanned out — a second

* phone connecting no longer kicks the first, so several paired phones coexist

* and the user picks which one to watch / shoot from.

*/
var ViewHub = class {
	cameras = new Map();
	activeDeviceId = null;
	/**
	
	* The device the flow last settled on EXPLICITLY: picked in the view,
	
	* claimed from a phone, or simply the first to come online. When that
	
	* device drops and a fallback takes over, detach does NOT clear this — so
	
	* the preferred phone reconnecting (network blip, host reboot, delayed
	
	* wifi join) takes its hot seat back instead of being parked as "another
	
	* device is using the preview". Any explicit switch updates it.
	
	*/
	preferredDeviceId = null;
	views = new Set();
	/** captureId → { note, requestedAt } until the matching upload lands or timeout. */
	pendingCaptures = new Map();
	captureTimeoutMs = 6e4;
	/** reqId → settle callback for in-flight camera_idle/camera_resume requests. */
	cameraStateWaiters = new Map();
	/** reqId → settle callback for in-flight camera_zoom requests (set/step/query). */
	zoomWaiters = new Map();
	/** reqId → settle callback for in-flight camera_lens requests (switch/query). */
	lensWaiters = new Map();
	/** reqId → settle callback for in-flight camera_torch requests (on/off/query). */
	torchWaiters = new Map();
	/**
	
	* Derived stream state of the ACTIVE device, read off the traffic mix:
	
	*   "on"      — frames flowing
	
	*   "off"     — frames stalled but the app keepalive ping still arrives
	
	*               (hard evidence the link is alive) → user turned preview
	
	*               off on the phone
	
	*   "offline" — frames stalled AND no inbound at all past
	
	*               OFFLINE_SILENCE_MS → the link itself died (wifi drop,
	
	*               half-open TCP), which is NOT "preview closed"
	
	*/
	previewState = "off";
	stallTimer = null;
	/**
	
	* Host→view binary fan-out is paused (the web UI is pairing a SECOND phone
	
	* and must keep the QR card visible). ONLY the preview stops: ingestFrame
	
	* still refreshes lastFrame/lastFrameAt/fps, so the active phone's socket,
	
	* capture injection and the devices list stay untouched. The flag is
	
	* hub-wide, not per-view (every window sees the same stream_paused).
	
	*/
	viewPaused = false;
	/**
	
	* The view is in its add-device flow. The next camera uplink that is NOT
	
	* the active device becomes the active one (the freshly paired phone takes
	
	* the hot seat); a reconnect of the SAME active phone must not clear it.
	
	*/
	addDeviceMode = false;
	constructor(config, log) {
		this.config = config;
		this.log = log;
		this.stallTimer = setInterval(() => this.checkPreviewStall(), 1e3);
	}
	/** Stop the stall watchdog (server dispose). */
	dispose() {
		if (this.stallTimer) clearInterval(this.stallTimer);
		this.stallTimer = null;
		for (const [id, waiter] of this.cameraStateWaiters) {
			waiter.settle({
				ok: false,
				reason: "接收端服务已停止"
			});
			this.cameraStateWaiters.delete(id);
		}
		for (const [id, waiter] of this.zoomWaiters) {
			waiter.settle({
				ok: false,
				reason: "接收端服务已停止"
			});
			this.zoomWaiters.delete(id);
		}
		for (const [id, waiter] of this.lensWaiters) {
			waiter.settle({
				ok: false,
				reason: "接收端服务已停止"
			});
			this.lensWaiters.delete(id);
		}
		for (const [id, waiter] of this.torchWaiters) {
			waiter.settle({
				ok: false,
				reason: "接收端服务已停止"
			});
			this.torchWaiters.delete(id);
		}
		for (const [id, p] of this.pendingCaptures) {
			p.onFail?.("接收端服务已停止");
			this.pendingCaptures.delete(id);
		}
		this.abandonedDirect.clear();
	}
	attachCamera(deviceId, ws, name) {
		const wasActive = this.activeDeviceId === deviceId;
		const prev = this.cameras.get(deviceId);
		if (prev) {
			this.log("warn", `camera re-attach: kicking previous ws for ${deviceId.slice(0, 8)}`);
			try {
				prev.ws.close(1e3, "new-instance");
			} catch {}
			this.cameras.delete(deviceId);
		}
		const cam = {
			ws,
			name,
			meta: {},
			helloSeen: false,
			lastFrame: null,
			lastFrameAt: 0,
			lastSeenAt: Date.now(),
			frameCount: 0,
			windowStart: Date.now(),
			measuredFps: 0
		};
		this.cameras.set(deviceId, cam);
		if (this.addDeviceMode && !wasActive && deviceId !== this.activeDeviceId) {
			this.selectDevice(deviceId);
			this.addDeviceMode = false;
			this.setViewPaused(false);
		}
		if (this.activeDeviceId === null) {
			this.activeDeviceId = deviceId;
			this.preferredDeviceId = deviceId;
		} else if (this.preferredDeviceId === deviceId && this.activeDeviceId !== deviceId) this.selectDevice(deviceId);
		if (this.activeDeviceId === deviceId) this.sendControl(deviceId, { type: "resume_preview" });
		else this.sendControl(deviceId, { type: "pause_preview" });
		this.log("info", `camera uplink: ${name} (${deviceId.slice(0, 8)})`);
		ws.on("close", (code, reason) => {
			this.log("warn", `camera ws closed: code=${code} reason=${reason.toString("utf8") || "-"} (${name} ${deviceId.slice(0, 8)})`);
			if (this.cameras.get(deviceId)?.ws === ws) this.detachCamera(deviceId);
		});
		ws.on("error", (err) => {
			this.log("warn", `camera ws error: ${String(err)} (${name} ${deviceId.slice(0, 8)})`);
		});
		ws.on("pong", () => {
			const c = this.cameras.get(deviceId);
			if (c?.ws !== ws) return;
			c.lastSeenAt = Date.now();
		});
		ws.on("message", (data, isBinary) => {
			const c = this.cameras.get(deviceId);
			if (c?.ws !== ws) return;
			c.lastSeenAt = Date.now();
			if (isBinary) {
				this.ingestFrame(deviceId, data);
				return;
			}
			this.onCameraControl(deviceId, safeJson(data.toString()));
		});
		this.broadcastDevices();
	}
	detachCamera(deviceId) {
		const cam = this.cameras.get(deviceId);
		this.log("warn", `detachCamera(${deviceId.slice(0, 8)}) had-camera=${!!cam}`);
		if (cam) this.cameras.delete(deviceId);
		for (const [id, waiter] of this.cameraStateWaiters) if (waiter.deviceId === deviceId) {
			waiter.settle({
				ok: false,
				reason: "手机已断开连接"
			});
			this.cameraStateWaiters.delete(id);
		}
		for (const [id, waiter] of this.zoomWaiters) if (waiter.deviceId === deviceId) {
			waiter.settle({
				ok: false,
				reason: "手机已断开连接"
			});
			this.zoomWaiters.delete(id);
		}
		for (const [id, waiter] of this.lensWaiters) if (waiter.deviceId === deviceId) {
			waiter.settle({
				ok: false,
				reason: "手机已断开连接"
			});
			this.lensWaiters.delete(id);
		}
		for (const [id, waiter] of this.torchWaiters) if (waiter.deviceId === deviceId) {
			waiter.settle({
				ok: false,
				reason: "手机已断开连接"
			});
			this.torchWaiters.delete(id);
		}
		if (this.activeDeviceId === deviceId) {
			const next = [...this.cameras.keys()].at(-1) ?? null;
			this.activeDeviceId = next;
			if (next) this.sendControl(next, { type: "resume_preview" });
			this.pushActiveFrameToViews();
		}
		this.broadcastDevices();
	}
	detachAll() {
		for (const cam of this.cameras.values()) try {
			cam.ws.close(1e3, "server-dispose");
		} catch {}
		this.cameras.clear();
		this.activeDeviceId = null;
		this.broadcastDevices();
	}
	pingAll() {
		const now = Date.now();
		for (const [deviceId, cam] of this.cameras) {
			if (cam.ws.readyState !== cam.ws.OPEN) continue;
			if (now - cam.lastSeenAt > CAM_SILENCE_MS) {
				this.log("warn", `camera uplink silent >${CAM_SILENCE_MS}ms — terminating ${deviceId.slice(0, 8)}`);
				cam.ws.terminate();
				continue;
			}
			cam.ws.ping();
		}
	}
	/** Device ids with a live camera uplink right now (for /status truth). */
	onlineDeviceIds() {
		const ids = new Set();
		for (const [deviceId, cam] of this.cameras) if (cam.ws.readyState === cam.ws.OPEN) ids.add(deviceId);
		return ids;
	}
	onCameraControl(deviceId, msg) {
		if (!msg) return;
		const cam = this.cameras.get(deviceId);
		if (!cam) return;
		switch (msg.type) {
			case "hello":
				cam.helloSeen = true;
				cam.meta = {
					width: msg.width,
					height: msg.height,
					fps: msg.fps,
					...msg.rotation !== void 0 ? { rotation: msg.rotation } : {},
					...msg.appVersion !== void 0 ? { appVersion: msg.appVersion } : {}
				};
				if (this.activeDeviceId === deviceId) {
					this.markPreviewActive();
					this.broadcastToViews({
						type: "frame_meta",
						width: msg.width,
						height: msg.height,
						...msg.rotation !== void 0 ? { rotation: msg.rotation } : {}
					});
				}
				break;
			case "app_info":
				if (msg.appVersion !== void 0) {
					cam.helloSeen = true;
					cam.meta = {
						...cam.meta,
						appVersion: msg.appVersion
					};
				}
				break;
			case "bye":
				this.log("warn", `camera sent bye: ${deviceId.slice(0, 8)}`);
				this.detachCamera(deviceId);
				break;
			case "claim_active":
				this.selectDevice(deviceId);
				break;
			case "ping":
				this.sendControl(deviceId, { type: "pong" });
				this.confirmPreviewOff(deviceId);
				break;
			case "capture_result":
				if (msg.status !== "taken") {
					const failed = this.pendingCaptures.get(msg.captureId);
					failed?.onFail?.(`手机拒绝了拍摄(${msg.status}${msg.detail ? `: ${msg.detail}` : ""})`);
					this.pendingCaptures.delete(msg.captureId);
					if (!failed?.direct) this.broadcastToViews({
						type: "error",
						code: "CAPTURE_DECLINED",
						message: captureDeclineText(msg.status, msg.detail)
					});
				}
				break;
			case "camera_state": {
				if (msg.reqId) {
					const waiter = this.cameraStateWaiters.get(msg.reqId);
					if (waiter) {
						this.cameraStateWaiters.delete(msg.reqId);
						waiter.settle(msg.state === "idle" || msg.state === "live" ? {
							ok: true,
							state: msg.state
						} : {
							ok: false,
							reason: "手机报告执行失败(相机不可用或权限被拒)"
						});
					}
				}
				break;
			}
			case "zoom_result": {
				if (msg.reqId) {
					const waiter = this.zoomWaiters.get(msg.reqId);
					if (waiter) {
						this.zoomWaiters.delete(msg.reqId);
						waiter.settle(msg.ok && typeof msg.factor === "number" && Number.isFinite(msg.factor) ? {
							ok: true,
							factor: msg.factor,
							...typeof msg.min === "number" ? { min: msg.min } : {},
							...typeof msg.max === "number" ? { max: msg.max } : {}
						} : {
							ok: false,
							reason: msg.reason ?? "手机报告变焦执行失败"
						});
					}
				}
				break;
			}
			case "lens_result": {
				if (msg.reqId) {
					const waiter = this.lensWaiters.get(msg.reqId);
					if (waiter) {
						this.lensWaiters.delete(msg.reqId);
						waiter.settle(msg.ok && (msg.lens === "front" || msg.lens === "back") ? {
							ok: true,
							lens: msg.lens,
							...Array.isArray(msg.available) ? { available: msg.available } : {}
						} : {
							ok: false,
							reason: msg.reason ?? "手机报告镜头切换失败"
						});
					}
				}
				break;
			}
			case "torch_result": {
				if (msg.reqId) {
					const waiter = this.torchWaiters.get(msg.reqId);
					if (waiter) {
						this.torchWaiters.delete(msg.reqId);
						waiter.settle(msg.ok && typeof msg.on === "boolean" ? {
							ok: true,
							on: msg.on
						} : {
							ok: false,
							reason: msg.reason ?? "手机报告手电筒操作失败"
						});
					}
				}
				break;
			}
			default: break;
		}
	}
	ingestFrame(deviceId, frame) {
		const cam = this.cameras.get(deviceId);
		if (!cam || frame.byteLength === 0) return;
		if (frame.byteLength > this.config.limits.previewFrameMaxBytes) {
			this.log("warn", `dropping oversized preview frame from ${deviceId.slice(0, 8)} (${frame.byteLength}B > ${this.config.limits.previewFrameMaxBytes}B)`);
			return;
		}
		const now = Date.now();
		cam.lastFrame = frame;
		cam.lastFrameAt = now;
		cam.frameCount++;
		if (now - cam.windowStart >= 2e3) {
			cam.measuredFps = cam.frameCount * 1e3 / (now - cam.windowStart);
			cam.windowStart = now;
			cam.frameCount = 0;
		}
		if (this.activeDeviceId === deviceId) {
			this.markPreviewActive();
			if (!this.viewPaused) {
				for (const view of this.views) if (view.readyState === view.OPEN) view.send(frame, { binary: true });
			}
		}
	}
	/** Flip the view-side preview state to on (once) when stream activity returns. */
	markPreviewActive() {
		this.setPreviewState("on");
	}
	/**
	
	* The phone's app-level keepalive ping just arrived (10s cadence, runs
	
	* regardless of the preview state). If the ACTIVE stream has been stalled
	
	* past PREVIEW_STALL_MS, that ping is hard evidence the LINK is alive and
	
	* only the frame pump stopped → "user turned preview off on the phone",
	
	* NOT a disconnect. It also de-escalates a premature "offline" verdict
	
	* back to "off" once inbound traffic returns (the consecutive-lost-pings
	
	* edge case). Only the app-level ping qualifies as the discriminator:
	
	* ws-pongs fire from the OS network stack even when the app is wedged, and
	
	* hello announces a stream STARTING, so neither may drive this verdict.
	
	*/
	confirmPreviewOff(deviceId) {
		if (deviceId !== this.activeDeviceId) return;
		const cam = this.cameras.get(deviceId);
		if (!cam || Date.now() - cam.lastFrameAt <= PREVIEW_STALL_MS) return;
		this.setPreviewState("off");
	}
	/** Single choke point for preview-state transitions + view notification. */
	setPreviewState(next) {
		if (this.previewState === next) return;
		this.previewState = next;
		this.broadcastToViews({
			type: "preview_state",
			on: next === "on",
			...next === "offline" ? { reason: "offline" } : {}
		});
		this.log(next === "offline" ? "warn" : "info", `active preview state → ${next}`);
	}
	/**
	
	* Watchdog tick (1s): derives the ACTIVE device's stream state from the
	
	* traffic mix. The phone never announces "preview off" — the host reads it
	
	* off the wire:
	
	*
	
	*   frames flowing                             → "on"  (set in ingestFrame)
	
	*   frames stalled + app ping still arriving   → "off" (flipped the moment
	
	*                                               a ping lands during a stall,
	
	*                                               in confirmPreviewOff)
	
	*   frames stalled + NO inbound at all past
	
	*   OFFLINE_SILENCE_MS (2.5 keepalive periods) → "offline" (half-open link:
	
	*                                               wifi drop — NOT "preview
	
	*                                               closed"; this is the bug
	
	*                                               where a dead wifi used to
	
	*                                               render as "preview off")
	
	*
	
	* Between 3s and 25s of stall the hub deliberately says NOTHING (the view
	
	* keeps the last frame): a wifi drop and a preview-off look identical for
	
	* the first seconds, and guessing early is exactly the misjudgment this
	
	* watchdog must not make. 宁可晚判,不可误判. The 60s CAM_SILENCE_MS
	
	* terminate in pingAll still owns the actual eviction; this only fixes
	
	* the UI semantics ~35s earlier.
	
	*/
	checkPreviewStall() {
		this.gcCaptures();
		this.gcAbandonedDirect();
		const active = this.activeCam();
		if (!active || active.ws.readyState !== active.ws.OPEN) return;
		const now = Date.now();
		if (now - active.lastFrameAt <= PREVIEW_STALL_MS) return;
		if (now - active.lastSeenAt < OFFLINE_SILENCE_MS) return;
		this.setPreviewState("offline");
	}
	attachView(ws, hooks = {}) {
		this.views.add(ws);
		ws.on("close", (code, reason) => {
			this.log("warn", `view ws closed: code=${code} reason=${reason.toString("utf8") || "-"} (views left: ${this.views.size - 1})`);
			this.views.delete(ws);
			if (this.views.size === 0) {
				this.viewPaused = false;
				this.addDeviceMode = false;
			}
		});
		ws.on("error", (err) => {
			this.log("warn", `view ws error: ${String(err)}`);
		});
		ws.on("message", (data, isBinary) => {
			if (isBinary) return;
			const msg = parseViewClient(data.toString());
			if (!msg) return;
			if (msg.type === "capture") {
				const captureId = randomUUID();
				if (!this.requestCapture(captureId, msg.note)) this.broadcastToViews({
					type: "error",
					code: "NO_CAMERA",
					message: "手机未连接,暂无可用相机"
				});
			} else if (msg.type === "select_device") this.selectDevice(msg.deviceId);
			else if (msg.type === "rename_device") hooks.onRenameDevice?.(msg.deviceId, msg.name);
			else if (msg.type === "refresh_pairing") hooks.onRefreshPairing?.();
			else if (msg.type === "set_view_paused") this.setViewPaused(Boolean(msg.on));
			else if (msg.type === "set_add_device_mode") this.setAddDeviceMode(Boolean(msg.on));
		});
		const active = this.activeCam();
		ws.send(JSON.stringify({
			type: "meta",
			camera: active ? {
				connected: true,
				name: active.name,
				...active.meta
			} : { connected: false },
			preview: this.config.preview,
			paired: true
		}));
		this.broadcastDevicesTo(ws);
		ws.send(JSON.stringify({
			type: "preview_state",
			on: this.previewState === "on",
			...this.previewState === "offline" ? { reason: "offline" } : {}
		}));
		ws.send(JSON.stringify({
			type: "stream_paused",
			on: this.viewPaused
		}));
		if (!this.viewPaused && this.previewState === "on" && active?.lastFrame && ws.readyState === ws.OPEN) ws.send(active.lastFrame, { binary: true });
	}
	viewCount() {
		return this.views.size;
	}
	/** Update one device's display name and re-broadcast the device list. */
	renameDevice(deviceId, name) {
		const cam = this.cameras.get(deviceId);
		if (cam) cam.name = name;
		this.broadcastDevices();
	}
	/** Switch which phone's frames / shutter the view follows. */
	selectDevice(deviceId) {
		if (!this.cameras.has(deviceId)) return;
		const prevActive = this.activeDeviceId;
		if (prevActive === deviceId) return;
		this.activeDeviceId = deviceId;
		this.preferredDeviceId = deviceId;
		if (prevActive) this.sendControl(prevActive, { type: "pause_preview" });
		this.sendControl(deviceId, { type: "resume_preview" });
		this.broadcastDevices();
		this.pushActiveFrameToViews();
	}
	/**
	
	* Pause/resume ONLY the host→view binary fan-out (add-device flow). The
	
	* phone's uplink is untouched: frames keep landing in lastFrame, so capture
	
	* injection and the devices list stay live. Resume replays the current frame
	
	* right away instead of waiting for the next phone frame.
	
	*/
	setViewPaused(on) {
		this.viewPaused = on;
		this.broadcastToViews({
			type: "stream_paused",
			on
		});
		if (!on) this.pushActiveFrameToViews();
		this.log("info", on ? "view stream paused (add-device)" : "view stream resumed");
	}
	/** Enter/leave the view's add-device flow (auto-switch on the next uplink). */
	setAddDeviceMode(on) {
		this.addDeviceMode = on;
		this.log("info", `add-device mode ${on ? "on" : "off"}`);
	}
	/** Send one control message to a specific phone uplink. */
	sendControl(deviceId, msg) {
		const cam = this.cameras.get(deviceId);
		if (cam && cam.ws.readyState === cam.ws.OPEN) cam.ws.send(JSON.stringify(msg));
	}
	pushActiveFrameToViews() {
		const active = this.activeCam();
		if (!this.viewPaused && this.previewState === "on" && active?.lastFrame) {
			for (const view of this.views) if (view.readyState === view.OPEN) view.send(active.lastFrame, { binary: true });
		}
		if (active) this.broadcastToViews({
			type: "frame_meta",
			width: active.meta.width ?? 0,
			height: active.meta.height ?? 0,
			...active.meta.rotation !== void 0 ? { rotation: active.meta.rotation } : {}
		});
	}
	activeCam() {
		return this.activeDeviceId ? this.cameras.get(this.activeDeviceId) : void 0;
	}
	broadcastDevices() {
		for (const view of this.views) this.broadcastDevicesTo(view);
	}
	broadcastDevicesTo(view) {
		if (view.readyState !== view.OPEN) return;
		view.send(JSON.stringify({
			type: "devices",
			devices: [...this.cameras.values()].map((c, i) => {
				const id = [...this.cameras.keys()][i];
				return {
					id,
					name: c.name,
					active: id === this.activeDeviceId,
					...c.meta.appVersion !== void 0 ? { appVersion: c.meta.appVersion } : {}
				};
			})
		}));
	}
	/** Ask the ACTIVE phone to shoot. Returns the captureId, or null when none. */
	requestCapture(captureId, note, opts = {}) {
		const active = this.activeCam();
		if (!active || active.ws.readyState !== active.ws.OPEN) return null;
		this.pendingCaptures.set(captureId, {
			note,
			requestedAt: Date.now(),
			direct: opts.direct,
			onImage: opts.onImage,
			onFail: opts.onFail
		});
		active.ws.send(JSON.stringify({
			type: "capture",
			captureId,
			...note ? { note } : {},
			...opts.direct ? { direct: true } : {}
		}));
		this.broadcastToViews({
			type: "capture_pending",
			captureId,
			...note ? { note } : {}
		});
		this.gcCaptures();
		return captureId;
	}
	consumeCapture(captureId) {
		const pending = this.pendingCaptures.get(captureId);
		if (!pending) return null;
		this.pendingCaptures.delete(captureId);
		return pending;
	}
	/** Read a pending capture WITHOUT consuming it (admit-first flow: the
	
	* record must survive an admitImage failure so the phone's retry can still
	
	* route the photo to the waiting model tool). */
	peekCapture(captureId) {
		return this.pendingCaptures.get(captureId) ?? null;
	}
	gcCaptures() {
		const cutoff = Date.now() - this.captureTimeoutMs;
		for (const [id, p] of this.pendingCaptures) if (p.requestedAt < cutoff) {
			p.onFail?.("拍摄请求已超时");
			this.pendingCaptures.delete(id);
			if (!p.direct) this.broadcastToViews({
				type: "error",
				code: "CAPTURE_TIMEOUT",
				message: "拍摄请求已超时(手机未上传)"
			});
		}
	}
	/** captureId → abandon time: direct captures that timed out but whose photo
	
	* may STILL arrive. The upload handler drops those instead of injecting a
	
	* surprise photo into the user's composer/folder after the tool already
	
	* reported failure. */
	abandonedDirect = new Map();
	gcAbandonedDirect() {
		const cutoff = Date.now() - ABANDON_DIRECT_TTL_MS;
		for (const [id, at] of this.abandonedDirect) if (at < cutoff) this.abandonedDirect.delete(id);
	}
	/** True when this captureId belongs to a model-direct capture that already
	
	* timed out (its late photo must not fall into the capture mode). */
	isAbandonedDirect(captureId) {
		return this.abandonedDirect.has(captureId);
	}
	/**
	
	* Model tool: ask the ACTIVE phone to shoot and settle with the uploaded
	
	* photo. The photo bypasses the user-selected capture mode entirely — the
	
	* /upload handler calls onImage instead of routing to composer/folder.
	
	*/
	requestCaptureDirect(note, timeoutMs) {
		return new Promise((resolve$1) => {
			const active = this.activeCam();
			if (!active || active.ws.readyState !== active.ws.OPEN) {
				resolve$1({
					ok: false,
					reason: "没有已连接的手机"
				});
				return;
			}
			const captureId = randomUUID();
			let settled = false;
			const timer = setTimeout(() => {
				this.abandonedDirect.set(captureId, Date.now());
				finish({
					ok: false,
					reason: `拍照超时(手机未在 ${Math.round(timeoutMs / 1e3)} 秒内上传照片)`
				});
			}, timeoutMs);
			const finish = (r) => {
				if (settled) return;
				settled = true;
				clearTimeout(timer);
				this.pendingCaptures.delete(captureId);
				resolve$1(r);
			};
			this.requestCapture(captureId, note, {
				direct: true,
				onImage: (admitted) => finish({
					ok: true,
					admitted
				}),
				onFail: (reason) => finish({
					ok: false,
					reason
				})
			});
			if (!this.pendingCaptures.has(captureId)) {
				clearTimeout(timer);
				resolve$1({
					ok: false,
					reason: "没有已连接的手机"
				});
			}
		});
	}
	/**
	
	* Wait (≤ cap) for the ACTIVE phone's first identity message. A reconnected
	
	* phone starts with meta={} and appVersion rides the hello/app_info; judging
	
	* a version gate inside that window misreported "app too old" for perfectly
	
	* current builds (the exact bug this fixes). Callers re-read the active
	
	* camera AFTER this resolves — the active device may have switched mid-wait.
	
	*/
	async awaitHandshake(capMs = 1e3) {
		const deadline = Date.now() + capMs;
		for (;;) {
			const active = this.activeCam();
			if (!active || active.ws.readyState !== active.ws.OPEN) return;
			if (active.helloSeen) return;
			if (Date.now() >= deadline) return;
			await new Promise((r) => setTimeout(r, 50));
		}
	}
	/**
	
	* Model tool: park the active phone's camera into the idle state, or wake
	
	* it back up. Settles with the phone's camera_state receipt (or a timeout).
	
	* Old App builds (no appVersion in hello) never answer camera_idle/resume —
	
	* fail fast with an actionable reason instead of burning the 8s timeout.
	
	*/
	async requestCameraState(action, timeoutMs) {
		await this.awaitHandshake();
		return new Promise((resolve$1) => {
			const active = this.activeCam();
			if (!active || active.ws.readyState !== active.ws.OPEN || this.activeDeviceId === null) {
				resolve$1({
					ok: false,
					reason: "没有已连接的手机"
				});
				return;
			}
			if (!active.helloSeen) {
				resolve$1({
					ok: false,
					reason: "手机刚重连,连接握手尚未完成,请稍候重试(或在手机端打开预览)"
				});
				return;
			}
			if (active.meta.appVersion === void 0) {
				resolve$1({
					ok: false,
					reason: `手机 App 版本过旧(需 ≥ ${CAMSTATE_MIN_APP}),请先更新手机端`
				});
				return;
			}
			const reqId = randomUUID();
			const deviceId = this.activeDeviceId;
			let settled = false;
			const timer = setTimeout(() => finish({
				ok: false,
				reason: "手机未在时限内回执(可能不在前台或已断连)"
			}), timeoutMs);
			const finish = (r) => {
				if (settled) return;
				settled = true;
				clearTimeout(timer);
				this.cameraStateWaiters.delete(reqId);
				resolve$1(r);
			};
			this.cameraStateWaiters.set(reqId, {
				deviceId,
				settle: finish
			});
			this.sendControl(deviceId, {
				type: action,
				reqId
			});
		});
	}
	/**
	
	* Model tool: set / step / query the ACTIVE phone's zoom ratio. Settles with
	
	* the phone's zoom_result receipt (or a timeout). App builds before 1.1.2
	
	* have no camera_zoom branch at all — they would silently swallow the
	
	* command and burn the whole timeout, so fail fast with an upgrade hint
	
	* instead (undefined appVersion after a SEEN hello = pre-1.0.4 build; an
	
	* UNSEEN handshake is a reconnect gap and must not read as "too old").
	
	*/
	async requestZoom(params, timeoutMs) {
		await this.awaitHandshake();
		return new Promise((resolve$1) => {
			const active = this.activeCam();
			if (!active || active.ws.readyState !== active.ws.OPEN || this.activeDeviceId === null) {
				resolve$1({
					ok: false,
					reason: "没有已连接的手机"
				});
				return;
			}
			if (!active.helloSeen) {
				resolve$1({
					ok: false,
					reason: "手机刚重连,连接握手尚未完成,请稍候重试(或在手机端打开预览)"
				});
				return;
			}
			if (active.meta.appVersion === void 0 || !versionAtLeast(active.meta.appVersion, ZOOM_MIN_APP)) {
				resolve$1({
					ok: false,
					reason: `手机 App 版本过旧(变焦需 ≥ ${ZOOM_MIN_APP}),请先更新手机端`
				});
				return;
			}
			const reqId = randomUUID();
			const deviceId = this.activeDeviceId;
			let settled = false;
			const timer = setTimeout(() => finish({
				ok: false,
				reason: "手机未在时限内回执(可能不在前台或已断连)"
			}), timeoutMs);
			const finish = (r) => {
				if (settled) return;
				settled = true;
				clearTimeout(timer);
				this.zoomWaiters.delete(reqId);
				resolve$1(r);
			};
			this.zoomWaiters.set(reqId, {
				deviceId,
				settle: finish
			});
			this.sendControl(deviceId, {
				type: "camera_zoom",
				...params.factor !== void 0 ? { factor: params.factor } : {},
				...params.step !== void 0 ? { step: params.step } : {},
				reqId
			});
		});
	}
	/**
	
	* Model tool: switch the ACTIVE phone's front/back lens (lens given) or
	
	* query which lens is live (no lens). Settles with the phone's lens_result
	
	* receipt (or a timeout). App builds before 1.1.3 have no camera_lens
	
	* branch — same failure modes as zoom: handshake gap ≠ old build.
	
	*/
	async requestLens(params, timeoutMs) {
		await this.awaitHandshake();
		return new Promise((resolve$1) => {
			const active = this.activeCam();
			if (!active || active.ws.readyState !== active.ws.OPEN || this.activeDeviceId === null) {
				resolve$1({
					ok: false,
					reason: "没有已连接的手机"
				});
				return;
			}
			if (!active.helloSeen) {
				resolve$1({
					ok: false,
					reason: "手机刚重连,连接握手尚未完成,请稍候重试(或在手机端打开预览)"
				});
				return;
			}
			if (active.meta.appVersion === void 0 || !versionAtLeast(active.meta.appVersion, LENS_MIN_APP)) {
				resolve$1({
					ok: false,
					reason: `手机 App 版本过旧(镜头切换需 ≥ ${LENS_MIN_APP}),请先更新手机端`
				});
				return;
			}
			const reqId = randomUUID();
			const deviceId = this.activeDeviceId;
			let settled = false;
			const timer = setTimeout(() => finish({
				ok: false,
				reason: "手机未在时限内回执(可能不在前台或已断连)"
			}), timeoutMs);
			const finish = (r) => {
				if (settled) return;
				settled = true;
				clearTimeout(timer);
				this.lensWaiters.delete(reqId);
				resolve$1(r);
			};
			this.lensWaiters.set(reqId, {
				deviceId,
				settle: finish
			});
			this.sendControl(deviceId, {
				type: "camera_lens",
				...params.lens !== void 0 ? { lens: params.lens } : {},
				reqId
			});
		});
	}
	/**
	
	* Model tool: turn the ACTIVE phone's torch (flashlight) on/off (on given)
	
	* or query its state (on omitted). Settles with the phone's torch_result
	
	* receipt (or a timeout). App builds before 1.1.6 have no camera_torch
	
	* branch — same failure modes as zoom/lens: handshake gap ≠ old build.
	
	* Note the torch needs a live camera session: an idle camera answers
	
	* "相机未开启"; use phone_camera_resume to wake it first.
	
	*/
	async requestTorch(params, timeoutMs) {
		await this.awaitHandshake();
		return new Promise((resolve$1) => {
			const active = this.activeCam();
			if (!active || active.ws.readyState !== active.ws.OPEN || this.activeDeviceId === null) {
				resolve$1({
					ok: false,
					reason: "没有已连接的手机"
				});
				return;
			}
			if (!active.helloSeen) {
				resolve$1({
					ok: false,
					reason: "手机刚重连,连接握手尚未完成,请稍候重试(或在手机端打开预览)"
				});
				return;
			}
			if (active.meta.appVersion === void 0 || !versionAtLeast(active.meta.appVersion, TORCH_MIN_APP)) {
				resolve$1({
					ok: false,
					reason: `手机 App 版本过旧(手电筒需 ≥ ${TORCH_MIN_APP}),请先更新手机端`
				});
				return;
			}
			const reqId = randomUUID();
			const deviceId = this.activeDeviceId;
			let settled = false;
			const timer = setTimeout(() => finish({
				ok: false,
				reason: "手机未在时限内回执(可能不在前台或已断连)"
			}), timeoutMs);
			const finish = (r) => {
				if (settled) return;
				settled = true;
				clearTimeout(timer);
				this.torchWaiters.delete(reqId);
				resolve$1(r);
			};
			this.torchWaiters.set(reqId, {
				deviceId,
				settle: finish
			});
			this.sendControl(deviceId, {
				type: "camera_torch",
				...params.on !== void 0 ? { on: params.on } : {},
				reqId
			});
		});
	}
	broadcastToViews(msg) {
		const text = JSON.stringify(msg);
		for (const view of this.views) if (view.readyState === view.OPEN) view.send(text);
	}
	/** Send one control message to EVERY live phone uplink (settings mirror). */
	broadcastToDevices(msg) {
		const text = JSON.stringify(msg);
		for (const cam of this.cameras.values()) if (cam.ws.readyState === cam.ws.OPEN) cam.ws.send(text);
	}
	stats() {
		const active = this.activeCam();
		return {
			connected: this.cameras.size > 0,
			fps: active ? Math.round(active.measuredFps * 10) / 10 : 0,
			lastFrameAt: active?.lastFrameAt ?? 0,
			views: this.views.size,
			devices: this.cameras.size
		};
	}
};
function safeJson(text) {
	try {
		return JSON.parse(text);
	} catch {
		return null;
	}
}
function parseViewClient(text) {
	try {
		return JSON.parse(text);
	} catch {
		return null;
	}
}

//#endregion
//#region src/work/command-mode.ts
/**

* First-party command identities (mirrors the host's dsh-commands builtin

* table). inputMode is this bridge's composer-grammar classification of the

* command's own handler contract — read from the dsh command source, not

* guessed from the hint text:

* - plan's handler steers the trailing message into the session (`/plan <msg>`

*   = enter plan mode + prompt), so it is commandWithPrompt;

* - compact/export take no argument (export rejects a path), so they are

*   standalone — the phone must split `/compact 正文` instead of dropping 正文;

* - goal/feedback consume free-form text (`/goal <objective>`,

*   `/feedback <text>`), so they are commandText — the whole line must ride

*   commands.execute();

* - permission takes one STRUCTURED parameter (a preset name the phone picks

*   from its catalog), so it is parameter — free text is not a valid preset

*   and a mobile composer should not pass a typed body to it.

* The host catalog is third-party-open: a descriptor that matches neither a

* builtin definitionId nor a builtin name defaults to `parameter` (the

* conservative "keep passing the trailing text as command args" behavior).

*/
const BUILTIN_COMMAND_TOKENS = [
	{
		pkg: "@deepseek-ai/dsh-command-goal",
		en: "goal",
		zh: "目标",
		inputMode: "commandText"
	},
	{
		pkg: "@deepseek-ai/dsh-plan-mode",
		en: "plan",
		zh: "计划",
		inputMode: "commandWithPrompt"
	},
	{
		pkg: "@deepseek-ai/dsh-command-feedback",
		en: "feedback",
		zh: "反馈",
		inputMode: "commandText"
	},
	{
		pkg: "@deepseek-ai/dsh-command-compact",
		en: "compact",
		zh: "压缩",
		inputMode: "standalone"
	},
	{
		pkg: "@deepseek-ai/dsh-permission-presets",
		en: "permission",
		zh: "权限",
		inputMode: "parameter"
	},
	{
		pkg: "@deepseek-ai/dsh-session-log-export",
		en: "export",
		zh: "导出",
		inputMode: "standalone"
	}
];
const BUILTIN_INPUT_MODE_BY_PKG = new Map(BUILTIN_COMMAND_TOKENS.map((c) => [c.pkg, c.inputMode]));
const BUILTIN_INPUT_MODE_BY_NAME = new Map(BUILTIN_COMMAND_TOKENS.map((c) => [c.en, c.inputMode]));
/** Extra spellings (en+zh) selecting a first-party definition, for the phone UI. */
function commandAliases(descriptor) {
	const id = descriptor?.definitionId;
	if (typeof id !== "string") return [];
	const hit = BUILTIN_COMMAND_TOKENS.find((c) => c.pkg === id);
	return hit ? [hit.en, hit.zh] : [];
}
/**

* Resolve a typed token (canonical name, zh or en alias) against the agent's

* effective catalog — exact scoped names win, aliases only select their

* first-party definition (same precedence as the host's resolveCommand).

*/
function resolveCommandToken(token, descriptors) {
	const lower = token.toLowerCase();
	const exact = descriptors.find((d) => typeof d?.name === "string" && d.name === lower);
	if (exact) return exact;
	const hit = BUILTIN_COMMAND_TOKENS.find((c) => c.en === lower || c.zh === token);
	if (!hit) return void 0;
	return descriptors.find((d) => d?.definitionId === hit.pkg);
}
/**

* Composer-grammar classification for one host descriptor: definitionId wins

* (the stable plugin identity), the canonical name is the fallback for hosts

* that strip definitionId, and anything third-party defaults to `parameter`.

*/
function commandInputMode(descriptor) {
	const id = typeof descriptor?.definitionId === "string" ? descriptor.definitionId : "";
	const byPkg = BUILTIN_INPUT_MODE_BY_PKG.get(id);
	if (byPkg) return byPkg;
	const name = typeof descriptor?.name === "string" ? descriptor.name.toLowerCase() : "";
	return BUILTIN_INPUT_MODE_BY_NAME.get(name) ?? "parameter";
}
/**

* The 1.2.3 split plan for a standalone command carrying trailing text.

* `undefined` = no split (bare command, non-standalone, or whitespace-only

* body). The returned command is the CANONICAL name (aliases such as `/压缩`

* resolve to `/compact` before this runs).

*/
function standaloneSplitPlan(descriptor, rawInput) {
	if (commandInputMode(descriptor) !== "standalone") return void 0;
	const prompt = typeof rawInput === "string" ? rawInput.trim() : "";
	if (!prompt) return void 0;
	const name = typeof descriptor?.name === "string" ? descriptor.name.trim() : "";
	if (!name) return void 0;
	return {
		command: `/${name}`,
		prompt
	};
}

//#endregion
//#region src/work/command-attempts.ts
var CommandAttemptCache = class {
	entries = new Map();
	ttlMs;
	maxEntries;
	now;
	constructor(options) {
		this.ttlMs = options.ttlMs;
		this.maxEntries = options.maxEntries;
		this.now = options.now ?? Date.now;
	}
	get size() {
		return this.entries.size;
	}
	has(key) {
		return this.entries.has(key);
	}
	clear() {
		this.entries.clear();
	}
	/**
	
	* Run `run` once per key, or join/replay an existing attempt.
	
	* The returned promise never gains an extra rejection path from this cache
	
	* (bookkeeping handlers are attached without replacing `run`'s outcome).
	
	*/
	async run(key, run) {
		const now = this.now();
		this.prune(now);
		const existing = this.entries.get(key);
		if (existing) return existing.outcome;
		const outcome = Promise.resolve().then(run);
		const entry = { outcome };
		this.entries.set(key, entry);
		outcome.then((value) => {
			if (value?.ok === true) {
				const settledAt = this.now();
				entry.completedAt = settledAt;
				this.prune(settledAt);
				this.enforceCap();
				return;
			}
			if (this.entries.get(key) === entry) this.entries.delete(key);
		}, () => {
			if (this.entries.get(key) === entry) this.entries.delete(key);
		});
		this.enforceCap();
		return outcome;
	}
	/** Drop settled successes older than the replay window. */
	prune(now) {
		for (const [key, entry] of this.entries) if (entry.completedAt !== void 0 && now - entry.completedAt > this.ttlMs) this.entries.delete(key);
	}
	/** Evict the oldest settled successes; never an in-flight attempt. */
	enforceCap() {
		if (this.entries.size <= this.maxEntries) return;
		for (const [key, entry] of this.entries) {
			if (this.entries.size <= this.maxEntries) return;
			if (entry.completedAt !== void 0) this.entries.delete(key);
		}
	}
};

//#endregion
//#region src/work/workspace-rows.ts
/** Physical directory of one workspace row, or undefined when unrecognizable. */
function workspaceRowDirectory(row, envs) {
	if (typeof row?.path === "string" && row.path) return row.path;
	if (row?.defaultEnvironmentId !== void 0 && row.defaultEnvironmentId !== null && envs) {
		try {
			if (typeof envs.mainDirectory === "function") {
				const p = envs.mainDirectory(row.defaultEnvironmentId);
				if (typeof p === "string" && p) return p;
			}
		} catch {}
		try {
			if (typeof envs.get === "function") {
				const p = envs.get(row.defaultEnvironmentId)?.resources?.[0]?.path;
				if (typeof p === "string" && p) return p;
			}
		} catch {}
	}
	return void 0;
}
/**
* Convert raw registry rows (either generation) into wire rows + a
* sessionId → workspaceId membership map (0.4.0+ only; older rows omit
* `sessionIds`, leaving the map empty so the phone falls back to cwd).
*/
function workspaceRowsFromList(rows, envs) {
	const out = [];
	const bySession = new Map();
	let skipped = 0;
	for (const r of rows) {
		const wid = String(r?.id ?? "").trim();
		const path = workspaceRowDirectory(r, envs);
		if (!wid || typeof path !== "string" || !path) {
			skipped++;
			continue;
		}
		const title = typeof r?.title === "string" && r.title.trim() ? r.title.trim() : void 0;
		out.push({
			workspaceId: wid,
			path,
			...title !== void 0 ? { title } : {}
		});
		if (Array.isArray(r?.sessionIds)) for (const sid of r.sessionIds) {
			const s = String(sid ?? "").trim();
			if (s) bySession.set(s, wid);
		}
	}
	return {
		rows: out,
		bySession,
		skipped
	};
}

//#endregion
//#region src/work/bridge.ts
/**

* Filter out prompt-injection and context events (runtime-context, time-context,

* skill-catalog, system/developer prompts, model-selection notices, etc.).

* Dropped both at snapshot delivery and live echo to save bandwidth and keep

* the phone timeline focused strictly on human/agent dialogue and tool results.

*/
function isContextInjectionEvent(ev) {
	if (!ev || typeof ev !== "object") return false;
	const type = ev.type;
	if (type === "system/message" || type === "developer/message") return true;
	if (type === "user/message") {
		const data = ev.data ?? ev.message ?? ev;
		const msg = data.message ?? data;
		const source = msg?.source ?? data?.source;
		if (source && typeof source === "object") {
			const kind = source.kind;
			if (kind && kind !== "user") return true;
		}
	}
	return false;
}
/**

* Strip the PTC program body (`code`) from a `cua_run_code` call's arguments

* before they ride to the phone: the code block embeds every nested CUA

* command and its parameters (often kilobytes), while the phone row only

* needs the human `description` (the nested-call count rides separately as

* ptcCount). Other tools pass through untouched.

*/
function sanitizeToolArguments(name, args) {
	if (name !== "cua_run_code") return args;
	let obj = args;
	if (typeof args === "string") try {
		obj = JSON.parse(args);
	} catch {
		return args;
	}
	if (!obj || typeof obj !== "object" || Array.isArray(obj)) return args;
	const rec = obj;
	if (!("code" in rec)) return args;
	const { code: _code,...rest } = rec;
	return typeof args === "string" ? JSON.stringify(rest) : rest;
}
/**

* Shape the durable event list before it rides to the phone (snapshots and

* history pages):

* - drop context-injection events (isContextInjectionEvent);

* - drop PTC dispatch detail events (`tool/ptc-dispatch` / `-start`): a

*   `cua_run_code` turn can emit hundreds of nested sub-calls — the phone only

*   renders the root tool row;

* - annotate each root `tool/call` with `ptcCount` (how many nested PTC

*   dispatches ran under it) and strip the `cua_run_code` program body from

*   its arguments, on a COPY — never mutating the raw journal rows.

* - trim model-stream replay payloads the phone never reads: `data.stream`

*   on `assistant/message` / `assistant/attempt` (dsh 0.4.0 journals the

*   complete streamed chunk list there — ~45% of the session bytes in a real

*   0.4.0-rc.1 session) and `message.source.replayState` (provider replay

*   bookkeeping), again on a COPY.

*/
function prepareOutgoingEvents(events) {
	if (!Array.isArray(events)) return [];
	const counts = new Map();
	for (const ev of events) {
		if (ev?.type !== "tool/ptc-dispatch-start") continue;
		const rootCallId = ev?.data?.rootCallId;
		if (typeof rootCallId === "string" && rootCallId) counts.set(rootCallId, (counts.get(rootCallId) ?? 0) + 1);
	}
	const out = [];
	for (const ev of events) {
		if (isContextInjectionEvent(ev)) continue;
		if (ev?.type === "tool/ptc-dispatch" || ev?.type === "tool/ptc-dispatch-start") continue;
		if (ev?.type === "tool/call") {
			const name = typeof ev?.data?.name === "string" ? ev.data.name : "";
			const sanitized = sanitizeToolArguments(name, ev?.data?.arguments);
			const callId = ev?.data?.callId;
			const n = typeof callId === "string" ? counts.get(callId) : void 0;
			const hasPtc = !!n && n > 0;
			if (sanitized !== ev?.data?.arguments || hasPtc) {
				out.push({
					...ev,
					data: {
						...ev.data,
						...sanitized !== ev?.data?.arguments ? { arguments: sanitized } : {},
						...hasPtc ? { ptcCount: n } : {}
					}
				});
				continue;
			}
		}
		const d = ev?.data;
		if (d && typeof d === "object") {
			const hasStream = (ev?.type === "assistant/message" || ev?.type === "assistant/attempt") && "stream" in d;
			const src = d?.message?.source;
			const hasReplay = src && typeof src === "object" && "replayState" in src;
			if (hasStream || hasReplay) {
				const { stream: _stream,...restData } = d;
				let nextData = restData;
				if (hasReplay) {
					const { replayState: _replayState,...restSrc } = src;
					nextData = {
						...restData,
						message: {
							...d.message,
							source: restSrc
						}
					};
				}
				out.push({
					...ev,
					data: nextData
				});
				continue;
			}
		}
		out.push(ev);
	}
	return out;
}
/**

* Containment test for the file routes. On Windows the comparison must ignore

* case: models routinely print `c:\users\...` while `resolve(cwd)` keeps the

* on-disk casing, so a case-sensitive startsWith would refuse a file that is

* plainly inside the workspace. (realpath() returns the real casing on both

* sides, but the literal pre-check runs before that.)

*/
function isInsideDir(base, abs) {
	if (abs === base) return true;
	const norm = (p) => process.platform === "win32" ? p.toLowerCase() : p;
	return norm(abs).startsWith(norm(base) + sep);
}
/**

* Directory names the recursive file search never descends into. These are

* VCS/tooling trees: including them would drown real results in vendored code

* and make the "download all" batch pull half a build directory over the LAN.

* Match is by exact directory name at any depth.

*/
const FILE_SEARCH_IGNORED = new Set([
	".git",
	".svn",
	".hg",
	"node_modules",
	"dist",
	"build",
	"out",
	"target",
	".next",
	".nuxt",
	".cache",
	".turbo",
	".gradle",
	".idea",
	".vscode",
	".venv",
	"venv",
	"__pycache__",
	".dsh",
	".pytest_cache",
	".mypy_cache"
]);
/**

* Static fallback directory when the host exposes no CommandRuntime service

*  (still names the six first-party commands so the phone UI stays usable). */
const FALLBACK_COMMANDS = BUILTIN_COMMAND_TOKENS.map((c) => ({
	name: c.en,
	aliases: [c.en, c.zh],
	inputMode: c.inputMode
}));
/**

* Events we tap. Verified against dsh-agent 0.2.x runtime-types: the LIVE

* event surface is the agent layer (durable session events do NOT hit the

* cordis bus). Waterfall events (approval/request etc.) are DELIBERATELY

* absent — the desktop keeps answering approvals, we only poll state() for

* pendingInput visibility.

*/
const TAPPED_EVENTS = [
	"agent/created",
	"agent/disposed",
	"agent/status",
	"agent/inbox/inserted",
	"agent/inbox/claimed",
	"agent/inbox/discarded",
	"agent/assistant-stream",
	"agent/error"
];
/**

* Tool-layer live taps, registered SEPARATELY from TAPPED_EVENTS because

* both carry two handler parameters. Verified against dsh-tools

* events.ts/docs (tools.md event catalog):

* - `tools/pre-execute` (waterfall): (exec, next) — we observe and MUST

*   return next() to keep dispatching; a plugin-level listener sees every

*   agent's calls (same posture as the master-switch tap in index.ts).

* - `tools/result` (plain emit): (exec, result), frozen & lossless-JSON;

*   listener failures are contained by the tools service.

*

* Why: durable tool/call|tool/result events never hit the cordis bus, so a

* running turn used to show NO tool rows on the phone until it ended (tail

* refresh on running:false). The phone already renders the durable shapes —

* we forward these as seq:-1 session_events in exactly those shapes.

*/
const TOOL_RESULT_EVENT = "tools/result";
const TOOL_PRE_EVENT = "tools/pre-execute";
/** Extract the session id from an agent payload defensively. */
function agentSessionId(agent) {
	const sid = agent?.session?.sessionId ?? agent?.session?.id ?? agent?.sessionId;
	return typeof sid === "string" && sid ? sid : null;
}
/**

* 1.2.3: opaque client-side split-group id (command + trailing prompt sent as

* two work_sends). Trimmed and length-capped, never used for host dedupe.

*/
function clientGroupIdOf(msg) {
	const id = msg?.clientGroupId;
	return typeof id === "string" && id.trim() ? id.trim().slice(0, 128) : void 0;
}
/**

* 1.2.6: project one inbox message's content blocks into the wire shape the

* phone renders. Text blocks are concatenated verbatim; attachments carry only

* their durable ref (the App re-reads pixels through `attachment_read`).

*/
function queueContentParts(content) {
	const texts = [];
	const images = [];
	const files = [];
	if (Array.isArray(content)) for (const raw of content) {
		if (!raw || typeof raw !== "object") continue;
		const block = raw;
		if (block.type === "text" && typeof block.text === "string") {
			texts.push(block.text);
			continue;
		}
		const attachment = block.attachment;
		if (!attachment || typeof attachment !== "object") continue;
		const attachmentId = typeof attachment.attachmentId === "string" ? attachment.attachmentId : "";
		if (!attachmentId) continue;
		if (block.type === "image") {
			const image = { attachmentId };
			if (typeof attachment.mediaType === "string" && attachment.mediaType) image.mediaType = attachment.mediaType;
			if (typeof attachment.bytes === "number" && Number.isFinite(attachment.bytes)) image.bytes = attachment.bytes;
			if (typeof attachment.width === "number" && Number.isFinite(attachment.width)) image.width = attachment.width;
			if (typeof attachment.height === "number" && Number.isFinite(attachment.height)) image.height = attachment.height;
			if (typeof attachment.name === "string" && attachment.name) image.name = attachment.name;
			images.push(image);
		} else if (block.type === "file") {
			const name = typeof attachment.name === "string" && attachment.name ? attachment.name : "文件";
			const file = {
				attachmentId,
				name
			};
			if (typeof attachment.bytes === "number" && Number.isFinite(attachment.bytes)) file.bytes = attachment.bytes;
			files.push(file);
		}
	}
	return {
		text: texts.join(""),
		images,
		files
	};
}
/** Single-line preview for the queue dock: text plus `[图片]`/`[文件]` tags. */
function queuePreview(text, imageCount, fileCount) {
	const flat = text.replace(/\s+/g, " ").trim();
	const tags = [...Array.from({ length: imageCount }, () => "[图片]"), ...Array.from({ length: fileCount }, () => "[文件]")];
	const joined = [flat, ...tags].filter(Boolean).join(" ");
	if (!joined) return "";
	return joined.length > 80 ? `${joined.slice(0, 79)}…` : joined;
}
/**

* 1.2.6: replace the first text block of a pending message (or append one when

* the message carried none), keeping every image/file block untouched.

*/
function mergeQueueText(content, text) {
	const blocks = Array.isArray(content) ? content.filter((b) => !!b && typeof b === "object") : [];
	const next = blocks.map((b) => ({ ...b }));
	const index = next.findIndex((b) => b.type === "text");
	if (index >= 0) next[index] = {
		...next[index],
		type: "text",
		text
	};
	else next.push({
		type: "text",
		text
	});
	return next;
}
/**

* Map one dsh inbox message to a phone queue row. Only `source.kind === "user"`

* entries are user prompts — runtime-context/notice injections are dropped.

*/
function queueItemFromMessage(message, placement) {
	const id = typeof message?.id === "string" ? message.id : "";
	if (!id) return null;
	const source = message?.source;
	if (!source || typeof source !== "object" || source.kind !== "user") return null;
	const { text, images, files } = queueContentParts(message?.content);
	const item = {
		id,
		placement,
		text,
		preview: queuePreview(text, images.length, files.length),
		images,
		files,
		editable: true
	};
	if (typeof source.rpcId === "string" && source.rpcId) item.requestId = source.rpcId;
	return item;
}
/**

* Human-readable ack copy for a sessionController.resolveAgent failure. dsh

* failures are discriminated by their stable code (never by instanceof):

* session/not-found | session/agent-busy | session/writer-held |

* gateway/internal. Unknown shapes still produce a non-empty reason.

*/
function commandResolveFailureReason(error) {
	const code = typeof error?.code === "string" ? error.code : "";
	const message = typeof error?.message === "string" && error.message ? error.message : String(error ?? "");
	switch (code) {
		case "session/not-found": return "会话不存在(可能已被删除)";
		case "session/agent-busy": return "会话正被其他窗口占用(请在电脑端关闭后重试)";
		case "session/writer-held": return "会话正被其他窗口写入(请在电脑端退出该会话后重试)";
		case "gateway/internal": return `会话恢复失败: ${message.slice(0, 160)}`;
		default: return message && message !== "undefined" ? `会话恢复失败: ${message.slice(0, 160)}` : "会话恢复失败(未知原因)";
	}
}
const APPROVAL_POLL_MS = 5e3;
/**

* Mock mode (dev.js smoke tests only, gated by LENS_MOCK_WORK=1): serves

* fabricated sessions/events/streams so the phone UI can be exercised end to

* end without a live dsh host. Never active in production — the env var is

* only ever set by the standalone dev receiver.

*/
const MOCK = process.env.LENS_MOCK_WORK === "1";
const CLIENT_SILENCE_MS = 9e4;
const SESSION_LIST_DEBOUNCE_MS = 300;
/** permission_changed live-broadcast debounce (需求2): preset switches append

*  three events in a burst (permission/preset + sandbox/mode + approval/policy)

*  — one re-read after the burst settles, never three. */
const PERMISSION_BROADCAST_DEBOUNCE_MS = 120;
/** 1.2.6: pending-queue push debounce. A turn boundary mutates the inbox in

*  bursts (steering splice + claim + insert), so one re-read per burst keeps

*  the phone's dock fresh without frame spam. 60ms sits in the app's 40-80ms

*  perceptual window and stays shorter than one stream chunk batch. */
const QUEUE_PUSH_DEBOUNCE_MS = 60;
/**

* UI-presence freshness for the work_devices list (contract frame 1): 25s =

* 2.5× the app's 10s ping, same doctrine as hub.ts OFFLINE_SILENCE_MS — ONE

* lost ping (worst-case inbound gap 20s) must never trip it. The judged value

* is WorkClient.lastSeenAt (the per-frame heartbeat on THIS connection table,

* NOT the devices.json field of the same name). The three existing parameters

* keep their own jobs (recheck-6): hub.ts 25s = camera preview UI, the app's

* 30s _halfOpenAfter = app-side self-heal, and CLIENT_SILENCE_MS above still

* owns the actual eviction — this constant only corrects the UI semantics.

*/
const PRESENCE_FRESH_MS = 25e3;
var WorkBridge = class WorkBridge {
	clients = new Set();
	wired = false;
	disposers = [];
	/** 需求2: per-session permission_changed debounce timers (teardown-cleared). */
	permissionBroadcastTimers = new Map();
	/** 需求5: per-parent debounce timers for `subagents` pushes (teardown-cleared). */
	subagentPushTimers = new Map();
	/** 1.2.6: per-session debounce timers for `queue_state` pushes (teardown-cleared). */
	queuePushTimers = new Map();
	/** 1.2.6: host-monotonic queue revision per session (bumped only on a real
	
	*  change, so every mutation does not force a rebase in the App). */
	queueRevisions = new Map();
	/** 1.2.6: last serialized queue payload per session (change detection for
	
	*  the revision counter). */
	queueSnapshots = new Map();
	/** 需求5: child session id → parent session id (from subagent/start) so an
	
	*  `agent/status` flip on a child can be routed to the parent's directory. */
	subagentParents = new Map();
	/** rootCallId → count of nested PTC sub-calls (`cua` under `cua_run_code`,
	
	*  dsh 0.3.0) observed since the root's pre-execute; folded into the root
	
	*  tool/result echo as ptcCount and deleted on root result. */
	ptcChildCounts = new Map();
	/** sessionController service (lazily probed; null = not available yet). */
	sc = null;
	/** Which service name the probe resolved the controller under. */
	scServiceName = null;
	probeLogged = false;
	/** sessionId → (approvalId → meta) mirror of pending approvals. */
	pendingApprovals = new Map();
	/**
	
	* Interactive requests (approval / question) waiting on the phone leg, by
	
	* request id. The waterfall answerer HOLDS its promise until either the
	
	* phone answers, the desktop's remote answerer (raced via next()) settles,
	
	* or the fallback timer fires. First valid answer wins; the loser's card is
	
	* torn down by an approval_resolved broadcast — a late tap on a torn-down
	
	* card resolves nothing (AGENTS.md #22 semantics, user-confirmed).
	
	*/
	pendingInteractions = new Map();
	/**
	
	* 需求4: cards parked here after their answer window FULLY closed (the
	
	* 5-minute hold + 30-minute grace are over, or in legacy hosts the 5-minute
	
	* hold). A phone that subscribes afterwards still gets the card's CONTENT —
	
	* replayed as the same approval_request frame stamped answerable:false
	
	* (read-only; answerInteraction refuses the id). Entries die at expiresAt
	
	* (EXPIRED_RETENTION_MS after parking, pruned by pollPendingInput) or
	
	* earlier when finish()/teardown clears them.
	
	*/
	expiredInteractions = new Map();
	/** sessionId → working directory (learned from readSession / snapshots). */
	cwdCache = new Map();
	sessionListTimer = null;
	/** Serialized device rows of the last work_devices broadcast (flip detect —
	
	*  the 10s presence timer only broadcasts on an actual change). */
	lastDevicesSnapshot = "";
	presenceTimer = null;
	/** Per-session text-delta micro-batch (lane-07 P3): chunk frames carry
	
	*  ~150-200B of envelope for a few bytes of payload; a 40ms batch cuts the
	
	*  frame count 5-20×. start/end/non-text frames flush and pass through. */
	streamBatches = new Map();
	/**
	
	* 1.2.3: short-lived command-attempt dedupe. commands.execute() mints its own
	
	* commandId (no host-level requestId idempotency), so a phone retry reusing
	
	* the same requestId used to run /compact (or any side-effecting command)
	
	* twice. Entries exist ONLY for attempts that actually reached
	
	* commands.execute — parameter validation and the standalone split refusal
	
	* are never cached (the App resends the bare command with the same requestId
	
	* after a split, and a stale refusal must not block it).
	
	* Key = sessionId + requestId + normalized line. In-flight attempts share one
	
	* promise; settled SUCCESSES replay for COMMAND_ATTEMPT_TTL_MS, settled
	
	* FAILURES are dropped on settle so an explicit retry can execute again
	
	* (see command-attempts.ts).
	
	*/
	commandAttempts;
	/** When awaitController last exhausted its probe loop: probe retry is then
	
	*  cached for CONTROLLER_PROBE_TTL_MS instead of re-spinning a full 5s loop
	
	*  on every poll/list against a host that simply lacks the controller. */
	controllerProbeFailedAt = 0;
	constructor(ctx, settings, log, version) {
		this.ctx = ctx;
		this.settings = settings;
		this.log = log;
		this.version = version;
		this.commandAttempts = new CommandAttemptCache({
			ttlMs: WorkBridge.COMMAND_ATTEMPT_TTL_MS,
			maxEntries: WorkBridge.COMMAND_ATTEMPT_MAX
		});
	}
	enabled() {
		return MOCK || this.settings.get().workBetaEnabled === true;
	}
	dispose() {
		this.teardown();
		for (const t of this.mockStreams.values()) clearInterval(t);
		this.mockStreams.clear();
		this.mockQueues.clear();
		for (const c of this.clients) try {
			c.ws.close(1e3, "server-dispose");
		} catch {}
		this.clients.clear();
		if (this.sessionListTimer) clearTimeout(this.sessionListTimer);
		this.sessionListTimer = null;
		if (this.presenceTimer) {
			clearInterval(this.presenceTimer);
			this.presenceTimer = null;
		}
	}
	/**
	
	* React to the settings switch. Turning OFF tears the taps down and closes
	
	* every work client — nothing keeps listening on the host side.
	
	*/
	setEnabled(on) {
		if (on) {
			this.ensureWiring();
			for (const c of this.clients) this.sendHello(c);
			return;
		}
		this.teardown();
		for (const c of [...this.clients]) try {
			c.ws.close(4003, "work-beta-disabled");
		} catch {}
		this.clients.clear();
		this.log("info", "work beta disabled — taps removed, clients closed");
	}
	/**
	
	* Attach one work client. `device` carries the upgrade's authenticated
	
	* record ({deviceId, name}) — the http upgrade side owns passing it (same
	
	* posture as the camera channel's hub.attachCamera); loopback debug links
	
	* pass undefined and fall back to the placeholder identity below.
	
	*/
	attachClient(ws, device) {
		if (!this.enabled()) {
			try {
				ws.close(4003, "work-beta-disabled");
			} catch {}
			return;
		}
		const client = {
			ws,
			sessionId: null,
			lastSeenAt: Date.now(),
			deviceId: device?.deviceId ?? "",
			deviceName: device?.name ?? "本机调试"
		};
		this.clients.add(client);
		this.ensureWiring();
		ws.on("close", () => {
			client.searchAbort?.abort();
			this.clients.delete(client);
			this.pushDeviceList();
		});
		ws.on("error", (err) => {
			this.log("warn", `work ws error: ${String(err)}`);
		});
		ws.on("pong", () => {
			client.lastSeenAt = Date.now();
		});
		ws.on("message", (data, isBinary) => {
			client.lastSeenAt = Date.now();
			if (isBinary) return;
			let msg = null;
			try {
				msg = JSON.parse(data.toString("utf8"));
			} catch {
				return;
			}
			this.onClientMessage(client, msg);
		});
		this.sendHello(client);
		this.pushSessionList();
		this.pushDeviceList();
		this.log("info", `work client attached (${this.clients.size} online)`);
	}
	/** Called from the shared 20s heartbeat: evict silent clients. */
	pingAll() {
		const now = Date.now();
		for (const c of [...this.clients]) {
			if (c.ws.readyState !== c.ws.OPEN) continue;
			if (now - c.lastSeenAt > CLIENT_SILENCE_MS) {
				this.log("warn", "work client silent — terminating (half-open guard)");
				try {
					c.ws.terminate();
				} catch {}
				this.clients.delete(c);
				continue;
			}
			try {
				c.ws.ping();
			} catch {}
		}
	}
	clientCount() {
		return this.clients.size;
	}
	/** Device rows for the work_devices broadcast: deduped per deviceId (a
	
	*  half-open stale connection plus its reconnect can coexist briefly — the
	
	*  freshest heartbeat wins), online = ws OPEN + lastSeenAt fresh. */
	snapshotDevices() {
		const now = Date.now();
		const byDevice = new Map();
		for (const c of this.clients) {
			const prev = byDevice.get(c.deviceId);
			if (!prev || c.lastSeenAt > prev.lastSeenAt) byDevice.set(c.deviceId, c);
		}
		const rows = [];
		for (const c of byDevice.values()) rows.push({
			deviceId: c.deviceId,
			name: c.deviceName,
			deviceName: c.deviceName,
			sessionId: c.sessionId,
			cwd: c.sessionId ? this.cwdCache.get(c.sessionId) ?? null : null,
			online: c.ws.readyState === c.ws.OPEN && now - c.lastSeenAt < PRESENCE_FRESH_MS,
			lastSeenAt: c.lastSeenAt
		});
		return rows;
	}
	/** Broadcast the device list, flip-driven: an unchanged snapshot sends
	
	*  nothing (the 10s presence timer recomputes; attach/close/subscribe push
	
	*  eagerly). The phone consumes it for the device card; a frozen link goes
	
	*  online:false but STAYS in the list until the 90s eviction removes it. */
	pushDeviceList() {
		let snap;
		try {
			snap = JSON.stringify(this.snapshotDevices());
		} catch {
			return;
		}
		if (snap === this.lastDevicesSnapshot) return;
		this.lastDevicesSnapshot = snap;
		this.broadcast({
			type: "work_devices",
			devices: JSON.parse(snap)
		});
	}
	/**
	
	* Subscribe to host events + grab the sessionController. Idempotent, lazy:
	
	* nothing here runs while the beta switch is off.
	
	*/
	ensureWiring() {
		if (this.wired) return;
		this.wired = true;
		const ctx = this.ctx;
		if (!this.probeLogged) {
			this.probeLogged = true;
			try {
				const keys = Object.keys(ctx).filter((k) => typeof ctx[k] !== "function" || [
					"sessionController",
					"sessionQuery",
					"workspaceFiles",
					"agents",
					"sessions",
					"approval"
				].includes(k));
				this.log("info", `work probe: ctx services = ${keys.join(",")}`);
			} catch {}
		}
		this.probeSessionController();
		const on = (name, handler) => {
			try {
				const d = ctx.on?.(name, (payload) => {
					if (!this.enabled()) return;
					try {
						handler(payload);
					} catch (error) {
						this.log("warn", `work tap ${name} handler failed: ${String(error)}`);
					}
				});
				if (typeof d === "function") this.disposers.push(d);
			} catch (error) {
				this.log("warn", `work tap ${name} unavailable: ${String(error)}`);
			}
		};
		for (const name of TAPPED_EVENTS) on(name, (payload) => this.routeHostEvent(name, payload));
		try {
			let pending = null;
			const disarm = ctx.on?.("commands/change", () => {
				if (!this.enabled() || pending !== null) return;
				pending = setTimeout(() => {
					pending = null;
					if (!this.enabled()) return;
					this.broadcast({ type: "commands_changed" });
				}, SESSION_LIST_DEBOUNCE_MS);
				const unref = pending.unref;
				if (typeof unref === "function") unref.call(pending);
			});
			if (typeof disarm === "function") this.disposers.push(disarm);
			this.disposers.push(() => {
				if (pending !== null) clearTimeout(pending);
			});
		} catch (error) {
			this.log("warn", `work tap commands/change unavailable: ${String(error)}`);
		}
		try {
			const dPre = ctx.on?.(TOOL_PRE_EVENT, (exec, next) => {
				if (this.enabled()) try {
					const rootCallId = typeof exec?.rootCallId === "string" && exec.rootCallId ? exec.rootCallId : "";
					const isNested = !!exec?.parent || rootCallId !== "" && rootCallId !== exec.callId;
					if (isNested) {
						if (rootCallId) this.ptcChildCounts.set(rootCallId, (this.ptcChildCounts.get(rootCallId) ?? 0) + 1);
					} else {
						this.ptcChildCounts.delete(exec.callId);
						const sid = agentSessionId(exec?.agent);
						if (sid) this.forward(sid, {
							type: "session_event",
							sessionId: sid,
							event: {
								type: "tool/call",
								seq: -1,
								time: Date.now(),
								data: {
									callId: exec.callId,
									name: exec.name,
									arguments: sanitizeToolArguments(exec.name, exec.arguments)
								}
							}
						});
					}
				} catch (error) {
					this.log("warn", `work tool/call forward failed: ${String(error)}`);
				}
				return next();
			});
			if (typeof dPre === "function") this.disposers.push(dPre);
		} catch (error) {
			this.log("warn", `work tap ${TOOL_PRE_EVENT} unavailable: ${String(error)}`);
		}
		try {
			const dRes = ctx.on?.(TOOL_RESULT_EVENT, (exec, result) => {
				if (!this.enabled()) return;
				try {
					const rootCallId = typeof exec?.rootCallId === "string" && exec.rootCallId ? exec.rootCallId : "";
					const isNested = !!exec?.parent || rootCallId !== "" && rootCallId !== exec.callId;
					if (isNested) return;
					const ptcCount = this.ptcChildCounts.get(exec.callId) ?? 0;
					this.ptcChildCounts.delete(exec.callId);
					const sid = agentSessionId(exec?.agent);
					if (!sid) return;
					const failed = result?.isError === true;
					this.forward(sid, {
						type: "session_event",
						sessionId: sid,
						event: {
							type: "tool/result",
							seq: -1,
							time: Date.now(),
							data: {
								callId: exec.callId,
								message: {
									role: "tool",
									source: {
										kind: "tool",
										callId: exec.callId
									},
									toolCallId: exec.callId,
									content: Array.isArray(result?.content) ? result.content : [],
									isError: failed
								},
								...failed ? { error: result.error } : {},
								...ptcCount > 0 ? { ptcCount } : {}
							}
						}
					});
				} catch (error) {
					this.log("warn", `work tool/result forward failed: ${String(error)}`);
				}
			});
			if (typeof dRes === "function") this.disposers.push(dRes);
		} catch (error) {
			this.log("warn", `work tap ${TOOL_RESULT_EVENT} unavailable: ${String(error)}`);
		}
		for (const eventName of ["subagent/start", "subagent/end"]) try {
			const dSub = ctx.on?.(eventName, (info, second) => {
				if (!this.enabled()) return;
				try {
					const { parent, child } = this.subagentPairFromEvent(info, second);
					if (parent && child) this.subagentParents.set(child, parent);
					const target = parent ?? (child ? this.subagentParents.get(child) : void 0);
					if (target) this.scheduleSubagentsPush(target);
				} catch (error) {
					this.log("warn", `work tap ${eventName} handler failed: ${String(error)}`);
				}
			});
			if (typeof dSub === "function") this.disposers.push(dSub);
		} catch (error) {
			this.log("warn", `work tap ${eventName} unavailable: ${String(error)}`);
		}
		on("commands/change", () => {
			for (const c of this.clients) this.sendTo(c, { type: "commands_changed" });
		});
		for (const event of ["skills/change", "agent-preset/selected"]) on(event, () => {
			for (const c of this.clients) this.sendTo(c, { type: "commands_changed" });
		});
		try {
			const dPerm = ctx.on?.("session/event", (session, event) => {
				if (!this.enabled()) return;
				try {
					const type = event?.type;
					const sid = session?.sessionId ?? session?.id;
					if (type === "turn/end") {
						if (typeof sid !== "string" || !sid || !this.hasSubscriber(sid)) return;
						this.flushStreamBatch(sid);
						this.forward(sid, {
							type: "session_tail_done",
							sessionId: sid,
							...typeof event?.data?.turn === "number" ? { turn: event.data.turn } : {},
							...typeof event?.seq === "number" ? { endSeq: event.seq } : {}
						});
						return;
					}
					if (type !== "permission/preset" && type !== "sandbox/mode" && type !== "approval/policy") {
						if (type === "agent/inbox/spliced" && typeof sid === "string" && sid && this.hasSubscriber(sid)) this.scheduleQueuePush(sid);
						return;
					}
					if (typeof sid !== "string" || !sid) return;
					if (!this.hasSubscriber(sid)) return;
					this.schedulePermissionBroadcast(sid);
				} catch (error) {
					this.log("warn", `work permission tap handler failed: ${String(error)}`);
				}
			});
			if (typeof dPerm === "function") this.disposers.push(dPerm);
		} catch (error) {
			this.log("warn", `work tap session/event unavailable: ${String(error)}`);
		}
		on("workspace/session-archived", () => this.scheduleSessionListRefresh());
		on("workspace/session-unarchiving", (payload) => {
			this.scheduleSessionListRefresh();
			const sid = this.sessionIdFromTapPayload(payload);
			if (sid) this.forward(sid, {
				type: "session_unarchived",
				sessionId: sid
			});
			else this.logOnce("workspace/session-unarchiving tap carried no usable sessionId — banner clear relies on the phone-side list diff");
		});
		on("domain/changed", (change) => {
			if (change?.domain !== "workspace") return;
			if (change.table !== "workspaces" && change.table !== "") return;
			this.scheduleSessionListRefresh();
		});
		const poll = setInterval(() => void this.pollPendingInput(), APPROVAL_POLL_MS);
		this.disposers.push(() => clearInterval(poll));
		for (const evt of ["approval/request", "user-questions/request"]) try {
			const kind = evt === "approval/request" ? "approval" : "question";
			const d = ctx.on?.(evt, (req, next) => this.raceInteraction(kind, req, next), { prepend: true });
			if (typeof d === "function") this.disposers.push(d);
			this.log("info", `work answerer armed: ${evt} (prepend)`);
		} catch (error) {
			this.log("warn", `work tap ${evt} unavailable: ${String(error)}`);
		}
		this.log("info", `work beta wired (${TAPPED_EVENTS.join(", ")})`);
		if (!this.presenceTimer) {
			this.presenceTimer = setInterval(() => {
				if (!this.enabled() || this.clients.size === 0) return;
				this.pushDeviceList();
			}, 1e4);
			if (typeof this.presenceTimer.unref === "function") this.presenceTimer.unref();
		}
	}
	/** Defensive sessionId extraction from workspace tap payloads (shape
	
	*  unverified on this host build — lane-02 §5.2). */
	sessionIdFromTapPayload(payload) {
		const p = payload;
		if (!p || typeof p !== "object") return null;
		for (const c of [
			p.sessionId,
			p.session?.sessionId,
			p.session?.id,
			p.id
		]) if (typeof c === "string" && c) return c;
		return null;
	}
	/** Poll state() for every subscribed session → approval_state mirrors. */
	async pollPendingInput() {
		if (!this.enabled()) return;
		this.pruneExpiredInteractions();
		if (this.clients.size === 0) return;
		const sc = await this.awaitController();
		if (!sc || typeof sc.state !== "function") return;
		const sids = new Set();
		for (const c of this.clients) if (c.sessionId) sids.add(c.sessionId);
		for (const sid of [...this.pendingApprovals.keys()]) if (!sids.has(sid)) this.pendingApprovals.delete(sid);
		for (const sessionId of sids) try {
			const st = await sc.state({ sessionId }, AbortSignal.timeout(8e3));
			const pending = Array.isArray(st?.pendingInput) ? st.pendingInput : [];
			const per = this.pendingApprovals.get(sessionId);
			if (pending.length === 0) {
				if (per) {
					this.pendingApprovals.delete(sessionId);
					this.pushApprovalState(sessionId);
				}
				continue;
			}
			const map = new Map();
			const kindOrdinal = new Map();
			for (const item of pending) {
				const row = item;
				const realId = row && typeof row === "object" && typeof row.id === "string" && row.id ? row.id : null;
				const kindName = row && typeof row === "object" && typeof row.kind === "string" && row.kind ? row.kind : String(item);
				let key;
				if (realId) key = realId;
				else {
					const n = (kindOrdinal.get(kindName) ?? 0) + 1;
					kindOrdinal.set(kindName, n);
					key = `${kindName}#${n}`;
				}
				map.set(key, per?.get(key) ?? { reason: kindName });
			}
			const changed = !per || per.size !== map.size || [...map.keys()].some((k) => !per.has(k));
			this.pendingApprovals.set(sessionId, map);
			if (changed) this.pushApprovalState(sessionId);
		} catch {}
	}
	/** 需求4: drop lapsed cards whose 30-min replay retention has run out. */
	pruneExpiredInteractions() {
		const now = Date.now();
		for (const [id, expired] of this.expiredInteractions) if (expired.expiresAt <= now) this.expiredInteractions.delete(id);
	}
	/** Any phone currently subscribed to this session (only those get cards). */
	hasSubscriber(sessionId) {
		for (const c of this.clients) if (c.sessionId === sessionId) return true;
		return false;
	}
	/**
	
	* 1.3.8: the phone-side answer window is no longer a hard lock. After this
	
	* hold passes the card is marked timedOut (App shows a warning + confirm)
	
	* but REMAINS answerable during the grace window (EXPIRED_RETENTION_MS)
	
	* until the desktop leg settles or the final cutoff fires — a phone-only
	
	* user must not be forced to abort the whole turn.
	
	*/
	static INTERACTION_TIMEOUT_MS = 3e5;
	/**
	
	* 需求4 + 1.3.8: the grace window after the 5-min hold (still answerable),
	
	* then the read-only replay retention once the final cutoff parks the card
	
	* in expiredInteractions (answerable:false).
	
	*/
	static EXPIRED_RETENTION_MS = 30 * 6e4;
	/** Snapshot baseline split threshold (recheck-4 §3.2): slices on EVENT
	
	*  boundaries into several session_snapshot frames (App merge-by-seq is
	
	*  idempotent); a single oversized event is never byte-cut. */
	static SNAPSHOT_CHUNK_BYTES = 8 * 1024 * 1024;
	/** text-delta micro-batch window (lane-07 P3: 30-50ms recommended). */
	static STREAM_BATCH_MS = 40;
	/** awaitController probe-failure cache TTL (H16). */
	static CONTROLLER_PROBE_TTL_MS = 3e4;
	/** 1.2.3 replay window for settled command SUCCESSES. Longer than the 300s
	
	*  execute envelope so a retry after a slow /compact still hits the cached
	
	*  outcome instead of running the command a second time. Failures are never
	
	*  kept (a transient error must stay retryable). */
	static COMMAND_ATTEMPT_TTL_MS = 15 * 6e4;
	/** 1.2.3 command-attempt cache cap. Commands are low-frequency; 128 entries
	
	*  bounds memory even under a pathological retry loop (completed successes
	
	*  are evicted oldest-first, in-flight ones are never dropped). */
	static COMMAND_ATTEMPT_MAX = 128;
	raceInteraction(kind, req, next) {
		if (!this.enabled()) {
			this.log("info", `race ${kind} skip: disabled`);
			return Promise.resolve(next());
		}
		const sessionId = agentSessionId(req?.agent) ?? "";
		if (!sessionId) {
			this.log("info", `race ${kind} skip: sid=${sessionId || "(none)"} clients=${this.clients.size}`);
			return Promise.resolve(next());
		}
		const id = `wi-${randomUUID()}`;
		const frame = this.buildInteractionFrame(kind, sessionId, id, req);
		if (!frame) {
			this.log("info", `race ${kind} skip: frame null keys=[${Object.keys(req ?? {}).join(",")}]`);
			return Promise.resolve(next());
		}
		let desktop;
		try {
			desktop = Promise.resolve(next());
		} catch (error) {
			desktop = Promise.reject(error);
		}
		const desktopOutcome = desktop.then((value) => ({
			ok: true,
			value
		}), (error) => kind === "approval" ? {
			ok: true,
			value: "unavailable"
		} : {
			ok: false,
			error
		});
		const raced = new Promise((resolve$1, reject) => {
			let settled = false;
			this.log("info", `race ${kind} enter sid=${sessionId.slice(0, 12)} id=${id}`);
			const finish = (outcome, extra) => {
				if (settled) return;
				settled = true;
				this.log("info", `race ${kind} settled via ${extra} outcome=${typeof outcome === "string" ? outcome : "answers"}`);
				clearTimeout(timer);
				clearTimeout(finalTimer);
				this.pendingInteractions.delete(id);
				this.expiredInteractions.delete(id);
				const resolvedOutcome = typeof outcome === "string" ? outcome : "answered";
				this.forward(sessionId, {
					type: "approval_resolved",
					sessionId,
					id,
					...typeof outcome === "string" ? { outcome } : outcome && typeof outcome === "object" ? { outcome: "answered" } : {}
				});
				this.broadcastInteractionResolved(sessionId, id, resolvedOutcome);
				if (extra === "phone") this.settleDesktopRemoteLeg(kind, req, outcome);
				resolve$1(outcome);
			};
			const fail = (error) => {
				if (settled) return;
				settled = true;
				this.log("warn", `race ${kind} rejected via desktop: ${String(error).slice(0, 120)}`);
				clearTimeout(timer);
				clearTimeout(finalTimer);
				this.pendingInteractions.delete(id);
				this.expiredInteractions.delete(id);
				this.forward(sessionId, {
					type: "approval_resolved",
					sessionId,
					id,
					outcome: "cancelled"
				});
				this.broadcastInteractionResolved(sessionId, id, "cancelled");
				reject(error);
			};
			const entry = {
				sessionId,
				kind,
				frame,
				phoneSettle: () => {},
				timer: null,
				createdAt: Date.now()
			};
			const timer = setTimeout(() => {
				entry.timedOut = true;
				entry.timedAt = Date.now();
				this.log("info", `race ${kind} timed out (still answerable) sid=${sessionId.slice(0, 12)} id=${id}`);
				this.pushApprovalState(sessionId);
			}, WorkBridge.INTERACTION_TIMEOUT_MS);
			if (typeof timer.unref === "function") timer.unref();
			const finalTimer = setTimeout(() => {
				if (settled) return;
				entry.timedOut = true;
				entry.timedAt = entry.timedAt ?? Date.now();
				this.pendingInteractions.delete(id);
				this.expiredInteractions.set(id, {
					sessionId,
					frame,
					expiresAt: Date.now() + WorkBridge.EXPIRED_RETENTION_MS
				});
				this.pushApprovalState(sessionId);
				this.broadcastInteractionResolved(sessionId, id, "expired");
				entry.phoneSettle(null);
			}, WorkBridge.INTERACTION_TIMEOUT_MS + WorkBridge.EXPIRED_RETENTION_MS);
			if (typeof finalTimer.unref === "function") finalTimer.unref();
			entry.timer = timer;
			entry.finalTimer = finalTimer;
			this.pendingInteractions.set(id, entry);
			const phoneP = new Promise((resolvePhone) => {
				entry.phoneSettle = (value) => resolvePhone({
					value,
					from: "phone"
				});
			});
			const desktopP = desktopOutcome.then((outcome) => ({
				outcome,
				from: "desktop"
			}));
			Promise.race([phoneP, desktopP]).then(async (first) => {
				if (first.from === "phone") if (first.value == null) {
					const outcome = await desktopOutcome;
					if (outcome.ok) finish(outcome.value, "desktop");
					else fail(outcome.error);
				} else finish(first.value, "phone");
				else {
					const outcome = first.outcome;
					if (outcome.ok) finish(outcome.value, "desktop");
					else fail(outcome.error);
				}
			});
			this.forward(sessionId, frame);
			this.broadcastInteractionAlert(sessionId, id, frame, entry.createdAt);
		});
		if (kind === "approval") try {
			const cardToolName = frame.toolName;
			if (typeof cardToolName === "string" && cardToolName) {
				const per = this.pendingApprovals.get(sessionId) ?? new Map();
				per.set(kind, {
					...per.get(kind) ?? {},
					toolName: cardToolName
				});
				this.pendingApprovals.set(sessionId, per);
				this.pushApprovalState(sessionId);
			}
		} catch {}
		return raced;
	}
	/**
	
	* Phone won the race → settle the remote bridge's pending waterfall so the
	
	* gateway pushes cancel frames to every desktop window (card tears down
	
	* immediately). A desktop click AFTER this is dropped idempotently by the
	
	* gateway (pending already removed from its map). Uses internal gateway
	
	* members (pendingRemoteEvents / settleRemoteEvent) — capability-probed,
	
	* failure just means the desktop card stays until clicked (status quo).
	
	*/
	settleDesktopRemoteLeg(kind, req, outcome) {
		let gw;
		try {
			const ctxAny = this.ctx;
			if (typeof ctxAny.get === "function") gw = ctxAny.get("typertGateway");
		} catch {}
		if (!gw) try {
			gw = this.ctx.typertGateway;
		} catch {}
		if (!gw) {
			this.log("warn", "settle desktop leg: typertGateway not resolvable (desktop card stays)");
			return;
		}
		if (typeof gw.hasLiveClient === "function" && !gw.hasLiveClient()) return;
		const pendings = gw.pendingRemoteEvents;
		if (!(pendings instanceof Map)) {
			const shape = gw && typeof gw === "object" ? Object.keys(gw).slice(0, 14).join(",") : typeof gw;
			this.log("warn", `settle desktop leg: pendingRemoteEvents not a Map (keys: ${shape})`);
			return;
		}
		const eventName = kind === "approval" ? "approval/request" : "user-questions/request";
		const agentId = req?.agent?.id;
		if (typeof gw.settleRemoteEvent !== "function") {
			this.log("warn", "settle desktop leg: settleRemoteEvent missing (dsh upgrade renamed internals?)");
			return;
		}
		let scanned = 0;
		let settledCount = 0;
		for (const pending of [...pendings.values()]) {
			scanned++;
			const frame = pending?.frame;
			if (frame?.event !== eventName) continue;
			if (agentId !== void 0 && frame?.agentId !== void 0 && frame?.agentId !== agentId) continue;
			if (!this.sameInteractionRequest(req, frame?.request)) continue;
			try {
				gw.settleRemoteEvent(pending, {
					kind: "result",
					value: outcome
				});
				settledCount++;
			} catch (error) {
				this.log("warn", `settle desktop leg: per-pending settle failed: ${String(error).slice(0, 100)}`);
			}
		}
		if (scanned > 0 && settledCount === 0) this.log("info", `race ${kind} desktop leg: ${scanned} pending scanned but none matched this card's payload (older host without frame.request?) — desktop card left as-is`);
		this.log("info", `race ${kind} desktop leg: scanned=${scanned} settled=${settledCount}`);
	}
	/**
	
	* Whether the gateway's projected request describes THIS card: compared on
	
	* the discriminating business fields (toolName/callId/reason/displayReason
	
	* + question ids). A shape mismatch (older host without frame.request, or
	
	* an unforeseen projection) just returns false — the desktop card then
	
	* stays until clicked, which is the documented degradation, instead of the
	
	* old blast-radius teardown of every same-kind pending.
	
	*/
	sameInteractionRequest(req, projected) {
		if (!projected || typeof projected !== "object") return false;
		const eq = (a, b) => (a ?? void 0) === (b ?? void 0);
		if (!eq(req?.toolName, projected.toolName)) return false;
		if (!eq(req?.callId, projected.callId)) return false;
		if (!eq(req?.reason, projected.reason)) return false;
		if (!eq(req?.displayReason, projected.displayReason)) return false;
		const aq = Array.isArray(req?.questions) ? req.questions : [];
		const bq = Array.isArray(projected.questions) ? projected.questions : [];
		if (aq.length !== bq.length) return false;
		if (aq.length > 0) {
			const ids = (list) => list.map((q) => String(q?.id ?? "")).sort().join("|");
			if (ids(aq) !== ids(bq)) return false;
		}
		return true;
	}
	/** Assemble the phone frame for one interactive request (null = unusable). */
	buildInteractionFrame(kind, sessionId, id, req) {
		if (kind === "approval") {
			const toolName = typeof req?.toolName === "string" ? req.toolName : void 0;
			if (!toolName && !req?.reason) return null;
			return {
				type: "approval_request",
				sessionId,
				id,
				kind,
				...toolName ? { toolName } : {},
				...typeof req?.callId === "string" && req.callId ? { callId: req.callId } : {},
				...typeof req?.reason === "string" && req.reason ? { reason: req.reason } : {},
				...typeof req?.displayReason === "string" && req.displayReason ? { displayReason: req.displayReason } : {}
			};
		}
		const questions = Array.isArray(req?.questions) ? req.questions.filter((q) => q && typeof q === "object").map((q) => ({
			id: String(q.id ?? ""),
			question: String(q.question ?? ""),
			...typeof q.detail === "string" && q.detail ? { detail: q.detail } : {},
			...typeof q.header === "string" && q.header ? { header: q.header } : {},
			...q.multiSelect === true ? { multiSelect: true } : {},
			...Array.isArray(q.options) ? { options: q.options.filter((o) => o && typeof o === "object").map((o) => ({
				label: String(o.label ?? ""),
				...typeof o.description === "string" && o.description ? { description: o.description } : {}
			})).filter((o) => o.label) } : {}
		})).filter((q) => q.id && q.question) : [];
		if (questions.length === 0) return null;
		return {
			type: "approval_request",
			sessionId,
			id,
			kind,
			...typeof req?.callId === "string" && req.callId ? { callId: req.callId } : {},
			questions
		};
	}
	/**
	
	* Phone answered a card. Stores the validated answer on the entry and
	
	* settles its phone leg (the race in raceInteraction does the rest).
	
	* Unknown id = the request already settled elsewhere (the desktop answered
	
	* first and the phone's card was torn down): the tap is simply void.
	
	*/
	answerInteraction(client, msg) {
		const entry = this.pendingInteractions.get(msg.id);
		if (!entry || entry.sessionId !== msg.sessionId) return this.ack(client, msg.reqId, false, "该请求已结束（可能在电脑端已处理）");
		if (msg.type === "approval_answer") {
			if (entry.kind !== "approval") return this.ack(client, msg.reqId, false, "请求类型不匹配");
			if (msg.outcome !== "allowed-once" && msg.outcome !== "rejected") return this.ack(client, msg.reqId, false, "无效的审批结果");
			this.ack(client, msg.reqId, true);
			entry.phoneSettle(msg.outcome);
			return;
		}
		if (entry.kind !== "question") return this.ack(client, msg.reqId, false, "请求类型不匹配");
		const frame = entry.frame;
		const asked = frame.questions ?? [];
		const answers = Array.isArray(msg.answers) ? msg.answers.filter((a) => a && typeof a.id === "string" && Array.isArray(a.selected)) : [];
		const answeredIds = new Set(answers.map((a) => a.id));
		if (answers.length !== asked.length || !asked.every((q) => answeredIds.has(q.id))) return this.ack(client, msg.reqId, false, "答案必须恰好覆盖每个问题一次");
		this.ack(client, msg.reqId, true);
		entry.phoneSettle({ answers: answers.map((a) => ({
			id: a.id,
			selected: a.selected.map(String),
			...typeof a.custom === "string" && a.custom ? { custom: a.custom } : {}
		})) });
	}
	/**
	
	* Re-send every pending interactive card (phone reconnect handshake). 需求4:
	
	* live entries replay verbatim as before; lapsed cards (expiredInteractions)
	
	* replay as the SAME approval_request frame stamped answerable:false — the
	
	* content stays visible, the host refuses any answer for that id — so a
	
	* phone entering after the desktop raised the request sees what it was
	
	* instead of an empty table.
	
	*/
	replayPendingInteractions(client) {
		for (const entry of this.pendingInteractions.values()) {
			if (entry.sessionId !== client.sessionId) continue;
			this.sendTo(client, entry.timedOut === true ? {
				...entry.frame,
				timedOut: true
			} : entry.frame);
		}
		for (const expired of this.expiredInteractions.values()) {
			if (expired.sessionId !== client.sessionId) continue;
			if (expired.frame.type !== "approval_request") continue;
			this.sendTo(client, {
				...expired.frame,
				answerable: false
			});
		}
	}
	teardown() {
		for (const d of this.disposers) try {
			d();
		} catch {}
		this.disposers = [];
		this.wired = false;
		this.pendingApprovals.clear();
		for (const entry of this.pendingInteractions.values()) {
			clearTimeout(entry.timer);
			if (entry.finalTimer) clearTimeout(entry.finalTimer);
		}
		this.pendingInteractions.clear();
		this.expiredInteractions.clear();
		this.cwdCache.clear();
		this.commandAttempts.clear();
		if (this.presenceTimer) {
			clearInterval(this.presenceTimer);
			this.presenceTimer = null;
		}
		for (const batch of this.streamBatches.values()) clearTimeout(batch.timer);
		this.streamBatches.clear();
		for (const timer of this.permissionBroadcastTimers.values()) clearTimeout(timer);
		this.permissionBroadcastTimers.clear();
		for (const timer of this.subagentPushTimers.values()) clearTimeout(timer);
		this.subagentPushTimers.clear();
		this.subagentParents.clear();
		this.ptcChildCounts.clear();
		for (const timer of this.queuePushTimers.values()) clearTimeout(timer);
		this.queuePushTimers.clear();
		this.queueRevisions.clear();
		this.queueSnapshots.clear();
	}
	probeSessionController() {
		if (this.sc) return;
		const ctx = this.ctx;
		const candidates = [
			"sessionController",
			"apiSessionController",
			"session"
		];
		for (const name of candidates) try {
			const viaGet = typeof ctx.get === "function" ? ctx.get(name) : void 0;
			const sc = viaGet ?? ctx[name];
			if (sc && typeof sc === "object") {
				this.sc = sc;
				this.scServiceName = name;
				const proto = Object.getPrototypeOf(sc) ?? {};
				const methods = [...Object.getOwnPropertyNames(proto), ...Object.keys(sc)].filter((m) => typeof sc[m] === "function");
				this.log("info", `work probe: ${name} methods = ${methods.join(",")}`);
				return;
			}
		} catch {}
	}
	/**
	
	* Debug surface for calibration. lane-10 L2 convergence: the full dump
	
	* (ctx keys + host method signatures) used to reach ANY paired phone —
	
	* host-internal structure the phone doesn't need. Production now gets the
	
	* service-availability summary only; the method-signature dump rides the
	
	* mock receiver (dev.js calibration) exclusively.
	
	*/
	handleDebugProbe(client, reqId) {
		const ctx = this.ctx;
		const gettable = {};
		for (const name of [
			"sessionController",
			"apiSessionController",
			"sessionQuery",
			"workspaceFiles",
			"agents",
			"sessions",
			"approval",
			"tools",
			"attachments"
		]) try {
			const v = typeof ctx.get === "function" ? ctx.get(name) : void 0;
			gettable[name] = v !== void 0 && v !== null;
		} catch {
			gettable[name] = false;
		}
		if (!MOCK) return this.ack(client, reqId, true, void 0, {
			gettable,
			scFound: !!this.sc,
			scServiceName: this.scServiceName
		});
		let ctxKeys = [];
		try {
			ctxKeys = Object.keys(ctx).slice(0, 120);
		} catch {}
		const methodInfo = {};
		for (const svcName of [
			"sessionController",
			"sessionQuery",
			"workspaceFiles"
		]) try {
			const svc = typeof ctx.get === "function" ? ctx.get(svcName) : void 0;
			if (!svc) continue;
			const proto = Object.getPrototypeOf(svc) ?? {};
			for (const m of [...Object.getOwnPropertyNames(proto), ...Object.keys(svc)]) {
				if (typeof svc[m] !== "function" || m === "constructor") continue;
				try {
					methodInfo[`${svcName}.${m}`] = String(svc[m]).slice(0, 240);
				} catch {}
			}
		} catch {}
		this.ack(client, reqId, true, void 0, {
			ctxKeys,
			gettable,
			scFound: !!this.sc,
			scServiceName: this.scServiceName,
			methodInfo
		});
	}
	/**
	
	* Calibration-only passthrough: invoke a whitelisted READ-ONLY host method
	
	* with arbitrary args and return the raw JSON. Lets the probe round iterate
	
	* argument shapes without a rebuild per try. Mutation methods are absent
	
	* from the whitelist on purpose.
	
	*/
	async handleDebugCall(client, reqId, service, method, args) {
		const READ_METHODS = new Set([
			"sessionController.list",
			"sessionController.search",
			"sessionController.events",
			"sessionController.page",
			"sessionController.state",
			"sessionController.projections",
			"sessionController.modelCatalog",
			"sessionController.observeState",
			"sessionController.follow",
			"sessionQuery.listSessions",
			"sessionQuery.readSession",
			"sessionQuery.filterSessions",
			"workspaceFiles.list",
			"workspaceFiles.stat",
			"workspaceFiles.changes",
			"agents.get"
		]);
		const key = `${service}.${method}`;
		if (!READ_METHODS.has(key)) return this.ack(client, reqId, false, `debug_call: ${key} not whitelisted`);
		const ctx = this.ctx;
		let svc;
		try {
			svc = typeof ctx.get === "function" ? ctx.get(service) : void 0;
		} catch {}
		if (!svc || typeof svc[method] !== "function") return this.ack(client, reqId, false, `debug_call: ${key} unavailable`);
		try {
			const result = await svc[method](...args, AbortSignal.timeout(3e4));
			const text = JSON.stringify(result, (_k, v) => typeof v === "bigint" ? String(v) : v);
			if (text.length > 2e5) return this.ack(client, reqId, true, void 0, {
				truncated: true,
				preview: text.slice(0, 1e5)
			});
			const parsed = JSON.parse(text);
			return this.ack(client, reqId, true, void 0, parsed);
		} catch (error) {
			return this.ack(client, reqId, false, `debug_call ${key} threw: ${String(error).slice(0, 300)}`);
		}
	}
	routeHostEvent(name, payload) {
		const p = payload;
		if (!p) return;
		const sessionId = agentSessionId(p.agent);
		switch (name) {
			case "agent/status": {
				if (!sessionId) return;
				const status = typeof p.status === "string" ? p.status : String(p.status ?? "");
				this.flushStreamBatch(sessionId);
				this.forward(sessionId, {
					type: "session_state",
					sessionId,
					running: status === "running",
					status
				});
				this.scheduleQueuePush(sessionId);
				const parentSid = this.subagentParents.get(sessionId);
				if (parentSid) this.scheduleSubagentsPush(parentSid);
				this.scheduleSessionListRefresh();
				break;
			}
			case "agent/assistant-stream": {
				if (!sessionId || !p.frame) return;
				this.enqueueStreamFrame(sessionId, p.frame);
				break;
			}
			case "agent/inbox/inserted": {
				if (!sessionId || !p.message) return;
				if (isContextInjectionEvent({
					type: "user/message",
					data: { message: p.message }
				})) return;
				const placement = this.inboxPlacement(p.agent, p.message?.id);
				const running = p.agent?.status === "running";
				this.scheduleQueuePush(sessionId);
				if (placement === "queued" && running) return;
				this.forward(sessionId, {
					type: "session_event",
					sessionId,
					event: {
						type: "user/message",
						seq: -1,
						time: Date.now(),
						data: {
							message: p.message,
							inbox: "inserted",
							...placement ? { placement } : {}
						}
					}
				});
				break;
			}
			case "agent/inbox/claimed": {
				if (!sessionId || !p.message) return;
				if (isContextInjectionEvent({
					type: "user/message",
					data: { message: p.message }
				})) {
					this.scheduleQueuePush(sessionId);
					return;
				}
				this.forward(sessionId, {
					type: "session_event",
					sessionId,
					event: {
						type: "user/message",
						seq: -1,
						time: Date.now(),
						data: {
							message: p.message,
							inbox: "claimed",
							placement: "queued"
						}
					}
				});
				this.scheduleQueuePush(sessionId);
				break;
			}
			case "agent/inbox/discarded": {
				if (sessionId) this.scheduleQueuePush(sessionId);
				break;
			}
			case "agent/error": {
				if (!sessionId) return;
				const detail = String(p.error ?? "");
				this.log("warn", `work: agent error on ${sessionId.slice(0, 8)}: ${detail.slice(0, 160)}`);
				this.forward(sessionId, {
					type: "session_event",
					sessionId,
					event: {
						type: "agent/error",
						seq: -1,
						time: Date.now(),
						data: {
							turn: p.turn,
							step: p.step,
							error: detail.slice(0, 600)
						}
					}
				});
				break;
			}
			case "agent/created":
			case "agent/disposed":
			default:
				this.scheduleSessionListRefresh();
				break;
		}
	}
	pushApprovalState(sessionId) {
		this.forward(sessionId, this.buildApprovalState(sessionId));
	}
	/**
	
	* Assemble the approval_state frame for one session (需求4). pending rows in
	
	* priority order:
	
	* 1. live interactive cards (pendingInteractions) — the card's REAL fields:
	
	*    id/kind/toolName/callId/reason/displayReason/questionCount, answerable
	
	*    true, expiresAt = mint time + the 5-min hold;
	
	* 2. lapsed cards (expiredInteractions) — the same fields, answerable:false,
	
	*    expiresAt = the end of the 30-min replay retention;
	
	* 3. the state().pendingInput kind mirror (pendingApprovals, kept fresh by
	
	*    pollPendingInput) as the FALLBACK when neither table describes the
	
	*    session (e.g. a pending input learned by the poll while the waterfall
	
	*    never raced one) — bare id + optional toolName/reason, answerable left
	
	*    absent so the App keeps its legacy display-only treatment.
	
	*/
	buildApprovalState(sessionId) {
		const pending = [];
		for (const [id, entry] of this.pendingInteractions) {
			if (entry.sessionId !== sessionId) continue;
			const fr = entry.frame.type === "approval_request" ? entry.frame : null;
			if (!fr) continue;
			pending.push({
				id,
				kind: fr.kind,
				...fr.toolName !== void 0 ? { toolName: fr.toolName } : {},
				...fr.callId !== void 0 ? { callId: fr.callId } : {},
				...fr.reason !== void 0 ? { reason: fr.reason } : {},
				...fr.displayReason !== void 0 ? { displayReason: fr.displayReason } : {},
				...Array.isArray(fr.questions) ? { questionCount: fr.questions.length } : {},
				answerable: true,
				...entry.timedOut === true ? { timedOut: true } : {},
				expiresAt: entry.timedOut === true ? (entry.timedAt ?? entry.createdAt + WorkBridge.INTERACTION_TIMEOUT_MS) + WorkBridge.EXPIRED_RETENTION_MS : entry.createdAt + WorkBridge.INTERACTION_TIMEOUT_MS
			});
		}
		for (const [id, expired] of this.expiredInteractions) {
			if (expired.sessionId !== sessionId) continue;
			const fr = expired.frame.type === "approval_request" ? expired.frame : null;
			if (!fr) continue;
			pending.push({
				id,
				kind: fr.kind,
				...fr.toolName !== void 0 ? { toolName: fr.toolName } : {},
				...fr.callId !== void 0 ? { callId: fr.callId } : {},
				...fr.reason !== void 0 ? { reason: fr.reason } : {},
				...fr.displayReason !== void 0 ? { displayReason: fr.displayReason } : {},
				...Array.isArray(fr.questions) ? { questionCount: fr.questions.length } : {},
				answerable: false,
				expiresAt: expired.expiresAt
			});
		}
		const per = this.pendingApprovals.get(sessionId);
		if (per && pending.length === 0) for (const [id, meta] of per) pending.push({
			id,
			...meta.toolName !== void 0 ? { toolName: meta.toolName } : {},
			...meta.reason !== void 0 ? { reason: meta.reason } : {}
		});
		const interactionIds = [...this.pendingInteractions.entries()].filter(([, e]) => e.sessionId === sessionId).map(([id]) => id);
		return {
			type: "approval_state",
			sessionId,
			pending,
			interactionIds
		};
	}
	/** Send to every client currently subscribed to this session. The old
	
	*  "no subscriber → dump onto sessionId===null connections" fallback is
	
	*  GONE (lane-01 R6): the work feature shipped with 1.1.6, and its App
	
	*  filters every fallback-eligible frame (session_event/approval_state/
	
	*  model_changed/session_archived/session_state/resolved) against its
	
	*  subscribedId, so on a subscriberless window those bytes were dropped on
	
	*  arrival — dead bytes. The list page's running state comes from the
	
	*  session_list broadcast, not these frames. */
	forward(sessionId, msg) {
		const text = JSON.stringify(msg);
		for (const c of this.clients) if (c.sessionId === sessionId && c.ws.readyState === c.ws.OPEN) try {
			c.ws.send(text);
		} catch {}
	}
	broadcast(msg) {
		const text = JSON.stringify(msg);
		for (const c of this.clients) if (c.ws.readyState === c.ws.OPEN) try {
			c.ws.send(text);
		} catch {}
	}
	/**
	
	* 1.3.8: lightweight global alert for clients NOT subscribed to this session
	
	* (subscribers receive the full approval_request via forward()). Carries only
	
	* what a system notification needs — never question text or tool args.
	
	*/
	broadcastInteractionAlert(sessionId, id, frame, createdAt) {
		if (frame.type !== "approval_request") return;
		const questionCount = Array.isArray(frame.questions) ? frame.questions.length : void 0;
		const expiresAt = createdAt + WorkBridge.INTERACTION_TIMEOUT_MS;
		const alert = {
			type: "interaction_alert",
			sessionId,
			id,
			kind: frame.kind,
			...frame.toolName !== void 0 ? { toolName: frame.toolName } : {},
			...questionCount !== void 0 ? { questionCount } : {},
			createdAt,
			expiresAt
		};
		const text = JSON.stringify(alert);
		for (const c of this.clients) {
			if (c.sessionId === sessionId) continue;
			if (c.ws.readyState === c.ws.OPEN) try {
				c.ws.send(text);
			} catch {}
		}
	}
	/** 1.3.8: global alert cleanup (settled / aborted / final cutoff). */
	broadcastInteractionResolved(sessionId, id, outcome) {
		const msg = {
			type: "interaction_alert_resolved",
			sessionId,
			id,
			...outcome !== void 0 ? { outcome } : {}
		};
		const text = JSON.stringify(msg);
		for (const c of this.clients) if (c.ws.readyState === c.ws.OPEN) try {
			c.ws.send(text);
		} catch {}
	}
	/**
	
	* H10 (lane-07 P3): buffer per-session text-delta chunks for STREAM_BATCH_MS
	
	* and emit ONE merged chunk frame — each chunk's ~150-200B envelope used to
	
	* hit the wire verbatim for a few bytes of text (5-20× amplification). The
	
	* app's chunk ingestion concatenates `chunk.text`, so a merged frame needs
	
	* no client change. start/end/non-text frames flush the pending batch and
	
	* pass through immediately; a new attemptId/revision flushes too.
	
	*/
	enqueueStreamFrame(sessionId, frame) {
		const chunk = frame.chunk;
		const batchable = frame.type === "chunk" && chunk?.type === "text-delta" && typeof chunk.text === "string";
		if (!batchable) {
			this.flushStreamBatch(sessionId);
			this.forward(sessionId, {
				type: "stream_frame",
				sessionId,
				frame
			});
			return;
		}
		const existing = this.streamBatches.get(sessionId);
		if (existing && existing.frame.attemptId === frame.attemptId && existing.frame.revision === frame.revision) {
			existing.frame.chunk.text += frame.chunk.text;
			if (frame.index !== void 0) existing.frame.index = frame.index;
			return;
		}
		this.flushStreamBatch(sessionId);
		const copy = {
			...frame,
			chunk: { ...frame.chunk }
		};
		const timer = setTimeout(() => this.flushStreamBatch(sessionId), WorkBridge.STREAM_BATCH_MS);
		if (typeof timer.unref === "function") timer.unref();
		this.streamBatches.set(sessionId, {
			frame: copy,
			timer
		});
	}
	flushStreamBatch(sessionId) {
		const batch = this.streamBatches.get(sessionId);
		if (!batch) return;
		this.streamBatches.delete(sessionId);
		clearTimeout(batch.timer);
		this.forward(sessionId, {
			type: "stream_frame",
			sessionId,
			frame: batch.frame
		});
	}
	/**
	
	* Read the session's pending queue.
	
	* - LIVE agent: `agent.inbox.nextTurn/nextStep` + `agent.status`.
	
	* - COLD session: the durable `inbox` projection (`values.inbox`), which the
	
	*   driver keeps folded from `agent/inbox/spliced` — no activation.
	
	* Returns null only when a cold read genuinely failed (timeout/error): the
	
	* caller must then keep the phone's last view instead of fabricating an
	
	* empty queue.
	
	*/
	async readQueueInbox(sessionId) {
		const live = this.resolveAgent(sessionId);
		if (live) {
			const running = live.status === "running";
			const items = this.queueItemsFromLiveAgent(live);
			return {
				items,
				running,
				paused: items.some((i) => i.placement === "queued") && !running
			};
		}
		try {
			const sc = await this.awaitController(4e3);
			if (!sc || typeof sc.projections !== "function") return null;
			const projection = await sc.projections({ sessionId }, AbortSignal.timeout(4e3));
			const values = projection?.values ?? projection?.projection?.values ?? {};
			const inbox = values?.inbox ?? projection?.projection?.inbox;
			const items = [];
			const nextTurn = Array.isArray(inbox?.["next-turn"]) ? inbox["next-turn"] : [];
			for (const message of nextTurn) {
				const item = queueItemFromMessage(message, "queued");
				if (item) items.push(item);
			}
			const nextStep = Array.isArray(inbox?.["next-step"]) ? inbox["next-step"] : [];
			for (const message of nextStep) {
				const item = queueItemFromMessage(message, "steering");
				if (item) items.push(item);
			}
			return {
				items,
				running: false,
				paused: items.some((i) => i.placement === "queued")
			};
		} catch (error) {
			this.logOnce(`queue projection read failed: ${String(error).slice(0, 160)}`);
			return null;
		}
	}
	queueItemsFromLiveAgent(agent) {
		const items = [];
		try {
			const nextTurn = Array.isArray(agent?.inbox?.nextTurn) ? agent.inbox.nextTurn : [];
			for (const message of nextTurn) {
				const item = queueItemFromMessage(message, "queued");
				if (item) items.push(item);
			}
			const nextStep = Array.isArray(agent?.inbox?.nextStep) ? agent.inbox.nextStep : [];
			for (const message of nextStep) {
				const item = queueItemFromMessage(message, "steering");
				if (item) items.push(item);
			}
		} catch {}
		return items;
	}
	/** Which inbox list currently holds this message id (null = not pending). */
	inboxPlacement(agent, messageId) {
		if (typeof messageId !== "string" || !messageId) return null;
		try {
			const nextTurn = Array.isArray(agent?.inbox?.nextTurn) ? agent.inbox.nextTurn : [];
			if (nextTurn.some((m) => m?.id === messageId)) return "queued";
			const nextStep = Array.isArray(agent?.inbox?.nextStep) ? agent.inbox.nextStep : [];
			if (nextStep.some((m) => m?.id === messageId)) return "steering";
		} catch {}
		return null;
	}
	/** Resolve the agent behind a queue mutation (resumes a cold session). */
	async resolveQueueAgent(sessionId) {
		const resolved = await this.resolveCommandAgent(sessionId);
		if (!resolved.agent) return resolved;
		const inbox = resolved.agent.inbox;
		if (!inbox || typeof inbox !== "object" || typeof inbox.replace !== "function" || typeof inbox.remove !== "function" || typeof inbox.prepend !== "function") return {
			agent: null,
			reason: "宿主暂不支持发送队列(请升级 dsh)"
		};
		return resolved;
	}
	locateQueueMessage(agent, itemId) {
		try {
			const nextTurn = Array.isArray(agent?.inbox?.nextTurn) ? agent.inbox.nextTurn : [];
			const inTurn = nextTurn.find((m) => m?.id === itemId);
			if (inTurn) return {
				target: "next-turn",
				message: inTurn
			};
			const nextStep = Array.isArray(agent?.inbox?.nextStep) ? agent.inbox.nextStep : [];
			const inStep = nextStep.find((m) => m?.id === itemId);
			if (inStep) return {
				target: "next-step",
				message: inStep
			};
		} catch {}
		return null;
	}
	/** Best-effort put-back after a failed queue move (never duplicates). */
	restoreQueueMessage(agent, message) {
		try {
			if (!message?.id || this.locateQueueMessage(agent, message.id)) return;
			agent?.inbox?.prepend?.("next-turn", message);
		} catch {}
	}
	/**
	
	* Push one `queue_state` frame. The revision only advances when the payload
	
	* actually changed (a deliberate duplicate push for an explicit pull keeps
	
	* the same revision, and the App accepts equal revisions).
	
	*/
	async pushQueueState(sessionId, client) {
		const state = await this.readQueueInbox(sessionId);
		if (!state) return;
		const snapshot = JSON.stringify(state);
		let revision = this.queueRevisions.get(sessionId) ?? 0;
		if (this.queueSnapshots.get(sessionId) !== snapshot) {
			revision += 1;
			this.queueRevisions.set(sessionId, revision);
			this.queueSnapshots.set(sessionId, snapshot);
		}
		const frame = {
			type: "queue_state",
			sessionId,
			items: state.items,
			paused: state.paused,
			running: state.running,
			revision
		};
		if (client) this.sendTo(client, frame);
		else this.forward(sessionId, frame);
	}
	/** Debounced queue push (bursts of inbox splices collapse into one read). */
	scheduleQueuePush(sessionId) {
		if (!sessionId || !this.enabled() || !this.hasSubscriber(sessionId)) return;
		const existing = this.queuePushTimers.get(sessionId);
		if (existing) clearTimeout(existing);
		const timer = setTimeout(() => {
			this.queuePushTimers.delete(sessionId);
			this.pushQueueState(sessionId);
		}, QUEUE_PUSH_DEBOUNCE_MS);
		if (typeof timer.unref === "function") timer.unref();
		this.queuePushTimers.set(sessionId, timer);
	}
	/** queue_req: unicast the authoritative queue (an empty queue is answered). */
	async handleQueueReq(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		if (client.sessionId !== msg.sessionId) return this.ack(client, msg.reqId, false, "未订阅该会话");
		await this.pushQueueState(msg.sessionId, client);
		return this.ack(client, msg.reqId, true);
	}
	/** queue_edit: replace the pending message's text, keep its attachments. */
	async handleQueueEdit(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		if (client.sessionId !== msg.sessionId) return this.ack(client, msg.reqId, false, "未订阅该会话");
		const itemId = typeof msg.itemId === "string" ? msg.itemId : "";
		if (!itemId) return this.ack(client, msg.reqId, false, "缺少消息 id");
		const text = typeof msg.text === "string" ? msg.text.trim() : "";
		if (!text) return this.ack(client, msg.reqId, false, "消息内容不能为空");
		const { agent, reason } = await this.resolveQueueAgent(msg.sessionId);
		if (!agent) return this.ack(client, msg.reqId, false, reason ?? "宿主暂不支持发送队列");
		const located = this.locateQueueMessage(agent, itemId);
		if (!located) return this.ack(client, msg.reqId, false, "该消息已不在队列中");
		try {
			const content = mergeQueueText(located.message?.content, text);
			const replaced = agent.inbox.replace(itemId, {
				...located.message,
				content
			});
			if (replaced === false) return this.ack(client, msg.reqId, false, "该消息已不在队列中");
			await this.pushQueueState(msg.sessionId);
			return this.ack(client, msg.reqId, true);
		} catch (error) {
			this.log("warn", `work queue edit failed: ${String(error).slice(0, 200)}`);
			try {
				await this.pushQueueState(msg.sessionId);
			} catch {}
			return this.ack(client, msg.reqId, false, `编辑失败: ${String(error).slice(0, 120)}`);
		}
	}
	/** queue_remove: cancel one still-pending message of either placement. */
	async handleQueueRemove(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		if (client.sessionId !== msg.sessionId) return this.ack(client, msg.reqId, false, "未订阅该会话");
		const itemId = typeof msg.itemId === "string" ? msg.itemId : "";
		if (!itemId) return this.ack(client, msg.reqId, false, "缺少消息 id");
		const { agent, reason } = await this.resolveQueueAgent(msg.sessionId);
		if (!agent) return this.ack(client, msg.reqId, false, reason ?? "宿主暂不支持发送队列");
		const located = this.locateQueueMessage(agent, itemId);
		if (!located) return this.ack(client, msg.reqId, false, "该消息已不在队列中");
		try {
			const removed = agent.inbox.remove(itemId);
			if (removed === false) return this.ack(client, msg.reqId, false, "该消息已不在队列中");
			const source = located.message?.source;
			const rpcId = source && typeof source === "object" && source.kind === "user" && typeof source.rpcId === "string" ? source.rpcId : "";
			if (rpcId) try {
				this.ctx.get?.("fileUploads")?.retirePrompt?.(agent, rpcId);
			} catch {}
			await this.pushQueueState(msg.sessionId);
			return this.ack(client, msg.reqId, true);
		} catch (error) {
			this.log("warn", `work queue remove failed: ${String(error).slice(0, 200)}`);
			try {
				await this.pushQueueState(msg.sessionId);
			} catch {}
			return this.ack(client, msg.reqId, false, `删除失败: ${String(error).slice(0, 120)}`);
		}
	}
	/**
	
	* queue_send_now: a steering item is already going to be injected (answer
	
	* `alreadySending`); otherwise remove it and either steer it into the running
	
	* turn or prepend it to next-turn and wake the driver.
	
	*/
	async handleQueueSendNow(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		if (client.sessionId !== msg.sessionId) return this.ack(client, msg.reqId, false, "未订阅该会话");
		const itemId = typeof msg.itemId === "string" ? msg.itemId : "";
		if (!itemId) return this.ack(client, msg.reqId, false, "缺少消息 id");
		const { agent, reason } = await this.resolveQueueAgent(msg.sessionId);
		if (!agent) return this.ack(client, msg.reqId, false, reason ?? "宿主暂不支持发送队列");
		const located = this.locateQueueMessage(agent, itemId);
		if (!located) return this.ack(client, msg.reqId, false, "该消息已不在队列中");
		if (located.target === "next-step") return this.ack(client, msg.reqId, true, void 0, { alreadySending: true });
		const running = agent.status === "running";
		let removed = false;
		let placed = false;
		try {
			const result = agent.inbox.remove(itemId);
			if (result === false) return this.ack(client, msg.reqId, false, "该消息已不在队列中");
			removed = true;
			if (running) {
				if (typeof agent.steer !== "function") throw new Error("宿主不支持插话");
				agent.steer(located.message);
				placed = true;
			} else if (typeof agent.wakeDriver === "function") {
				agent.inbox.prepend("next-turn", located.message);
				placed = true;
				agent.wakeDriver(true);
			} else if (typeof agent.steer === "function") {
				agent.steer(located.message);
				placed = true;
			} else throw new Error("宿主不支持唤醒会话");
			await this.pushQueueState(msg.sessionId);
			return this.ack(client, msg.reqId, true);
		} catch (error) {
			this.log("warn", `work queue send-now failed: ${String(error).slice(0, 200)}`);
			if (removed && !placed) this.restoreQueueMessage(agent, located.message);
			try {
				await this.pushQueueState(msg.sessionId);
			} catch {}
			return this.ack(client, msg.reqId, false, `立即发送失败: ${String(error).slice(0, 120)}`);
		}
	}
	/** queue_resume: continue the queued turns of a paused (interrupted) queue. */
	async handleQueueResume(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		if (client.sessionId !== msg.sessionId) return this.ack(client, msg.reqId, false, "未订阅该会话");
		const { agent, reason } = await this.resolveQueueAgent(msg.sessionId);
		if (!agent) return this.ack(client, msg.reqId, false, reason ?? "宿主暂不支持发送队列");
		const nextTurn = Array.isArray(agent.inbox.nextTurn) ? agent.inbox.nextTurn : [];
		const first = nextTurn.find((m) => m && typeof m === "object");
		if (!first) {
			await this.pushQueueState(msg.sessionId);
			return this.ack(client, msg.reqId, true, void 0, { empty: true });
		}
		try {
			if (typeof agent.wakeDriver === "function") agent.wakeDriver(true);
			else {
				if (typeof agent.steer !== "function") throw new Error("宿主不支持唤醒会话");
				const removed = agent.inbox.remove(first.id);
				if (removed === false) {
					await this.pushQueueState(msg.sessionId);
					return this.ack(client, msg.reqId, false, "该消息已不在队列中");
				}
				try {
					agent.steer(first);
				} catch (error) {
					this.restoreQueueMessage(agent, first);
					throw error;
				}
			}
			await this.pushQueueState(msg.sessionId);
			return this.ack(client, msg.reqId, true);
		} catch (error) {
			this.log("warn", `work queue resume failed: ${String(error).slice(0, 200)}`);
			try {
				await this.pushQueueState(msg.sessionId);
			} catch {}
			return this.ack(client, msg.reqId, false, `继续失败: ${String(error).slice(0, 120)}`);
		}
	}
	sendHello(client) {
		let version = "0.0.0";
		try {
			version = this.version();
		} catch {}
		this.sendTo(client, {
			type: "work_hello",
			enabled: true,
			version,
			capabilities: {
				commandInputModes: true,
				coldCommandResume: true,
				commandIdempotency: true,
				sessionSearch: true,
				sessionSearchWithin: true,
				subagents: true,
				queue: true,
				queueResume: true,
				queueEditAttachments: true,
				interactionAlerts: true,
				interactionGrace: true
			}
		});
		this.replayPendingInteractions(client);
	}
	sendTo(client, msg) {
		if (client.ws.readyState !== client.ws.OPEN) return;
		try {
			client.ws.send(JSON.stringify(msg));
		} catch {}
	}
	ack(client, reqId, ok, reason, data) {
		this.sendTo(client, {
			type: "work_ack",
			reqId,
			ok,
			...reason !== void 0 ? { reason } : {},
			...data !== void 0 ? { data } : {}
		});
	}
	logOnceCache = new Set();
	logOnce(key) {
		if (this.logOnceCache.has(key)) return;
		this.logOnceCache.add(key);
		if (this.logOnceCache.size > 20) this.logOnceCache.clear();
		this.log("warn", `work calibration: ${key}`);
	}
	onClientMessage(client, msg) {
		if (!msg || typeof msg.type !== "string") return;
		if (MOCK) {
			this.onMockMessage(client, msg);
			return;
		}
		switch (msg.type) {
			case "ping":
				this.sendTo(client, { type: "pong" });
				return;
			case "session_list_req":
				this.pushSessionList().then(() => this.ack(client, msg.reqId, true));
				return;
			case "session_search":
				this.handleSessionSearch(client, msg);
				return;
			case "session_subscribe":
				this.handleSubscribe(client, msg);
				return;
			case "session_create":
				this.handleSessionCreate(client, msg);
				return;
			case "session_fork":
				this.handleSessionFork(client, msg);
				return;
			case "session_archive":
				this.handleSessionArchive(client, msg);
				return;
			case "work_delete_workspace":
				this.handleWorkDeleteWorkspace(client, msg);
				return;
			case "work_rename_workspace":
				this.handleWorkRenameWorkspace(client, msg);
				return;
			case "work_rename_session":
				this.handleWorkRenameSession(client, msg);
				return;
			case "history_page":
				this.handleHistoryPage(client, msg);
				return;
			case "work_send":
				this.handleSend(client, msg);
				return;
			case "work_cancel":
				this.handleCancel(client, msg);
				return;
			case "queue_req":
				this.handleQueueReq(client, msg);
				return;
			case "queue_edit":
				this.handleQueueEdit(client, msg);
				return;
			case "queue_remove":
				this.handleQueueRemove(client, msg);
				return;
			case "queue_send_now":
				this.handleQueueSendNow(client, msg);
				return;
			case "queue_resume":
				this.handleQueueResume(client, msg);
				return;
			case "model_catalog_req":
				this.handleModelCatalog(client, msg);
				return;
			case "work_select_model":
				this.handleSelectModel(client, msg);
				return;
			case "permission_catalog_req":
				this.handlePermissionCatalog(client, msg);
				return;
			case "session_stats_req":
				this.handleSessionStats(client, msg);
				return;
			case "subagents_req":
				this.handleSubagents(client, msg);
				return;
			case "session_preset_req":
				this.handleSessionPreset(client, msg);
				return;
			case "work_select_permission":
				this.handleSelectPermission(client, msg);
				return;
			case "commands_list":
				this.handleCommandsList(client, msg);
				return;
			case "mention_query":
				this.handleMentionQuery(client, msg);
				return;
			case "file_list":
				this.handleFileList(client, msg);
				return;
			case "file_search":
				this.handleFileSearch(client, msg);
				return;
			case "file_read":
				this.handleFileRead(client, msg);
				return;
			case "attachment_read":
				this.handleAttachmentRead(client, msg);
				return;
			case "changes_summary":
				this.handleChangesSummary(client, msg);
				return;
			case "pending_interactions_req":
				this.handlePendingInteractionsReq(client, msg);
				return;
			case "approval_answer":
			case "question_answer":
				this.answerInteraction(client, msg);
				return;
			case "debug_probe":
				this.handleDebugProbe(client, msg.reqId);
				return;
			case "debug_call":
				this.handleDebugCall(client, msg.reqId, String(msg.service ?? ""), String(msg.method ?? ""), Array.isArray(msg.args) ? msg.args : []);
				return;
			default: return;
		}
	}
	/**
	
	* H1/H4/H7/H8: subscribe (or unsubscribe via an empty sessionId — the
	
	* app's leave-session path). Async because the existence probe rides the
	
	* host list; the ack only goes out AFTER that verdict so the phone sees
	
	* exactly one ack. Cards replay AFTER the snapshot lands (timeline first,
	
	* cards second) — the reconnect/subscribe path that used to lose live
	
	* cards entirely (replay was dead code: attach-time sessionId is null).
	
	*/
	async handleSubscribe(client, msg) {
		const requested = msg.sessionId || null;
		client.sessionId = requested;
		this.pushDeviceList();
		if (!requested) return this.ack(client, msg.reqId, true);
		const probe = await this.sessionProbe(requested);
		if (probe.exists === false) {
			if (client.sessionId === requested) {
				client.sessionId = null;
				this.pushDeviceList();
			}
			return this.ack(client, msg.reqId, false, "会话不存在（可能已被删除）");
		}
		this.ack(client, msg.reqId, true);
		this.pushQueueState(requested);
		this.pushSessionPreset(client, requested);
		const sinceSeq = typeof msg.sinceSeq === "number" && Number.isFinite(msg.sinceSeq) && msg.sinceSeq > 0 ? msg.sinceSeq : void 0;
		this.sendTo(client, {
			type: "session_snapshot_begin",
			sessionId: requested,
			reqId: msg.reqId
		});
		if (probe.blank) this.sendSnapshot(client, requested, [], 0, false, void 0, {
			reqId: msg.reqId,
			kind: "full",
			headSeq: 0
		});
		else await this.pushSnapshot(client, requested, sinceSeq, msg.reqId);
		this.replayPendingInteractions(client);
		this.sendTo(client, this.buildApprovalState(requested));
		this.pollPendingInput();
	}
	/**
	
	* 需求4: replay the interactive cards for the requested session and hand
	
	* back an approval_state snapshot plus the card count. Requires an ACTIVE
	
	* subscription to that session on THIS connection — mirrors the push
	
	* routing doctrine (frames only flow to subscribers), so a card list can
	
	* never leak to a connection mirroring a different session.
	
	*/
	handlePendingInteractionsReq(client, msg) {
		if (client.sessionId !== msg.sessionId) return this.ack(client, msg.reqId, false, "未订阅该会话");
		this.replayPendingInteractions(client);
		this.sendTo(client, this.buildApprovalState(msg.sessionId));
		return this.ack(client, msg.reqId, true, void 0, { count: this.interactionCount(msg.sessionId) });
	}
	/** Live (incl. grace-window) + parked read-only interactive card count. */
	interactionCount(sessionId) {
		let n = 0;
		for (const e of this.pendingInteractions.values()) if (e.sessionId === sessionId) n++;
		for (const e of this.expiredInteractions.values()) if (e.sessionId === sessionId) n++;
		return n;
	}
	/**
	
	* Best-effort existence + blank probe for a subscribe target against the
	
	* host's session list. exists true/false only when the list is readable and
	
	* non-empty; null = unknown (host cold/unavailable) — the caller then lets
	
	* the snapshot flow decide instead of rejecting a subscribable session.
	
	* blank mirrors dsh's sessionListMetadata projection (`list.ts`
	
	* applySessionListMetadata: cleared by the first turn/start): a session
	
	* minted by `session_create` that never ran has no journal on disk, so the
	
	* snapshot path must not attempt a readSession on it.
	
	*/
	async sessionProbe(sessionId) {
		const sc = await this.awaitController(3e3);
		if (!sc || typeof sc.list !== "function") return {
			exists: null,
			blank: false
		};
		try {
			const items = this.extractItems(await sc.list());
			if (items.length === 0) return {
				exists: null,
				blank: false
			};
			const hit = items.find((it) => it?.origin !== "subagent" && String(it?.sessionId ?? it?.id ?? "") === sessionId);
			if (!hit) return {
				exists: false,
				blank: false
			};
			return {
				exists: true,
				blank: hit?.blank === true
			};
		} catch {
			return {
				exists: null,
				blank: false
			};
		}
	}
	mockSessions = [
		{
			sessionId: "mock-session-1",
			title: "修复登录页的空指针崩溃",
			updatedAt: Date.now() - 6e4,
			running: false,
			blank: false,
			cwd: "C:\\demo\\lens-app",
			preset: "standard"
		},
		{
			sessionId: "mock-session-2",
			title: "重构 WebSocket 重连逻辑",
			updatedAt: Date.now() - 36e5,
			running: false,
			blank: false,
			cwd: "C:\\demo\\lens-app",
			preset: "ptc"
		},
		{
			sessionId: "mock-session-3",
			title: "调研竞品的会话镜像方案",
			updatedAt: Date.now() - 72e5,
			running: false,
			blank: false,
			cwd: "C:\\demo\\research",
			preset: "minimal"
		}
	];
	mockWorkspaces = [{
		workspaceId: "mock-ws-lens-app",
		path: "C:\\demo\\lens-app",
		title: "lens-app"
	}, {
		workspaceId: "mock-ws-empty",
		path: "C:\\demo\\empty-ws",
		title: "empty-ws"
	}];
	mockStreams = new Map();
	/** 1.2.6 mock parity: per-session pending sends (`inbox.nextTurn` stand-in). */
	mockQueues = new Map();
	mockQueueSeq = 0;
	pushMockQueueState(sessionId, client) {
		const items = this.mockQueues.get(sessionId) ?? [];
		const running = this.mockStreams.has(sessionId);
		const revision = (this.queueRevisions.get(sessionId) ?? 0) + 1;
		this.queueRevisions.set(sessionId, revision);
		const frame = {
			type: "queue_state",
			sessionId,
			items: items.map((item) => ({
				...item,
				images: [...item.images],
				files: [...item.files]
			})),
			paused: items.some((i) => i.placement === "queued") && !running,
			running,
			revision
		};
		if (client) this.sendTo(client, frame);
		else this.forward(sessionId, frame);
	}
	/** Build the mock queue row (and its durable-ref echo) from one work_send. */
	mockQueueItemFromSend(msg) {
		const text = typeof msg.text === "string" ? msg.text : "";
		const images = [];
		for (const img of Array.isArray(msg.images) ? msg.images : []) {
			if (!img || typeof img.data !== "string") continue;
			const id = "mock-img-" + Buffer.from(img.data.slice(0, 24)).toString("hex").slice(0, 16);
			images.push({
				attachmentId: id,
				mediaType: img.mediaType ?? "image/jpeg",
				bytes: 0,
				width: 0,
				height: 0,
				...img.name ? { name: img.name } : {}
			});
		}
		const files = [];
		for (const f of Array.isArray(msg.files) ? msg.files : []) {
			if (!f || typeof f.name !== "string") continue;
			const id = "mock-file-" + Buffer.from(String(f.data ?? "").slice(0, 24)).toString("hex").slice(0, 16);
			files.push({
				attachmentId: id,
				name: f.name,
				bytes: 0
			});
		}
		this.mockQueueSeq += 1;
		return {
			id: `mock-q-${this.mockQueueSeq}`,
			placement: "queued",
			text,
			preview: queuePreview(text, images.length, files.length),
			images,
			files,
			...msg.requestId ? { requestId: String(msg.requestId) } : {},
			editable: true
		};
	}
	/**
	
	* Echo one queued mock message and stream its fabricated reply. On stream
	
	* end the next queued item starts automatically (the real driver's next turn
	
	* boundary), so the dev receiver exercises the whole queue lifecycle.
	
	*/
	startMockSend(sessionId, item) {
		const content = [];
		if (item.text) content.push({
			type: "text",
			text: item.text
		});
		for (const img of item.images) content.push({
			type: "image",
			attachment: {
				attachmentId: img.attachmentId,
				mediaType: img.mediaType ?? "image/jpeg",
				bytes: img.bytes ?? 0,
				width: img.width ?? 0,
				height: img.height ?? 0,
				...img.name ? { name: img.name } : {}
			}
		});
		for (const f of item.files) content.push({
			type: "file",
			attachment: {
				attachmentId: f.attachmentId,
				name: f.name,
				bytes: f.bytes ?? 0
			}
		});
		this.forward(sessionId, {
			type: "session_event",
			sessionId,
			event: {
				type: "user/message",
				seq: -1,
				time: Date.now(),
				data: { message: {
					role: "user",
					content,
					source: {
						kind: "user",
						...item.requestId ? { rpcId: item.requestId } : {}
					}
				} }
			}
		});
		this.forward(sessionId, {
			type: "session_state",
			sessionId,
			running: true
		});
		this.forward(sessionId, {
			type: "stream_frame",
			sessionId,
			frame: {
				type: "start",
				attemptId: "mock",
				revision: 1,
				turn: 2,
				step: 1
			}
		});
		const reply = `收到「${item.text.slice(0, 40)}」。这是 mock 模式的流式回复,用来验证手机端的流式渲染、光标动画与折叠交互。包含 \`code span\` 与多行文本。`;
		const prevStream = this.mockStreams.get(sessionId);
		if (prevStream) clearInterval(prevStream);
		let i = 0;
		const timer = setInterval(() => {
			if (i >= reply.length) {
				clearInterval(timer);
				this.mockStreams.delete(sessionId);
				this.forward(sessionId, {
					type: "stream_frame",
					sessionId,
					frame: {
						type: "end",
						attemptId: "mock",
						revision: 1,
						index: reply.length,
						outcome: {
							kind: "committed",
							eventType: "assistant/message",
							seq: 99
						}
					}
				});
				this.forward(sessionId, {
					type: "session_event",
					sessionId,
					event: {
						type: "assistant/message",
						seq: 99,
						time: Date.now(),
						data: {
							turn: 2,
							step: 1,
							message: {
								role: "assistant",
								content: [{
									type: "text",
									text: reply
								}]
							},
							usage: {
								inputTokens: 2100,
								outputTokens: reply.length
							}
						}
					}
				});
				this.forward(sessionId, {
					type: "session_state",
					sessionId,
					running: false,
					status: "completed"
				});
				const queue = this.mockQueues.get(sessionId) ?? [];
				const next = queue.shift();
				this.mockQueues.set(sessionId, queue);
				if (next) this.startMockSend(sessionId, next);
				else this.pushMockQueueState(sessionId);
				return;
			}
			const step = Math.min(3 + Math.floor(Math.random() * 6), reply.length - i);
			const piece = reply.slice(i, i + step);
			i += step;
			this.forward(sessionId, {
				type: "stream_frame",
				sessionId,
				frame: {
					type: "chunk",
					attemptId: "mock",
					revision: 1,
					index: i,
					time: Date.now(),
					chunk: {
						type: "text-delta",
						text: piece
					}
				}
			});
		}, 90);
		this.mockStreams.set(sessionId, timer);
		this.pushMockQueueState(sessionId);
	}
	onMockMessage(client, msg) {
		switch (msg.type) {
			case "ping":
				this.sendTo(client, { type: "pong" });
				return;
			case "session_list_req":
				this.broadcast({
					type: "session_list",
					sessions: this.mockSessions,
					workspaces: this.mockWorkspaces,
					archivedSessionIds: []
				});
				this.ack(client, msg.reqId, true);
				return;
			case "session_search": {
				const rawQuery = String(msg.query ?? "").trim();
				const q = rawQuery.toLowerCase();
				if (typeof msg.sessionId === "string" && msg.sessionId) {
					const sid = msg.sessionId;
					const now = Date.now();
					const pool = [
						{
							seq: 3,
							time: now - 118e3,
							field: "prompt",
							text: "登录页在空表单提交时会崩溃,帮我修一下"
						},
						{
							seq: 5,
							time: now - 116e3,
							field: "tool-call",
							text: "{\"path\":\"lib/login.dart\"}"
						},
						{
							seq: 6,
							time: now - 115e3,
							field: "tool-result",
							text: "class LoginPage extends StatefulWidget {...}"
						},
						{
							seq: 7,
							time: now - 114e3,
							field: "tool-call",
							text: "{\"path\":\"lib/login.dart\",\"old\":\"form.validate()\",\"new\":\"form?.validate()\"}"
						},
						{
							seq: 8,
							time: now - 113e3,
							field: "tool-result",
							text: "old string not found"
						},
						{
							seq: 10,
							time: now - 9e4,
							field: "response",
							text: "已修复:空表单时 `form` 为 null 导致崩溃。我把 `form.validate()` 改成了空安全的 `form?.validate()`,并在提交前加了空值检查。现在空表单提交会显示提示而不是崩溃。"
						}
					];
					const items = [];
					if (q) for (const p of pool) {
						const at = p.text.toLowerCase().indexOf(q);
						if (at < 0) continue;
						items.push({
							sessionId: sid,
							snippet: p.text,
							field: p.field,
							seq: p.seq,
							time: p.time,
							highlights: [{
								start: at,
								end: at + rawQuery.length
							}]
						});
					}
					this.sendTo(client, {
						type: "session_search_result",
						reqId: msg.reqId,
						query: msg.query,
						items,
						hasMore: false,
						available: true,
						complete: true,
						sessionId: sid,
						within: true
					});
					return;
				}
				const seen = new Set(Array.isArray(msg.seen) ? msg.seen.filter((x) => typeof x === "string") : []);
				const all = [];
				if (q) for (const s of this.mockSessions) {
					if (seen.has(s.sessionId)) continue;
					const title = s.title ?? s.sessionId;
					const titleHit = title.toLowerCase().includes(q);
					if (!titleHit && q.length < 1) continue;
					const snippet = `…这里是 ${title} 的对话内容,命中「${rawQuery}」的上下文片段…`;
					const hitAt = snippet.toLowerCase().indexOf(q);
					all.push({
						sessionId: s.sessionId,
						...s.title ? { title: s.title } : {},
						...s.cwd ? { cwd: s.cwd } : {},
						snippet,
						field: titleHit ? "title" : "response",
						...hitAt >= 0 ? { highlights: [{
							start: hitAt,
							end: hitAt + rawQuery.length
						}] } : {}
					});
				}
				const limit = msg.expanded === true ? 100 : 20;
				this.sendTo(client, {
					type: "session_search_result",
					reqId: msg.reqId,
					query: msg.query,
					items: all.slice(0, limit),
					hasMore: all.length > limit,
					available: true,
					complete: true,
					...msg.expanded === true ? { expanded: true } : {},
					...msg.continuation === true ? { continuation: true } : {}
				});
				return;
			}
			case "session_create": {
				if (msg.cwd && msg.workspaceId) {
					this.ack(client, msg.reqId, false, "cwd 与 workspaceId 只能传其一");
					return;
				}
				const sid = `mock-session-${Date.now()}`;
				const cwd = msg.cwd ?? this.mockSessions[0]?.cwd ?? "C:\\demo\\lens-app";
				const preset = typeof msg.preset === "string" && msg.preset ? msg.preset : "standard";
				this.mockSessions = [{
					sessionId: sid,
					title: "(新会话)",
					updatedAt: Date.now(),
					running: false,
					blank: true,
					cwd,
					preset
				}, ...this.mockSessions];
				this.broadcast({
					type: "session_list",
					sessions: this.mockSessions,
					workspaces: this.mockWorkspaces,
					archivedSessionIds: []
				});
				this.ack(client, msg.reqId, true, void 0, {
					sessionId: sid,
					preset
				});
				return;
			}
			case "session_fork": {
				const srcRow = this.mockSessions.find((r) => r.sessionId === msg.sessionId);
				if (!srcRow) {
					this.ack(client, msg.reqId, false, "源会话不存在");
					return;
				}
				const childId = `mock-session-fork-${Date.now()}`;
				const base = (msg.title ?? srcRow.title ?? "").trim();
				const taken = new Set(this.mockSessions.map((r) => r.title).filter((t) => !!t));
				const nextTitle = this.nextForkTitle(base, taken);
				this.mockSessions = [{
					sessionId: childId,
					title: nextTitle,
					updatedAt: Date.now(),
					running: false,
					blank: false,
					cwd: srcRow.cwd
				}, ...this.mockSessions];
				this.broadcast({
					type: "session_list",
					sessions: this.mockSessions,
					workspaces: this.mockWorkspaces,
					archivedSessionIds: []
				});
				this.ack(client, msg.reqId, true, void 0, { sessionId: childId });
				return;
			}
			case "session_archive": {
				const before = this.mockSessions.length;
				this.mockSessions = this.mockSessions.filter((r) => r.sessionId !== msg.sessionId);
				this.broadcast({
					type: "session_list",
					sessions: this.mockSessions,
					workspaces: this.mockWorkspaces,
					archivedSessionIds: []
				});
				this.ack(client, msg.reqId, this.mockSessions.length < before || msg.unarchive === true, void 0, { archivedSessionIds: [] });
				return;
			}
			case "work_delete_workspace": {
				const before = this.mockWorkspaces.length;
				this.mockWorkspaces = this.mockWorkspaces.filter((r) => r.workspaceId !== msg.workspaceId);
				if (this.mockWorkspaces.length === before) {
					this.ack(client, msg.reqId, false, "工作区不存在");
					return;
				}
				this.broadcast({
					type: "session_list",
					sessions: this.mockSessions,
					workspaces: this.mockWorkspaces,
					archivedSessionIds: []
				});
				this.ack(client, msg.reqId, true, void 0, { workspaceId: msg.workspaceId });
				return;
			}
			case "work_rename_workspace": {
				const title = typeof msg.title === "string" ? msg.title.trim() : "";
				if (!title) {
					this.ack(client, msg.reqId, false, "工作区名称不能为空");
					return;
				}
				const target = this.mockWorkspaces.find((r) => r.workspaceId === msg.workspaceId);
				if (!target) {
					this.ack(client, msg.reqId, false, "工作区不存在");
					return;
				}
				if (this.mockWorkspaces.some((r) => r.workspaceId !== msg.workspaceId && (r.title ?? "") === title)) {
					this.ack(client, msg.reqId, false, `已存在名为“${title}”的工作区。`);
					return;
				}
				this.mockWorkspaces = this.mockWorkspaces.map((r) => r.workspaceId === msg.workspaceId ? {
					...r,
					title
				} : r);
				this.broadcast({
					type: "session_list",
					sessions: this.mockSessions,
					workspaces: this.mockWorkspaces,
					archivedSessionIds: []
				});
				this.ack(client, msg.reqId, true, void 0, {
					workspaceId: msg.workspaceId,
					title
				});
				return;
			}
			case "work_rename_session": {
				const title = typeof msg.title === "string" ? msg.title.trim() : "";
				if (!title) {
					this.ack(client, msg.reqId, false, "会话名称不能为空");
					return;
				}
				const target = this.mockSessions.find((r) => r.sessionId === msg.sessionId);
				if (!target) {
					this.ack(client, msg.reqId, false, "会话不存在");
					return;
				}
				this.mockSessions = this.mockSessions.map((r) => r.sessionId === msg.sessionId ? {
					...r,
					title
				} : r);
				this.broadcast({
					type: "session_list",
					sessions: this.mockSessions,
					workspaces: this.mockWorkspaces,
					archivedSessionIds: []
				});
				this.ack(client, msg.reqId, true, void 0, {
					sessionId: msg.sessionId,
					title
				});
				return;
			}
			case "session_subscribe": {
				client.sessionId = msg.sessionId || null;
				this.pushDeviceList();
				this.ack(client, msg.reqId, true);
				const sid = msg.sessionId;
				if (!sid) return;
				this.pushMockQueueState(sid);
				const mockPreset = this.mockSessions.find((r) => r.sessionId === sid)?.preset;
				if (mockPreset) this.sendTo(client, {
					type: "session_preset",
					sessionId: sid,
					preset: mockPreset
				});
				this.sendTo(client, {
					type: "session_snapshot_begin",
					sessionId: sid,
					reqId: msg.reqId
				});
				const now = Date.now();
				const sinceSeq = typeof msg.sinceSeq === "number" && Number.isFinite(msg.sinceSeq) && msg.sinceSeq > 0 ? msg.sinceSeq : void 0;
				const blankMock = this.mockSessions.find((r) => r.sessionId === sid)?.blank === true;
				const mockHeadSeq = blankMock ? 0 : 12;
				const mockEvents = blankMock ? [] : [
					{
						type: "session/title",
						seq: 0,
						time: now - 12e4,
						data: { title: "修复登录页的空指针崩溃" }
					},
					{
						type: "user/message",
						seq: 3,
						time: now - 118e3,
						data: {
							content: [{
								type: "text",
								text: "登录页在空表单提交时会崩溃,帮我修一下"
							}],
							source: {
								kind: "user",
								rpcId: "seed-rpc-1"
							},
							role: "user",
							id: "seed-1"
						}
					},
					{
						type: "turn/start",
						seq: 4,
						time: now - 117e3,
						data: { turn: 1 }
					},
					{
						type: "tool/call",
						seq: 5,
						time: now - 116e3,
						data: {
							turn: 1,
							step: 1,
							callId: "c1",
							name: "read",
							arguments: JSON.stringify({ path: "lib/login.dart" })
						}
					},
					{
						type: "tool/result",
						seq: 6,
						time: now - 115e3,
						data: {
							turn: 1,
							step: 1,
							message: {
								role: "tool",
								source: {
									kind: "tool",
									callId: "c1"
								},
								toolCallId: "c1",
								content: [{
									type: "text",
									text: "class LoginPage extends StatefulWidget {...}"
								}],
								isError: false
							}
						}
					},
					{
						type: "tool/call",
						seq: 7,
						time: now - 114e3,
						data: {
							turn: 1,
							step: 2,
							callId: "c2",
							name: "edit",
							arguments: JSON.stringify({
								path: "lib/login.dart",
								old: "form.validate()",
								new: "form?.validate()"
							})
						}
					},
					{
						type: "tool/result",
						seq: 8,
						time: now - 113e3,
						data: {
							turn: 1,
							step: 2,
							error: {
								name: "ToolError",
								code: "apply_failed"
							},
							message: {
								role: "tool",
								source: {
									kind: "tool",
									callId: "c2"
								},
								toolCallId: "c2",
								content: [{
									type: "text",
									text: "old string not found"
								}],
								isError: true
							}
						}
					},
					{
						type: "assistant/message",
						seq: 10,
						time: now - 9e4,
						data: {
							turn: 1,
							step: 2,
							message: {
								role: "assistant",
								content: [{
									type: "text",
									text: "已修复:空表单时 `form` 为 null 导致崩溃。我把 `form.validate()` 改成了空安全的 `form?.validate()`,并在提交前加了空值检查。现在空表单提交会显示提示而不是崩溃。"
								}]
							},
							usage: {
								inputTokens: 1840,
								outputTokens: 96
							}
						}
					},
					{
						type: "workspace/changes",
						seq: 11,
						time: now - 89500,
						data: { turn: 1 }
					},
					{
						type: "turn/end",
						seq: 12,
						time: now - 89e3,
						data: {
							turn: 1,
							reason: { kind: "completed" }
						}
					}
				];
				const plan = this.snapshotPlan(sinceSeq, mockEvents);
				this.sendSnapshot(client, sid, mockEvents, mockHeadSeq, false, plan.reset ? void 0 : sinceSeq, {
					reqId: msg.reqId,
					kind: plan.kind,
					headSeq: mockHeadSeq,
					sinceRequested: sinceSeq,
					...plan.anchor ? { anchor: plan.anchor } : {},
					...plan.reset ? { reset: true } : {}
				});
				this.sendTo(client, {
					type: "session_state",
					sessionId: sid,
					running: false,
					status: "completed"
				});
				this.replayPendingInteractions(client);
				this.sendTo(client, this.buildApprovalState(sid));
				return;
			}
			case "history_page":
				this.sendTo(client, {
					type: "session_snapshot",
					sessionId: msg.sessionId,
					events: [],
					lastSeq: 99,
					hasMore: false
				});
				this.ack(client, msg.reqId, true);
				return;
			case "work_send": {
				const sid = msg.sessionId;
				if (msg.asPrompt !== true && typeof msg.text === "string" && msg.text.trimStart().startsWith("/")) {
					const token = msg.text.trim().slice(1).split(/\s/, 1)[0] ?? "";
					const cid = "mock-cmd-" + Date.now();
					this.forward(sid, {
						type: "session_event",
						sessionId: sid,
						event: {
							type: "command/run",
							seq: -1,
							time: Date.now(),
							data: {
								commandId: cid,
								name: token,
								source: { kind: "user" }
							}
						}
					});
					this.ack(client, msg.reqId, true, void 0, {
						requestId: msg.requestId,
						command: {
							commandId: cid,
							kind: "success",
							text: "(mock) 命令已执行: /" + token
						}
					});
					this.forward(sid, {
						type: "session_event",
						sessionId: sid,
						event: {
							type: "command/done",
							seq: -1,
							time: Date.now(),
							data: {
								commandId: cid,
								kind: "success",
								text: "(mock) 命令已执行: /" + token
							}
						}
					});
					return;
				}
				this.ack(client, msg.reqId, true, void 0, { requestId: msg.requestId });
				const item = this.mockQueueItemFromSend(msg);
				if (this.mockStreams.has(sid)) {
					const queue = this.mockQueues.get(sid) ?? [];
					queue.push(item);
					this.mockQueues.set(sid, queue);
					this.pushMockQueueState(sid);
					return;
				}
				this.startMockSend(sid, item);
				return;
			}
			case "work_cancel": {
				this.ack(client, msg.reqId, true);
				const t = this.mockStreams.get(msg.sessionId);
				if (t) {
					clearInterval(t);
					this.mockStreams.delete(msg.sessionId);
					this.forward(msg.sessionId, {
						type: "stream_frame",
						sessionId: msg.sessionId,
						frame: {
							type: "end",
							attemptId: "mock",
							revision: 1,
							index: 0,
							outcome: { kind: "abandoned" }
						}
					});
					this.forward(msg.sessionId, {
						type: "session_state",
						sessionId: msg.sessionId,
						running: false,
						status: "interrupted"
					});
				}
				this.pushMockQueueState(msg.sessionId);
				return;
			}
			case "queue_req": {
				if (client.sessionId !== msg.sessionId) {
					this.ack(client, msg.reqId, false, "未订阅该会话");
					return;
				}
				this.pushMockQueueState(msg.sessionId, client);
				this.ack(client, msg.reqId, true);
				return;
			}
			case "queue_edit": {
				const text = typeof msg.text === "string" ? msg.text.trim() : "";
				const queue = this.mockQueues.get(msg.sessionId) ?? [];
				const item = queue.find((i) => i.id === msg.itemId);
				if (!item) {
					this.ack(client, msg.reqId, false, "该消息已不在队列中");
					return;
				}
				if (!text) {
					this.ack(client, msg.reqId, false, "消息内容不能为空");
					return;
				}
				item.text = text;
				item.preview = queuePreview(text, item.images.length, item.files.length);
				this.pushMockQueueState(msg.sessionId);
				this.ack(client, msg.reqId, true);
				return;
			}
			case "queue_remove": {
				const queue = this.mockQueues.get(msg.sessionId) ?? [];
				const next = queue.filter((i) => i.id !== msg.itemId);
				if (next.length === queue.length) {
					this.ack(client, msg.reqId, false, "该消息已不在队列中");
					return;
				}
				this.mockQueues.set(msg.sessionId, next);
				this.pushMockQueueState(msg.sessionId);
				this.ack(client, msg.reqId, true);
				return;
			}
			case "queue_send_now": {
				const queue = this.mockQueues.get(msg.sessionId) ?? [];
				const index = queue.findIndex((i) => i.id === msg.itemId);
				if (index < 0) {
					this.ack(client, msg.reqId, false, "该消息已不在队列中");
					return;
				}
				const item = queue[index];
				if (this.mockStreams.has(msg.sessionId)) {
					queue.splice(index, 1);
					queue.unshift(item);
					this.mockQueues.set(msg.sessionId, queue);
					this.pushMockQueueState(msg.sessionId);
					this.ack(client, msg.reqId, true);
					return;
				}
				queue.splice(index, 1);
				this.mockQueues.set(msg.sessionId, queue);
				this.startMockSend(msg.sessionId, item);
				this.ack(client, msg.reqId, true);
				return;
			}
			case "queue_resume": {
				const queue = this.mockQueues.get(msg.sessionId) ?? [];
				if (queue.length === 0) {
					this.pushMockQueueState(msg.sessionId);
					this.ack(client, msg.reqId, true, void 0, { empty: true });
					return;
				}
				if (this.mockStreams.has(msg.sessionId)) {
					this.pushMockQueueState(msg.sessionId);
					this.ack(client, msg.reqId, true);
					return;
				}
				const next = queue.shift();
				this.mockQueues.set(msg.sessionId, queue);
				this.startMockSend(msg.sessionId, next);
				this.ack(client, msg.reqId, true);
				return;
			}
			case "commands_list":
				this.ack(client, msg.reqId, true, void 0, {
					commands: [
						{
							name: "goal",
							description: "Set or review the session goal",
							aliases: ["goal", "目标"]
						},
						{
							name: "plan",
							description: "Enter plan mode",
							aliases: ["plan", "计划"]
						},
						{
							name: "feedback",
							description: "Send feedback about the harness",
							aliases: ["feedback", "反馈"]
						},
						{
							name: "compact",
							description: "Compact the session context",
							aliases: ["compact", "压缩"]
						},
						{
							name: "permission",
							description: "Switch permission presets",
							aliases: ["permission", "权限"]
						},
						{
							name: "export",
							description: "Export the session log",
							aliases: ["export", "导出"]
						}
					],
					skills: [{
						kind: "skill",
						name: "english-phrase",
						description: "英语笔记本(仅用户可调用)",
						modelInvocable: false
					}, {
						kind: "skill",
						name: "code-review",
						description: "Review the current diff for issues",
						modelInvocable: true
					}]
				});
				return;
			case "mention_query": {
				const q = String(msg.query ?? "");
				this.ack(client, msg.reqId, true, void 0, {
					files: [
						{
							path: "lib/main.dart",
							kind: "file"
						},
						{
							path: "lib/core/api.dart",
							kind: "file"
						},
						{
							path: "packages",
							kind: "directory"
						},
						{
							path: "docs/protocol.md",
							kind: "file"
						}
					].filter((f) => q === "" || f.path.includes(q)),
					sessions: [{
						label: "演示会话A",
						mention: "@[演示会话A](dsh-session:bW9jay1h)"
					}, {
						label: "演示会话B",
						mention: "@[演示会话B](dsh-session:bW9jay1i)"
					}].filter((s) => q === "" || s.label.includes(q))
				});
				return;
			}
			case "model_catalog_req":
				this.ack(client, msg.reqId, true, void 0, {
					default: {
						provider: "deepseek-official",
						model: "deepseek-flash",
						reasoningEffort: "high"
					},
					routableProviders: ["deepseek-official", "zai-coding-cn"],
					groups: [{
						id: "deepseek-official",
						name: "DeepSeek",
						models: [{
							id: "deepseek-flash",
							name: "DeepSeek-V4.1-Flash",
							reasoning: {
								efforts: [
									{
										id: "off",
										name: "Off"
									},
									{
										id: "low",
										name: "Low"
									},
									{
										id: "high",
										name: "High",
										description: "默认平衡"
									},
									{
										id: "max",
										name: "Max"
									}
								],
								defaultEffort: "high"
							}
						}, {
							id: "deepseek-v4-pro",
							name: "DeepSeek-V4-Pro",
							description: "更强代理编码与复杂推理",
							reasoning: {
								efforts: [{
									id: "high",
									name: "High"
								}],
								defaultEffort: "high"
							}
						}]
					}, {
						id: "zai-coding-cn",
						name: "Zhipu",
						models: [{
							id: "glm-5.3-flash",
							name: "GLM-5.3-Flash",
							reasoning: {
								efforts: [],
								defaultEffort: null
							}
						}]
					}],
					failures: []
				});
				return;
			case "work_select_model":
				this.ack(client, msg.reqId, true, void 0, { selected: {
					provider: msg.provider,
					model: msg.model,
					...msg.reasoningEffort ? { reasoningEffort: msg.reasoningEffort } : {}
				} });
				return;
			case "permission_catalog_req":
				this.ack(client, msg.reqId, true, void 0, {
					options: [
						{
							value: "read-only",
							name: "仅可查看"
						},
						{
							value: "workspace-write",
							name: "工作区内修改"
						},
						{
							value: "danger-full-access",
							name: "完全权限"
						},
						{
							value: "auto",
							name: "自动审查"
						}
					],
					current: "workspace-write",
					defaultPreset: "workspace-write",
					writable: true
				});
				return;
			case "work_select_permission": {
				const mockAllowed = [
					"read-only",
					"workspace-write",
					"danger-full-access",
					"auto"
				];
				const mockName = String(msg.permission ?? "").trim();
				if (!mockAllowed.includes(mockName)) {
					this.ack(client, msg.reqId, false, `未知权限档位: ${mockName}`);
					return;
				}
				this.forward(msg.sessionId, {
					type: "permission_changed",
					sessionId: msg.sessionId,
					permission: mockName
				});
				this.ack(client, msg.reqId, true, void 0, { selected: mockName });
				return;
			}
			case "session_stats_req":
				this.ack(client, msg.reqId, true, void 0, {
					contextWindow: 128e3,
					pressureTokens: 26400,
					projectedTokens: 28160,
					uncachedInputTokens: 184,
					outputTokens: 4320,
					cacheReadTokens: 9800,
					cacheWriteTokens: 16,
					turns: 6,
					steps: 11,
					llmMs: 62e3,
					toolMs: 18e3,
					ttftMs: 3300,
					ttftSteps: 11,
					decodeMs: 17500,
					decodeTokens: 3535
				});
				return;
			case "subagents_req":
				this.ack(client, msg.reqId, true, void 0, {
					subagents: [
						{
							id: "mock-sub-1",
							label: "调研登录页崩溃",
							mode: "continuable",
							running: true,
							activity: "running",
							hasChildren: false
						},
						{
							id: "mock-sub-2",
							label: "修复依赖版本",
							mode: "one-shot",
							running: false,
							activity: "inactive",
							hasChildren: false
						},
						{
							id: "mock-sub-3",
							label: "汇总改动",
							mode: "continuable",
							running: false,
							activity: "inactive",
							hasChildren: true
						}
					],
					parentAvailable: true
				});
				return;
			case "session_preset_req": {
				const row = this.mockSessions.find((r) => r.sessionId === msg.sessionId);
				this.ack(client, msg.reqId, row?.preset != null, row?.preset ? void 0 : "未获取到会话模式", row?.preset ? { preset: row.preset } : void 0);
				return;
			}
			case "file_list": {
				const dir = msg.path === "." ? "" : `${msg.path}/`;
				this.ack(client, msg.reqId, true, void 0, {
					path: msg.path,
					entries: [
						{
							name: "lib",
							type: "directory"
						},
						{
							name: "assets",
							type: "directory"
						},
						{
							name: "README.md",
							type: "file",
							size: 2048
						},
						{
							name: "main.dart",
							type: "file",
							size: 12340
						}
					].map((e) => ({
						...e,
						name: dir === "" ? e.name : e.name
					}))
				});
				return;
			}
			case "file_search": {
				const q = (msg.query ?? "").trim().toLowerCase();
				const mockRows = [
					{
						path: "lib",
						name: "lib",
						type: "directory"
					},
					{
						path: "assets",
						name: "assets",
						type: "directory"
					},
					{
						path: "README.md",
						name: "README.md",
						type: "file",
						size: 2048,
						mtimeMs: Date.now()
					},
					{
						path: "lib/login.dart",
						name: "login.dart",
						type: "file",
						size: 12340,
						mtimeMs: Date.now()
					},
					{
						path: "lib/main.dart",
						name: "main.dart",
						type: "file",
						size: 8832,
						mtimeMs: Date.now()
					},
					{
						path: "assets/logo.png",
						name: "logo.png",
						type: "file",
						size: 4096,
						mtimeMs: Date.now()
					}
				];
				this.ack(client, msg.reqId, true, void 0, {
					path: msg.path ?? ".",
					entries: q ? mockRows.filter((e) => e.name.toLowerCase().includes(q)) : mockRows.filter((e) => e.type === "file"),
					truncated: false,
					scanned: mockRows.length
				});
				return;
			}
			case "file_read":
				this.ack(client, msg.reqId, true, void 0, {
					path: msg.path,
					offset: 0,
					bytesRead: 64,
					totalSize: 64,
					eof: true,
					dataBase64: Buffer.from(`# ${msg.path}\n\n这是 mock 模式的文件预览内容。\nLine 3\nLine 4\n`, "utf8").toString("base64")
				});
				return;
			case "changes_summary":
				this.ack(client, msg.reqId, true, void 0, {
					turn: 1,
					cwd: "C:\\demo\\lens-app",
					files: [{
						path: "lib/login.dart",
						display: "lib/login.dart",
						added: 24,
						deleted: 3
					}],
					total: 1,
					added: 24,
					deleted: 3
				});
				return;
			case "attachment_read":
				this.ack(client, msg.reqId, true, void 0, {
					attachment: msg.attachment,
					dataBase64: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
				});
				return;
			case "approval_answer":
			case "question_answer":
				this.ack(client, msg.reqId, true);
				this.forward(msg.sessionId, {
					type: "approval_resolved",
					sessionId: msg.sessionId,
					id: String(msg.id ?? ""),
					outcome: msg.type === "approval_answer" ? String(msg.outcome ?? "") : "answered"
				});
				return;
			case "pending_interactions_req": {
				if (client.sessionId !== msg.sessionId) {
					this.ack(client, msg.reqId, false, "未订阅该会话");
					return;
				}
				this.replayPendingInteractions(client);
				this.sendTo(client, this.buildApprovalState(msg.sessionId));
				this.ack(client, msg.reqId, true, void 0, { count: this.interactionCount(msg.sessionId) });
				return;
			}
			default: return;
		}
	}
	requireController() {
		this.probeSessionController();
		return this.sc;
	}
	/**
	
	* Wait (≤5s) for the host's sessionController to mount — phone-lens loads
	
	* before the API controllers on some boots, and a request landing inside
	
	* that window must not hard-fail ("服务不可用") when waiting one beat fixes it.
	
	* A probe loop that ends WITHOUT the controller is cached for
	
	* CONTROLLER_PROBE_TTL_MS: every 5s poll/list used to re-spin a full 5s
	
	* probe loop against a host that simply lacks the controller (H16).
	
	*/
	async awaitController(timeoutMs = 5e3) {
		if (Date.now() - this.controllerProbeFailedAt < WorkBridge.CONTROLLER_PROBE_TTL_MS) return null;
		const deadline = Date.now() + timeoutMs;
		for (;;) {
			this.probeSessionController();
			if (this.sc) return this.sc;
			if (Date.now() >= deadline) {
				this.controllerProbeFailedAt = Date.now();
				return null;
			}
			await new Promise((r) => setTimeout(r, 250));
		}
	}
	extractItems(result) {
		if (Array.isArray(result)) return result;
		if (result && typeof result === "object") for (const key of [
			"items",
			"sessions",
			"list"
		]) {
			const v = result[key];
			if (Array.isArray(v)) return v;
		}
		return [];
	}
	/**
	
	* 1.2.5 / 1.3.8: dialogue-content search delegated to dsh's own session
	
	* search — read-only, never activates a matching cold session.
	
	*
	
	* dsh 0.4.0 exposes `sessionController.searchStream(request, signal)` — a
	
	* cold-safe stream over the built-in `ctx.sessionSearch` SQLite FTS index
	
	* (titles, prompts, responses, thinking, tool calls; the same index the
	
	* desktop sidebar searches). `matches` frames carry `{sessionId, title?,
	
	* field, snippet, highlights}` and the terminal `done` frame carries
	
	* `{hasMore, available, complete, progress?}`. We collect the bounded first
	
	* page (or expanded window) into one result frame and join `cwd` (and a
	
	* fallback title) from `sc.list()` — searchStream hits have no cwd.
	
	*
	
	* Legacy dsh (0.3.x) only has `search(request, signal)` returning
	
	* `{items:[{sessionId, snippet}], hasMore}`; keep that path as fallback so
	
	* old deployments don't regress. A newer search from the same client aborts
	
	* the previous one (two overlapping sweeps would burn host work for nothing).
	
	* A 10s watchdog turns a wedged provider into `error: "搜索超时"`.
	
	*/
	async handleSessionSearch(client, msg) {
		const query = String(msg.query ?? "").trim().replace(/\0/g, "").slice(0, 500);
		if (!query) {
			this.ack(client, msg.reqId, false, "搜索关键词不能为空");
			return;
		}
		const sendResult = (items, hasMore, extra) => {
			this.sendTo(client, {
				type: "session_search_result",
				reqId: msg.reqId,
				query,
				items,
				hasMore,
				...extra?.unavailable ? { unavailable: true } : {},
				...extra?.error ? { error: extra.error } : {},
				...extra?.available === void 0 ? {} : { available: extra.available },
				...extra?.complete === void 0 ? {} : { complete: extra.complete },
				...extra?.indexState ? { indexState: extra.indexState } : {},
				...extra?.expanded ? { expanded: true } : {},
				...extra?.continuation ? { continuation: true } : {},
				...extra?.sessionId ? { sessionId: extra.sessionId } : {},
				...extra?.within ? { within: true } : {}
			});
		};
		const withinSessionId = typeof msg.sessionId === "string" ? msg.sessionId.trim().slice(0, 200) : "";
		if (withinSessionId) {
			client.searchAbort?.abort();
			const ac$1 = new AbortController();
			client.searchAbort = ac$1;
			const timer$1 = setTimeout(() => ac$1.abort(), 1e4);
			const unref$1 = timer$1.unref;
			if (typeof unref$1 === "function") unref$1.call(timer$1);
			try {
				const ctx = this.ctx;
				const svc = typeof ctx.get === "function" ? ctx.get("sessionSearch") : void 0;
				if (!svc || typeof svc.searchSession !== "function") {
					sendResult([], false, {
						unavailable: true,
						sessionId: withinSessionId,
						within: true
					});
					return;
				}
				let caps;
				try {
					caps = typeof svc.capabilities === "function" ? svc.capabilities() : void 0;
				} catch {}
				if (caps && caps.enabled === false) {
					sendResult([], false, {
						unavailable: true,
						sessionId: withinSessionId,
						within: true
					});
					return;
				}
				const maxLimit = Number.isSafeInteger(caps?.maxLimit) && caps.maxLimit > 0 ? Math.min(100, caps.maxLimit) : 100;
				const res = await svc.searchSession({
					sessionId: withinSessionId,
					query,
					fields: [
						"prompt",
						"response",
						"thinking",
						"tool-call",
						"tool-result"
					],
					limit: maxLimit
				}, { signal: ac$1.signal });
				if (client.searchAbort !== ac$1) return;
				if (ac$1.signal.aborted) {
					sendResult([], false, {
						error: "搜索超时",
						sessionId: withinSessionId,
						within: true
					});
					return;
				}
				const FIELD_RANK = {
					prompt: 0,
					thinking: 1,
					response: 2,
					"tool-call": 3,
					"tool-result": 4
				};
				const CONTENT_FIELDS = new Set([
					"prompt",
					"thinking",
					"response",
					"tool-call",
					"tool-result"
				]);
				const hits = [];
				const seenKeys = new Set();
				for (const raw of Array.isArray(res?.items) ? res.items : []) {
					const field = typeof raw?.field === "string" && CONTENT_FIELDS.has(raw.field) ? raw.field : void 0;
					const seq = Number(raw?.seq);
					const time = Number(raw?.time);
					if (!field || !Number.isSafeInteger(seq) || seq < 0) continue;
					const key = `${seq}|${field}`;
					if (seenKeys.has(key)) continue;
					seenKeys.add(key);
					const snippet = String(raw?.snippet ?? "");
					const highlights = [];
					if (Array.isArray(raw?.highlights)) {
						for (const h of raw.highlights) {
							const start = Number(h?.start);
							const end = Number(h?.end);
							if (Number.isInteger(start) && Number.isInteger(end) && start >= 0 && end > start && end <= snippet.length) highlights.push({
								start,
								end
							});
						}
						highlights.sort((a, b) => a.start - b.start || a.end - b.end);
					}
					hits.push({
						sessionId: withinSessionId,
						...typeof res?.cwd === "string" && res.cwd ? { cwd: res.cwd } : {},
						snippet,
						field,
						seq,
						...Number.isFinite(time) ? { time } : {},
						...highlights.length ? { highlights } : {}
					});
				}
				hits.sort((a, b) => (a.seq ?? 0) - (b.seq ?? 0) || (FIELD_RANK[a.field ?? ""] ?? 9) - (FIELD_RANK[b.field ?? ""] ?? 9));
				sendResult(hits, res?.hasMore === true, {
					available: true,
					complete: res?.complete === true,
					sessionId: withinSessionId,
					within: true
				});
			} catch (error) {
				if (client.searchAbort !== ac$1) return;
				const text = String(error);
				if (/session search is unavailable|session search is disabled|SESSION_SEARCH_DISABLED|does not mount/i.test(text)) sendResult([], false, {
					unavailable: true,
					sessionId: withinSessionId,
					within: true
				});
				else if (ac$1.signal.aborted) sendResult([], false, {
					error: "搜索超时",
					sessionId: withinSessionId,
					within: true
				});
				else {
					this.log("warn", `work session within-search failed: ${text.slice(0, 200)}`);
					sendResult([], false, {
						error: text.slice(0, 160),
						sessionId: withinSessionId,
						within: true
					});
				}
			} finally {
				clearTimeout(timer$1);
				if (client.searchAbort === ac$1) client.searchAbort = void 0;
			}
			return;
		}
		const sc = await this.awaitController();
		const hasStream = !!sc && typeof sc.searchStream === "function";
		const hasLegacy = !!sc && typeof sc.search === "function";
		if (!sc || !hasStream && !hasLegacy) {
			sendResult([], false, { unavailable: true });
			return;
		}
		client.searchAbort?.abort();
		const ac = new AbortController();
		client.searchAbort = ac;
		const timer = setTimeout(() => ac.abort(), 1e4);
		const unref = timer.unref;
		if (typeof unref === "function") unref.call(timer);
		try {
			let rawItems = [];
			let hasMore = false;
			let available;
			let complete;
			let indexState;
			if (hasStream) {
				const request = { query };
				if (msg.expanded === true) request.expanded = true;
				const seen = Array.isArray(msg.seen) ? msg.seen.filter((s) => typeof s === "string" && s.length > 0).slice(0, 100) : [];
				if (seen.length > 0) request.seen = seen;
				if (msg.continuation === true) request.continuation = true;
				let done = null;
				for await (const frame of sc.searchStream(request, ac.signal)) {
					if (client.searchAbort !== ac) return;
					if (frame?.type === "matches" && Array.isArray(frame.items)) rawItems.push(...frame.items);
					else if (frame?.type === "done") {
						done = frame;
						break;
					}
					if (ac.signal.aborted) break;
				}
				if (client.searchAbort !== ac) return;
				if (ac.signal.aborted) {
					sendResult([], false, { error: "搜索超时" });
					return;
				}
				if (done?.available === false) {
					sendResult([], false, { unavailable: true });
					return;
				}
				hasMore = done?.hasMore === true;
				available = done?.available === true;
				complete = done?.complete === true;
				const state = done?.progress?.state;
				if (state === "indexing" || state === "settled" || state === "failed") indexState = state;
			} else {
				const res = await sc.search({ query }, ac.signal);
				rawItems = Array.isArray(res?.items) ? res.items : [];
				hasMore = res?.hasMore === true;
			}
			const rows = new Map();
			if (typeof sc.list === "function") try {
				const listed = await sc.list();
				for (const it of this.extractItems(listed)) {
					const sid = String(it?.sessionId ?? it?.id ?? "");
					if (!sid) continue;
					const pTitle = it?.projections?.values?.title;
					const title = typeof pTitle === "string" && pTitle.trim() ? pTitle.trim() : void 0;
					const cwd = typeof it?.cwd === "string" && it.cwd ? it.cwd : void 0;
					rows.set(sid, {
						...title ? { title } : {},
						...cwd ? { cwd } : {}
					});
				}
			} catch {}
			if (client.searchAbort !== ac) return;
			const FIELDS = new Set([
				"title",
				"prompt",
				"response",
				"thinking",
				"tool-call",
				"tool-result"
			]);
			const items = [];
			for (const hit of rawItems) {
				const sid = String(hit?.sessionId ?? "");
				if (!sid) continue;
				const row = rows.get(sid);
				const hitTitle = typeof hit?.title === "string" && hit.title.trim() ? hit.title.trim() : void 0;
				const title = hitTitle ?? row?.title;
				const field = typeof hit?.field === "string" && FIELDS.has(hit.field) ? hit.field : void 0;
				const snippet = String(hit?.snippet ?? "");
				const highlights = [];
				if (Array.isArray(hit?.highlights)) {
					for (const h of hit.highlights) {
						const start = Number(h?.start);
						const end = Number(h?.end);
						if (Number.isInteger(start) && Number.isInteger(end) && start >= 0 && end > start && end <= snippet.length) highlights.push({
							start,
							end
						});
					}
					highlights.sort((a, b) => a.start - b.start || a.end - b.end);
				}
				items.push({
					sessionId: sid,
					...title ? { title } : {},
					...row?.cwd ? { cwd: row.cwd } : {},
					snippet,
					...field ? { field } : {},
					...highlights.length ? { highlights } : {}
				});
			}
			sendResult(items, hasMore, {
				...available === void 0 ? {} : { available },
				...complete === void 0 ? {} : { complete },
				...indexState ? { indexState } : {},
				...msg.expanded === true ? { expanded: true } : {},
				...msg.continuation === true ? { continuation: true } : {}
			});
		} catch (error) {
			if (client.searchAbort !== ac) return;
			const text = String(error);
			if (/session search is unavailable|session search is disabled|SESSION_SEARCH_DISABLED|does not mount/i.test(text)) {
				sendResult([], false, { unavailable: true });
				return;
			}
			if (ac.signal.aborted) {
				sendResult([], false, { error: "搜索超时" });
				return;
			}
			this.log("warn", `work session search failed: ${text.slice(0, 200)}`);
			sendResult([], false, { error: text.slice(0, 160) });
		} finally {
			clearTimeout(timer);
			if (client.searchAbort === ac) client.searchAbort = void 0;
		}
	}
	async pushSessionList() {
		if (!this.enabled() || this.clients.size === 0) return;
		const sc = await this.awaitController();
		if (!sc || typeof sc.list !== "function") {
			this.logOnce("sessionController.list unavailable");
			return;
		}
		try {
			const result = await sc.list();
			const archived = await this.archivedSessionIds();
			const sessions = this.extractItems(result).filter((it) => it?.origin !== "subagent").map((it) => {
				const sid = String(it?.sessionId ?? it?.id ?? "");
				if (!sid) return null;
				const cwd = typeof it?.cwd === "string" && it.cwd ? it.cwd : void 0;
				if (cwd) this.cwdCache.set(sid, cwd);
				const pTitle = it?.projections?.values?.title;
				const title = typeof pTitle === "string" && pTitle.trim() ? pTitle.trim() : void 0;
				const pPreset = it?.projections?.values?.agentPreset;
				const preset = typeof pPreset === "string" && pPreset ? pPreset : void 0;
				return {
					sessionId: sid,
					...title !== void 0 ? { title } : {},
					...preset !== void 0 ? { preset } : {},
					...it?.updatedAt !== void 0 ? { updatedAt: Number(it.updatedAt) || 0 } : {},
					...it?.running !== void 0 ? { running: !!it.running } : {},
					...it?.blank !== void 0 ? { blank: !!it.blank } : {},
					...cwd !== void 0 ? { cwd } : {}
				};
			}).filter((s) => !!s).filter((s) => !archived?.has(s.sessionId));
			await this.enrichSessionMeta(sessions);
			const wsInfo = await this.workspaceRows();
			const wsRows = wsInfo?.rows ?? null;
			if (wsInfo && wsInfo.bySession.size > 0) for (const s of sessions) {
				const wid = wsInfo.bySession.get(s.sessionId);
				if (wid) s.workspaceId = wid;
			}
			this.broadcast({
				type: "session_list",
				sessions,
				...wsRows ? { workspaces: wsRows } : {},
				...archived ? { archivedSessionIds: Array.from(archived).sort() } : {}
			});
		} catch (error) {
			this.log("warn", `work: session list failed: ${String(error)}`);
		}
	}
	workspaceRowsProbeLogged = false;
	/**
	
	* Best-effort workspace rows for session_list (contract A1): the desktop
	
	* workspace-registry entities projected as { workspaceId, path, title }.
	
	* Same candidate list as the archived-set probe, same risk face as
	
	* resolveWorkspaceId — svc.list may or may not accept the AbortSignal
	
	* (a stray extra argument is harmless on JS hosts). The entity getter is
	
	* `id`, NOT a `workspaceId` projection (dsh-workspace lib/index.js:76-104,
	
	* read from .tmp-dsh-asar) — hence String(r.id) here. The first candidate
	
	* answering a valid array wins; an EMPTY array is a valid answer (zero
	
	* registered workspaces) and is returned as-is, NOT filtered — the phone
	
	* groups exactly like the desktop. null = every candidate failed: the
	
	* session_list frame omits the field entirely (logged once so the service
	
	* name can be calibrated from boot.log). Never throws — a workspace probe
	
	* failure must not block the session list.
	
	*/
	async workspaceRows() {
		for (const svc of this.workspaceServiceCandidates()) try {
			if (typeof svc.list !== "function") continue;
			const rows = await svc.list(AbortSignal.timeout(5e3));
			if (!Array.isArray(rows)) continue;
			const { rows: out, bySession, skipped } = workspaceRowsFromList(rows, svc?.environments);
			if (rows.length > 0 && out.length === 0 && skipped > 0) this.logOnce("work: workspace rows carried no usable path (unrecognized workspace shape) — phone falls back to ungrouped");
			return {
				rows: out,
				bySession
			};
		} catch {}
		if (!this.workspaceRowsProbeLogged) {
			this.workspaceRowsProbeLogged = true;
			this.log("info", "work: workspace rows unavailable — session_list omits workspaces (calibrate workspace service name from this log)");
		}
		return null;
	}
	archivedProbeLogged = false;
	/**
	
	* Best-effort archived-session set. Archival is registry-global (workspace
	
	* domain state), NOT a SessionSummary field — the desktop workspace tree
	
	* partitions on it and hides archived rows by default, and the phone must
	
	* match. The workspace controller's service name is build-dependent: probe
	
	* a few candidates; failure only means no filtering (logged once so the
	
	* name can be calibrated from boot.log).
	
	*/
	/**
	
	* Workspace-domain service candidates (the desktop's ownership ledger).
	
	* Was three hand-rolled candidate lists that drifted apart (lane-10 L7:
	
	* archived-set probe / create-cwd mapping / archive-unarchive each had
	
	* their own, in different orders); callers filter by the method they need.
	
	*/
	workspaceServiceCandidates() {
		const ctx = this.ctx;
		const found = [];
		for (const name of [
			"workspaceController",
			"workspaceRegistry",
			"workspace",
			"apiWorkspaceController",
			"workspaces"
		]) try {
			const svc = typeof ctx.get === "function" ? ctx.get(name) : void 0;
			if (svc && typeof svc === "object") found.push(svc);
		} catch {}
		return found;
	}
	async archivedSessionIds() {
		for (const svc of this.workspaceServiceCandidates()) try {
			for (const m of [
				"getState",
				"domainState",
				"state"
			]) {
				if (typeof svc[m] !== "function") continue;
				let st;
				try {
					st = await svc[m]();
				} catch {
					st = await svc[m](AbortSignal.timeout(8e3));
				}
				const ids = st?.archivedSessionIds ?? st?.state?.archivedSessionIds;
				if (Array.isArray(ids)) return new Set(ids.map(String));
			}
			if (Array.isArray(svc.archivedSessionIds)) return new Set(svc.archivedSessionIds.map(String));
		} catch {}
		if (!this.archivedProbeLogged) {
			this.archivedProbeLogged = true;
			this.log("info", "work: archived-session set unavailable — archived sessions will list (calibrate workspace service name from this log)");
		}
		return null;
	}
	scheduleSessionListRefresh() {
		if (this.sessionListTimer || !this.enabled()) return;
		this.sessionListTimer = setTimeout(() => {
			this.sessionListTimer = null;
			this.pushSessionList();
		}, SESSION_LIST_DEBOUNCE_MS);
	}
	/**
	
	* Read a session's event history. Signature verified against the host's
	
	* typert schema (0.2.2-rc.1): events(args, signal) → {cursor, records:
	
	* [{type:'event', event: SessionWireEvent}], hasMore}.
	
	*/
	async readHistory(sessionId, beforeSeq, maxMessages) {
		const sc = await this.awaitController();
		if (!sc || typeof sc.events !== "function") return { error: "sessionController.events unavailable on this host" };
		try {
			const r = await sc.events({
				address: {
					kind: "session",
					sessionId
				},
				...beforeSeq !== void 0 ? { beforeSeq } : {},
				maxMessages
			}, AbortSignal.timeout(3e4));
			const rec = r ?? {};
			const rows = Array.isArray(rec.records) ? rec.records : [];
			return {
				events: prepareOutgoingEvents(rows.map((x) => x?.event ?? x)),
				hasMore: !!rec.hasMore
			};
		} catch (error) {
			return { error: String(error) };
		}
	}
	async pushSnapshot(client, sessionId, sinceSeq, reqId) {
		const sq = this.sessionQueryService();
		if (sq && typeof sq.readSession === "function") try {
			const reading = Promise.resolve(sq.readSession(sessionId));
			reading.catch(() => {});
			const full = await Promise.race([reading, new Promise((_, reject) => {
				const timer = setTimeout(() => reject(new Error("readSession timed out after 60000ms")), 6e4);
				const unref = timer.unref;
				if (typeof unref === "function") unref.call(timer);
			})]);
			const meta = full?.session ?? {};
			if (typeof meta.cwd === "string" && meta.cwd) this.cwdCache.set(sessionId, meta.cwd);
			const rawEvents = Array.isArray(full?.events) ? full.events : [];
			const lastSeq$1 = rawEvents.length > 0 ? Number(rawEvents[rawEvents.length - 1]?.seq ?? 0) : 0;
			const plan$1 = this.snapshotPlan(sinceSeq, rawEvents);
			this.sendSnapshot(client, sessionId, prepareOutgoingEvents(rawEvents), lastSeq$1, false, plan$1.reset ? void 0 : sinceSeq, {
				reqId,
				kind: plan$1.kind,
				headSeq: lastSeq$1,
				sinceRequested: sinceSeq,
				...plan$1.anchor ? { anchor: plan$1.anchor } : {},
				...plan$1.reset ? { reset: true } : {}
			});
			return;
		} catch (error) {
			this.logOnce(`readSession failed: ${String(error).slice(0, 200)}`);
		}
		const r = await this.readHistory(sessionId, void 0, 200);
		if ("error" in r) {
			this.logOnce(`history read failed: ${r.error.slice(0, 200)}`);
			this.sendSnapshot(client, sessionId, [], 0, false, sinceSeq, { reqId });
			return;
		}
		const lastSeq = r.events.length > 0 ? Number(r.events[r.events.length - 1]?.seq ?? 0) : 0;
		const plan = this.snapshotPlan(sinceSeq, r.events);
		this.sendSnapshot(client, sessionId, r.events, lastSeq, r.hasMore, plan.reset ? void 0 : sinceSeq, {
			reqId,
			kind: plan.kind,
			headSeq: lastSeq,
			sinceRequested: sinceSeq,
			...plan.anchor ? { anchor: plan.anchor } : {},
			...plan.reset ? { reset: true } : {}
		});
	}
	/**
	
	* 需求6: derive the snapshot kind/anchor/reset plan from the request's
	
	* sinceSeq against the event list (first match wins):
	
	* - no sinceSeq → full;
	
	* - sinceSeq > headSeq → reset replay full (the phone's cached head ran
	
	*   PAST the host's — its journal was truncated/rebuilt; alignment lost);
	
	* - sinceSeq == headSeq → empty delta (the phone is already at the head);
	
	* - sinceSeq < headSeq → delta anchored at the event with seq==sinceSeq
	
	*   (the App validates its cache tail against it); when that anchor event
	
	*   is gone (rewrite/trim) → reset replay full.
	
	* `events` must be the UNFILTERED list on the readSession path so headSeq
	
	* and the anchor lookup see the true journal.
	
	*/
	snapshotPlan(sinceSeq, events) {
		if (sinceSeq === void 0 || !(sinceSeq > 0)) return { kind: "full" };
		const headSeq = events.length > 0 ? Number(events[events.length - 1]?.seq ?? 0) : 0;
		if (sinceSeq > headSeq) return {
			kind: "full",
			reset: true
		};
		if (sinceSeq === headSeq) return { kind: "delta" };
		const anchorEv = events.find((e) => Number(e?.seq ?? -1) === sinceSeq);
		if (!anchorEv) return {
			kind: "full",
			reset: true
		};
		const t = Number(anchorEv?.time ?? 0);
		return {
			kind: "delta",
			anchor: {
				seq: sinceSeq,
				type: String(anchorEv?.type ?? ""),
				time: Number.isFinite(t) ? t : 0
			}
		};
	}
	/**
	
	* Serialize one snapshot baseline through the shared guards:
	
	* - H7 race guard: the phone may have re-subscribed elsewhere while the
	
	*   60s readSession was in flight — per-session seq spaces overlap
	
	*   STRUCTURALLY (both start at 0, recheck-3), so a stale baseline would
	
	*   poison the new session's timeline. Drop when the subscription moved.
	
	* - H8/contract 3: with sinceSeq only seq > sinceSeq rides along (a
	
	*   re-subscribing phone already holds the older rows; omitting = full).
	
	* - H9: an >8MB baseline splits into several session_snapshot frames cut
	
	*   on EVENT boundaries (the App merges by seq; a single event — measured
	
	*   up to ~1.1MB — is never byte-cut).
	
	*/
	sendSnapshot(client, sessionId, events, lastSeq, hasMore, sinceSeq, meta) {
		if (client.sessionId !== sessionId) return;
		const filtered = sinceSeq !== void 0 && sinceSeq > 0 ? events.filter((e) => Number(e?.seq ?? 0) > sinceSeq) : events;
		let bytesTotal = 0;
		for (const ev of filtered) try {
			bytesTotal += JSON.stringify(ev).length;
		} catch {
			bytesTotal += 4096;
		}
		const frames = [];
		let current = [];
		let size = 0;
		for (const ev of filtered) {
			let evSize = 0;
			try {
				evSize = JSON.stringify(ev).length;
			} catch {
				evSize = 4096;
			}
			if (current.length > 0 && size + evSize > WorkBridge.SNAPSHOT_CHUNK_BYTES) {
				frames.push(current);
				current = [];
				size = 0;
			}
			current.push(ev);
			size += evSize;
		}
		if (current.length > 0) frames.push(current);
		if (frames.length > 1) this.log("info", `work snapshot split into ${frames.length} frames (sid ${sessionId.slice(0, 8)})`);
		const slices = frames.length > 0 ? frames : [[]];
		const chunkTotal = slices.length;
		slices.forEach((slice, i) => {
			if (client.sessionId !== sessionId) return;
			const done = !hasMore && i === slices.length - 1;
			this.sendTo(client, {
				type: "session_snapshot",
				sessionId,
				events: slice,
				lastSeq,
				hasMore,
				...meta?.kind !== void 0 ? { kind: meta.kind } : {},
				...meta?.headSeq !== void 0 ? { headSeq: meta.headSeq } : {},
				...meta?.sinceRequested !== void 0 ? { sinceRequested: meta.sinceRequested } : {},
				...meta?.anchor ? { anchor: meta.anchor } : {},
				...meta?.reset ? { reset: true } : {},
				chunkIndex: i + 1,
				chunkTotal,
				...done ? { done: true } : {},
				eventTotal: filtered.length,
				bytesTotal,
				...meta?.reqId !== void 0 ? { reqId: meta.reqId } : {}
			});
		});
	}
	sessionQueryService() {
		try {
			const ctx = this.ctx;
			return typeof ctx.get === "function" ? ctx.get("sessionQuery") : void 0;
		} catch {
			return void 0;
		}
	}
	async handleHistoryPage(client, msg) {
		const r = await this.readHistory(msg.sessionId, msg.beforeSeq, Math.min(msg.maxMessages ?? 60, 300));
		if ("error" in r) {
			this.ack(client, msg.reqId, false, `历史读取失败: ${r.error.slice(0, 120)}`);
			return;
		}
		const sinceSeq = typeof msg.sinceSeq === "number" && Number.isFinite(msg.sinceSeq) && msg.sinceSeq > 0 ? msg.sinceSeq : void 0;
		const events = sinceSeq !== void 0 ? r.events.filter((e) => Number(e?.seq ?? 0) > sinceSeq) : r.events;
		const lastSeq = events.length > 0 ? Number(events[events.length - 1]?.seq ?? 0) : 0;
		if (client.sessionId !== msg.sessionId) return;
		this.sendTo(client, {
			type: "session_snapshot",
			sessionId: msg.sessionId,
			events,
			lastSeq,
			hasMore: r.hasMore
		});
		this.ack(client, msg.reqId, true);
	}
	async handleSend(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		if ((await this.archivedSessionIds())?.has(msg.sessionId)) return this.ack(client, msg.reqId, false, "该会话已在电脑端归档，无法继续对话");
		const text = typeof msg.text === "string" ? msg.text : "";
		const requestId = typeof msg.requestId === "string" && msg.requestId ? msg.requestId : randomUUID();
		const images = (Array.isArray(msg.images) ? msg.images : []).filter((i) => !!i && typeof i.mediaType === "string" && typeof i.data === "string" && i.data.length > 0);
		const files = (Array.isArray(msg.files) ? msg.files : []).filter((f) => !!f && typeof f.data === "string" && f.data.length > 0 && typeof f.name === "string");
		if (!text.trim() && images.length === 0 && files.length === 0) return this.ack(client, msg.reqId, false, "消息为空");
		const trimmed = text.trimStart();
		const asPrompt = msg.asPrompt === true;
		if (!asPrompt && trimmed.startsWith("/")) return this.handleSendCommand(client, msg, requestId, trimmed);
		return this.handleSendPrompt(client, msg, requestId, text, images, files);
	}
	/**
	
	* The prompt half of handleSend (text + images + staged files → prompt()).
	
	* Split out so the command path can fall back to it when a `/token` turns
	
	* out to be a SKILL rather than a command — both entry points must produce
	
	* byte-identical prompt behavior.
	
	*/
	async handleSendPrompt(client, msg, requestId, text, images, files) {
		const sc = await this.awaitController();
		if (!sc || typeof sc.prompt !== "function") return this.ack(client, msg.reqId, false, "宿主会话服务不可用");
		const clientGroupId = clientGroupIdOf(msg);
		const ackData = () => ({
			requestId,
			...clientGroupId ? { clientGroupId } : {}
		});
		const mode = msg.mode === "steer" ? "steer" : "queue";
		const content = [];
		if (text.trim()) content.push({
			type: "text",
			text
		});
		for (const img of images) content.push({
			type: "image",
			mediaType: img.mediaType,
			data: img.data,
			...img.name ? { name: img.name } : {}
		});
		if (files.length > 0) {
			const ctx = this.ctx;
			let uploads;
			try {
				uploads = typeof ctx.get === "function" ? ctx.get("fileUploads") : void 0;
			} catch {}
			if (!uploads || typeof uploads.uploadStream !== "function") return this.ack(client, msg.reqId, false, "宿主文件上传服务不可用，无法附带文件");
			for (const f of files) try {
				const bytes = Buffer.from(f.data, "base64");
				const staged = await uploads.uploadStream({
					sessionId: msg.sessionId,
					data: async function* () {
						yield bytes;
					}(),
					name: f.name,
					signal: AbortSignal.timeout(6e4)
				});
				if (!staged || typeof staged.receiptId !== "string") throw new Error("no receipt");
				content.push({
					type: "file",
					receiptId: staged.receiptId
				});
			} catch (error) {
				const reason = String(error).slice(0, 160);
				this.log("warn", `work send file staged failed: ${reason}`);
				return this.ack(client, msg.reqId, false, `文件「${f.name}」上传失败: ${reason}`, ackData());
			}
		}
		try {
			await sc.prompt({
				requestId,
				sessionId: msg.sessionId,
				mode,
				content,
				clientTimeZone: "Asia/Shanghai"
			}, AbortSignal.timeout(6e4));
			this.log("info", `work send → session ${msg.sessionId.slice(0, 8)} (${mode}${images.length ? ` +${images.length}img` : ""}${files.length ? ` +${files.length}file` : ""}, id ${requestId.slice(0, 8)})`);
			return this.ack(client, msg.reqId, true, void 0, ackData());
		} catch (error) {
			const lastError = String(error);
			this.log("warn", `work send failed: ${lastError.slice(0, 200)}`);
			return this.ack(client, msg.reqId, false, `发送失败: ${lastError.slice(0, 160)}`, ackData());
		}
	}
	/**
	
	* Dispatch a `/name args` line through the host's CommandRuntime instead of
	
	* prompt().
	
	*
	
	* 1.2.3: commands.execute() needs a LIVE agent, so a cold session (the phone
	
	* only browsed it, never prompted) is resumed through the host's own
	
	* sessionController.resolveAgent before list/execute. This is the ONE place
	
	* the bridge activates a session for a command; session_subscribe/snapshot
	
	* and commands_list stay read-only. The host still mints the commandId, so
	
	* requestId idempotency here is ours: see runCommandAttempt (a retry reusing
	
	* the same requestId+line replays the settled outcome instead of executing
	
	* the command twice).
	
	*/
	async handleSendCommand(client, msg, requestId, trimmed) {
		const commands = this.commandsService();
		const token = trimmed.slice(1).split(/\s/, 1)[0] ?? "";
		if (!token) return this.ack(client, msg.reqId, false, "命令为空(输入 / 查看可用命令)");
		const clientGroupId = clientGroupIdOf(msg);
		const ackData = (extra = {}) => ({
			requestId,
			...clientGroupId ? { clientGroupId } : {},
			...extra
		});
		const asSkillPrompt = async () => {
			if (!await this.isUserInvocableSkill(msg.sessionId, token)) return false;
			const imgs = (Array.isArray(msg.images) ? msg.images : []).filter((i) => !!i && typeof i.mediaType === "string" && typeof i.data === "string" && i.data.length > 0);
			const fls = (Array.isArray(msg.files) ? msg.files : []).filter((f) => !!f && typeof f.data === "string" && f.data.length > 0 && typeof f.name === "string");
			await this.handleSendPrompt(client, msg, requestId, typeof msg.text === "string" ? msg.text : "", imgs, fls);
			return true;
		};
		if (!commands || typeof commands.execute !== "function") {
			if (await asSkillPrompt()) return;
			return this.ack(client, msg.reqId, false, "宿主命令服务不可用(会话可能已结束)", ackData());
		}
		const resolved = await this.resolveCommandAgent(msg.sessionId);
		if (!resolved.agent) {
			if (await asSkillPrompt()) return;
			return this.ack(client, msg.reqId, false, resolved.reason ?? "会话恢复失败", ackData());
		}
		const agent = resolved.agent;
		let descriptors = [];
		if (typeof commands.list === "function") try {
			const listed = await commands.list(agent);
			if (Array.isArray(listed)) descriptors = listed;
		} catch (error) {
			this.logOnce(`commands.list failed: ${String(error).slice(0, 160)}`);
		}
		const cmd = resolveCommandToken(token, descriptors);
		if (!cmd || typeof cmd.name !== "string") {
			if (await asSkillPrompt()) return;
			return this.ack(client, msg.reqId, false, `未知命令: /${token}(输入 / 查看可用命令)`, ackData());
		}
		const rawInput = trimmed.slice(1 + token.length);
		const splitPlan = standaloneSplitPlan(cmd, rawInput);
		if (splitPlan) return this.ack(client, msg.reqId, false, `「/${cmd.name}」不接受参数，已将正文拆分为独立消息`, ackData({ commandPlan: {
			action: "split",
			command: splitPlan.command,
			prompt: splitPlan.prompt
		} }));
		const line = `/${cmd.name}${rawInput}`;
		const outcome = await this.runCommandAttempt(msg.sessionId, requestId, line, async () => {
			try {
				const exec = await commands.execute(agent, line, [], AbortSignal.timeout(3e5));
				if (!exec) return {
					ok: false,
					reason: `命令未能执行: /${token}`,
					data: ackData()
				};
				const result = exec?.result ?? {};
				this.log("info", `work command /${cmd.name} → ${String(result.kind)} (cid ${String(exec.commandId ?? "?").slice(0, 8)})`);
				return {
					ok: true,
					data: ackData({ command: {
						commandId: typeof exec.commandId === "string" ? exec.commandId : "",
						kind: result.kind === "error" ? "error" : "success",
						text: typeof result.text === "string" ? result.text.slice(0, 2e3) : void 0
					} })
				};
			} catch (error) {
				const lastError = String(error);
				this.log("warn", `work command /${cmd.name} failed: ${lastError.slice(0, 200)}`);
				return {
					ok: false,
					reason: `命令执行失败: ${lastError.slice(0, 160)}`,
					data: ackData()
				};
			}
		});
		return this.ack(client, msg.reqId, outcome.ok, outcome.reason, outcome.data);
	}
	/**
	
	* 1.2.3: resolve (resuming when cold) the Agent a command executes against.
	
	* Only sessionController.resolveAgent is used — never agents.resume directly;
	
	* the controller dedupes concurrent resumes and returns a stable
	
	* `{ agent } | { error }` failure. Hosts without that method fall back to the
	
	* live-only agents.get lookup (old behavior: cold session = unavailable).
	
	*/
	async resolveCommandAgent(sessionId) {
		const live = this.resolveAgent(sessionId);
		if (live) return { agent: live };
		const sc = await this.awaitController();
		if (sc && typeof sc.resolveAgent === "function") try {
			const found = await sc.resolveAgent(sessionId);
			if (found && typeof found === "object") {
				if (found.agent) return { agent: found.agent };
				if (found.error !== void 0) return {
					agent: null,
					reason: commandResolveFailureReason(found.error)
				};
			}
		} catch (error) {
			this.logOnce(`sessionController.resolveAgent failed: ${String(error).slice(0, 160)}`);
			const raced$1 = this.resolveAgent(sessionId);
			return raced$1 ? { agent: raced$1 } : {
				agent: null,
				reason: `会话恢复失败: ${String(error).slice(0, 160)}`
			};
		}
		const raced = this.resolveAgent(sessionId);
		return raced ? { agent: raced } : {
			agent: null,
			reason: "宿主命令服务不可用(会话可能已结束)"
		};
	}
	/**
	
	* Run one command execution attempt exactly once per
	
	* sessionId+requestId+normalized line. Concurrent retries (including a
	
	* timeout retry) await the same in-flight promise; a later retry replays a
	
	* settled SUCCESS for COMMAND_ATTEMPT_TTL_MS but never a settled failure
	
	* (a transient host error must stay retryable — see command-attempts.ts).
	
	* Validation / split refusals never reach here, so they are never cached.
	
	*/
	async runCommandAttempt(sessionId, requestId, line, run) {
		const key = `${sessionId}\u0000${requestId}\u0000${line}`;
		if (this.commandAttempts.has(key)) this.log("info", `work command dedupe: join/replay /${line.slice(1, 40)} (id ${requestId.slice(0, 8)})`);
		return this.commandAttempts.run(key, () => Promise.resolve().then(run).catch((error) => ({
			ok: false,
			reason: `命令执行失败: ${String(error).slice(0, 160)}`,
			data: { requestId }
		})));
	}
	/** Host CommandRuntime service (cordis `commands`), or null when absent. */
	commandsService() {
		try {
			const svc = this.ctx.get?.("commands");
			return svc && typeof svc === "object" ? svc : null;
		} catch {
			return null;
		}
	}
	/**
	
	* Host permission-presets service (cordis `permissionPresets`, mounted by
	
	* @deepseek-ai/dsh-permission-presets — the owner of the product's permission
	
	* tiers). Same defensive posture as commandsService(): the package is a host
	
	* bundle component, so a build without it must degrade to a read-only card,
	
	* never throw. There is NO four-tier enum on the wire — the tier list (the
	
	* three configured presets plus the experimental plugin's live "auto") comes
	
	* from this service's catalog, and the ONLY write path is the `/permission
	
	* <preset>` command it registers.
	
	*/
	permissionPresetsService() {
		try {
			const svc = this.ctx.get?.("permissionPresets");
			return svc && typeof svc === "object" ? svc : null;
		} catch {
			return null;
		}
	}
	/**
	
	* The session's durable Agent preset from dsh's OWN projection (`agentPreset`
	
	* face: init = header.agentPreset, apply = agent-preset/selected). A cold
	
	* session read does not activate an agent. Falls back to the live agent's
	
	* session header when projections are unavailable.
	
	*/
	async readSessionPreset(sessionId) {
		try {
			const sc = await this.awaitController(2e3);
			if (sc && typeof sc.projections === "function") {
				const p = await sc.projections({ sessionId }, AbortSignal.timeout(5e3));
				const values = p?.values ?? p?.projection?.values ?? {};
				const preset = values?.agentPreset;
				if (typeof preset === "string" && preset) return preset;
				const nested = preset?.currentValue ?? preset?.value?.currentValue;
				if (typeof nested === "string" && nested) return nested;
			}
		} catch (error) {
			this.logOnce(`preset projection read failed: ${String(error).slice(0, 160)}`);
		}
		try {
			const header = this.resolveAgent(sessionId)?.session?.header;
			const hp = header?.agentPreset;
			if (typeof hp === "string" && hp) return hp;
		} catch {}
		return null;
	}
	/**
	
	* 1.2.3: the session's preset for the settings-sheet title. Read-only and
	
	* non-activating; an older host simply never acks (App falls back to the
	
	* preset echoed by session_create or shows no suffix).
	
	*/
	async handleSessionPreset(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		if (!msg.sessionId) return this.ack(client, msg.reqId, false, "缺少 sessionId");
		const preset = await this.readSessionPreset(msg.sessionId);
		if (!preset) return this.ack(client, msg.reqId, false, "未获取到会话模式");
		return this.ack(client, msg.reqId, true, void 0, { preset });
	}
	/** Unicast the session's preset to one subscriber (only if it is still
	
	*  subscribed to that session — never leak a mode card across sessions). */
	async pushSessionPreset(client, sessionId) {
		const preset = await this.readSessionPreset(sessionId);
		if (!preset) return;
		if (client.sessionId !== sessionId) return;
		this.sendTo(client, {
			type: "session_preset",
			sessionId,
			preset
		});
	}
	/** Resolve the Agent object behind a session id (null on cold/unknown). */
	resolveAgent(sessionId) {
		try {
			const agents = this.ctx.get?.("agents");
			const agent = agents?.get?.(sessionId);
			return agent ?? null;
		} catch {
			return null;
		}
	}
	/** Slash-command directory for the phone composer's popup. */
	async handleCommandsList(client, msg) {
		const svc = this.commandsService();
		const skillsTask = this.listSkills(msg.sessionId ?? "");
		let descriptors = [];
		if (svc && typeof svc.list === "function") {
			const agent = this.resolveAgent(msg.sessionId ?? "");
			try {
				const listed = await svc.list(agent);
				if (Array.isArray(listed)) descriptors = listed;
			} catch (error) {
				this.logOnce(`commands.list failed: ${String(error).slice(0, 160)}`);
			}
		}
		const { skills, skillsError } = await skillsTask;
		const commands = descriptors.filter((d) => typeof d?.name === "string" && d.name).map((d) => ({
			name: String(d.name),
			description: typeof d?.description === "string" ? d.description : void 0,
			aliases: commandAliases(d),
			attachments: d?.input?.attachments === true,
			hint: typeof d?.input?.hint === "string" ? d.input.hint : void 0,
			inputMode: commandInputMode(d)
		}));
		const seen = new Set(commands.map((c) => c.name.toLowerCase()));
		for (const builtin of FALLBACK_COMMANDS) if (!seen.has(builtin.name)) {
			commands.push(builtin);
			seen.add(builtin.name);
		}
		commands.sort((left, right) => left.name < right.name ? -1 : left.name > right.name ? 1 : 0);
		const payload = commands.length > 0 ? commands : FALLBACK_COMMANDS;
		return this.ack(client, msg.reqId, true, void 0, {
			commands: payload,
			...skillsError ? {
				skills: [],
				skillsError
			} : { skills }
		});
	}
	/**
	
	* User-invocable skills for one session (desktop `/` parity).
	
	*
	
	* Three outcomes on purpose:
	
	* - `{ skills: [...] }` — authoritative for this session right now;
	
	* - `{ skills: [], skillsError: "no-service" }` — this dsh build has no
	
	*   SessionSkillCatalog (older host), so skills can never appear;
	
	* - `{ skills: [], skillsError: "list-failed" }` — blank/unprojected
	
	*   session or a transient host error; retry on the next `/` open.
	
	*/
	async listSkills(sessionId) {
		const svc = this.skillCatalogService();
		if (!svc) return {
			skills: [],
			skillsError: "no-service"
		};
		try {
			const value = await svc.list({ sessionId }, AbortSignal.timeout(4e3));
			const rows = Array.isArray(value?.skills) ? value.skills : [];
			const skills = rows.filter((s) => typeof s?.name === "string" && s.name).map((s) => ({
				kind: "skill",
				name: String(s.name),
				description: typeof s.description === "string" ? s.description : "",
				modelInvocable: s.modelInvocable !== false,
				whenToUse: typeof s.whenToUse === "string" && s.whenToUse ? s.whenToUse : void 0
			}));
			return { skills };
		} catch (error) {
			this.logOnce(`skills.list failed: ${String(error).slice(0, 160)}`);
			return {
				skills: [],
				skillsError: "list-failed"
			};
		}
	}
	skillCatalogService() {
		try {
			const svc = this.ctx.get?.("sessionSkillCatalog");
			return svc && typeof svc.list === "function" ? svc : null;
		} catch {
			return null;
		}
	}
	/** Exact-name match against the session's user-invocable skill catalog. */
	async isUserInvocableSkill(sessionId, token) {
		const svc = this.skillCatalogService();
		if (!svc) return false;
		try {
			const value = await svc.list({ sessionId }, AbortSignal.timeout(4e3));
			const rows = Array.isArray(value?.skills) ? value.skills : [];
			return rows.some((s) => typeof s?.name === "string" && s.name === token);
		} catch {
			return false;
		}
	}
	/** @-mention candidates: cwd files/dirs + referenced sessions, in parallel. */
	async handleMentionQuery(client, msg) {
		const sessionId = msg.sessionId ?? "";
		const agent = this.resolveAgent(sessionId);
		const query = typeof msg.query === "string" ? msg.query : "";
		if (!agent) {
			const files$1 = await this.listMentionFilesFromCwd(sessionId, query);
			return this.ack(client, msg.reqId, true, void 0, {
				files: files$1,
				sessions: [],
				degraded: "no-agent"
			});
		}
		const readFiles = async () => {
			const svc = this.ctx.get?.("fileReferences");
			if (!svc || typeof svc.list !== "function") return this.listMentionFilesFromCwd(sessionId, query);
			const rows = await svc.list(agent, query, AbortSignal.timeout(8e3));
			const files$1 = Array.isArray(rows) ? rows : [];
			const mapped = files$1.filter((f) => typeof f?.path === "string" && f.path).slice(0, 12).map((f) => ({
				path: String(f.path),
				kind: f.kind === "directory" ? "directory" : "file"
			}));
			return mapped.length > 0 ? mapped : this.listMentionFilesFromCwd(sessionId, query);
		};
		const readSessions = async () => {
			const svc = this.ctx.get?.("sessionReferenceResolver");
			if (!svc || typeof svc.candidates !== "function") return [];
			const rows = await svc.candidates(agent, query, AbortSignal.timeout(8e3));
			const sessions$1 = Array.isArray(rows) ? rows : [];
			return sessions$1.filter((s) => typeof s?.mention === "string" && s.mention).slice(0, 6).map((s) => ({
				label: String(s?.label ?? s?.displayTitle ?? "会话"),
				title: typeof s?.title === "string" ? s.title : void 0,
				mention: String(s.mention)
			}));
		};
		const [files, sessions] = await Promise.all([readFiles().catch(() => []), readSessions().catch(() => [])]);
		return this.ack(client, msg.reqId, true, void 0, {
			files,
			sessions
		});
	}
	/**
	
	* 1.2.0:@ 候选的 cwd 文件系统兜底(只读、无副作用)。
	
	*
	
	* `fileReferences.list(agent)` 需要 live agent,而手机订阅**有意不激活**
	
	* 会话——冷会话与刚 fork 出来的会话因此拿不到任何候选。这里按桌面同一
	
	* 语义直接列会话 cwd:相对路径、目录在前、名称按 zh 排序、上限 12;
	
	* query 支持 `dir/name` 下钻(斜杠前是目录前缀、后面是名字过滤)。
	
	* 路径 containment 与 realpath 双重校验,任何越界/解析失败都返回空。
	
	*/
	async listMentionFilesFromCwd(sessionId, query) {
		const cwd = this.cwdCache.get(sessionId);
		if (!cwd) return [];
		const slash = query.lastIndexOf("/");
		const dirPart = slash >= 0 ? query.slice(0, slash) : "";
		const namePart = (slash >= 0 ? query.slice(slash + 1) : query).toLowerCase();
		const base = resolve(cwd);
		const abs = resolve(cwd, dirPart || ".");
		if (abs !== base && !abs.startsWith(base + sep)) return [];
		let realBase;
		let real;
		try {
			realBase = await realpath(base);
			real = await realpath(abs);
		} catch {
			return [];
		}
		if (real !== realBase && !real.startsWith(realBase + sep)) return [];
		try {
			const entries = await readdir(abs, { withFileTypes: true });
			const prefix = dirPart.replace(/\/+$/, "");
			return entries.filter((e) => e.isDirectory() || e.isFile()).filter((e) => namePart === "" || e.name.toLowerCase().includes(namePart)).sort((left, right) => left.isDirectory() === right.isDirectory() ? left.name.localeCompare(right.name, "zh") : left.isDirectory() ? -1 : 1).slice(0, 12).map((e) => ({
				path: prefix ? `${prefix}/${e.name}` : e.name,
				kind: e.isDirectory() ? "directory" : "file"
			}));
		} catch {
			return [];
		}
	}
	async handleCancel(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		const sc = await this.awaitController();
		if (!sc || typeof sc.cancel !== "function") return this.ack(client, msg.reqId, false, "宿主会话服务不可用");
		try {
			await sc.cancel({ sessionId: msg.sessionId }, AbortSignal.timeout(15e3));
			this.log("info", `work cancel → session ${msg.sessionId.slice(0, 8)}`);
			this.scheduleQueuePush(msg.sessionId);
			return this.ack(client, msg.reqId, true);
		} catch (error) {
			const lastError = String(error);
			this.log("warn", `work cancel failed: ${lastError.slice(0, 200)}`);
			return this.ack(client, msg.reqId, false, `停止失败: ${lastError.slice(0, 120)}`);
		}
	}
	/**
	
	* Mint a blank session for the phone's workspace-group "+" button. cwd XOR
	
	* workspaceId (dsh rejects both); with neither, dsh uses its defaultCwd.
	
	* Without sessionId dsh always mints a brand-new `session-{uuid}` — the
	
	* phone disables the button per request to avoid double-tap piling blanks.
	
	* List refresh rides the existing agent/created → scheduleSessionListRefresh
	
	* route; the ack also carries sessionId so the phone can subscribe directly.
	
	*/
	async handleSessionCreate(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		const sc = await this.awaitController();
		if (!sc || typeof sc.create !== "function") return this.ack(client, msg.reqId, false, "宿主会话服务不可用");
		if (msg.cwd && msg.workspaceId) return this.ack(client, msg.reqId, false, "cwd 与 workspaceId 只能传其一");
		const request = {};
		if (msg.cwd) {
			const wsId = await this.resolveWorkspaceId(msg.cwd);
			if (wsId) request.workspaceId = wsId;
			else request.cwd = msg.cwd;
		}
		if (msg.workspaceId) request.workspaceId = msg.workspaceId;
		const requested = typeof msg.preset === "string" ? msg.preset.trim() : "";
		if (requested) request.agentPreset = requested;
		try {
			const created = await this.createSessionWithFallback(sc, request, requested);
			const sessionId = typeof created?.sessionId === "string" ? created.sessionId : "";
			if (!sessionId) return this.ack(client, msg.reqId, false, "宿主未返回会话 id");
			const preset = typeof created?.agentPreset === "string" && created.agentPreset ? created.agentPreset : void 0;
			this.log("info", `work create → session ${sessionId.slice(0, 8)} (cwd=${msg.cwd ? "yes" : msg.workspaceId ? "ws" : "default"}${requested ? `, preset=${requested}` : ""})`);
			this.scheduleSessionListRefresh();
			return this.ack(client, msg.reqId, true, void 0, {
				sessionId,
				...preset ? { preset } : {}
			});
		} catch (error) {
			const lastError = String(error);
			this.log("warn", `work create failed: ${lastError.slice(0, 200)}`);
			return this.ack(client, msg.reqId, false, `新建会话失败: ${lastError.slice(0, 120)}`);
		}
	}
	/**
	
	* 1.2.3: create with the requested Agent preset; if dsh rejects an unknown/
	
	* invalid preset (a custom preset deleted on the desktop, or a dsh build
	
	* without that roster), drop `agentPreset` and retry once — the same
	
	* restoreBlank fallback the desktop UI does, so「+」never dead-ends.
	
	*/
	async createSessionWithFallback(sc, request, requested) {
		try {
			return await sc.create(request, AbortSignal.timeout(15e3));
		} catch (error) {
			const code = String(error?.code ?? error?.rpcError?.code ?? error?.cause?.code ?? "");
			if (!requested || !/agent-preset\/(not-found|invalid|not-allowed|unavailable)/.test(code)) throw error;
			delete request.agentPreset;
			this.log("warn", `work create: preset ${requested} rejected (${code}), retrying default`);
			return await sc.create(request, AbortSignal.timeout(15e3));
		}
	}
	/**
	
	* Map an absolute cwd to a REGISTERED workspace id (the desktop's ownership
	
	* ledger — dsh-workspace workspaceRegistry). Path comparison normalizes
	
	* slashes/case (Windows realpath vs session header shapes); null = no
	
	* registered workspace covers this cwd.
	
	*/
	async resolveWorkspaceId(cwd) {
		const norm = (p) => p.replace(/[\\/]+/g, "/").replace(/\/+$/, "").toLowerCase();
		const target = norm(cwd);
		if (!target) return null;
		for (const svc of this.workspaceServiceCandidates()) try {
			if (typeof svc.list !== "function") continue;
			const rows = await svc.list(AbortSignal.timeout(5e3));
			if (!Array.isArray(rows)) continue;
			for (const r of rows) {
				if (!r || r.id === void 0 || r.id === null) continue;
				const p = workspaceRowDirectory(r, svc?.environments);
				if (p && norm(p) === target) return String(r.id);
			}
		} catch {}
		this.logOnce("work calibration: no registered workspace matched create cwd (session falls back to bare cwd)");
		return null;
	}
	/**
	
	* Desktop turn-tail fork parity: duplicate the session prefix up to and
	
	* INCLUDING atSeq into a new session, then best-effort rename the child to
	
	* the incremented source title ("标题 (1)" → "标题 (2)", plain titles get
	
	* " (1)" appended — client-side behavior on the desktop, service.ts:476).
	
	* The child inherits the source cwd; its model is the GLOBAL default (host
	
	* semantics, not the source's). ack data = { sessionId }.
	
	*/
	async handleSessionFork(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		const sc = await this.awaitController();
		if (!sc || typeof sc.fork !== "function") return this.ack(client, msg.reqId, false, "宿主会话服务不可用");
		try {
			const created = await sc.fork({
				sessionId: msg.sessionId,
				...msg.atSeq !== void 0 ? { atSeq: msg.atSeq } : {}
			}, AbortSignal.timeout(3e4));
			const childId = typeof created?.sessionId === "string" ? created.sessionId : "";
			if (!childId) return this.ack(client, msg.reqId, false, "宿主未返回分叉会话 id");
			if (msg.title && msg.title.trim() !== "" && typeof sc.rename === "function") try {
				const base = msg.title.trim();
				const taken = await this.existingSessionTitles() ?? new Set();
				const next = this.nextForkTitle(base, taken);
				await sc.rename({
					sessionId: childId,
					title: next
				}, AbortSignal.timeout(1e4));
			} catch (error) {
				this.log("warn", `work fork rename skipped: ${String(error).slice(0, 120)}`);
			}
			this.log("info", `work fork → child ${childId.slice(0, 16)} (at ${msg.atSeq ?? "latest"})`);
			this.scheduleSessionListRefresh();
			return this.ack(client, msg.reqId, true, void 0, { sessionId: childId });
		} catch (error) {
			const lastError = String(error);
			this.log("warn", `work fork failed: ${lastError.slice(0, 200)}`);
			return this.ack(client, msg.reqId, false, `分叉失败: ${lastError.slice(0, 140)}`);
		}
	}
	/**
	
	* Desktop increasedForkTitle parity: bump the "(N)" tail (half- AND
	
	* full-width brackets, BigInt like the desktop) and loop to a free slot.
	
	* taken unreadable → a single bump still applies (old behavior).
	
	*/
	nextForkTitle(base, taken) {
		const bump = (t) => {
			const half = /^(.*?)\((\d+)\)$/.exec(t);
			if (half) return `${half[1] ?? ""}(${BigInt(half[2] ?? "0") + 1n})`;
			const full = /^(.*?)（(\d+)）$/.exec(t);
			if (full) return `${full[1] ?? ""}（${BigInt(full[2] ?? "0") + 1n}）`;
			return `${t} (1)`;
		};
		let next = bump(base);
		while (taken.has(next)) next = bump(next);
		return next;
	}
	/** Existing display titles (projections.values.title — the same source the
	
	*  list broadcast uses) for fork-rename avoidance; null = list unreadable. */
	async existingSessionTitles() {
		const sc = await this.awaitController(3e3);
		if (!sc || typeof sc.list !== "function") return null;
		try {
			const items = this.extractItems(await sc.list());
			const taken = new Set();
			for (const it of items) {
				const t = it?.projections?.values?.title;
				if (typeof t === "string" && t.trim()) taken.add(t.trim());
			}
			return taken;
		} catch {
			return null;
		}
	}
	/**
	
	* Archive / unarchive via the workspaceController (the desktop's list
	
	* context-menu channel). Archiving a RUNNING session without stopActivity
	
	* is rejected by the host (workspace/session-active) — the error text rides
	
	* the ack reason to the phone. ack data = { archivedSessionIds }.
	
	*/
	async handleSessionArchive(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		const method = msg.unarchive === true ? "unarchiveSession" : "archiveSession";
		let svc = null;
		for (const candidate of this.workspaceServiceCandidates()) if (typeof candidate[method] === "function") {
			svc = candidate;
			break;
		}
		if (!svc) {
			this.logOnce("work calibration: workspace archive service unavailable");
			return this.ack(client, msg.reqId, false, "宿主无归档服务");
		}
		try {
			const request = msg.unarchive === true ? { sessionId: msg.sessionId } : {
				sessionId: msg.sessionId,
				...msg.stopActivity === true ? { stopActivity: true } : {}
			};
			const result = await svc[method](request, AbortSignal.timeout(15e3));
			this.log("info", `work ${method} → ${msg.sessionId.slice(0, 16)}`);
			if (msg.unarchive === true) this.forward(msg.sessionId, {
				type: "session_unarchived",
				sessionId: msg.sessionId
			});
			else this.forward(msg.sessionId, {
				type: "session_archived",
				sessionId: msg.sessionId
			});
			this.pendingApprovals.delete(msg.sessionId);
			this.scheduleSessionListRefresh();
			return this.ack(client, msg.reqId, true, void 0, { archivedSessionIds: Array.isArray(result?.archivedSessionIds) ? result.archivedSessionIds : [] });
		} catch (error) {
			const lastError = String(error);
			this.log("warn", `work ${method} failed: ${lastError.slice(0, 200)}`);
			return this.ack(client, msg.reqId, false, `归档失败: ${lastError.slice(0, 140)}`);
		}
	}
	/**
	
	* Delete a workspace REGISTRY entry, phone-triggered (contract DEL): only
	
	* the registry record goes — the directory on disk and the sessions inside
	
	* it stay untouched (desktop list context-menu parity, locales.ts:59). Two
	
	* call shapes share the name `delete` (dsh-api-workspace-controller
	
	* lib/index.js:251-254): the controller takes { workspaceId } and answers
	
	* { deleted: true }, THROWING not-found for an unknown id, while the raw
	
	* registry takes the bare id and answers a plain boolean (dsh-workspace
	
	* lib/index.js:466-471 — false = unknown id, i.e. already gone). The
	
	* controller shape goes first; ANY unsatisfying outcome (throw / body
	
	* without deleted:true) falls through to the registry shape on the SAME
	
	* candidate, whose boolean is authoritative: true = deleted, false =
	
	* already absent (idempotent success). A bare false from the FIRST shape
	
	* is deliberately NOT trusted — it may just be the registry choking on an
	
	* object argument. No existence pre-check: the host's own not-found text
	
	* rides the ack reason verbatim. Fired only by an explicit user action
	
	* (button + confirm dialog) — never automatically (AGENTS.md #22).
	
	*/
	async handleWorkDeleteWorkspace(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		const workspaceId = typeof msg.workspaceId === "string" ? msg.workspaceId.trim() : "";
		if (!workspaceId) return this.ack(client, msg.reqId, false, "缺少 workspaceId");
		let svc = null;
		for (const candidate of this.workspaceServiceCandidates()) if (typeof candidate.delete === "function") {
			svc = candidate;
			break;
		}
		if (!svc) {
			this.logOnce("work calibration: workspace delete service unavailable");
			return this.ack(client, msg.reqId, false, "宿主无工作区删除服务");
		}
		const settle = () => {
			this.log("info", `work delete workspace → ${workspaceId.slice(0, 32)}`);
			this.scheduleSessionListRefresh();
			this.ack(client, msg.reqId, true, void 0, { workspaceId });
		};
		let firstError;
		try {
			const result = await svc.delete({ workspaceId }, AbortSignal.timeout(15e3));
			if (result && typeof result === "object" && result.deleted === true) {
				settle();
				return;
			}
		} catch (error) {
			firstError = error;
		}
		try {
			const result = await svc.delete(workspaceId, AbortSignal.timeout(15e3));
			if (result === true || result === false || result && typeof result === "object" && result.deleted === true) {
				settle();
				return;
			}
			firstError = firstError ?? new Error(`unexpected delete() return: ${typeof result}`);
		} catch (error) {
			firstError = firstError ?? error;
		}
		const detail = String(firstError ?? "unknown error");
		this.log("warn", `work delete workspace failed: ${detail.slice(0, 200)}`);
		return this.ack(client, msg.reqId, false, `删除工作区失败: ${detail.slice(0, 140)}`);
	}
	/**
	
	* 1.2.7: rename one SESSION from the phone (long-press a session row).
	
	* dsh owns validation: `sessionController.rename({sessionId, title})` first
	
	* resolves the agent (a cold session is revived), then normalizes the
	
	* title and appends a durable `session/title` event with source=user —
	
	* which also pins the title against automatic regeneration. A blank title
	
	* raises `session/title-invalid`; sessions have NO uniqueness rule (unlike
	
	* workspaces). Ack echoes the accepted title so the phone can calibrate its
	
	* optimistic row, and the change folds into the next session_list.
	
	* Fired only by an explicit user action (long-press + dialog), never
	
	* automatically (AGENTS.md #22).
	
	*/
	async handleWorkRenameSession(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		const sessionId = typeof msg.sessionId === "string" ? msg.sessionId.trim() : "";
		if (!sessionId) return this.ack(client, msg.reqId, false, "缺少 sessionId");
		const title = typeof msg.title === "string" ? msg.title.trim() : "";
		if (!title) return this.ack(client, msg.reqId, false, "会话名称不能为空");
		const sc = await this.awaitController();
		if (!sc || typeof sc.rename !== "function") {
			this.logOnce("work calibration: session rename unavailable");
			return this.ack(client, msg.reqId, false, "宿主会话服务不支持重命名(请更新 dsh)");
		}
		try {
			const result = await sc.rename({
				sessionId,
				title
			}, AbortSignal.timeout(15e3));
			const accepted = typeof result?.title === "string" && result.title.trim() ? result.title.trim() : title;
			this.log("info", `work rename session → ${sessionId.slice(0, 16)} (${accepted.slice(0, 40)})`);
			this.scheduleSessionListRefresh();
			return this.ack(client, msg.reqId, true, void 0, {
				sessionId,
				title: accepted
			});
		} catch (error) {
			const code = typeof error?.code === "string" ? error.code : "";
			const detail = String(error?.message ?? error ?? "unknown error");
			this.log("warn", `work rename session failed: ${detail.slice(0, 200)}`);
			if (code === "session/title-invalid") return this.ack(client, msg.reqId, false, "会话名称不能为空");
			const mapped = commandResolveFailureReason(error);
			const reason = mapped.startsWith("会话恢复失败") ? `重命名会话失败${mapped.slice(6)}` : mapped;
			return this.ack(client, msg.reqId, false, reason);
		}
	}
	/**
	
	* Rename one workspace REGISTRY row (title only) — the phone's long-press
	
	* parity with the desktop context menu "重命名工作区". dsh owns validation:
	
	* `workspaceController.rename({workspaceId,title})` trims, rejects blank and
	
	* raises `workspace/name-conflict` on an exact duplicate. We MUST NOT invent
	
	* extra length/charset rules here — the desktop accepts those titles.
	
	* Fired only by an explicit user action (long-press + dialog), never
	
	* automatically (AGENTS.md #22).
	
	*/
	async handleWorkRenameWorkspace(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		const workspaceId = typeof msg.workspaceId === "string" ? msg.workspaceId.trim() : "";
		if (!workspaceId) return this.ack(client, msg.reqId, false, "缺少 workspaceId");
		const title = typeof msg.title === "string" ? msg.title.trim() : "";
		if (!title) return this.ack(client, msg.reqId, false, "工作区名称不能为空");
		const svc = this.workspaceServiceCandidates().find((c) => typeof c?.rename === "function");
		if (!svc) {
			this.logOnce("work calibration: workspace rename service unavailable");
			return this.ack(client, msg.reqId, false, "宿主无工作区重命名服务");
		}
		const settle = (returned) => {
			this.log("info", `work rename workspace → ${workspaceId.slice(0, 32)} (${returned.slice(0, 40)})`);
			this.scheduleSessionListRefresh();
			return this.ack(client, msg.reqId, true, void 0, {
				workspaceId,
				title: returned
			});
		};
		const settledTitle = (result, fallback) => {
			const candidate = typeof result?.workspace?.title === "string" ? result.workspace.title : typeof result?.title === "string" ? result.title : "";
			const trimmed = candidate.trim();
			return trimmed || fallback;
		};
		try {
			const result = await svc.rename({
				workspaceId,
				title
			}, AbortSignal.timeout(15e3));
			return settle(settledTitle(result, title));
		} catch (error) {
			const code = typeof error?.code === "string" ? error.code : "";
			if (code === "workspace/name-conflict") return this.ack(client, msg.reqId, false, `已存在名为“${title}”的工作区。`);
			if (code === "gateway/bad-request") return this.ack(client, msg.reqId, false, "工作区名称不能为空");
			try {
				const legacy = await svc.rename(workspaceId, title, AbortSignal.timeout(15e3));
				return settle(settledTitle(legacy, title));
			} catch (legacyError) {
				const detail = String(legacyError ?? error ?? "unknown error");
				this.log("warn", `work rename workspace failed: ${detail.slice(0, 200)}`);
				if (/name-conflict|already exists|已存在/i.test(detail)) return this.ack(client, msg.reqId, false, `已存在名为“${title}”的工作区。`);
				if (/not-?found|不存在/i.test(detail)) return this.ack(client, msg.reqId, false, "工作区不存在");
				return this.ack(client, msg.reqId, false, `重命名工作区失败: ${detail.slice(0, 140)}`);
			}
		}
	}
	/**
	
	* Model-catalog sources in preference order, spanning both host generations:
	
	* dsh 0.3.0 moved the catalog from `sessionController.modelCatalog` to the
	
	* `modelController` service (`catalog()`), while 0.2.x only has the former.
	
	* Trying the new service first keeps one build valid on both.
	
	*/
	modelCatalogAttempts(sc) {
		const attempts = [];
		try {
			const ctx = this.ctx;
			const mc = typeof ctx.get === "function" ? ctx.get("modelController") : void 0;
			if (mc && typeof mc.catalog === "function") attempts.push(() => mc.catalog());
		} catch {}
		if (sc && typeof sc.modelCatalog === "function") attempts.push(() => sc.modelCatalog(), () => sc.modelCatalog({}));
		return attempts;
	}
	async handleModelCatalog(client, msg) {
		const sc = await this.awaitController();
		const attempts = this.modelCatalogAttempts(sc);
		if (attempts.length === 0) return this.ack(client, msg.reqId, false, "宿主模型服务不可用");
		let lastError = "";
		for (const attempt of attempts) try {
			const r = await attempt();
			let data = r;
			if (typeof msg.sessionId === "string" && msg.sessionId && sc && typeof sc.projections === "function") try {
				const p = await sc.projections({ sessionId: msg.sessionId }, AbortSignal.timeout(8e3));
				const values = p?.values ?? p?.projection?.values ?? {};
				const view = values?.modelSelection ?? {};
				const sel = view?.next ?? view?.lastUsed;
				if (sel && typeof sel.provider === "string" && sel.provider && typeof sel.model === "string" && sel.model) {
					const current = {
						provider: sel.provider,
						model: sel.model,
						...typeof sel.reasoningEffort === "string" && sel.reasoningEffort ? { reasoningEffort: sel.reasoningEffort } : {}
					};
					data = r && typeof r === "object" ? {
						...r,
						current
					} : { current };
				}
			} catch (error) {
				this.logOnce(`modelSelection projection read failed: ${String(error).slice(0, 160)}`);
			}
			return this.ack(client, msg.reqId, true, void 0, data);
		} catch (error) {
			lastError = String(error);
		}
		this.log("warn", `work model catalog failed: ${lastError.slice(0, 200)}`);
		this.ack(client, msg.reqId, false, `模型目录读取失败: ${lastError.slice(0, 120)}`);
	}
	async handleSelectModel(client, msg) {
		const sc = await this.awaitController();
		if (!sc || typeof sc.selectModel !== "function") return this.ack(client, msg.reqId, false, "宿主模型服务不可用");
		const sel = {
			sessionId: msg.sessionId,
			provider: msg.provider,
			model: msg.model,
			...msg.reasoningEffort ? { reasoningEffort: msg.reasoningEffort } : {}
		};
		try {
			const r = await sc.selectModel(sel, AbortSignal.timeout(15e3));
			this.log("info", `work select-model → ${msg.provider}/${msg.model}`);
			let catalog;
			for (const attempt of this.modelCatalogAttempts(sc)) try {
				catalog = await attempt();
				break;
			} catch {}
			this.forward(msg.sessionId, {
				type: "model_changed",
				sessionId: msg.sessionId,
				provider: msg.provider,
				model: msg.model,
				...msg.reasoningEffort ? { reasoningEffort: msg.reasoningEffort } : {}
			});
			return this.ack(client, msg.reqId, true, void 0, {
				selected: r?.selected,
				catalog
			});
		} catch (error) {
			const lastError = String(error);
			this.log("warn", `work select-model failed: ${lastError.slice(0, 200)}`);
			return this.ack(client, msg.reqId, false, `切换失败: ${lastError.slice(0, 120)}`);
		}
	}
	/**
	
	* 需求2: the permission card's authoritative snapshot, assembled from two
	
	* host surfaces (both host-version-dependent — read everything defensively):
	
	* - the session's durable `permissions` projection (0.1.x ships
	
	*   {options, currentValue}; 0.2.x wire.view collapsed to {currentValue})
	
	* - the process-level preset catalog (`permissionPresets.catalog()` on
	
	*   0.2.x: {options:[{value,name,description?}], defaultOptions,
	
	*   defaultPreset}), falling back to `names` + `optionOf(name)` per entry
	
	* writable = the presets service is mounted AND the session has a live
	
	* agent (the /permission command needs one) — a cold session renders
	
	* read-only, no auto-resume is attempted.
	
	*/
	async readPermissionSnapshot(sessionId) {
		let current = "";
		let defaultPreset;
		const options = [];
		const pp = this.permissionPresetsService();
		try {
			const sc = await this.awaitController(2e3);
			if (sc && typeof sc.projections === "function") {
				const p = await sc.projections({ sessionId }, AbortSignal.timeout(8e3));
				const values = p?.values ?? p?.projection?.values ?? {};
				const perm = values?.permissions;
				const cv = perm?.currentValue ?? perm?.value?.currentValue;
				if (typeof cv === "string" && cv) current = cv;
				if (Array.isArray(perm?.options)) {
					for (const o of perm.options) if (o && typeof o.value === "string" && o.value) options.push({
						value: o.value,
						name: String(o.name ?? o.value),
						...typeof o.description === "string" && o.description ? { description: o.description } : {}
					});
				}
			}
		} catch (error) {
			this.logOnce(`permission projection read failed: ${String(error).slice(0, 160)}`);
		}
		if (pp && typeof pp.catalog === "function") try {
			const cat = await pp.catalog();
			if (cat && typeof cat === "object") {
				options.length = 0;
				for (const o of Array.isArray(cat.options) ? cat.options : []) if (o && typeof o.value === "string" && o.value) options.push({
					value: o.value,
					name: String(o.name ?? o.value),
					...typeof o.description === "string" && o.description ? { description: o.description } : {}
				});
				if (typeof cat.defaultPreset === "string" && cat.defaultPreset) defaultPreset = cat.defaultPreset;
			}
		} catch (error) {
			this.logOnce(`permission catalog read failed: ${String(error).slice(0, 160)}`);
		}
		if (options.length === 0 && pp && Array.isArray(pp.names) && typeof pp.optionOf === "function") try {
			for (const name of pp.names) {
				if (typeof name !== "string" || !name) continue;
				try {
					const o = pp.optionOf(name);
					if (o && typeof o.value === "string" && o.value) options.push({
						value: o.value,
						name: String(o.name ?? o.value),
						...typeof o.description === "string" && o.description ? { description: o.description } : {}
					});
				} catch {}
			}
			if (typeof pp.defaultPreset === "string" && pp.defaultPreset) defaultPreset = pp.defaultPreset;
		} catch (error) {
			this.logOnce(`permission names read failed: ${String(error).slice(0, 160)}`);
		}
		if (!current && pp && typeof pp.current === "function") try {
			const agent = this.resolveAgent(sessionId);
			const session = agent?.session;
			if (session) {
				const c = pp.current(session);
				if (typeof c === "string" && c) current = c;
			}
		} catch (error) {
			this.logOnce(`permission current read failed: ${String(error).slice(0, 160)}`);
		}
		return {
			options,
			current: current || "custom",
			defaultPreset,
			writable: !!pp && !!this.resolveAgent(sessionId)
		};
	}
	/** 需求2: the permission card pull — catalog + current preset. */
	async handlePermissionCatalog(client, msg) {
		try {
			const snap = await this.readPermissionSnapshot(msg.sessionId);
			return this.ack(client, msg.reqId, true, void 0, snap);
		} catch (error) {
			const lastError = String(error);
			this.log("warn", `work permission catalog failed: ${lastError.slice(0, 200)}`);
			return this.ack(client, msg.reqId, false, `权限读取失败: ${lastError.slice(0, 160)}`);
		}
	}
	/**
	
	* 1.2.1: session statistics pull for the 会话设置「上下文」card. Reads dsh's
	
	* OWN session projections through the API controller's non-activating
	
	* `projections` endpoint (serves the persisted projection cache, so a cold
	
	* session works too). Every field is optional; missing projections just
	
	* drop their group and the App renders "—".
	
	*/
	async handleSessionStats(client, msg) {
		try {
			const stats = await this.readSessionStats(msg.sessionId);
			if (!stats) return this.ack(client, msg.reqId, false, "宿主未提供会话统计（旧版 dsh 或安装包未启用 token-meter / session-stats）");
			return this.ack(client, msg.reqId, true, void 0, stats);
		} catch (error) {
			const lastError = String(error);
			this.log("warn", `work session stats failed: ${lastError.slice(0, 200)}`);
			return this.ack(client, msg.reqId, false, `统计读取失败: ${lastError.slice(0, 160)}`);
		}
	}
	/** The host's subagent service (lazily read; undefined on legacy hosts). */
	subagentsService() {
		try {
			return this.ctx.get?.("subagents");
		} catch {
			return void 0;
		}
	}
	agentsService() {
		try {
			return this.ctx.get?.("agents");
		} catch {
			return void 0;
		}
	}
	/**
	
	* Map catalog/descendant rows to the wire shape. `running` is refined through
	
	* `agents.get(id).status` because `activity:"running"` only means the child
	
	* session is alive, not that its agent is executing; when the agents service
	
	* is unavailable we degrade to the activity flag.
	
	*
	
	* `kind` is enforced only when present: `listDescendants` rows carry
	
	* `kind:"child"|"diagnostic"`, while a service-provided `listChildren` (some
	
	* dsh builds) returns bare catalog rows with no `kind` field.
	
	*/
	mapSubagentRows(listed) {
		if (!Array.isArray(listed)) return [];
		const agents = this.agentsService();
		const rows = [];
		for (const entry of listed) {
			const child = entry;
			if (!child || typeof child !== "object") continue;
			if (child.kind !== void 0 && child.kind !== "child") continue;
			const id = typeof child.id === "string" ? child.id : "";
			if (!id) continue;
			const activity = child.activity === "running" || child.activity === "inactive" ? child.activity : void 0;
			const mode = child.mode === "one-shot" || child.mode === "continuable" ? child.mode : void 0;
			let running;
			try {
				const live = agents?.get?.(id);
				if (live && typeof live.status === "string") running = live.status === "running";
			} catch {}
			if (running === void 0 && activity) running = activity === "running";
			rows.push({
				id,
				...typeof child.label === "string" && child.label ? { label: child.label } : {},
				...mode ? { mode } : {},
				...running !== void 0 ? { running } : {},
				...activity ? { activity } : {},
				...typeof child.hasChildren === "boolean" ? { hasChildren: child.hasChildren } : {}
			});
		}
		return rows;
	}
	/**
	
	* Does this host expose a listing method we understand? Current dsh has
	
	* `SubagentRuntime.listDescendants`; some builds expose `listChildren`.
	
	*/
	subagentListingAvailable(svc) {
		return !!svc && (typeof svc.listChildren === "function" || typeof svc.listDescendants === "function");
	}
	async listSubagentRows(parentSessionId) {
		const svc = this.subagentsService();
		if (!this.subagentListingAvailable(svc)) return null;
		const signal = AbortSignal.timeout(3e3);
		if (typeof svc.listChildren === "function") {
			const listed$1 = await svc.listChildren(parentSessionId, signal);
			return this.mapSubagentRows(listed$1);
		}
		const listed = await svc.listDescendants(parentSessionId, signal);
		const direct = Array.isArray(listed) ? listed.filter((entry) => entry && (entry.depth === 1 || entry.parentId === parentSessionId)) : [];
		return this.mapSubagentRows(direct);
	}
	/** Derive (parent, child) from either lifecycle payload shape. */
	subagentPairFromEvent(info, second) {
		const infoParent = typeof info?.parentSessionId === "string" ? info.parentSessionId : void 0;
		const infoChild = typeof info?.id === "string" ? info.id : typeof info?.childSessionId === "string" ? info.childSessionId : void 0;
		if (infoParent && infoChild) return {
			parent: infoParent,
			child: infoChild
		};
		const a = agentSessionId(info);
		const b = agentSessionId(second);
		if (a && b) {
			const parent$1 = this.hasSubscriber(a) ? a : this.hasSubscriber(b) ? b : a;
			return {
				parent: parent$1,
				child: parent$1 === a ? b : a
			};
		}
		const parent = infoParent ?? a;
		const child = infoChild ?? b;
		return {
			...parent ? { parent } : {},
			...child ? { child } : {}
		};
	}
	/**
	
	* `subagents_req`: read-only directory pull. Refuses to serve a session this
	
	* connection is not subscribed to (a paired phone must not enumerate another
	
	* session's children). Every host failure answers ok:false — never throws.
	
	*/
	async handleSubagents(client, msg) {
		if (!msg.sessionId || client.sessionId !== msg.sessionId) return this.ack(client, msg.reqId, false, "只能查询当前已订阅会话的子代理");
		const svc = this.subagentsService();
		if (!this.subagentListingAvailable(svc)) return this.ack(client, msg.reqId, false, "旧版电脑端插件不支持子代理目录");
		try {
			const rows = await this.listSubagentRows(msg.sessionId) ?? [];
			return this.ack(client, msg.reqId, true, void 0, {
				subagents: rows,
				parentAvailable: !!this.resolveAgent(msg.sessionId)
			});
		} catch (error) {
			const reason = String(error?.message ?? error ?? "");
			this.log("warn", `work subagents list failed: ${reason.slice(0, 200)}`);
			return this.ack(client, msg.reqId, false, `子代理目录读取失败: ${reason.slice(0, 160)}`);
		}
	}
	/** Debounced directory push for one parent session (only if subscribed). */
	scheduleSubagentsPush(parentSessionId) {
		if (!parentSessionId) return;
		const existing = this.subagentPushTimers.get(parentSessionId);
		if (existing) clearTimeout(existing);
		const timer = setTimeout(() => {
			this.subagentPushTimers.delete(parentSessionId);
			this.pushSubagents(parentSessionId);
		}, 200);
		const unref = timer.unref;
		if (typeof unref === "function") unref.call(timer);
		this.subagentPushTimers.set(parentSessionId, timer);
	}
	/** Recompute + forward the directory to subscribers of the parent session. */
	async pushSubagents(parentSessionId) {
		let hasSubscriber = false;
		for (const c of this.clients) if (c.sessionId === parentSessionId && c.ws.readyState === c.ws.OPEN) {
			hasSubscriber = true;
			break;
		}
		if (!hasSubscriber || !this.enabled()) return;
		try {
			const rows = await this.listSubagentRows(parentSessionId);
			if (rows === null) return;
			if (!this.enabled()) return;
			this.forward(parentSessionId, {
				type: "subagents",
				sessionId: parentSessionId,
				subagents: rows,
				parentAvailable: !!this.resolveAgent(parentSessionId)
			});
		} catch (error) {
			this.log("warn", `work subagents push failed: ${String(error).slice(0, 160)}`);
		}
	}
	/**
	
	* Fold the three projection units that feed the context card. Semantics
	
	* deliberately mirror the desktop (dsh-client-ui-chat StatsPills +
	
	* dsh-client-ui-conversation ContextMeter) rather than re-deriving numbers:
	
	* - contextPressure → contextWindow / pressureTokens / projectedTokens
	
	* - tokenUsage → the four whole-log billing buckets
	
	* - sessionStats → turns/steps + wall times + decode tokens/ms
	
	*
	
	* Degradation is per layer: no sessionController / no projections endpoint
	
	* (older host) → null; `migration-required` → its (possibly smaller) cache
	
	* hint values; a unit whose provider never sampled usage → field absent.
	
	* Never a fabricated zero.
	
	*/
	async readSessionStats(sessionId) {
		const sc = await this.awaitController(2e3);
		if (!sc || typeof sc.projections !== "function") return null;
		const reading = Promise.resolve(sc.projections({ sessionId }, AbortSignal.timeout(5e3)));
		reading.catch(() => {});
		const raw = await Promise.race([reading, new Promise((_, reject) => {
			const timer = setTimeout(() => reject(new Error("projections timed out after 5s")), 5e3);
			const unref = timer.unref;
			if (typeof unref === "function") unref.call(timer);
		})]);
		const rec = raw ?? {};
		const values = rec.values ?? rec.projection?.values ?? {};
		if (!values) return null;
		const count = (v) => typeof v === "number" && Number.isFinite(v) && v >= 0 ? v : void 0;
		const pressure = values.contextPressure;
		const usage = values.tokenUsage;
		const stats = values.sessionStats;
		const out = {
			contextWindow: count(pressure?.contextWindow),
			pressureTokens: count(pressure?.pressureTokens),
			projectedTokens: count(pressure?.projectedTokens),
			uncachedInputTokens: count(usage?.uncachedInputTokens),
			outputTokens: count(usage?.outputTokens),
			cacheReadTokens: count(usage?.cacheReadTokens),
			cacheWriteTokens: count(usage?.cacheWriteTokens),
			turns: count(stats?.turns),
			steps: count(stats?.steps),
			llmMs: count(stats?.llmMs),
			toolMs: count(stats?.toolMs),
			ttftMs: count(stats?.ttftMs),
			ttftSteps: count(stats?.ttftSteps),
			decodeMs: count(stats?.decodeMs),
			decodeTokens: count(stats?.decodeTokens)
		};
		return Object.values(out).some((v) => v !== void 0) ? out : null;
	}
	/**
	
	* 需求2: switch the session's permission preset. Decided product semantics
	
	* (no native set() call): the name goes through the host's SAME `/permission
	
	* <preset>` command the desktop uses, so every switch leaves a command-log
	
	* trace. The name is whitelist-matched against the snapshot's option values
	
	* BEFORE being spliced into the command line — no arbitrary string ever
	
	* reaches the host. Cold sessions cannot resume in-place: refuse with the
	
	* hint instead of auto-resuming.
	
	*/
	async handleSelectPermission(client, msg) {
		const name = typeof msg.permission === "string" ? msg.permission.trim() : "";
		const snap = await this.readPermissionSnapshot(msg.sessionId);
		if (!name || !snap.options.some((o) => o.value === name)) {
			const known = snap.options.map((o) => o.value).join(", ");
			return this.ack(client, msg.reqId, false, known ? `未知权限档位: ${name || "(空)"}(可用: ${known})` : `宿主权限目录不可用,无法切换`);
		}
		const agent = this.resolveAgent(msg.sessionId);
		if (!agent) return this.ack(client, msg.reqId, false, "会话尚未激活，请先发送一条消息后再切换权限");
		const commands = this.commandsService();
		if (!commands || typeof commands.execute !== "function") return this.ack(client, msg.reqId, false, "宿主命令服务不可用");
		try {
			const exec = await commands.execute(agent, `/permission ${name}`, [], AbortSignal.timeout(3e4));
			const result = exec?.result ?? {};
			if (result.kind === "error") {
				const text = typeof result.text === "string" ? result.text : "";
				this.log("warn", `work select-permission /${name} → error: ${text.slice(0, 160)}`);
				return this.ack(client, msg.reqId, false, `切换失败: ${text.slice(0, 160)}`);
			}
			this.log("info", `work select-permission /${name} → ${String(result.kind ?? "?")}`);
			const after = await this.readPermissionSnapshot(msg.sessionId);
			this.forward(msg.sessionId, {
				type: "permission_changed",
				sessionId: msg.sessionId,
				permission: after.current
			});
			return this.ack(client, msg.reqId, true, void 0, {
				...after,
				selected: name
			});
		} catch (error) {
			const lastError = String(error);
			this.log("warn", `work select-permission /${name} failed: ${lastError.slice(0, 200)}`);
			return this.ack(client, msg.reqId, false, `切换失败: ${lastError.slice(0, 160)}`);
		}
	}
	/** Collapse a permission event burst into ONE re-read (需求2, see the
	
	*  session/event tap in ensureWiring). Timer tracked per session so a
	
	*  disable/re-enable cycle cannot leak it (teardown clears the map). */
	schedulePermissionBroadcast(sessionId) {
		const existing = this.permissionBroadcastTimers.get(sessionId);
		if (existing) clearTimeout(existing);
		const timer = setTimeout(() => {
			this.permissionBroadcastTimers.delete(sessionId);
			this.broadcastPermissionChanged(sessionId);
		}, PERMISSION_BROADCAST_DEBOUNCE_MS);
		if (typeof timer.unref === "function") timer.unref();
		this.permissionBroadcastTimers.set(sessionId, timer);
	}
	/** Re-read the snapshot and push permission_changed to the session's
	
	*  subscribers (desktop-side switches reach the phone through this path). */
	async broadcastPermissionChanged(sessionId) {
		try {
			const snap = await this.readPermissionSnapshot(sessionId);
			this.forward(sessionId, {
				type: "permission_changed",
				sessionId,
				permission: snap.current
			});
		} catch (error) {
			this.log("warn", `work permission broadcast failed: ${String(error).slice(0, 160)}`);
		}
	}
	/**
	
	* Best-effort titles: for the N most recent sessions pull the projections
	
	* once and use the latest turn prompt as the display title (+ cache the
	
	* working directory for the file panel). Projections are read-only and do
	
	* not resume cold sessions; failures just leave the row title-less.
	
	*/
	async enrichSessionMeta(sessions) {
		const sc = await this.awaitController();
		if (!sc || typeof sc.projections !== "function") return;
		const recent = sessions.filter((s) => !s.title).slice(0, 12);
		await Promise.allSettled(recent.map(async (s) => {
			const p = await sc.projections({ sessionId: s.sessionId }, AbortSignal.timeout(1e4));
			const values = p?.values ?? p?.projection?.values ?? {};
			const wd = values?.workingDirectory ?? values?.workspace?.workingDirectory;
			if (typeof wd === "string" && wd) this.cwdCache.set(s.sessionId, wd);
			const outline = Array.isArray(values?.turnOutline) ? values.turnOutline : [];
			for (let i = outline.length - 1; i >= 0; i--) {
				const prompt = typeof outline[i]?.prompt === "string" ? outline[i].prompt.trim() : "";
				if (prompt && !prompt.startsWith("<system-reminder")) {
					s.title = prompt.length > 42 ? `${prompt.slice(0, 42)}…` : prompt;
					break;
				}
			}
		}));
	}
	async handleFileList(client, msg) {
		const cwd = this.cwdCache.get(msg.sessionId);
		if (!cwd) return this.ack(client, msg.reqId, false, "尚未确定该会话的工作目录(请先进入会话)");
		const rel = typeof msg.path === "string" && msg.path.trim() && msg.path.trim() !== "." ? msg.path.trim() : ".";
		const base = resolve(cwd);
		const abs = resolve(cwd, rel);
		if (!isInsideDir(base, abs)) return this.ack(client, msg.reqId, false, "路径越出会话工作目录");
		let realBase;
		let real;
		try {
			realBase = await realpath(base);
			real = await realpath(abs);
		} catch {
			return this.ack(client, msg.reqId, false, "路径不存在或无法解析");
		}
		if (!isInsideDir(realBase, real)) return this.ack(client, msg.reqId, false, "路径越出会话工作目录");
		try {
			const entries = await readdir(abs, { withFileTypes: true });
			const rows = await Promise.all(entries.filter((e) => e.name !== "." && e.name !== "..").map(async (e) => {
				let size;
				let mtimeMs;
				if (e.isFile()) try {
					const st = await stat(resolve(abs, e.name));
					size = st.size;
					mtimeMs = st.mtimeMs;
				} catch {}
				return {
					name: e.name,
					type: e.isDirectory() ? "directory" : e.isFile() ? "file" : "other",
					...size !== void 0 ? { size } : {},
					...mtimeMs !== void 0 ? { mtimeMs } : {}
				};
			}));
			rows.sort((a, b) => a.type === b.type ? a.name.localeCompare(b.name, "zh") : a.type === "directory" ? -1 : 1);
			return this.ack(client, msg.reqId, true, void 0, {
				path: rel,
				entries: rows,
				truncated: false
			});
		} catch (error) {
			return this.ack(client, msg.reqId, false, `目录读取失败: ${String(error).slice(0, 120)}`);
		}
	}
	/**
	
	* 1.2.2: recursive file search / full workspace listing.
	
	*
	
	* The App's file sheet only knows single-level `file_list`; its search bar
	
	* and the "download all / update stale" buttons need every file under the
	
	* workspace in one round-trip. Same containment contract as file_list
	
	* (resolve → literal prefix → realpath → prefix, fail closed), then a bounded
	
	* BFS: ignored trees (VCS/build), symlinks, depth 12, 20k visited nodes and
	
	* `limit` rows (default 200, max 2000). `truncated` tells the App whether the
	
	* result is partial so batch actions can say so instead of silently missing
	
	* files.
	
	*/
	async handleFileSearch(client, msg) {
		const cwd = await this.resolveSessionCwd(msg.sessionId);
		if (!cwd) return this.ack(client, msg.reqId, false, "尚未确定该会话的工作目录(请先进入会话)");
		const rel = typeof msg.path === "string" && msg.path.trim() && msg.path.trim() !== "." ? msg.path.trim() : ".";
		const base = resolve(cwd);
		const abs = resolve(cwd, rel);
		if (!isInsideDir(base, abs)) return this.ack(client, msg.reqId, false, "路径越出会话工作目录");
		let realBase;
		let real;
		try {
			realBase = await realpath(base);
			real = await realpath(abs);
		} catch {
			return this.ack(client, msg.reqId, false, "路径不存在或无法解析");
		}
		if (!isInsideDir(realBase, real)) return this.ack(client, msg.reqId, false, "路径越出会话工作目录");
		const query = typeof msg.query === "string" ? msg.query.trim().toLowerCase() : "";
		const limit = Number.isInteger(msg.limit) && msg.limit > 0 ? Math.min(msg.limit, 2e3) : 200;
		const MAX_VISITED = 2e4;
		const MAX_DEPTH = 12;
		const rows = [];
		let visited = 0;
		let truncated = false;
		const queue = [{
			abs,
			rel: rel === "." ? "" : rel.replace(/\\/g, "/"),
			depth: 0
		}];
		try {
			while (queue.length > 0) {
				if (rows.length >= limit || visited >= MAX_VISITED) {
					truncated = true;
					break;
				}
				const cur = queue.shift();
				let entries;
				try {
					entries = await readdir(cur.abs, { withFileTypes: true });
				} catch {
					continue;
				}
				entries.sort((a, b) => a.name.localeCompare(b.name, "zh"));
				for (const e of entries) {
					if (visited++ >= MAX_VISITED) {
						truncated = true;
						break;
					}
					if (e.name === "." || e.name === "..") continue;
					const childRel = cur.rel ? `${cur.rel}/${e.name}` : e.name;
					if (e.isDirectory()) {
						if (FILE_SEARCH_IGNORED.has(e.name)) continue;
						if (query && e.name.toLowerCase().includes(query)) {
							rows.push({
								path: childRel,
								name: e.name,
								type: "directory"
							});
							if (rows.length >= limit) {
								truncated = true;
								break;
							}
						}
						if (cur.depth + 1 > MAX_DEPTH) {
							truncated = true;
							continue;
						}
						queue.push({
							abs: resolve(cur.abs, e.name),
							rel: childRel,
							depth: cur.depth + 1
						});
						continue;
					}
					if (!e.isFile()) continue;
					if (query && !e.name.toLowerCase().includes(query)) continue;
					let size;
					let mtimeMs;
					try {
						const st = await stat(resolve(cur.abs, e.name));
						size = st.size;
						mtimeMs = st.mtimeMs;
					} catch {}
					rows.push({
						path: childRel,
						name: e.name,
						type: "file",
						...size !== void 0 ? { size } : {},
						...mtimeMs !== void 0 ? { mtimeMs } : {}
					});
					if (rows.length >= limit) {
						truncated = true;
						break;
					}
				}
			}
			rows.sort((a, b) => a.path.localeCompare(b.path, "zh"));
			return this.ack(client, msg.reqId, true, void 0, {
				path: rel,
				entries: rows,
				truncated,
				scanned: visited
			});
		} catch (error) {
			return this.ack(client, msg.reqId, false, `文件搜索失败: ${String(error).slice(0, 120)}`);
		}
	}
	/**
	
	* cwd for a file read, lazily backfilled from `readSession` when the cache
	
	* is still empty — e.g. the phone opens a cached (cold) session and the
	
	* Markdown image requests arrive before any snapshot has run. Without this,
	
	* the first read always failed with "尚未确定该会话的工作目录".
	
	*/
	async resolveSessionCwd(sessionId) {
		const cached$2 = this.cwdCache.get(sessionId);
		if (cached$2) return cached$2;
		const sq = this.sessionQueryService();
		if (!sq || typeof sq.readSession !== "function") return null;
		try {
			const reading = Promise.resolve(sq.readSession(sessionId));
			reading.catch(() => {});
			const full = await Promise.race([reading, new Promise((_, reject) => {
				const timer = setTimeout(() => reject(new Error("readSession timed out after 15000ms")), 15e3);
				const unref = timer.unref;
				if (typeof unref === "function") unref.call(timer);
			})]);
			const cwd = full?.session?.cwd;
			if (typeof cwd === "string" && cwd) {
				this.cwdCache.set(sessionId, cwd);
				return cwd;
			}
		} catch {}
		return null;
	}
	async handleFileRead(client, msg) {
		const cwd = await this.resolveSessionCwd(msg.sessionId);
		if (!cwd) return this.ack(client, msg.reqId, false, "尚未确定该会话的工作目录(请先进入会话)");
		const rel = typeof msg.path === "string" && msg.path.trim() ? msg.path.trim() : "";
		if (!rel) return this.ack(client, msg.reqId, false, "缺少文件路径");
		const base = resolve(cwd);
		const abs = resolve(cwd, rel);
		if (!isInsideDir(base, abs)) return this.ack(client, msg.reqId, false, "路径越出会话工作目录");
		let realBase;
		let real;
		try {
			realBase = await realpath(base);
			real = await realpath(abs);
		} catch {
			return this.ack(client, msg.reqId, false, "路径不存在或无法解析");
		}
		if (!isInsideDir(realBase, real)) return this.ack(client, msg.reqId, false, "路径越出会话工作目录");
		const offset = Number.isInteger(msg.offsetBytes) && msg.offsetBytes >= 0 ? msg.offsetBytes : 0;
		const length = Number.isInteger(msg.lengthBytes) && msg.lengthBytes > 0 ? Math.min(msg.lengthBytes, 512 * 1024) : 512 * 1024;
		try {
			const st = await stat(abs);
			if (!st.isFile()) return this.ack(client, msg.reqId, false, "目标不是普通文件");
			const fh = await open(abs, "r");
			try {
				const buf = Buffer.alloc(Math.min(length, Math.max(st.size - offset, 0)) || length);
				const { bytesRead } = await fh.read(buf, 0, buf.byteLength, offset);
				const data = buf.subarray(0, bytesRead).toString("base64");
				return this.ack(client, msg.reqId, true, void 0, {
					path: rel,
					offset,
					bytesRead,
					totalSize: st.size,
					mtimeMs: st.mtimeMs,
					eof: offset + bytesRead >= st.size,
					dataBase64: data
				});
			} finally {
				await fh.close();
			}
		} catch (error) {
			return this.ack(client, msg.reqId, false, `文件读取失败: ${String(error).slice(0, 120)}`);
		}
	}
	/**
	
	* 1.2.0: read the pixels behind ONE durable image reference.
	
	*
	
	* The journal only ever holds `{type:'image', attachment:{attachmentId,
	
	* mediaType, bytes, width, height, name}}` — no bytes. dsh's desktop UI
	
	* closes that hop with `session.readAttachment`, and the host's own
	
	* `sessionController.attachment` is the same thing (it re-verifies id,
	
	* format, byte length and dimensions, then returns base64). The bridge never
	
	* exposed it, which is exactly why every historical image on the phone fell
	
	* back to the grey placeholder card.
	
	*
	
	* The ref travels through verbatim — the App copied it out of the journal, so
	
	* the host re-checks it rather than trusting a phone-supplied path. Session
	
	* existence is NOT required (the gateway permission scope only); a cold,
	
	* archived or just-deleted session can still render its own history.
	
	*/
	async handleAttachmentRead(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		const ref = msg.attachment;
		if (!ref || typeof ref !== "object" || typeof ref.attachmentId !== "string" || !ref.attachmentId) return this.ack(client, msg.reqId, false, "缺少附件标识");
		const sc = await this.awaitController();
		if (!sc || typeof sc.attachment !== "function") return this.ack(client, msg.reqId, false, "宿主不支持读取附件");
		try {
			const got = await sc.attachment({
				sessionId: msg.sessionId,
				attachment: ref
			}, AbortSignal.timeout(3e4));
			const data = typeof got?.data === "string" ? got.data : "";
			if (!data) return this.ack(client, msg.reqId, false, "附件为空");
			return this.ack(client, msg.reqId, true, void 0, {
				attachment: got.attachment ?? ref,
				dataBase64: data
			});
		} catch (error) {
			const reason = String(error).slice(0, 160);
			this.log("warn", `attachment read failed: ${reason}`);
			return this.ack(client, msg.reqId, false, `附件读取失败: ${reason}`);
		}
	}
	/**
	
	* Line counts for one turn's workspace/changes announcement. The
	
	* workspaceChanges service is provided in-process by dsh-workspace-changes
	
	* (summary(sessionId, seq) → {turn, cwd, files[{path,display,added,deleted}],
	
	* total, added, deleted} | undefined); unavailable when the host lacks the
	
	* plugin or the session was disposed — the phone then renders file names
	
	* without counts. Deliberately NOT part of debug_call's read-only whitelist
	
	* shape: it is its own typed request so the payload stays strict.
	
	*/
	handleChangesSummary(client, msg) {
		if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
		const ctx = this.ctx;
		let svc;
		try {
			svc = typeof ctx.get === "function" ? ctx.get("workspaceChanges") : void 0;
		} catch {
			svc = void 0;
		}
		if (!svc || typeof svc.summary !== "function") {
			this.logOnce("work calibration: workspaceChanges service unavailable — file cards render without line counts");
			return this.ack(client, msg.reqId, false, "宿主无文件变更统计服务");
		}
		try {
			const summary = svc.summary(msg.sessionId, msg.seq);
			if (!summary || typeof summary !== "object") return this.ack(client, msg.reqId, false, "该回合无变更摘要(会话可能已重置)");
			return this.ack(client, msg.reqId, true, void 0, summary);
		} catch (error) {
			return this.ack(client, msg.reqId, false, `变更统计读取失败: ${String(error).slice(0, 120)}`);
		}
	}
};

//#endregion
//#region src/paths.ts
/** Where pairing records + fallback uploads live (mirrors dsh-home conventions). */
function lensDataDir() {
	const home = env.DSH_HOME ?? join(homedir(), ".dsh");
	return join(home, "phone-lens");
}

//#endregion
//#region src/index.ts
/**

* phone-lens host plugin.

*

* Boots the receiver inside the dsh process so uploads can flow straight

* into `ctx.attachments` (and, from Phase 2 on, into agent inboxes) with no

* extra IPC. Everything registered here unwinds with the fiber.

*/
var PhoneLens = class extends Service {
	static inject = ["tools", "typertGateway"];
	static Config = z.any();
	constructor(ctx, rawConfig) {
		super(ctx, "phoneLens");
		const config = normalizeConfig(rawConfig);
		const dataDir = lensDataDir();
		const log = (level, msg) => {
			const target = ctx.logger ?? console;
			target[level]?.(`[phone-lens] ${msg}`);
			try {
				const file = join(dataDir, "boot.log");
				try {
					if (statSync(file).size > 1e6) renameSync(file, `${file}.1`);
				} catch {}
				appendFileSync(file, `${new Date().toISOString()} [${level}] ${msg}\n`, "utf8");
			} catch {}
		};
		const pairing = new PairingStore(config.pairing.codeTtlMs);
		const devices = new DeviceStore(dataDir);
		const appSettings = new AppSettingsStore(join(dataDir, "settings.json"), process.cwd());
		const hub = new ViewHub(config, (level, msg) => log(level, msg));
		const targets = new TargetTracker(config);
		const workBridge = new WorkBridge(ctx, appSettings, log, () => {
			try {
				return String(JSON.parse(readFileSync(new URL("../package.json", import.meta.url), "utf8")).version ?? "0.0.0");
			} catch {
				return "0.0.0";
			}
		});
		const attachments = () => ctx.get?.("attachments");
		try {
			const PHONE_TOOLS = new Set([
				"phone_take_photo",
				"phone_camera_pause",
				"phone_camera_resume",
				"phone_camera_zoom",
				"phone_camera_lens",
				"phone_camera_torch"
			]);
			const toolsSvc = ctx.tools;
			const disposers = [];
			const guardDisposers = disposers;
			if (toolsSvc && typeof toolsSvc.guard === "function") {
				const unguard = toolsSvc.guard((exec) => {
					if (!PHONE_TOOLS.has(exec?.name ?? "")) return void 0;
					if (!appSettings.get().modelToolsEnabled) return "PhoneLens 模型相机工具已在设置中关闭(电脑端 PhoneLens 设置页可重新开启)";
					return void 0;
				});
				guardDisposers.push(unguard);
			}
			ctx.on?.("tools/pre-execute", async (exec, next) => {
				if (!PHONE_TOOLS.has(exec?.name ?? "")) return next();
				const st = appSettings.get();
				if (!st.modelToolsEnabled) return {
					kind: "deny",
					reason: "PhoneLens 模型相机工具已在设置中关闭(电脑端 PhoneLens 设置页可重新开启)"
				};
				if (st.modelToolsConfirmFree) return { kind: "allow" };
				return {
					kind: "ask",
					reason: "PhoneLens 模型相机工具调用(模型免确认调用未开启)",
					displayReason: {
						en: "PhoneLens wants to use the phone camera (confirm-free mode is off)",
						"zh-CN": "PhoneLens 请求调用手机相机(模型免确认调用未开启)"
					}
				};
			});
			if (toolsSvc && typeof toolsSvc.register === "function") {
				const textOutput = {
					schema: { type: "string" },
					render: (_args, value) => [{
						type: "text",
						text: String(value)
					}]
				};
				const asText = (args, key) => {
					const v = args?.[key];
					return typeof v === "string" && v.trim() ? v.trim().slice(0, 60) : void 0;
				};
				const numArg = (args, key) => {
					const v = args?.[key];
					return typeof v === "number" && Number.isFinite(v) ? v : void 0;
				};
				const boolArg = (args, key) => {
					const v = args?.[key];
					return typeof v === "boolean" ? v : void 0;
				};
				disposers.push(toolsSvc.register(defineTool({
					name: "phone_take_photo",
					description: "通过用户配对的手机(PhoneLens)立即拍摄一张照片,照片会直接作为图片提供给你。照片不进入用户输入框、不保存到用户文件夹(与用户的拍照注入模式设置无关)。没有手机连接、手机拒绝拍摄或超时会返回失败原因。仅在对话需要查看手机相机画面时使用(例如用户让你拍摄桌上的文件、白板、实物)。",
					parameters: { note: {
						type: "string",
						description: "可选的照片备注,会出现在文件名里(如'白板'、'发票')"
					} },
					output: textOutput,
					async execute(args, exec) {
						const capture = hub.requestCaptureDirect(asText(args, "note"), 45e3);
						const result = await new Promise((resolve$1) => {
							let done = false;
							const settle = (v) => {
								if (done) return;
								done = true;
								resolve$1(v);
							};
							capture.then((r) => settle(r)).catch((e) => settle({
								ok: false,
								reason: String(e)
							}));
							const sig = exec?.signal;
							if (sig?.aborted) settle({
								ok: false,
								reason: "调用已被取消"
							});
							else if (sig?.addEventListener) sig.addEventListener("abort", () => settle({
								ok: false,
								reason: "调用已被取消"
							}), { once: true });
						});
						if (!result.ok) return `拍照失败: ${result.reason}`;
						if (result.admitted.storage === "attachments" && typeof exec?.deferContext === "function") {
							exec.deferContext(createUserMessage({
								content: [{
									type: "image",
									attachment: result.admitted.ref
								}],
								source: { kind: "plugin:phone-lens" }
							}));
							const dim = result.admitted.ref.width ? `, ${result.admitted.ref.width}x${result.admitted.ref.height}` : "";
							return `照片已拍摄并作为图片直接提供给你(附件 ${result.admitted.ref.attachmentId}${dim}),请结合画面内容回应。`;
						}
						return `照片已拍摄并保存到 ${result.admitted.filePath ?? result.admitted.ref.attachmentId}(当前环境无法直接展示图片)。`;
					}
				})));
				disposers.push(toolsSvc.register(defineTool({
					name: "phone_camera_pause",
					description: "让用户配对的手机摄像头立即进入空闲状态(关闭相机与预览流,省电散热)。适用于用户明确要求关闭手机摄像头、或一段时间内不再需要取景时。手机会回执执行结果。",
					parameters: {},
					output: textOutput,
					async execute() {
						const r = await hub.requestCameraState("camera_idle", 8e3);
						return r.ok ? `手机摄像头已进入空闲状态。` : `操作失败: ${r.reason}`;
					}
				})));
				disposers.push(toolsSvc.register(defineTool({
					name: "phone_camera_resume",
					description: "立即恢复用户配对手机的拍摄状态(打开相机并恢复预览流)。适用于用户要求重新打开手机摄像头、或接下来需要拍照/取景时。手机会回执执行结果。",
					parameters: {},
					output: textOutput,
					async execute() {
						const r = await hub.requestCameraState("camera_resume", 8e3);
						return r.ok ? `手机摄像头已恢复拍摄状态。` : `操作失败: ${r.reason}`;
					}
				})));
				disposers.push(toolsSvc.register(defineTool({
					name: "phone_camera_zoom",
					description: "调整或查询用户配对手机摄像头的变焦倍数。三种用法:设定绝对倍数(如 factor=2.0 表示放大到 2 倍,1.0 为原始大小),相对当前倍数步进(如 step=1 放大一档、step=-1 缩小一档;档位大小由手机决定),或不带任何参数直接查询当前倍数与设备支持的变焦范围。设定/步进超出设备支持范围时会自动收拢到最近的可用倍数,返回设置后的实际倍数与设备支持范围。相机未开启、设备不支持变焦或手机 App 版本过旧时返回失败原因。变焦会同时作用于取景画面与后续拍摄的照片。",
					parameters: {
						factor: {
							type: "number",
							description: "目标变焦倍数(绝对值),如 1.0=原始、2.0=放大到 2 倍"
						},
						step: {
							type: "number",
							description: "相对当前倍数的步进量,正值放大、负值缩小,如 1 或 -1"
						}
					},
					output: textOutput,
					async execute(args) {
						const factor = numArg(args, "factor");
						const step = numArg(args, "step");
						const r = await hub.requestZoom({
							factor,
							step
						}, 8e3);
						if (!r.ok) return `变焦失败: ${r.reason}`;
						const range = r.min !== void 0 && r.max !== void 0 ? `,设备支持 ${fmtX(r.min)} - ${fmtX(r.max)}` : "";
						return factor === void 0 && step === void 0 ? `当前变焦 ${fmtX(r.factor)}${range}。` : `变焦成功:当前 ${fmtX(r.factor)}${range}。`;
					}
				})));
				disposers.push(toolsSvc.register(defineTool({
					name: "phone_camera_lens",
					description: "切换或查询用户配对手机摄像头正在使用的前置/后置镜头。两种用法:lens 传 \"front\" 或 \"back\" 切换到指定镜头(手机会重开相机,约需 1-2 秒);或不带参数查询当前使用的镜头与设备可用的镜头列表。适用于:拍摄 selfie/自己、用户要求切换前后摄像头、或拍照前先确认当前是哪个镜头。相机未开启时仅记录偏好,下次打开相机生效,同样返回成功。手机 App 版本过旧(需 ≥ 1.1.3)或设备只有一个镜头时返回失败或说明。",
					parameters: { lens: {
						type: "string",
						description: "目标镜头方向:\"front\"(前置)或 \"back\"(后置);不传即查询当前镜头"
					} },
					output: textOutput,
					async execute(args) {
						const raw = asText(args, "lens")?.toLowerCase();
						const lens = raw === "front" || raw === "前置" ? "front" : raw === "back" || raw === "后置" ? "back" : void 0;
						if (raw && lens === void 0) return `无法识别的镜头方向 \"${raw}\",请传 \"front\"(前置)或 \"back\"(后置),或不带参数查询。`;
						const r = await hub.requestLens({ lens }, 12e3);
						if (!r.ok) return `镜头操作失败: ${r.reason}`;
						const now = r.lens === "front" ? "前置" : "后置";
						const avail = r.available && r.available.length > 1 ? `,设备可用镜头: ${r.available.map((d) => d === "front" ? "前置" : d === "back" ? "后置" : d).join("、")}` : "";
						return lens === void 0 ? `当前使用${now}摄像头${avail}。` : `已切换到${now}摄像头${avail}。`;
					}
				})));
				disposers.push(toolsSvc.register(defineTool({
					name: "phone_camera_torch",
					description: "打开、关闭或查询用户配对手机的手电筒(闪光灯常亮)。三种用法:on=true 打开常亮照明、on=false 关闭、或不带参数查询当前开关状态。适用于光线不足的拍摄环境:先打开手电筒补光,再调用拍照,拍完关闭。注意:需要相机处于开启状态(相机未开启时返回失败,可先调用 phone_camera_resume 唤醒);前置镜头通常没有闪光灯硬件,部分设备会静默不亮;手机空闲自动关闭相机时手电筒会一同熄灭,长时间照明需保持相机活跃。手机 App 版本过旧(需 ≥ 1.1.6)时返回失败原因。",
					parameters: { on: {
						type: "boolean",
						description: "true 打开常亮照明 / false 关闭;不传即查询当前状态"
					} },
					output: textOutput,
					async execute(args) {
						const on = boolArg(args, "on");
						const r = await hub.requestTorch({ on }, 8e3);
						if (!r.ok) return `手电筒操作失败: ${r.reason}`;
						return on === void 0 ? `手电筒当前${r.on ? "已开启" : "已关闭"}。` : `手电筒已${r.on ? "开启" : "关闭"}。`;
					}
				})));
				const fmtX = (v) => Number.isInteger(v) ? `${v}x` : `${v.toFixed(2).replace(/\.?0+$/, "")}x`;
				ctx.effect?.(() => () => {
					for (const d of disposers) try {
						d();
					} catch {}
				}, "phone-lens.modelTools()");
				log("info", "model camera tools registered (phone_take_photo / phone_camera_pause / phone_camera_resume / phone_camera_zoom / phone_camera_lens / phone_camera_torch)");
			} else log("info", "no tools service on this ctx — model camera tools skipped (standalone/dev)");
		} catch (error) {
			log("warn", `model camera tools not wired (receiver unaffected): ${String(error)}`);
		}
		let handle$1 = null;
		let disposed = false;
		startLensServer({
			config,
			pairing,
			devices,
			hub,
			targets,
			attachments,
			fallbackDir: join(dataDir, "uploads"),
			pendingDir: join(dataDir, "pending"),
			appSettings,
			workBridge,
			log
		}).then(async (h) => {
			if (disposed) {
				h.dispose();
				return;
			}
			handle$1 = h;
			if (appSettings.get().workBetaEnabled) workBridge.setEnabled(true);
			const { code, expiresAt } = pairing.current();
			const qr = await buildPairingQr(code, expiresAt, config);
			process.stdout.write(`\n[phone-lens] 手机扫码配对(或浏览器打开 http://127.0.0.1:${h.port}/view.html):\n${qr.ascii}\n[phone-lens] 备用地址: ${qr.urls.join("  ")}\n\n`);
			if (qr.remotePayload) {
				const r = config.remote;
				const q = new URLSearchParams(qr.remotePayload.split("?")[1] ?? "");
				const scheme = q.get("scheme") ?? r.scheme;
				const payloadHost = q.get("host") ?? r.publicHost;
				const payloadPort = q.get("port") ?? String(r.publicPort);
				const displayHost = payloadHost.includes(":") ? `[${payloadHost}]` : payloadHost;
				const listen = h.remotePort !== null ? `本机监听 ${r.host}:${h.remotePort}` : "远程接入面未启动";
				process.stdout.write(`[phone-lens] 远程扫码配对(${listen}):\n${qr.remoteAscii ?? ""}\n[phone-lens] 远程地址: ${scheme}://${displayHost}:${payloadPort}\n\n`);
			}
			if (config.remote.enabled && !config.remote.publicHost) {
				if (qr.remotePayload) {
					const q = new URLSearchParams(qr.remotePayload.split("?")[1] ?? "");
					const v6 = q.get("host") ?? "";
					const port = q.get("port") ?? "";
					process.stdout.write(`[phone-lens] 远程直连(IPv6, 未加密 http): http://[${v6}]:${port} —— 仅建议实验/可信网络；公网长期使用请配域名+TLS 反代并填写 remote.publicHost；若手机连不上，请在光猫/路由器和 Windows 防火墙放行 ${port} 入站\n`);
				} else process.stdout.write(`[phone-lens] 未找到全局 IPv6 地址，跳过远程直连码\n`);
				if (config.remote.host === "127.0.0.1" && globalIpv6Addresses().length > 0) process.stdout.write(`[phone-lens] 检测到公网 IPv6，但远程面仅监听 127.0.0.1；如需 IPv6 直连请把 remote.host 设为 "::"\n`);
			}
			if (qr.virtualPayload) process.stdout.write(`[phone-lens] 虚拟网配对码(手机需接入同一虚拟网，如 EasyTier；手机 App 扫码即可，按局域网策略、可推流预览):\n${qr.virtualAscii ?? ""}\n[phone-lens] 虚拟网地址: http://${qr.virtualHost}:${config.server.port}\n\n`);
		}).catch((error) => {
			log("error", `receiver failed to start: ${String(error)}`);
			hub.dispose();
		});
		ctx.effect(() => () => {
			disposed = true;
			handle$1?.dispose();
			handle$1 = null;
		}, "phone-lens.server()");
	}
};

//#endregion
export { PhoneLens as default };
//# sourceMappingURL=index.js.map