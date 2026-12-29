/** Shared vocabulary for the phone-lens host half. */

/**
 * Dedicated remote-access surface (1.3.7). Fully off by default: when
 * `enabled` is false no second listener is created and every existing LAN /
 * loopback path behaves exactly as before. When enabled it listens on its own
 * socket (default 127.0.0.1:8792 — meant to sit behind a tunnel / reverse
 * proxy) and NEVER grants the loopback privilege, so本机路由 (/qr.json、
 * /view.html、/ws/view、/devices/remove …) stay unreachable there.
 */
export interface RemoteConfig {
  /** Master switch; default false (no remote listener at all). */
  enabled: boolean;
  /**
   * Local listen address for the remote surface (tunnel/reverse-proxy target).
   * Default "127.0.0.1". IPv6 direct example: set "::" to listen dual-stack
   * (remember to allow the port through the router/ONT and Windows firewall).
   */
  host: string;
  /** Local listen port for the remote surface. */
  port: number;
  /**
   * Public domain name; empty = auto IPv6 direct QR when the host has a global
   * IPv6 address (scheme forced to http), else no remote QR is generated.
   */
  publicHost: string;
  /** Public port; 0 = scheme default for domains (https 443 / http 80) or remote.port for IP/IPv6 direct. */
  publicPort: number;
  /** Scheme the public URL uses (ignored by the auto IPv6 direct QR, which is always http). */
  scheme: "https" | "http";
  /** Extra Host header domain names accepted on the remote surface. */
  hostAllowlist: string[];
  /** Trust X-Forwarded-For / CF-Connecting-IP for the pairing rate-limit key. */
  trustProxy: boolean;
}

/**
 * 1.3.7 P2P-only guard: queries EasyTier's CLI (`easytier-cli -p <rpcPortal>
 * -o json peer`) and blocks clients that opt in (X-LM-P2P-Only / p2pOnly=1)
 * when their peer `cost` is relay(N)/ring instead of p2p/Local.
 */
export interface P2pGuardConfig {
  /** Master switch; default true. */
  enabled: boolean;
  /** EasyTier CLI executable; default "easytier-cli" (win32 retries cliPath + ".exe" on ENOENT). */
  cliPath: string;
  /** EasyTier RPC portal; default "127.0.0.1:15888". */
  rpcPortal: string;
  /** Poll interval after a successful refresh (ms, default 3000, min 500); failures back off to 15000. */
  intervalMs: number;
}

/** Normalized plugin config (see cordis.patch.yml / config.ts defaults). */
export interface LensConfig {
  server: { host: string; port: number };
  limits: {
    maxUploadBytes: number;
    /** 1.3.7: independent cap for POST /upload-video (default 100 MiB). */
    maxVideoUploadBytes: number;
    allowedTypes: string[];
    previewFrameMaxBytes: number;
    maxStoredUploads: number;
  };
  pairing: {
    codeTtlMs: number;
    /** 1.3.7: extra virtual-network hosts for the virtual pairing QR (default []). */
    extraHosts: string[];
  };
  preview: { maxWidth: number; maxHeight: number; fps: number; jpegQuality: number };
  target: { mode: "latest" | "pinned"; pinnedSessionId: string | null };
  /** 1.3.7: remote-access surface (default disabled). */
  remote: RemoteConfig;
  /** 1.3.7: P2P-only relay guard (default enabled). */
  p2pGuard: P2pGuardConfig;
  /** Where the phone App APK can be fetched from (QR + fallback links). */
  app: { downloadUrl: string; giteeUrl: string; githubUrl: string };
}

/** Minimal structural view of a dsh ImageAttachmentRef (docs/dsh-caps.md Q1). */
export interface ImageAttachmentRef {
  attachmentId: string;
  mediaType: string;
  bytes: number;
  width: number;
  height: number;
  name?: string;
  originalDimensions?: { width: number; height: number };
}

/** One durable image ready for session injection. */
export interface AdmittedImage {
  ref: ImageAttachmentRef;
  /** Where the bytes physically landed: "attachments" (dsh store) or "file" (fallback dir). */
  storage: "attachments" | "file";
  /** Fallback file path when storage === "file". */
  filePath?: string;
}

/** Settle shape for the model tools' camera_idle / camera_resume requests. */
export type CameraStateOutcome = { ok: true; state: "idle" | "live" } | { ok: false; reason: string };

/**
 * Settle shape for the model tools' camera_zoom set/step/query requests.
 * min/max are the device's hardware zoom range (omitted when unknown).
 */
export type ZoomOutcome = { ok: true; factor: number; min?: number; max?: number } | { ok: false; reason: string };

/**
 * Settle shape for the model tools' camera_lens switch/query requests.
 * `available` lists the directions the device can switch to (omitted when
 * the phone did not report them).
 */
export type LensStateOutcome = { ok: true; lens: "front" | "back"; available?: string[] } | { ok: false; reason: string };

/**
 * Settle shape for the model tools' camera_torch on/off/query requests.
 * `on` = torch state after the operation (query echoes the current state).
 */
export type TorchStateOutcome = { ok: true; on: boolean } | { ok: false; reason: string };

/** Persistent paired-device record. The raw token never touches disk — only its SHA-256. */
export interface DeviceRecord {
  deviceId: string;
  name: string;
  model: string;
  tokenHash: string;
  firstPairedAt: number;
  lastSeenAt: number;
}

/** Live pairing-code state. */
export interface PairingState {
  code: string;
  createdAt: number;
  expiresAt: number;
  used: boolean;
}

