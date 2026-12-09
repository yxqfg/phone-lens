// View-side pause / add-device protocol (H1). A fake WebSocket keeps the hub
// fully offline: no ports, no timers beyond the hub's own watchdog (disposed
// in every finally). Covers the contract:
//   - setViewPaused stops ONLY the binary fan-out; lastFrame/fps keep updating
//   - attachView while paused sends stream_paused and replays no frame
//   - the last view closing resets viewPaused AND addDeviceMode
//   - addDeviceMode switches the freshly paired phone to active + resumes
//   - a reconnect of the SAME active device does not clear addDeviceMode
import test from "node:test";
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { ViewHub } from "../src/server/hub.ts";

const OPEN = 1;

class FakeWs extends EventEmitter {
  constructor(label) {
    super();
    this.label = label;
    this.readyState = OPEN;
    this.OPEN = OPEN; // the hub compares readyState against the instance constant
    this.sent = [];
  }

  send(data, opts) {
    this.sent.push({ data, binary: Boolean(opts && opts.binary) });
  }

  close(code = 1000, reason = "") {
    if (this.readyState === 3) return;
    this.readyState = 3;
    this.emit("close", code, Buffer.from(reason));
  }

  ping() {}

  terminate() {
    this.close(1006, "terminate");
  }

  json() {
    return this.sent.filter((m) => !m.binary).map((m) => JSON.parse(m.data));
  }

  bins() {
    return this.sent.filter((m) => m.binary).map((m) => m.data);
  }

  clear() {
    this.sent.length = 0;
  }
}

const CONFIG = {
  server: { host: "127.0.0.1", port: 8791 },
  limits: { maxUploadBytes: 10 * 1024 * 1024, allowedTypes: ["image/jpeg"], previewFrameMaxBytes: 5 * 1024 * 1024, maxStoredUploads: 20 },
  pairing: { codeTtlMs: 15 * 60 * 1000 },
  preview: { maxWidth: 720, maxHeight: 1280, fps: 15, jpegQuality: 70 },
  target: { mode: "latest", pinnedSessionId: null },
  app: { downloadUrl: "", giteeUrl: "", githubUrl: "" },
};

function makeHub() {
  const logs = [];
  const hub = new ViewHub(CONFIG, (level, msg) => logs.push({ level, msg }));
  return { hub, logs };
}

function lastDevices(ws) {
  return ws.json().filter((m) => m.type === "devices").at(-1);
}

test("setViewPaused stops the frame fan-out but keeps lastFrame fresh", () => {
  const { hub } = makeHub();
  try {
    const cam = new FakeWs("cam");
    const view = new FakeWs("view");
    hub.attachCamera("dev-a", cam, "手机 A");
    hub.attachView(view);
    view.clear();

    hub.setViewPaused(true);
    assert.deepEqual(view.json().at(-1), { type: "stream_paused", on: true });

    const before = hub.stats().lastFrameAt;
    const t0 = Date.now();
    const frame = Buffer.from([0xff, 0xd8, 1, 2, 3]);
    cam.emit("message", frame, true);

    assert.equal(view.bins().length, 0, "暂停期间不得向 view 推帧");
    assert.ok(hub.stats().lastFrameAt >= before, "lastFrameAt 仍要更新");
    assert.ok(hub.stats().lastFrameAt >= t0, "暂停期间收到的帧就是最新画面");

    // resume: announce it AND replay the current frame immediately
    view.clear();
    hub.setViewPaused(false);
    assert.deepEqual(view.json().find((m) => m.type === "stream_paused"), { type: "stream_paused", on: false });
    const bins = view.bins();
    assert.equal(bins.length, 1);
    assert.deepEqual(Buffer.from(bins[0]), frame);
  } finally {
    hub.dispose();
  }
});

test("setViewPaused is idempotent and safe with no views attached", () => {
  const { hub } = makeHub();
  try {
    hub.setViewPaused(true);
    hub.setViewPaused(true);
    hub.setViewPaused(false);
    hub.setAddDeviceMode(true);
    hub.setAddDeviceMode(false);
    assert.equal(hub.viewCount(), 0);
  } finally {
    hub.dispose();
  }
});

