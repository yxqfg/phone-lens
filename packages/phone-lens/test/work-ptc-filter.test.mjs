// Runtime regression tests for PTC nested sub-call filtering in the work
// bridge: nested `cua` sub-calls under `cua_run_code` must not flood the phone
// timeline; root rows carry a ptcCount and snapshot rows drop ptc-dispatch
// detail events. Uses the real WorkBridge with a fake host/client.
import test from "node:test";
import assert from "node:assert/strict";

import { WorkBridge } from "../src/work/bridge.ts";

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function harness({ readSession, scEvents } = {}) {
  const frames = [];
  const handlers = new Map();
  const sessionQuery = readSession
    ? { readSession: (sessionId) => Promise.resolve(readSession(sessionId)) }
    : undefined;
  const sc = scEvents
    ? {
        async events(args) {
          return scEvents(args);
        },
      }
    : undefined;
  const ctx = {
    get(name) {
      if (name === "sessionQuery") return sessionQuery;
      if (name === "sessionController") return sc;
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
    sessionId: "S1",
    lastSeenAt: Date.now(),
    deviceId: "test",
    deviceName: "test",
  };
  bridge.clients.add(client);
  bridge.setEnabled(true);
  return { bridge, frames, client, handlers };
}

function toolCallFrames(frames) {
  return frames.filter((f) => f.type === "session_event" && f.event?.type === "tool/call");
}

function toolResultFrames(frames) {
  return frames.filter((f) => f.type === "session_event" && f.event?.type === "tool/result");
}

function firePre(h, exec) {
  const handler = h.handlers.get("tools/pre-execute");
  assert.equal(typeof handler, "function", "tools/pre-execute tap must be registered");
  let nextCalls = 0;
  const ret = handler(exec, () => {
    nextCalls++;
    return "next";
  });
  assert.equal(nextCalls, 1, "pre-execute must always call next()");
  assert.equal(ret, "next");
}

function fireResult(h, exec, result = { content: [] }) {
  const handler = h.handlers.get("tools/result");
  assert.equal(typeof handler, "function", "tools/result tap must be registered");
  handler(exec, result);
}

test("ptc nested pre-execute is not echoed as tool/call; root call is", () => {
  const h = harness();
  const agent = { sessionId: "S1" };

  // nested via callId convention only (no parent)
  firePre(h, { agent, callId: "root-1:ptc:1", rootCallId: "root-1", name: "cua", arguments: { method: "getState" } });
  // nested via parent token (rootCallId present too)
  firePre(h, { agent, callId: "root-1:ptc:2", rootCallId: "root-1", name: "cua", arguments: { method: "activate" }, parent: { token: "ptc-token", host: "host" } });
  // nested via parent token only, no rootCallId
  firePre(h, { agent, callId: "root-1:ptc:3", name: "cua", arguments: {}, parent: { token: "ptc-token", host: "host" } });
  assert.equal(toolCallFrames(h.frames).length, 0, "nested pre-execute must not echo tool/call");

  // root call: callId === rootCallId, no parent
  firePre(h, { agent, callId: "root-1", rootCallId: "root-1", name: "cua_run_code", arguments: { code: "..." } });
  const calls = toolCallFrames(h.frames);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].event.data.callId, "root-1");
  assert.equal(calls[0].event.data.name, "cua_run_code");

  // legacy root shape (no rootCallId/parent at all)
  firePre(h, { agent, callId: "legacy-1", name: "read_file", arguments: {} });
  assert.equal(toolCallFrames(h.frames).length, 2);
  assert.equal(toolCallFrames(h.frames)[1].event.data.callId, "legacy-1");
  h.bridge.dispose();
});

test("ptc nested results do not echo; root result carries ptcCount and clears it", () => {
  const h = harness();
  const agent = { sessionId: "S1" };
  const root = { agent, callId: "root-2", rootCallId: "root-2", name: "cua_run_code", arguments: {} };
  firePre(h, root);
  const childA = { agent, callId: "root-2:ptc:1", rootCallId: "root-2", name: "cua", arguments: { method: "getState" } };
  const childB = { agent, callId: "root-2:ptc:2", rootCallId: "root-2", name: "cua", arguments: { method: "activate" }, parent: { token: "t", host: "h" } };
  firePre(h, childA);
  firePre(h, childB);
  fireResult(h, childA, { content: [{ type: "text", text: "state" }] });
  fireResult(h, childB, { content: [] });
  assert.equal(toolResultFrames(h.frames).length, 0, "nested results must not echo");
  assert.equal(h.bridge.ptcChildCounts.get("root-2"), 2);

  fireResult(h, root, { content: [{ type: "text", text: "done" }] });
  const results = toolResultFrames(h.frames);
  assert.equal(results.length, 1);
  assert.equal(results[0].event.data.callId, "root-2");
  assert.equal(results[0].event.data.ptcCount, 2);
  assert.equal(h.bridge.ptcChildCounts.has("root-2"), false, "root result must clear the tally");

  // a root with no nested calls carries no ptcCount
  const root2 = { agent, callId: "root-3", rootCallId: "root-3", name: "cua_run_code", arguments: {} };
  firePre(h, root2);
  fireResult(h, root2, { content: [] });
  const second = toolResultFrames(h.frames)[1];
  assert.equal(second.event.data.callId, "root-3");
  assert.equal("ptcCount" in second.event.data, false);
  h.bridge.dispose();
});