/** JSON message on the camera websocket (text frames). */
export type CameraControl =
  | { type: "bye" }
  // direct=true: model-initiated capture (phone_take_photo tool) — the phone
  // shoots and uploads as usual, but the host routes the photo to the model
  // instead of the user-selected capture mode
  | { type: "capture"; captureId: string; note?: string; direct?: boolean }
  | { type: "capture_result"; captureId: string; status: "taken" | "declined" | "failed"; detail?: string }
  // phone→host: make THIS phone the active preview/shutter device
  | { type: "claim_active" }
  // app-level keepalive (both directions): the phone pings every 10s and the
  // host answers pong — a half-open TCP (wifi switch, host reboot) would
  // otherwise stay "connected" for OS-internal timeouts on both sides
  | { type: "ping" }
  | { type: "pong" }
  // host→phone: another device owns the PC preview; stop/start streaming
  | { type: "pause_preview" }
  | { type: "resume_preview" }
  // host→phone (model tools): park the camera into the idle-shutdown state,
  // or wake it back up and resume streaming. The phone answers camera_state.
  | { type: "camera_idle"; reqId?: string }
  | { type: "camera_resume"; reqId?: string }
  // phone→host: receipt for camera_idle/camera_resume (reqId echoed back)
  | { type: "camera_state"; reqId?: string; state: "idle" | "live" | "failed" }
  // host→phone (model tools, App ≥ 1.1.2): set/step/query the zoom ratio.
  // factor = absolute target (2.0 = 2x); step = relative nudge (positive zooms
  // in); neither = pure query of the current ratio. The phone answers zoom_result.
  | { type: "camera_zoom"; reqId?: string; factor?: number; step?: number }
  // phone→host: receipt for camera_zoom (reqId echoed back)
  | { type: "zoom_result"; reqId?: string; ok: boolean; factor?: number; min?: number; max?: number; reason?: string }
  // host→phone (model tools, App ≥ 1.1.3): switch the front/back lens, or
  // (lens omitted) query which lens is live. The phone answers lens_result.
  | { type: "camera_lens"; reqId?: string; lens?: "front" | "back" }
  // phone→host: receipt for camera_lens (reqId echoed back). `lens` = the
  // direction now live; `available` = directions this device can switch to.
  | { type: "lens_result"; reqId?: string; ok: boolean; lens?: "front" | "back"; available?: string[]; reason?: string }
  // host→phone (model tools, App ≥ 1.1.6): turn the torch (flashlight) on or
  // off, or (on omitted) query its state. The phone answers torch_result.
  | { type: "camera_torch"; reqId?: string; on?: boolean }
  // phone→host: receipt for camera_torch (reqId echoed back). `on` = the
  // torch state after the operation / the current state for a pure query.
  | { type: "torch_result"; reqId?: string; ok: boolean; on?: boolean; reason?: string }
  // hello carries the phone App's version for cross-end consistency hints
  // (optional: older App builds omit it and the host shows nothing)
  | { type: "hello"; width: number; height: number; fps: number; rotation?: number; appVersion?: string }
  // phone→host (App ≥ 1.1.3): fired on EVERY fresh connection, before any
  // stream starts — keeps the host's version gates truthful while the preview
  // is closed (hello only rides _startStream). A version-less copy (PackageInfo
  // unresolved) is legal; the re-announce after it resolves carries the value.
  | { type: "app_info"; appVersion?: string }
  // host→phone (App ≥ 1.2.2): the PC-side capture settings changed (or the
  // phone just connected) — mirror the two independent checkboxes so the
  // phone's "电脑端收到图片后…" sheet stays in sync. Fire-and-forget, no
  // receipt; older App builds ignore the unknown type.
  | { type: "app_settings"; saveToComposer: boolean; saveToFolder: boolean; saveMode?: string; saveDir: string; effectiveSaveDir: string };

/** JSON message on the view websocket. */
export type ViewServerMessage =
  | { type: "meta"; camera: { connected: boolean; width?: number; height?: number; fps?: number; rotation?: number; name?: string }; preview: { maxWidth: number; maxHeight: number; fps: number; jpegQuality: number }; paired: boolean }
  | { type: "frame_meta"; width: number; height: number; rotation?: number }
  | { type: "devices"; devices: { id: string; name: string; active: boolean; appVersion?: string }[] }
  // host→view: the ACTIVE phone's stream stalled (user turned preview off on
  // the phone) or resumed. `on:false` lets the web UI clear the last frame.
  // `reason:"offline"` = the LINK died (no frames AND no inbound keepalive
  // past the offline threshold — wifi drop / half-open TCP), NOT a preview
  // toggle; the UI must say "connection lost", not "preview closed".
  // Optional field: old clients ignore it (they just show the old text), and
  // old hosts never send it (client keeps legacy behavior).
  | { type: "preview_state"; on: boolean; reason?: "offline" }
  // host→view: the host→view binary frame fan-out is paused (the web UI is
  // pairing a SECOND phone and must keep the QR visible). ONLY the preview
  // stops — the phone's uplink, capture injection and the devices list stay
  // live. Broadcast to every view: a second window renders "取景已暂停".
  | { type: "stream_paused"; on: boolean }
  | { type: "capture_pending"; captureId: string; note?: string }
  | { type: "pending_image"; attachmentId: string; name?: string }
  // folder-only save: the photo bypassed the composer; surface a local hint.
  | { type: "upload_saved"; name?: string; dir: string }
  // Both destinations unchecked: the photo is stored but neither staged nor
  // written to a folder — the panel says so instead of staying silent.
  | { type: "upload_received"; name?: string }
  // Capture settings changed (this view or the phone): mirror the two
  // independent checkboxes + folder, so every open panel stays consistent.
  | { type: "app_settings"; saveToComposer: boolean; saveToFolder: boolean; saveMode?: string; saveDir: string; effectiveSaveDir: string }
  // host→view: a phone completed pairing (POST /pair). The one-time code just
  // burned with it — views rotate the QR immediately instead of waiting for
  // the phone's uplink, so a second scan never hits a dead code.
  | { type: "paired"; name?: string }
  // 需求3: the host's LAN address set changed (Wi-Fi switch / DHCP lease) while
  // the pairing QR was cached in the panel. Views must re-fetch /qr.json (a
  // read-only GET) — this is NOT a pairing-code rotation. All fields optional
  // and advisory; older clients ignore the unknown type entirely.
  | { type: "network_changed"; host?: string; port?: number; urls?: string[] }
  | { type: "error"; code: string; message?: string };

export type ViewClientMessage =
  | { type: "capture"; note?: string }
  | { type: "select_device"; deviceId: string }
  | { type: "rename_device"; deviceId: string; name: string }
  | { type: "refresh_pairing" }
  // add-device flow: pause/resume ONLY the host→view frame fan-out. The
  // connected phone keeps streaming to the host, so captures still work.
  | { type: "set_view_paused"; on: boolean }
  // add-device flow: the next camera uplink that is NOT the active device
  // becomes active (the freshly paired phone takes the hot seat).
  | { type: "set_add_device_mode"; on: boolean };

/** Wire error body. */
export interface ErrorBody {
  error: { code: string; message: string };
}

// ── Work (Beta) domain ────────────────────────────────────────────────────────
// Session mirroring + remote control over /ws/work. Gated behind the
// workBetaEnabled app setting: when off, the endpoint refuses upgrades and the
// bridge subscribes to NOTHING — the camera receiver must stay untouched.

