// 需求5 host-side subagent directory tests. Uses the real WorkBridge with a
// fake host (subagents.listChildren + agents.get) — same posture as
// work-session-search.test.mjs.
import test from "node:test";
import assert from "node:assert/strict";

import { WorkBridge } from "../src/work/bridge.ts";

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function harness({ children, descendants, agents = {}, listThrows = false, clientSessionId = "S1" } = {}) {
  const frames = [];
  const handlers = new Map();
  const fail = () => {
    const err = new Error("SUBAGENT_UNAVAILABLE: listing failed");
    err.code = "SUBAGENT_UNAVAILABLE";
    throw err;
  };
  const subagents =
    children === undefined && descendants === undefined
      ? undefined
      : {
          ...(children !== undefined
            ? {
                async listChildren(sessionId) {
                  if (listThrows) fail();
                  return typeof children === "function" ? children(sessionId) : children;
                },
              }
            : {}),
          ...(descendants !== undefined
            ? {
                async listDescendants(sessionId) {
                  if (listThrows) fail();
                  return typeof descendants === "function" ? descendants(sessionId) : descendants;
                },
              }
            : {}),
        };
  const agentsSvc = {
    get(id) {
      return agents[id];
    },
  };
  const ctx = {
    get(name) {
      if (name === "subagents") return subagents;
      if (name === "agents") return agentsSvc;
      return undefined;
    },
    on(name, handler) {
      handlers.set(name, handler);
      return () => handlers.delete(name);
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
    sessionId: clientSessionId,
    lastSeenAt: Date.now(),
    deviceId: "test",
    deviceName: "test",
  };
  // pushSubagents iterates this.clients; inject the fake directly (the class
  // field is private at compile time only — the test loader strips types)
  bridge.clients.add(client);
  return { bridge, frames, client, handlers, ctx };
}

async function request(h, sessionId = "S1") {
  const reqId = `req-${Math.random()}`;
  h.bridge.onClientMessage(h.client, { type: "subagents_req", reqId, sessionId });
  let ack = null;
  for (let i = 0; i < 200 && !ack; i++) {
    ack = h.frames.find((f) => f.type === "work_ack" && f.reqId === reqId) ?? null;
    if (!ack) await sleep(2);
  }
  assert.ok(ack, "subagents_req must answer with an ack");
  return ack;
}

test("subagents_req: maps direct children and refines running via agents", async () => {
  const h = harness({
    children: [
      { kind: "child", id: "C1", label: "调研登录页崩溃", mode: "continuable", activity: "running", hasChildren: false },
      { kind: "child", id: "C2", mode: "one-shot", activity: "inactive" },
      { kind: "root", id: "NOT-A-CHILD", activity: "running" },
    ],
    agents: {
      S1: { status: "running" },
      C1: { status: "running" },
      C2: { status: "idle" },
    },
  });
  const ack = await request(h);
  assert.equal(ack.ok, true);
  assert.equal(ack.data.parentAvailable, true);
  assert.deepEqual(ack.data.subagents, [
    { id: "C1", label: "调研登录页崩溃", mode: "continuable", running: true, activity: "running", hasChildren: false },
    { id: "C2", mode: "one-shot", running: false, activity: "inactive" },
  ]);
  h.bridge.dispose();
});

test("subagents_req: agents service unavailable degrades to the activity flag", async () => {
  // agents entry missing → running falls back to activity === "running"
  const h = harness({
    children: [{ kind: "child", id: "C1", activity: "running" }],
    agents: { S1: { status: "running" } },
  });
  const ack = await request(h);
  assert.equal(ack.ok, true);
  assert.equal(ack.data.subagents[0].running, true);
  h.bridge.dispose();
});

test("subagents_req: listDescendants fallback keeps direct children only", async () => {
  const h = harness({
    descendants: [
      { kind: "child", id: "C1", parentId: "S1", depth: 1, activity: "running", mode: "continuable", label: "调研", hasChildren: true },
      { kind: "child", id: "C1a", parentId: "C1", depth: 2, activity: "inactive", mode: "one-shot" },
      { kind: "diagnostic", id: "C2", parentId: "S1", depth: 1, reason: "unsupported" },
    ],
    agents: { S1: { status: "running" }, C1: { status: "running" } },
  });
  const ack = await request(h);
  assert.equal(ack.ok, true);
  assert.deepEqual(ack.data.subagents, [
    { id: "C1", label: "调研", mode: "continuable", running: true, activity: "running", hasChildren: true },
  ]);
  h.bridge.dispose();
});

test("subagents_req: missing subagents service answers ok:false", async () => {
  const h = harness({ children: undefined });
  const ack = await request(h);
  assert.equal(ack.ok, false);
  assert.match(ack.reason, /不支持子代理目录/);
  h.bridge.dispose();
});

test("subagents_req: listChildren throwing answers ok:false and never throws", async () => {
  const h = harness({ children: [], listThrows: true });
  const ack = await request(h);
  assert.equal(ack.ok, false);
  assert.match(ack.reason, /子代理目录读取失败/);
  h.bridge.dispose();
});

test("subagents_req: refuses a session this connection is not subscribed to", async () => {
  const h = harness({ children: [{ kind: "child", id: "C1" }], clientSessionId: "OTHER" });
  const ack = await request(h, "S1");
  assert.equal(ack.ok, false);
  assert.equal(ack.data, undefined);
  h.bridge.dispose();
});

test("legacy two-arg subagent event shape still maps (parent, child)", () => {
  const h = harness({ children: [] });
  assert.deepEqual(h.bridge.subagentPairFromEvent({ session: { sessionId: "S1" } }, { session: { sessionId: "C1" } }), {
    parent: "S1",
    child: "C1",
  });
  // current shape is preferred when both fields are present
  assert.deepEqual(h.bridge.subagentPairFromEvent({ parentSessionId: "S9", id: "C9" }), { parent: "S9", child: "C9" });
  h.bridge.dispose();
});

test("subagent/start and /end trigger a debounced directory push", async () => {
  const h = harness({
    children: [{ kind: "child", id: "C1", label: "修复依赖", mode: "one-shot", activity: "running" }],
    agents: { S1: { status: "running" }, C1: { status: "running" } },
  });
  h.bridge.ensureWiring();
  const start = h.handlers.get("subagent/start");
  assert.ok(typeof start === "function", "subagent/start tap must be registered");
  const end = h.handlers.get("subagent/end");
  assert.ok(typeof end === "function", "subagent/end tap must be registered");

  // current dsh shape: one SubagentRunInfo payload carrying parentSessionId + id
  start({ parentSessionId: "S1", id: "C1", provider: "spawn", local: true });
  let pushed = null;
  for (let i = 0; i < 200 && !pushed; i++) {
    pushed = h.frames.find((f) => f.type === "subagents") ?? null;
    if (!pushed) await sleep(5);
  }
  assert.ok(pushed, "a subagents frame must be pushed");
  assert.equal(pushed.sessionId, "S1");
  assert.equal(pushed.subagents[0].id, "C1");
  assert.equal(pushed.parentAvailable, true);

  // agent/status on the known child also schedules a push (child→parent map)
  const before = h.frames.filter((f) => f.type === "subagents").length;
  h.bridge.routeHostEvent("agent/status", { agent: { session: { sessionId: "C1" } }, status: "running" });
  let after = before;
  for (let i = 0; i < 200 && after === before; i++) {
    await sleep(5);
    after = h.frames.filter((f) => f.type === "subagents").length;
  }
  assert.ok(after > before, "a child agent/status flip pushes the parent directory");
  h.bridge.dispose();
});
