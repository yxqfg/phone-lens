// Runtime regression tests for the work bridge's command dispatch path.
// Uses the real WorkBridge with a fake host/client; no dsh boot or network.
import test from "node:test";
import assert from "node:assert/strict";

import { WorkBridge } from "../src/work/bridge.ts";

function harness({ liveAgent = null, resolveAgent, execute } = {}) {
  const frames = [];
  const calls = { resolve: 0, list: 0, execute: 0 };
  const descriptors = [
    { name: "compact", definitionId: "@deepseek-ai/dsh-command-compact" },
    { name: "permission", definitionId: "@deepseek-ai/dsh-permission-presets" },
    { name: "plan", definitionId: "@deepseek-ai/dsh-plan-mode" },
    { name: "deploy", definitionId: "acme/deploy" },
  ];
  const sc = {
    async resolveAgent(sessionId) {
      calls.resolve++;
      return resolveAgent ? resolveAgent(sessionId) : { agent: liveAgent };
    },
  };
  const ctx = {
    get(name) {
      if (name === "agents") return { get: () => liveAgent };
      if (name === "sessionController") return sc;
      if (name === "commands") {
        return {
          async list() {
            calls.list++;
            return descriptors;
          },
          async execute(agent, line) {
            calls.execute++;
            return execute ? execute(agent, line) : {
              commandId: "cid-1",
              result: { kind: "success", text: "ok" },
            };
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
      send(raw) { frames.push(JSON.parse(raw)); },
    },
    sessionId: "S",
    lastSeenAt: Date.now(),
    deviceId: "test",
    deviceName: "test",
  };
  return { bridge, frames, calls, client, descriptors };
}

async function send(h, overrides = {}) {
  const reqId = `req-${Math.random()}`;
  h.bridge.onClientMessage(h.client, {
    type: "work_send",
    reqId,
    sessionId: "S",
    requestId: overrides.requestId ?? `send-${Math.random()}`,
    text: overrides.text ?? "/compact",
    mode: "queue",
    ...overrides,
  });
  for (let i = 0; i < 50 && !h.frames.some((f) => f.type === "work_ack" && f.reqId === reqId); i++) {
    await new Promise((resolve) => setTimeout(resolve, 2));
  }
  const frame = h.frames.find((f) => f.type === "work_ack" && f.reqId === reqId);
  assert.ok(frame, "command send must receive an ack");
  return frame;
}

test("cold command send resumes through sessionController before listing and executing", async () => {
  const agent = { id: "resumed" };
  let listedWith = null;
  let executedWith = null;
  const h = harness({
    resolveAgent: async () => ({ agent }),
    execute: async (a) => {
      executedWith = a;
      return { commandId: "cid-cold", result: { kind: "success", text: "compacted" } };
    },
  });
  // Replace commands.list so we can assert the resumed agent identity.
  const originalGet = h.bridge.ctx.get;
  h.bridge.ctx.get = (name) => {
    const svc = originalGet(name);
    if (name === "commands") {
      return {
        ...svc,
        async list(a) { listedWith = a; return h.descriptors; },
      };
    }
    return svc;
  };
  const ack = await send(h, { text: "/compact" });
  assert.equal(h.calls.resolve, 1);
  assert.equal(listedWith, agent);
  assert.equal(executedWith, agent);
  assert.equal(h.calls.execute, 1);
  assert.equal(ack.ok, true);
  assert.equal(ack.data.command.commandId, "cid-cold");
});

test("live command send keeps the zero-resume fast path", async () => {
  const h = harness({ liveAgent: { id: "live" } });
  const ack = await send(h);
  assert.equal(ack.ok, true);
  assert.equal(h.calls.resolve, 0);
  assert.equal(h.calls.execute, 1);
});

test("session resolve failure returns a readable rejection and never executes", async () => {
  const h = harness({
    resolveAgent: async () => ({ error: { code: "session/not-found", message: "gone" } }),
  });
  const ack = await send(h);
  assert.equal(ack.ok, false);
  assert.match(ack.reason, /会话不存在/);
  assert.equal(h.calls.execute, 0);
});

test("standalone command with text returns a split plan without executing", async () => {
  const h = harness({ liveAgent: { id: "live" } });
  const ack = await send(h, { text: "/compact 分析当前代码" });
  assert.equal(ack.ok, false);
  assert.equal(h.calls.execute, 0);
  assert.deepEqual(ack.data.commandPlan, {
    action: "split",
    command: "/compact",
    prompt: "分析当前代码",
  });
});

test("parameter and commandWithPrompt commands keep their trailing text", async () => {
  const h = harness({ liveAgent: { id: "live" } });
  const permission = await send(h, { text: "/permission auto" });
  const plan = await send(h, { text: "/plan 设计登录方案" });
  assert.equal(permission.ok, true);
  assert.equal(plan.ok, true);
  assert.equal(h.calls.execute, 2);
});

test("same requestId and line share an in-flight command attempt", async () => {
  let release;
  let executions = 0;
  const gate = new Promise((resolve) => { release = resolve; });
  const h = harness({
    liveAgent: { id: "live" },
    execute: async () => {
      executions++;
      await gate;
      return { commandId: "cid-shared", result: { kind: "success", text: "ok" } };
    },
  });
  const options = { requestId: "same-send", text: "/compact" };
  const first = send(h, options);
  const second = send(h, options);
  await new Promise((resolve) => setTimeout(resolve, 20));
  release();
  const [a, b] = await Promise.all([first, second]);
  assert.equal(a.ok, true);
  assert.equal(b.ok, true);
  assert.equal(executions, 1);
});

test("a settled successful command attempt is replayed on retry", async () => {
  let executions = 0;
  const h = harness({
    liveAgent: { id: "live" },
    execute: async () => {
      executions++;
      return { commandId: "cid-replay", result: { kind: "success", text: "ok" } };
    },
  });
  const options = { requestId: "same-send", text: "/compact" };
  assert.equal((await send(h, options)).ok, true);
  assert.equal((await send(h, options)).ok, true);
  assert.equal(executions, 1);
});

test("clientGroupId is echoed but does not split or alter command execution", async () => {
  const h = harness({ liveAgent: { id: "live" } });
  const ack = await send(h, { clientGroupId: "g1", text: "/compact" });
  assert.equal(ack.ok, true);
  assert.equal(ack.data.clientGroupId, "g1");
  assert.equal(h.calls.execute, 1);
});

test("a settled FAILING command attempt is not replayed: an explicit retry re-executes", async () => {
  let executions = 0;
  const h = harness({
    liveAgent: { id: "live" },
    execute: async () => {
      executions++;
      if (executions === 1) throw new Error("transient host failure");
      return { commandId: "cid-retry", result: { kind: "success", text: "ok" } };
    },
  });
  const options = { requestId: "same-send", text: "/compact" };

  const first = await send(h, options);
  assert.equal(first.ok, false);
  assert.match(first.reason, /命令执行失败/);

  const second = await send(h, options);
  assert.equal(second.ok, true);
  assert.equal(second.data.command.commandId, "cid-retry");
  assert.equal(executions, 2, "a settled failure must be retryable, not replayed for 15 minutes");
});