/**
 * A durable session event as the host records it (SessionWireEvent shape we
 * rely on). We keep the typing loose: the wire event is forwarded verbatim and
 * the phone renders defensively — unknown shapes degrade to a plain text row.
 */
export interface WorkWireEvent {
  type: string;
  seq: number;
  time: number;
  data?: unknown;
  ignorable?: boolean;
}

/** One assistant streaming frame (delta chunk of the in-flight reply). */
export interface WorkStreamFrame {
  type: "start" | "chunk" | "end";
  attemptId?: string;
  revision?: number;
  turn?: number;
  step?: number;
  index?: number;
  time?: number;
  /** Chunk payload: host passes through whatever the event carried. */
  chunk?: unknown;
  /** end frame only: why the stream ended (committed / abandoned / interrupted). */
  outcome?: unknown;
}

/** Compact row of the session list (mirrors sessionController.list() fields). */
export interface WorkSessionSummary {
  sessionId: string;
  title?: string;
  updatedAt?: number;
  running?: boolean;
  /** dsh 的「暂存会话」标记:create 后从未 turn/start 为 true(首个 turn/start
   *  才落盘)。桌面工作区树对非当前选中的 blank 行一律隐藏(App 列表同口径)。
   *  订阅 blank 目标时宿主直接回空快照(headSeq:0),不调用 readSession。 */
  blank?: boolean;
  /** Working directory of the session (grouping key on the phone). */
  cwd?: string;
  /** dsh 0.4.0+（1.3.7 起可选）: 会话所属 workspace 的 registry id（多目录
   *  workspace 的显式归属）。宿主从 workspaceRegistry 的 sessionIds 账户
   *  反查；旧 host 不下发，App 回退按 cwd 分组。 */
  workspaceId?: string;
  /** 1.2.3: the Agent preset the session was started with (dsh projection
   *  `agentPreset`: standard / ptc / minimal / cordis or a custom id).
   *  Omitted by older hosts and by list rows whose projection is missing —
   *  the App then falls back to a `session_preset_req` read. */
  preset?: string;
}

/** Semantic field a session-search excerpt came from (dsh 0.4.0
 *  `SessionSearchField`). `title` matches live on the session title itself;
 *  the others are dialogue/log content. */
export type WorkSessionSearchField =
  | "title"
  | "prompt"
  | "response"
  | "thinking"
  | "tool-call"
  | "tool-result";

/** Half-open UTF-16 range `[start, end)` inside the hit's `snippet` that
 *  matched the query (dsh 0.4.0 searchStream emits exact indexes; the App
 *  renders them directly, no client-side re-scan). */
export interface WorkSessionSearchHighlight {
  start: number;
  end: number;
}

/** One dialogue-content hit of `session_search` (1.2.5). dsh 0.4.0
 *  `searchStream` returns {sessionId, title?, field, snippet, highlights};
 *  cwd is joined from the session list so a phone row can render without a
 *  local session entry. Legacy dsh (0.3.x) `search` only returns
 *  {sessionId, snippet} — field/highlights are then omitted. */
export interface WorkSessionSearchHit {
  sessionId: string;
  title?: string;
  cwd?: string;
  /** Best-match excerpt around the query (dsh bounds it to ~160 code points). */
  snippet: string;
  /** Semantic field of the excerpt (omitted on legacy hosts). */
  field?: WorkSessionSearchField;
  /** Exact query match ranges inside `snippet` (UTF-16 code units). */
  highlights?: WorkSessionSearchHighlight[];
  /** 1.4.0: dsh journal event seq (ctx.sessionSearch SessionSearchMatch.seq).
   *  Present on within-session (`sessionId`) hits so the App can locate the
   *  exact round; absent on cross-session / legacy hits. */
  seq?: number;
  /** 1.4.0: dsh event timestamp (ms) on within-session hits. */
  time?: number;
}

/** One workspace row riding session_list.workspaces (contract A1): the desktop *  workspace-registry entity projected for phone-side grouping. `title` is
 *  optional purely as defense — the dsh side guarantees a non-empty
 *  defaultWorkspaceTitle, so real rows always carry it. */
export interface WorkWorkspaceRow {
  workspaceId: string;
  path: string;
  title?: string;
}

/** One image riding a work_send — becomes a base64 `image` part of the prompt
 *  (the host's sessionController.prompt admits it natively; mediaType must be
 *  image/jpeg or image/png to pass the attachment admission). */
export interface WorkSendImage {
  /** "image/jpeg" | "image/png" */
  mediaType: string;
  /** base64 payload, no data: prefix */
  data: string;
  name?: string;
}

/** One arbitrary file riding a work_send. Unlike images (which the host admits
 *  from inline base64), a file must first be staged by the host's own
 *  `fileUploads` service: the prompt then cites the returned receipt id and the
 *  session-controller swaps it for a durable `FileAttachmentRef`. Sending a ref
 *  directly would be rejected with FILE_NOT_STAGED. */
export interface WorkSendFile {
  /** base64 payload, no data: prefix */
  data: string;
  /** Display name only — the host sanitizes it and never treats it as a path. */
  name: string;
}

/**
 * How the phone composer should treat the text typed after a slash command
 * (1.2.3). Advisory only — the host still owns execution; the App uses it to
 * decide whether trailing text belongs to the command or is a separate prompt:
 * - `standalone`      no argument. Trailing text is NOT command input; the host
 *                     refuses it and returns a `commandPlan` split (see
 *                     work_send) instead of silently dropping the text.
 * - `parameter`       one structured argument (preset name, mode verb, ...).
 * - `commandText`     free-form text consumed by the command itself.
 * - `commandWithPrompt` the trailing text is also steered into the session as
 *                     a prompt by the command handler (e.g. `/plan <message>`).
 * - `clientAction`    the slash entry's real effect is client-side (a dialog or
 *                     download); no meaningful argument grammar.
 */
export type WorkCommandInputMode =
  | "standalone"
  | "parameter"
  | "commandText"
  | "commandWithPrompt"
  | "clientAction";

/** Slash command descriptor mirrored from the host CommandRuntime. */
export interface WorkCommandInfo {
  /** Canonical lowercase name (without the leading slash). */
  name: string;
  description?: string;
  /** Alternative spellings that also select this command (zh/en builtins). */
  aliases?: string[];
  /** Whether the command accepts composer attachments. */
  attachments?: boolean;
  /** Placeholder hint for free-form input. */
  hint?: string;
  /** Composer grammar hint (1.2.3). Absent from older hosts — the App then
   *  uses its conservative builtin fallback (only compact/export are known
   *  standalone; third-party commands remain parameter commands). */
  inputMode?: WorkCommandInputMode;
}

