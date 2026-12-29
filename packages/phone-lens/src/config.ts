import type { LensConfig } from "./types.js";

/**
 * Offline fallback for the Gitee APK download link. Since v1.0.2 the actual
 * link is resolved from Gitee's public latest-release API at runtime (see
 * server/apk-link.ts), so this constant needs NO per-release bump anymore —
 * it only serves when the API is unreachable, and deliberately points at a
 * release known to exist (pointing it at a future tag would 404 until that
 * release is actually published).
 */
export const GITEE_APK_DEFAULT = "https://gitee.com/qianfengbingtang/phone-lens/releases/download/v1.1.0/app-release.apk";

/** Coerce an unknown config object (cordis patch row / CLI overrides) into LensConfig. */
export function normalizeConfig(raw: unknown): LensConfig {
  const r = (raw ?? {}) as Record<string, any>;
  const server = (r.server ?? {}) as Record<string, any>;
  const limits = (r.limits ?? {}) as Record<string, any>;
  const pairing = (r.pairing ?? {}) as Record<string, any>;
  const preview = (r.preview ?? {}) as Record<string, any>;
  const target = (r.target ?? {}) as Record<string, any>;
  const remote = (r.remote ?? {}) as Record<string, any>;
  const p2pGuard = (r.p2pGuard ?? {}) as Record<string, any>;
  const app = (r.app ?? {}) as Record<string, any>;
  // App download sources: Gitee first (CN-friendly), GitHub as the fallback
  // link. The Gitee URL is resolved from Gitee's latest-release API at
  // runtime (server/apk-link.ts, since v1.0.2) — GITEE_APK_DEFAULT above is
  // only the offline fallback; GitHub's latest/download link is inherently
  // dynamic. Neither needs a bump when a new APK ships.
  const GITHUB_APK = "https://github.com/yxqfg/phone-lens/releases/latest/download/app-release.apk";
  const giteeUrl = typeof app.giteeUrl === "string" && app.giteeUrl ? app.giteeUrl : GITEE_APK_DEFAULT;
  const allowed = Array.isArray(limits.allowedTypes) ? limits.allowedTypes.filter((t: unknown): t is string => typeof t === "string") : undefined;
  return {
    server: {
      host: typeof server.host === "string" && server.host ? server.host : "0.0.0.0",
      port: Number.isInteger(server.port) && server.port! > 0 && server.port! < 65536 ? server.port! : 8791,
    },
    limits: {
      maxUploadBytes: positiveInt(limits.maxUploadBytes, 10 * 1024 * 1024),
      // 1.3.7: videos get their own cap (independent of the image upload limit).
      maxVideoUploadBytes: positiveInt(limits.maxVideoUploadBytes, 100 * 1024 * 1024),
      allowedTypes: allowed && allowed.length > 0 ? allowed : ["image/jpeg", "image/png"],
      previewFrameMaxBytes: positiveInt(limits.previewFrameMaxBytes, 512 * 1024),
      // keep the local upload archive bounded: oldest files are pruned past this
      maxStoredUploads: positiveInt(limits.maxStoredUploads, 200),
    },
    pairing: {
      codeTtlMs: positiveInt(pairing.codeTtlMs, 15 * 60 * 1000),
      // 1.3.7: extra virtual-network hosts for the virtual pairing QR (trimmed,
      // empties dropped) — appended after auto-detected virtual adapters.
      extraHosts: Array.isArray(pairing.extraHosts)
        ? pairing.extraHosts
            .filter((h: unknown): h is string => typeof h === "string")
            .map((h: string) => h.trim())
            .filter((h: string) => h.length > 0)
        : [],
    },
    preview: {
      maxWidth: positiveInt(preview.maxWidth, 854),
      maxHeight: positiveInt(preview.maxHeight, 480),
      fps: clampInt(preview.fps, 1, 30, 10),
      jpegQuality: clampInt(preview.jpegQuality, 20, 95, 70),
    },
    target: {
      mode: target.mode === "pinned" ? "pinned" : "latest",
      pinnedSessionId: typeof target.pinnedSessionId === "string" && target.pinnedSessionId ? target.pinnedSessionId : null,
    },
    // 1.3.7 remote-access surface — off by default, binds loopback only so a
    // tunnel / reverse proxy can reach it without exposing it on the LAN.
    // IPv6 direct example: host: "::" (dual-stack), publicHost: "", scheme: "http"
    // → auto IPv6 QR (always http, port = publicPort || remote.port).
    remote: {
      enabled: remote.enabled === true,
      host: typeof remote.host === "string" && remote.host ? remote.host : "127.0.0.1",
      port: positiveInt(remote.port, 8792),
      publicHost: typeof remote.publicHost === "string" ? remote.publicHost.trim() : "",
      publicPort: nonNegativeInt(remote.publicPort, 0),
      scheme: remote.scheme === "http" ? "http" : "https",
      // host allowlist entries compare lowercase against the Host header hostname
      hostAllowlist: Array.isArray(remote.hostAllowlist)
        ? remote.hostAllowlist
            .filter((h: unknown): h is string => typeof h === "string")
            .map((h: string) => h.trim().toLowerCase())
            .filter((h: string) => h.length > 0)
        : [],
      trustProxy: remote.trustProxy === true,
    },
    // 1.3.7: only-P2P guard (EasyTier relay detection). Default enabled;
    // failures simply leave the guard unavailable (clients without the
    // p2pOnly opt-in are never affected).
    p2pGuard: {
      enabled: p2pGuard.enabled !== false,
      cliPath: typeof p2pGuard.cliPath === "string" && p2pGuard.cliPath.trim() ? p2pGuard.cliPath.trim() : "easytier-cli",
      rpcPortal: typeof p2pGuard.rpcPortal === "string" && p2pGuard.rpcPortal.trim() ? p2pGuard.rpcPortal.trim() : "127.0.0.1:15888",
      intervalMs:
        typeof p2pGuard.intervalMs === "number" && Number.isFinite(p2pGuard.intervalMs)
          ? Math.max(500, Math.floor(p2pGuard.intervalMs))
          : 3000,
    },
    app: {
      giteeUrl,
      githubUrl: typeof app.githubUrl === "string" && app.githubUrl ? app.githubUrl : GITHUB_APK,
      // The QR encodes this URL; defaults to the Gitee release asset.
      downloadUrl: typeof app.downloadUrl === "string" && app.downloadUrl ? app.downloadUrl : giteeUrl,
    },
  };
}

function positiveInt(value: unknown, fallback: number): number {
  return Number.isInteger(value) && (value as number) > 0 ? (value as number) : fallback;
}

function nonNegativeInt(value: unknown, fallback: number): number {
  return Number.isInteger(value) && (value as number) >= 0 ? (value as number) : fallback;
}

function clampInt(value: unknown, min: number, max: number, fallback: number): number {
  if (!Number.isInteger(value)) return fallback;
  const n = value as number;
  return Math.min(max, Math.max(min, n));
}
