import { randomUUID } from "node:crypto";
import type { WebSocket } from "ws";
import type { AdmittedImage, CameraControl, CameraStateOutcome, LensConfig, LensStateOutcome, TorchStateOutcome, ViewClientMessage, ViewServerMessage, ZoomOutcome } from "../types.js";

/** Per-device camera uplink state; multiple phones coexist without kicking. */
interface CamState {
  ws: WebSocket;
  name: string;
  meta: { width?: number; height?: number; fps?: number; rotation?: number; appVersion?: string };
  /**
   * The phone has stated its identity on THIS connection (a version-bearing
   * app_info, or any hello). A reconnect resets meta={}, and appVersion rides
   * the hello/app_info — until one lands, a version-gate check CANNOT know the
   * build and must not misreport "app too old" for a current phone.
   */
  helloSeen: boolean;
  lastFrame: Buffer | null;
  lastFrameAt: number;
  /** Any inbound traffic (frame, control, ws-pong) — drives the dead-link watchdog. */
  lastSeenAt: number;
  frameCount: number;
  windowStart: number;
  measuredFps: number;
}

/**
 * One in-flight capture request. Normal requests only track the note; model-
 * initiated (direct) ones also carry the settle callbacks the tool awaits.
 */
interface PendingCapture {
  note?: string;
  requestedAt: number;
  /** true = model-initiated (phone_take_photo): photo goes to the model, not the capture mode. */
  direct?: boolean;
  /** direct only: called once the uploaded photo is admitted. */
  onImage?: (admitted: AdmittedImage) => void;
  /** direct only: called when the phone declines/fails or the request times out. */
  onFail?: (reason: string) => void;
}

/**
 * A camera uplink with NO inbound traffic for this long is presumed half-open
 * (phone switched wifi / laptop slept mid-link): the OS keeps the socket
 * "open" without a FIN, so we evict it ourselves. Generous vs the phone's own
 * 30s app-level silence limit so the phone normally tears down first.
 */
const CAM_SILENCE_MS = 60_000;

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
const ABANDON_DIRECT_TTL_MS = 5 * 60_000;

/**
 * Panel flash is user-facing: map the phone's raw capture_result status/detail
 * (see reportCapture on the app side) into plain Chinese instead of leaking
 * wire strings like "phone reported declined: throttled".
 */