/**
 * One user-invocable SKILL riding `commands_list`'s ack alongside `commands`.
 * Skills live in a different dsh registry than commands (SessionSkillCatalog /
 * `skills.list`, session-addressed and cold-readable) — the desktop composer's
 * `/` menu merges both sources, which is why it lists far more entries.
 *
 * Selecting one is NOT an execution: the host inserts `/name ` as plain text
 * and `dsh-tool-skill` injects the skill body on the next turn (`agent/pre-step`).
 * The App therefore sends it as a normal prompt with `asPrompt: true`.
 */
export interface WorkSkillInfo {
  kind: "skill";
  name: string;
  description: string;
  /** dsh SkillEntry.modelInvocable; false = user-only invocation. */
  modelInvocable: boolean;
  whenToUse?: string;
}

/** @-mention candidate: file/dir path or a referenced session. */
export interface WorkMentionFile {  path: string;
  kind: "file" | "directory";
}
export interface WorkMentionSession {
  label: string;
  title?: string;
  /** Canonical `@[label](dsh-session:…)` text to insert. */
  mention: string;
}

/** One row of the work_devices presence broadcast (contract frame 1). */
export interface WorkDeviceRow {
  /** Paired device id (devices.json key); "" for loopback debug links. */
  deviceId: string;
  /**
   * Attach-time snapshot of the paired device name ("本机调试" without a
   * record). PRIMARY field (R9-05, contract settled) — consumers must read
   * this one.
   */
  name: string;
  /**
   * Legacy alias of `name` (same value). Kept for exactly ONE transition
   * release so older Apps keep rendering the device card; the NEXT release
   * drops this field — do not read it in new code.
   */
  deviceName: string;
  /** The session this device currently mirrors; null = list page / none. */
  sessionId: string | null;
  /** Working directory of that session (host cwdCache); null = unknown. */
  cwd: string | null;
  /** Host-computed: ws OPEN and lastSeenAt fresh within PRESENCE_FRESH_MS. */
  online: boolean;
  /** Last inbound heartbeat on the live connection table (per-frame — NOT
   *  the devices.json field of the same name). */
  lastSeenAt: number;
}

/**
 * Additive work-channel capabilities. The package version alone cannot prove
 * which code is loaded: a profile may still contain an older build carrying the
 * same version string. Clients use these flags to select a safe compatibility
 * path without depending on version ordering.
 */
export interface WorkHelloCapabilities {
  /** commands_list carries inputMode and standalone sends return commandPlan. */
  commandInputModes?: boolean;
  /** A cold session is resumed through sessionController before command exec. */
  coldCommandResume?: boolean;
  /** The host dedupes command retries by sessionId + requestId + line. */
  commandIdempotency?: boolean;
  /** 1.2.5: `session_search` is served — the phone may search dialogue
   *  content (user/assistant messages) across sessions without activating
   *  them. Absent on legacy hosts: the phone keeps its local title/cwd-only
   *  filter and never sends the request. */
  sessionSearch?: boolean;
  /** 1.4.0: `session_search` accepts `sessionId` for within-session search
   *  (dsh 0.4.0 ctx.sessionSearch.searchSession) and returns hits carrying
   *  `seq/time` for exact round locating + the search navigator. Absent on
   *  legacy hosts: the App falls back to scanning its loaded events locally. */
  sessionSearchWithin?: boolean;
  /** 需求5: `subagents_req` is served and `subagents` pushes are emitted. The
   *  phone only shows the subagent directory when this flag is present. */
  subagents?: boolean;
  /** 1.2.6: the host-side pending queue protocol is served (`queue_req` +
   *  `queue_state` pushes + queue_* mutations). Legacy hosts omit the flag and
   *  the phone keeps sending everything straight to the transcript. */
  queue?: boolean;
  /** 1.2.6: a paused queue can be resumed through the agent's wake hook
   *  (`queue_resume`). */
  queueResume?: boolean;
  /** 1.2.6: `queue_edit` preserves image/file attachment blocks (only the text
   *  block changes). */
  queueEditAttachments?: boolean;
  /** 1.3.8: lightweight global `interaction_alert` broadcasts reach every
   *  online connection (even when it is not subscribed to the session) so the
   *  App can fire a system notification for a new approval/question card. */
  interactionAlerts?: boolean;
  /** 1.3.8: the 5-minute phone hold no longer locks the card — a lapsed card
   *  stays answerable for the 30-minute grace window (`timedOut:true` marks it). */
  interactionGrace?: boolean;
}

/** One image referenced by a pending queue item. Metadata only — the bytes stay
 *  in the host attachment store and the phone re-reads them through
 *  `attachment_read` exactly like a durable history image. */
export interface WorkQueueImage {
  attachmentId: string;
  mediaType?: string;
  bytes?: number;
  width?: number;
  height?: number;
  name?: string;
}

/** One file referenced by a pending queue item (no bytes, no path). */
export interface WorkQueueFile {
  attachmentId: string;
  name: string;
  bytes?: number;
}

/**
 * One pending message of the subscribed session's host-side queue (dsh Agent
 * inbox mirror):
 * - `queued`   → `inbox.nextTurn`, runs after the current turn;
 * - `steering` → `inbox.nextStep` with a user source, injected at the next
 *   step boundary of the running turn.
 * Synthetic context entries (non-user source) never reach the phone.
 */
export interface WorkQueueItem {
  /** dsh message identity (`inbox.replace/remove` key). */
  id: string;
  placement: "queued" | "steering";
  /** Concatenated text blocks (the editable part). */
  text: string;
  /** Single-line summary for the dock/rows: text + `[图片]`/`[文件]` tags. */
  preview: string;
  images: WorkQueueImage[];
  files: WorkQueueFile[];
  /** `source.rpcId` — lets the App retire its optimistic row for this send. */
  requestId?: string;
  /** Host-declared editability (false would mean already handed to the model). */
  editable: boolean;
}

