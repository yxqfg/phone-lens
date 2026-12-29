import { randomUUID } from "node:crypto";
import type { Dirent } from "node:fs";
import { readdir, realpath, stat as fsStat, open } from "node:fs/promises";
import { resolve, sep } from "node:path";
import type { WebSocket } from "ws";
import type { AppSettingsStore } from "../store/settings.js";
import type { WorkClientMessage, WorkServerMessage, WorkCommandInfo, WorkSkillInfo, WorkDeviceRow, WorkMentionFile, WorkMentionSession, WorkSessionSearchHit, WorkSessionStats, WorkSessionSummary, WorkQuestionItem, WorkStreamFrame, WorkWorkspaceRow, WorkSubagentRow, PermissionSnapshot, WorkPermissionOption, WorkQueueItem, WorkQueueImage, WorkQueueFile } from "../types.js";
import { BUILTIN_COMMAND_TOKENS, commandAliases, commandInputMode, resolveCommandToken, standaloneSplitPlan } from "./command-mode.js";
import { CommandAttemptCache, type CommandAttemptOutcome } from "./command-attempts.js";
import { workspaceRowDirectory, workspaceRowsFromList } from "./workspace-rows.js";

/**
 * 「工作(Beta)」bridge: mirrors dsh sessions to the phone over /ws/work and
 * relays remote control back into the host — in-process, straight through the
 * host's own sessionController (the desktop profile mounts the API controllers
 * even though the HTTP /api bridge itself is web-profile-only).
 *
 * SAFETY MODEL (the reason this class exists in this shape):
 * - Everything is gated behind AppSettings.workBetaEnabled (default FALSE).
 *   While off, no host event is subscribed and /ws/work refuses upgrades —
 *   testing code can never lean on the camera receiver's main paths.
 * - Every host-API touch is defensive: the exact sessionController surface is
 *   host-version-dependent, so calls are try/caught, replies degrade into
 *   work_ack{ok:false} and a one-time probe dump lands in the log for
 *   calibration instead of ever throwing into the host.
 * - No approval waterfall is tapped in this phase: approvals are mirrored
 *   read-only (durable approval/asked|decided events), the desktop keeps
 *   answering them — the host's main approval chain stays untouched.
 */

interface WorkClient {
  ws: WebSocket;
  /** The session this client mirrors; null = only global traffic. */
  sessionId: string | null;
  lastSeenAt: number;
  /** Paired device id (devices.json key, from the upgrade's auth record);
   *  "" for loopback debug links without a record. */
  deviceId: string;
  /** Attach-time snapshot of the paired name — a web-side rename shows up on
   *  the next reconnect (lane-08 P6: accepted). */
  deviceName: string;
  /** 1.2.5: in-flight `session_search` cancellation. A newer search from the
   *  same client aborts the previous one (the provider walks cold logs; two
   *  overlapping walks would burn the host's work budget for nothing). */
  searchAbort?: AbortController;
}

/** Settled ack payload of one command attempt (the unit the 1.2.3 dedupe
 *  cache replays; `data` is exactly what rides work_ack.data). */
type WorkCommandOutcome = CommandAttemptOutcome;

/**
 * Filter out prompt-injection and context events (runtime-context, time-context,
 * skill-catalog, system/developer prompts, model-selection notices, etc.).
 * Dropped both at snapshot delivery and live echo to save bandwidth and keep
 * the phone timeline focused strictly on human/agent dialogue and tool results.
 */