test("root pre-execute discards a stale ptc tally", () => {
  const h = harness();
  const agent = { sessionId: "S1" };
  h.bridge.ptcChildCounts.set("stale-root", 4);
  const root = { agent, callId: "stale-root", rootCallId: "stale-root", name: "cua_run_code", arguments: {} };
  firePre(h, root);
  fireResult(h, root, { content: [] });
  const results = toolResultFrames(h.frames);
  assert.equal(results.length, 1);
  assert.equal("ptcCount" in results[0].event.data, false);
  assert.equal(h.bridge.ptcChildCounts.size, 0);
  h.bridge.dispose();
});

test("snapshot filters ptc-dispatch events and annotates root tool/call with ptcCount", async () => {
  const rawEvents = [
    { type: "user/message", seq: 1, time: 1000, data: { message: { source: { kind: "user" }, content: [{ type: "text", text: "hi" }] } } },
    { type: "system/message", seq: 2, time: 1001, data: { content: "prompt injection" } },
    { type: "tool/call", seq: 3, time: 1002, data: { callId: "root-4", name: "cua_run_code", arguments: {} } },
    { type: "tool/ptc-dispatch-start", seq: 4, time: 1003, data: { rootCallId: "root-4", callId: "root-4:ptc:1", name: "cua" } },
    { type: "tool/ptc-dispatch-start", seq: 5, time: 1004, data: { rootCallId: "root-4", callId: "root-4:ptc:2", name: "cua" } },
    { type: "tool/ptc-dispatch-start", seq: 6, time: 1005, data: { rootCallId: "root-4", callId: "root-4:ptc:3", name: "cua" } },
    { type: "tool/ptc-dispatch", seq: 7, time: 1006, data: { rootCallId: "root-4", callId: "root-4:ptc:1" } },
    { type: "tool/result", seq: 8, time: 1007, data: { callId: "root-4", message: { role: "tool", toolCallId: "root-4", content: [], isError: false } } },
    { type: "tool/call", seq: 9, time: 1008, data: { callId: "plain-1", name: "read_file", arguments: {} } },
  ];
  const h = harness({
    readSession: () => ({ session: { cwd: "C:\\demo\\ws" }, events: rawEvents }),
  });
  await h.bridge.pushSnapshot(h.client, "S1");
  const snaps = h.frames.filter((f) => f.type === "session_snapshot");
  assert.equal(snaps.length, 1);
  const evs = snaps[0].events;
  assert.equal(evs.some((e) => e.type === "tool/ptc-dispatch" || e.type === "tool/ptc-dispatch-start"), false);
  assert.equal(evs.some((e) => e.type === "system/message"), false);
  assert.deepEqual(evs.map((e) => e.seq), [1, 3, 8, 9]);
  const rootCall = evs.find((e) => e.type === "tool/call" && e.data.callId === "root-4");
  assert.equal(rootCall.data.ptcCount, 3);
  const plainCall = evs.find((e) => e.type === "tool/call" && e.data.callId === "plain-1");
  assert.equal("ptcCount" in plainCall.data, false);
  // raw journal objects must not be mutated
  assert.equal("ptcCount" in rawEvents[2].data, false);
  assert.equal(snaps[0].lastSeq, 9);
  assert.equal(snaps[0].headSeq, 9);
  h.bridge.dispose();
});

