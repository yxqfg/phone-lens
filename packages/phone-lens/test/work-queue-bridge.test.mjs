// Runtime regression tests for the work bridge's pending-queue protocol
// (1.2.6: dsh Agent inbox mirror — queue_state + queue_* requests).
// Uses the real WorkBridge with a fake host/client; no dsh boot or network.
import test from "node:test";
import assert from "node:assert/strict";

import { WorkBridge } from "../src/work/bridge.ts";

function userMessage({ id, text, rpcId, images = [], files = [], source } = {}) {
  const content = [];
  if (text !== undefined) content.push({ type: "text", text });
  for (const image of images) content.push({ type: "image", attachment: image });
  for (const file of files) content.push({ type: "file", attachment: file });
  return { id, source: source ?? { kind: "user", ...(rpcId ? { rpcId } : {}) }, content };
}

function contextMessage(id) {
  return { id, source: { kind: "runtime-context" }, content: [{ type: "text", text: "<system-reminder/>" }] };
}

/** Fake ReactLoopAgent: live inbox state + the mutation/wake hooks we touch. */
function makeAgent(initial = {}) {
  const state = {
    "next-turn": [...(initial.nextTurn ?? [])],
    "next-step": [...(initial.nextStep ?? [])],
  };
  const calls = { replace: [], remove: [], prepend: [], steer: [], wake: [] };
  const locate = (id) => {
    for (const list of ["next-turn", "next-step"]) {
      const index = state[list].findIndex((m) => m.id === id);
      if (index >= 0) return { list, index };
    }
    return null;
  };
  const agent = {
    sessionId: "S",
    status: initial.status ?? "idle",
    inbox: {
      get nextTurn() {
        return state["next-turn"];
      },
      get nextStep() {
        return state["next-step"];
      },
      get hasPending() {
        return state["next-turn"].length > 0 || state["next-step"].length > 0;
      },
      replace(id, message) {
        const found = locate(id);
        if (!found) return false;
        state[found.list][found.index] = message;
        calls.replace.push({ id, message });
        return true;
      },
      remove(id) {
        const found = locate(id);
        if (!found) return false;
        state[found.list].splice(found.index, 1);
        calls.remove.push(id);
        return true;
      },
      prepend(target, message) {
        state[target].unshift(message);
        calls.prepend.push({ target, message });
      },
    },
    steer(message) {
      calls.steer.push(message);
      state["next-step"].push(message);
    },
    wakeDriver(flag) {
      calls.wake.push(flag);
    },
  };
  return { agent, state, calls };
}

function harness({ agent = null, projections = null, retirePrompt = true } = {}) {
  const frames = [];
  const calls = { projections: 0, projectionRequest: null, retire: [] };
  const sc = {
    async projections(request) {
      calls.projections++;
      calls.projectionRequest = request;
      if (!projections) throw new Error("projection unavailable");
      return projections;
    },
  };
  const ctx = {
    get(name) {
      if (name === "agents") return { get: () => agent };
      if (name === "sessionController") return sc;
      if (name === "fileUploads" && retirePrompt) {
        return {
          retirePrompt(_agent, rpcId) {
            calls.retire.push(rpcId);
          },
        };
      }
      return undefined;
    },
  };
  const bridge = new WorkBridge(
    ctx,
    { get: () => ({ workBetaEnabled: true }) },
    () => {},
    () => "test",
  );
  const client = {
    ws: {
      OPEN: 1,
      readyState: 1,
      send(raw) {
        frames.push(JSON.parse(raw));
      },
    },
    sessionId: "S",
    lastSeenAt: Date.now(),
    deviceId: "test",
    deviceName: "test",
  };
  bridge.clients.add(client);
  return { bridge, frames, calls, client, agent };
}

async function waitFor(predicate, label = "condition", timeoutMs = 2_000) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const hit = predicate();
    if (hit) return hit;
    if (Date.now() >= deadline) throw new Error(`timed out waiting for ${label}`);
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
}

function queueFrames(frames) {
  return frames.filter((f) => f.type === "queue_state");
}

function lastQueueState(frames) {
  const all = queueFrames(frames);
  return all[all.length - 1];
}

