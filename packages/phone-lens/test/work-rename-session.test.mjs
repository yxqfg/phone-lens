// Runtime regression tests for the work bridge's session rename endpoint
// (1.2.7 work_rename_session). Uses the real WorkBridge with a fake host.
import test from "node:test";
import assert from "node:assert/strict";

import { WorkBridge } from "../src/work/bridge.ts";

function harness({ rename } = {}) {
  const frames = [];
  const calls = [];
  const sc = {
    async list() {
      return [
        {
          sessionId: "S1",
          cwd: "C:\\demo\\app",
          projections: { values: { title: "旧标题" } },
        },
      ];
    },
    async rename(request, signal) {
      calls.push({ request, signal });
      if (rename) return rename(request, signal);
      return { title: request.title, seq: 42 };
    },
  };
  const ctx = {
    get(name) {
      return name === "sessionController" ? sc : undefined;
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
  return { bridge, frames, calls, client };
}

async function send(h, msg) {
  const reqId = `req-${Math.random()}`;
  h.bridge.onClientMessage(h.client, { ...msg, reqId });
  // awaitController probes before declaring the controller absent — poll.
  for (let i = 0; i < 3000; i++) {
    const frame = h.frames.find(
      (f) => f.type === "work_ack" && f.reqId === reqId,
    );
    if (frame) return frame;
    await new Promise((resolve) => setTimeout(resolve, 2));
  }
  assert.fail("work_rename_session must answer with an ack");
}

test("work_rename_session: trim 后转发 sessionController.rename 并回显 accepted title", async () => {
  const h = harness();
  const ack = await send(h, {
    type: "work_rename_session",
    sessionId: "S1",
    title: "  新标题  ",
  });
  assert.equal(ack.ok, true);
  assert.equal(h.calls.length, 1);
  assert.deepEqual(h.calls[0].request, { sessionId: "S1", title: "新标题" });
  assert.ok(h.calls[0].signal instanceof AbortSignal, "必须带超时信号");
  assert.equal(ack.data.sessionId, "S1");
  assert.equal(ack.data.title, "新标题");
});

test("work_rename_session: 空标题本地拒绝，不触达 dsh", async () => {
  const h = harness();
  const ack = await send(h, {
    type: "work_rename_session",
    sessionId: "S1",
    title: "   ",
  });
  assert.equal(ack.ok, false);
  assert.equal(ack.reason, "会话名称不能为空");
  assert.equal(h.calls.length, 0);
});

test("work_rename_session: session/title-invalid 映射为可读文案", async () => {
  const h = harness({
    rename: async () => {
      const error = new Error("session title must contain visible characters");
      error.code = "session/title-invalid";
      throw error;
    },
  });
  const ack = await send(h, {
    type: "work_rename_session",
    sessionId: "S1",
    title: "x",
  });
  assert.equal(ack.ok, false);
  assert.equal(ack.reason, "会话名称不能为空");
});

test("work_rename_session: 冷会话恢复失败(session/not-found)映射为不存在文案", async () => {
  const h = harness({
    rename: async () => {
      const error = new Error("gone");
      error.code = "session/not-found";
      throw error;
    },
  });
  const ack = await send(h, {
    type: "work_rename_session",
    sessionId: "S9",
    title: "x",
  });
  assert.equal(ack.ok, false);
  assert.equal(ack.reason, "会话不存在(可能已被删除)");
});

test("work_rename_session: dsh 回显的规范化标题作为 accepted title", async () => {
  const h = harness({
    rename: async (request) => ({ title: `${request.title}!`, seq: 7 }),
  });
  const ack = await send(h, {
    type: "work_rename_session",
    sessionId: "S1",
    title: "新标题",
  });
  assert.equal(ack.ok, true);
  assert.equal(ack.data.title, "新标题!");
});