function captureDeclineText(status?: string, detail?: string): string {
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
function versionAtLeast(v: string | undefined, need: string): boolean {
  if (!v) return false;
  const seg = (s: string): number => {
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
const PREVIEW_STALL_MS = 3_000;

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
const OFFLINE_SILENCE_MS = 25_000;

/**
 * The viewfinder hub: MULTIPLE camera uplinks (one per phone, keyed by
 * deviceId), N loopback view downlinks. The "active" device is auto-selected
 * as the last one to send a frame; the view side can switch it via
 * `select_device`. Only the active device's frames are fanned out — a second
 * phone connecting no longer kicks the first, so several paired phones coexist
 * and the user picks which one to watch / shoot from.
 */
export class ViewHub {
  private cameras = new Map<string, CamState>();
  private activeDeviceId: string | null = null;
  /**
   * The device the flow last settled on EXPLICITLY: picked in the view,
   * claimed from a phone, or simply the first to come online. When that
   * device drops and a fallback takes over, detach does NOT clear this — so
   * the preferred phone reconnecting (network blip, host reboot, delayed
   * wifi join) takes its hot seat back instead of being parked as "another
   * device is using the preview". Any explicit switch updates it.
   */
  private preferredDeviceId: string | null = null;
  private views = new Set<WebSocket>();
  /** captureId → { note, requestedAt } until the matching upload lands or timeout. */
  private pendingCaptures = new Map<string, PendingCapture>();
  private readonly captureTimeoutMs = 60_000;
  /** reqId → settle callback for in-flight camera_idle/camera_resume requests. */
  private cameraStateWaiters = new Map<string, { deviceId: string; settle: (r: CameraStateOutcome) => void }>();
  /** reqId → settle callback for in-flight camera_zoom requests (set/step/query). */
  private zoomWaiters = new Map<string, { deviceId: string; settle: (r: ZoomOutcome) => void }>();
  /** reqId → settle callback for in-flight camera_lens requests (switch/query). */
  private lensWaiters = new Map<string, { deviceId: string; settle: (r: LensStateOutcome) => void }>();
  /** reqId → settle callback for in-flight camera_torch requests (on/off/query). */
  private torchWaiters = new Map<string, { deviceId: string; settle: (r: TorchStateOutcome) => void }>();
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
  private previewState: "on" | "off" | "offline" = "off";
  private stallTimer: ReturnType<typeof setInterval> | null = null;
  /**
   * Host→view binary fan-out is paused (the web UI is pairing a SECOND phone
   * and must keep the QR card visible). ONLY the preview stops: ingestFrame
   * still refreshes lastFrame/lastFrameAt/fps, so the active phone's socket,
   * capture injection and the devices list stay untouched. The flag is
   * hub-wide, not per-view (every window sees the same stream_paused).
   */
  private viewPaused = false;
  /**
   * The view is in its add-device flow. The next camera uplink that is NOT
   * the active device becomes the active one (the freshly paired phone takes
   * the hot seat); a reconnect of the SAME active phone must not clear it.
   */
  private addDeviceMode = false;

  constructor(
    private readonly config: LensConfig,
    private readonly log: (level: "info" | "warn", msg: string) => void,
  ) {
    this.stallTimer = setInterval(() => this.checkPreviewStall(), 1_000);
  }

  /** Stop the stall watchdog (server dispose). */
  dispose(): void {
    if (this.stallTimer) clearInterval(this.stallTimer);
    this.stallTimer = null;
    // settle any in-flight model-tool requests so their promises don't dangle
    for (const [id, waiter] of this.cameraStateWaiters) {
      waiter.settle({ ok: false, reason: "接收端服务已停止" });
      this.cameraStateWaiters.delete(id);
    }
    for (const [id, waiter] of this.zoomWaiters) {
      waiter.settle({ ok: false, reason: "接收端服务已停止" });
      this.zoomWaiters.delete(id);
    }
    for (const [id, waiter] of this.lensWaiters) {
      waiter.settle({ ok: false, reason: "接收端服务已停止" });
      this.lensWaiters.delete(id);
    }
    for (const [id, waiter] of this.torchWaiters) {
      waiter.settle({ ok: false, reason: "接收端服务已停止" });
      this.torchWaiters.delete(id);
    }
    for (const [id, p] of this.pendingCaptures) {
      p.onFail?.("接收端服务已停止");
      this.pendingCaptures.delete(id);
    }
    // late-photo guard entries: the server is going away, nothing to keep —
    // without this the map lingers until the instance is dropped entirely
    this.abandonedDirect.clear();
  }

  // ── camera side ───────────────────────────────────────────────────────────

  attachCamera(deviceId: string, ws: WebSocket, name: string): void {
    // remember the hot seat BEFORE kicking a previous ws for this deviceId:
    // detachCamera clears activeDeviceId, and a reconnect of the SAME active
    // phone must not look like "a different device appeared" (add-device mode)
    const wasActive = this.activeDeviceId === deviceId;
    const prev = this.cameras.get(deviceId);
    if (prev) {
      this.log("warn", `camera re-attach: kicking previous ws for ${deviceId.slice(0, 8)}`);
      try {
        prev.ws.close(1000, "new-instance");
      } catch {}
      this.cameras.delete(deviceId);
    }
    const cam: CamState = { ws, name, meta: {}, helloSeen: false, lastFrame: null, lastFrameAt: 0, lastSeenAt: Date.now(), frameCount: 0, windowStart: Date.now(), measuredFps: 0 };
    this.cameras.set(deviceId, cam);
    if (this.addDeviceMode && !wasActive && deviceId !== this.activeDeviceId) {
      // add-device flow: the phone that just completed pairing takes over as
      // the active device and the paused preview resumes on IT. A reconnect
      // of the SAME active phone must NOT clear the mode — the user may still
      // be waiting for the new phone to scan.
      this.selectDevice(deviceId);
      this.addDeviceMode = false;
      this.setViewPaused(false);
    }
    if (this.activeDeviceId === null) {
      this.activeDeviceId = deviceId;
      this.preferredDeviceId = deviceId;
    } else if (this.preferredDeviceId === deviceId && this.activeDeviceId !== deviceId) {
      // the preferred phone is back and a fallback currently holds the hot
      // seat it only got because the preferred one dropped — hand it back
      this.selectDevice(deviceId);
    }
    // only the ACTIVE device streams to the PC; others pause immediately
    if (this.activeDeviceId === deviceId) this.sendControl(deviceId, { type: "resume_preview" });
    else this.sendControl(deviceId, { type: "pause_preview" });
    this.log("info", `camera uplink: ${name} (${deviceId.slice(0, 8)})`);

    ws.on("close", (code, reason) => {
      this.log("warn", `camera ws closed: code=${code} reason=${reason.toString("utf8") || "-"} (${name} ${deviceId.slice(0, 8)})`);
      if (this.cameras.get(deviceId)?.ws === ws) this.detachCamera(deviceId);
    });
    // ws contract (same as attachView): without an error listener a malformed
    // frame (e.g. a buggy phone sending a full-res JPEG past maxPayload)
    // throws out of the EventEmitter and can kill the host process
    ws.on("error", (err) => {
      this.log("warn", `camera ws error: ${String(err)} (${name} ${deviceId.slice(0, 8)})`);
    });
    ws.on("pong", () => {
      // identity guard (same as close): a replaced uplink's late pong must not
      // refresh the NEW connection's watchdog timestamp
      const c = this.cameras.get(deviceId);
      if (c?.ws !== ws) return;
      c.lastSeenAt = Date.now();
    });
    ws.on("message", (data, isBinary) => {
      // identity guard (same as close): stale traffic from a replaced uplink
      // must not refresh liveness, inject frames, or run controls into the
      // state of the connection that owns this deviceId now
      const c = this.cameras.get(deviceId);
      if (c?.ws !== ws) return;
      c.lastSeenAt = Date.now();
      if (isBinary) {
        this.ingestFrame(deviceId, data as Buffer);
        return;
      }
      this.onCameraControl(deviceId, safeJson(data.toString()));
    });
    // greet the new device to views
    this.broadcastDevices();
  }

  detachCamera(deviceId: string): void {
    const cam = this.cameras.get(deviceId);
    this.log("warn", `detachCamera(${deviceId.slice(0, 8)}) had-camera=${!!cam}`);
    if (cam) this.cameras.delete(deviceId);
    // the phone is GONE: any camera_idle/resume waiter aimed at it can never
    // get a receipt — settle now with the real cause instead of the 8s timer
    for (const [id, waiter] of this.cameraStateWaiters) {
      if (waiter.deviceId === deviceId) {
        waiter.settle({ ok: false, reason: "手机已断开连接" });
        this.cameraStateWaiters.delete(id);
      }
    }
    for (const [id, waiter] of this.zoomWaiters) {
      if (waiter.deviceId === deviceId) {
        waiter.settle({ ok: false, reason: "手机已断开连接" });
        this.zoomWaiters.delete(id);
      }
    }
    for (const [id, waiter] of this.lensWaiters) {
      if (waiter.deviceId === deviceId) {
        waiter.settle({ ok: false, reason: "手机已断开连接" });
        this.lensWaiters.delete(id);
      }
    }
    for (const [id, waiter] of this.torchWaiters) {
      if (waiter.deviceId === deviceId) {
        waiter.settle({ ok: false, reason: "手机已断开连接" });
        this.torchWaiters.delete(id);
      }
    }
    if (this.activeDeviceId === deviceId) {
      const next = [...this.cameras.keys()].at(-1) ?? null;
      this.activeDeviceId = next;
      if (next) this.sendControl(next, { type: "resume_preview" });
      this.pushActiveFrameToViews();
    }
    this.broadcastDevices();
  }

  detachAll(): void {
    for (const cam of this.cameras.values()) {
      try {
        cam.ws.close(1000, "server-dispose");
      } catch {}
    }
    this.cameras.clear();
    this.activeDeviceId = null;
    this.broadcastDevices();
  }

  pingAll(): void {
    const now = Date.now();
    for (const [deviceId, cam] of this.cameras) {
      if (cam.ws.readyState !== cam.ws.OPEN) continue;
      if (now - cam.lastSeenAt > CAM_SILENCE_MS) {
        // No frames, no controls, no ws-pong: the phone is gone without a
        // FIN (wifi hop). Terminate — the close handler detaches and the
        // devices list tells the truth again. The phone's own 30s app-level
        // watchdog normally tears its side down first.
        this.log("warn", `camera uplink silent >${CAM_SILENCE_MS}ms — terminating ${deviceId.slice(0, 8)}`);
        cam.ws.terminate();
        continue;
      }
      cam.ws.ping();
    }
  }

  /** Device ids with a live camera uplink right now (for /status truth). */
  onlineDeviceIds(): Set<string> {
    const ids = new Set<string>();
    for (const [deviceId, cam] of this.cameras) {
      if (cam.ws.readyState === cam.ws.OPEN) ids.add(deviceId);
    }
    return ids;
  }

  private onCameraControl(deviceId: string, msg: CameraControl | null): void {
    if (!msg) return;
    const cam = this.cameras.get(deviceId);
    if (!cam) return;
    switch (msg.type) {
      case "hello":
        cam.helloSeen = true;
        cam.meta = { width: msg.width, height: msg.height, fps: msg.fps, ...(msg.rotation !== void 0 ? { rotation: msg.rotation } : {}), ...(msg.appVersion !== void 0 ? { appVersion: msg.appVersion } : {}) };
        if (this.activeDeviceId === deviceId) {
          // hello is the phone's "stream starting" announcement (sent on every
          // _startStream) — treat it as preview-on for the view side.
          this.markPreviewActive();
          this.broadcastToViews({ type: "frame_meta", width: msg.width, height: msg.height, ...(msg.rotation !== void 0 ? { rotation: msg.rotation } : {}) });
        }
        break;
      case "app_info":
        // First message on every fresh connection from App ≥ 1.1.3: carries
        // the build version WITHOUT waiting for a stream start, so the version
        // gates stay truthful even while the preview is closed (hello only
        // rides _startStream — a reconnect during a closed preview used to
        // leave the host version-blind and its zoom/idle tools misreported
        // "app too old" for minutes). A version-less app_info (PackageInfo
        // not yet resolved) does NOT mark the handshake seen — the re-announce
        // that follows once it resolves does. Pre-1.1.3 hosts ignore this
        // type; pre-1.1.3 apps never send it.
        if (msg.appVersion !== void 0) {
          cam.helloSeen = true;
          cam.meta = { ...cam.meta, appVersion: msg.appVersion };
        }
        break;
      case "bye":
        this.log("warn", `camera sent bye: ${deviceId.slice(0, 8)}`);
        this.detachCamera(deviceId);
        break;
      case "claim_active":
        // phone asked to become the active device → switch the view to it.
        this.selectDevice(deviceId);
        break;
      case "ping":
        // app-level keepalive echo (see types.ts); lets the phone detect a
        // half-open link its OS would keep "connected" for minutes
        this.sendControl(deviceId, { type: "pong" });
        // and it lets US discriminate: a stalled stream + a live ping = the
        // user closed the preview on the phone, NOT a dead link. A wifi drop
        // kills frames AND pings together — see confirmPreviewOff.
        this.confirmPreviewOff(deviceId);
        break;
      case "capture_result":
        if (msg.status !== "taken") {
          const failed = this.pendingCaptures.get(msg.captureId);
          failed?.onFail?.(`手机拒绝了拍摄(${msg.status}${msg.detail ? `: ${msg.detail}` : ""})`);
          this.pendingCaptures.delete(msg.captureId);
          // a MODEL-initiated capture declining is already handled by the
          // tool's own failure path — flashing the panel too would be noise
          if (!failed?.direct) {
            this.broadcastToViews({ type: "error", code: "CAPTURE_DECLINED", message: captureDeclineText(msg.status, msg.detail) });
          }
        }
        break;
      case "camera_state": {
        // receipt for the model tools' camera_idle/camera_resume requests
        if (msg.reqId) {
          const waiter = this.cameraStateWaiters.get(msg.reqId);
          if (waiter) {
            this.cameraStateWaiters.delete(msg.reqId);
            // explicit whitelist: an undefined/unknown state must read as
            // failure, never fall through into an optimistic ok:true
            waiter.settle(
              msg.state === "idle" || msg.state === "live"
                ? { ok: true, state: msg.state }
                : { ok: false, reason: "手机报告执行失败(相机不可用或权限被拒)" },
            );
          }
        }
        break;
      }
      case "zoom_result": {
        // receipt for the model tools' camera_zoom set/step/query requests
        if (msg.reqId) {
          const waiter = this.zoomWaiters.get(msg.reqId);
          if (waiter) {
            this.zoomWaiters.delete(msg.reqId);
            waiter.settle(
              msg.ok && typeof msg.factor === "number" && Number.isFinite(msg.factor)
                ? { ok: true, factor: msg.factor, ...(typeof msg.min === "number" ? { min: msg.min } : {}), ...(typeof msg.max === "number" ? { max: msg.max } : {}) }
                : { ok: false, reason: msg.reason ?? "手机报告变焦执行失败" },
            );
          }
        }
        break;
      }
      case "lens_result": {
        // receipt for the model tools' camera_lens switch/query requests
        if (msg.reqId) {
          const waiter = this.lensWaiters.get(msg.reqId);
          if (waiter) {
            this.lensWaiters.delete(msg.reqId);
            // explicit whitelist: a missing/garbled lens on success must read
            // as failure, never fall through into an optimistic ok:true
            waiter.settle(
              msg.ok && (msg.lens === "front" || msg.lens === "back")
                ? { ok: true, lens: msg.lens, ...(Array.isArray(msg.available) ? { available: msg.available } : {}) }
                : { ok: false, reason: msg.reason ?? "手机报告镜头切换失败" },
            );
          }
        }
        break;
      }
      case "torch_result": {
        // receipt for the model tools' camera_torch on/off/query requests
        if (msg.reqId) {
          const waiter = this.torchWaiters.get(msg.reqId);
          if (waiter) {
            this.torchWaiters.delete(msg.reqId);
            // explicit whitelist: ok:true without a boolean `on` is a garbled
            // receipt — read as failure, never as an optimistic state
            waiter.settle(
              msg.ok && typeof msg.on === "boolean"
                ? { ok: true, on: msg.on }
                : { ok: false, reason: msg.reason ?? "手机报告手电筒操作失败" },
            );
          }
        }
        break;
      }
      default:
        break;
    }
  }

  private ingestFrame(deviceId: string, frame: Buffer): void {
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
    if (now - cam.windowStart >= 2000) {
      cam.measuredFps = (cam.frameCount * 1000) / (now - cam.windowStart);
      cam.windowStart = now;
      cam.frameCount = 0;
    }
    // only the ACTIVE device drives the view; others just keep their own state
    if (this.activeDeviceId === deviceId) {
      this.markPreviewActive();
      // paused (add-device flow): keep lastFrame/lastFrameAt/fps fresh so the
      // resume replay is current and captures still work — only the fan-out
      // to views stops
      if (!this.viewPaused) {
        for (const view of this.views) {
          if (view.readyState === view.OPEN) view.send(frame, { binary: true });
        }
      }
    }
  }

  /** Flip the view-side preview state to on (once) when stream activity returns. */
  private markPreviewActive(): void {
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
  private confirmPreviewOff(deviceId: string): void {
    if (deviceId !== this.activeDeviceId) return;
    const cam = this.cameras.get(deviceId);
    if (!cam || Date.now() - cam.lastFrameAt <= PREVIEW_STALL_MS) return;
    this.setPreviewState("off");
  }

  /** Single choke point for preview-state transitions + view notification. */
  private setPreviewState(next: "on" | "off" | "offline"): void {
    if (this.previewState === next) return;
    this.previewState = next;
    this.broadcastToViews({ type: "preview_state", on: next === "on", ...(next === "offline" ? { reason: "offline" } : {}) });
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
  private checkPreviewStall(): void {
    // piggyback the capture GC on this 1s tick: a capture whose phone never
    // delivers must time out on ITS OWN (previously it lingered until the
    // NEXT capture request, and the web-UI shutter hung with no feedback)
    this.gcCaptures();
    this.gcAbandonedDirect();
    const active = this.activeCam();
    if (!active || active.ws.readyState !== active.ws.OPEN) return;
    const now = Date.now();
    if (now - active.lastFrameAt <= PREVIEW_STALL_MS) return;
    if (now - active.lastSeenAt < OFFLINE_SILENCE_MS) {
      // stalled, but the keepalive window hasn't expired: either a ping is
      // about to land (→ confirmPreviewOff flips to "off") or the silence
      // will outlast OFFLINE_SILENCE_MS (→ "offline" below). Wait. Also note
      // an existing "off" upgrades to "offline" here if the keepalive dies
      // later (preview closed first, THEN the wifi dropped).
      return;
    }
    // double condition, both strong: frames stalled >3s AND zero inbound for
    // ≥25s (2.5 ping periods). A single lost ping can never reach this.
    this.setPreviewState("offline");
  }

  // ── view side ─────────────────────────────────────────────────────────────

  attachView(ws: WebSocket, hooks: { onRefreshPairing?: () => void; onRenameDevice?: (deviceId: string, name: string) => void } = {}): void {
    this.views.add(ws);
    ws.on("close", (code, reason) => {
      this.log("warn", `view ws closed: code=${code} reason=${reason.toString("utf8") || "-"} (views left: ${this.views.size - 1})`);
      this.views.delete(ws);
      if (this.views.size === 0) {
        // no window is left to own the add-device flow: never leave the phone
        // paused or the next view stuck in a phantom add-device mode
        this.viewPaused = false;
        this.addDeviceMode = false;
      }
    });
    // ws contract: an unhandled "error" emission THROWS (EventEmitter rule) and
    // can take the whole host down — a malformed/oversized frame is enough.
    // ws always follows error with close, and close already detaches.
    ws.on("error", (err) => {
      this.log("warn", `view ws error: ${String(err)}`);
    });
    ws.on("message", (data, isBinary) => {
      if (isBinary) return;
      const msg = parseViewClient(data.toString());
      if (!msg) return;
      if (msg.type === "capture") {
        const captureId = randomUUID();
        if (!this.requestCapture(captureId, msg.note)) {
          this.broadcastToViews({ type: "error", code: "NO_CAMERA", message: "手机未连接,暂无可用相机" });
        }
      } else if (msg.type === "select_device") {
        this.selectDevice(msg.deviceId);
      } else if (msg.type === "rename_device") {
        hooks.onRenameDevice?.(msg.deviceId, msg.name);
      } else if (msg.type === "refresh_pairing") {
        hooks.onRefreshPairing?.();
      } else if (msg.type === "set_view_paused") {
        this.setViewPaused(Boolean(msg.on));
      } else if (msg.type === "set_add_device_mode") {
        this.setAddDeviceMode(Boolean(msg.on));
      }
    });
    const active = this.activeCam();
    ws.send(
      JSON.stringify({
        type: "meta",
        camera: active ? { connected: true, name: active.name, ...active.meta } : { connected: false },
        preview: this.config.preview,
        paired: true,
      } satisfies ViewServerMessage),
    );
    this.broadcastDevicesTo(ws);
    // initial preview state so a freshly (re)loaded view renders the correct
    // canvas/placeholder instead of guessing (reason carries the offline
    // verdict so a mid-incident reload still says "connection lost")
    ws.send(JSON.stringify({ type: "preview_state", on: this.previewState === "on", ...(this.previewState === "offline" ? { reason: "offline" } : {}) } satisfies ViewServerMessage));
    // paused fan-out is hub-wide, not per-view: a second window must render
    // "取景已暂停" immediately instead of waiting for the next broadcast
    ws.send(JSON.stringify({ type: "stream_paused", on: this.viewPaused } satisfies ViewServerMessage));
    // only replay a cached frame while the stream is confirmed fresh AND not
    // paused; a stale frame would flash an old picture before the "preview
    // off"/"paused" state lands
    if (!this.viewPaused && this.previewState === "on" && active?.lastFrame && ws.readyState === ws.OPEN) ws.send(active.lastFrame, { binary: true });
  }

  viewCount(): number {
    return this.views.size;
  }

  /** Update one device's display name and re-broadcast the device list. */
  renameDevice(deviceId: string, name: string): void {
    const cam = this.cameras.get(deviceId);
    if (cam) cam.name = name;
    this.broadcastDevices();
  }

  /** Switch which phone's frames / shutter the view follows. */
  selectDevice(deviceId: string): void {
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
  setViewPaused(on: boolean): void {
    this.viewPaused = on;
    this.broadcastToViews({ type: "stream_paused", on });
    if (!on) this.pushActiveFrameToViews();
    this.log("info", on ? "view stream paused (add-device)" : "view stream resumed");
  }

  /** Enter/leave the view's add-device flow (auto-switch on the next uplink). */
  setAddDeviceMode(on: boolean): void {
    this.addDeviceMode = on;
    this.log("info", `add-device mode ${on ? "on" : "off"}`);
  }

  /** Send one control message to a specific phone uplink. */
  private sendControl(deviceId: string, msg: CameraControl): void {
    const cam = this.cameras.get(deviceId);
    if (cam && cam.ws.readyState === cam.ws.OPEN) cam.ws.send(JSON.stringify(msg));
  }

  private pushActiveFrameToViews(): void {
    const active = this.activeCam();
    // replay the cached frame only when the preview is confirmed streaming and
    // the fan-out is not paused; otherwise views would briefly show an old
    // picture before the stall watchdog reports "preview off"
    if (!this.viewPaused && this.previewState === "on" && active?.lastFrame) {
      for (const view of this.views) {
        if (view.readyState === view.OPEN) view.send(active.lastFrame, { binary: true });
      }
    }
    // re-announce frame size/rotation for the newly selected device
    if (active) {
      this.broadcastToViews({ type: "frame_meta", width: active.meta.width ?? 0, height: active.meta.height ?? 0, ...(active.meta.rotation !== void 0 ? { rotation: active.meta.rotation } : {}) });
    }
  }

  private activeCam(): CamState | undefined {
    return this.activeDeviceId ? this.cameras.get(this.activeDeviceId) : undefined;
  }

  private broadcastDevices(): void {
    for (const view of this.views) this.broadcastDevicesTo(view);
  }

  private broadcastDevicesTo(view: WebSocket): void {
    if (view.readyState !== view.OPEN) return;
    view.send(
      JSON.stringify({
        type: "devices",
        devices: [...this.cameras.values()].map((c, i) => {
          const id = [...this.cameras.keys()][i]!;
          return { id, name: c.name, active: id === this.activeDeviceId, ...(c.meta.appVersion !== void 0 ? { appVersion: c.meta.appVersion } : {}) };
        }),
      } satisfies ViewServerMessage),
    );
  }

  // ── capture correlation ───────────────────────────────────────────────────

  /** Ask the ACTIVE phone to shoot. Returns the captureId, or null when none. */
  requestCapture(captureId: string, note?: string, opts: { direct?: boolean; onImage?: (admitted: AdmittedImage) => void; onFail?: (reason: string) => void } = {}): string | null {
    const active = this.activeCam();
    if (!active || active.ws.readyState !== active.ws.OPEN) return null;
    this.pendingCaptures.set(captureId, { note, requestedAt: Date.now(), direct: opts.direct, onImage: opts.onImage, onFail: opts.onFail });
    active.ws.send(JSON.stringify({ type: "capture", captureId, ...(note ? { note } : {}), ...(opts.direct ? { direct: true } : {}) } satisfies CameraControl));
    this.broadcastToViews({ type: "capture_pending", captureId, ...(note ? { note } : {}) });
    this.gcCaptures();
    return captureId;
  }

  consumeCapture(captureId: string): PendingCapture | null {
    const pending = this.pendingCaptures.get(captureId);
    if (!pending) return null;
    this.pendingCaptures.delete(captureId);
    return pending;
  }

  /** Read a pending capture WITHOUT consuming it (admit-first flow: the
   * record must survive an admitImage failure so the phone's retry can still
   * route the photo to the waiting model tool). */
  peekCapture(captureId: string): PendingCapture | null {
    return this.pendingCaptures.get(captureId) ?? null;
  }

  private gcCaptures(): void {
    const cutoff = Date.now() - this.captureTimeoutMs;
    for (const [id, p] of this.pendingCaptures) {
      if (p.requestedAt < cutoff) {
        p.onFail?.("拍摄请求已超时");
        this.pendingCaptures.delete(id);
        // web-UI shutter with no phone answer: close the loop visibly instead
        // of leaving "快门已触发…" hanging forever (model-direct captures
        // report through their own tool promise — no broadcast for those)
        if (!p.direct) {
          this.broadcastToViews({ type: "error", code: "CAPTURE_TIMEOUT", message: "拍摄请求已超时(手机未上传)" });
        }
      }
    }
  }

  /** captureId → abandon time: direct captures that timed out but whose photo
   * may STILL arrive. The upload handler drops those instead of injecting a
   * surprise photo into the user's composer/folder after the tool already
   * reported failure. */
  private abandonedDirect = new Map<string, number>();

  private gcAbandonedDirect(): void {
    const cutoff = Date.now() - ABANDON_DIRECT_TTL_MS;
    for (const [id, at] of this.abandonedDirect) {
      if (at < cutoff) this.abandonedDirect.delete(id);
    }
  }

  /** True when this captureId belongs to a model-direct capture that already
   * timed out (its late photo must not fall into the capture mode). */
  isAbandonedDirect(captureId: string): boolean {
    return this.abandonedDirect.has(captureId);
  }

  /**
   * Model tool: ask the ACTIVE phone to shoot and settle with the uploaded
   * photo. The photo bypasses the user-selected capture mode entirely — the
   * /upload handler calls onImage instead of routing to composer/folder.
   */
  requestCaptureDirect(note: string | undefined, timeoutMs: number): Promise<{ ok: true; admitted: AdmittedImage } | { ok: false; reason: string }> {
    return new Promise((resolve) => {
      const active = this.activeCam();
      if (!active || active.ws.readyState !== active.ws.OPEN) {
        resolve({ ok: false, reason: "没有已连接的手机" });
        return;
      }
      const captureId = randomUUID();
      let settled = false;
      const timer = setTimeout(() => {
        // the tool call is about to report failure — a photo landing AFTER
        // this moment must be dropped, never delivered into the composer
        this.abandonedDirect.set(captureId, Date.now());
        finish({ ok: false, reason: `拍照超时(手机未在 ${Math.round(timeoutMs / 1000)} 秒内上传照片)` });
      }, timeoutMs);
      const finish = (r: { ok: true; admitted: AdmittedImage } | { ok: false; reason: string }): void => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        this.pendingCaptures.delete(captureId);
        resolve(r);
      };
      this.requestCapture(captureId, note, { direct: true, onImage: (admitted) => finish({ ok: true, admitted }), onFail: (reason) => finish({ ok: false, reason }) });
      if (!this.pendingCaptures.has(captureId)) {
        // requestCapture bailed (device dropped between the two checks)
        clearTimeout(timer);
        resolve({ ok: false, reason: "没有已连接的手机" });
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
  private async awaitHandshake(capMs = 1_000): Promise<void> {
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
  async requestCameraState(action: "camera_idle" | "camera_resume", timeoutMs: number): Promise<CameraStateOutcome> {
    await this.awaitHandshake();
    return new Promise((resolve) => {
      const active = this.activeCam();
      if (!active || active.ws.readyState !== active.ws.OPEN || this.activeDeviceId === null) {
        resolve({ ok: false, reason: "没有已连接的手机" });
        return;
      }
      if (!active.helloSeen) {
        // reconnect window: the phone is online but its hello/app_info hasn't
        // landed (old App with the preview closed) — a handshake gap, NOT an
        // old build. Say so; opening the phone's preview delivers the hello.
        resolve({ ok: false, reason: "手机刚重连,连接握手尚未完成,请稍候重试(或在手机端打开预览)" });
        return;
      }
      if (active.meta.appVersion === undefined) {
        resolve({ ok: false, reason: `手机 App 版本过旧(需 ≥ ${CAMSTATE_MIN_APP}),请先更新手机端` });
        return;
      }
      const reqId = randomUUID();
      const deviceId = this.activeDeviceId;
      let settled = false;
      const timer = setTimeout(() => finish({ ok: false, reason: "手机未在时限内回执(可能不在前台或已断连)" }), timeoutMs);
      const finish = (r: CameraStateOutcome): void => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        this.cameraStateWaiters.delete(reqId);
        resolve(r);
      };
      this.cameraStateWaiters.set(reqId, { deviceId, settle: finish });
      this.sendControl(deviceId, { type: action, reqId } satisfies CameraControl);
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
  async requestZoom(params: { factor?: number; step?: number }, timeoutMs: number): Promise<ZoomOutcome> {
    await this.awaitHandshake();
    return new Promise((resolve) => {
      const active = this.activeCam();
      if (!active || active.ws.readyState !== active.ws.OPEN || this.activeDeviceId === null) {
        resolve({ ok: false, reason: "没有已连接的手机" });
        return;
      }
      if (!active.helloSeen) {
        // reconnect window, NOT an old build — see requestCameraState
        resolve({ ok: false, reason: "手机刚重连,连接握手尚未完成,请稍候重试(或在手机端打开预览)" });
        return;
      }
      if (active.meta.appVersion === undefined || !versionAtLeast(active.meta.appVersion, ZOOM_MIN_APP)) {
        resolve({ ok: false, reason: `手机 App 版本过旧(变焦需 ≥ ${ZOOM_MIN_APP}),请先更新手机端` });
        return;
      }
      const reqId = randomUUID();
      const deviceId = this.activeDeviceId;
      let settled = false;
      const timer = setTimeout(() => finish({ ok: false, reason: "手机未在时限内回执(可能不在前台或已断连)" }), timeoutMs);
      const finish = (r: ZoomOutcome): void => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        this.zoomWaiters.delete(reqId);
        resolve(r);
      };
      this.zoomWaiters.set(reqId, { deviceId, settle: finish });
      this.sendControl(deviceId, {
        type: "camera_zoom",
        ...(params.factor !== undefined ? { factor: params.factor } : {}),
        ...(params.step !== undefined ? { step: params.step } : {}),
        reqId,
      } satisfies CameraControl);
    });
  }

  /**
   * Model tool: switch the ACTIVE phone's front/back lens (lens given) or
   * query which lens is live (no lens). Settles with the phone's lens_result
   * receipt (or a timeout). App builds before 1.1.3 have no camera_lens
   * branch — same failure modes as zoom: handshake gap ≠ old build.
   */
  async requestLens(params: { lens?: "front" | "back" }, timeoutMs: number): Promise<LensStateOutcome> {
    await this.awaitHandshake();
    return new Promise((resolve) => {
      const active = this.activeCam();
      if (!active || active.ws.readyState !== active.ws.OPEN || this.activeDeviceId === null) {
        resolve({ ok: false, reason: "没有已连接的手机" });
        return;
      }
      if (!active.helloSeen) {
        // reconnect window, NOT an old build — see requestCameraState
        resolve({ ok: false, reason: "手机刚重连,连接握手尚未完成,请稍候重试(或在手机端打开预览)" });
        return;
      }
      if (active.meta.appVersion === undefined || !versionAtLeast(active.meta.appVersion, LENS_MIN_APP)) {
        resolve({ ok: false, reason: `手机 App 版本过旧(镜头切换需 ≥ ${LENS_MIN_APP}),请先更新手机端` });
        return;
      }
      const reqId = randomUUID();
      const deviceId = this.activeDeviceId;
      let settled = false;
      const timer = setTimeout(() => finish({ ok: false, reason: "手机未在时限内回执(可能不在前台或已断连)" }), timeoutMs);
      const finish = (r: LensStateOutcome): void => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        this.lensWaiters.delete(reqId);
        resolve(r);
      };
      this.lensWaiters.set(reqId, { deviceId, settle: finish });
      this.sendControl(deviceId, {
        type: "camera_lens",
        ...(params.lens !== undefined ? { lens: params.lens } : {}),
        reqId,
      } satisfies CameraControl);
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
  async requestTorch(params: { on?: boolean }, timeoutMs: number): Promise<TorchStateOutcome> {
    await this.awaitHandshake();
    return new Promise((resolve) => {
      const active = this.activeCam();
      if (!active || active.ws.readyState !== active.ws.OPEN || this.activeDeviceId === null) {
        resolve({ ok: false, reason: "没有已连接的手机" });
        return;
      }
      if (!active.helloSeen) {
        // reconnect window, NOT an old build — see requestCameraState
        resolve({ ok: false, reason: "手机刚重连,连接握手尚未完成,请稍候重试(或在手机端打开预览)" });
        return;
      }
      if (active.meta.appVersion === undefined || !versionAtLeast(active.meta.appVersion, TORCH_MIN_APP)) {
        resolve({ ok: false, reason: `手机 App 版本过旧(手电筒需 ≥ ${TORCH_MIN_APP}),请先更新手机端` });
        return;
      }
      const reqId = randomUUID();
      const deviceId = this.activeDeviceId;
      let settled = false;
      const timer = setTimeout(() => finish({ ok: false, reason: "手机未在时限内回执(可能不在前台或已断连)" }), timeoutMs);
      const finish = (r: TorchStateOutcome): void => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        this.torchWaiters.delete(reqId);
        resolve(r);
      };
      this.torchWaiters.set(reqId, { deviceId, settle: finish });
      this.sendControl(deviceId, {
        type: "camera_torch",
        ...(params.on !== undefined ? { on: params.on } : {}),
        reqId,
      } satisfies CameraControl);
    });
  }

  broadcastToViews(msg: ViewServerMessage): void {
    const text = JSON.stringify(msg);
    for (const view of this.views) {
      if (view.readyState === view.OPEN) view.send(text);
    }
  }

  /** Send one control message to EVERY live phone uplink (settings mirror). */
  broadcastToDevices(msg: CameraControl): void {
    const text = JSON.stringify(msg);
    for (const cam of this.cameras.values()) {
      if (cam.ws.readyState === cam.ws.OPEN) cam.ws.send(text);
    }
  }

  stats(): { connected: boolean; fps: number; lastFrameAt: number; views: number; devices: number } {
    const active = this.activeCam();
    return {
      connected: this.cameras.size > 0,
      fps: active ? Math.round(active.measuredFps * 10) / 10 : 0,
      lastFrameAt: active?.lastFrameAt ?? 0,
      views: this.views.size,
      devices: this.cameras.size,
    };
  }
}

function safeJson(text: string): CameraControl | null {
  try {
    return JSON.parse(text) as CameraControl;
  } catch {
    return null;
  }
}

function parseViewClient(text: string): ViewClientMessage | null {
  try {
    return JSON.parse(text) as ViewClientMessage;
  } catch {
    return null;
  }
}