test("attachView while paused replays no frame and reports stream_paused", () => {
  const { hub } = makeHub();
  try {
    const cam = new FakeWs("cam");
    hub.attachCamera("dev-a", cam, "手机 A");
    cam.emit("message", Buffer.from([1, 2, 3]), true);
    hub.setViewPaused(true);

    const view = new FakeWs("view");
    hub.attachView(view);

    assert.equal(view.bins().length, 0, "暂停中不得 replay 缓存帧");
    assert.deepEqual(view.json().find((m) => m.type === "stream_paused"), { type: "stream_paused", on: true });
    // preview_state 仍是 on:暂停只停 fan-out,不代表手机端关闭了预览
    assert.equal(view.json().find((m) => m.type === "preview_state")?.on, true);
  } finally {
    hub.dispose();
  }
});

test("last view closing resets viewPaused and addDeviceMode", () => {
  const { hub } = makeHub();
  try {
    const camA = new FakeWs("camA");
    hub.attachCamera("dev-a", camA, "手机 A");
    const view = new FakeWs("view");
    hub.attachView(view);
    hub.setViewPaused(true);
    hub.setAddDeviceMode(true);

    view.close(1000, "panel-closed");
    assert.equal(hub.viewCount(), 0);

    // a fresh window must see the reset flag, not a phantom pause
    const view2 = new FakeWs("view2");
    hub.attachView(view2);
    assert.deepEqual(view2.json().find((m) => m.type === "stream_paused"), { type: "stream_paused", on: false });

    // addDeviceMode reset too: a second phone must NOT steal the active seat
    const camB = new FakeWs("camB");
    hub.attachCamera("dev-b", camB, "手机 B");
    assert.equal(hub.stats().devices, 2);
    assert.equal(lastDevices(view2).devices.find((d) => d.active)?.id, "dev-a");
  } finally {
    hub.dispose();
  }
});

test("addDeviceMode: a new uplink becomes active and resumes the preview", () => {
  const { hub } = makeHub();
  try {
    const camA = new FakeWs("camA");
    hub.attachCamera("dev-a", camA, "手机 A");
    const view = new FakeWs("view");
    hub.attachView(view);
    hub.setAddDeviceMode(true);
    hub.setViewPaused(true);
    view.clear();
    camA.clear();

    const camB = new FakeWs("camB");
    hub.attachCamera("dev-b", camB, "手机 B");

    // the newly paired phone takes the hot seat; the old one is parked
    assert.ok(camB.json().some((m) => m.type === "resume_preview"), "新设备应收到 resume_preview");
    assert.ok(camA.json().some((m) => m.type === "pause_preview"), "旧设备应收到 pause_preview");
    assert.deepEqual(view.json().find((m) => m.type === "stream_paused"), { type: "stream_paused", on: false });
    assert.equal(lastDevices(view).devices.find((d) => d.active)?.id, "dev-b");
  } finally {
    hub.dispose();
  }
});

test("addDeviceMode survives a reconnect of the SAME active device", () => {
  const { hub } = makeHub();
  try {
    hub.attachCamera("dev-a", new FakeWs("camA1"), "手机 A");
    const view = new FakeWs("view");
    hub.attachView(view);
    hub.setAddDeviceMode(true);
    hub.setViewPaused(true);

    // same active phone re-attaches (network blip) — must not exit the mode
    hub.attachCamera("dev-a", new FakeWs("camA2"), "手机 A");
    const camB = new FakeWs("camB");
    hub.attachCamera("dev-b", camB, "手机 B");

    assert.ok(camB.json().some((m) => m.type === "resume_preview"));
    assert.equal(lastDevices(view).devices.find((d) => d.active)?.id, "dev-b");
  } finally {
    hub.dispose();
  }
});

test("non-active devices never reach the view even while not paused", () => {
  const { hub } = makeHub();
  try {
    const camA = new FakeWs("camA");
    const camB = new FakeWs("camB");
    hub.attachCamera("dev-a", camA, "手机 A");
    hub.attachCamera("dev-b", camB, "手机 B");
    const view = new FakeWs("view");
    hub.attachView(view);
    view.clear();

    camB.emit("message", Buffer.from([9, 9, 9]), true);
    assert.equal(view.bins().length, 0);
    camA.emit("message", Buffer.from([1, 1, 1]), true);
    assert.equal(view.bins().length, 1);
  } finally {
    hub.dispose();
  }
});
