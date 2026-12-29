// Runtime regression tests for the work bridge's session_search endpoint
// (1.2.5 dialogue-content search; 1.3.8 dsh 0.4.0 searchStream integration).
// Uses the real WorkBridge with a fake host.
import test from "node:test";
import assert from "node:assert/strict";

import { WorkBridge } from "../src/work/bridge.ts";

const DEFAULT_LIST = [
  {
    sessionId: "S1",
    cwd: "C:\\demo\\app",
    projections: { values: { title: "登录页崩溃" } },
  },
  { sessionId: "S2", cwd: "C:\\demo\\other" },
];

function harness({
  searchStream,
  search,
  list = DEFAULT_LIST,
  controller = true,
  sessionSearch,
} = {}) {
  const frames = [];
  const sc = controller
    ? {
        async list() {
          return list;
        },
        ...(searchStream !== null
          ? {
              async *searchStream(request, signal) {
                if (searchStream) {
                  yield* searchStream(request, signal);
                  return;
                }
                yield {
                  type: "matches",
                  items: [
                    {
                      sessionId: "S1",
                      title: "索引里的标题",
                      field: "response",
                      snippet: `命中「${request.query}」的片段`,
                      highlights: [{ start: 3, end: 3 + String(request.query).length }],
                    },
                    {
                      sessionId: "S2",
                      field: "thinking",
                      snippet: "另一段命中",
                      highlights: [{ start: 0, end: 2 }],
                    },
                  ],
                };
                yield { type: "done", hasMore: false, available: true, complete: true };
              },
            }
          : {}),
        ...(search !== undefined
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
      if (name === "sessionSearch") return sessionSearch;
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

async function search(h, msg = {}) {
  const reqId = `req-${Math.random()}`;
  h.bridge.onClientMessage(h.client, {
    type: "session_search",
    reqId,
    query: "登录",
    ...msg,
  });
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

test("session_search: searchStream(request, signal) 返回 field/highlights/title 并补 cwd", async () => {
  let seenRequest = null;
  let seenSignal = null;
  const h = harness({
    searchStream: async function* (request, signal) {
      seenRequest = request;
      seenSignal = signal;
      yield {
        type: "matches",
        items: [
          {
            sessionId: "S1",
            title: "索引里的标题",
            field: "response",
            snippet: "修复登录页的空指针崩溃",
            highlights: [{ start: 2, end: 4 }],
          },
          {
            sessionId: "S2",
            field: "thinking",
            snippet: "另一段命中",
            highlights: [{ start: 0, end: 2 }, { start: 999, end: 1000 }],
          },
        ],
      };
      yield { type: "done", hasMore: true, available: true, complete: true };
    },
  });
  const frame = await search(h, { query: "登录" });
  assert.equal(seenRequest.query, "登录", "query 必须包在 request 对象里");
  assert.ok(seenSignal, "AbortSignal 必须传给 dsh（超时/新搜索取消）");
  assert.equal(frame.type, "session_search_result");
  assert.equal(frame.query, "登录");
  assert.equal(frame.hasMore, true);
  assert.equal(frame.available, true);
  assert.equal(frame.complete, true);
  assert.equal(frame.unavailable, undefined);
  assert.equal(frame.items.length, 2);
  // dsh 命中自带 title 时优先用它；cwd 从 sc.list() join。
  assert.deepEqual(frame.items[0], {
    sessionId: "S1",
    title: "索引里的标题",
    cwd: "C:\\demo\\app",
    snippet: "修复登录页的空指针崩溃",
    field: "response",
    highlights: [{ start: 2, end: 4 }],
  });
  // 无 title 的命中:列表也没有标题 → 不伪造;越界 highlight 被丢弃。
  assert.deepEqual(frame.items[1], {
    sessionId: "S2",
    cwd: "C:\\demo\\other",
    snippet: "另一段命中",
    field: "thinking",
    highlights: [{ start: 0, end: 2 }],
  });
  assert.equal("available" in frame, true);
  assert.equal("expanded" in frame, false);
  assert.equal("continuation" in frame, false);
});

test("session_search: 分页参数 expanded/seen/continuation 透传并回显", async () => {
  let seenRequest = null;
  const h = harness({
    searchStream: async function* (request) {
      seenRequest = request;
      yield { type: "done", hasMore: false, available: true, complete: true };
    },
  });
  const frame = await search(h, {
    query: "登录",
    expanded: true,
    seen: ["S1", "S2", 5],
    continuation: true,
  });
  assert.equal(seenRequest.expanded, true);
  assert.deepEqual(seenRequest.seen, ["S1", "S2"]);
  assert.equal(seenRequest.continuation, true);
  assert.equal(frame.expanded, true);
  assert.equal(frame.continuation, true);
  assert.equal(frame.items.length, 0);
});

test("session_search: 索引未建完 complete=false + progress.state 透传", async () => {
  const h = harness({
    searchStream: async function* () {
      yield {
        type: "matches",
        items: [
          {
            sessionId: "S1",
            field: "prompt",
            snippet: "登录失败",
            highlights: [{ start: 0, end: 2 }],
          },
        ],
      };
      yield {
        type: "done",
        hasMore: false,
        available: true,
        complete: false,
        progress: { state: "indexing" },
      };
    },
  });
  const frame = await search(h);
  assert.equal(frame.complete, false);
  assert.equal(frame.indexState, "indexing");
  assert.equal(frame.available, true);
  assert.equal(frame.items.length, 1);
});

test("session_search: done.available=false → unavailable（部署未挂索引）", async () => {
  const h = harness({
    searchStream: async function* () {
      yield { type: "done", hasMore: false, available: false, complete: true };
    },
  });
  const frame = await search(h);
  assert.equal(frame.unavailable, true);
  assert.deepEqual(frame.items, []);
  assert.equal(frame.hasMore, false);
});

test("session_search: 旧 dsh 只有 search() 时回退旧协议（query 仍需对象包装）", async () => {
  let legacyRequest = null;
  const h = harness({
    searchStream: null,
    search: async (request) => {
      legacyRequest = request;
      return {
        items: [
          { sessionId: "S1", snippet: `命中「${request.query}」的片段` },
          { sessionId: "S2", snippet: "另一段命中" },
        ],
        hasMore: false,
      };
    },
  });
  const frame = await search(h);
  assert.ok(legacyRequest && typeof legacyRequest === "object");
  assert.equal(legacyRequest.query, "登录");
  assert.equal(frame.items.length, 2);
  assert.equal(frame.items[0].title, "登录页崩溃");
  assert.equal(frame.items[0].field, undefined);
  assert.equal(frame.unavailable, undefined);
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

test("session_search: 没有 sessionController → unavailable(旧 host)", async () => {
  const h = harness({ controller: false });
  const frame = await search(h);
  assert.equal(frame.unavailable, true);
});

test("session_search: provider 抛 disabled/unavailable 都降级为 unavailable", async () => {
  for (const message of [
    "session search is unavailable: this deployment does not mount @deepseek-ai/dsh-session-query",
    'SessionSearchError: session search is disabled (code SESSION_SEARCH_DISABLED)',
  ]) {
    const h = harness({
      searchStream: async function* () {
        throw new Error(message);
      },
    });
    const frame = await search(h);
    assert.equal(frame.unavailable, true, message);
  }
});

test("session_search: 普通失败带 error 且不中断后续搜索", async () => {
  let fail = true;
  const h = harness({
    searchStream: async function* (request) {
      const query = String(request?.query ?? "");
      if (fail) throw new Error("boom");
      yield {
        type: "matches",
        items: [{ sessionId: "S1", snippet: `ok:${query}` }],
      };
      yield { type: "done", hasMore: true, available: true, complete: true };
    },
  });
  const first = await search(h, { query: "a" });
  assert.equal(first.error !== undefined, true);
  fail = false;
  const second = await search(h, { query: "b" });
  assert.equal(second.error, undefined);
  assert.equal(second.hasMore, true);
  assert.equal(second.items[0].snippet, "ok:b");
});

test("session_search: 新搜索会中止在途搜索，旧结果不落帧", async () => {
  const h = harness({
    searchStream: async function* (request, signal) {
      if (request.query === "旧") {
        await new Promise((resolve) => {
          signal.addEventListener("abort", resolve, { once: true });
          setTimeout(resolve, 200);
        });
        return;
      }
      yield {
        type: "matches",
        items: [{ sessionId: "NEW", snippet: "新结果" }],
      };
      yield { type: "done", hasMore: false, available: true, complete: true };
    },
  });
  const oldReq = "req-old";
  h.bridge.onClientMessage(h.client, {
    type: "session_search",
    reqId: oldReq,
    query: "旧",
  });
  await new Promise((resolve) => setTimeout(resolve, 10));
  const fresh = await search(h, { query: "新" });
  assert.equal(fresh.items[0].sessionId, "NEW");
  assert.equal(
    h.frames.some((f) => f.type === "session_search_result" && f.reqId === oldReq),
    false,
    "被取代的旧搜索不得再回帧",
  );
});

// ── 1.4.0: within-session search (session_search.sessionId) ──────────────────
// dsh 0.4.0 ctx.sessionSearch.searchSession returns matches carrying the real
// journal event seq/time. The host sorts them by (seq, field) and drops title
// hits so the App can jump to the exact round and drive its search navigator.

test("session_search(sessionId): calls searchSession, sorts by seq/field, keeps seq/time", async () => {
  let seenQuery = null;
  let seenOptions = null;
  const h = harness({
    sessionSearch: {
      capabilities: () => ({ enabled: true, maxLimit: 100 }),
      async searchSession(query, options) {
        seenQuery = query;
        seenOptions = options;
        // deliberately out of order + duplicate + title + bad seq
        return {
          sessionId: "S1",
          cwd: "C:\demo\app",
          hasMore: true,
          complete: false,
          items: [
            {
              field: "response",
              seq: 10,
              time: 1700,
              snippet: "登录失败的处理",
              highlights: [{ start: 0, end: 2 }],
            },
            {
              field: "thinking",
              seq: 10,
              time: 1700,
              snippet: "先看登录逻辑",
              highlights: [{ start: 1, end: 3 }],
            },
            { field: "prompt", seq: 3, time: 1000, snippet: "登录报错", highlights: [{ start: 0, end: 2 }] },
            { field: "prompt", seq: 3, time: 1000, snippet: "登录报错 duplicate" },
            { field: "title", seq: 0, time: 900, snippet: "登录页" },
            { field: "response", seq: -1, time: 500, snippet: "bad seq" },
            { field: "response", seq: 4.5, time: 500, snippet: "non-integer seq" },
            { field: "tool-result", seq: 6, time: 1200, snippet: "result", highlights: [{ start: 0, end: 1 }, { start: 99, end: 100 }] },
          ],
        };
      },
    },
  });
  const frame = await search(h, { query: "登录", sessionId: "S1" });
  assert.equal(seenQuery.sessionId, "S1");
  assert.equal(seenQuery.query, "登录");
  assert.ok(seenQuery.fields.includes("prompt"));
  assert.equal(seenQuery.fields.includes("title"), false, "title excluded");
  assert.equal(seenQuery.limit, 100);
  assert.ok(seenOptions.signal, "AbortSignal passed to searchSession");
  assert.equal(frame.sessionId, "S1");
  assert.equal(frame.within, true);
  assert.equal(frame.available, true);
  assert.equal(frame.complete, false);
  assert.equal(frame.hasMore, true);
  assert.deepEqual(
    frame.items.map((i) => [i.seq, i.field]),
    [
      [3, "prompt"],
      [6, "tool-result"],
      [10, "thinking"],
      [10, "response"],
    ],
  );
  assert.equal(frame.items[0].cwd, "C:\demo\app");
  assert.equal(frame.items[1].highlights.length, 1, "out-of-range highlight dropped");
  assert.equal(frame.items[2].time, 1700);
});

test("session_search(sessionId): provider missing / disabled / not indexed → unavailable or error", async () => {
  // no sessionSearch service at all
  let h = harness({ controller: false });
  let frame = await search(h, { query: "登录", sessionId: "S1" });
  assert.equal(frame.unavailable, true);
  assert.equal(frame.sessionId, "S1");
  assert.equal(frame.within, true);

  // disabled service
  h = harness({
    sessionSearch: {
      capabilities: () => ({ enabled: false, maxLimit: 100 }),
      searchSession: async () => {
        throw new Error("should not be called");
      },
    },
  });
  frame = await search(h, { query: "登录", sessionId: "S1" });
  assert.equal(frame.unavailable, true);

  // session not indexed yet → error (App falls back to local scan)
  h = harness({
    sessionSearch: {
      capabilities: () => ({ enabled: true, maxLimit: 100 }),
      async searchSession() {
        throw new Error('session "S1" is not stored (SESSION_SEARCH_SESSION_NOT_FOUND)');
      },
    },
  });
  frame = await search(h, { query: "登录", sessionId: "S1" });
  assert.equal(frame.unavailable, undefined);
  assert.match(frame.error, /SESSION_SEARCH_SESSION_NOT_FOUND/);
});

test("session_search(sessionId): respects capabilities().maxLimit", async () => {
  let seenQuery = null;
  const h = harness({
    sessionSearch: {
      capabilities: () => ({ enabled: true, maxLimit: 20 }),
      async searchSession(query) {
        seenQuery = query;
        return { sessionId: "S1", hasMore: false, complete: true, items: [] };
      },
    },
  });
  await search(h, { query: "x", sessionId: "S1" });
  assert.equal(seenQuery.limit, 20);
});

test("work_hello advertises sessionSearchWithin", () => {
  const h = harness();
  h.bridge.sendHello(h.client);
  const hello = h.frames.find((f) => f.type === "work_hello");
  assert.ok(hello, "hello must be sent");
  assert.equal(hello.capabilities.sessionSearch, true);
  assert.equal(hello.capabilities.sessionSearchWithin, true);
});