/** Host→phone: work channel handshake (first frame after the upgrade). */
export type WorkServerMessage =
  | { type: "work_hello"; enabled: true; version: string; capabilities?: WorkHelloCapabilities }
  // workspaces (contract A1): the desktop workspace-registry rows for
  // phone-side grouping. absent = workspace probe failed or a legacy host —
  // the phone must fall back to cwd grouping when the field is missing.
  | {
      type: "session_list";
      sessions: WorkSessionSummary[];
      workspaces?: WorkWorkspaceRow[];
      // 需求6: the ids the host's workspace domain currently holds archived —
      // the SAME set the host filters out of `sessions`. absent = the probe
      // failed or a legacy host; the phone then has no archive knowledge.
      archivedSessionIds?: string[];
    }
  // the host command registry changed — drop any phone-side command cache
  | { type: "commands_changed" }
  // 1.2.5: answer to `session_search` — dialogue-content hits across sessions.
  // One item per session (best match), capped by the host's own search limit
  // (dsh SESSION_SEARCH_RESULT_LIMIT = 20 for the first page; expanded=true
  // opens dsh's larger bounded window, up to searchExpandedLimit = 100).
  // title/cwd are host-joined from the session list so the phone can render
  // rows for sessions it never opened.
  // unavailable=true = no usable full-text index: the deployment's dsh doesn't
  // mount/disable `ctx.sessionSearch` (dsh 0.4.0 done.available === false), the
  // legacy provider rejected search, or the host is older. The phone falls back
  // to local title/cwd filtering (and shows a hint when the query was sent).
  // available/complete/indexState mirror dsh 0.4.0 searchStream's terminal
  // `done` frame: complete=false means the index is still catching up (partial
  // results), indexState = indexing/settled/failed. expanded/continuation echo
  // the paging request (absence = first page).
  | {
      type: "session_search_result";
      reqId: string;
      query: string;
      items: WorkSessionSearchHit[];
      hasMore: boolean;
      unavailable?: true;
      error?: string;
      available?: boolean;
      complete?: boolean;
      indexState?: "indexing" | "settled" | "failed";
      expanded?: true;
      continuation?: true;
      /** 1.4.0: echoed when this result answers a within-session search
       *  (`session_search.sessionId`). */
      sessionId?: string;
      within?: true;
    }
  // 1.2.6: host-side pending queue snapshot for the subscribed session. Pushed
  // on subscribe (an empty queue is a deliberate clear, so it is pushed too),
  // after every queue mutation, and whenever the agent's inbox changes
  // (debounced). `revision` is host-monotonic per session — the phone drops a
  // frame whose revision is older than the one it already holds. `paused` =
  // queued turns exist while the agent is NOT running (an interrupted turn
  // kept its inbox; an explicit `queue_resume` continues them).
  | {
      type: "queue_state";
      sessionId: string;
      items: WorkQueueItem[];
      paused: boolean;
      running: boolean;
      revision?: number;
    }
  // 1.2.3 tail handoff: the turn's `turn/end` record is now durable. The App
  // uses this as a SECOND, late tail-refresh trigger (the stream `end` one
  // fires before turn/end lands, so a single fetch could miss it and leave
  // the last answer folded under「执行中…」until a full re-subscribe). Not a
  // foldable event — the App must NOT add endSeq to its seen-seq set; the
  // subsequent history_page/snapshot delivers the real records.
  | { type: "session_tail_done"; sessionId: string; turn?: number; endSeq?: number }
  // 1.2.3: the Agent preset of the subscribed session (sent on subscribe).
  // preset id = standard / ptc / minimal / cordis or a custom roster id; the
  // App maps built-ins to their Chinese names locally.
  | { type: "session_preset"; sessionId: string; preset: string }
  // 需求6: emitted IMMEDIATELY after the subscribe ack and BEFORE the possibly
  // multi-second readSession — the App flips its loading copy to「电脑端正在
  // 读取会话」instead of sitting on a generic spinner. reqId echoes the
  // subscribe's reqId. Exactly one per subscription, followed by one or more
  // session_snapshot frames.
  | { type: "session_snapshot_begin"; sessionId: string; reqId?: string }  // full or incremental baseline for the subscribed session (events in order).
  // A >8MB baseline splits across several of these frames on EVENT boundaries
  // (same type, merge-by-seq is idempotent) — never a byte-cut frame.
  // 需求6 cache-reconciliation metadata (ALL optional — older Apps ignore):
  // kind "full"|"delta"; headSeq = the session's unfiltered last seq (the
  // phone reconciles its cached head with >=, NOT equality — events the host
  // filters out can occupy the head slot); sinceRequested echoes the
  // subscribe's sinceSeq; anchor {seq,type,time} = the event at
  // seq==sinceSeq (delta seam check); reset:true = the phone must DROP its
  // cache and replay `events` verbatim (anchor lost, or the phone's head ran
  // past headSeq); chunkIndex/chunkTotal are 1-based split-frame counters;
  // done:true marks the LAST frame (withheld while hasMore — the degraded
  // readHistory fallback keeps paging); eventTotal/bytesTotal count the
  // post-sinceSeq baseline (bytesTotal is a JSON-length approximation);
  // reqId echoes the subscribe's reqId.
  | {
      type: "session_snapshot";
      sessionId: string;
      events: WorkWireEvent[];
      lastSeq: number;
      hasMore: boolean;
      kind?: "full" | "delta";
      headSeq?: number;
      sinceRequested?: number;
      anchor?: { seq: number; type: string; time: number };
      reset?: true;
      chunkIndex?: number;
      chunkTotal?: number;
      done?: boolean;
      eventTotal?: number;
      bytesTotal?: number;
      reqId?: string;
    }
  | { type: "session_event"; sessionId: string; event: WorkWireEvent }
  | { type: "stream_frame"; sessionId: string; frame: WorkStreamFrame }
  | { type: "session_state"; sessionId: string; running: boolean; status?: string }
  // approval visibility (Beta phase 1: read-only — the desktop still answers).
  // interactionIds (contract 4): the host-side ids of live interactive cards
  // for this session — the phone reconciles pendingRequests against them so a
  // lost approval_resolved self-heals within one poll period. Empty array =
  // no card is pending (a deliberate clear, unlike an absent field).
  // pending rows (需求4): live interactive cards carry their real frame fields
  // with answerable:true and expiresAt (mint + the 5-min hold); lapsed cards
  // replay answerable:false with expiresAt at the end of the 30-min retention;
  // the state().pendingInput kind mirror is the bare fallback (answerable
  // absent). Everything beyond `id` is optional — older Apps ignore extras.
  | {
      type: "approval_state";
      sessionId: string;
      pending: {
        id: string;
        kind?: "approval" | "question";
        toolName?: string;
        callId?: string;
        reason?: string;
        displayReason?: string;
        questionCount?: number;
        answerable?: boolean;
        /** 1.3.8: the 5-minute phone hold has passed but the card is STILL
         *  answerable during the 30-minute grace window (before the final
         *  cutoff / desktop settle). Absent or false = inside the normal hold. */
        timedOut?: boolean;
        expiresAt?: number;
      }[];
      interactionIds?: string[];
    }
  // device presence list (contract 1): broadcast on attach/close/subscribe
  // flips + a 10s presence timer; `online` is host-computed (25s window)
  | { type: "work_devices"; devices: WorkDeviceRow[] }
  // 需求5: subagent directory snapshot for a session. Pushed (debounced) after
  // subagent/start|end and child agent/status flips, and returned as the ack
  // data of `subagents_req`. All row fields optional so an older host/app pair
  // still renders something; unknown to older Apps, which ignore the type.
  | { type: "subagents"; sessionId: string; subagents: WorkSubagentRow[]; parentAvailable?: boolean }
  // the session became writable again (desktop tap or phone unarchive) — the
  // phone clears its archived banner (contract 2)
  | { type: "session_unarchived"; sessionId: string }
  // interactive approval/question card (Beta phase 2): full payload forwarded
  // the moment the host's waterfall hands the request to every answerer —
  // whichever end answers FIRST wins (waterfall semantics), the other end's
  // card is torn down by approval_resolved
  | {
      type: "approval_request";
      sessionId: string;
      id: string;
      kind: "approval" | "question";
      toolName?: string;
      callId?: string;
      reason?: string;
      displayReason?: string;
      /** question kind only: the model's prompts (single/multi select etc.) */
      questions?: WorkQuestionItem[];
      // 需求4: false ONLY on a replayed card whose answer window lapsed and the
      // final cutoff has passed (expiredInteractions replay) — the App must
      // render it read-only; the host refuses any answer for that id. Absent
      // (or true) = a live card, answerable as usual (1.3.8: a card whose
      // 5-minute hold passed is still answerable and carries timedOut:true).
      answerable?: boolean;
      /** 1.3.8: the 5-minute hold passed — still answerable during the
       *  30-minute grace window; the App shows a warning + confirm before send. */
      timedOut?: boolean;
    }
  // the request was settled (either end): phone tears down its card
  | { type: "approval_resolved"; sessionId: string; id: string; outcome?: string }
  // 1.3.8: lightweight GLOBAL alert (sent to every online connection, even
  // ones not subscribed to this session) so the App can fire a system
  // notification. Deliberately carries no question text / tool args.
  | {
      type: "interaction_alert";
      sessionId: string;
      id: string;
      kind: "approval" | "question";
      toolName?: string;
      questionCount?: number;
      createdAt: number;
      expiresAt: number;
      timedOut?: boolean;
    }
  // 1.3.8: the alerted card is no longer answerable (settled / aborted /
  // final cutoff). Sent globally so every device clears its notification.
  | { type: "interaction_alert_resolved"; sessionId: string; id: string; outcome?: string }
  // the session was archived on the desktop while the phone sat in it — the
  // phone shows a persistent banner; sends get rejected with the same reason
  | { type: "session_archived"; sessionId: string }
  // a session's model selection changed (phone A switched, or the desktop
  // did) — subscribers re-render their model chip; the initiator also gets
  // its work_ack with the authoritative catalog
  | { type: "model_changed"; sessionId: string; provider: string; model: string; reasoningEffort?: string }
  // a session's permission preset changed (phone switched it via /permission,
  // or the desktop did) — subscribers re-render their permission card;
  // permission = the preset key (read-only/workspace-write/danger-full-access/
  // auto) or "custom" when no preset matches the effective knobs
  | { type: "permission_changed"; sessionId: string; permission: string }
  // receipt for any phone→host request (reqId echoed)
  | { type: "work_ack"; reqId: string; ok: boolean; reason?: string; data?: unknown }
  | { type: "error"; code: string; message?: string }
  | { type: "pong" };