/** Send one client request and wait for its ack. */
async function request(h, msg) {
  const reqId = msg.reqId ?? `req-${Math.random()}`;
  h.bridge.onClientMessage(h.client, { ...msg, reqId });
  return waitFor(
    () => h.frames.find((f) => f.type === "work_ack" && f.reqId === reqId),
    `ack for ${msg.type}`,
  );
}

test("work_hello advertises the queue capabilities", () => {
  const h = harness();
  h.bridge.sendHello(h.client);
  const hello = h.frames.find((f) => f.type === "work_hello");
  assert.ok(hello, "hello must be sent");
  assert.equal(hello.capabilities.queue, true);
  assert.equal(hello.capabilities.queueResume, true);
  assert.equal(hello.capabilities.queueEditAttachments, true);
});

test("queue_state mirrors the live inbox: queued/steering, attachments as refs, context filtered", async () => {
  const queued = userMessage({
    id: "m-queued",
    text: "排队的问题",
    rpcId: "rid-queued",
    images: [{ attachmentId: "img-1", mediaType: "image/png", bytes: 12, width: 2, height: 3, name: "a.png" }],
    files: [{ attachmentId: "file-1", name: "notes.txt", bytes: 34 }],
  });
  const steering = userMessage({ id: "m-steer", text: "顺便看一下日志", rpcId: "rid-steer" });
  const h = harness({
    agent: makeAgent({ status: "running", nextTurn: [queued], nextStep: [contextMessage("ctx-1"), steering] }).agent,
  });
  const ack = await request(h, { type: "queue_req", sessionId: "S" });
  assert.equal(ack.ok, true);
  const state = lastQueueState(h.frames);
  assert.ok(state, "queue_req must unicast a queue_state");
  assert.equal(state.sessionId, "S");
  assert.equal(state.running, true);
  assert.equal(state.paused, false);
  assert.equal(state.items.length, 2);
  const [turn, step] = state.items;
  assert.equal(turn.id, "m-queued");
  assert.equal(turn.placement, "queued");
  assert.equal(turn.text, "排队的问题");
  assert.equal(turn.requestId, "rid-queued");
  assert.equal(turn.editable, true);
  assert.deepEqual(turn.images, [
    { attachmentId: "img-1", mediaType: "image/png", bytes: 12, width: 2, height: 3, name: "a.png" },
  ]);
  assert.deepEqual(turn.files, [{ attachmentId: "file-1", name: "notes.txt", bytes: 34 }]);
  assert.ok(!("data" in turn.images[0]), "image rows must never carry bytes");
  assert.match(turn.preview, /排队的问题/);
  assert.match(turn.preview, /\[图片\]/);
  assert.match(turn.preview, /\[文件\]/);
  assert.equal(step.id, "m-steer");
  assert.equal(step.placement, "steering");
  assert.equal(step.requestId, "rid-steer");
});

test("cold session queue comes from the durable inbox projection", async () => {
  const queued = userMessage({ id: "cold-1", text: "冷会话里排队的消息", rpcId: "rid-cold" });
  const h = harness({
    projections: { values: { inbox: { "next-turn": [queued], "next-step": [] } } },
  });
  const ack = await request(h, { type: "queue_req", sessionId: "S" });
  assert.equal(ack.ok, true);
  assert.equal(h.calls.projections, 1);
  assert.equal(h.calls.projectionRequest.sessionId, "S");
  const state = lastQueueState(h.frames);
  assert.ok(state);
  assert.equal(state.running, false);
  assert.equal(state.paused, true, "queued turns without a live driver are paused");
  assert.equal(state.items.length, 1);
  assert.equal(state.items[0].id, "cold-1");
  assert.equal(state.items[0].requestId, "rid-cold");
});

test("queue_edit replaces the text block and keeps attachments", async () => {
  const original = userMessage({
    id: "m-edit",
    text: "旧文本",
    rpcId: "rid-edit",
    images: [{ attachmentId: "img-keep", mediaType: "image/jpeg", bytes: 9, width: 1, height: 1 }],
  });
  const fake = makeAgent({ nextTurn: [original] });
  const h = harness({ agent: fake.agent });
  const ack = await request(h, { type: "queue_edit", sessionId: "S", itemId: "m-edit", text: "  新文本  " });
  assert.equal(ack.ok, true);
  assert.equal(fake.calls.replace.length, 1);
  const replaced = fake.calls.replace[0].message;
  assert.deepEqual(replaced.content[0], { type: "text", text: "新文本" });
  assert.deepEqual(replaced.content[1], { type: "image", attachment: original.content[1].attachment });
  assert.equal(replaced.id, "m-edit");
  assert.equal(replaced.source.rpcId, "rid-edit");
  const state = lastQueueState(h.frames);
  assert.equal(state.items[0].text, "新文本");
});

