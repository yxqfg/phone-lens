/**
 * 1.3.7 P2P-only guard: queries EasyTier's CLI for the current peer table and
 * classifies peers by their `cost` field (p2p / Local = direct connection;
 * relay(N) / ring / anything else = relayed). Clients that opt in
 * (X-LM-P2P-Only: 1 or ws ?p2pOnly=1) are blocked when their source address
 * belongs to a relayed peer. Clients without the opt-in are never affected.
 *
 * Failure semantics are intentionally quiet: if the CLI is missing, EasyTier
 * is not running, or the output cannot be parsed, the guard is simply
 * `available=false` (evaluate() → "unknown", which is NOT a block). A failed
 * refresh keeps the last successful snapshot for up to 30s.
 */
import { execFile } from "node:child_process";
import { isIP } from "node:net";
import type { P2pGuardConfig } from "../types.js";

export type P2pVerdict = "allow" | "relay" | "unknown";

export interface P2pGuardStatus {
  enabled: boolean;
  available: boolean;
  checkedAt: number;
  relayIps: string[];
  error?: string;
}

type LogFn = (level: "info" | "warn" | "error", msg: string) => void;

/** A successful snapshot older than this is no longer trusted. */
const SNAPSHOT_STALE_MS = 30_000;
/** Poll delay after a failed refresh (avoids hammering a missing CLI). */
const FAILURE_BACKOFF_MS = 15_000;
/** CLI exec timeout (bounded so a wedged process cannot stall shutdown). */
const CLI_TIMEOUT_MS = 2500;

/**
 * Normalize a peer/source IP: trim, strip outer [], strip a %zone suffix and
 * unwrap an IPv4-mapped IPv6 prefix (::ffff:a.b.c.d → a.b.c.d).
 */
