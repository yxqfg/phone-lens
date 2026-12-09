// Runtime regression tests for the work bridge's session_search endpoint
// (1.2.5 dialogue-content search). Uses the real WorkBridge with a fake host.
import test from "node:test";
import assert from "node:assert/strict";

import { WorkBridge } from "../src/work/bridge.ts";

function harness({ search, list, controller = true } = {}) {
  const frames = [];
  const sc = controller
    ? {
        async list() {
          return (
            list ?? [
              {
                sessionId: "S1",
                cwd: "C:\\demo\\app",
                projections: { values: { title: "登录页崩溃" } },
              },
              { sessionId: "S2", cwd: "C:\\demo\\other" },
            ]
          );
        },
        ...(search !== null
          ? {
              async search(query, signal) {
                if (search) return search(query, signal);
                return {
                  items: [
                    { sessionId: "S1", snippet: `命中「${query}」的片段` },
                    { sessionId: "S2", snippet: "另一段命中" },
                  ],
                  hasMore: false,
                };
              },
            }
          : {}),
      }
    : undefined;
  const ctx = {
    get(name) {
      if (name === "sessionController") return sc;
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
  return { bridge, frames, client };
}

async function search(h, query = "登录") {
  const reqId = `req-${Math.random()}`;
  h.bridge.onClientMessage(h.client, { type: "session_search", reqId, query });
  // awaitController probes up to 5s before declaring the controller absent —
  // poll long enough for the legacy-host case to answer.
  for (let i = 0; i < 3000; i++) {
    const frame = h.frames.find(
      (f) => f.type === "session_search_result" && f.reqId === reqId,
    );
    if (frame) return frame;
    await new Promise((resolve) => setTimeout(resolve, 2));
  }
  assert.fail("session_search must answer with a result frame");
}

test("session_search: 返回命中并补全 title/cwd(query 必须以 {query} 传给 dsh)", async () => {
  let seenRequest = null;
  const h = harness({
    search: async (request) => {
      seenRequest = request;
      return {
        items: [
          { sessionId: "S1", snippet: `命中「${request.query}」的片段` },
          { sessionId: "S2", snippet: "另一段命中" },
        ],
        hasMore: false,
      };
    },
  });
  const frame = await search(h, "登录");
  // dsh 的 Remote 包装层签名是 search(request, signal) —— 传字符串会让它
  // 内部对 undefined.query 调 .trim() 抛 TypeError。
  assert.ok(seenRequest && typeof seenRequest === "object", "query 必须包在 request 对象里");
  assert.equal(seenRequest.query, "登录");
  assert.equal(frame.type, "session_search_result");
  assert.equal(frame.query, "登录");
  assert.equal(frame.hasMore, false);
  assert.equal(frame.unavailable, undefined);
  assert.equal(frame.items.length, 2);
  assert.deepEqual(frame.items[0], {
    sessionId: "S1",
    title: "登录页崩溃",
    cwd: "C:\\demo\\app",
    snippet: "命中「登录」的片段",
  });
  // 列表里没有 title 的会话仍然返回(裸行),只缺 title 提示
  assert.deepEqual(frame.items[1], {
    sessionId: "S2",
    cwd: "C:\\demo\\other",
    snippet: "另一段命中",
  });
});

test("session_search: 空关键词直接 ack 拒绝", async () => {
  const h = harness();
  const reqId = "req-empty";
  h.bridge.onClientMessage(h.client, {
    type: "session_search",
    reqId,
    query: "   ",
  });
  for (let i = 0; i < 100; i++) {
    const ack = h.frames.find((f) => f.type === "work_ack" && f.reqId === reqId);
    if (ack) {
      assert.equal(ack.ok, false);
      return;
    }
    await new Promise((resolve) => setTimeout(resolve, 2));
  }
  assert.fail("empty query must be rejected");
});

test("session_search: 部署未挂载 sessionQuery → unavailable", async () => {
  const h = harness({ search: null });
  const frame = await search(h);
  assert.equal(frame.unavailable, true);
  assert.deepEqual(frame.items, []);
  assert.equal(frame.hasMore, false);
});

test("session_search: 没有 sessionController → unavailable(旧 host)", async () => {
  const h = harness({ controller: false });
  const frame = await search(h);
  assert.equal(frame.unavailable, true);
});

test("session_search: provider 抛 unavailable 也降级为 unavailable", async () => {
  const h = harness({
    search: async () => {
      throw new Error(
        "session search is unavailable: this deployment does not mount @deepseek-ai/dsh-session-query",
      );
    },
  });
  const frame = await search(h);
  assert.equal(frame.unavailable, true);
});

test("session_search: 普通失败带 error 且不中断后续搜索", async () => {
  let fail = true;
  const h = harness({
    search: async (request) => {
      const query = String(request?.query ?? "");
      if (fail) throw new Error("boom");
      return { items: [{ sessionId: "S1", snippet: `ok:${query}` }], hasMore: true };
    },
  });
  const first = await search(h, "a");
  assert.equal(first.error !== undefined, true);
  fail = false;
  const second = await search(h, "b");
  assert.equal(second.error, undefined);
  assert.equal(second.hasMore, true);
  assert.equal(second.items[0].snippet, "ok:b");
});