test("queue_edit rejects whitespace-only text without touching the inbox", async () => {
  const fake = makeAgent({ nextTurn: [userMessage({ id: "m-edit-2", text: "x" })] });
  const h = harness({ agent: fake.agent });
  const ack = await request(h, { type: "queue_edit", sessionId: "S", itemId: "m-edit-2", text: "   " });
  assert.equal(ack.ok, false);
  assert.equal(fake.calls.replace.length, 0);
});

test("queue_remove deletes the item and retires its staged prompt", async () => {
  const queued = userMessage({ id: "m-remove", text: "撤回", rpcId: "rid-remove" });
  const fake = makeAgent({ nextTurn: [queued] });
  const h = harness({ agent: fake.agent });
  const ack = await request(h, { type: "queue_remove", sessionId: "S", itemId: "m-remove" });
  assert.equal(ack.ok, true);
  assert.deepEqual(fake.calls.remove, ["m-remove"]);
  assert.deepEqual(h.calls.retire, ["rid-remove"]);
  assert.equal(fake.state["next-turn"].length, 0);
  const state = lastQueueState(h.frames);
  assert.equal(state.items.length, 0);
});

test("queue_send_now while running steers the message into the current turn", async () => {
  const queued = userMessage({ id: "m-now", text: "立刻插话", rpcId: "rid-now" });
  const fake = makeAgent({ status: "running", nextTurn: [queued] });
  const h = harness({ agent: fake.agent });
  const ack = await request(h, { type: "queue_send_now", sessionId: "S", itemId: "m-now" });
  assert.equal(ack.ok, true);
  assert.equal(fake.calls.steer.length, 1);
  assert.equal(fake.calls.steer[0].id, "m-now");
  assert.equal(fake.state["next-turn"].length, 0);
  assert.deepEqual(fake.state["next-step"].map((m) => m.id), ["m-now"]);
});

test("queue_send_now while paused prepends next-turn and wakes the driver", async () => {
  const queued = userMessage({ id: "m-now-2", text: "继续跑", rpcId: "rid-now-2" });
  const fake = makeAgent({ status: "idle", nextTurn: [queued] });
  const h = harness({ agent: fake.agent });
  const ack = await request(h, { type: "queue_send_now", sessionId: "S", itemId: "m-now-2" });
  assert.equal(ack.ok, true);
  assert.deepEqual(fake.calls.prepend.map((p) => p.target), ["next-turn"]);
  assert.deepEqual(fake.calls.wake, [true]);
  assert.equal(fake.state["next-turn"][0].id, "m-now-2");
  assert.equal(fake.state["next-step"].length, 0);
});

test("queue_send_now on a steering item answers alreadySending without mutating", async () => {
  const steering = userMessage({ id: "m-steer-now", text: "插话中" });
  const fake = makeAgent({ status: "running", nextStep: [steering] });
  const h = harness({ agent: fake.agent });
  const ack = await request(h, { type: "queue_send_now", sessionId: "S", itemId: "m-steer-now" });
  assert.equal(ack.ok, true);
  assert.deepEqual(ack.data, { alreadySending: true });
  assert.equal(fake.calls.remove.length, 0);
  assert.equal(fake.calls.steer.length, 0);
});

test("queue_resume wakes the driver with the wake-after-abort flag", async () => {
  const fake = makeAgent({ status: "idle", nextTurn: [userMessage({ id: "m-resume", text: "继续" })] });
  const h = harness({ agent: fake.agent });
  const ack = await request(h, { type: "queue_resume", sessionId: "S" });
  assert.equal(ack.ok, true);
  assert.deepEqual(fake.calls.wake, [true]);
});

test("queue_resume on an empty queue answers empty and never wakes", async () => {
  const fake = makeAgent({ status: "idle" });
  const h = harness({ agent: fake.agent });
  const ack = await request(h, { type: "queue_resume", sessionId: "S" });
  assert.equal(ack.ok, true);
  assert.deepEqual(ack.data, { empty: true });
  assert.equal(fake.calls.wake.length, 0);
});