export function normalizeSourceIp(raw: string): string {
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
export function parsePeerCosts(raw: string): Map<string, string> | null {
  const text = String(raw ?? "").trim();
  if (!text) return null;
  let parsed: unknown;
  let jsonOk = true;
  try {
    parsed = JSON.parse(text);
  } catch {
    jsonOk = false;
  }
  if (jsonOk) return parseJsonPeers(parsed);
  return parseTablePeers(text);
}

function parseJsonPeers(parsed: unknown): Map<string, string> | null {
  const peers: Record<string, unknown>[] = [];
  const collect = (item: unknown, allowInstance: boolean): boolean => {
    if (!item || typeof item !== "object" || Array.isArray(item)) return false;
    const obj = item as Record<string, unknown>;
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
    const obj = parsed as Record<string, unknown>;
    if (!collect(obj, true)) return null;
  } else {
    return null;
  }
  const map = new Map<string, string>();
  for (const peer of peers) {
    const ip = normalizeSourceIp(String(peer.ipv4 ?? ""));
    if (!ip) continue;
    const cost = peer.cost === undefined || peer.cost === null ? "" : String(peer.cost);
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
function parseTablePeers(text: string): Map<string, string> | null {
  const lines = text.split(/\r?\n/);
  const map = new Map<string, string>();
  let headerCols: { ip: { start: number; end: number }; cost: { start: number; end: number } } | null = null;
  for (const line of lines) {
    const tokens: { value: string; start: number; end: number }[] = [];
    const re = /\S+/g;
    let m: RegExpExecArray | null;
    while ((m = re.exec(line)) !== null) tokens.push({ value: m[0], start: m.index, end: m.index + m[0].length });
    if (!headerCols) {
      const ipIdx = tokens.findIndex((t) => t.value.toLowerCase() === "ipv4");
      const costIdx = tokens.findIndex((t) => t.value.toLowerCase() === "cost");
      if (ipIdx >= 0 && costIdx >= 0) {
        const span = (idx: number) => ({
          start: tokens[idx]!.start,
          end: idx + 1 < tokens.length ? tokens[idx + 1]!.start : Number.POSITIVE_INFINITY,
        });
        headerCols = { ip: span(ipIdx), cost: span(costIdx) };
      }
      continue;
    }
    if (line.trim() === "") continue;
    // separator rows (dashes/equals) carry no address
    const ipSlice = line.slice(headerCols.ip.start, Number.isFinite(headerCols.ip.end) ? headerCols.ip.end : undefined).trim();
    const costSlice = line.slice(headerCols.cost.start, Number.isFinite(headerCols.cost.end) ? headerCols.cost.end : undefined).trim();
    if (!ipSlice || isIP(normalizeSourceIp(ipSlice)) === 0) continue;
    if (!costSlice) continue;
    map.set(normalizeSourceIp(ipSlice), costSlice);
  }
  return map.size > 0 ? map : null;
}

function isDirectCost(cost: string): boolean {
  const c = cost.trim().toLowerCase();
  return c === "p2p" || c === "local";
}

function relayIpsOf(peers: Map<string, string>): string[] {
  const out: string[] = [];
  for (const [ip, cost] of peers) if (!isDirectCost(cost)) out.push(ip);
  return out.sort();
}

function defaultRunCli(cfg: P2pGuardConfig): () => Promise<string> {
  const invoke = (file: string): Promise<string> =>
    new Promise((resolve, reject) => {
      execFile(
        file,
        ["-p", cfg.rpcPortal, "-o", "json", "peer"],
        { timeout: CLI_TIMEOUT_MS, windowsHide: true, maxBuffer: 2 * 1024 * 1024, encoding: "utf8" },
        (err, stdout) => {
          if (err) reject(err);
          else resolve(String(stdout ?? ""));
        },
      );
    });
  return async () => {
    try {
      return await invoke(cfg.cliPath);
    } catch (err) {
      const code = (err as NodeJS.ErrnoException | null)?.code;
      if (code === "ENOENT" && process.platform === "win32") {
        return await invoke(`${cfg.cliPath}.exe`);
      }
      throw err;
    }
  };
}

export class P2pGuard {
  /** Called after every successful refresh (http.ts sweeps live p2pOnly sockets). */
  onTick?: () => void;

  private readonly cfg: P2pGuardConfig;
  private readonly log: LogFn;
  private readonly runCli: () => Promise<string>;
  private peers: Map<string, string> | null = null;
  private lastSuccessAt = 0;
  private lastCheckedAt = 0;
  private error: string | undefined;
  private timer: NodeJS.Timeout | null = null;
  private stopped = false;
  private started = false;
  private inFlight = false;
  /** Last logged state, so steady-state polling stays silent. */
  private lastOk: boolean | null = null;
  private lastRelayKey: string | null = null;

  constructor(cfg: P2pGuardConfig, log: LogFn, deps?: { runCli?: () => Promise<string> }) {
    this.cfg = cfg;
    this.log = log;
    this.runCli = deps?.runCli ?? defaultRunCli(cfg);
  }

  /** Immediately refresh once (bounded), then start polling. Never throws. */
  async start(): Promise<void> {
    if (!this.cfg.enabled || this.started) return;
    this.started = true;
    await this.refreshOnce();
    if (this.stopped) return;
    this.schedule(this.lastOk === true ? this.cfg.intervalMs : FAILURE_BACKOFF_MS);
  }

  stop(): void {
    this.stopped = true;
    if (this.timer) {
      clearTimeout(this.timer);
      this.timer = null;
    }
  }

  evaluate(sourceIp: string): P2pVerdict {
    if (!this.cfg.enabled) return "allow";
    if (!this.available()) return "unknown";
    const ip = normalizeSourceIp(sourceIp);
    if (!ip) return "allow";
    const cost = this.peers?.get(ip);
    if (cost === undefined) return "allow";
    return isDirectCost(cost) ? "allow" : "relay";
  }

  status(): P2pGuardStatus {
    const available = this.available();
    const status: P2pGuardStatus = {
      enabled: this.cfg.enabled,
      available,
      checkedAt: this.lastCheckedAt,
      relayIps: available && this.peers ? relayIpsOf(this.peers) : [],
    };
    if (this.error) status.error = this.error;
    return status;
  }

  private available(now = Date.now()): boolean {
    return this.cfg.enabled && this.peers !== null && this.lastSuccessAt > 0 && now - this.lastSuccessAt <= SNAPSHOT_STALE_MS;
  }

  private schedule(delayMs: number): void {
    if (this.stopped) return;
    if (this.timer) clearTimeout(this.timer);
    this.timer = setTimeout(() => {
      this.timer = null;
      void this.tick();
    }, delayMs);
    // never keep a process alive only for the guard poll
    this.timer.unref?.();
  }

  private async tick(): Promise<void> {
    if (this.stopped) return;
    await this.refreshOnce();
    if (this.stopped) return;
    this.schedule(this.lastOk === true ? this.cfg.intervalMs : FAILURE_BACKOFF_MS);
  }

  private async refreshOnce(): Promise<void> {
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
      this.error = undefined;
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
      // drop the snapshot immediately once it is older than the stale window
      if (this.peers && now - this.lastSuccessAt > SNAPSHOT_STALE_MS) this.peers = null;
      if (this.lastOk !== false) this.log("warn", `p2p guard: 刷新 easytier peer 表失败: ${message}`);
      this.lastOk = false;
    } finally {
      this.inFlight = false;
    }
  }
}