test("history_page applies the same ptc filtering and ptcCount annotation", async () => {
  const rawEvents = [
    { type: "developer/message", seq: 1, time: 1, data: {} },
    { type: "tool/call", seq: 2, time: 2, data: { callId: "root-5", name: "cua_run_code", arguments: {} } },
    { type: "tool/ptc-dispatch-start", seq: 3, time: 3, data: { rootCallId: "root-5" } },
    { type: "tool/ptc-dispatch-start", seq: 4, time: 4, data: { rootCallId: "root-5" } },
    { type: "tool/ptc-dispatch", seq: 5, time: 5, data: { rootCallId: "root-5" } },
  ];
  const h = harness({
    scEvents: () => ({ records: rawEvents.map((event) => ({ type: "event", event })), hasMore: false }),
  });
  const reqId = "hist-1";
  h.bridge.onClientMessage(h.client, { type: "history_page", reqId, sessionId: "S1", maxMessages: 60 });
  for (let i = 0; i < 100 && !h.frames.some((f) => f.type === "work_ack" && f.reqId === reqId); i++) await sleep(2);
  const ack = h.frames.find((f) => f.type === "work_ack" && f.reqId === reqId);
  assert.ok(ack, "history_page must answer with an ack");
  assert.equal(ack.ok, true);
  const snap = h.frames.find((f) => f.type === "session_snapshot");
  assert.ok(snap, "history_page must send a snapshot frame");
  assert.deepEqual(snap.events.map((e) => e.seq), [2]);
  assert.equal(snap.events[0].data.ptcCount, 2);
  h.bridge.dispose();
});

test("cua_run_code arguments drop the PTC code on both live echo and snapshot", async () => {
  const h = harness();
  const agent = { sessionId: "S1" };
  // live echo: code stripped, description kept, original exec untouched
  const args = { code: "await cua.activate({title:'x'})", description: "激活画图窗口" };
  const exec = { agent, callId: "root-6", rootCallId: "root-6", name: "cua_run_code", arguments: args };
  firePre(h, exec);
  const calls = toolCallFrames(h.frames);
  assert.equal(calls.length, 1);
  assert.deepEqual(calls[0].event.data.arguments, { description: "激活画图窗口" });
  assert.equal(exec.arguments.code, "await cua.activate({title:'x'})", "exec arguments must not be mutated");

  // other tools pass through untouched
  firePre(h, { agent, callId: "root-7", rootCallId: "root-7", name: "pwsh", arguments: { command: "ls", description: "列目录" } });
  assert.deepEqual(toolCallFrames(h.frames)[1].event.data.arguments, { command: "ls", description: "列目录" });

  // snapshot: string arguments parsed, code stripped, raw row untouched
  const rawEvents = [
    { type: "tool/call", seq: 1, time: 1, data: { callId: "root-8", name: "cua_run_code", arguments: JSON.stringify({ code: "const x = 1; await cua.getState()", description: "读取界面" }) } },
    { type: "tool/ptc-dispatch-start", seq: 2, time: 2, data: { rootCallId: "root-8" } },
    { type: "tool/call", seq: 3, time: 3, data: { callId: "root-9", name: "read_file", arguments: JSON.stringify({ path: "a.ts" }) } },
  ];
  const h2 = harness({ readSession: () => ({ session: {}, events: rawEvents }) });
  await h2.bridge.pushSnapshot(h2.client, "S1");
  const snap = h2.frames.find((f) => f.type === "session_snapshot");
  const cuaCall = snap.events.find((e) => e.type === "tool/call" && e.data.callId === "root-8");
  assert.deepEqual(JSON.parse(cuaCall.data.arguments), { description: "读取界面" });
  assert.equal(cuaCall.data.ptcCount, 1);
  const other = snap.events.find((e) => e.type === "tool/call" && e.data.callId === "root-9");
  assert.equal(other.data.arguments, JSON.stringify({ path: "a.ts" }));
  // raw journal row untouched
  assert.ok(String(rawEvents[0].data.arguments).includes("cua.getState"));
  h.bridge.dispose();
  h2.bridge.dispose();
});

test("legacy dsh execs without parent/rootCallId keep echoing tool calls and results", () => {
  const h = harness();
  const agent = { session: { id: "S1" } };
  const exec = { agent, callId: "legacy-2", name: "read_file", arguments: { path: "a.ts" } };
  firePre(h, exec);
  fireResult(h, exec, { content: [{ type: "text", text: "ok" }], isError: false });
  const calls = toolCallFrames(h.frames);
  const results = toolResultFrames(h.frames);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].event.data.callId, "legacy-2");
  assert.equal(results.length, 1);
  assert.equal(results[0].event.data.callId, "legacy-2");
  assert.equal(results[0].event.data.message.toolCallId, "legacy-2");
  assert.equal("ptcCount" in results[0].event.data, false);
  h.bridge.dispose();
});