test("queue_resume falls back to remove + steer on hosts without wakeDriver", async () => {
  const fake = makeAgent({ status: "idle", nextTurn: [userMessage({ id: "m-resume-2", text: "看这个" })] });
  delete fake.agent.wakeDriver;
  const h = harness({ agent: fake.agent });
  const ack = await request(h, { type: "queue_resume", sessionId: "S" });
  assert.equal(ack.ok, true);
  assert.deepEqual(fake.calls.remove, ["m-resume-2"]);
  assert.equal(fake.calls.steer.length, 1);
  assert.equal(fake.calls.steer[0].id, "m-resume-2");
});

test("inserted while running+queued is suppressed and only refreshes queue_state", async () => {
  const queued = userMessage({ id: "m-insert", text: "运行中排队", rpcId: "rid-insert" });
  const fake = makeAgent({ status: "running", nextTurn: [queued] });
  const h = harness({ agent: fake.agent });
  h.bridge.routeHostEvent("agent/inbox/inserted", { agent: fake.agent, message: queued });
  // no timeline echo: the queued row must stay in the dock only
  assert.equal(
    h.frames.filter((f) => f.type === "session_event" && f.event?.type === "user/message").length,
    0,
  );
  const state = await waitFor(() => lastQueueState(h.frames), "queue_state push");
  assert.equal(state.items.length, 1);
  assert.equal(state.items[0].id, "m-insert");
});

test("inserted while idle echoes the user message with its placement", async () => {
  const queued = userMessage({ id: "m-insert-idle", text: "空闲时发送", rpcId: "rid-insert-idle" });
  const fake = makeAgent({ status: "idle", nextTurn: [queued] });
  const h = harness({ agent: fake.agent });
  h.bridge.routeHostEvent("agent/inbox/inserted", { agent: fake.agent, message: queued });
  const echo = h.frames.find((f) => f.type === "session_event" && f.event?.type === "user/message");
  assert.ok(echo, "idle insert must be echoed into the timeline");
  assert.equal(echo.event.data.inbox, "inserted");
  assert.equal(echo.event.data.placement, "queued");
  assert.equal(echo.event.data.message.id, "m-insert-idle");
});

test("inserted steering input echoes immediately with placement steering", async () => {
  const steering = userMessage({ id: "m-insert-steer", text: "步骤插话", rpcId: "rid-insert-steer" });
  const fake = makeAgent({ status: "running", nextStep: [steering] });
  const h = harness({ agent: fake.agent });
  h.bridge.routeHostEvent("agent/inbox/inserted", { agent: fake.agent, message: steering });
  const echo = h.frames.find((f) => f.type === "session_event" && f.event?.type === "user/message");
  assert.ok(echo);
  assert.equal(echo.event.data.placement, "steering");
});

test("claimed adds the deferred timeline echo for a queued turn", async () => {
  const queued = userMessage({ id: "m-claimed", text: "轮到我了", rpcId: "rid-claimed" });
  const fake = makeAgent({ status: "running" });
  const h = harness({ agent: fake.agent });
  h.bridge.routeHostEvent("agent/inbox/claimed", { agent: fake.agent, message: queued, turn: 3 });
  const echo = h.frames.find((f) => f.type === "session_event" && f.event?.type === "user/message");
  assert.ok(echo, "claimed must echo the user message");
  assert.equal(echo.event.data.inbox, "claimed");
  assert.equal(echo.event.data.placement, "queued");
  assert.equal(echo.event.data.message.id, "m-claimed");
  await waitFor(() => lastQueueState(h.frames), "queue_state after claim");
});

test("discarded only refreshes the queue and never echoes a message", async () => {
  const fake = makeAgent({ status: "running" });
  const h = harness({ agent: fake.agent });
  h.bridge.routeHostEvent("agent/inbox/discarded", {
    agent: fake.agent,
    message: userMessage({ id: "m-drop", text: "删掉" }),
  });
  assert.equal(h.frames.filter((f) => f.event?.type === "user/message").length, 0);
  await waitFor(() => lastQueueState(h.frames), "queue_state after discard");
});