/**
 * Session statistics for the App's 会话设置「上下文」card (1.2.1).
 *
 * The numbers are folded from dsh's OWN session projections — never
 * re-derived here — via `sessionController.projections({sessionId})`:
 * - `contextPressure` (dsh-token-meter): provider-reported prompt size of the
 *   latest request + route capacity. The desktop ContextMeter renders
 *   `projectedTokens ?? pressureTokens` over `contextWindow`; `projectedTokens`
 *   reprices the surface delta since the usage sample, so it is preferred
 *   (compaction-aware).
 * - `tokenUsage` (dsh-token-meter): whole-log disjoint buckets. Cache hit =
 *   cacheReadTokens / (uncachedInputTokens + cacheReadTokens + cacheWriteTokens).
 * - `sessionStats` (dsh-session-stats): whole-log turn/step counts and wall
 *   times; decode throughput = decodeTokens / (decodeMs / 1000), matching the
 *   desktop pills' readout.
 *
 * EVERY field is optional: a host without the projections, a cold session
 * whose provider never reported usage, or a migration-required projection
 * read all answer with a subset. The App renders "—" per missing group
 * instead of inventing zeros.
 */
export interface WorkSessionStats {
  // contextPressure projection
  contextWindow?: number;
  pressureTokens?: number;
  projectedTokens?: number;
  // tokenUsage projection (whole-log, disjoint prompt-side buckets)
  uncachedInputTokens?: number;
  outputTokens?: number;
  cacheReadTokens?: number;
  cacheWriteTokens?: number;
  // sessionStats projection (whole-log)
  turns?: number;
  steps?: number;
  llmMs?: number;
  toolMs?: number;
  ttftMs?: number;
  ttftSteps?: number;
  decodeMs?: number;
  decodeTokens?: number;
}

/**
 * 需求5: one direct child of the subscribed session, as served by the host's
 * `subagents` service (`listChildren`). Only the fields the phone renders are
 * carried; `running` is host-refined through `agents.get(id).status` because
 * `activity: "running"` alone only means the child session is alive.
 */
export interface WorkSubagentRow {
  id: string;
  label?: string;
  mode?: "one-shot" | "continuable";
  running?: boolean;
  activity?: "running" | "inactive";
  hasChildren?: boolean;
}