function isContextInjectionEvent(ev: any): boolean {
  if (!ev || typeof ev !== "object") return false;
  const type = ev.type;
  if (type === "system/message" || type === "developer/message") return true;
  if (type === "user/message") {
    const data = ev.data ?? ev.message ?? ev;
    const msg = data.message ?? data;
    const source = msg?.source ?? data?.source;
    if (source && typeof source === "object") {
      const kind = source.kind;
      if (kind && kind !== "user") {
        return true;
      }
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
function sanitizeToolArguments(name: string, args: unknown): unknown {
  if (name !== "cua_run_code") return args;
  let obj: unknown = args;
  if (typeof args === "string") {
    try {
      obj = JSON.parse(args);
    } catch {
      return args;
    }
  }
  if (!obj || typeof obj !== "object" || Array.isArray(obj)) return args;
  const rec = obj as Record<string, unknown>;
  if (!("code" in rec)) return args;
  const { code: _code, ...rest } = rec;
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
function prepareOutgoingEvents(events: any[]): any[] {
  if (!Array.isArray(events)) return [];
  // pass 1: count PTC sub-dispatches per root call
  const counts = new Map<string, number>();
  for (const ev of events) {
    if (ev?.type !== "tool/ptc-dispatch-start") continue;
    const rootCallId = ev?.data?.rootCallId;
    if (typeof rootCallId === "string" && rootCallId) {
      counts.set(rootCallId, (counts.get(rootCallId) ?? 0) + 1);
    }
  }
  // pass 2: filter + annotate
  const out: any[] = [];
  for (const ev of events) {
    if (isContextInjectionEvent(ev)) continue;
    if (ev?.type === "tool/ptc-dispatch" || ev?.type === "tool/ptc-dispatch-start") continue;
    if (ev?.type === "tool/call") {
      const name = typeof ev?.data?.name === "string" ? ev.data.name : "";
      const sanitized = sanitizeToolArguments(name, ev?.data?.arguments);
      const callId = ev?.data?.callId;
      const n = typeof callId === "string" ? counts.get(callId) : undefined;
      const hasPtc = !!n && n > 0;
      if (sanitized !== ev?.data?.arguments || hasPtc) {
        out.push({
          ...ev,
          data: {
            ...ev.data,
            ...(sanitized !== ev?.data?.arguments ? { arguments: sanitized } : {}),
            ...(hasPtc ? { ptcCount: n } : {}),
          },
        });
        continue;
      }
    }
    // Trim 0.4.0 replay payloads (copy, never mutate the journal row).
    const d = ev?.data;
    if (d && typeof d === "object") {
      const hasStream =
        (ev?.type === "assistant/message" || ev?.type === "assistant/attempt") &&
        "stream" in d;
      const src = d?.message?.source;
      const hasReplay =
        src && typeof src === "object" && "replayState" in src;
      if (hasStream || hasReplay) {
        const { stream: _stream, ...restData } = d;
        let nextData: any = restData;
        if (hasReplay) {
          const { replayState: _replayState, ...restSrc } = src;
          nextData = {
            ...restData,
            message: { ...d.message, source: restSrc },
          };
        }
        out.push({ ...ev, data: nextData });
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
function isInsideDir(base: string, abs: string): boolean {
  if (abs === base) return true;
  const norm = (p: string) => (process.platform === "win32" ? p.toLowerCase() : p);
  return norm(abs).startsWith(norm(base) + sep);
}

/**
 * Directory names the recursive file search never descends into. These are
 * VCS/tooling trees: including them would drown real results in vendored code
 * and make the "download all" batch pull half a build directory over the LAN.
 * Match is by exact directory name at any depth.
 */
const FILE_SEARCH_IGNORED = new Set([
  ".git", ".svn", ".hg", "node_modules", "dist", "build", "out", "target",
  ".next", ".nuxt", ".cache", ".turbo", ".gradle", ".idea", ".vscode",
  ".venv", "venv", "__pycache__", ".dsh", ".pytest_cache", ".mypy_cache",
]);

/**
 * Static fallback directory when the host exposes no CommandRuntime service
 *  (still names the six first-party commands so the phone UI stays usable). */
const FALLBACK_COMMANDS: WorkCommandInfo[] = BUILTIN_COMMAND_TOKENS.map((c) => ({
  name: c.en,
  aliases: [c.en, c.zh],
  inputMode: c.inputMode,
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
  // 1.2.6: inbox lifecycle events that drive the phone's pending-queue view.
  // `claimed` is the moment a queued turn actually enters the timeline (its
  // `inserted` echo was suppressed while the agent was running); `discarded`
  // marks an explicit cancel of pending input.
  "agent/inbox/claimed",
  "agent/inbox/discarded",
  "agent/assistant-stream",
  "agent/error",
] as const;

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
function agentSessionId(agent: any): string | null {
  const sid = agent?.session?.sessionId ?? agent?.session?.id ?? agent?.sessionId;
  return typeof sid === "string" && sid ? sid : null;
}

/**
 * 1.2.3: opaque client-side split-group id (command + trailing prompt sent as
 * two work_sends). Trimmed and length-capped, never used for host dedupe.
 */
function clientGroupIdOf(msg: { clientGroupId?: unknown }): string | undefined {
  const id = msg?.clientGroupId;
  return typeof id === "string" && id.trim() ? id.trim().slice(0, 128) : undefined;
}

/**
 * 1.2.6: project one inbox message's content blocks into the wire shape the
 * phone renders. Text blocks are concatenated verbatim; attachments carry only
 * their durable ref (the App re-reads pixels through `attachment_read`).
 */
function queueContentParts(content: unknown): { text: string; images: WorkQueueImage[]; files: WorkQueueFile[] } {
  const texts: string[] = [];
  const images: WorkQueueImage[] = [];
  const files: WorkQueueFile[] = [];
  if (Array.isArray(content)) {
    for (const raw of content) {
      if (!raw || typeof raw !== "object") continue;
      const block = raw as Record<string, any>;
      if (block.type === "text" && typeof block.text === "string") {
        texts.push(block.text);
        continue;
      }
      const attachment = block.attachment;
      if (!attachment || typeof attachment !== "object") continue;
      const attachmentId = typeof attachment.attachmentId === "string" ? attachment.attachmentId : "";
      if (!attachmentId) continue;
      if (block.type === "image") {
        const image: WorkQueueImage = { attachmentId };
        if (typeof attachment.mediaType === "string" && attachment.mediaType) image.mediaType = attachment.mediaType;
        if (typeof attachment.bytes === "number" && Number.isFinite(attachment.bytes)) image.bytes = attachment.bytes;
        if (typeof attachment.width === "number" && Number.isFinite(attachment.width)) image.width = attachment.width;
        if (typeof attachment.height === "number" && Number.isFinite(attachment.height)) image.height = attachment.height;
        if (typeof attachment.name === "string" && attachment.name) image.name = attachment.name;
        images.push(image);
      } else if (block.type === "file") {
        const name = typeof attachment.name === "string" && attachment.name ? attachment.name : "文件";
        const file: WorkQueueFile = { attachmentId, name };
        if (typeof attachment.bytes === "number" && Number.isFinite(attachment.bytes)) file.bytes = attachment.bytes;
        files.push(file);
      }
    }
  }
  return { text: texts.join(""), images, files };
}

/** Single-line preview for the queue dock: text plus `[图片]`/`[文件]` tags. */
function queuePreview(text: string, imageCount: number, fileCount: number): string {
  const flat = text.replace(/\s+/g, " ").trim();
  const tags = [
    ...Array.from({ length: imageCount }, () => "[图片]"),
    ...Array.from({ length: fileCount }, () => "[文件]"),
  ];
  const joined = [flat, ...tags].filter(Boolean).join(" ");
  if (!joined) return "";
  return joined.length > 80 ? `${joined.slice(0, 79)}…` : joined;
}

/**
 * 1.2.6: replace the first text block of a pending message (or append one when
 * the message carried none), keeping every image/file block untouched.
 */
function mergeQueueText(content: unknown, text: string): Array<Record<string, unknown>> {
  const blocks = Array.isArray(content)
    ? content.filter((b): b is Record<string, unknown> => !!b && typeof b === "object")
    : [];
  const next = blocks.map((b) => ({ ...b }));
  const index = next.findIndex((b) => b.type === "text");
  if (index >= 0) next[index] = { ...next[index], type: "text", text };
  else next.push({ type: "text", text });
  return next;
}

/**
 * Map one dsh inbox message to a phone queue row. Only `source.kind === "user"`
 * entries are user prompts — runtime-context/notice injections are dropped.
 */
function queueItemFromMessage(message: any, placement: "queued" | "steering"): WorkQueueItem | null {
  const id = typeof message?.id === "string" ? message.id : "";
  if (!id) return null;
  const source = message?.source;
  if (!source || typeof source !== "object" || source.kind !== "user") return null;
  const { text, images, files } = queueContentParts(message?.content);
  const item: WorkQueueItem = {
    id,
    placement,
    text,
    preview: queuePreview(text, images.length, files.length),
    images,
    files,
    editable: true,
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
function commandResolveFailureReason(error: any): string {
  const code = typeof error?.code === "string" ? error.code : "";
  const message = typeof error?.message === "string" && error.message ? error.message : String(error ?? "");
  switch (code) {
    case "session/not-found":
      return "会话不存在(可能已被删除)";
    case "session/agent-busy":
      return "会话正被其他窗口占用(请在电脑端关闭后重试)";
    case "session/writer-held":
      return "会话正被其他窗口写入(请在电脑端退出该会话后重试)";
    case "gateway/internal":
      return `会话恢复失败: ${message.slice(0, 160)}`;
    default:
      return message && message !== "undefined"
        ? `会话恢复失败: ${message.slice(0, 160)}`
        : "会话恢复失败(未知原因)";
  }
}

const APPROVAL_POLL_MS = 5_000;

/**
 * Mock mode (dev.js smoke tests only, gated by LENS_MOCK_WORK=1): serves
 * fabricated sessions/events/streams so the phone UI can be exercised end to
 * end without a live dsh host. Never active in production — the env var is
 * only ever set by the standalone dev receiver.
 */
const MOCK = process.env.LENS_MOCK_WORK === "1";

const CLIENT_SILENCE_MS = 90_000; // phone pings every 10s; 90s of nothing = half-open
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
const PRESENCE_FRESH_MS = 25_000;

export class WorkBridge {
  private clients = new Set<WorkClient>();
  private wired = false;
  private disposers: Array<() => void> = [];
  /** 需求2: per-session permission_changed debounce timers (teardown-cleared). */
  private permissionBroadcastTimers = new Map<string, ReturnType<typeof setTimeout>>();
  /** 需求5: per-parent debounce timers for `subagents` pushes (teardown-cleared). */
  private subagentPushTimers = new Map<string, ReturnType<typeof setTimeout>>();
  /** 1.2.6: per-session debounce timers for `queue_state` pushes (teardown-cleared). */
  private queuePushTimers = new Map<string, ReturnType<typeof setTimeout>>();
  /** 1.2.6: host-monotonic queue revision per session (bumped only on a real
   *  change, so every mutation does not force a rebase in the App). */
  private queueRevisions = new Map<string, number>();
  /** 1.2.6: last serialized queue payload per session (change detection for
   *  the revision counter). */
  private queueSnapshots = new Map<string, string>();
  /** 需求5: child session id → parent session id (from subagent/start) so an
   *  `agent/status` flip on a child can be routed to the parent's directory. */
  private subagentParents = new Map<string, string>();
  /** rootCallId → count of nested PTC sub-calls (`cua` under `cua_run_code`,
   *  dsh 0.3.0) observed since the root's pre-execute; folded into the root
   *  tool/result echo as ptcCount and deleted on root result. */
  private ptcChildCounts = new Map<string, number>();
  /** sessionController service (lazily probed; null = not available yet). */
  private sc: any = null;
  /** Which service name the probe resolved the controller under. */
  private scServiceName: string | null = null;
  private probeLogged = false;
  /** sessionId → (approvalId → meta) mirror of pending approvals. */
  private pendingApprovals = new Map<string, Map<string, { toolName?: string; reason?: string }>>();
  /**
   * Interactive requests (approval / question) waiting on the phone leg, by
   * request id. The waterfall answerer HOLDS its promise until either the
   * phone answers, the desktop's remote answerer (raced via next()) settles,
   * or the fallback timer fires. First valid answer wins; the loser's card is
   * torn down by an approval_resolved broadcast — a late tap on a torn-down
   * card resolves nothing (AGENTS.md #22 semantics, user-confirmed).
   */
  private pendingInteractions = new Map<
    string,
    {
      sessionId: string;
      kind: "approval" | "question";
      frame: WorkServerMessage;
      phoneSettle: (value: unknown) => void;
      timer: ReturnType<typeof setTimeout>;
      /** 1.3.8: final cutoff timer — after the 30-min grace window the card is
       *  parked in expiredInteractions and leaves the answerable table. */
      finalTimer?: ReturnType<typeof setTimeout>;
      /** Wall clock when the entry was minted — buildApprovalState derives the
       *  row's expiresAt (createdAt + INTERACTION_TIMEOUT_MS) from it (需求4). */
      createdAt: number;
      /** 1.3.8: when the 5-min hold passed (the answer window became a grace
       *  window). Kept answerable until desktop settles or finalTimer fires. */
      timedAt?: number;
      /** Set when the 5-min hold passed. 1.3.8: the card is STILL answerable —
       *  this only drives the App's "已超时，仍可作答" warning + confirmation. */
      timedOut?: boolean;
    }
  >();
  /**
   * 需求4: cards parked here after their answer window FULLY closed (the
   * 5-minute hold + 30-minute grace are over, or in legacy hosts the 5-minute
   * hold). A phone that subscribes afterwards still gets the card's CONTENT —
   * replayed as the same approval_request frame stamped answerable:false
   * (read-only; answerInteraction refuses the id). Entries die at expiresAt
   * (EXPIRED_RETENTION_MS after parking, pruned by pollPendingInput) or
   * earlier when finish()/teardown clears them.
   */
  private expiredInteractions = new Map<string, { sessionId: string; frame: WorkServerMessage; expiresAt: number }>();
  /** sessionId → working directory (learned from readSession / snapshots). */
  private cwdCache = new Map<string, string>();
  private sessionListTimer: ReturnType<typeof setTimeout> | null = null;
  /** Serialized device rows of the last work_devices broadcast (flip detect —
   *  the 10s presence timer only broadcasts on an actual change). */
  private lastDevicesSnapshot = "";
  private presenceTimer: ReturnType<typeof setInterval> | null = null;
  /** Per-session text-delta micro-batch (lane-07 P3): chunk frames carry
   *  ~150-200B of envelope for a few bytes of payload; a 40ms batch cuts the
   *  frame count 5-20×. start/end/non-text frames flush and pass through. */
  private streamBatches = new Map<string, { frame: WorkStreamFrame; timer: ReturnType<typeof setTimeout> }>();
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
  private commandAttempts: CommandAttemptCache<WorkCommandOutcome>;
  /** When awaitController last exhausted its probe loop: probe retry is then
   *  cached for CONTROLLER_PROBE_TTL_MS instead of re-spinning a full 5s loop
   *  on every poll/list against a host that simply lacks the controller. */
  private controllerProbeFailedAt = 0;

  constructor(
    private readonly ctx: any,
    private readonly settings: AppSettingsStore,
    private readonly log: (level: "info" | "warn" | "error", msg: string) => void,
    private readonly version: () => string,
  ) {
    // Built here (not in a field initializer) because the TTL/cap constants
    // are class statics declared later in the class body.
    this.commandAttempts = new CommandAttemptCache({
      ttlMs: WorkBridge.COMMAND_ATTEMPT_TTL_MS,
      maxEntries: WorkBridge.COMMAND_ATTEMPT_MAX,
    });
  }

  enabled(): boolean {
    // mock mode is dev.js-only: always on, no settings fiddling needed
    return MOCK || this.settings.get().workBetaEnabled === true;
  }

  dispose(): void {
    this.teardown();
    // mock streams are dev-only, but a repeated enable/disable cycle in the
    // standalone dev receiver used to leak their intervals
    for (const t of this.mockStreams.values()) clearInterval(t);
    this.mockStreams.clear();
    this.mockQueues.clear();
    for (const c of this.clients) {
      try {
        c.ws.close(1000, "server-dispose");
      } catch {}
    }
    this.clients.clear();
    if (this.sessionListTimer) clearTimeout(this.sessionListTimer);
    this.sessionListTimer = null;
    // belt & braces: teardown() already cleared these, but dispose must not
    // depend on that ordering (presence interval leaks pile up on plugin
    // reload — the http.ts heartbeat lesson)
    if (this.presenceTimer) {
      clearInterval(this.presenceTimer);
      this.presenceTimer = null;
    }
  }

  // ── switch wiring ───────────────────────────────────────────────────────────

  /**
   * React to the settings switch. Turning OFF tears the taps down and closes
   * every work client — nothing keeps listening on the host side.
   */
  setEnabled(on: boolean): void {
    if (on) {
      this.ensureWiring();
      // a client that connected while disabled was refused at the upgrade; but
      // an early-connected client (race) gets its hello now
      for (const c of this.clients) this.sendHello(c);
      return;
    }
    this.teardown();
    for (const c of [...this.clients]) {
      try {
        c.ws.close(4003, "work-beta-disabled");
      } catch {}
    }
    this.clients.clear();
    this.log("info", "work beta disabled — taps removed, clients closed");
  }

  // ── client lifecycle (called from the http upgrade path) ───────────────────

  /**
   * Attach one work client. `device` carries the upgrade's authenticated
   * record ({deviceId, name}) — the http upgrade side owns passing it (same
   * posture as the camera channel's hub.attachCamera); loopback debug links
   * pass undefined and fall back to the placeholder identity below.
   */
  attachClient(ws: WebSocket, device?: { deviceId: string; name: string }): void {
    if (!this.enabled()) {
      try {
        ws.close(4003, "work-beta-disabled");
      } catch {}
      return;
    }
    const client: WorkClient = {
      ws,
      sessionId: null,
      lastSeenAt: Date.now(),
      deviceId: device?.deviceId ?? "",
      deviceName: device?.name ?? "本机调试",
    };
    this.clients.add(client);
    this.ensureWiring();
    ws.on("close", () => {
      client.searchAbort?.abort();
      this.clients.delete(client);
      this.pushDeviceList();
    });
    ws.on("error", (err: unknown) => {
      // ws contract (same as camera/view): an unhandled error emission throws
      this.log("warn", `work ws error: ${String(err)}`);
    });
    ws.on("pong", () => {
      client.lastSeenAt = Date.now();
    });
    ws.on("message", (data: Buffer, isBinary: boolean) => {
      client.lastSeenAt = Date.now();
      if (isBinary) return;
      let msg: WorkClientMessage | null = null;
      try {
        msg = JSON.parse(data.toString("utf8")) as WorkClientMessage;
      } catch {
        return;
      }
      this.onClientMessage(client, msg);
    });
    this.sendHello(client);
    void this.pushSessionList();
    this.pushDeviceList();
    this.log("info", `work client attached (${this.clients.size} online)`);
  }

  /** Called from the shared 20s heartbeat: evict silent clients. */
  pingAll(): void {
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

  clientCount(): number {
    return this.clients.size;
  }

  // ── device presence (contract frame 1: work_devices) ────────────────────────

  /** Device rows for the work_devices broadcast: deduped per deviceId (a
   *  half-open stale connection plus its reconnect can coexist briefly — the
   *  freshest heartbeat wins), online = ws OPEN + lastSeenAt fresh. */
  private snapshotDevices(): WorkDeviceRow[] {
    const now = Date.now();
    const byDevice = new Map<string, WorkClient>();
    for (const c of this.clients) {
      const prev = byDevice.get(c.deviceId);
      if (!prev || c.lastSeenAt > prev.lastSeenAt) byDevice.set(c.deviceId, c);
    }
    const rows: WorkDeviceRow[] = [];
    for (const c of byDevice.values()) {
      rows.push({
        deviceId: c.deviceId,
        // R9-05: `name` is the PRIMARY field (contract settled in types.ts);
        // deviceName is a legacy alias kept for exactly ONE transition release
        // so older Apps keep rendering the card — the next release drops it.
        name: c.deviceName,
        deviceName: c.deviceName,
        sessionId: c.sessionId,
        cwd: c.sessionId ? (this.cwdCache.get(c.sessionId) ?? null) : null,
        online: c.ws.readyState === c.ws.OPEN && now - c.lastSeenAt < PRESENCE_FRESH_MS,
        lastSeenAt: c.lastSeenAt,
      });
    }
    return rows;
  }

  /** Broadcast the device list, flip-driven: an unchanged snapshot sends
   *  nothing (the 10s presence timer recomputes; attach/close/subscribe push
   *  eagerly). The phone consumes it for the device card; a frozen link goes
   *  online:false but STAYS in the list until the 90s eviction removes it. */
  private pushDeviceList(): void {
    let snap: string;
    try {
      snap = JSON.stringify(this.snapshotDevices());
    } catch {
      return;
    }
    if (snap === this.lastDevicesSnapshot) return;
    this.lastDevicesSnapshot = snap;
    this.broadcast({ type: "work_devices", devices: JSON.parse(snap) } satisfies WorkServerMessage);
  }

  // ── host-side wiring ────────────────────────────────────────────────────────

  /**
   * Subscribe to host events + grab the sessionController. Idempotent, lazy:
   * nothing here runs while the beta switch is off.
   */
  private ensureWiring(): void {
    if (this.wired) return;
    this.wired = true;
    const ctx = this.ctx;
    // probe the host surface once (calibration log — one line, bounded)
    if (!this.probeLogged) {
      this.probeLogged = true;
      try {
        const keys = Object.keys(ctx).filter((k) => typeof ctx[k] !== "function" || ["sessionController", "sessionQuery", "workspaceFiles", "agents", "sessions", "approval"].includes(k));
        this.log("info", `work probe: ctx services = ${keys.join(",")}`);
      } catch {}
    }
    // sessionController: direct property read (same posture as ctx.tools —
    // imperative ctx.inject never fires on cordis 4.0.2). May mount later than
    // us: re-probe on demand from the request handlers.
    this.probeSessionController();
    const on = (name: string, handler: (payload: unknown) => void) => {
      try {
        const d = ctx.on?.(name, (payload: unknown) => {
          if (!this.enabled()) return;
          try {
            handler(payload);
          } catch (error) {
            this.log("warn", `work tap ${name} handler failed: ${String(error)}`);
          }
          // sync undefined return: never participate in any waterfall
        });
        if (typeof d === "function") this.disposers.push(d);
      } catch (error) {
        this.log("warn", `work tap ${name} unavailable: ${String(error)}`);
      }
    };
    for (const name of TAPPED_EVENTS) {
      on(name, (payload) => this.routeHostEvent(name, payload));
    }
    // 1.2.0:命令注册表变化(插件挂载/卸载、agent 作用域命令注册)必须让手机
    // 端的命令目录缓存失效——否则一次在「compact 尚未注册」窗口里打开的
    // 面板会把残缺列表钉死到会话结束(实测:冷会话 / fork 出来的会话里
    // /compact 消失)。启动期批量注册会连发几十次,300ms 去抖合并成一次。
    try {
      let pending: ReturnType<typeof setTimeout> | null = null;
      const disarm = ctx.on?.("commands/change", () => {
        if (!this.enabled() || pending !== null) return;
        pending = setTimeout(() => {
          pending = null;
          if (!this.enabled()) return;
          this.broadcast({ type: "commands_changed" });
        }, SESSION_LIST_DEBOUNCE_MS);
        const unref = (pending as unknown as { unref?: () => void }).unref;
        if (typeof unref === "function") unref.call(pending);
      });
      if (typeof disarm === "function") this.disposers.push(disarm);
      this.disposers.push(() => {
        if (pending !== null) clearTimeout(pending);
      });
    } catch (error) {
      this.log("warn", `work tap commands/change unavailable: ${String(error)}`);
    }
    // tool-call live visibility (see TOOL_*_EVENT docs above)
    try {
      const dPre = ctx.on?.(TOOL_PRE_EVENT, (exec: any, next: () => unknown) => {
        if (this.enabled()) {
          try {
            // PTC nested sub-calls (dsh 0.3.0 cua_run_code → cua): they ride the
            // same tool pipeline with callId "<root>:ptc:N" and/or a parent
            // token. Only the root call becomes a phone timeline row — nested
            // calls are counted per root (folded into the root result as
            // ptcCount) instead of echoing hundreds of seq:-1 rows the App's
            // durable-callId pruning can never match.
            const rootCallId = typeof exec?.rootCallId === "string" && exec.rootCallId ? exec.rootCallId : "";
            const isNested = !!exec?.parent || (rootCallId !== "" && rootCallId !== exec.callId);
            if (isNested) {
              if (rootCallId) this.ptcChildCounts.set(rootCallId, (this.ptcChildCounts.get(rootCallId) ?? 0) + 1);
            } else {
              this.ptcChildCounts.delete(exec.callId);
              const sid = agentSessionId(exec?.agent);
              if (sid) {
                this.forward(sid, {
                  type: "session_event",
                  sessionId: sid,
                  event: {
                    type: "tool/call",
                    seq: -1,
                    time: Date.now(),
                    data: {
                      callId: exec.callId,
                      name: exec.name,
                      arguments: sanitizeToolArguments(exec.name, exec.arguments),
                    },
                  },
                });
              }
            }
          } catch (error) {
            // R10-08: silent swallows here hid forward breakages for days —
            // surface them (the waterfall still continues via next() below)
            this.log("warn", `work tool/call forward failed: ${String(error)}`);
          }
        }
        // waterfall: observe-and-pass, never participate
        return next();
      });
      if (typeof dPre === "function") this.disposers.push(dPre);
    } catch (error) {
      this.log("warn", `work tap ${TOOL_PRE_EVENT} unavailable: ${String(error)}`);
    }
    try {
      const dRes = ctx.on?.(TOOL_RESULT_EVENT, (exec: any, result: any) => {
        if (!this.enabled()) return;
        try {
          // same nested-call predicate as tools/pre-execute: sub-call results
          // never echo (the root row carries their count via ptcCount)
          const rootCallId = typeof exec?.rootCallId === "string" && exec.rootCallId ? exec.rootCallId : "";
          const isNested = !!exec?.parent || (rootCallId !== "" && rootCallId !== exec.callId);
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
                // durable tool/result shape: the pairing id rides inside the
                // result message (source.callId == toolCallId == exec.callId)
                message: {
                  role: "tool",
                  source: { kind: "tool", callId: exec.callId },
                  toolCallId: exec.callId,
                  content: Array.isArray(result?.content) ? result.content : [],
                  isError: failed,
                },
                ...(failed ? { error: result.error } : {}),
                ...(ptcCount > 0 ? { ptcCount } : {}),
              },
            },
          });
        } catch (error) {
          // R10-08: same — a dropped tool/result frame is a phone-side timeline
          // hole nobody could diagnose; log it and let the tap return normally
          this.log("warn", `work tool/result forward failed: ${String(error)}`);
        }
      });
      if (typeof dRes === "function") this.disposers.push(dRes);
    } catch (error) {
      this.log("warn", `work tap ${TOOL_RESULT_EVENT} unavailable: ${String(error)}`);
    }
    // 需求5: subagent lifecycle taps. Current dsh emits `subagent/start|end`
    // with one `SubagentRunInfo` payload ({ parentSessionId, id, … }); older
    // builds used (parentAgent, childAgent). Registered separately from
    // TAPPED_EVENTS because the payload shape differs; they only drive a
    // debounced directory push, never answer anything.
    for (const eventName of ["subagent/start", "subagent/end"]) {
      try {
        const dSub = ctx.on?.(eventName, (info: any, second?: any) => {
          if (!this.enabled()) return;
          try {
            const { parent, child } = this.subagentPairFromEvent(info, second);
            if (parent && child) this.subagentParents.set(child, parent);
            const target = parent ?? (child ? this.subagentParents.get(child) : undefined);
            if (target) this.scheduleSubagentsPush(target);
          } catch (error) {
            this.log("warn", `work tap ${eventName} handler failed: ${String(error)}`);
          }
        });
        if (typeof dSub === "function") this.disposers.push(dSub);
      } catch (error) {
        this.log("warn", `work tap ${eventName} unavailable: ${String(error)}`);
      }
    }
    // slash-command registry changed (plugin registered/removed one): tell the
    // phones to drop their cached command directory (same signal the desktop
    // web UI subscribes to for its CommandDirectory invalidation)
    on("commands/change", () => {
      for (const c of this.clients) this.sendTo(c, { type: "commands_changed" } satisfies WorkServerMessage);
    });
    // skill catalog changed (plugin dropped a SKILL.md, preset switched): the
    // desktop's "/" menu lists skills through the same input-trigger surface,
    // so the phone must invalidate its cached slash catalog too. Reusing
    // `commands_changed` keeps the wire unchanged — old Apps just clear their
    // command cache (harmless), new Apps clear commands + skills together.
    for (const event of ["skills/change", "agent-preset/selected"]) {
      on(event, () => {
        for (const c of this.clients) this.sendTo(c, { type: "commands_changed" } satisfies WorkServerMessage);
      });
    }
    // 需求2 permission card live updates: preset switches land as THREE
    // session events in a burst (permission/preset + sandbox/mode +
    // approval/policy — dsh-permission-presets lib/index.js:92-98) and the
    // desktop can flip them too, so tap the session bus itself. TWO-argument
    // registration (session, event) — the on() helper above forwards a single
    // payload, so this one sits outside it. The 120ms debounce re-reads the
    // snapshot once per burst and forwards permission_changed to subscribers
    // only (best-effort: a missed read degrades to the phone's next
    // permission_catalog_req pull).
    try {
      const dPerm = ctx.on?.("session/event", (session: any, event: any) => {
        if (!this.enabled()) return;
        try {
          const type = event?.type;
          const sid = session?.sessionId ?? session?.id;
          // 1.2.3 tail handoff: turn/end is durable NOW. Tell the subscriber
          // so it can re-fetch the tail a second time — the stream `end`
          // refresh fires before turn/end lands, and a dropped late refresh
          // used to leave the final answer folded under「执行中…」until the
          // user re-entered the session (full snapshot path).
          if (type === "turn/end") {
            if (typeof sid !== "string" || !sid || !this.hasSubscriber(sid)) return;
            this.flushStreamBatch(sid);
            this.forward(sid, {
              type: "session_tail_done",
              sessionId: sid,
              ...(typeof event?.data?.turn === "number" ? { turn: event.data.turn } : {}),
              ...(typeof event?.seq === "number" ? { endSeq: event.seq } : {}),
            } satisfies WorkServerMessage);
            return;
          }
          if (type !== "permission/preset" && type !== "sandbox/mode" && type !== "approval/policy") {
            // 1.2.6: the inbox projection records EVERY pending-queue mutation
            // as a durable `agent/inbox/spliced` (desktop, other phone, the
            // agent loop itself). Re-derive the queue view for the phone.
            if (type === "agent/inbox/spliced" && typeof sid === "string" && sid && this.hasSubscriber(sid)) {
              this.scheduleQueuePush(sid);
            }
            return;
          }
          if (typeof sid !== "string" || !sid) return;
          if (!this.hasSubscriber(sid)) return;
          this.schedulePermissionBroadcast(sid);
        } catch (error) {
          this.log("warn", `work permission tap handler failed: ${String(error)}`);
        }
        // observe-and-pass: never participate in the session's event flow
      });
      if (typeof dPerm === "function") this.disposers.push(dPerm);
    } catch (error) {
      this.log("warn", `work tap session/event unavailable: ${String(error)}`);
    }
    // desktop-side archive/unarchive must fold into the phone's list too
    // (plain parallel events, no waterfall participation)
    on("workspace/session-archived", () => this.scheduleSessionListRefresh());
    on("workspace/session-unarchiving", (payload: unknown) => {
      this.scheduleSessionListRefresh();
      // contract frame 2: a phone sitting in the chat keeps a stale archived
      // banner until told the session is writable again. The tap payload
      // shape is build-dependent (lane-02 §5.2) — forward only when a
      // sessionId survives the defensive probe; otherwise the phone-side
      // list diff stays the only recovery path.
      const sid = this.sessionIdFromTapPayload(payload);
      if (sid) {
        this.forward(sid, { type: "session_unarchived", sessionId: sid } satisfies WorkServerMessage);
      } else {
        this.logOnce("workspace/session-unarchiving tap carried no usable sessionId — banner clear relies on the phone-side list diff");
      }
    });
    // workspace registry edits on the desktop (list add/rename/DELETE) fold
    // into the phone's list too: the storage-domain bus announces every
    // commit as {domain,table,key,operation} (dsh-storage-domain
    // src/domain.ts:273,402-407) — the workspace domain is named "workspace"
    // with the "workspaces" table (dsh-workspace lib/index.js:256,267), and
    // table:"" is the domain-wide rewrite frame (domain.ts:217). Filtering by
    // domain keeps the noisy session domain OFF this tap; the 300ms list
    // debounce (scheduleSessionListRefresh) absorbs bursts.
    on("domain/changed", (change: any) => {
      if (change?.domain !== "workspace") return;
      if (change.table !== "workspaces" && change.table !== "") return;
      this.scheduleSessionListRefresh();
    });
    // pending-approval visibility: durable approval events don't hit the live
    // bus either, so poll state() for the subscribed sessions (cheap, and the
    // ONLY signal besides agent/status — the desktop still answers approvals)
    const poll = setInterval(() => void this.pollPendingInput(), APPROVAL_POLL_MS);
    this.disposers.push(() => clearInterval(poll));
    // ── interactive answerers (Beta phase 2) ────────────────────────────────
    // UNLIKE TAPPED_EVENTS these MUST participate in their waterfalls: we hold
    // the request while racing the phone against the desktop's remote
    // answerer (next()). First valid answer wins; the other end gets
    // approval_resolved and tears its card down. No subscriber for the
    // session → don't compete, pass straight through (headless fail-closed
    // semantics stay untouched).
    for (const evt of ["approval/request", "user-questions/request"] as const) {
      try {
        const kind: "approval" | "question" = evt === "approval/request" ? "approval" : "question";
        // prepend is load-bearing: the host's built-in remote bridge
        // registers a HOLD-type answerer for these two events at boot (it
        // parks the request until the desktop web UI answers), and waterfall
        // dispatches in registration order — appended listeners sit BEHIND
        // that hold and are never reached while a desktop UI is attached.
        // Chain-head or nothing; transparent next() when no phone watches.
        const d = ctx.on?.(evt, (req: any, next: () => unknown) => this.raceInteraction(kind, req, next), { prepend: true });
        if (typeof d === "function") this.disposers.push(d);
        this.log("info", `work answerer armed: ${evt} (prepend)`);
      } catch (error) {
        this.log("warn", `work tap ${evt} unavailable: ${String(error)}`);
      }
    }
    this.log("info", `work beta wired (${TAPPED_EVENTS.join(", ")})`);
    // device presence heartbeat: recompute every 10s, broadcast only on a
    // flip (freeze→offline / thaw→online lands within one tick). Cleared in
    // teardown() — an interval leaked across enable cycles would pile up like
    // the http.ts heartbeat timer once did.
    if (!this.presenceTimer) {
      this.presenceTimer = setInterval(() => {
        if (!this.enabled() || this.clients.size === 0) return;
        this.pushDeviceList();
      }, 10_000);
      if (typeof this.presenceTimer.unref === "function") this.presenceTimer.unref();
    }
  }

  /** Defensive sessionId extraction from workspace tap payloads (shape
   *  unverified on this host build — lane-02 §5.2). */
  private sessionIdFromTapPayload(payload: unknown): string | null {
    const p = payload as Record<string, any> | null | undefined;
    if (!p || typeof p !== "object") return null;
    for (const c of [p.sessionId, p.session?.sessionId, p.session?.id, p.id]) {
      if (typeof c === "string" && c) return c;
    }
    return null;
  }

  /** Poll state() for every subscribed session → approval_state mirrors. */
  private async pollPendingInput(): Promise<void> {
    if (!this.enabled()) return;
    // 需求4: the only periodic sweep of the lapsed-card table — entries fall
    // out once their 30-min replay retention has run out (runs even with zero
    // clients attached so the map cannot grow unbounded while nothing watches)
    this.pruneExpiredInteractions();
    if (this.clients.size === 0) return;
    const sc = await this.awaitController();
    if (!sc || typeof sc.state !== "function") return;
    const sids = new Set<string>();
    for (const c of this.clients) if (c.sessionId) sids.add(c.sessionId);
    // mirrors of sessions nobody subscribes anymore are unreachable by this
    // poll (their approval_state has no audience) and would keep stale state
    // forever — drop them (archive / unsubscribe hygiene, H16)
    for (const sid of [...this.pendingApprovals.keys()]) {
      if (!sids.has(sid)) this.pendingApprovals.delete(sid);
    }
    for (const sessionId of sids) {
      try {
        const st = (await sc.state({ sessionId }, AbortSignal.timeout(8_000))) as Record<string, any>;
        const pending = Array.isArray(st?.pendingInput) ? st.pendingInput : [];
        const per = this.pendingApprovals.get(sessionId);
        if (pending.length === 0) {
          if (per) {
            this.pendingApprovals.delete(sessionId);
            this.pushApprovalState(sessionId);
          }
          continue;
        }
        // Rebuild the mirror from the CURRENT pendingInput on EVERY poll: the
        // desktop may answer one of several cards (pending 2 → 1) or a kind
        // may change — both used to fall between the "empty → non-empty" and
        // "non-empty → empty" branches, and the phone kept stale cards until
        // ALL pending cleared (it replaces its approval list wholesale).
        // 需求4: mirror keys stop folding same-kind cards together — a real id
        // wins when the host's pendingInput rows carry one, otherwise each
        // occurrence gets its own kind#n slot (stable across polls regardless
        // of order) so two parallel approvals render as two fallback rows.
        const map = new Map<string, { toolName?: string; reason?: string }>();
        const kindOrdinal = new Map<string, number>();
        for (const item of pending) {
          const row = item as Record<string, any> | null | undefined;
          const realId = row && typeof row === "object" && typeof row.id === "string" && row.id ? row.id : null;
          const kindName = row && typeof row === "object" && typeof row.kind === "string" && row.kind ? row.kind : String(item);
          let key: string;
          if (realId) {
            key = realId;
          } else {
            const n = (kindOrdinal.get(kindName) ?? 0) + 1;
            kindOrdinal.set(kindName, n);
            key = `${kindName}#${n}`;
          }
          // preserve richer metadata a previous mirror may have learned
          map.set(key, per?.get(key) ?? { reason: kindName });
        }
        const changed =
          !per || per.size !== map.size || [...map.keys()].some((k) => !per.has(k));
        this.pendingApprovals.set(sessionId, map);
        if (changed) this.pushApprovalState(sessionId);
      } catch {
        // session gone / cold — the next poll retries
      }
    }
  }

  /** 需求4: drop lapsed cards whose 30-min replay retention has run out. */
  private pruneExpiredInteractions(): void {
    const now = Date.now();
    for (const [id, expired] of this.expiredInteractions) {
      if (expired.expiresAt <= now) this.expiredInteractions.delete(id);
    }
  }

  // ── interactive requests: race phone vs desktop ─────────────────────────────

  /** Any phone currently subscribed to this session (only those get cards). */
  private hasSubscriber(sessionId: string): boolean {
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
  private static INTERACTION_TIMEOUT_MS = 300_000;

  /**
   * 需求4 + 1.3.8: the grace window after the 5-min hold (still answerable),
   * then the read-only replay retention once the final cutoff parks the card
   * in expiredInteractions (answerable:false).
   */
  private static EXPIRED_RETENTION_MS = 30 * 60_000;

  /** Snapshot baseline split threshold (recheck-4 §3.2): slices on EVENT
   *  boundaries into several session_snapshot frames (App merge-by-seq is
   *  idempotent); a single oversized event is never byte-cut. */
  private static SNAPSHOT_CHUNK_BYTES = 8 * 1024 * 1024;

  /** text-delta micro-batch window (lane-07 P3: 30-50ms recommended). */
  private static STREAM_BATCH_MS = 40;

  /** awaitController probe-failure cache TTL (H16). */
  private static CONTROLLER_PROBE_TTL_MS = 30_000;

  /** 1.2.3 replay window for settled command SUCCESSES. Longer than the 300s
   *  execute envelope so a retry after a slow /compact still hits the cached
   *  outcome instead of running the command a second time. Failures are never
   *  kept (a transient error must stay retryable). */
  private static COMMAND_ATTEMPT_TTL_MS = 15 * 60_000;

  /** 1.2.3 command-attempt cache cap. Commands are low-frequency; 128 entries
   *  bounds memory even under a pathological retry loop (completed successes
   *  are evicted oldest-first, in-flight ones are never dropped). */
  private static COMMAND_ATTEMPT_MAX = 128;

  private raceInteraction(kind: "approval" | "question", req: any, next: () => unknown): Promise<unknown> {
    if (!this.enabled()) {
      this.log("info", `race ${kind} skip: disabled`);
      return Promise.resolve(next());
    }
    const sessionId = agentSessionId(req?.agent) ?? "";
    // 需求4: the old `!hasSubscriber(sessionId)` gate dropped the card
    // entirely when no phone subscribed YET — a phone entering afterwards
    // replayed an empty table and never saw what was asked. The desktop leg
    // is a PARALLEL next() either way, so recording the card costs the
    // desktop nothing (same ordering, same settle); the gate now only skips
    // requests we cannot attribute to a session.
    if (!sessionId) {
      this.log("info", `race ${kind} skip: sid=${sessionId || "(none)"} clients=${this.clients.size}`);
      return Promise.resolve(next());
    }
    const id = `wi-${randomUUID()}`;
    const frame = this.buildInteractionFrame(kind, sessionId, id, req);
    if (!frame) {
      this.log("info", `race ${kind} skip: frame null keys=[${Object.keys(req ?? {}).join(",")}]`);
      return Promise.resolve(next()); // unusable payload — let the desktop deal with it
    }

    // start the desktop leg FIRST (synchronously enter the chain), then race
    // C1 (1.3.8): keep the rejection instead of flattening it to "unavailable".
    // For approval "unavailable" is a legal fail-closed outcome (dsh normalizes
    // anything to it), but a question answer MUST be an object: an aborted
    // ask_user_question has to reject so dsh reports ASK_ABORTED, not feed
    // `undefined` into `result.answers.map` (the TypeError that used to be
    // written into the durable tool/result on cancel).
    let desktop: Promise<unknown>;
    try {
      desktop = Promise.resolve(next());
    } catch (error) {
      desktop = Promise.reject(error);
    }
    type DesktopOutcome = { ok: true; value: unknown } | { ok: false; error: unknown };
    const desktopOutcome: Promise<DesktopOutcome> = desktop.then(
      (value) => ({ ok: true as const, value }),
      (error) => (kind === "approval" ? ({ ok: true as const, value: "unavailable" } as DesktopOutcome) : ({ ok: false as const, error } as DesktopOutcome)),
    );

    const raced = new Promise<unknown>((resolve, reject) => {
      let settled = false;
      this.log("info", `race ${kind} enter sid=${sessionId.slice(0, 12)} id=${id}`);
      const finish = (outcome: unknown, extra: "phone" | "desktop") => {
        if (settled) return;
        settled = true;
        this.log("info", `race ${kind} settled via ${extra} outcome=${typeof outcome === "string" ? outcome : "answers"}`);
        clearTimeout(timer);
        clearTimeout(finalTimer);
        this.pendingInteractions.delete(id);
        // 需求4: the request settled — a lapsed (answerable:false) copy must
        // stop replaying too, otherwise a phone subscribing later would see a
        // dead card that contradicts the approval_resolved just broadcast.
        this.expiredInteractions.delete(id);
        // lane-01 R5: cards ride forward(sessionId) — resolve notices follow
        // the same route instead of spamming every other session's phones
        // (their App filters the frame out anyway; pure dead bytes).
        const resolvedOutcome = typeof outcome === "string" ? outcome : "answered";
        this.forward(sessionId, {
          type: "approval_resolved",
          sessionId,
          id,
          ...(typeof outcome === "string" ? { outcome } : outcome && typeof outcome === "object" ? { outcome: "answered" } : {}),
        } satisfies WorkServerMessage);
        // 1.3.8: global alert cleanup (clients not subscribed to this session
        // never saw approval_resolved, so their notification needs its own).
        this.broadcastInteractionResolved(sessionId, id, resolvedOutcome);
        if (extra === "phone") this.settleDesktopRemoteLeg(kind, req, outcome);
        resolve(outcome);
      };
      // C1 (1.3.8): the waterfall itself rejected — e.g. the turn was cancelled
      // while the request was pending. Clean up exactly like finish(), then
      // reject so dsh sees a real abort instead of a malformed "answer".
      const fail = (error: unknown) => {
        if (settled) return;
        settled = true;
        this.log("warn", `race ${kind} rejected via desktop: ${String(error).slice(0, 120)}`);
        clearTimeout(timer);
        clearTimeout(finalTimer);
        this.pendingInteractions.delete(id);
        this.expiredInteractions.delete(id);
        this.forward(sessionId, { type: "approval_resolved", sessionId, id, outcome: "cancelled" } satisfies WorkServerMessage);
        this.broadcastInteractionResolved(sessionId, id, "cancelled");
        reject(error);
      };
      const entry: {
        sessionId: string;
        kind: "approval" | "question";
        frame: WorkServerMessage;
        phoneSettle: (value: unknown) => void;
        timer: ReturnType<typeof setTimeout>;
        finalTimer?: ReturnType<typeof setTimeout>;
        createdAt: number;
        timedAt?: number;
        timedOut?: boolean;
      } = {
        sessionId,
        kind,
        frame,
        phoneSettle: () => {},
        timer: null as unknown as ReturnType<typeof setTimeout>,
        createdAt: Date.now(),
      };
      // phone leg: resolves with a VALID answer (set by answerInteraction) or
      // null at the FINAL cutoff. Must never hold dispose open.
      // 1.3.8: the 5-minute hold no longer locks the card. It only marks the
      // entry timedOut (App shows "已超过 5 分钟，仍可作答" + confirm) and keeps
      // it answerable for the grace window; the finalTimer below is the real
      // cutoff.
      const timer = setTimeout(() => {
        entry.timedOut = true;
        entry.timedAt = Date.now();
        this.log("info", `race ${kind} timed out (still answerable) sid=${sessionId.slice(0, 12)} id=${id}`);
        this.pushApprovalState(sessionId);
      }, WorkBridge.INTERACTION_TIMEOUT_MS);
      if (typeof timer.unref === "function") timer.unref();
      // final cutoff (5-min hold + 30-min grace): now the phone leg really
      // gives up — park the card in the read-only expired table for
      // EXPIRED_RETENTION_MS replay, drop it from the answerable table, then
      // let the desktop leg settle the race (phoneSettle(null) → await desktop).
      const finalTimer = setTimeout(() => {
        if (settled) return;
        entry.timedOut = true;
        entry.timedAt = entry.timedAt ?? Date.now();
        this.pendingInteractions.delete(id);
        this.expiredInteractions.set(id, {
          sessionId,
          frame,
          expiresAt: Date.now() + WorkBridge.EXPIRED_RETENTION_MS,
        });
        this.pushApprovalState(sessionId);
        this.broadcastInteractionResolved(sessionId, id, "expired");
        entry.phoneSettle(null);
      }, WorkBridge.INTERACTION_TIMEOUT_MS + WorkBridge.EXPIRED_RETENTION_MS);
      if (typeof finalTimer.unref === "function") finalTimer.unref();
      entry.timer = timer;
      entry.finalTimer = finalTimer;
      this.pendingInteractions.set(id, entry);
      const phoneP = new Promise<{ value: unknown; from: "phone" }>((resolvePhone) => {
        entry.phoneSettle = (value: unknown) => resolvePhone({ value, from: "phone" });
      });
      const desktopP = desktopOutcome.then((outcome) => ({ outcome, from: "desktop" as const }));
      void Promise.race([phoneP, desktopP]).then(async (first) => {
        if (first.from === "phone") {
          if (first.value == null) {
            // phone leg gave up at the final cutoff: stop competing, let the
            // desktop (or the waterfall's fail-closed tail) settle it
            const outcome = await desktopOutcome;
            if (outcome.ok) finish(outcome.value, "desktop");
            else fail(outcome.error);
          } else {
            finish(first.value, "phone");
          }
        } else {
          const outcome = first.outcome;
          if (outcome.ok) finish(outcome.value, "desktop");
          else fail(outcome.error);
        }
      });
      // announce the card after the race is armed so an instant phone answer
      // can never fall through the cracks
      this.forward(sessionId, frame);
      // 1.3.8: lightweight global alert for clients NOT subscribed to this
      // session (subscribers already got the full approval_request above), so
      // any device/any page can raise a system notification.
      this.broadcastInteractionAlert(sessionId, id, frame, entry.createdAt);
    });
    // lane-10 L3: state().pendingInput only ever carries the bare kind string
    // (host maps getPendingRemoteEvents → "approval"/"question"/"other"), so
    // without this seed the phone's kind-only fallback bar can never show the
    // tool name. pollPendingInput preserves richer metadata across rebuilds.
    // Runs after the executor (the entry is in pendingInteractions by now, so
    // the pushed interactionIds include this card).
    if (kind === "approval") {
      try {
        const cardToolName = (frame as Extract<WorkServerMessage, { type: "approval_request" }>).toolName;
        if (typeof cardToolName === "string" && cardToolName) {
          const per = this.pendingApprovals.get(sessionId) ?? new Map<string, { toolName?: string; reason?: string }>();
          per.set(kind, { ...(per.get(kind) ?? {}), toolName: cardToolName });
          this.pendingApprovals.set(sessionId, per);
          this.pushApprovalState(sessionId);
        }
      } catch {}
    }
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
  private settleDesktopRemoteLeg(kind: "approval" | "question", req: any, outcome: unknown): void {
    let gw: any;
    try {
      const ctxAny = this.ctx as Record<string, any>;
      // ctx.get is the ONLY reliable service read on this host (property reads
      // of host-root services return undefined — sessionController probe
      // precedent); keep the property read as a legacy fallback.
      if (typeof ctxAny.get === "function") gw = ctxAny.get("typertGateway");
    } catch {}
    if (!gw) {
      try {
        gw = (this.ctx as any).typertGateway;
      } catch {}
    }
    if (!gw) {
      this.log("warn", "settle desktop leg: typertGateway not resolvable (desktop card stays)");
      return;
    }
    if (typeof gw.hasLiveClient === "function" && !gw.hasLiveClient()) return; // no desktop UI: nothing to settle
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
      // gateway's carrier key may not equal req.agent.id — only filter when
      // BOTH sides have an id AND they differ; never over-filter on shape
      if (agentId !== undefined && frame?.agentId !== undefined && frame?.agentId !== agentId) continue;
      // R2: the gateway's pending.frame.request is the waterfall request with
      // agent/signal stripped (dsh-api-gateway projectRemoteEventRequest —
      // business fields pass verbatim). Match THIS card's payload so parallel
      // same-kind pendings on one agent stop being torn down together.
      if (!this.sameInteractionRequest(req, frame?.request)) continue;
      try {
        gw.settleRemoteEvent(pending, { kind: "result", value: outcome });
        settledCount++;
      } catch (error) {
        this.log("warn", `settle desktop leg: per-pending settle failed: ${String(error).slice(0, 100)}`);
      }
    }
    if (scanned > 0 && settledCount === 0) {
      this.log("info", `race ${kind} desktop leg: ${scanned} pending scanned but none matched this card's payload (older host without frame.request?) — desktop card left as-is`);
    }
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
  private sameInteractionRequest(req: any, projected: any): boolean {
    if (!projected || typeof projected !== "object") return false;
    const eq = (a: any, b: any) => (a ?? undefined) === (b ?? undefined);
    if (!eq(req?.toolName, projected.toolName)) return false;
    if (!eq(req?.callId, projected.callId)) return false;
    if (!eq(req?.reason, projected.reason)) return false;
    if (!eq(req?.displayReason, projected.displayReason)) return false;
    const aq = Array.isArray(req?.questions) ? req.questions : [];
    const bq = Array.isArray(projected.questions) ? projected.questions : [];
    if (aq.length !== bq.length) return false;
    if (aq.length > 0) {
      const ids = (list: any[]) =>
        list
          .map((q: any) => String(q?.id ?? ""))
          .sort()
          .join("|");
      if (ids(aq) !== ids(bq)) return false;
    }
    return true;
  }
  /** Assemble the phone frame for one interactive request (null = unusable). */
  private buildInteractionFrame(kind: "approval" | "question", sessionId: string, id: string, req: any): WorkServerMessage | null {
    if (kind === "approval") {
      const toolName = typeof req?.toolName === "string" ? req.toolName : undefined;
      if (!toolName && !req?.reason) return null;
      return {
        type: "approval_request",
        sessionId,
        id,
        kind,
        ...(toolName ? { toolName } : {}),
        ...(typeof req?.callId === "string" && req.callId ? { callId: req.callId } : {}),
        ...(typeof req?.reason === "string" && req.reason ? { reason: req.reason } : {}),
        ...(typeof req?.displayReason === "string" && req.displayReason ? { displayReason: req.displayReason } : {}),
      };
    }
    const questions = Array.isArray(req?.questions)
      ? req.questions
          .filter((q: any) => q && typeof q === "object")
          .map((q: any) => ({
            id: String(q.id ?? ""),
            question: String(q.question ?? ""),
            ...(typeof q.detail === "string" && q.detail ? { detail: q.detail } : {}),
            ...(typeof q.header === "string" && q.header ? { header: q.header } : {}),
            ...(q.multiSelect === true ? { multiSelect: true } : {}),
            ...(Array.isArray(q.options)
              ? {
                  options: q.options
                    .filter((o: any) => o && typeof o === "object")
                    .map((o: any) => ({
                      label: String(o.label ?? ""),
                      ...(typeof o.description === "string" && o.description ? { description: o.description } : {}),
                    }))
                    .filter((o: any) => o.label),
                }
              : {}),
          }))
          .filter((q: any) => q.id && q.question)
      : [];
    if (questions.length === 0) return null;
    return {
      type: "approval_request",
      sessionId,
      id,
      kind,
      ...(typeof req?.callId === "string" && req.callId ? { callId: req.callId } : {}),
      questions: questions as WorkQuestionItem[],
    };
  }

  /**
   * Phone answered a card. Stores the validated answer on the entry and
   * settles its phone leg (the race in raceInteraction does the rest).
   * Unknown id = the request already settled elsewhere (the desktop answered
   * first and the phone's card was torn down): the tap is simply void.
   */
  private answerInteraction(client: WorkClient, msg: Extract<WorkClientMessage, { type: "approval_answer" | "question_answer" }>): void {
    const entry = this.pendingInteractions.get(msg.id);
    if (!entry || entry.sessionId !== msg.sessionId) {
      return this.ack(client, msg.reqId, false, "该请求已结束（可能在电脑端已处理）");
    }
    // 1.3.8: a card whose 5-minute hold passed is still answerable during the
    // grace window (entry stays in pendingInteractions until the final cutoff
    // or the desktop leg settles) — no timedOut rejection here any more.
    if (msg.type === "approval_answer") {
      if (entry.kind !== "approval") return this.ack(client, msg.reqId, false, "请求类型不匹配");
      if (msg.outcome !== "allowed-once" && msg.outcome !== "rejected") {
        return this.ack(client, msg.reqId, false, "无效的审批结果");
      }
      this.ack(client, msg.reqId, true);
      entry.phoneSettle(msg.outcome);
      return;
    }
    // question_answer
    if (entry.kind !== "question") return this.ack(client, msg.reqId, false, "请求类型不匹配");
    const frame = entry.frame as Extract<WorkServerMessage, { type: "approval_request" }>;
    const asked = frame.questions ?? [];
    const answers = Array.isArray(msg.answers) ? msg.answers.filter((a) => a && typeof a.id === "string" && Array.isArray(a.selected)) : [];
    const answeredIds = new Set(answers.map((a) => a.id));
    // the host contract requires every question answered exactly once
    if (answers.length !== asked.length || !asked.every((q) => answeredIds.has(q.id))) {
      return this.ack(client, msg.reqId, false, "答案必须恰好覆盖每个问题一次");
    }
    this.ack(client, msg.reqId, true);
    entry.phoneSettle({
      answers: answers.map((a) => ({
        id: a.id,
        selected: a.selected.map(String),
        ...(typeof a.custom === "string" && a.custom ? { custom: a.custom } : {}),
      })),
    });
  }

  /**
   * Re-send every pending interactive card (phone reconnect handshake). 需求4:
   * live entries replay verbatim as before; lapsed cards (expiredInteractions)
   * replay as the SAME approval_request frame stamped answerable:false — the
   * content stays visible, the host refuses any answer for that id — so a
   * phone entering after the desktop raised the request sees what it was
   * instead of an empty table.
   */
  private replayPendingInteractions(client: WorkClient): void {
    for (const entry of this.pendingInteractions.values()) {
      if (entry.sessionId !== client.sessionId) continue;
      // 1.3.8: entries past the 5-min hold are STILL answerable during the
      // grace window — replay them with timedOut:true so the App shows the
      // warning, instead of skipping them (the old R6-02 skip is gone).
      this.sendTo(client, entry.timedOut === true ? ({ ...entry.frame, timedOut: true } as WorkServerMessage) : entry.frame);
    }
    for (const expired of this.expiredInteractions.values()) {
      if (expired.sessionId !== client.sessionId) continue;
      if (expired.frame.type !== "approval_request") continue;
      this.sendTo(client, { ...expired.frame, answerable: false });
    }
  }

  private teardown(): void {
    for (const d of this.disposers) {
      try {
        d();
      } catch {
        // one broken unsubscribe must not starve the rest
      }
    }
    this.disposers = [];
    this.wired = false;
    this.pendingApprovals.clear();
    // held interaction promises fall through to their desktop leg / timer —
    // the waterfall still settles, just without a phone in the race
    for (const entry of this.pendingInteractions.values()) {
      clearTimeout(entry.timer);
      if (entry.finalTimer) clearTimeout(entry.finalTimer);
    }
    this.pendingInteractions.clear();
    // 需求4: lapsed-card copies die with the taps too (a re-enable starts from
    // a clean slate; nothing keeps replaying cards from a disabled bridge)
    this.expiredInteractions.clear();
    // learned cwd rows die with the taps that learned them; the next enable
    // re-learns them from snapshots/lists (keeps dispose cycles leak-free)
    this.cwdCache.clear();
    // 1.2.3: command-attempt dedupe dies with the taps too (a re-enable is a
    // new execution epoch; in-flight executes still settle into dead clients)
    this.commandAttempts.clear();
    if (this.presenceTimer) {
      clearInterval(this.presenceTimer);
      this.presenceTimer = null;
    }
    // pending text-delta batches would otherwise hold their timers into a
    // disabled bridge
    for (const batch of this.streamBatches.values()) clearTimeout(batch.timer);
    this.streamBatches.clear();
    // 需求2: pending permission broadcasts die with the taps too (a stale
    // re-read after re-enable could forward a snapshot taken under a dead
    // sessionController probe)
    for (const timer of this.permissionBroadcastTimers.values()) clearTimeout(timer);
    this.permissionBroadcastTimers.clear();
    // 需求5: pending subagent-directory pushes and the child→parent routing map
    // die with the taps too (a re-enable starts from a clean slate)
    for (const timer of this.subagentPushTimers.values()) clearTimeout(timer);
    this.subagentPushTimers.clear();
    this.subagentParents.clear();
    // PTC sub-call tallies belong to the taps' execution epoch too
    this.ptcChildCounts.clear();
    // 1.2.6: pending queue pushes die with the taps; revisions restart with a
    // clean slate on re-enable (a new execution epoch).
    for (const timer of this.queuePushTimers.values()) clearTimeout(timer);
    this.queuePushTimers.clear();
    this.queueRevisions.clear();
    this.queueSnapshots.clear();
  }

  private probeSessionController(): void {
    if (this.sc) return;
    const ctx = this.ctx as Record<string, any>;
    // cordis service access: ctx.get(name) is the reliable read (attachments
    // precedent); a bare property read only works for some services (tools).
    const candidates = ["sessionController", "apiSessionController", "session"];
    for (const name of candidates) {
      try {
        const viaGet = typeof ctx.get === "function" ? ctx.get(name) : undefined;
        const sc = viaGet ?? ctx[name];
        if (sc && typeof sc === "object") {
          this.sc = sc;
          this.scServiceName = name;
          const proto = Object.getPrototypeOf(sc) ?? {};
          const methods = [...Object.getOwnPropertyNames(proto), ...Object.keys(sc)].filter((m) => typeof (sc as Record<string, unknown>)[m] === "function");
          this.log("info", `work probe: ${name} methods = ${methods.join(",")}`);
          return;
        }
      } catch {
        // try the next candidate
      }
    }
  }

  /**
   * Debug surface for calibration. lane-10 L2 convergence: the full dump
   * (ctx keys + host method signatures) used to reach ANY paired phone —
   * host-internal structure the phone doesn't need. Production now gets the
   * service-availability summary only; the method-signature dump rides the
   * mock receiver (dev.js calibration) exclusively.
   */
  private handleDebugProbe(client: WorkClient, reqId: string): void {
    const ctx = this.ctx as Record<string, any>;
    const gettable: Record<string, boolean> = {};
    for (const name of ["sessionController", "apiSessionController", "sessionQuery", "workspaceFiles", "agents", "sessions", "approval", "tools", "attachments"]) {
      try {
        const v = typeof ctx.get === "function" ? ctx.get(name) : undefined;
        gettable[name] = v !== undefined && v !== null;
      } catch {
        gettable[name] = false;
      }
    }
    if (!MOCK) {
      return this.ack(client, reqId, true, undefined, { gettable, scFound: !!this.sc, scServiceName: this.scServiceName });
    }
    let ctxKeys: string[] = [];
    try {
      ctxKeys = Object.keys(ctx).slice(0, 120);
    } catch {}
    const methodInfo: Record<string, string> = {};
    for (const svcName of ["sessionController", "sessionQuery", "workspaceFiles"]) {
      try {
        const svc = typeof ctx.get === "function" ? ctx.get(svcName) : undefined;
        if (!svc) continue;
        const proto = Object.getPrototypeOf(svc) ?? {};
        for (const m of [...Object.getOwnPropertyNames(proto), ...Object.keys(svc)]) {
          if (typeof svc[m] !== "function" || m === "constructor") continue;
          try {
            methodInfo[`${svcName}.${m}`] = String(svc[m]).slice(0, 240);
          } catch {}
        }
      } catch {}
    }
    this.ack(client, reqId, true, undefined, { ctxKeys, gettable, scFound: !!this.sc, scServiceName: this.scServiceName, methodInfo });
  }

  /**
   * Calibration-only passthrough: invoke a whitelisted READ-ONLY host method
   * with arbitrary args and return the raw JSON. Lets the probe round iterate
   * argument shapes without a rebuild per try. Mutation methods are absent
   * from the whitelist on purpose.
   */
  private async handleDebugCall(client: WorkClient, reqId: string, service: string, method: string, args: unknown[]): Promise<void> {
    const READ_METHODS = new Set([
      "sessionController.list", "sessionController.search", "sessionController.events", "sessionController.page", "sessionController.state",
      "sessionController.projections", "sessionController.modelCatalog", "sessionController.observeState", "sessionController.follow",
      "sessionQuery.listSessions", "sessionQuery.readSession", "sessionQuery.filterSessions",
      // R6-03: workspaceFiles.read/readBytes removed — they return ARBITRARY
      // file bytes for any path (no cwd containment, unlike the typed file_read
      // request below), i.e. a one-message host-file reader. grep showed no
      // consumer (dev.js calibration never sends debug_call; the App/clients
      // don't either) and the workspaceFiles service is not callable in-process
      // on this build anyway (see handleFileList) — the calibration it served
      // is done. Re-add only behind the same containment handleFileRead applies.
      "workspaceFiles.list", "workspaceFiles.stat", "workspaceFiles.changes",
      "agents.get",
    ]);
    const key = `${service}.${method}`;
    if (!READ_METHODS.has(key)) return this.ack(client, reqId, false, `debug_call: ${key} not whitelisted`);
    const ctx = this.ctx as Record<string, any>;
    let svc: any;
    try {
      svc = typeof ctx.get === "function" ? ctx.get(service) : undefined;
    } catch {}
    if (!svc || typeof svc[method] !== "function") return this.ack(client, reqId, false, `debug_call: ${key} unavailable`);
    try {
      // host service methods take (…args, AbortSignal) — JSON can't carry a
      // signal, so the calibration passthrough always appends one
      const result = await svc[method](...args, AbortSignal.timeout(30_000));
      const text = JSON.stringify(result, (_k, v) => (typeof v === "bigint" ? String(v) : v));
      if (text.length > 200_000) {
        return this.ack(client, reqId, true, undefined, { truncated: true, preview: text.slice(0, 100_000) });
      }
      const parsed = JSON.parse(text);
      return this.ack(client, reqId, true, undefined, parsed);
    } catch (error) {
      return this.ack(client, reqId, false, `debug_call ${key} threw: ${String(error).slice(0, 300)}`);
    }
  }

  // ── host event routing (live agent-layer events; shapes per dsh-agent 0.2.x) ─

  private routeHostEvent(name: string, payload: unknown): void {
    const p = payload as Record<string, any> | null | undefined;
    if (!p) return;
    const sessionId = agentSessionId(p.agent);
    switch (name) {
      case "agent/status": {
        if (!sessionId) return;
        const status = typeof p.status === "string" ? p.status : String(p.status ?? "");
        // 1.2.3 ordering: drain the pending text micro-batch first so the
        // phone never sees「已结束」before the final stream chunk.
        this.flushStreamBatch(sessionId);
        this.forward(sessionId, { type: "session_state", sessionId, running: status === "running", status });
        // 1.2.6: a status flip changes `running`/`paused` in the queue view
        // (an interrupted turn keeps its inbox → the phone shows 继续).
        this.scheduleQueuePush(sessionId);
        // 需求5: a child's run/inactive flip changes the parent's directory
        // `running` badge. Forward to the child (above) as usual, and debounce
        // a directory push to the PARENT's subscribers.
        const parentSid = this.subagentParents.get(sessionId);
        if (parentSid) this.scheduleSubagentsPush(parentSid);
        this.scheduleSessionListRefresh();
        break;
      }
      case "agent/assistant-stream": {
        if (!sessionId || !p.frame) return;
        // H10: text-delta chunks ride a 40ms per-session micro-batch (their
        // wire envelope dwarfs the payload); every other frame flushes the
        // batch first so ordering start → deltas → end is preserved.
        this.enqueueStreamFrame(sessionId, p.frame as WorkStreamFrame);
        break;
      }
      case "agent/inbox/inserted": {
        if (!sessionId || !p.message) return;
        // user-message echo: surface it as a durable-shaped event so the
        // phone folds it into the timeline like any snapshot row.
        // Prompt injections and synthetic context events are dropped.
        if (isContextInjectionEvent({ type: "user/message", data: { message: p.message } })) return;
        // 1.2.6: a message queued while the agent RUNS must NOT appear in the
        // timeline yet — the app keeps it in its queue dock until the turn
        // boundary claims it. The `claimed` echo below delivers it at that
        // moment; echoing now made a queued send look already sent.
        const placement = this.inboxPlacement(p.agent, p.message?.id);
        const running = p.agent?.status === "running";
        this.scheduleQueuePush(sessionId);
        if (placement === "queued" && running) return;
        this.forward(sessionId, {
          type: "session_event",
          sessionId,
          event: { type: "user/message", seq: -1, time: Date.now(), data: { message: p.message, inbox: "inserted", ...(placement ? { placement } : {}) } },
        });
        break;
      }
      case "agent/inbox/claimed": {
        if (!sessionId || !p.message) return;
        if (isContextInjectionEvent({ type: "user/message", data: { message: p.message } })) {
          this.scheduleQueuePush(sessionId);
          return;
        }
        // 1.2.6: the queued message is being handed to the model NOW. This is
        // the timeline entry point for a send that was suppressed above.
        this.forward(sessionId, {
          type: "session_event",
          sessionId,
          event: { type: "user/message", seq: -1, time: Date.now(), data: { message: p.message, inbox: "claimed", placement: "queued" } },
        });
        this.scheduleQueuePush(sessionId);
        break;
      }
      case "agent/inbox/discarded": {
        // 1.2.6: pending input was cancelled (desktop or phone remove) — the
        // queue view must drop it; nothing enters the timeline.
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
          event: { type: "agent/error", seq: -1, time: Date.now(), data: { turn: p.turn, step: p.step, error: detail.slice(0, 600) } },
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

  // (retireApproval removed): approval retirement is owned entirely by
  // pollPendingInput, which now diffs the mirror on every poll and retires
  // changed/emptied sets within APPROVAL_POLL_MS — the "wire it into snapshot
  // tails" plan below was never implemented and had no callers.

  private pushApprovalState(sessionId: string): void {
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
  private buildApprovalState(sessionId: string): Extract<WorkServerMessage, { type: "approval_state" }> {
    const pending: Extract<WorkServerMessage, { type: "approval_state" }>["pending"] = [];
    for (const [id, entry] of this.pendingInteractions) {
      if (entry.sessionId !== sessionId) continue;
      const fr = entry.frame.type === "approval_request" ? entry.frame : null;
      if (!fr) continue;
      pending.push({
        id,
        kind: fr.kind,
        ...(fr.toolName !== undefined ? { toolName: fr.toolName } : {}),
        ...(fr.callId !== undefined ? { callId: fr.callId } : {}),
        ...(fr.reason !== undefined ? { reason: fr.reason } : {}),
        ...(fr.displayReason !== undefined ? { displayReason: fr.displayReason } : {}),
        ...(Array.isArray(fr.questions) ? { questionCount: fr.questions.length } : {}),
        answerable: true,
        // 1.3.8: past the 5-min hold the card stays answerable (grace window)
        // and is flagged timedOut so the App warns + confirms before sending.
        ...(entry.timedOut === true ? { timedOut: true } : {}),
        // inside the hold → end of the 5-min window; past the hold → the final
        // cutoff at the end of the 30-min grace window.
        expiresAt:
          entry.timedOut === true
            ? (entry.timedAt ?? entry.createdAt + WorkBridge.INTERACTION_TIMEOUT_MS) + WorkBridge.EXPIRED_RETENTION_MS
            : entry.createdAt + WorkBridge.INTERACTION_TIMEOUT_MS,
      });
    }
    for (const [id, expired] of this.expiredInteractions) {
      if (expired.sessionId !== sessionId) continue;
      const fr = expired.frame.type === "approval_request" ? expired.frame : null;
      if (!fr) continue;
      pending.push({
        id,
        kind: fr.kind,
        ...(fr.toolName !== undefined ? { toolName: fr.toolName } : {}),
        ...(fr.callId !== undefined ? { callId: fr.callId } : {}),
        ...(fr.reason !== undefined ? { reason: fr.reason } : {}),
        ...(fr.displayReason !== undefined ? { displayReason: fr.displayReason } : {}),
        ...(Array.isArray(fr.questions) ? { questionCount: fr.questions.length } : {}),
        answerable: false,
        expiresAt: expired.expiresAt,
      });
    }
    const per = this.pendingApprovals.get(sessionId);
    if (per && pending.length === 0) {
      for (const [id, meta] of per) {
        pending.push({ id, ...(meta.toolName !== undefined ? { toolName: meta.toolName } : {}), ...(meta.reason !== undefined ? { reason: meta.reason } : {}) });
      }
    }
    // contract 4: ids of the live interactive cards for THIS session. Always
    // sent (empty array = deliberate "no card pending") so the phone can
    // reconcile pendingRequests against it — a resolved frame lost to a link
    // blip then self-heals within one poll period.
    const interactionIds = [...this.pendingInteractions.entries()].filter(([, e]) => e.sessionId === sessionId).map(([id]) => id);
    return { type: "approval_state", sessionId, pending, interactionIds };
  }

  /** Send to every client currently subscribed to this session. The old
   *  "no subscriber → dump onto sessionId===null connections" fallback is
   *  GONE (lane-01 R6): the work feature shipped with 1.1.6, and its App
   *  filters every fallback-eligible frame (session_event/approval_state/
   *  model_changed/session_archived/session_state/resolved) against its
   *  subscribedId, so on a subscriberless window those bytes were dropped on
   *  arrival — dead bytes. The list page's running state comes from the
   *  session_list broadcast, not these frames. */
  private forward(sessionId: string, msg: WorkServerMessage): void {
    const text = JSON.stringify(msg);
    for (const c of this.clients) {
      if (c.sessionId === sessionId && c.ws.readyState === c.ws.OPEN) {
        try {
          c.ws.send(text);
        } catch {}
      }
    }
  }

  private broadcast(msg: WorkServerMessage): void {
    const text = JSON.stringify(msg);
    for (const c of this.clients) {
      if (c.ws.readyState === c.ws.OPEN) {
        try {
          c.ws.send(text);
        } catch {}
      }
    }
  }

  /**
   * 1.3.8: lightweight global alert for clients NOT subscribed to this session
   * (subscribers receive the full approval_request via forward()). Carries only
   * what a system notification needs — never question text or tool args.
   */
  private broadcastInteractionAlert(sessionId: string, id: string, frame: WorkServerMessage, createdAt: number): void {
    if (frame.type !== "approval_request") return;
    const questionCount = Array.isArray(frame.questions) ? frame.questions.length : undefined;
    const expiresAt = createdAt + WorkBridge.INTERACTION_TIMEOUT_MS;
    const alert: WorkServerMessage = {
      type: "interaction_alert",
      sessionId,
      id,
      kind: frame.kind,
      ...(frame.toolName !== undefined ? { toolName: frame.toolName } : {}),
      ...(questionCount !== undefined ? { questionCount } : {}),
      createdAt,
      expiresAt,
    };
    const text = JSON.stringify(alert);
    for (const c of this.clients) {
      if (c.sessionId === sessionId) continue; // full frame already forwarded
      if (c.ws.readyState === c.ws.OPEN) {
        try {
          c.ws.send(text);
        } catch {}
      }
    }
  }

  /** 1.3.8: global alert cleanup (settled / aborted / final cutoff). */
  private broadcastInteractionResolved(sessionId: string, id: string, outcome?: string): void {
    const msg: WorkServerMessage = {
      type: "interaction_alert_resolved",
      sessionId,
      id,
      ...(outcome !== undefined ? { outcome } : {}),
    };
    const text = JSON.stringify(msg);
    for (const c of this.clients) {
      if (c.ws.readyState === c.ws.OPEN) {
        try {
          c.ws.send(text);
        } catch {}
      }
    }
  }

  /**
   * H10 (lane-07 P3): buffer per-session text-delta chunks for STREAM_BATCH_MS
   * and emit ONE merged chunk frame — each chunk's ~150-200B envelope used to
   * hit the wire verbatim for a few bytes of text (5-20× amplification). The
   * app's chunk ingestion concatenates `chunk.text`, so a merged frame needs
   * no client change. start/end/non-text frames flush the pending batch and
   * pass through immediately; a new attemptId/revision flushes too.
   */
  private enqueueStreamFrame(sessionId: string, frame: WorkStreamFrame): void {
    const chunk = frame.chunk as { type?: unknown; text?: unknown } | undefined;
    const batchable = frame.type === "chunk" && chunk?.type === "text-delta" && typeof chunk.text === "string";
    if (!batchable) {
      this.flushStreamBatch(sessionId);
      this.forward(sessionId, { type: "stream_frame", sessionId, frame });
      return;
    }
    const existing = this.streamBatches.get(sessionId);
    if (existing && existing.frame.attemptId === frame.attemptId && existing.frame.revision === frame.revision) {
      (existing.frame.chunk as { text: string }).text += (frame.chunk as { text: string }).text;
      if (frame.index !== undefined) existing.frame.index = frame.index;
      return;
    }
    // attempt boundary (or an unflushed stale batch): ship what we hold first
    this.flushStreamBatch(sessionId);
    // copy the first chunk: the host may mutate the frame object after we
    // hand it off to the timer
    const copy: WorkStreamFrame = { ...frame, chunk: { ...(frame.chunk as object) } };
    const timer = setTimeout(() => this.flushStreamBatch(sessionId), WorkBridge.STREAM_BATCH_MS);
    if (typeof timer.unref === "function") timer.unref();
    this.streamBatches.set(sessionId, { frame: copy, timer });
  }

  private flushStreamBatch(sessionId: string): void {
    const batch = this.streamBatches.get(sessionId);
    if (!batch) return;
    this.streamBatches.delete(sessionId);
    clearTimeout(batch.timer);
    this.forward(sessionId, { type: "stream_frame", sessionId, frame: batch.frame });
  }

  // ── pending queue (1.2.6: dsh Agent inbox mirror) ───────────────────────────

  /**
   * Read the session's pending queue.
   * - LIVE agent: `agent.inbox.nextTurn/nextStep` + `agent.status`.
   * - COLD session: the durable `inbox` projection (`values.inbox`), which the
   *   driver keeps folded from `agent/inbox/spliced` — no activation.
   * Returns null only when a cold read genuinely failed (timeout/error): the
   * caller must then keep the phone's last view instead of fabricating an
   * empty queue.
   */
  private async readQueueInbox(sessionId: string): Promise<{ items: WorkQueueItem[]; paused: boolean; running: boolean } | null> {
    const live = this.resolveAgent(sessionId);
    if (live) {
      const running = live.status === "running";
      const items = this.queueItemsFromLiveAgent(live);
      return { items, running, paused: items.some((i) => i.placement === "queued") && !running };
    }
    try {
      const sc = await this.awaitController(4_000);
      if (!sc || typeof sc.projections !== "function") return null;
      const projection = (await sc.projections({ sessionId }, AbortSignal.timeout(4_000))) as Record<string, any>;
      // Both shapes exist across controller layers: {values:{...}} and
      // {projection:{values:{...}}} (readSessionPreset already defends both).
      const values = projection?.values ?? projection?.projection?.values ?? {};
      const inbox = values?.inbox ?? projection?.projection?.inbox;
      const items: WorkQueueItem[] = [];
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
      // No live agent in THIS host: nothing can be running, so queued turns
      // wait for an explicit resume (or the next send, which wakes a driver).
      return { items, running: false, paused: items.some((i) => i.placement === "queued") };
    } catch (error) {
      this.logOnce(`queue projection read failed: ${String(error).slice(0, 160)}`);
      return null;
    }
  }

  private queueItemsFromLiveAgent(agent: any): WorkQueueItem[] {
    const items: WorkQueueItem[] = [];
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
    } catch {
      // a half-mounted inbox degrades to an empty view, never a throw
    }
    return items;
  }

  /** Which inbox list currently holds this message id (null = not pending). */
  private inboxPlacement(agent: any, messageId: unknown): "queued" | "steering" | null {
    if (typeof messageId !== "string" || !messageId) return null;
    try {
      const nextTurn = Array.isArray(agent?.inbox?.nextTurn) ? agent.inbox.nextTurn : [];
      if (nextTurn.some((m: any) => m?.id === messageId)) return "queued";
      const nextStep = Array.isArray(agent?.inbox?.nextStep) ? agent.inbox.nextStep : [];
      if (nextStep.some((m: any) => m?.id === messageId)) return "steering";
    } catch {}
    return null;
  }

  /** Resolve the agent behind a queue mutation (resumes a cold session). */
  private async resolveQueueAgent(sessionId: string): Promise<{ agent: any | null; reason?: string }> {
    const resolved = await this.resolveCommandAgent(sessionId);
    if (!resolved.agent) return resolved;
    const inbox = resolved.agent.inbox;
    if (!inbox || typeof inbox !== "object" || typeof inbox.replace !== "function" || typeof inbox.remove !== "function" || typeof inbox.prepend !== "function") {
      return { agent: null, reason: "宿主暂不支持发送队列(请升级 dsh)" };
    }
    return resolved;
  }

  private locateQueueMessage(agent: any, itemId: string): { target: "next-turn" | "next-step"; message: any } | null {
    try {
      const nextTurn = Array.isArray(agent?.inbox?.nextTurn) ? agent.inbox.nextTurn : [];
      const inTurn = nextTurn.find((m: any) => m?.id === itemId);
      if (inTurn) return { target: "next-turn", message: inTurn };
      const nextStep = Array.isArray(agent?.inbox?.nextStep) ? agent.inbox.nextStep : [];
      const inStep = nextStep.find((m: any) => m?.id === itemId);
      if (inStep) return { target: "next-step", message: inStep };
    } catch {}
    return null;
  }

  /** Best-effort put-back after a failed queue move (never duplicates). */
  private restoreQueueMessage(agent: any, message: any): void {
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
  private async pushQueueState(sessionId: string, client?: WorkClient): Promise<void> {
    const state = await this.readQueueInbox(sessionId);
    if (!state) return;
    const snapshot = JSON.stringify(state);
    let revision = this.queueRevisions.get(sessionId) ?? 0;
    if (this.queueSnapshots.get(sessionId) !== snapshot) {
      revision += 1;
      this.queueRevisions.set(sessionId, revision);
      this.queueSnapshots.set(sessionId, snapshot);
    }
    const frame: WorkServerMessage = {
      type: "queue_state",
      sessionId,
      items: state.items,
      paused: state.paused,
      running: state.running,
      revision,
    };
    if (client) this.sendTo(client, frame);
    else this.forward(sessionId, frame);
  }

  /** Debounced queue push (bursts of inbox splices collapse into one read). */
  private scheduleQueuePush(sessionId: string): void {
    if (!sessionId || !this.enabled() || !this.hasSubscriber(sessionId)) return;
    const existing = this.queuePushTimers.get(sessionId);
    if (existing) clearTimeout(existing);
    const timer = setTimeout(() => {
      this.queuePushTimers.delete(sessionId);
      void this.pushQueueState(sessionId);
    }, QUEUE_PUSH_DEBOUNCE_MS);
    if (typeof timer.unref === "function") timer.unref();
    this.queuePushTimers.set(sessionId, timer);
  }

  /** queue_req: unicast the authoritative queue (an empty queue is answered). */
  private async handleQueueReq(client: WorkClient, msg: Extract<WorkClientMessage, { type: "queue_req" }>): Promise<void> {
    if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
    if (client.sessionId !== msg.sessionId) return this.ack(client, msg.reqId, false, "未订阅该会话");
    await this.pushQueueState(msg.sessionId, client);
    return this.ack(client, msg.reqId, true);
  }

  /** queue_edit: replace the pending message's text, keep its attachments. */
  private async handleQueueEdit(client: WorkClient, msg: Extract<WorkClientMessage, { type: "queue_edit" }>): Promise<void> {
    if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
    if (client.sessionId !== msg.sessionId) return this.ack(client, msg.reqId, false, "未订阅该会话");
    const itemId = typeof msg.itemId === "string" ? msg.itemId : "";
    if (!itemId) return this.ack(client, msg.reqId, false, "缺少消息 id");
    // dsh's own queue edit refuses blank content (desktop updateQueue does the
    // same), so the phone cannot empty a message — it removes it instead.
    const text = typeof msg.text === "string" ? msg.text.trim() : "";
    if (!text) return this.ack(client, msg.reqId, false, "消息内容不能为空");
    const { agent, reason } = await this.resolveQueueAgent(msg.sessionId);
    if (!agent) return this.ack(client, msg.reqId, false, reason ?? "宿主暂不支持发送队列");
    const located = this.locateQueueMessage(agent, itemId);
    if (!located) return this.ack(client, msg.reqId, false, "该消息已不在队列中");
    try {
      const content = mergeQueueText(located.message?.content, text);
      const replaced = agent.inbox.replace(itemId, { ...located.message, content });
      if (replaced === false) return this.ack(client, msg.reqId, false, "该消息已不在队列中");
      await this.pushQueueState(msg.sessionId);
      return this.ack(client, msg.reqId, true);
    } catch (error) {
      this.log("warn", `work queue edit failed: ${String(error).slice(0, 200)}`);
      // Even a failed mutation re-pushes the authoritative state so a phone
      // button whose optimistic row already moved re-syncs on the same ack.
      try {
        await this.pushQueueState(msg.sessionId);
      } catch {}
      return this.ack(client, msg.reqId, false, `编辑失败: ${String(error).slice(0, 120)}`);
    }
  }

  /** queue_remove: cancel one still-pending message of either placement. */
  private async handleQueueRemove(client: WorkClient, msg: Extract<WorkClientMessage, { type: "queue_remove" }>): Promise<void> {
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
      // Staged file receipts are authority for ONE prompt; a removed prompt
      // never consumes them, so retire them like the desktop's updateQueue.
      const source = located.message?.source;
      const rpcId = source && typeof source === "object" && source.kind === "user" && typeof source.rpcId === "string" ? source.rpcId : "";
      if (rpcId) {
        try {
          (this.ctx as Record<string, any>).get?.("fileUploads")?.retirePrompt?.(agent, rpcId);
        } catch {
          // retirePrompt is best-effort cleanup (a leak, never a behavior bug)
        }
      }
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
  private async handleQueueSendNow(client: WorkClient, msg: Extract<WorkClientMessage, { type: "queue_send_now" }>): Promise<void> {
    if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
    if (client.sessionId !== msg.sessionId) return this.ack(client, msg.reqId, false, "未订阅该会话");
    const itemId = typeof msg.itemId === "string" ? msg.itemId : "";
    if (!itemId) return this.ack(client, msg.reqId, false, "缺少消息 id");
    const { agent, reason } = await this.resolveQueueAgent(msg.sessionId);
    if (!agent) return this.ack(client, msg.reqId, false, reason ?? "宿主暂不支持发送队列");
    const located = this.locateQueueMessage(agent, itemId);
    if (!located) return this.ack(client, msg.reqId, false, "该消息已不在队列中");
    if (located.target === "next-step") {
      // Steering input is consumed at the next step boundary already.
      return this.ack(client, msg.reqId, true, undefined, { alreadySending: true });
    }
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
        // Paused/aborted turn: put the message at the head of next-turn and
        // wake the driver past the abort (the desktop has no such API — this
        // is the host extension the phone's 继续 button leans on).
        agent.inbox.prepend("next-turn", located.message);
        placed = true;
        agent.wakeDriver(true);
      } else if (typeof agent.steer === "function") {
        // Fallback for hosts without the wake hook: steer re-sends + wakes.
        agent.steer(located.message);
        placed = true;
      } else {
        throw new Error("宿主不支持唤醒会话");
      }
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
  private async handleQueueResume(client: WorkClient, msg: Extract<WorkClientMessage, { type: "queue_resume" }>): Promise<void> {
    if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
    if (client.sessionId !== msg.sessionId) return this.ack(client, msg.reqId, false, "未订阅该会话");
    const { agent, reason } = await this.resolveQueueAgent(msg.sessionId);
    if (!agent) return this.ack(client, msg.reqId, false, reason ?? "宿主暂不支持发送队列");
    const nextTurn = Array.isArray(agent.inbox.nextTurn) ? agent.inbox.nextTurn : [];
    const first = nextTurn.find((m: any) => m && typeof m === "object");
    if (!first) {
      await this.pushQueueState(msg.sessionId);
      return this.ack(client, msg.reqId, true, undefined, { empty: true });
    }
    try {
      if (typeof agent.wakeDriver === "function") {
        agent.wakeDriver(true);
      } else {
        // Fallback: move the head message to next-step via steer (which wakes
        // the driver) — older runtimes without wakeDriver.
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

  private sendHello(client: WorkClient): void {
    let version = "0.0.0";
    try {
      version = this.version();
    } catch {}
    // Capability flags are authoritative for the code actually serving this
    // socket. package.json may have been bumped (or left unchanged) independently
    // of the files copied into a profile, so the App must not infer these from
    // the version string alone. Older hosts omit the field entirely.
    this.sendTo(client, {
      type: "work_hello",
      enabled: true,
      version,
      capabilities: {
        commandInputModes: true,
        coldCommandResume: true,
        commandIdempotency: true,
        // 1.2.5 / 1.3.8: 对话内容搜索（dsh 0.4.0 起正式启用）。
        // dsh 0.4.0 把旧 sessionController.search 换成了 `searchStream`
        // （独立 ctx.sessionSearch SQLite FTS5 索引，默认挂载并后台构建，桌面
        // 侧边栏搜索走同一索引）——能力位改回 true，App 端按字段/高亮/索引
        // 构建状态渲染。若目标 dsh 没挂索引（done.available:false）或没有
        // searchStream/search，host 回 unavailable=true，App 给降级提示；
        // 旧 host 缺这个能力位时 App 仍会静默只做本地筛选。
        sessionSearch: true,
        // 1.4.0: within-session search (`session_search.sessionId`) served
        // through dsh 0.4.0 ctx.sessionSearch.searchSession — hits carry
        // event seq/time so the App can jump to the matching round and drive
        // the search navigator. Old hosts omit it → App local-scan fallback.
        sessionSearchWithin: true,
        // 需求5: direct-child subagent directory (`subagents_req` + pushes).
        // Legacy hosts omit the flag and the phone hides the section.
        subagents: true,
        // 1.2.6: host-side pending queue (dsh Agent inbox mirror). The three
        // flags let the App gate the dock, the 继续 action, and attachment-
        // preserving edits independently of any version string.
        queue: true,
        queueResume: true,
        queueEditAttachments: true,
        // 1.3.8: global interaction_alert broadcasts (system notification on
        // any page/session) + the grace window (timedOut cards stay answerable).
        interactionAlerts: true,
        interactionGrace: true,
      },
    });
    // reconnect handshake: cards that were live when the phone dropped come
    // back immediately (the 5-min hold outlives the socket)
    this.replayPendingInteractions(client);
  }

  private sendTo(client: WorkClient, msg: WorkServerMessage): void {
    if (client.ws.readyState !== client.ws.OPEN) return;
    try {
      client.ws.send(JSON.stringify(msg));
    } catch {}
  }

  private ack(client: WorkClient, reqId: string, ok: boolean, reason?: string, data?: unknown): void {
    this.sendTo(client, { type: "work_ack", reqId, ok, ...(reason !== undefined ? { reason } : {}), ...(data !== undefined ? { data } : {}) });
  }

  private logOnceCache = new Set<string>();
  private logOnce(key: string): void {
    if (this.logOnceCache.has(key)) return;
    this.logOnceCache.add(key);
    if (this.logOnceCache.size > 20) this.logOnceCache.clear();
    this.log("warn", `work calibration: ${key}`);
  }

  // ── client request handling ─────────────────────────────────────────────────

  private onClientMessage(client: WorkClient, msg: WorkClientMessage | null): void {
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
        void this.pushSessionList().then(() => this.ack(client, msg.reqId, true));
        return;
      case "session_search":
        void this.handleSessionSearch(client, msg);
        return;
      case "session_subscribe":
        void this.handleSubscribe(client, msg);
        return;
      case "session_create":
        void this.handleSessionCreate(client, msg);
        return;
      case "session_fork":
        void this.handleSessionFork(client, msg);
        return;
      case "session_archive":
        void this.handleSessionArchive(client, msg);
        return;
      case "work_delete_workspace":
        void this.handleWorkDeleteWorkspace(client, msg);
        return;
      case "work_rename_workspace":
        void this.handleWorkRenameWorkspace(client, msg);
        return;
      case "work_rename_session":
        void this.handleWorkRenameSession(client, msg);
        return;
      case "history_page":
        void this.handleHistoryPage(client, msg);
        return;
      case "work_send":
        void this.handleSend(client, msg);
        return;
      case "work_cancel":
        void this.handleCancel(client, msg);
        return;
      // 1.2.6: pending queue pull + mutations (dsh Agent inbox)
      case "queue_req":
        void this.handleQueueReq(client, msg);
        return;
      case "queue_edit":
        void this.handleQueueEdit(client, msg);
        return;
      case "queue_remove":
        void this.handleQueueRemove(client, msg);
        return;
      case "queue_send_now":
        void this.handleQueueSendNow(client, msg);
        return;
      case "queue_resume":
        void this.handleQueueResume(client, msg);
        return;
      case "model_catalog_req":
        void this.handleModelCatalog(client, msg);
        return;
      case "work_select_model":
        void this.handleSelectModel(client, msg);
        return;
      // 需求2 permission card: read (catalog + current) and write (through the
      // SAME /permission command path the desktop uses — accepted commands
      // leave a log trace by design)
      case "permission_catalog_req":
        void this.handlePermissionCatalog(client, msg);
        return;
      // 1.2.1: context-card statistics pull (read-only projection read)
      case "session_stats_req":
        void this.handleSessionStats(client, msg);
        return;
      // 需求5: direct-child subagent directory pull (read-only)
      case "subagents_req":
        void this.handleSubagents(client, msg);
        return;
      // 1.2.3: Agent-preset read for the entry-sheet title (read-only)
      case "session_preset_req":
        void this.handleSessionPreset(client, msg);
        return;
      case "work_select_permission":
        void this.handleSelectPermission(client, msg);
        return;
      case "commands_list":
        void this.handleCommandsList(client, msg);
        return;
      case "mention_query":
        void this.handleMentionQuery(client, msg);
        return;
      case "file_list":
        void this.handleFileList(client, msg);
        return;
      case "file_search":
        void this.handleFileSearch(client, msg);
        return;
      case "file_read":
        void this.handleFileRead(client, msg);
        return;
      case "attachment_read":
        void this.handleAttachmentRead(client, msg);
        return;
      case "changes_summary":
        this.handleChangesSummary(client, msg);
        return;
      // 需求4: explicit pull for the interactive card list (App subscribing
      // after the desktop raised the request). Optional message — older Apps
      // never send it, so the default case stays a silent no-op for them.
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
        void this.handleDebugCall(client, msg.reqId, String(msg.service ?? ""), String(msg.method ?? ""), Array.isArray(msg.args) ? msg.args : []);
        return;
      default:
        return;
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
  private async handleSubscribe(client: WorkClient, msg: Extract<WorkClientMessage, { type: "session_subscribe" }>): Promise<void> {
    const requested = msg.sessionId || null;
    client.sessionId = requested;
    this.pushDeviceList();
    if (!requested) return this.ack(client, msg.reqId, true);
    // H4: a bogus id used to subscribe silently into the snapshot fallback's
    // empty session. Only reject when the host list is actually readable and
    // the id is absent from it (null = unknown → allow; archived sessions
    // still appear in the list, so a phone parked in an archived chat keeps
    // its snapshot on reconnect).
    const probe = await this.sessionProbe(requested);
    if (probe.exists === false) {
      // only reset when THIS subscribe still owns client.sessionId: a second
      // subscribe raced the 3s existence probe and re-pointed the client at
      // another session — clobbering it here would silently detach that newer
      // subscription's event stream (R6-01)
      if (client.sessionId === requested) {
        client.sessionId = null;
        this.pushDeviceList();
      }
      return this.ack(client, msg.reqId, false, "会话不存在（可能已被删除）");
    }
    this.ack(client, msg.reqId, true);
    // 1.2.6: hand over the pending queue right after the ack — an EMPTY queue
    // is a deliberate clear too (the dock must not keep stale rows from a
    // previous subscription). Cold reads can take a few hundred ms, so this
    // never delays the snapshot below.
    void this.pushQueueState(requested);
    // 1.2.3: tell the App which Agent preset this session runs, so the entry
    // sheet title can read「会话设置（PTC 模式）」. Projection read (no agent
    // activation); a failure just leaves the App's own hint in place.
    void this.pushSessionPreset(client, requested);
    const sinceSeq = typeof msg.sinceSeq === "number" && Number.isFinite(msg.sinceSeq) && msg.sinceSeq > 0 ? msg.sinceSeq : undefined;
    // 需求6: fire the "host is reading" signal BEFORE the snapshot read —
    // readSession can take seconds on big journals and the App would sit on a
    // generic spinner. reqId echoes the subscribe's so the App can correlate
    // begin + snapshot frames with its own request.
    this.sendTo(client, { type: "session_snapshot_begin", sessionId: requested, reqId: msg.reqId });
    if (probe.blank) {
      // 空白会话(`session_create` 后从未 turn/start):dsh 要到首个 turn/start
      // 才给会话落盘,在此之前 readSession 没有 journal 可读——实测会挂到调用方
      // 60s 超时才降级,手机端先被 10s 停滞看门狗报「加载超时」。blank 必然
      // 没有 durable 事件 → 直接回空快照 done,新建后进入空白会话立刻可用。
      // 竞态说明:若电脑端恰好刚发首条消息,本次空快照会漏掉开头几帧,随后的
      // live 推送 + turn 结束的尾部刷新会补齐(与旧 host 的空白快照同语义)。
      this.sendSnapshot(client, requested, [], 0, false, undefined, {
        reqId: msg.reqId,
        kind: "full",
        headSeq: 0,
      });
    } else {
      await this.pushSnapshot(client, requested, sinceSeq, msg.reqId);
    }
    this.replayPendingInteractions(client);
    // 需求4: deal the approval_state hand IMMEDIATELY — the APPROVAL_POLL_MS
    // (5s) tick used to leave a window where live/lapsed cards existed but the
    // phone's state bar stayed empty until the next poll beat. pollPendingInput
    // then re-derives the mirror from state() asynchronously (fire-and-forget;
    // its own changed-detection decides whether a second broadcast fires).
    this.sendTo(client, this.buildApprovalState(requested));
    void this.pollPendingInput();
  }

  /**
   * 需求4: replay the interactive cards for the requested session and hand
   * back an approval_state snapshot plus the card count. Requires an ACTIVE
   * subscription to that session on THIS connection — mirrors the push
   * routing doctrine (frames only flow to subscribers), so a card list can
   * never leak to a connection mirroring a different session.
   */
  private handlePendingInteractionsReq(client: WorkClient, msg: Extract<WorkClientMessage, { type: "pending_interactions_req" }>): void {
    if (client.sessionId !== msg.sessionId) {
      return this.ack(client, msg.reqId, false, "未订阅该会话");
    }
    this.replayPendingInteractions(client);
    this.sendTo(client, this.buildApprovalState(msg.sessionId));
    return this.ack(client, msg.reqId, true, undefined, { count: this.interactionCount(msg.sessionId) });
  }

  /** Live (incl. grace-window) + parked read-only interactive card count. */
  private interactionCount(sessionId: string): number {
    let n = 0;
    for (const e of this.pendingInteractions.values()) {
      if (e.sessionId === sessionId) n++;
    }
    for (const e of this.expiredInteractions.values()) {
      if (e.sessionId === sessionId) n++;
    }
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
  private async sessionProbe(sessionId: string): Promise<{ exists: boolean | null; blank: boolean }> {
    const sc = await this.awaitController(3_000);
    if (!sc || typeof sc.list !== "function") return { exists: null, blank: false };
    try {
      const items = this.extractItems(await sc.list());
      if (items.length === 0) return { exists: null, blank: false };
      // same visibility as the list broadcast: subagent rows are hidden from
      // the phone, so they are not subscribable targets either
      const hit = items.find((it: any) => it?.origin !== "subagent" && String(it?.sessionId ?? it?.id ?? "") === sessionId);
      if (!hit) return { exists: false, blank: false };
      return { exists: true, blank: hit?.blank === true };
    } catch {
      return { exists: null, blank: false };
    }
  }

  // ── mock mode (LENS_MOCK_WORK=1, dev.js only) ─────────────────────────────

  private mockSessions: WorkSessionSummary[] = [
    { sessionId: "mock-session-1", title: "修复登录页的空指针崩溃", updatedAt: Date.now() - 60_000, running: false, blank: false, cwd: "C:\\demo\\lens-app", preset: "standard" },
    { sessionId: "mock-session-2", title: "重构 WebSocket 重连逻辑", updatedAt: Date.now() - 3_600_000, running: false, blank: false, cwd: "C:\\demo\\lens-app", preset: "ptc" },
    { sessionId: "mock-session-3", title: "调研竞品的会话镜像方案", updatedAt: Date.now() - 7_200_000, running: false, blank: false, cwd: "C:\\demo\\research", preset: "minimal" },
  ];
  // Contract A1 mock rows: "lens-app" overlaps the mock sessions' cwd (2-member
  // group), "empty-ws" is a zero-member group, and mock-session-3's cwd
  // (C:\demo\research) belongs to NO workspace — all three grouping shapes the
  // phone must render. mock is the A1 App-side's only non-device verification
  // path, hence rows instead of an empty array (OP-2 ledgered, reversible).
  private mockWorkspaces: WorkWorkspaceRow[] = [
    { workspaceId: "mock-ws-lens-app", path: "C:\\demo\\lens-app", title: "lens-app" },
    { workspaceId: "mock-ws-empty", path: "C:\\demo\\empty-ws", title: "empty-ws" },
  ];
  private mockStreams = new Map<string, NodeJS.Timeout>();
  /** 1.2.6 mock parity: per-session pending sends (`inbox.nextTurn` stand-in). */
  private mockQueues = new Map<string, WorkQueueItem[]>();
  private mockQueueSeq = 0;

  // ── mock pending queue (LENS_MOCK_WORK=1 only) ─────────────────────────────

  private pushMockQueueState(sessionId: string, client?: WorkClient): void {
    const items = this.mockQueues.get(sessionId) ?? [];
    const running = this.mockStreams.has(sessionId);
    const revision = (this.queueRevisions.get(sessionId) ?? 0) + 1;
    this.queueRevisions.set(sessionId, revision);
    const frame: WorkServerMessage = {
      type: "queue_state",
      sessionId,
      items: items.map((item) => ({ ...item, images: [...item.images], files: [...item.files] })),
      paused: items.some((i) => i.placement === "queued") && !running,
      running,
      revision,
    };
    if (client) this.sendTo(client, frame);
    else this.forward(sessionId, frame);
  }

  /** Build the mock queue row (and its durable-ref echo) from one work_send. */
  private mockQueueItemFromSend(msg: Extract<WorkClientMessage, { type: "work_send" }>): WorkQueueItem {
    const text = typeof msg.text === "string" ? msg.text : "";
    const images: WorkQueueImage[] = [];
    for (const img of Array.isArray((msg as any).images) ? (msg as any).images : []) {
      if (!img || typeof img.data !== "string") continue;
      const id = "mock-img-" + Buffer.from(img.data.slice(0, 24)).toString("hex").slice(0, 16);
      images.push({ attachmentId: id, mediaType: img.mediaType ?? "image/jpeg", bytes: 0, width: 0, height: 0, ...(img.name ? { name: img.name } : {}) });
    }
    const files: WorkQueueFile[] = [];
    for (const f of Array.isArray((msg as any).files) ? (msg as any).files : []) {
      if (!f || typeof f.name !== "string") continue;
      const id = "mock-file-" + Buffer.from(String(f.data ?? "").slice(0, 24)).toString("hex").slice(0, 16);
      files.push({ attachmentId: id, name: f.name, bytes: 0 });
    }
    this.mockQueueSeq += 1;
    return {
      id: `mock-q-${this.mockQueueSeq}`,
      placement: "queued",
      text,
      preview: queuePreview(text, images.length, files.length),
      images,
      files,
      ...(msg.requestId ? { requestId: String(msg.requestId) } : {}),
      editable: true,
    };
  }

  /**
   * Echo one queued mock message and stream its fabricated reply. On stream
   * end the next queued item starts automatically (the real driver's next turn
   * boundary), so the dev receiver exercises the whole queue lifecycle.
   */
  private startMockSend(sessionId: string, item: WorkQueueItem): void {
    const content: Array<Record<string, unknown>> = [];
    if (item.text) content.push({ type: "text", text: item.text });
    for (const img of item.images) {
      content.push({ type: "image", attachment: { attachmentId: img.attachmentId, mediaType: img.mediaType ?? "image/jpeg", bytes: img.bytes ?? 0, width: img.width ?? 0, height: img.height ?? 0, ...(img.name ? { name: img.name } : {}) } });
    }
    for (const f of item.files) {
      content.push({ type: "file", attachment: { attachmentId: f.attachmentId, name: f.name, bytes: f.bytes ?? 0 } });
    }
    this.forward(sessionId, {
      type: "session_event",
      sessionId,
      event: { type: "user/message", seq: -1, time: Date.now(), data: { message: { role: "user", content, source: { kind: "user", ...(item.requestId ? { rpcId: item.requestId } : {}) } } } },
    });
    this.forward(sessionId, { type: "session_state", sessionId, running: true });
    this.forward(sessionId, { type: "stream_frame", sessionId, frame: { type: "start", attemptId: "mock", revision: 1, turn: 2, step: 1 } });
    const reply = `收到「${item.text.slice(0, 40)}」。这是 mock 模式的流式回复,用来验证手机端的流式渲染、光标动画与折叠交互。包含 \`code span\` 与多行文本。`;
    // L12: a previous stream must never keep running behind this one.
    const prevStream = this.mockStreams.get(sessionId);
    if (prevStream) clearInterval(prevStream);
    let i = 0;
    const timer = setInterval(() => {
      if (i >= reply.length) {
        clearInterval(timer);
        this.mockStreams.delete(sessionId);
        this.forward(sessionId, { type: "stream_frame", sessionId, frame: { type: "end", attemptId: "mock", revision: 1, index: reply.length, outcome: { kind: "committed", eventType: "assistant/message", seq: 99 } } });
        this.forward(sessionId, {
          type: "session_event",
          sessionId,
          event: { type: "assistant/message", seq: 99, time: Date.now(), data: { turn: 2, step: 1, message: { role: "assistant", content: [{ type: "text", text: reply }] }, usage: { inputTokens: 2100, outputTokens: reply.length } } },
        });
        this.forward(sessionId, { type: "session_state", sessionId, running: false, status: "completed" });
        // 1.2.6: drain the queue like the real driver's next turn boundary.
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
      this.forward(sessionId, { type: "stream_frame", sessionId, frame: { type: "chunk", attemptId: "mock", revision: 1, index: i, time: Date.now(), chunk: { type: "text-delta", text: piece } } });
    }, 90);
    this.mockStreams.set(sessionId, timer);
    this.pushMockQueueState(sessionId);
  }

  private onMockMessage(client: WorkClient, msg: WorkClientMessage): void {
    switch (msg.type) {
      case "ping":
        this.sendTo(client, { type: "pong" });
        return;
      case "session_list_req":
        this.broadcast({ type: "session_list", sessions: this.mockSessions, workspaces: this.mockWorkspaces, archivedSessionIds: [] });
        this.ack(client, msg.reqId, true);
        return;
      case "session_search": {
        // mock parity: deterministic content hits so the App's 内容匹配
        // section, field labels, highlight spans, paging and empty/unavailable
        // states are all exercisable without a real dsh host.
        const rawQuery = String(msg.query ?? "").trim();
        const q = rawQuery.toLowerCase();
        // 1.4.0 mock parity: within-session search (sessionId) — hits mirror
        // the seeded mock conversation's real event seqs so the search
        // navigator can resolve and jump to a round offline.
        if (typeof msg.sessionId === "string" && msg.sessionId) {
          const sid = msg.sessionId;
          const now = Date.now();
          const pool: Array<{
            seq: number;
            time: number;
            field: "prompt" | "response" | "thinking" | "tool-call" | "tool-result";
            text: string;
          }> = [
            { seq: 3, time: now - 118_000, field: "prompt", text: "登录页在空表单提交时会崩溃,帮我修一下" },
            { seq: 5, time: now - 116_000, field: "tool-call", text: '{"path":"lib/login.dart"}' },
            { seq: 6, time: now - 115_000, field: "tool-result", text: "class LoginPage extends StatefulWidget {...}" },
            { seq: 7, time: now - 114_000, field: "tool-call", text: '{"path":"lib/login.dart","old":"form.validate()","new":"form?.validate()"}' },
            { seq: 8, time: now - 113_000, field: "tool-result", text: "old string not found" },
            { seq: 10, time: now - 90_000, field: "response", text: "已修复:空表单时 `form` 为 null 导致崩溃。我把 `form.validate()` 改成了空安全的 `form?.validate()`,并在提交前加了空值检查。现在空表单提交会显示提示而不是崩溃。" },
          ];
          const items: WorkSessionSearchHit[] = [];
          if (q) {
            for (const p of pool) {
              const at = p.text.toLowerCase().indexOf(q);
              if (at < 0) continue;
              items.push({
                sessionId: sid,
                snippet: p.text,
                field: p.field,
                seq: p.seq,
                time: p.time,
                highlights: [{ start: at, end: at + rawQuery.length }],
              });
            }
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
            within: true,
          });
          return;
        }
        const seen = new Set(
          Array.isArray(msg.seen)
            ? msg.seen.filter((x): x is string => typeof x === "string")
            : [],
        );
        const all: WorkSessionSearchHit[] = [];
        if (q) {
          for (const s of this.mockSessions) {
            if (seen.has(s.sessionId)) continue;
            const title = s.title ?? s.sessionId;
            const titleHit = title.toLowerCase().includes(q);
            if (!titleHit && q.length < 1) continue;
            const snippet = `…这里是 ${title} 的对话内容,命中「${rawQuery}」的上下文片段…`;
            const hitAt = snippet.toLowerCase().indexOf(q);
            all.push({
              sessionId: s.sessionId,
              ...(s.title ? { title: s.title } : {}),
              ...(s.cwd ? { cwd: s.cwd } : {}),
              snippet,
              field: titleHit ? "title" : "response",
              ...(hitAt >= 0
                ? { highlights: [{ start: hitAt, end: hitAt + rawQuery.length }] }
                : {}),
            });
          }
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
          ...(msg.expanded === true ? { expanded: true as const } : {}),
          ...(msg.continuation === true ? { continuation: true as const } : {}),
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
        this.mockSessions = [
          { sessionId: sid, title: "(新会话)", updatedAt: Date.now(), running: false, blank: true, cwd, preset },
          ...this.mockSessions,
        ];
        this.broadcast({ type: "session_list", sessions: this.mockSessions, workspaces: this.mockWorkspaces, archivedSessionIds: [] });
        this.ack(client, msg.reqId, true, undefined, { sessionId: sid, preset });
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
        // H14 mock parity: loop to a free slot instead of blind "+1" (two
        // forks of the same source used to produce identical child titles)
        const taken = new Set(this.mockSessions.map((r) => r.title).filter((t): t is string => !!t));
        const nextTitle = this.nextForkTitle(base, taken);
        this.mockSessions = [{ sessionId: childId, title: nextTitle, updatedAt: Date.now(), running: false, blank: false, cwd: srcRow.cwd }, ...this.mockSessions];
        this.broadcast({ type: "session_list", sessions: this.mockSessions, workspaces: this.mockWorkspaces, archivedSessionIds: [] });
        this.ack(client, msg.reqId, true, undefined, { sessionId: childId });
        return;
      }
      case "session_archive": {
        const before = this.mockSessions.length;
        this.mockSessions = this.mockSessions.filter((r) => r.sessionId !== msg.sessionId);
        this.broadcast({ type: "session_list", sessions: this.mockSessions, workspaces: this.mockWorkspaces, archivedSessionIds: [] });
        this.ack(client, msg.reqId, this.mockSessions.length < before || msg.unarchive === true, undefined, { archivedSessionIds: [] });
        return;
      }
      case "work_delete_workspace": {
        // mock parity: drop the registry row, re-broadcast, ack; unknown id →
        // explicit failure so the phone's confirm dialog gets a real verdict
        const before = this.mockWorkspaces.length;
        this.mockWorkspaces = this.mockWorkspaces.filter((r) => r.workspaceId !== msg.workspaceId);
        if (this.mockWorkspaces.length === before) {
          this.ack(client, msg.reqId, false, "工作区不存在");
          return;
        }
        this.broadcast({ type: "session_list", sessions: this.mockSessions, workspaces: this.mockWorkspaces, archivedSessionIds: [] });
        this.ack(client, msg.reqId, true, undefined, { workspaceId: msg.workspaceId });
        return;
      }
      case "work_rename_workspace": {
        // mock parity: same validation as the real handler (trim, non-blank,
        // exact-unique). Keeps dev.js smoke able to exercise the dialog.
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
        this.mockWorkspaces = this.mockWorkspaces.map((r) =>
          r.workspaceId === msg.workspaceId ? { ...r, title } : r,
        );
        this.broadcast({ type: "session_list", sessions: this.mockSessions, workspaces: this.mockWorkspaces, archivedSessionIds: [] });
        this.ack(client, msg.reqId, true, undefined, { workspaceId: msg.workspaceId, title });
        return;
      }
      case "work_rename_session": {
        // mock parity: same validation as the real handler (trim, non-blank,
        // no uniqueness rule). Lets dev.js smoke drive the session rename.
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
        this.mockSessions = this.mockSessions.map((r) =>
          r.sessionId === msg.sessionId ? { ...r, title } : r,
        );
        this.broadcast({ type: "session_list", sessions: this.mockSessions, workspaces: this.mockWorkspaces, archivedSessionIds: [] });
        this.ack(client, msg.reqId, true, undefined, { sessionId: msg.sessionId, title });
        return;
      }
      case "session_subscribe": {
        // keep the mock branch in lockstep with handleSubscribe: presence
        // push on subscribe/unsubscribe (P3 — dev.js smoke must see the
        // device card) + sinceSeq filtering + card replay (a no-op here, the
        // mock never races interactions, but the shape stays comparable).
        client.sessionId = msg.sessionId || null;
        this.pushDeviceList();
        this.ack(client, msg.reqId, true);
        const sid = msg.sessionId;
        if (!sid) return;
        // 1.2.6 mock parity: subscribe hands over the pending queue (empty is
        // deliberate) exactly like the live handleSubscribe push.
        this.pushMockQueueState(sid);
        // 1.2.3 mock parity: preset rides the subscribe, like the live
        // projection read in handleSubscribe.
        const mockPreset = this.mockSessions.find((r) => r.sessionId === sid)?.preset;
        if (mockPreset) this.sendTo(client, { type: "session_preset", sessionId: sid, preset: mockPreset });
        // 需求6: begin frame in lockstep with handleSubscribe (the dev.js
        // smoke exercises the App's "host is reading" copy flip against mock)
        this.sendTo(client, { type: "session_snapshot_begin", sessionId: sid, reqId: msg.reqId });
        const now = Date.now();
        const sinceSeq = typeof msg.sinceSeq === "number" && Number.isFinite(msg.sinceSeq) && msg.sinceSeq > 0 ? msg.sinceSeq : undefined;
        // 与 handleSubscribe 的 blank fast-path 对齐:mock 的 session_create 也
        // 产出 blank 行(App 列表按桌面语义隐藏它),刚新建、从未 turn/start 的
        // 空白会话没有事件,必须回空快照——否则 dev.js 烟雾里新建会话会看到
        // 种子对话。
        const blankMock = this.mockSessions.find((r) => r.sessionId === sid)?.blank === true;
        const mockHeadSeq = blankMock ? 0 : 12;
        const mockEvents = blankMock ? [] : [
          { type: "session/title", seq: 0, time: now - 120_000, data: { title: "修复登录页的空指针崩溃" } },
          { type: "user/message", seq: 3, time: now - 118_000, data: { content: [{ type: "text", text: "登录页在空表单提交时会崩溃,帮我修一下" }], source: { kind: "user", rpcId: "seed-rpc-1" }, role: "user", id: "seed-1" } },
          { type: "turn/start", seq: 4, time: now - 117_000, data: { turn: 1 } },
          { type: "tool/call", seq: 5, time: now - 116_000, data: { turn: 1, step: 1, callId: "c1", name: "read", arguments: JSON.stringify({ path: "lib/login.dart" }) } },
          { type: "tool/result", seq: 6, time: now - 115_000, data: { turn: 1, step: 1, message: { role: "tool", source: { kind: "tool", callId: "c1" }, toolCallId: "c1", content: [{ type: "text", text: "class LoginPage extends StatefulWidget {...}" }], isError: false } } },
          { type: "tool/call", seq: 7, time: now - 114_000, data: { turn: 1, step: 2, callId: "c2", name: "edit", arguments: JSON.stringify({ path: "lib/login.dart", old: "form.validate()", new: "form?.validate()" }) } },
          { type: "tool/result", seq: 8, time: now - 113_000, data: { turn: 1, step: 2, error: { name: "ToolError", code: "apply_failed" }, message: { role: "tool", source: { kind: "tool", callId: "c2" }, toolCallId: "c2", content: [{ type: "text", text: "old string not found" }], isError: true } } },
          { type: "assistant/message", seq: 10, time: now - 90_000, data: { turn: 1, step: 2, message: { role: "assistant", content: [{ type: "text", text: "已修复:空表单时 `form` 为 null 导致崩溃。我把 `form.validate()` 改成了空安全的 `form?.validate()`,并在提交前加了空值检查。现在空表单提交会显示提示而不是崩溃。" }] }, usage: { inputTokens: 1840, outputTokens: 96 } } },
          { type: "workspace/changes", seq: 11, time: now - 89_500, data: { turn: 1 } },
          { type: "turn/end", seq: 12, time: now - 89_000, data: { turn: 1, reason: { kind: "completed" } } },
        ];
        // 需求6: same kind/anchor/reset derivation as the real handleSubscribe
        // path (dev.js smoke exercises the delta seam against the mock seqs)
        const plan = this.snapshotPlan(sinceSeq, mockEvents);
        this.sendSnapshot(client, sid, mockEvents, mockHeadSeq, false, plan.reset ? undefined : sinceSeq, {
          reqId: msg.reqId,
          kind: plan.kind,
          headSeq: mockHeadSeq,
          sinceRequested: sinceSeq,
          ...(plan.anchor ? { anchor: plan.anchor } : {}),
          ...(plan.reset ? { reset: true } : {}),
        });
        this.sendTo(client, { type: "session_state", sessionId: sid, running: false, status: "completed" });
        this.replayPendingInteractions(client);
        // 需求4: keep the subscribe tail in lockstep with handleSubscribe (the
        // mock never races interactions, so this always carries empty pending —
        // deliberate "no card pending", same shape as production)
        this.sendTo(client, this.buildApprovalState(sid));
        return;
      }
      case "history_page":
        // mock: emit an empty tail snapshot so the phone's merge path runs
        this.sendTo(client, { type: "session_snapshot", sessionId: msg.sessionId, events: [], lastSeq: 99, hasMore: false });
        this.ack(client, msg.reqId, true);
        return;
      case "work_send": {
        const sid = msg.sessionId;
        // asPrompt (skill picked from the slash menu) skips the command branch:
        // the text is an ordinary prompt even though it starts with "/".
        if ((msg as any).asPrompt !== true && typeof msg.text === "string" && msg.text.trimStart().startsWith("/")) {
          // mock command: journal events + ack carrying the fabricated result
          const token = msg.text.trim().slice(1).split(/\s/, 1)[0] ?? "";
          const cid = "mock-cmd-" + Date.now();
          this.forward(sid, { type: "session_event", sessionId: sid, event: { type: "command/run", seq: -1, time: Date.now(), data: { commandId: cid, name: token, source: { kind: "user" } } } });
          this.ack(client, msg.reqId, true, undefined, { requestId: msg.requestId, command: { commandId: cid, kind: "success", text: "(mock) 命令已执行: /" + token } });
          this.forward(sid, { type: "session_event", sessionId: sid, event: { type: "command/done", seq: -1, time: Date.now(), data: { commandId: cid, kind: "success", text: "(mock) 命令已执行: /" + token } } });
          return;
        }
        this.ack(client, msg.reqId, true, undefined, { requestId: msg.requestId });
        // 1.2.6 mock parity: a send while a mock stream is running lands in the
        // pending queue (the real host's inbox.nextTurn) instead of hijacking
        // the stream; `startMockSend` drains it when the reply finishes.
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
          this.forward(msg.sessionId, { type: "stream_frame", sessionId: msg.sessionId, frame: { type: "end", attemptId: "mock", revision: 1, index: 0, outcome: { kind: "abandoned" } } });
          this.forward(msg.sessionId, { type: "session_state", sessionId: msg.sessionId, running: false, status: "interrupted" });
        }
        // 1.2.6 mock parity: cancel keeps the queue (paused) exactly like
        // sc.cancel({keepInbox:true}) on the real host.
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
        const item = queue[index] as WorkQueueItem;
        if (this.mockStreams.has(msg.sessionId)) {
          // running: raise it to the head (mock has no real steering)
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
          this.ack(client, msg.reqId, true, undefined, { empty: true });
          return;
        }
        if (this.mockStreams.has(msg.sessionId)) {
          this.pushMockQueueState(msg.sessionId);
          this.ack(client, msg.reqId, true);
          return;
        }
        const next = queue.shift() as WorkQueueItem;
        this.mockQueues.set(msg.sessionId, queue);
        this.startMockSend(msg.sessionId, next);
        this.ack(client, msg.reqId, true);
        return;
      }
      case "commands_list":
        this.ack(client, msg.reqId, true, undefined, {
          commands: [
            { name: "goal", description: "Set or review the session goal", aliases: ["goal", "目标"] },
            { name: "plan", description: "Enter plan mode", aliases: ["plan", "计划"] },
            { name: "feedback", description: "Send feedback about the harness", aliases: ["feedback", "反馈"] },
            { name: "compact", description: "Compact the session context", aliases: ["compact", "压缩"] },
            { name: "permission", description: "Switch permission presets", aliases: ["permission", "权限"] },
            { name: "export", description: "Export the session log", aliases: ["export", "导出"] },
          ],
          // mock parity with the real ack: skills ride alongside commands
          skills: [
            { kind: "skill", name: "english-phrase", description: "英语笔记本(仅用户可调用)", modelInvocable: false },
            { kind: "skill", name: "code-review", description: "Review the current diff for issues", modelInvocable: true },
          ],
        });
        return;
      case "mention_query": {
        const q = String(msg.query ?? "");
        this.ack(client, msg.reqId, true, undefined, {
          files: [
            { path: "lib/main.dart", kind: "file" },
            { path: "lib/core/api.dart", kind: "file" },
            { path: "packages", kind: "directory" },
            { path: "docs/protocol.md", kind: "file" },
          ].filter((f) => q === "" || f.path.includes(q)),
          sessions: [
            { label: "演示会话A", mention: "@[演示会话A](dsh-session:bW9jay1h)" },
            { label: "演示会话B", mention: "@[演示会话B](dsh-session:bW9jay1i)" },
          ].filter((s) => q === "" || s.label.includes(q)),
        });
        return;
      }
      case "model_catalog_req":
        this.ack(client, msg.reqId, true, undefined, {
          default: { provider: "deepseek-official", model: "deepseek-flash", reasoningEffort: "high" },
          routableProviders: ["deepseek-official", "zai-coding-cn"],
          groups: [
            {
              id: "deepseek-official",
              name: "DeepSeek",
              models: [
                { id: "deepseek-flash", name: "DeepSeek-V4.1-Flash", reasoning: { efforts: [{ id: "off", name: "Off" }, { id: "low", name: "Low" }, { id: "high", name: "High", description: "默认平衡" }, { id: "max", name: "Max" }], defaultEffort: "high" } },
                { id: "deepseek-v4-pro", name: "DeepSeek-V4-Pro", description: "更强代理编码与复杂推理", reasoning: { efforts: [{ id: "high", name: "High" }], defaultEffort: "high" } },
              ],
            },
            { id: "zai-coding-cn", name: "Zhipu", models: [{ id: "glm-5.3-flash", name: "GLM-5.3-Flash", reasoning: { efforts: [], defaultEffort: null } }] },
          ],
          failures: [],
        });
        return;
      case "work_select_model":
        this.ack(client, msg.reqId, true, undefined, { selected: { provider: msg.provider, model: msg.model, ...(msg.reasoningEffort ? { reasoningEffort: msg.reasoningEffort } : {}) } });
        return;
      // 需求2 mock parity: the four product tiers with the same value keys the
      // real preset catalog uses, so the App smoke-renders the exact card it
      // will see against a live host.
      case "permission_catalog_req":
        this.ack(client, msg.reqId, true, undefined, {
          options: [
            { value: "read-only", name: "仅可查看" },
            { value: "workspace-write", name: "工作区内修改" },
            { value: "danger-full-access", name: "完全权限" },
            { value: "auto", name: "自动审查" },
          ],
          current: "workspace-write",
          defaultPreset: "workspace-write",
          writable: true,
        });
        return;
      case "work_select_permission": {
        const mockAllowed = ["read-only", "workspace-write", "danger-full-access", "auto"];
        const mockName = String(msg.permission ?? "").trim();
        if (!mockAllowed.includes(mockName)) {
          this.ack(client, msg.reqId, false, `未知权限档位: ${mockName}`);
          return;
        }
        this.forward(msg.sessionId, { type: "permission_changed", sessionId: msg.sessionId, permission: mockName });
        this.ack(client, msg.reqId, true, undefined, { selected: mockName });
        return;
      }
      // 1.2.1 mock parity: the same three projection folds with numbers the
      // App's card formats to 22% context · 98% cache hit · 202 tok/s —
      // dev.js smoke renders exactly the live-host shape.
      case "session_stats_req":
        this.ack(client, msg.reqId, true, undefined, {
          contextWindow: 128000,
          pressureTokens: 26400,
          projectedTokens: 28160,
          uncachedInputTokens: 184,
          outputTokens: 4320,
          cacheReadTokens: 9800,
          cacheWriteTokens: 16,
          turns: 6,
          steps: 11,
          llmMs: 62000,
          toolMs: 18000,
          ttftMs: 3300,
          ttftSteps: 11,
          decodeMs: 17500,
          decodeTokens: 3535,
        });
        return;
      // 需求5 mock parity: one running + one finished child so the directory
      // card renders both states in the standalone smoke receiver.
      case "subagents_req":
        this.ack(client, msg.reqId, true, undefined, {
          subagents: [
            { id: "mock-sub-1", label: "调研登录页崩溃", mode: "continuable", running: true, activity: "running", hasChildren: false },
            { id: "mock-sub-2", label: "修复依赖版本", mode: "one-shot", running: false, activity: "inactive", hasChildren: false },
            { id: "mock-sub-3", label: "汇总改动", mode: "continuable", running: false, activity: "inactive", hasChildren: true },
          ],
          parentAvailable: true,
        });
        return;
      // 1.2.3 mock parity: session_create echoed a preset; the settings sheet
      // reads it back the same way as the live projection path.
      case "session_preset_req": {
        const row = this.mockSessions.find((r) => r.sessionId === msg.sessionId);
        this.ack(client, msg.reqId, row?.preset != null, row?.preset ? undefined : "未获取到会话模式", row?.preset ? { preset: row.preset } : undefined);
        return;
      }
      case "file_list": {
        const dir = msg.path === "." ? "" : `${msg.path}/`;
        this.ack(client, msg.reqId, true, undefined, {
          path: msg.path,
          entries: [
            { name: "lib", type: "directory" },
            { name: "assets", type: "directory" },
            { name: "README.md", type: "file", size: 2048 },
            { name: "main.dart", type: "file", size: 12340 },
          ].map((e) => ({ ...e, name: dir === "" ? e.name : e.name })),
        });
        return;
      }
      case "file_search": {
        // mock parity: the sheet's search bar and batch actions work against
        // the standalone receiver too
        const q = (msg.query ?? "").trim().toLowerCase();
        const mockRows = [
          { path: "lib", name: "lib", type: "directory" },
          { path: "assets", name: "assets", type: "directory" },
          { path: "README.md", name: "README.md", type: "file", size: 2048, mtimeMs: Date.now() },
          { path: "lib/login.dart", name: "login.dart", type: "file", size: 12340, mtimeMs: Date.now() },
          { path: "lib/main.dart", name: "main.dart", type: "file", size: 8832, mtimeMs: Date.now() },
          { path: "assets/logo.png", name: "logo.png", type: "file", size: 4096, mtimeMs: Date.now() },
        ];
        this.ack(client, msg.reqId, true, undefined, {
          path: msg.path ?? ".",
          entries: q
            ? mockRows.filter((e) => e.name.toLowerCase().includes(q))
            : mockRows.filter((e) => e.type === "file"),
          truncated: false,
          scanned: mockRows.length,
        });
        return;
      }
      case "file_read":
        this.ack(client, msg.reqId, true, undefined, {
          path: msg.path,
          offset: 0,
          bytesRead: 64,
          totalSize: 64,
          eof: true,
          dataBase64: Buffer.from(`# ${msg.path}\n\n这是 mock 模式的文件预览内容。\nLine 3\nLine 4\n`, "utf8").toString("base64"),
        });
        return;
      case "changes_summary":
        // mock: a one-file summary so the "edited N files" card shows counts
        this.ack(client, msg.reqId, true, undefined, {
          turn: 1,
          cwd: "C:\\demo\\lens-app",
          files: [{ path: "lib/login.dart", display: "lib/login.dart", added: 24, deleted: 3 }],
          total: 1,
          added: 24,
          deleted: 3,
        });
        return;
      case "attachment_read":
        // mock: one tiny PNG so the dev receiver can exercise the whole
        // "historical image renders for real" path without a live dsh.
        this.ack(client, msg.reqId, true, undefined, {
          attachment: msg.attachment,
          dataBase64: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
        });
        return;
      case "approval_answer":
      case "question_answer":
        this.ack(client, msg.reqId, true);
        this.forward(msg.sessionId, { type: "approval_resolved", sessionId: msg.sessionId, id: String((msg as any).id ?? ""), outcome: msg.type === "approval_answer" ? String((msg as any).outcome ?? "") : "answered" });
        return;
      case "pending_interactions_req": {
        // 需求4 mock parity: same subscription guard, then the (always empty
        // in mock — nothing races interactions here) replay + approval_state +
        // count ack, so the App's pull path is exercisable under LENS_MOCK_WORK
        if (client.sessionId !== msg.sessionId) {
          this.ack(client, msg.reqId, false, "未订阅该会话");
          return;
        }
        this.replayPendingInteractions(client);
        this.sendTo(client, this.buildApprovalState(msg.sessionId));
        this.ack(client, msg.reqId, true, undefined, { count: this.interactionCount(msg.sessionId) });
        return;
      }
      default:
        return;
    }
  }

  private requireController(): any {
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
  private async awaitController(timeoutMs = 5_000): Promise<any> {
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

  private extractItems(result: any): any[] {
    if (Array.isArray(result)) return result;
    if (result && typeof result === "object") {
      for (const key of ["items", "sessions", "list"]) {
        const v = (result as Record<string, any>)[key];
        if (Array.isArray(v)) return v;
      }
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
  private async handleSessionSearch(client: WorkClient, msg: Extract<WorkClientMessage, { type: "session_search" }>): Promise<void> {
    const query = String(msg.query ?? "").trim().replace(/\0/g, "").slice(0, 500);
    if (!query) {
      this.ack(client, msg.reqId, false, "搜索关键词不能为空");
      return;
    }
    const sendResult = (
      items: WorkSessionSearchHit[],
      hasMore: boolean,
      extra?: {
        unavailable?: true;
        error?: string;
        available?: boolean;
        complete?: boolean;
        indexState?: "indexing" | "settled" | "failed";
        expanded?: true;
        continuation?: true;
        sessionId?: string;
        within?: true;
      },
    ) => {
      this.sendTo(client, {
        type: "session_search_result",
        reqId: msg.reqId,
        query,
        items,
        hasMore,
        ...(extra?.unavailable ? { unavailable: true as const } : {}),
        ...(extra?.error ? { error: extra.error } : {}),
        ...(extra?.available === undefined ? {} : { available: extra.available }),
        ...(extra?.complete === undefined ? {} : { complete: extra.complete }),
        ...(extra?.indexState ? { indexState: extra.indexState } : {}),
        ...(extra?.expanded ? { expanded: true as const } : {}),
        ...(extra?.continuation ? { continuation: true as const } : {}),
        ...(extra?.sessionId ? { sessionId: extra.sessionId } : {}),
        ...(extra?.within ? { within: true as const } : {}),
      });
    };
    // 1.4.0: within-session search for the App's search navigator. dsh 0.4.0's
    // ctx.sessionSearch.searchSession returns matches carrying the real journal
    // event `seq` + `time` (the cross-session searchStream projection strips
    // them). Hits are sorted by (seq asc, field order) so prev/next walks the
    // conversation top-to-bottom; title hits are dropped (no scrollable row).
    const withinSessionId =
      typeof msg.sessionId === "string" ? msg.sessionId.trim().slice(0, 200) : "";
    if (withinSessionId) {
      client.searchAbort?.abort();
      const ac = new AbortController();
      client.searchAbort = ac;
      const timer = setTimeout(() => ac.abort(), 10_000);
      const unref = (timer as unknown as { unref?: () => void }).unref;
      if (typeof unref === "function") unref.call(timer);
      try {
        const ctx = this.ctx as Record<string, any>;
        const svc = typeof ctx.get === "function" ? ctx.get("sessionSearch") : undefined;
        if (!svc || typeof svc.searchSession !== "function") {
          sendResult([], false, { unavailable: true, sessionId: withinSessionId, within: true });
          return;
        }
        let caps: any;
        try {
          caps = typeof svc.capabilities === "function" ? svc.capabilities() : undefined;
        } catch {}
        if (caps && caps.enabled === false) {
          sendResult([], false, { unavailable: true, sessionId: withinSessionId, within: true });
          return;
        }
        const maxLimit =
          Number.isSafeInteger(caps?.maxLimit) && caps.maxLimit > 0 ? Math.min(100, caps.maxLimit) : 100;
        const res = await svc.searchSession(
          {
            sessionId: withinSessionId,
            query,
            // Exclude `title` — a title hit has no scrollable row to jump to.
            fields: ["prompt", "response", "thinking", "tool-call", "tool-result"],
            limit: maxLimit,
          },
          { signal: ac.signal },
        );
        if (client.searchAbort !== ac) return; // superseded while searching
        if (ac.signal.aborted) {
          sendResult([], false, { error: "搜索超时", sessionId: withinSessionId, within: true });
          return;
        }
        const FIELD_RANK: Record<string, number> = {
          prompt: 0,
          thinking: 1,
          response: 2,
          "tool-call": 3,
          "tool-result": 4,
        };
        const CONTENT_FIELDS = new Set(["prompt", "thinking", "response", "tool-call", "tool-result"]);
        const hits: WorkSessionSearchHit[] = [];
        const seenKeys = new Set<string>();
        for (const raw of Array.isArray(res?.items) ? res.items : []) {
          const field =
            typeof raw?.field === "string" && CONTENT_FIELDS.has(raw.field)
              ? (raw.field as WorkSessionSearchHit["field"])
              : undefined;
          const seq = Number(raw?.seq);
          const time = Number(raw?.time);
          if (!field || !Number.isSafeInteger(seq) || seq < 0) continue;
          const key = `${seq}|${field}`;
          if (seenKeys.has(key)) continue;
          seenKeys.add(key);
          const snippet = String(raw?.snippet ?? "");
          const highlights: NonNullable<WorkSessionSearchHit["highlights"]> = [];
          if (Array.isArray(raw?.highlights)) {
            for (const h of raw.highlights) {
              const start = Number(h?.start);
              const end = Number(h?.end);
              if (
                Number.isInteger(start) &&
                Number.isInteger(end) &&
                start >= 0 &&
                end > start &&
                end <= snippet.length
              ) {
                highlights.push({ start, end });
              }
            }
            highlights.sort((a, b) => a.start - b.start || a.end - b.end);
          }
          hits.push({
            sessionId: withinSessionId,
            ...(typeof res?.cwd === "string" && res.cwd ? { cwd: res.cwd } : {}),
            snippet,
            field,
            seq,
            ...(Number.isFinite(time) ? { time } : {}),
            ...(highlights.length ? { highlights } : {}),
          });
        }
        hits.sort(
          (a, b) =>
            (a.seq ?? 0) - (b.seq ?? 0) ||
            (FIELD_RANK[a.field ?? ""] ?? 9) - (FIELD_RANK[b.field ?? ""] ?? 9),
        );
        sendResult(hits, res?.hasMore === true, {
          available: true,
          complete: res?.complete === true,
          sessionId: withinSessionId,
          within: true,
        });
      } catch (error) {
        if (client.searchAbort !== ac) return; // superseded: stay silent
        const text = String(error);
        if (
          /session search is unavailable|session search is disabled|SESSION_SEARCH_DISABLED|does not mount/i.test(
            text,
          )
        ) {
          sendResult([], false, { unavailable: true, sessionId: withinSessionId, within: true });
        } else if (ac.signal.aborted) {
          sendResult([], false, { error: "搜索超时", sessionId: withinSessionId, within: true });
        } else {
          // e.g. SESSION_SEARCH_SESSION_NOT_FOUND (not indexed yet) — the App
          // treats any error as "fall back to local scan over loaded events".
          this.log("warn", `work session within-search failed: ${text.slice(0, 200)}`);
          sendResult([], false, {
            error: text.slice(0, 160),
            sessionId: withinSessionId,
            within: true,
          });
        }
      } finally {
        clearTimeout(timer);
        if (client.searchAbort === ac) client.searchAbort = undefined;
      }
      return;
    }
    const sc = await this.awaitController();
    const hasStream = !!sc && typeof sc.searchStream === "function";
    const hasLegacy = !!sc && typeof sc.search === "function";
    if (!sc || (!hasStream && !hasLegacy)) {
      sendResult([], false, { unavailable: true });
      return;
    }
    // a newer search supersedes this one (cancel the in-flight sweep)
    client.searchAbort?.abort();
    const ac = new AbortController();
    client.searchAbort = ac;
    const timer = setTimeout(() => ac.abort(), 10_000);
    const unref = (timer as unknown as { unref?: () => void }).unref;
    if (typeof unref === "function") unref.call(timer);
    try {
      let rawItems: any[] = [];
      let hasMore = false;
      let available: boolean | undefined;
      let complete: boolean | undefined;
      let indexState: "indexing" | "settled" | "failed" | undefined;

      if (hasStream) {
        const request: Record<string, unknown> = { query };
        if (msg.expanded === true) request.expanded = true;
        const seen = Array.isArray(msg.seen)
          ? msg.seen
              .filter((s): s is string => typeof s === "string" && s.length > 0)
              .slice(0, 100)
          : [];
        if (seen.length > 0) request.seen = seen;
        if (msg.continuation === true) request.continuation = true;
        let done: any = null;
        for await (const frame of sc.searchStream(request, ac.signal)) {
          if (client.searchAbort !== ac) return; // superseded while streaming
          if (frame?.type === "matches" && Array.isArray(frame.items)) {
            rawItems.push(...frame.items);
          } else if (frame?.type === "done") {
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
          // dsh 0.4.0: no usable ctx.sessionSearch (not mounted / disabled).
          sendResult([], false, { unavailable: true });
          return;
        }
        hasMore = done?.hasMore === true;
        available = done?.available === true;
        complete = done?.complete === true;
        const state = done?.progress?.state;
        if (state === "indexing" || state === "settled" || state === "failed") {
          indexState = state;
        }
      } else {
        // Legacy dsh 0.3.x: search(request, signal) — query MUST ride in the
        // request object ({query}); a bare string makes the Remote wrapper read
        // request.query === undefined and throw on .trim().
        const res = (await sc.search({ query }, ac.signal)) as any;
        rawItems = Array.isArray(res?.items) ? res.items : [];
        hasMore = res?.hasMore === true;
      }

      // title/cwd join: sc.list() is cold-cheap (headers + projection cache).
      // dsh 0.4.0 hits carry their own title but no cwd; legacy hits carry only
      // sessionId + snippet.
      const rows = new Map<string, { title?: string; cwd?: string }>();
      if (typeof sc.list === "function") {
        try {
          const listed = await sc.list();
          for (const it of this.extractItems(listed)) {
            const sid = String(it?.sessionId ?? it?.id ?? "");
            if (!sid) continue;
            const pTitle = it?.projections?.values?.title;
            const title = typeof pTitle === "string" && pTitle.trim() ? pTitle.trim() : undefined;
            const cwd = typeof it?.cwd === "string" && it.cwd ? it.cwd : undefined;
            rows.set(sid, { ...(title ? { title } : {}), ...(cwd ? { cwd } : {}) });
          }
        } catch {
          // a list failure only costs the title/cwd hints, never the hits
        }
      }
      if (client.searchAbort !== ac) return; // superseded while joining

      const FIELDS = new Set([
        "title",
        "prompt",
        "response",
        "thinking",
        "tool-call",
        "tool-result",
      ]);
      const items: WorkSessionSearchHit[] = [];
      for (const hit of rawItems) {
        const sid = String(hit?.sessionId ?? "");
        if (!sid) continue;
        const row = rows.get(sid);
        const hitTitle =
          typeof hit?.title === "string" && hit.title.trim() ? hit.title.trim() : undefined;
        const title = hitTitle ?? row?.title;
        const field =
          typeof hit?.field === "string" && FIELDS.has(hit.field)
            ? (hit.field as WorkSessionSearchHit["field"])
            : undefined;
        const snippet = String(hit?.snippet ?? "");
        const highlights: NonNullable<WorkSessionSearchHit["highlights"]> = [];
        if (Array.isArray(hit?.highlights)) {
          for (const h of hit.highlights) {
            const start = Number(h?.start);
            const end = Number(h?.end);
            if (
              Number.isInteger(start) &&
              Number.isInteger(end) &&
              start >= 0 &&
              end > start &&
              end <= snippet.length
            ) {
              highlights.push({ start, end });
            }
          }
          highlights.sort((a, b) => a.start - b.start || a.end - b.end);
        }
        items.push({
          sessionId: sid,
          ...(title ? { title } : {}),
          ...(row?.cwd ? { cwd: row.cwd } : {}),
          snippet,
          ...(field ? { field } : {}),
          ...(highlights.length ? { highlights } : {}),
        });
      }
      sendResult(items, hasMore, {
        ...(available === undefined ? {} : { available }),
        ...(complete === undefined ? {} : { complete }),
        ...(indexState ? { indexState } : {}),
        ...(msg.expanded === true ? { expanded: true as const } : {}),
        ...(msg.continuation === true ? { continuation: true as const } : {}),
      });
    } catch (error) {
      if (client.searchAbort !== ac) return; // superseded: stay silent
      const text = String(error);
      if (
        /session search is unavailable|session search is disabled|SESSION_SEARCH_DISABLED|does not mount/i.test(
          text,
        )
      ) {
        // deployment does not mount/enable dsh's session-search provider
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
      if (client.searchAbort === ac) client.searchAbort = undefined;
    }
  }

  private async pushSessionList(): Promise<void> {
    if (!this.enabled() || this.clients.size === 0) return;
    const sc = await this.awaitController();
    if (!sc || typeof sc.list !== "function") {
      this.logOnce("sessionController.list unavailable");
      return;
    }
    try {
      const result = await sc.list();
      const archived = await this.archivedSessionIds();
      const sessions: WorkSessionSummary[] = this.extractItems(result)
        .filter((it: any) => it?.origin !== "subagent") // desktop hides these too
        .map((it: any) => {
          const sid = String(it?.sessionId ?? it?.id ?? "");
          if (!sid) return null;
          const cwd = typeof it?.cwd === "string" && it.cwd ? it.cwd : undefined;
          if (cwd) this.cwdCache.set(sid, cwd);
          // list items carry projection hints: values.title is the host's own
          // title projection (session/title events) — always preferred over a
          // raw prompt snippet
          const pTitle = it?.projections?.values?.title;
          const title = typeof pTitle === "string" && pTitle.trim() ? pTitle.trim() : undefined;
          // defensive hint only: dsh's agentPreset projection does not declare
          // wire.summary, so most list rows omit it; the authoritative read is
          // create-ack + subscribe-time projections (1.2.3).
          const pPreset = it?.projections?.values?.agentPreset;
          const preset = typeof pPreset === "string" && pPreset ? pPreset : undefined;
          return {
            sessionId: sid,
            ...(title !== undefined ? { title } : {}),
            ...(preset !== undefined ? { preset } : {}),
            ...(it?.updatedAt !== undefined ? { updatedAt: Number(it.updatedAt) || 0 } : {}),
            ...(it?.running !== undefined ? { running: !!it.running } : {}),
            ...(it?.blank !== undefined ? { blank: !!it.blank } : {}),
            ...(cwd !== undefined ? { cwd } : {}),
          } as WorkSessionSummary;
        })
        .filter((s: WorkSessionSummary | null): s is WorkSessionSummary => !!s)
        .filter((s: WorkSessionSummary) => !archived?.has(s.sessionId)); // desktop hides archived rows too
      await this.enrichSessionMeta(sessions);
      const wsInfo = await this.workspaceRows();
      const wsRows = wsInfo?.rows ?? null;
      // dsh 0.4.0+: workspaces account sessions by id (multi-folder aware) —
      // ride that membership onto each row so the phone groups by identity
      // first and falls back to the cwd match only for older hosts.
      if (wsInfo && wsInfo.bySession.size > 0) {
        for (const s of sessions) {
          const wid = wsInfo.bySession.get(s.sessionId);
          if (wid) s.workspaceId = wid;
        }
      }
      // 需求6: expose the archived set so the phone reconciles its archive
      // banners without per-id probing. absent = probe failed (null here) —
      // the phone then has no archive knowledge, same as a legacy host.
      this.broadcast({
        type: "session_list",
        sessions,
        ...(wsRows ? { workspaces: wsRows } : {}),
        ...(archived ? { archivedSessionIds: Array.from(archived).sort() } : {}),
      });
    } catch (error) {
      this.log("warn", `work: session list failed: ${String(error)}`);
    }
  }

  private workspaceRowsProbeLogged = false;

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
  private async workspaceRows(): Promise<{ rows: WorkWorkspaceRow[]; bySession: Map<string, string> } | null> {
    for (const svc of this.workspaceServiceCandidates()) {
      try {
        if (typeof svc.list !== "function") continue;
        const rows = (await svc.list(AbortSignal.timeout(5_000))) as any;
        if (!Array.isArray(rows)) continue;
        // 跨代适配（≤0.3 `path` / 0.4+ `defaultEnvironmentId` → environments）：
        // 纯函数在 workspace-rows.ts，表驱动单测见 test/workspace-rows.test.mjs。
        const { rows: out, bySession, skipped } = workspaceRowsFromList(rows, svc?.environments);
        if (rows.length > 0 && out.length === 0 && skipped > 0) {
          this.logOnce("work: workspace rows carried no usable path (unrecognized workspace shape) — phone falls back to ungrouped");
        }
        return { rows: out, bySession };
      } catch {
        // try the next candidate
      }
    }
    if (!this.workspaceRowsProbeLogged) {
      this.workspaceRowsProbeLogged = true;
      this.log("info", "work: workspace rows unavailable — session_list omits workspaces (calibrate workspace service name from this log)");
    }
    return null;
  }

  private archivedProbeLogged = false;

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
  private workspaceServiceCandidates(): any[] {
    const ctx = this.ctx as Record<string, any>;
    const found: any[] = [];
    for (const name of ["workspaceController", "workspaceRegistry", "workspace", "apiWorkspaceController", "workspaces"]) {
      try {
        const svc = typeof ctx.get === "function" ? ctx.get(name) : undefined;
        if (svc && typeof svc === "object") found.push(svc);
      } catch {
        // candidate unavailable on this host — try the next
      }
    }
    return found;
  }

  private async archivedSessionIds(): Promise<Set<string> | null> {
    for (const svc of this.workspaceServiceCandidates()) {
      try {
        for (const m of ["getState", "domainState", "state"]) {
          if (typeof svc[m] !== "function") continue;
          let st: any;
          try {
            st = await svc[m]();
          } catch {
            // host service methods may require an AbortSignal second param
            st = await svc[m](AbortSignal.timeout(8_000));
          }
          const ids = st?.archivedSessionIds ?? st?.state?.archivedSessionIds;
          if (Array.isArray(ids)) return new Set(ids.map(String));
        }
        if (Array.isArray(svc.archivedSessionIds)) return new Set(svc.archivedSessionIds.map(String));
      } catch {
        // try the next candidate
      }
    }
    if (!this.archivedProbeLogged) {
      this.archivedProbeLogged = true;
      this.log("info", "work: archived-session set unavailable — archived sessions will list (calibrate workspace service name from this log)");
    }
    return null;
  }

  private scheduleSessionListRefresh(): void {
    if (this.sessionListTimer || !this.enabled()) return;
    this.sessionListTimer = setTimeout(() => {
      this.sessionListTimer = null;
      void this.pushSessionList();
    }, SESSION_LIST_DEBOUNCE_MS);
  }

  /**
   * Read a session's event history. Signature verified against the host's
   * typert schema (0.2.2-rc.1): events(args, signal) → {cursor, records:
   * [{type:'event', event: SessionWireEvent}], hasMore}.
   */
  private async readHistory(sessionId: string, beforeSeq: number | undefined, maxMessages: number): Promise<{ events: any[]; hasMore: boolean } | { error: string }> {
    const sc = await this.awaitController();
    if (!sc || typeof sc.events !== "function") return { error: "sessionController.events unavailable on this host" };
    try {
      const r = await sc.events(
        { address: { kind: "session", sessionId }, ...(beforeSeq !== undefined ? { beforeSeq } : {}), maxMessages },
        AbortSignal.timeout(30_000),
      );
      const rec = (r ?? {}) as Record<string, any>;
      const rows = Array.isArray(rec.records) ? rec.records : [];
      return { events: prepareOutgoingEvents(rows.map((x: any) => x?.event ?? x)), hasMore: !!rec.hasMore };
    } catch (error) {
      return { error: String(error) };
    }
  }

  private async pushSnapshot(client: WorkClient, sessionId: string, sinceSeq?: number, reqId?: string): Promise<void> {
    // full baseline via readSession: one call returns session metadata (cwd!)
    // plus the complete durable event list — simpler and cheaper than paging
    const sq = this.sessionQueryService();
    if (sq && typeof sq.readSession === "function") {
      try {
        // rc.5 起 SessionQueryEngine.readSession(sessionId) 只接受一个参数，
        // 宿主不再消费第二个 AbortSignal —— 60s 超时改由调用方 Promise.race 兜底。
        // 超时后宿主的读取仍在后台跑完，但这里已降级到分页路径，链路不被拖住。
        const reading: Promise<unknown> = Promise.resolve(sq.readSession(sessionId));
        // 超时分支先 settle 时，读取本身稍后的 reject 不应冒成 unhandledRejection。
        reading.catch(() => {});
        const full = (await Promise.race([
          reading,
          new Promise<never>((_, reject) => {
            const timer = setTimeout(() => reject(new Error("readSession timed out after 60000ms")), 60_000);
            const unref = (timer as unknown as { unref?: () => void }).unref;
            if (typeof unref === "function") unref.call(timer);
          }),
        ])) as Record<string, any>;
        const meta = full?.session ?? {};
        if (typeof meta.cwd === "string" && meta.cwd) this.cwdCache.set(sessionId, meta.cwd);
        const rawEvents = Array.isArray(full?.events) ? full.events : [];
        // lastSeq reflects the session's true head regardless of sinceSeq
        // filtering (the baseline is "aligned up to here"); 需求6 exposes it
        // verbatim as headSeq — the phone reconciles its cache with >= (the
        // host may filter head-slot events out of the DELIVERED events).
        const lastSeq = rawEvents.length > 0 ? Number(rawEvents[rawEvents.length - 1]?.seq ?? 0) : 0;
        const plan = this.snapshotPlan(sinceSeq, rawEvents);
        // reset:true replays the FULL list — the sinceSeq cut must NOT be
        // re-applied on top of it (sinceRequested still rides in meta).
        this.sendSnapshot(client, sessionId, prepareOutgoingEvents(rawEvents), lastSeq, false, plan.reset ? undefined : sinceSeq, {
          reqId,
          kind: plan.kind,
          headSeq: lastSeq,
          sinceRequested: sinceSeq,
          ...(plan.anchor ? { anchor: plan.anchor } : {}),
          ...(plan.reset ? { reset: true } : {}),
        });
        return;
      } catch (error) {
        this.logOnce(`readSession failed: ${String(error).slice(0, 200)}`);
      }
    }
    // fallback: paged events without metadata
    const r = await this.readHistory(sessionId, undefined, 200);
    if ("error" in r) {
      this.logOnce(`history read failed: ${r.error.slice(0, 200)}`);
      this.sendSnapshot(client, sessionId, [], 0, false, sinceSeq, { reqId });
      return;
    }
    const lastSeq = r.events.length > 0 ? Number(r.events[r.events.length - 1]?.seq ?? 0) : 0;
    // degraded path: headSeq/approximations come from the FILTERED window
    // (readHistory already applied prepareOutgoingEvents + the 200-row page cap);
    // hasMore semantics stay with sendSnapshot — done is withheld while
    // hasMore so the phone keeps its "reading" state for follow-up pages.
    const plan = this.snapshotPlan(sinceSeq, r.events);
    this.sendSnapshot(client, sessionId, r.events, lastSeq, r.hasMore, plan.reset ? undefined : sinceSeq, {
      reqId,
      kind: plan.kind,
      headSeq: lastSeq,
      sinceRequested: sinceSeq,
      ...(plan.anchor ? { anchor: plan.anchor } : {}),
      ...(plan.reset ? { reset: true } : {}),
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
  private snapshotPlan(
    sinceSeq: number | undefined,
    events: any[],
  ): { kind: "full" | "delta"; anchor?: { seq: number; type: string; time: number }; reset?: true } {
    if (sinceSeq === undefined || !(sinceSeq > 0)) return { kind: "full" };
    const headSeq = events.length > 0 ? Number(events[events.length - 1]?.seq ?? 0) : 0;
    if (sinceSeq > headSeq) return { kind: "full", reset: true };
    if (sinceSeq === headSeq) return { kind: "delta" };
    const anchorEv = events.find((e) => Number(e?.seq ?? -1) === sinceSeq);
    if (!anchorEv) return { kind: "full", reset: true };
    const t = Number(anchorEv?.time ?? 0);
    return {
      kind: "delta",
      anchor: { seq: sinceSeq, type: String(anchorEv?.type ?? ""), time: Number.isFinite(t) ? t : 0 },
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
  private sendSnapshot(
    client: WorkClient,
    sessionId: string,
    events: any[],
    lastSeq: number,
    hasMore: boolean,
    sinceSeq?: number,
    meta?: {
      reqId?: string;
      kind?: "full" | "delta";
      headSeq?: number;
      sinceRequested?: number;
      anchor?: { seq: number; type: string; time: number };
      reset?: true;
    },
  ): void {
    if (client.sessionId !== sessionId) return;
    const filtered = sinceSeq !== undefined && sinceSeq > 0 ? events.filter((e) => Number(e?.seq ?? 0) > sinceSeq) : events;
    // 需求6: whole-baseline totals ride on EVERY frame (chunkIndex splits
    // below); bytesTotal is a JSON-length approximation matching the chunker.
    let bytesTotal = 0;
    for (const ev of filtered) {
      try {
        bytesTotal += JSON.stringify(ev).length;
      } catch {
        bytesTotal += 4096;
      }
    }
    const frames: any[][] = [];
    let current: any[] = [];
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
    if (frames.length > 1) {
      this.log("info", `work snapshot split into ${frames.length} frames (sid ${sessionId.slice(0, 8)})`);
    }
    const slices = frames.length > 0 ? frames : [[]];
    const chunkTotal = slices.length;
    slices.forEach((slice, i) => {
      // the phone may leave mid-stream even between chunks
      if (client.sessionId !== sessionId) return;
      // 需求6: done marks the LAST frame so the phone can stop its "reading"
      // state — withheld on the hasMore-degraded path (more pages may follow).
      const done = !hasMore && i === slices.length - 1;
      this.sendTo(client, {
        type: "session_snapshot",
        sessionId,
        events: slice,
        lastSeq,
        hasMore,
        ...(meta?.kind !== undefined ? { kind: meta.kind } : {}),
        ...(meta?.headSeq !== undefined ? { headSeq: meta.headSeq } : {}),
        ...(meta?.sinceRequested !== undefined ? { sinceRequested: meta.sinceRequested } : {}),
        ...(meta?.anchor ? { anchor: meta.anchor } : {}),
        ...(meta?.reset ? { reset: true } : {}),
        chunkIndex: i + 1,
        chunkTotal,
        ...(done ? { done: true } : {}),
        eventTotal: filtered.length,
        bytesTotal,
        ...(meta?.reqId !== undefined ? { reqId: meta.reqId } : {}),
      } satisfies WorkServerMessage);
    });
  }

  private sessionQueryService(): any {
    try {
      const ctx = this.ctx as Record<string, any>;
      return typeof ctx.get === "function" ? ctx.get("sessionQuery") : undefined;
    } catch {
      return undefined;
    }
  }

  private async handleHistoryPage(client: WorkClient, msg: Extract<WorkClientMessage, { type: "history_page" }>): Promise<void> {
    const r = await this.readHistory(msg.sessionId, msg.beforeSeq, Math.min(msg.maxMessages ?? 60, 300));
    if ("error" in r) {
      this.ack(client, msg.reqId, false, `历史读取失败: ${r.error.slice(0, 120)}`);
      return;
    }
    // H11 (lane-07 P4): a turn-tail refresh passes sinceSeq = the phone's
    // newest durable seq — of the window, only the NEW events ride back
    // instead of the whole 40-row JSON (the live stream already delivered
    // the rest this turn). Omitted (older clients) = full window.
    const sinceSeq = typeof msg.sinceSeq === "number" && Number.isFinite(msg.sinceSeq) && msg.sinceSeq > 0 ? msg.sinceSeq : undefined;
    const events = sinceSeq !== undefined ? r.events.filter((e) => Number(e?.seq ?? 0) > sinceSeq) : r.events;
    const lastSeq = events.length > 0 ? Number(events[events.length - 1]?.seq ?? 0) : 0;
    // H7 race guard: a stale page must not fold into a session the phone has
    // since switched to (same overlap semantics as sendSnapshot)
    if (client.sessionId !== msg.sessionId) return;
    // reuse the snapshot frame for paging — same payload, client merges by seq
    this.sendTo(client, { type: "session_snapshot", sessionId: msg.sessionId, events, lastSeq, hasMore: r.hasMore } satisfies WorkServerMessage);
    this.ack(client, msg.reqId, true);
  }

  private async handleSend(client: WorkClient, msg: Extract<WorkClientMessage, { type: "work_send" }>): Promise<void> {
    if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
    if ((await this.archivedSessionIds())?.has(msg.sessionId)) {
      // archived on the desktop while the phone was chatting — prompt() would
      // silently queue into a gated agent, so reject with the visible reason
      return this.ack(client, msg.reqId, false, "该会话已在电脑端归档，无法继续对话");
    }
    const text = typeof msg.text === "string" ? msg.text : "";
    const requestId = typeof msg.requestId === "string" && msg.requestId ? msg.requestId : randomUUID();
    const images = (Array.isArray((msg as any).images) ? (msg as any).images : []).filter(
      (i: any): i is { mediaType: string; data: string; name?: string } =>
        !!i && typeof i.mediaType === "string" && typeof i.data === "string" && i.data.length > 0,
    );
    // 1.2.0: arbitrary files. A file part is NOT admitted from inline bytes the
    // way an image is — `PromptContentPart` only accepts `{type:'file',
    // receiptId}` and the session-controller swaps the receipt for a durable
    // FileAttachmentRef (resolvePromptFileReceipts). So each file must first be
    // staged through the host's own fileUploads service.
    const files = (Array.isArray((msg as any).files) ? (msg as any).files : []).filter(
      (f: any): f is { data: string; name: string } =>
        !!f && typeof f.data === "string" && f.data.length > 0 && typeof f.name === "string",
    );
    if (!text.trim() && images.length === 0 && files.length === 0) return this.ack(client, msg.reqId, false, "消息为空");
    // Slash commands NEVER become model messages: like the desktop composer we
    // intercept the line and dispatch through the host's CommandRuntime (which
    // logs command/run|command/done into the session journal), and an unknown
    // name is an error rather than a degraded prompt — same semantics as dsh.
    // EXCEPT when the client explicitly marks the text as a prompt: the App
    // does that for SKILLS picked from the slash menu (they are prompt text,
    // injected by dsh-tool-skill on the next turn — see dsh-client-ui-skill).
    const trimmed = text.trimStart();
    const asPrompt = (msg as any).asPrompt === true;
    if (!asPrompt && trimmed.startsWith("/")) return this.handleSendCommand(client, msg, requestId, trimmed);
    return this.handleSendPrompt(client, msg, requestId, text, images, files);
  }

  /**
   * The prompt half of handleSend (text + images + staged files → prompt()).
   * Split out so the command path can fall back to it when a `/token` turns
   * out to be a SKILL rather than a command — both entry points must produce
   * byte-identical prompt behavior.
   */
  private async handleSendPrompt(
    client: WorkClient,
    msg: Extract<WorkClientMessage, { type: "work_send" }>,
    requestId: string,
    text: string,
    images: Array<{ mediaType: string; data: string; name?: string }>,
    files: Array<{ data: string; name: string }>,
  ): Promise<void> {
    const sc = await this.awaitController();
    if (!sc || typeof sc.prompt !== "function") return this.ack(client, msg.reqId, false, "宿主会话服务不可用");
    // 1.2.3: echo the split-group correlation id (opaque; the prompt path's
    // idempotency key stays requestId — the host dedupes prompts by it).
    const clientGroupId = clientGroupIdOf(msg);
    const ackData = (): Record<string, unknown> => ({
      requestId,
      ...(clientGroupId ? { clientGroupId } : {}),
    });
    // requestId doubles as the idempotency key: the host dedupes prompts by
    // it at the persistence layer, so a phone retry can never double-send.
    // Images ride as base64 `image` parts of the prompt content — the host's
    // admission stores them as durable attachments (and rejects when the
    // session's current model lacks the image input modality).
    const mode = msg.mode === "steer" ? "steer" : "queue";
    const content: Array<Record<string, unknown>> = [];
    if (text.trim()) content.push({ type: "text", text });
    for (const img of images) {
      content.push({ type: "image", mediaType: img.mediaType, data: img.data, ...(img.name ? { name: img.name } : {}) });
    }
    // Files: stage each one, then cite the receipt. Staging resolves the agent
    // itself (fileUploads.uploadStream -> resolveAgent), so a cold session that
    // the host refuses to activate fails here with a readable reason instead of
    // half-writing a prompt. A receipt is authority for ONE agent scope and is
    // retired when the matching user/message lands, so receipts are never kept.
    if (files.length > 0) {
      const ctx = this.ctx as Record<string, any>;
      let uploads: any;
      try {
        uploads = typeof ctx.get === "function" ? ctx.get("fileUploads") : undefined;
      } catch {}
      if (!uploads || typeof uploads.uploadStream !== "function") {
        return this.ack(client, msg.reqId, false, "宿主文件上传服务不可用，无法附带文件");
      }
      for (const f of files) {
        try {
          const bytes = Buffer.from(f.data, "base64");
          const staged = await uploads.uploadStream({
            sessionId: msg.sessionId,
            data: (async function* () { yield bytes; })(),
            name: f.name,
            signal: AbortSignal.timeout(60_000),
          });
          if (!staged || typeof staged.receiptId !== "string") throw new Error("no receipt");
          content.push({ type: "file", receiptId: staged.receiptId });
        } catch (error) {
          const reason = String(error).slice(0, 160);
          this.log("warn", `work send file staged failed: ${reason}`);
          return this.ack(client, msg.reqId, false, `文件「${f.name}」上传失败: ${reason}`, ackData());
        }
      }
    }
    try {
      await sc.prompt(
        { requestId, sessionId: msg.sessionId, mode, content, clientTimeZone: "Asia/Shanghai" },
        AbortSignal.timeout(60_000),
      );
      this.log("info", `work send → session ${msg.sessionId.slice(0, 8)} (${mode}${images.length ? ` +${images.length}img` : ""}${files.length ? ` +${files.length}file` : ""}, id ${requestId.slice(0, 8)})`);
      return this.ack(client, msg.reqId, true, undefined, ackData());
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
  private async handleSendCommand(client: WorkClient, msg: Extract<WorkClientMessage, { type: "work_send" }>, requestId: string, trimmed: string): Promise<void> {
    const commands = this.commandsService();
    const token = trimmed.slice(1).split(/\s/, 1)[0] ?? "";
    if (!token) return this.ack(client, msg.reqId, false, "命令为空(输入 / 查看可用命令)");
    const clientGroupId = clientGroupIdOf(msg);
    // Every ack on this path echoes the split-group correlation id (opaque;
    // never used for dedupe — that key stays sessionId+requestId+line).
    const ackData = (extra: Record<string, unknown> = {}): Record<string, unknown> => ({
      requestId,
      ...(clientGroupId ? { clientGroupId } : {}),
      ...extra,
    });
    // Local helper: rebuild the prompt payload for the skill fallback below.
    // (Skills are prompt text, so they must go through the exact same path as
    // a normal send — text + images + staged files.)
    const asSkillPrompt = async (): Promise<boolean> => {
      if (!(await this.isUserInvocableSkill(msg.sessionId, token))) return false;
      const imgs = (Array.isArray((msg as any).images) ? (msg as any).images : []).filter(
        (i: any): i is { mediaType: string; data: string; name?: string } =>
          !!i && typeof i.mediaType === "string" && typeof i.data === "string" && i.data.length > 0,
      );
      const fls = (Array.isArray((msg as any).files) ? (msg as any).files : []).filter(
        (f: any): f is { data: string; name: string } =>
          !!f && typeof f.data === "string" && f.data.length > 0 && typeof f.name === "string",
      );
      await this.handleSendPrompt(client, msg, requestId, typeof msg.text === "string" ? msg.text : "", imgs, fls);
      return true;
    };
    if (!commands || typeof commands.execute !== "function") {
      // No command runtime at all → nothing to execute, but a skill is still
      // just a prompt: let it through instead of erroring.
      if (await asSkillPrompt()) return;
      return this.ack(client, msg.reqId, false, "宿主命令服务不可用(会话可能已结束)", ackData());
    }
    const resolved = await this.resolveCommandAgent(msg.sessionId);
    if (!resolved.agent) {
      // Cold session that cannot be resumed (deleted / owned by another
      // writer): commands are unavailable, but a skill may still be sendable.
      if (await asSkillPrompt()) return;
      return this.ack(client, msg.reqId, false, resolved.reason ?? "会话恢复失败", ackData());
    }
    const agent = resolved.agent;
    let descriptors: any[] = [];
    if (typeof commands.list === "function") {
      try {
        const listed = await commands.list(agent);
        if (Array.isArray(listed)) descriptors = listed;
      } catch (error) {
        this.logOnce(`commands.list failed: ${String(error).slice(0, 160)}`);
      }
    }
    const cmd = resolveCommandToken(token, descriptors);
    if (!cmd || typeof cmd.name !== "string") {
      // Not a command — the desktop's "/" surface also lists SKILLS from the
      // skill catalog. A hand-typed (or live-catalog-missed) skill name must
      // still send as a prompt instead of failing with "未知命令".
      if (await asSkillPrompt()) return;
      return this.ack(client, msg.reqId, false, `未知命令: /${token}(输入 / 查看可用命令)`, ackData());
    }
    const rawInput = trimmed.slice(1 + token.length);
    // 1.2.3 defense: a command that takes no argument must never be executed
    // with trailing text (dsh would drop or reject it) and the text must never
    // be silently discarded. Refuse + hand the App a split plan: send the bare
    // command first, then the body as an ordinary prompt. This refusal is NOT
    // cached (see commandAttempts) — the App may resend the bare command with
    // the SAME requestId after obeying the plan.
    const splitPlan = standaloneSplitPlan(cmd, rawInput);
    if (splitPlan) {
      return this.ack(
        client,
        msg.reqId,
        false,
        `「/${cmd.name}」不接受参数，已将正文拆分为独立消息`,
        ackData({ commandPlan: { action: "split", command: splitPlan.command, prompt: splitPlan.prompt } }),
      );
    }
    const line = `/${cmd.name}${rawInput}`;
    const outcome = await this.runCommandAttempt(msg.sessionId, requestId, line, async (): Promise<WorkCommandOutcome> => {
      try {
        const exec = await commands.execute(agent, line, [], AbortSignal.timeout(300_000));
        if (!exec) return { ok: false, reason: `命令未能执行: /${token}`, data: ackData() };
        const result = (exec as any)?.result ?? {};
        this.log("info", `work command /${cmd.name} → ${String(result.kind)} (cid ${String((exec as any).commandId ?? "?").slice(0, 8)})`);
        return {
          ok: true,
          data: ackData({
            command: {
              commandId: typeof (exec as any).commandId === "string" ? (exec as any).commandId : "",
              kind: result.kind === "error" ? "error" : "success",
              text: typeof result.text === "string" ? result.text.slice(0, 2000) : undefined,
            },
          }),
        };
      } catch (error) {
        const lastError = String(error);
        this.log("warn", `work command /${cmd.name} failed: ${lastError.slice(0, 200)}`);
        return { ok: false, reason: `命令执行失败: ${lastError.slice(0, 160)}`, data: ackData() };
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
  private async resolveCommandAgent(sessionId: string): Promise<{ agent: any | null; reason?: string }> {
    // Live fast path: an already-mounted agent needs no resume, so the common
    // case keeps the old zero-wait behavior (and hosts without a controller
    // never pay awaitController's probe budget for a live session).
    const live = this.resolveAgent(sessionId);
    if (live) return { agent: live };
    const sc = await this.awaitController();
    if (sc && typeof sc.resolveAgent === "function") {
      try {
        const found = (await sc.resolveAgent(sessionId)) as Record<string, any> | null | undefined;
        if (found && typeof found === "object") {
          if (found.agent) return { agent: found.agent };
          if (found.error !== undefined) return { agent: null, reason: commandResolveFailureReason(found.error) };
        }
        // Foreign/older shape: fall through to the live lookup below instead
        // of inventing an agent from an unexpected result.
      } catch (error) {
        this.logOnce(`sessionController.resolveAgent failed: ${String(error).slice(0, 160)}`);
        const raced = this.resolveAgent(sessionId);
        return raced ? { agent: raced } : { agent: null, reason: `会话恢复失败: ${String(error).slice(0, 160)}` };
      }
    }
    const raced = this.resolveAgent(sessionId);
    return raced ? { agent: raced } : { agent: null, reason: "宿主命令服务不可用(会话可能已结束)" };
  }

  /**
   * Run one command execution attempt exactly once per
   * sessionId+requestId+normalized line. Concurrent retries (including a
   * timeout retry) await the same in-flight promise; a later retry replays a
   * settled SUCCESS for COMMAND_ATTEMPT_TTL_MS but never a settled failure
   * (a transient host error must stay retryable — see command-attempts.ts).
   * Validation / split refusals never reach here, so they are never cached.
   */
  private async runCommandAttempt(
    sessionId: string,
    requestId: string,
    line: string,
    run: () => Promise<WorkCommandOutcome>,
  ): Promise<WorkCommandOutcome> {
    const key = `${sessionId}\u0000${requestId}\u0000${line}`;
    if (this.commandAttempts.has(key)) {
      this.log("info", `work command dedupe: join/replay /${line.slice(1, 40)} (id ${requestId.slice(0, 8)})`);
    }
    return this.commandAttempts.run(key, () =>
      Promise.resolve()
        .then(run)
        .catch((error): WorkCommandOutcome => ({
          ok: false,
          reason: `命令执行失败: ${String(error).slice(0, 160)}`,
          data: { requestId },
        })),
    );
  }

  /** Host CommandRuntime service (cordis `commands`), or null when absent. */
  private commandsService(): any | null {
    try {
      const svc = (this.ctx as Record<string, any>).get?.("commands");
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
  private permissionPresetsService(): any | null {
    try {
      const svc = (this.ctx as Record<string, any>).get?.("permissionPresets");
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
  private async readSessionPreset(sessionId: string): Promise<string | null> {
    try {
      const sc = await this.awaitController(2_000);
      if (sc && typeof sc.projections === "function") {
        const p = (await sc.projections({ sessionId }, AbortSignal.timeout(5_000))) as Record<string, any>;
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
    } catch {
      // cold session: no live agent — the App keeps its create-time hint
    }
    return null;
  }

  /**
   * 1.2.3: the session's preset for the settings-sheet title. Read-only and
   * non-activating; an older host simply never acks (App falls back to the
   * preset echoed by session_create or shows no suffix).
   */
  private async handleSessionPreset(client: WorkClient, msg: Extract<WorkClientMessage, { type: "session_preset_req" }>): Promise<void> {
    if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
    if (!msg.sessionId) return this.ack(client, msg.reqId, false, "缺少 sessionId");
    const preset = await this.readSessionPreset(msg.sessionId);
    if (!preset) return this.ack(client, msg.reqId, false, "未获取到会话模式");
    return this.ack(client, msg.reqId, true, undefined, { preset });
  }

  /** Unicast the session's preset to one subscriber (only if it is still
   *  subscribed to that session — never leak a mode card across sessions). */
  private async pushSessionPreset(client: WorkClient, sessionId: string): Promise<void> {
    const preset = await this.readSessionPreset(sessionId);
    if (!preset) return;
    if (client.sessionId !== sessionId) return;
    this.sendTo(client, { type: "session_preset", sessionId, preset } satisfies WorkServerMessage);
  }

  /** Resolve the Agent object behind a session id (null on cold/unknown). */
  private resolveAgent(sessionId: string): any | null {
    try {
      const agents = (this.ctx as Record<string, any>).get?.("agents");
      const agent = agents?.get?.(sessionId);
      return agent ?? null;
    } catch {
      return null;
    }
  }

  /** Slash-command directory for the phone composer's popup. */
  private async handleCommandsList(client: WorkClient, msg: Extract<WorkClientMessage, { type: "commands_list" }>): Promise<void> {
    const svc = this.commandsService();
    // Skills ride the SAME ack but come from a different dsh service:
    // SessionSkillCatalog (session-addressed, cold-readable — it does not
    // activate an agent). This is exactly the second "/" source the desktop
    // composer merges; commands.list alone can never return them.
    // Started BEFORE the commands read so the two registry reads overlap —
    // skills have their own 4s budget and must not serialize the popup.
    const skillsTask = this.listSkills(msg.sessionId ?? "");
    let descriptors: any[] = [];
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
    const commands: WorkCommandInfo[] = descriptors
      .filter((d) => typeof d?.name === "string" && d.name)
      .map((d) => ({
        name: String(d.name),
        description: typeof d?.description === "string" ? d.description : undefined,
        aliases: commandAliases(d),
        attachments: d?.input?.attachments === true,
        hint: typeof d?.input?.hint === "string" ? d.input.hint : undefined,
        // 1.2.3 composer grammar (definitionId → builtin, name → builtin,
        // unknown third-party → parameter). Older hosts omit the field.
        inputMode: commandInputMode(d),
      }));
    // 1.2.0:host 结果与内置命令表合并——agent 未激活(冷会话 / fork 出来的
    // 会话)或命令注册表尚未完成挂载时,list() 可能只返回一部分,导致手机
    // 命令面板里 /compact 消失(而且 App 会把这次残缺结果缓存到会话结束)。
    // 六个一等公民命令在任何状态下都必须可发现:host 描述优先,缺的补上,
    // 统一按名字排序(与 dsh 的 list 排序一致)。
    const seen = new Set(commands.map((c) => c.name.toLowerCase()));
    for (const builtin of FALLBACK_COMMANDS) {
      if (!seen.has(builtin.name)) {
        commands.push(builtin);
        seen.add(builtin.name);
      }
    }
    commands.sort((left, right) => (left.name < right.name ? -1 : left.name > right.name ? 1 : 0));
    // no registry read (service missing or cold session): name-only fallback
    // so the phone popup still lists the six first-party commands
    const payload = commands.length > 0 ? commands : FALLBACK_COMMANDS;
    return this.ack(client, msg.reqId, true, undefined, {
      commands: payload,
      // `skills` present (even empty) = current host answered; ABSENT = old
      // host that has no skill support at all. `skillsError` means "could not
      // tell right now" — the App must NOT cache that as an authoritative
      // empty list (same rule as the partial-commands fix in 1.2.0).
      ...(skillsError ? { skills: [], skillsError } : { skills }),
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
  private async listSkills(sessionId: string): Promise<{ skills: WorkSkillInfo[]; skillsError?: string }> {
    const svc = this.skillCatalogService();
    if (!svc) return { skills: [], skillsError: "no-service" };
    try {
      const value = (await svc.list({ sessionId }, AbortSignal.timeout(4_000))) as any;
      const rows = Array.isArray(value?.skills) ? value.skills : [];
      const skills: WorkSkillInfo[] = rows
        .filter((s: any) => typeof s?.name === "string" && s.name)
        .map((s: any) => ({
          kind: "skill" as const,
          name: String(s.name),
          description: typeof s.description === "string" ? s.description : "",
          modelInvocable: s.modelInvocable !== false,
          whenToUse: typeof s.whenToUse === "string" && s.whenToUse ? s.whenToUse : undefined,
        }));
      return { skills };
    } catch (error) {
      this.logOnce(`skills.list failed: ${String(error).slice(0, 160)}`);
      return { skills: [], skillsError: "list-failed" };
    }
  }

  private skillCatalogService(): any | null {
    try {
      const svc = (this.ctx as Record<string, any>).get?.("sessionSkillCatalog");
      return svc && typeof svc.list === "function" ? svc : null;
    } catch {
      return null;
    }
  }

  /** Exact-name match against the session's user-invocable skill catalog. */
  private async isUserInvocableSkill(sessionId: string, token: string): Promise<boolean> {
    const svc = this.skillCatalogService();
    if (!svc) return false;
    try {
      const value = (await svc.list({ sessionId }, AbortSignal.timeout(4_000))) as any;
      const rows = Array.isArray(value?.skills) ? value.skills : [];
      return rows.some((s: any) => typeof s?.name === "string" && s.name === token);
    } catch {
      return false;
    }
  }

  /** @-mention candidates: cwd files/dirs + referenced sessions, in parallel. */
  private async handleMentionQuery(client: WorkClient, msg: Extract<WorkClientMessage, { type: "mention_query" }>): Promise<void> {
    const sessionId = msg.sessionId ?? "";
    const agent = this.resolveAgent(sessionId);
    const query = typeof msg.query === "string" ? msg.query : "";
    // 1.2.0:冷会话 / fork 出来的会话没有 live agent(手机订阅走 readSession,
    // 有意不自动 resume)。旧实现直接 ack ok:false → App 面板永远空白。现在
    // 文件候选改用会话 cwd 直读文件系统(只读、无副作用),会话候选仍走
    // agent 路径(无 agent 时为空);响应带 degraded 供 App 显示原因。
    if (!agent) {
      const files = await this.listMentionFilesFromCwd(sessionId, query);
      return this.ack(client, msg.reqId, true, undefined, { files, sessions: [], degraded: "no-agent" });
    }
    const readFiles = async (): Promise<WorkMentionFile[]> => {
      const svc = (this.ctx as Record<string, any>).get?.("fileReferences");
      if (!svc || typeof svc.list !== "function") return this.listMentionFilesFromCwd(sessionId, query);
      const rows = await svc.list(agent, query, AbortSignal.timeout(8_000));
      const files = Array.isArray(rows) ? rows : [];
      const mapped = files
        .filter((f: any) => typeof f?.path === "string" && f.path)
        .slice(0, 12)
        .map((f: any) => ({ path: String(f.path), kind: f.kind === "directory" ? ("directory" as const) : ("file" as const) }));
      // 1.2.0:服务在但候选为空(agent 的 cwd 尚未确定等)时补一层 fs 兜底,
      // 面板不再因为一个中间态而空着。
      return mapped.length > 0 ? mapped : this.listMentionFilesFromCwd(sessionId, query);
    };
    const readSessions = async (): Promise<WorkMentionSession[]> => {
      const svc = (this.ctx as Record<string, any>).get?.("sessionReferenceResolver");
      if (!svc || typeof svc.candidates !== "function") return [];
      const rows = await svc.candidates(agent, query, AbortSignal.timeout(8_000));
      const sessions = Array.isArray(rows) ? rows : [];
      return sessions
        .filter((s: any) => typeof s?.mention === "string" && s.mention)
        .slice(0, 6)
        .map((s: any) => ({
          label: String(s?.label ?? s?.displayTitle ?? "会话"),
          title: typeof s?.title === "string" ? s.title : undefined,
          mention: String(s.mention),
        }));
    };
    const [files, sessions] = await Promise.all([
      readFiles().catch(() => [] as WorkMentionFile[]),
      readSessions().catch(() => [] as WorkMentionSession[]),
    ]);
    return this.ack(client, msg.reqId, true, undefined, { files, sessions });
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
  private async listMentionFilesFromCwd(sessionId: string, query: string): Promise<WorkMentionFile[]> {
    const cwd = this.cwdCache.get(sessionId);
    if (!cwd) return [];
    const slash = query.lastIndexOf("/");
    const dirPart = slash >= 0 ? query.slice(0, slash) : "";
    const namePart = (slash >= 0 ? query.slice(slash + 1) : query).toLowerCase();
    const base = resolve(cwd);
    const abs = resolve(cwd, dirPart || ".");
    if (abs !== base && !abs.startsWith(base + sep)) return [];
    let realBase: string;
    let real: string;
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
      return entries
        .filter((e) => e.isDirectory() || e.isFile())
        .filter((e) => namePart === "" || e.name.toLowerCase().includes(namePart))
        .sort((left, right) =>
          left.isDirectory() === right.isDirectory()
            ? left.name.localeCompare(right.name, "zh")
            : left.isDirectory() ? -1 : 1)
        .slice(0, 12)
        .map((e) => ({
          path: prefix ? `${prefix}/${e.name}` : e.name,
          kind: e.isDirectory() ? ("directory" as const) : ("file" as const),
        }));
    } catch {
      return [];
    }
  }

  private async handleCancel(client: WorkClient, msg: Extract<WorkClientMessage, { type: "work_cancel" }>): Promise<void> {
    if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
    const sc = await this.awaitController();
    if (!sc || typeof sc.cancel !== "function") return this.ack(client, msg.reqId, false, "宿主会话服务不可用");
    try {
      // accepted:true only means the request was taken; the terminal state is
      // observed through turn/end reason:interrupted downstream
      await sc.cancel({ sessionId: msg.sessionId }, AbortSignal.timeout(15_000));
      this.log("info", `work cancel → session ${msg.sessionId.slice(0, 8)}`);
      // 1.2.6: cancel keeps the inbox (keepInbox:true) — the queued turns are
      // now paused until an explicit resume. The status flip also pushes, but
      // this covers a runtime that retires the agent without an event.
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
  private async handleSessionCreate(client: WorkClient, msg: Extract<WorkClientMessage, { type: "session_create" }>): Promise<void> {
    if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
    const sc = await this.awaitController();
    if (!sc || typeof sc.create !== "function") return this.ack(client, msg.reqId, false, "宿主会话服务不可用");
    if (msg.cwd && msg.workspaceId) return this.ack(client, msg.reqId, false, "cwd 与 workspaceId 只能传其一");
    const request: Record<string, unknown> = {};
    if (msg.cwd) {
      // phone groups by cwd basename, but the desktop's workspace ledger is
      // the ownership source of truth — a session created with a bare cwd
      // shows as "ungrouped" there. Map cwd → registered workspace first;
      // fall back to bare cwd when unmatched (phone grouping still works).
      const wsId = await this.resolveWorkspaceId(msg.cwd);
      if (wsId) {
        request.workspaceId = wsId;
      } else {
        request.cwd = msg.cwd;
      }
    }
    if (msg.workspaceId) request.workspaceId = msg.workspaceId;
    // 1.2.3: the App's new-session mode sheet sends one of the dsh Agent
    // preset ids (standard / ptc / minimal / cordis, or a custom roster id).
    const requested = typeof msg.preset === "string" ? msg.preset.trim() : "";
    if (requested) request.agentPreset = requested;
    try {
      const created = await this.createSessionWithFallback(sc, request, requested);
      const sessionId = typeof created?.sessionId === "string" ? created.sessionId : "";
      if (!sessionId) return this.ack(client, msg.reqId, false, "宿主未返回会话 id");
      const preset = typeof created?.agentPreset === "string" && created.agentPreset ? created.agentPreset : undefined;
      this.log("info", `work create → session ${sessionId.slice(0, 8)} (cwd=${msg.cwd ? "yes" : msg.workspaceId ? "ws" : "default"}${requested ? `, preset=${requested}` : ""})`);
      this.scheduleSessionListRefresh();
      return this.ack(client, msg.reqId, true, undefined, { sessionId, ...(preset ? { preset } : {}) });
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
  private async createSessionWithFallback(sc: any, request: Record<string, unknown>, requested: string): Promise<any> {
    try {
      return await sc.create(request, AbortSignal.timeout(15_000));
    } catch (error) {
      const code = String((error as any)?.code ?? (error as any)?.rpcError?.code ?? (error as any)?.cause?.code ?? "");
      if (!requested || !/agent-preset\/(not-found|invalid|not-allowed|unavailable)/.test(code)) throw error;
      delete request.agentPreset;
      this.log("warn", `work create: preset ${requested} rejected (${code}), retrying default`);
      return await sc.create(request, AbortSignal.timeout(15_000));
    }
  }

  /**
   * Map an absolute cwd to a REGISTERED workspace id (the desktop's ownership
   * ledger — dsh-workspace workspaceRegistry). Path comparison normalizes
   * slashes/case (Windows realpath vs session header shapes); null = no
   * registered workspace covers this cwd.
   */
  private async resolveWorkspaceId(cwd: string): Promise<string | null> {
    const norm = (p: string) => p.replace(/[\\/]+/g, "/").replace(/\/+$/, "").toLowerCase();
    const target = norm(cwd);
    if (!target) return null;
    for (const svc of this.workspaceServiceCandidates()) {
      try {
        if (typeof svc.list !== "function") continue;
        const rows = (await svc.list(AbortSignal.timeout(5_000))) as any;
        if (!Array.isArray(rows)) continue;
        for (const r of rows) {
          if (!r || r.id === undefined || r.id === null) continue;
          const p = workspaceRowDirectory(r, svc?.environments);
          if (p && norm(p) === target) {
            return String(r.id);
          }
        }
      } catch {
        // try the next candidate
      }
    }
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
  private async handleSessionFork(client: WorkClient, msg: Extract<WorkClientMessage, { type: "session_fork" }>): Promise<void> {
    if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
    const sc = await this.awaitController();
    if (!sc || typeof sc.fork !== "function") return this.ack(client, msg.reqId, false, "宿主会话服务不可用");
    try {
      const created = (await sc.fork(
        { sessionId: msg.sessionId, ...(msg.atSeq !== undefined ? { atSeq: msg.atSeq } : {}) },
        AbortSignal.timeout(30_000),
      )) as { sessionId?: string } | undefined;
      const childId = typeof created?.sessionId === "string" ? created.sessionId : "";
      if (!childId) return this.ack(client, msg.reqId, false, "宿主未返回分叉会话 id");
      // desktop parity rename: "标题 (N)" increments, plain titles get " (1)".
      // H14 (lane-02 §4): the desktop loops the bumped title through the set
      // of EXISTING titles (increasedForkTitle) — phone-lens only copied the
      // increment, so a second fork of the same source renamed its child to
      // a title already taken by the first child. Loop to a free slot here,
      // full-width brackets included (desktop incrementedTitle parity).
      // rename needs an explicit resume on cold sessions and may fail — log
      // and continue, the child stays usable (untitled → "(未命名会话)").
      if (msg.title && msg.title.trim() !== "" && typeof sc.rename === "function") {
        try {
          const base = msg.title.trim();
          const taken = (await this.existingSessionTitles()) ?? new Set<string>();
          const next = this.nextForkTitle(base, taken);
          await sc.rename({ sessionId: childId, title: next }, AbortSignal.timeout(10_000));
        } catch (error) {
          this.log("warn", `work fork rename skipped: ${String(error).slice(0, 120)}`);
        }
      }
      this.log("info", `work fork → child ${childId.slice(0, 16)} (at ${msg.atSeq ?? "latest"})`);
      this.scheduleSessionListRefresh();
      return this.ack(client, msg.reqId, true, undefined, { sessionId: childId });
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
  private nextForkTitle(base: string, taken: Set<string>): string {
    const bump = (t: string): string => {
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
  private async existingSessionTitles(): Promise<Set<string> | null> {
    const sc = await this.awaitController(3_000);
    if (!sc || typeof sc.list !== "function") return null;
    try {
      const items = this.extractItems(await sc.list());
      const taken = new Set<string>();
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
  private async handleSessionArchive(client: WorkClient, msg: Extract<WorkClientMessage, { type: "session_archive" }>): Promise<void> {
    if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
    const method = msg.unarchive === true ? "unarchiveSession" : "archiveSession";
    let svc: any = null;
    for (const candidate of this.workspaceServiceCandidates()) {
      if (typeof candidate[method] === "function") {
        svc = candidate;
        break;
      }
    }
    if (!svc) {
      this.logOnce("work calibration: workspace archive service unavailable");
      return this.ack(client, msg.reqId, false, "宿主无归档服务");
    }
    try {
      const request = msg.unarchive === true ? { sessionId: msg.sessionId } : { sessionId: msg.sessionId, ...(msg.stopActivity === true ? { stopActivity: true } : {}) };
      const result = (await svc[method](request, AbortSignal.timeout(15_000))) as { archivedSessionIds?: string[] } | undefined;
      this.log("info", `work ${method} → ${msg.sessionId.slice(0, 16)}`);
      if (msg.unarchive === true) {
        // contract frame 2: a phone sitting in this chat keeps its archived
        // banner until told the session is writable again (lane-02 缺口 E)
        this.forward(msg.sessionId, { type: "session_unarchived", sessionId: msg.sessionId } satisfies WorkServerMessage);
      } else {
        // the phone sitting in this chat gets a persistent banner (its sends
        // are rejected by handleSend's guard with the same reason)
        this.forward(msg.sessionId, { type: "session_archived", sessionId: msg.sessionId } satisfies WorkServerMessage);
      }
      // H16: the mirror is rebuilt from state() on the next poll if the
      // session comes back; a (un)archived session keeps no stale approvals
      this.pendingApprovals.delete(msg.sessionId);
      this.scheduleSessionListRefresh();
      return this.ack(client, msg.reqId, true, undefined, { archivedSessionIds: Array.isArray(result?.archivedSessionIds) ? result!.archivedSessionIds : [] });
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
  private async handleWorkDeleteWorkspace(client: WorkClient, msg: Extract<WorkClientMessage, { type: "work_delete_workspace" }>): Promise<void> {
    if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
    const workspaceId = typeof msg.workspaceId === "string" ? msg.workspaceId.trim() : "";
    if (!workspaceId) return this.ack(client, msg.reqId, false, "缺少 workspaceId");
    let svc: any = null;
    for (const candidate of this.workspaceServiceCandidates()) {
      if (typeof candidate.delete === "function") {
        svc = candidate;
        break;
      }
    }
    if (!svc) {
      this.logOnce("work calibration: workspace delete service unavailable");
      return this.ack(client, msg.reqId, false, "宿主无工作区删除服务");
    }
    const settle = () => {
      this.log("info", `work delete workspace → ${workspaceId.slice(0, 32)}`);
      this.scheduleSessionListRefresh();
      this.ack(client, msg.reqId, true, undefined, { workspaceId });
    };
    let firstError: unknown;
    try {
      // controller shape: { workspaceId } → { deleted: true } | throw not-found
      const result = (await svc.delete({ workspaceId }, AbortSignal.timeout(15_000))) as any;
      if (result && typeof result === "object" && result.deleted === true) {
        settle();
        return;
      }
    } catch (error) {
      firstError = error;
    }
    // same candidate, registry shape: bare id → boolean (true deleted /
    // false already gone — both settle, per contract)
    try {
      const result = (await svc.delete(workspaceId, AbortSignal.timeout(15_000))) as any;
      if (result === true || result === false || (result && typeof result === "object" && result.deleted === true)) {
        settle();
        return;
      }
      firstError = firstError ?? new Error(`unexpected delete() return: ${typeof result}`);
    } catch (error) {
      firstError = firstError ?? error;
    }
    // both shapes exhausted: surface the FIRST failure (the controller's
    // not-found text is the meaningful one for the phone)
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
  private async handleWorkRenameSession(client: WorkClient, msg: Extract<WorkClientMessage, { type: "work_rename_session" }>): Promise<void> {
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
      const result = (await sc.rename({ sessionId, title }, AbortSignal.timeout(15_000))) as any;
      const accepted = typeof result?.title === "string" && result.title.trim() ? result.title.trim() : title;
      this.log("info", `work rename session → ${sessionId.slice(0, 16)} (${accepted.slice(0, 40)})`);
      this.scheduleSessionListRefresh();
      return this.ack(client, msg.reqId, true, undefined, { sessionId, title: accepted });
    } catch (error: any) {
      const code = typeof error?.code === "string" ? error.code : "";
      const detail = String(error?.message ?? error ?? "unknown error");
      this.log("warn", `work rename session failed: ${detail.slice(0, 200)}`);
      if (code === "session/title-invalid") {
        return this.ack(client, msg.reqId, false, "会话名称不能为空");
      }
      // not-found / agent-busy / writer-held 的文案通用；只把「恢复」前缀
      // 换成重命名语境（resolveAgent 内部确实先恢复冷会话）。
      const mapped = commandResolveFailureReason(error);
      const reason = mapped.startsWith("会话恢复失败")
        ? `重命名会话失败${mapped.slice("会话恢复失败".length)}`
        : mapped;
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
  private async handleWorkRenameWorkspace(client: WorkClient, msg: Extract<WorkClientMessage, { type: "work_rename_workspace" }>): Promise<void> {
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
    const settle = (returned: string) => {
      this.log("info", `work rename workspace → ${workspaceId.slice(0, 32)} (${returned.slice(0, 40)})`);
      this.scheduleSessionListRefresh();
      return this.ack(client, msg.reqId, true, undefined, { workspaceId, title: returned });
    };
    const settledTitle = (result: any, fallback: string): string => {
      const candidate = typeof result?.workspace?.title === "string"
        ? result.workspace.title
        : (typeof result?.title === "string" ? result.title : "");
      const trimmed = candidate.trim();
      return trimmed || fallback;
    };
    // controller shape: { workspaceId, title } → WorkspaceValue projection.
    try {
      const result = (await svc.rename({ workspaceId, title }, AbortSignal.timeout(15_000))) as any;
      return settle(settledTitle(result, title));
    } catch (error: any) {
      // Semantic rejections (duplicate/blank/not-found) must NOT fall through
      // to the registry shape — that call would happily accept a duplicate.
      const code = typeof error?.code === "string" ? error.code : "";
      if (code === "workspace/name-conflict") {
        return this.ack(client, msg.reqId, false, `已存在名为“${title}”的工作区。`);
      }
      if (code === "gateway/bad-request") {
        return this.ack(client, msg.reqId, false, "工作区名称不能为空");
      }
      // registry shape: (workspaceId, title) → record | boolean.
      try {
        const legacy = (await svc.rename(workspaceId, title, AbortSignal.timeout(15_000))) as any;
        return settle(settledTitle(legacy, title));
      } catch (legacyError: any) {
        const detail = String(legacyError ?? error ?? "unknown error");
        this.log("warn", `work rename workspace failed: ${detail.slice(0, 200)}`);
        if (/name-conflict|already exists|已存在/i.test(detail)) {
          return this.ack(client, msg.reqId, false, `已存在名为“${title}”的工作区。`);
        }
        if (/not-?found|不存在/i.test(detail)) {
          return this.ack(client, msg.reqId, false, "工作区不存在");
        }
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
  private modelCatalogAttempts(sc: any): Array<() => unknown> {
    const attempts: Array<() => unknown> = [];
    try {
      const ctx = this.ctx as Record<string, any>;
      const mc = typeof ctx.get === "function" ? ctx.get("modelController") : undefined;
      if (mc && typeof mc.catalog === "function") attempts.push(() => mc.catalog());
    } catch {
      // service absent on 0.2.x — fall through to the session controller
    }
    if (sc && typeof sc.modelCatalog === "function") {
      attempts.push(() => sc.modelCatalog(), () => sc.modelCatalog({}));
    }
    return attempts;
  }

  private async handleModelCatalog(client: WorkClient, msg: Extract<WorkClientMessage, { type: "model_catalog_req" }>): Promise<void> {
    const sc = await this.awaitController();
    const attempts = this.modelCatalogAttempts(sc);
    if (attempts.length === 0) return this.ack(client, msg.reqId, false, "宿主模型服务不可用");
    let lastError = "";
    for (const attempt of attempts) {
      try {
        const r = await attempt();
        // 需求2: with a sessionId, merge the session's effective model
        // (modelSelection projection wire.view: {lastUsed, next}; next already
        // folds pending ?? lastUsed) into data.current so the model card can
        // preselect the actual session model instead of the bare default.
        let data = r;
        if (typeof msg.sessionId === "string" && msg.sessionId && sc && typeof sc.projections === "function") {
          try {
            const p = (await sc.projections({ sessionId: msg.sessionId }, AbortSignal.timeout(8_000))) as Record<string, any>;
            const values = p?.values ?? p?.projection?.values ?? {};
            const view = values?.modelSelection ?? {};
            const sel = view?.next ?? view?.lastUsed;
            if (sel && typeof sel.provider === "string" && sel.provider && typeof sel.model === "string" && sel.model) {
              const current = { provider: sel.provider, model: sel.model, ...(typeof sel.reasoningEffort === "string" && sel.reasoningEffort ? { reasoningEffort: sel.reasoningEffort } : {}) };
              data = r && typeof r === "object" ? { ...(r as Record<string, unknown>), current } : { current };
            }
          } catch (error) {
            // catalog without the session model is still a useful ack
            this.logOnce(`modelSelection projection read failed: ${String(error).slice(0, 160)}`);
          }
        }
        return this.ack(client, msg.reqId, true, undefined, data);
      } catch (error) {
        lastError = String(error);
      }
    }
    this.log("warn", `work model catalog failed: ${lastError.slice(0, 200)}`);
    this.ack(client, msg.reqId, false, `模型目录读取失败: ${lastError.slice(0, 120)}`);
  }

  private async handleSelectModel(client: WorkClient, msg: Extract<WorkClientMessage, { type: "work_select_model" }>): Promise<void> {
    const sc = await this.awaitController();
    if (!sc || typeof sc.selectModel !== "function") return this.ack(client, msg.reqId, false, "宿主模型服务不可用");
    const sel = { sessionId: msg.sessionId, provider: msg.provider, model: msg.model, ...(msg.reasoningEffort ? { reasoningEffort: msg.reasoningEffort } : {}) };
    try {
      const r = await sc.selectModel(sel, AbortSignal.timeout(15_000));
      this.log("info", `work select-model → ${msg.provider}/${msg.model}`);
      // re-read the catalog so the phone renders authoritative state
      let catalog: unknown;
      for (const attempt of this.modelCatalogAttempts(sc)) {
        try { catalog = await attempt(); break; } catch {}
      }
      // tell every client subscribed to this session (the initiator gets the
      // ack separately) — without this, phone A's switch left phone B showing
      // the old model, and the desktop's own switch never reached any phone
      this.forward(msg.sessionId, {
        type: "model_changed",
        sessionId: msg.sessionId,
        provider: msg.provider,
        model: msg.model,
        ...(msg.reasoningEffort ? { reasoningEffort: msg.reasoningEffort } : {}),
      });
      return this.ack(client, msg.reqId, true, undefined, { selected: (r as any)?.selected, catalog });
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
  private async readPermissionSnapshot(sessionId: string): Promise<PermissionSnapshot> {
    let current = "";
    let defaultPreset: string | undefined;
    const options: WorkPermissionOption[] = [];
    const pp = this.permissionPresetsService();
    // 1) the session's current preset from the durable projection
    try {
      const sc = await this.awaitController(2_000);
      if (sc && typeof sc.projections === "function") {
        const p = (await sc.projections({ sessionId }, AbortSignal.timeout(8_000))) as Record<string, any>;
        const values = p?.values ?? p?.projection?.values ?? {};
        const perm = values?.permissions;
        const cv = perm?.currentValue ?? perm?.value?.currentValue;
        if (typeof cv === "string" && cv) current = cv;
        // 0.1.x shape: the projection itself carried the option table
        if (Array.isArray(perm?.options)) {
          for (const o of perm.options) {
            if (o && typeof o.value === "string" && o.value) {
              options.push({ value: o.value, name: String(o.name ?? o.value), ...(typeof o.description === "string" && o.description ? { description: o.description } : {}) });
            }
          }
        }
      }
    } catch (error) {
      this.logOnce(`permission projection read failed: ${String(error).slice(0, 160)}`);
    }
    // 2) catalog (0.2.x source of the option table + future-sessions default)
    if (pp && typeof pp.catalog === "function") {
      try {
        const cat = await pp.catalog();
        if (cat && typeof cat === "object") {
          options.length = 0;
          for (const o of Array.isArray(cat.options) ? cat.options : []) {
            if (o && typeof o.value === "string" && o.value) {
              options.push({ value: o.value, name: String(o.name ?? o.value), ...(typeof o.description === "string" && o.description ? { description: o.description } : {}) });
            }
          }
          if (typeof cat.defaultPreset === "string" && cat.defaultPreset) defaultPreset = cat.defaultPreset;
        }
      } catch (error) {
        this.logOnce(`permission catalog read failed: ${String(error).slice(0, 160)}`);
      }
    }
    // 3) names + optionOf fallback (pre-catalog host builds)
    if (options.length === 0 && pp && Array.isArray(pp.names) && typeof pp.optionOf === "function") {
      try {
        for (const name of pp.names) {
          if (typeof name !== "string" || !name) continue;
          try {
            const o = pp.optionOf(name);
            if (o && typeof o.value === "string" && o.value) {
              options.push({ value: o.value, name: String(o.name ?? o.value), ...(typeof o.description === "string" && o.description ? { description: o.description } : {}) });
            }
          } catch {
            // an unknown/derived name the option builder rejects — skip it
          }
        }
        if (typeof pp.defaultPreset === "string" && pp.defaultPreset) defaultPreset = pp.defaultPreset;
      } catch (error) {
        this.logOnce(`permission names read failed: ${String(error).slice(0, 160)}`);
      }
    }
    // 4) current fallback via the service itself (needs the live session)
    if (!current && pp && typeof pp.current === "function") {
      try {
        const agent = this.resolveAgent(sessionId);
        const session = agent?.session;
        if (session) {
          const c = pp.current(session);
          if (typeof c === "string" && c) current = c;
        }
      } catch (error) {
        this.logOnce(`permission current read failed: ${String(error).slice(0, 160)}`);
      }
    }
    // no surface resolved anything: "custom" is the honest placeholder (the
    // host's own convention for "no preset matches")
    return { options, current: current || "custom", defaultPreset, writable: !!pp && !!this.resolveAgent(sessionId) };
  }

  /** 需求2: the permission card pull — catalog + current preset. */
  private async handlePermissionCatalog(client: WorkClient, msg: Extract<WorkClientMessage, { type: "permission_catalog_req" }>): Promise<void> {
    try {
      const snap = await this.readPermissionSnapshot(msg.sessionId);
      return this.ack(client, msg.reqId, true, undefined, snap);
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
  private async handleSessionStats(client: WorkClient, msg: Extract<WorkClientMessage, { type: "session_stats_req" }>): Promise<void> {
    try {
      const stats = await this.readSessionStats(msg.sessionId);
      if (!stats) return this.ack(client, msg.reqId, false, "宿主未提供会话统计（旧版 dsh 或安装包未启用 token-meter / session-stats）");
      return this.ack(client, msg.reqId, true, undefined, stats);
    } catch (error) {
      const lastError = String(error);
      this.log("warn", `work session stats failed: ${lastError.slice(0, 200)}`);
      return this.ack(client, msg.reqId, false, `统计读取失败: ${lastError.slice(0, 160)}`);
    }
  }

  // ── 需求5: subagent directory ───────────────────────────────────────────────

  /** The host's subagent service (lazily read; undefined on legacy hosts). */
  private subagentsService(): any {
    try {
      return (this.ctx as Record<string, any>).get?.("subagents");
    } catch {
      return undefined;
    }
  }

  private agentsService(): any {
    try {
      return (this.ctx as Record<string, any>).get?.("agents");
    } catch {
      return undefined;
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
  private mapSubagentRows(listed: unknown): WorkSubagentRow[] {
    if (!Array.isArray(listed)) return [];
    const agents = this.agentsService();
    const rows: WorkSubagentRow[] = [];
    for (const entry of listed) {
      const child = entry as Record<string, any> | null | undefined;
      if (!child || typeof child !== "object") continue;
      if (child.kind !== undefined && child.kind !== "child") continue;
      const id = typeof child.id === "string" ? child.id : "";
      if (!id) continue;
      const activity = child.activity === "running" || child.activity === "inactive" ? child.activity : undefined;
      const mode = child.mode === "one-shot" || child.mode === "continuable" ? child.mode : undefined;
      let running: boolean | undefined;
      try {
        const live = agents?.get?.(id);
        if (live && typeof live.status === "string") running = live.status === "running";
      } catch {
        // fall through to the activity-derived value
      }
      if (running === undefined && activity) running = activity === "running";
      rows.push({
        id,
        ...(typeof child.label === "string" && child.label ? { label: child.label } : {}),
        ...(mode ? { mode } : {}),
        ...(running !== undefined ? { running } : {}),
        ...(activity ? { activity } : {}),
        ...(typeof child.hasChildren === "boolean" ? { hasChildren: child.hasChildren } : {}),
      });
    }
    return rows;
  }

  /**
   * Does this host expose a listing method we understand? Current dsh has
   * `SubagentRuntime.listDescendants`; some builds expose `listChildren`.
   */
  private subagentListingAvailable(svc: any): boolean {
    return !!svc && (typeof svc.listChildren === "function" || typeof svc.listDescendants === "function");
  }

  private async listSubagentRows(parentSessionId: string): Promise<WorkSubagentRow[] | null> {
    const svc = this.subagentsService();
    if (!this.subagentListingAvailable(svc)) return null;
    const signal = AbortSignal.timeout(3_000);
    if (typeof svc.listChildren === "function") {
      const listed = await svc.listChildren(parentSessionId, signal);
      return this.mapSubagentRows(listed);
    }
    // listDescendants walks the whole tree in pre-order: keep direct children
    // only (depth 1 / matching parentId); diagnostics are dropped by the mapper.
    const listed = await svc.listDescendants(parentSessionId, signal);
    const direct = Array.isArray(listed)
      ? listed.filter((entry: any) => entry && (entry.depth === 1 || entry.parentId === parentSessionId))
      : [];
    return this.mapSubagentRows(direct);
  }

  /** Derive (parent, child) from either lifecycle payload shape. */
  private subagentPairFromEvent(info: any, second?: any): { parent?: string; child?: string } {
    // current dsh: one SubagentRunInfo { parentSessionId, id }
    const infoParent = typeof info?.parentSessionId === "string" ? info.parentSessionId : undefined;
    const infoChild = typeof info?.id === "string" ? info.id : typeof info?.childSessionId === "string" ? info.childSessionId : undefined;
    if (infoParent && infoChild) return { parent: infoParent, child: infoChild };
    // older shape: (parentAgent, childAgent) — prefer the subscribed one as parent
    const a = agentSessionId(info);
    const b = agentSessionId(second);
    if (a && b) {
      const parent = this.hasSubscriber(a) ? a : this.hasSubscriber(b) ? b : a;
      return { parent, child: parent === a ? b : a };
    }
    const parent = infoParent ?? a;
    const child = infoChild ?? b;
    return { ...(parent ? { parent } : {}), ...(child ? { child } : {}) };
  }

  /**
   * `subagents_req`: read-only directory pull. Refuses to serve a session this
   * connection is not subscribed to (a paired phone must not enumerate another
   * session's children). Every host failure answers ok:false — never throws.
   */
  private async handleSubagents(client: WorkClient, msg: Extract<WorkClientMessage, { type: "subagents_req" }>): Promise<void> {
    if (!msg.sessionId || client.sessionId !== msg.sessionId) {
      return this.ack(client, msg.reqId, false, "只能查询当前已订阅会话的子代理");
    }
    const svc = this.subagentsService();
    if (!this.subagentListingAvailable(svc)) {
      return this.ack(client, msg.reqId, false, "旧版电脑端插件不支持子代理目录");
    }
    try {
      const rows = (await this.listSubagentRows(msg.sessionId)) ?? [];
      return this.ack(client, msg.reqId, true, undefined, {
        subagents: rows,
        parentAvailable: !!this.resolveAgent(msg.sessionId),
      });
    } catch (error) {
      const reason = String((error as Record<string, any>)?.message ?? error ?? "");
      this.log("warn", `work subagents list failed: ${reason.slice(0, 200)}`);
      return this.ack(client, msg.reqId, false, `子代理目录读取失败: ${reason.slice(0, 160)}`);
    }
  }

  /** Debounced directory push for one parent session (only if subscribed). */
  private scheduleSubagentsPush(parentSessionId: string): void {
    if (!parentSessionId) return;
    const existing = this.subagentPushTimers.get(parentSessionId);
    if (existing) clearTimeout(existing);
    const timer = setTimeout(() => {
      this.subagentPushTimers.delete(parentSessionId);
      void this.pushSubagents(parentSessionId);
    }, 200);
    const unref = (timer as unknown as { unref?: () => void }).unref;
    if (typeof unref === "function") unref.call(timer);
    this.subagentPushTimers.set(parentSessionId, timer);
  }

  /** Recompute + forward the directory to subscribers of the parent session. */
  private async pushSubagents(parentSessionId: string): Promise<void> {
    let hasSubscriber = false;
    for (const c of this.clients) {
      if (c.sessionId === parentSessionId && c.ws.readyState === c.ws.OPEN) {
        hasSubscriber = true;
        break;
      }
    }
    if (!hasSubscriber || !this.enabled()) return;
    try {
      const rows = await this.listSubagentRows(parentSessionId);
      if (rows === null) return; // host lacks the service — nothing to say
      if (!this.enabled()) return;
      this.forward(parentSessionId, {
        type: "subagents",
        sessionId: parentSessionId,
        subagents: rows,
        parentAvailable: !!this.resolveAgent(parentSessionId),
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
  private async readSessionStats(sessionId: string): Promise<WorkSessionStats | null> {
    const sc = await this.awaitController(2_000);
    if (!sc || typeof sc.projections !== "function") return null;
    const reading: Promise<unknown> = Promise.resolve(sc.projections({ sessionId }, AbortSignal.timeout(5_000)));
    // a timed-out read must not surface as an unhandledRejection later
    reading.catch(() => {});
    const raw = (await Promise.race([
      reading,
      new Promise<never>((_, reject) => {
        const timer = setTimeout(() => reject(new Error("projections timed out after 5s")), 5_000);
        const unref = (timer as unknown as { unref?: () => void }).unref;
        if (typeof unref === "function") unref.call(timer);
      }),
    ])) as Record<string, any> | null;
    // SessionProjectionsValue: {kind:'sequenced'|'migration-required', values} | null
    // (`projection.values` is the legacy nesting other bridge reads tolerate)
    const rec = (raw ?? {}) as Record<string, any>;
    const values = (rec.values ?? rec.projection?.values ?? {}) as Record<string, any>;
    if (!values) return null;
    const count = (v: unknown): number | undefined =>
      typeof v === "number" && Number.isFinite(v) && v >= 0 ? v : undefined;
    const pressure = values.contextPressure as Record<string, any> | undefined;
    const usage = values.tokenUsage as Record<string, any> | undefined;
    const stats = values.sessionStats as Record<string, any> | undefined;
    const out: WorkSessionStats = {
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
      decodeTokens: count(stats?.decodeTokens),
    };
    // JSON.stringify drops the undefined keys on the wire; an all-absent fold
    // is worse than an honest failure, so answer ok:false instead of {}.
    return Object.values(out).some((v) => v !== undefined) ? out : null;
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
  private async handleSelectPermission(client: WorkClient, msg: Extract<WorkClientMessage, { type: "work_select_permission" }>): Promise<void> {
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
      const exec = await commands.execute(agent, `/permission ${name}`, [], AbortSignal.timeout(30_000));
      const result = (exec as any)?.result ?? {};
      if (result.kind === "error") {
        const text = typeof result.text === "string" ? result.text : "";
        this.log("warn", `work select-permission /${name} → error: ${text.slice(0, 160)}`);
        return this.ack(client, msg.reqId, false, `切换失败: ${text.slice(0, 160)}`);
      }
      this.log("info", `work select-permission /${name} → ${String(result.kind ?? "?")}`);
      // re-read so the ack + broadcast carry the authoritative post-write state
      const after = await this.readPermissionSnapshot(msg.sessionId);
      this.forward(msg.sessionId, { type: "permission_changed", sessionId: msg.sessionId, permission: after.current });
      return this.ack(client, msg.reqId, true, undefined, { ...after, selected: name });
    } catch (error) {
      const lastError = String(error);
      this.log("warn", `work select-permission /${name} failed: ${lastError.slice(0, 200)}`);
      return this.ack(client, msg.reqId, false, `切换失败: ${lastError.slice(0, 160)}`);
    }
  }

  /** Collapse a permission event burst into ONE re-read (需求2, see the
   *  session/event tap in ensureWiring). Timer tracked per session so a
   *  disable/re-enable cycle cannot leak it (teardown clears the map). */
  private schedulePermissionBroadcast(sessionId: string): void {
    const existing = this.permissionBroadcastTimers.get(sessionId);
    if (existing) clearTimeout(existing);
    const timer = setTimeout(() => {
      this.permissionBroadcastTimers.delete(sessionId);
      void this.broadcastPermissionChanged(sessionId);
    }, PERMISSION_BROADCAST_DEBOUNCE_MS);
    if (typeof timer.unref === "function") timer.unref();
    this.permissionBroadcastTimers.set(sessionId, timer);
  }

  /** Re-read the snapshot and push permission_changed to the session's
   *  subscribers (desktop-side switches reach the phone through this path). */
  private async broadcastPermissionChanged(sessionId: string): Promise<void> {
    try {
      const snap = await this.readPermissionSnapshot(sessionId);
      this.forward(sessionId, { type: "permission_changed", sessionId, permission: snap.current });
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
  private async enrichSessionMeta(sessions: WorkSessionSummary[]): Promise<void> {
    const sc = await this.awaitController();
    if (!sc || typeof sc.projections !== "function") return;
    // only sessions the list itself left title-less need the (slower) hint read
    const recent = sessions.filter((s) => !s.title).slice(0, 12);
    await Promise.allSettled(
      recent.map(async (s) => {
        const p = (await sc.projections({ sessionId: s.sessionId }, AbortSignal.timeout(10_000))) as Record<string, any>;
        const values = p?.values ?? p?.projection?.values ?? {};
        const wd = values?.workingDirectory ?? values?.workspace?.workingDirectory;
        if (typeof wd === "string" && wd) this.cwdCache.set(s.sessionId, wd);
        const outline = Array.isArray(values?.turnOutline) ? values.turnOutline : [];
        for (let i = outline.length - 1; i >= 0; i--) {
          const prompt = typeof outline[i]?.prompt === "string" ? outline[i].prompt.trim() : "";
          // an injected context block as the latest "prompt" is not a title
          if (prompt && !prompt.startsWith("<system-reminder")) {
            s.title = prompt.length > 42 ? `${prompt.slice(0, 42)}…` : prompt;
            break;
          }
        }
      }),
    );
  }

  private async handleFileList(client: WorkClient, msg: Extract<WorkClientMessage, { type: "file_list" }>): Promise<void> {
    // Node fs against the session's working directory (the host's own
    // workspaceFiles service is not callable in-process on this build):
    // same containment semantics — anything resolving outside the cwd is
    // refused, no exceptions for absolute paths or .. segments.
    const cwd = this.cwdCache.get(msg.sessionId);
    if (!cwd) return this.ack(client, msg.reqId, false, "尚未确定该会话的工作目录(请先进入会话)");
    const rel = typeof msg.path === "string" && msg.path.trim() && msg.path.trim() !== "." ? msg.path.trim() : ".";
    const base = resolve(cwd);
    const abs = resolve(cwd, rel);
    if (!isInsideDir(base, abs)) return this.ack(client, msg.reqId, false, "路径越出会话工作目录");
    // R6-08: the literal-prefix check above cannot see through symlinks —
    // realpath BOTH sides into the real filesystem space before the same
    // containment check, so a link inside the workspace pointing outside is
    // refused. Any realpath failure (missing path, permission, loop) = reject.
    let realBase: string;
    let real: string;
    try {
      realBase = await realpath(base);
      real = await realpath(abs);
    } catch {
      return this.ack(client, msg.reqId, false, "路径不存在或无法解析");
    }
    if (!isInsideDir(realBase, real)) return this.ack(client, msg.reqId, false, "路径越出会话工作目录");
    try {
      const entries = await readdir(abs, { withFileTypes: true });
      const rows = await Promise.all(
        entries
          .filter((e) => e.name !== "." && e.name !== "..")
          .map(async (e) => {
            let size: number | undefined;
            let mtimeMs: number | undefined;
            if (e.isFile()) {
              try {
                // one stat serves both fields — no extra IO. mtimeMs lets the
                // App tell a same-size rewrite apart from an unchanged file
                // (size-only staleness misses small in-place edits).
                const st = await fsStat(resolve(abs, e.name));
                size = st.size;
                mtimeMs = st.mtimeMs;
              } catch {}
            }
            return {
              name: e.name,
              type: e.isDirectory() ? "directory" : e.isFile() ? "file" : "other",
              ...(size !== undefined ? { size } : {}),
              ...(mtimeMs !== undefined ? { mtimeMs } : {}),
            };
          }),
      );
      // directories first, then names — mirrors the desktop file panel
      rows.sort((a, b) => (a.type === b.type ? a.name.localeCompare(b.name, "zh") : a.type === "directory" ? -1 : 1));
      return this.ack(client, msg.reqId, true, undefined, { path: rel, entries: rows, truncated: false });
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
  private async handleFileSearch(client: WorkClient, msg: Extract<WorkClientMessage, { type: "file_search" }>): Promise<void> {
    const cwd = await this.resolveSessionCwd(msg.sessionId);
    if (!cwd) return this.ack(client, msg.reqId, false, "尚未确定该会话的工作目录(请先进入会话)");
    const rel = typeof msg.path === "string" && msg.path.trim() && msg.path.trim() !== "." ? msg.path.trim() : ".";
    const base = resolve(cwd);
    const abs = resolve(cwd, rel);
    if (!isInsideDir(base, abs)) return this.ack(client, msg.reqId, false, "路径越出会话工作目录");
    let realBase: string;
    let real: string;
    try {
      realBase = await realpath(base);
      real = await realpath(abs);
    } catch {
      return this.ack(client, msg.reqId, false, "路径不存在或无法解析");
    }
    if (!isInsideDir(realBase, real)) return this.ack(client, msg.reqId, false, "路径越出会话工作目录");

    const query = typeof msg.query === "string" ? msg.query.trim().toLowerCase() : "";
    const limit = Number.isInteger(msg.limit) && msg.limit! > 0 ? Math.min(msg.limit!, 2000) : 200;
    const MAX_VISITED = 20_000;
    const MAX_DEPTH = 12;
    const rows: Array<{
      path: string;
      name: string;
      type: "file" | "directory";
      size?: number;
      mtimeMs?: number;
    }> = [];
    let visited = 0;
    let truncated = false;
    // BFS from the requested subtree; rel prefixes stay POSIX-style (the App's
    // download index keys on forward slashes).
    const queue: Array<{ abs: string; rel: string; depth: number }> = [
      { abs, rel: rel === "." ? "" : rel.replace(/\\/g, "/"), depth: 0 },
    ];
    try {
      while (queue.length > 0) {
        if (rows.length >= limit || visited >= MAX_VISITED) {
          truncated = true;
          break;
        }
        const cur = queue.shift()!;
        let entries: Dirent[];
        try {
          entries = await readdir(cur.abs, { withFileTypes: true });
        } catch {
          continue; // unreadable dir (permissions/race) is skipped, not fatal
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
            // Folder names are searchable too — the sheet renders them as rows
            // the user can walk into. An empty query is the batch-scan call
            // (files only), so "download all" never mistakes a directory for a
            // file. Matching folders still get descended into, so searching a
            // folder name also surfaces what is inside it.
            if (query && e.name.toLowerCase().includes(query)) {
              rows.push({ path: childRel, name: e.name, type: "directory" });
              if (rows.length >= limit) {
                truncated = true;
                break;
              }
            }
            if (cur.depth + 1 > MAX_DEPTH) {
              truncated = true;
              continue;
            }
            queue.push({ abs: resolve(cur.abs, e.name), rel: childRel, depth: cur.depth + 1 });
            continue;
          }
          // regular files only: symlinks are neither isFile() nor isDirectory()
          // here, so a link to an outside target is never listed or fetched.
          if (!e.isFile()) continue;
          if (query && !e.name.toLowerCase().includes(query)) continue;
          let size: number | undefined;
          let mtimeMs: number | undefined;
          try {
            const st = await fsStat(resolve(cur.abs, e.name));
            size = st.size;
            mtimeMs = st.mtimeMs;
          } catch {}
          rows.push({
            path: childRel,
            name: e.name,
            type: "file",
            ...(size !== undefined ? { size } : {}),
            ...(mtimeMs !== undefined ? { mtimeMs } : {}),
          });
          if (rows.length >= limit) {
            truncated = true;
            break;
          }
        }
      }
      rows.sort((a, b) => a.path.localeCompare(b.path, "zh"));
      return this.ack(client, msg.reqId, true, undefined, {
        path: rel,
        entries: rows,
        truncated,
        // how the walk ended tells the sheet's batch actions whether "download
        // all" really saw everything
        scanned: visited,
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
  private async resolveSessionCwd(sessionId: string): Promise<string | null> {
    const cached = this.cwdCache.get(sessionId);
    if (cached) return cached;
    const sq = this.sessionQueryService();
    if (!sq || typeof sq.readSession !== "function") return null;
    try {
      const reading: Promise<unknown> = Promise.resolve(sq.readSession(sessionId));
      reading.catch(() => {});
      const full = (await Promise.race([
        reading,
        new Promise<never>((_, reject) => {
          const timer = setTimeout(() => reject(new Error("readSession timed out after 15000ms")), 15_000);
          const unref = (timer as unknown as { unref?: () => void }).unref;
          if (typeof unref === "function") unref.call(timer);
        }),
      ])) as Record<string, any>;
      const cwd = full?.session?.cwd;
      if (typeof cwd === "string" && cwd) {
        this.cwdCache.set(sessionId, cwd);
        return cwd;
      }
    } catch {
      // readSession unavailable/timed out — same failure as an unknown cwd
    }
    return null;
  }

  private async handleFileRead(client: WorkClient, msg: Extract<WorkClientMessage, { type: "file_read" }>): Promise<void> {
    const cwd = await this.resolveSessionCwd(msg.sessionId);
    if (!cwd) return this.ack(client, msg.reqId, false, "尚未确定该会话的工作目录(请先进入会话)");
    const rel = typeof msg.path === "string" && msg.path.trim() ? msg.path.trim() : "";
    if (!rel) return this.ack(client, msg.reqId, false, "缺少文件路径");
    const base = resolve(cwd);
    const abs = resolve(cwd, rel);
    if (!isInsideDir(base, abs)) return this.ack(client, msg.reqId, false, "路径越出会话工作目录");
    // R6-08: same symlink-aware containment as handleFileList — realpath both
    // sides, refuse on any failure (fail closed).
    let realBase: string;
    let real: string;
    try {
      realBase = await realpath(base);
      real = await realpath(abs);
    } catch {
      return this.ack(client, msg.reqId, false, "路径不存在或无法解析");
    }
    if (!isInsideDir(realBase, real)) return this.ack(client, msg.reqId, false, "路径越出会话工作目录");
    const offset = Number.isInteger(msg.offsetBytes) && msg.offsetBytes! >= 0 ? msg.offsetBytes! : 0;
    const length = Number.isInteger(msg.lengthBytes) && msg.lengthBytes! > 0 ? Math.min(msg.lengthBytes!, 512 * 1024) : 512 * 1024;
    try {
      const st = await fsStat(abs);
      if (!st.isFile()) return this.ack(client, msg.reqId, false, "目标不是普通文件");
      const fh = await open(abs, "r");
      try {
        const buf = Buffer.alloc(Math.min(length, Math.max(st.size - offset, 0)) || length);
        const { bytesRead } = await fh.read(buf, 0, buf.byteLength, offset);
        const data = buf.subarray(0, bytesRead).toString("base64");
        return this.ack(client, msg.reqId, true, undefined, {
          path: rel,
          offset,
          bytesRead,
          totalSize: st.size,
          mtimeMs: st.mtimeMs,
          eof: offset + bytesRead >= st.size,
          dataBase64: data,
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
  private async handleAttachmentRead(client: WorkClient, msg: Extract<WorkClientMessage, { type: "attachment_read" }>): Promise<void> {
    if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
    const ref = msg.attachment;
    if (!ref || typeof ref !== "object" || typeof (ref as any).attachmentId !== "string" || !(ref as any).attachmentId) {
      return this.ack(client, msg.reqId, false, "缺少附件标识");
    }
    const sc = await this.awaitController();
    if (!sc || typeof sc.attachment !== "function") {
      return this.ack(client, msg.reqId, false, "宿主不支持读取附件");
    }
    try {
      const got = await sc.attachment(
        { sessionId: msg.sessionId, attachment: ref },
        AbortSignal.timeout(30_000),
      );
      const data = typeof got?.data === "string" ? got.data : "";
      if (!data) return this.ack(client, msg.reqId, false, "附件为空");
      // The verified ref comes back too: the App stores the canonical one so a
      // later read pays no re-derivation cost.
      return this.ack(client, msg.reqId, true, undefined, {
        attachment: got.attachment ?? ref,
        dataBase64: data,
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
  private handleChangesSummary(client: WorkClient, msg: Extract<WorkClientMessage, { type: "changes_summary" }>): void {
    if (!this.enabled()) return this.ack(client, msg.reqId, false, "工作已关闭");
    const ctx = this.ctx as Record<string, any>;
    let svc: any;
    try {
      svc = typeof ctx.get === "function" ? ctx.get("workspaceChanges") : undefined;
    } catch {
      svc = undefined;
    }
    if (!svc || typeof svc.summary !== "function") {
      this.logOnce("work calibration: workspaceChanges service unavailable — file cards render without line counts");
      return this.ack(client, msg.reqId, false, "宿主无文件变更统计服务");
    }
    try {
      const summary = svc.summary(msg.sessionId, msg.seq);
      if (!summary || typeof summary !== "object") return this.ack(client, msg.reqId, false, "该回合无变更摘要(会话可能已重置)");
      return this.ack(client, msg.reqId, true, undefined, summary);
    } catch (error) {
      return this.ack(client, msg.reqId, false, `变更统计读取失败: ${String(error).slice(0, 120)}`);
    }
  }
}
