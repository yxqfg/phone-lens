// Runtime regression tests for outgoing-event payload trimming (dsh 0.4.0):
// `assistant/message`/`assistant/attempt` carry `data.stream` (the complete
// streamed chunk log — ~45% of a real 0.4.0-rc.1 session journal) and
// `message.source.replayState`; the phone never reads either, so snapshots and
// history pages must ship copies without them (raw journal rows untouched).
import test from "node:test";
import assert from "node:assert/strict";

import { WorkBridge } from "../src/work/bridge.ts";

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function harness({ readSession, scEvents } = {}) {
  const frames = [];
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
    on() {
      return () => {};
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
  return { bridge, frames, client };
}

function rawAssistant(seq) {
  return {
    type: "assistant/message",
    seq,
    time: 1000 + seq,
    data: {
      turn: 1,
      step: 1,
      message: {
        role: "assistant",
        id: `m${seq}`,
        content: [{ type: "text", text: "进度：正在检查。" }],
        source: {
          kind: "assistant",
          provider: "deepseek",
          model: "model-x",
          replayState: { token: "opaque-replay-state" },
        },
      },
      usage: { inputTokens: 10, outputTokens: 5 },
      stream: [{ type: "text-delta", text: "进度：正在检查。" }],
    },
  };
}

test("snapshot strips assistant data.stream and message.source.replayState without mutating raw rows", async () => {
  const raw = rawAssistant(3);
  const user = {
    type: "user/message",
    seq: 1,
    time: 1001,
    data: {
      content: [{ type: "text", text: "hi" }],
      source: { kind: "user" },
      role: "user",
      id: "u1",
    },
  };
  const h = harness({
    readSession: () => ({ session: { cwd: "C:\\demo\\ws" }, events: [user, raw] }),
  });
  await h.bridge.pushSnapshot(h.client, "S1");
  const snap = h.frames.find((f) => f.type === "session_snapshot");
  assert.ok(snap, "snapshot frame expected");
  const am = snap.events.find((e) => e.type === "assistant/message");
  assert.ok(am, "assistant/message must survive");
  assert.equal("stream" in am.data, false, "data.stream must be stripped");
  assert.equal("replayState" in am.data.message.source, false, "replayState must be stripped");
  assert.equal(am.data.message.source.provider, "deepseek", "other source fields survive");
  assert.deepEqual(am.data.message.content, [
    { type: "text", text: "进度：正在检查。" },
  ]);
  // raw journal rows untouched
  assert.ok(Array.isArray(raw.data.stream), "raw stream must stay on the journal row");
  assert.ok("replayState" in raw.data.message.source, "raw replayState must stay");
  h.bridge.dispose();
});

test("history_page strips the same payloads (assistant/attempt included)", async () => {
  const rawEvents = [
    rawAssistant(2),
    {
      type: "assistant/attempt",
      seq: 3,
      time: 1003,
      data: { turn: 1, step: 2, stream: [{ type: "text-delta", text: "x" }] },
    },
  ];
  const h = harness({
    scEvents: () => ({ records: rawEvents.map((event) => ({ type: "event", event })), hasMore: false }),
  });
  const reqId = "hist-trim";
  h.bridge.onClientMessage(h.client, { type: "history_page", reqId, sessionId: "S1", maxMessages: 60 });
  for (let i = 0; i < 100 && !h.frames.some((f) => f.type === "work_ack" && f.reqId === reqId); i++) {
    await sleep(2);
  }
  const snap = h.frames.find((f) => f.type === "session_snapshot");
  assert.ok(snap, "history_page must send a snapshot frame");
  const am = snap.events.find((e) => e.type === "assistant/message");
  assert.equal("stream" in am.data, false);
  assert.equal("replayState" in am.data.message.source, false);
  const att = snap.events.find((e) => e.type === "assistant/attempt");
  assert.ok(att, "assistant/attempt must survive");
  assert.equal("stream" in att.data, false, "attempt stream must be stripped");
  // raw rows untouched
  assert.ok(Array.isArray(rawEvents[0].data.stream));
  assert.ok(Array.isArray(rawEvents[1].data.stream));
  h.bridge.dispose();
});