/** Phone→host work requests. Everything is client-triggered (AGENTS.md #22). */
export type WorkClientMessage =
  | { type: "ping" }
  | { type: "session_list_req"; reqId: string }
  // 1.2.5: dialogue-content search across sessions (dsh 0.4.0 searchStream:
  // titles + user prompts + assistant responses + thinking + tool calls, read
  // from dsh's own disposable FTS index; never activates a matching cold
  // session). The host cancels a client's previous in-flight search when a
  // newer one arrives. Paging (dsh 0.4.0): expanded=true requests the larger
  // bounded window (100), seen skips already-delivered session ids,
  // continuation marks a later page/retry of the same query.
  // 1.4.0: sessionId = within-session search (the phone's search navigator).
  // Uses dsh 0.4.0 ctx.sessionSearch.searchSession; hits carry exact event
  // seq/time and are returned sorted by (seq, field). Omitted = cross-session.
  | {
      type: "session_search";
      reqId: string;
      query: string;
      expanded?: boolean;
      seen?: string[];
      continuation?: boolean;
      sessionId?: string;
    }
  // subscribe / unsubscribe (empty sessionId = unsubscribe, normalized to null
  // on the host). sinceSeq (contract 3, optional): the snapshot baseline is
  // filtered to seq > sinceSeq — a phone that already holds durable rows
  // re-subscribes incrementally; omitting it (older clients) = full snapshot.
  | { type: "session_subscribe"; reqId: string; sessionId: string; sinceSeq?: number }
  // mint a blank session (cwd XOR workspaceId — dsh rejects both); the group
  // "+" button passes the group's representative cwd so the session lands in
  // the same phone-side grouping bucket. preset (1.2.3) = the Agent preset
  // chosen in the phone's mode sheet (standard/ptc/minimal/cordis or a custom
  // roster id); omitted = the host's default preset.
  | { type: "session_create"; reqId: string; cwd?: string; workspaceId?: string; preset?: string }
  // fork (desktop turn-tail parity): duplicate the session's event prefix up
  // to and INCLUDING atSeq into a new session. Omitting atSeq forks from the
  // latest completed turn. title = the source's display title, used for the
  // desktop-style "标题 (1)" increment rename of the child (best-effort).
  | { type: "session_fork"; reqId: string; sessionId: string; atSeq?: number; title?: string }
  // archive / unarchive (workspaceController parity with the desktop's list
  // context menu). Archiving a running session without stopActivity is
  // rejected by the host (workspace/session-active) — surfaced via ack reason.
  | { type: "session_archive"; reqId: string; sessionId: string; unarchive?: boolean; stopActivity?: boolean }
  // sinceSeq (same shape as session_subscribe's, contract 3): turn-tail
  // refreshes pass the phone's newest durable seq so the host returns ONLY
  // the newly added events instead of the full 40-row window; omitted (older
  // clients) = full window as before. beforeSeq keeps its paging meaning.
  | { type: "history_page"; reqId: string; sessionId: string; beforeSeq?: number; maxMessages?: number; sinceSeq?: number }
  | { type: "work_send"; reqId: string; sessionId: string; requestId: string; text: string; mode?: "queue" | "steer"; images?: WorkSendImage[]; files?: WorkSendFile[];
      // true = send the text as a normal prompt even if it starts with "/".
      // Used by the App when the user picked a SKILL from the slash menu:
      // skills are prompt text (dsh-tool-skill injects the body on the next
      // turn), not commands — routing them through commands.execute() would
      // fail with "未知命令". Omitted/false keeps the old command semantics.
      asPrompt?: boolean;
      // opaque client-side correlation id for one split send group (1.2.3):
      // a standalone command plus the prompt the phone sends right after it
      // carry the same value so the App can group their optimistic rows. The
      // host never dedupes or routes on it (work_send idempotency stays
      // requestId-based) and only echoes it in the ack data.
      clientGroupId?: string;
      // optional local timeline metadata (1.2.3); host ignores both. ordinal 0
      // is the command/skill bubble, 1 its trailing ordinary prompt.
      clientOrdinal?: number;
      slashKind?: "command" | "skill" }
  | { type: "work_cancel"; reqId: string; sessionId: string }
  // ---- 1.2.6: host-side pending queue -------------------------------------
  // Pull the current pending queue (the subscribe-time push is best-effort, a
  // lost frame would otherwise leave the dock stale until the next mutation).
  // Requires an active subscription to sessionId on THIS connection. The ack
  // follows a unicast queue_state frame.
  | { type: "queue_req"; reqId: string; sessionId: string }
  // Edit one still-pending message's TEXT. Attachment blocks (images/files)
  // are preserved; the host replaces the first text block in place (or adds
  // one when the message had none). Whitespace-only text is rejected.
  | { type: "queue_edit"; reqId: string; sessionId: string; itemId: string; text: string }
  // Cancel one still-pending message (both queued and steering placements).
  | { type: "queue_remove"; reqId: string; sessionId: string; itemId: string }
  // Send one queued message NOW: a steering item is already on its way
  // (ok with data.alreadySending), a running agent gets it steered into the
  // current turn, an idle/paused agent gets it prepended to next-turn and the
  // driver woken.
  | { type: "queue_send_now"; reqId: string; sessionId: string; itemId: string }
  // Continue a paused queue (turns interrupted on purpose keep their inbox and
  // the driver no longer drains it). Empty next-turn answers ok with
  // data.empty=true.
  | { type: "queue_resume"; reqId: string; sessionId: string }
  // sessionId (optional): when present the ack's data.current carries the
  // session's effective model selection ({provider, model, reasoningEffort?},
  // modelSelection projection's next ?? lastUsed) merged into the catalog
  | { type: "model_catalog_req"; reqId: string; sessionId?: string }
  | { type: "work_select_model"; reqId: string; sessionId: string; provider: string; model: string; reasoningEffort?: string }
  // permission-card pull (需求2): the catalog + the session's current preset.
  // options are host-authoritative (dsh-permission-presets catalog), so the
  // App renders exactly what the /permission command accepts — never a
  // client-side enum (the tier list is deployment-configurable + live "auto").
  | { type: "permission_catalog_req"; reqId: string; sessionId: string }
  // session-statistics pull (1.2.1): the ack's data IS a WorkSessionStats
  // (every field optional). Read-only; an older host has no handler and never
  // acks, so the App must prefetch in the background and let the sheet open
  // regardless (same doctrine as permission_catalog_req).
  | { type: "session_stats_req"; reqId: string; sessionId: string }
  // 需求5: direct-child subagent directory for the subscribed session. The
  // ack's data is `{ subagents: WorkSubagentRow[], parentAvailable?: boolean }`.
  // Read-only; requires the client to be subscribed to the same sessionId.
  // Older hosts have no handler and never ack — the phone degrades silently.
  | { type: "subagents_req"; reqId: string; sessionId: string }
  // Agent-preset read (1.2.3): the session's current preset id, used by the
  // settings sheet title「会话设置（PTC 模式）」. Read-only projection read;
  // an older host has no handler and never acks, so the App falls back to the
  // preset carried by session_list rows / its own create-time memory.
  | { type: "session_preset_req"; reqId: string; sessionId: string }
  // switch the session's permission preset. name MUST be one of the
  // permission_catalog_req options' value (host whitelist-matches); the host
  // writes it through the SAME /permission <preset> command path the desktop
  // uses, so the switch leaves a command-log trace.
  | { type: "work_select_permission"; reqId: string; sessionId: string; permission: string }
  // slash-command directory for the session (agent-scoped view when available)
  | { type: "commands_list"; reqId: string; sessionId: string }
  // @-mention candidates for the composer (files under cwd + sessions)
  | { type: "mention_query"; reqId: string; sessionId: string; query: string }
  | { type: "file_list"; reqId: string; sessionId: string; path: string }
  | { type: "file_read"; reqId: string; sessionId: string; path: string; offsetBytes?: number; lengthBytes?: number }
  // 1.2.2: recursive filename search under the session cwd. Powers the file
  // sheet's search bar AND the "download all / update stale" batches: an empty
  // query walks the whole workspace (bounded by limit/truncated) so the App can
  // diff every file against its download index in one round-trip. Results are
  // files only (directories are traversal nodes, not actionable rows).
  | { type: "file_search"; reqId: string; sessionId: string; query: string; path?: string; limit?: number }
  // ---- 1.2.0: durable attachment byte read -------------------------------
  // A durable user/message carries image blocks as `{type:'image',
  // attachment:{attachmentId,mediaType,bytes,width,height,name}}` — metadata
  // only, no pixels (dsh keeps the bytes in its content-addressed store and the
  // desktop re-reads them through sessionController.attachment). The phone had
  // no such通道, so every historical image fell back to a name-only grey card.
  // This request closes exactly that one hop: the App sends the ref it already
  // has from the journal, the host calls `sc.attachment` and returns base64.
  // ref is passed through verbatim (host re-verifies id/format/size/dimensions).
  | { type: "attachment_read"; reqId: string; sessionId: string; attachment: Record<string, unknown> }
  // line-count summary for one turn's workspace/changes announcement (the
  // "edited N files +X -Y" card; git-numstat parity with the desktop UI)
  | { type: "changes_summary"; reqId: string; sessionId: string; seq: number }
  // calibration helper (read-only host introspection, same beta gate)
  | { type: "debug_probe"; reqId: string }
  | { type: "debug_call"; reqId: string; service: string; method: string; args: unknown[] }
  // answer an interactive approval card: exactly the two real user outcomes —
  // never fabricated 'cancelled'/'unavailable' (those are host-internal)
  | { type: "approval_answer"; reqId: string; sessionId: string; id: string; outcome: "allowed-once" | "rejected" }
  // answer a question card: one entry per question id; selected = option
  // labels (empty + custom text = free-form reply)
  | { type: "question_answer"; reqId: string; sessionId: string; id: string; answers: { id: string; selected: string[]; custom?: string }[] }
  // 需求4: explicit pull for the interactive card list — a phone subscribing
  // AFTER the desktop raised the approval/question asks for what it missed.
  // The host replays the approval_request frames (live verbatim, lapsed with
  // answerable:false), sends an approval_state snapshot, then acks
  // ok:true with data.count (live + lapsed cards for that session). Requires
  // an active subscription to that session on THIS connection; older Apps
  // never send this message.
  | { type: "pending_interactions_req"; reqId: string; sessionId: string }
  // delete a workspace REGISTRY entry from the phone (session_archive parity
  // with the desktop's list context menu "删除工作区", locales.ts:59).
  // REGISTRY-ONLY semantics: only the registry record is removed — the
  // directory on disk and every session inside it are kept. workspaceId is
  // the same identifier carried by WorkWorkspaceRow.workspaceId above.
  // Client-triggered only: the App fires this from an explicit group-header
  // button click PLUS a confirm dialog, never automatically (AGENTS.md #22).
  | { type: "work_delete_workspace"; reqId: string; workspaceId: string }
  // rename a workspace REGISTRY entry from the phone — parity with the desktop
  // context menu "重命名工作区" (workspaceController.rename, title only).
  // The registry row is the same entity WorkWorkspaceRow projects; this never
  // renames a session. Validation mirrors dsh: trim + non-blank + exact-unique
  // across workspaces (dsh has no length/charset limit — do not invent one).
  // Fired from an explicit long-press on the group header, never automatically.
  | { type: "work_rename_workspace"; reqId: string; workspaceId: string; title: string }
  // 1.2.7: rename a SESSION from the phone — parity with the desktop context
  // menu "重命名". Forwarded to the host's sessionController.rename
  // ({sessionId, title}), which resolves the agent first (a cold session is
  // revived), normalizes the title and appends a durable `session/title`
  // event with source=user (it also pins the title against automatic
  // regeneration). Empty/blank titles raise `session/title-invalid`; sessions
  // have NO uniqueness rule (unlike workspaces). Fired from an explicit long
  // press + dialog, never automatically (AGENTS.md #22).
  | { type: "work_rename_session"; reqId: string; sessionId: string; title: string };

/** One selectable permission tier inside the permission card (需求2). */
export interface WorkPermissionOption {
  /** preset key fed verbatim to work_select_permission (host whitelist). */
  value: string;
  /** user-facing label (preset display name, or the key when unlabeled). */
  name: string;
  description?: string;
}

/** The permission card's authoritative state (permission_catalog_req ack data). */
export interface PermissionSnapshot {
  options: WorkPermissionOption[];
  /** current preset key, or "custom" when no preset matches the knobs. */
  current: string;
  /** default preset for FUTURE sessions (process-level, not this session's). */
  defaultPreset?: string;
  /** false = the /permission write path is unavailable (cold session or the
   *  presets service is absent) — the card renders read-only. */
  writable: boolean;
}

/** One prompt inside a question card (desktop AskUserQuestionItem parity). */
export interface WorkQuestionItem {
  id: string;
  question: string;
  detail?: string;
  header?: string;
  multiSelect?: boolean;
  options?: { label: string; description?: string }[];
}

export const ERROR_CODES = {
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
  INTERNAL: "INTERNAL",
} as const;
