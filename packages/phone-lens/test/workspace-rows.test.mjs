// dsh 0.4.0 workspace 记录换形适配（workspace-rows.ts）：
// ≤0.3 的 row.path 与 0.4+ 的 defaultEnvironmentId → environments.mainDirectory
// 两种形态都必须映射回同一条 phone 线格式 { workspaceId, path, title }，并且
// 0.4+ 的 sessionIds 显式账户要输出成 bySession 映射。
import test from "node:test";
import assert from "node:assert/strict";

import { workspaceRowDirectory, workspaceRowsFromList } from "../src/work/workspace-rows.ts";

test("workspaceRowDirectory: 旧版 row.path 原样返回", () => {
  const row = { id: "ws1", path: "C:\\work\\alpha", title: "alpha" };
  assert.equal(workspaceRowDirectory(row, undefined), "C:\\work\\alpha");
});

test("workspaceRowDirectory: 0.4+ defaultEnvironmentId → environments.mainDirectory", () => {
  const row = { id: "ws1", title: "alpha", defaultEnvironmentId: "env-1", sessionIds: [] };
  const envs = { mainDirectory: (id) => (id === "env-1" ? "D:\\proj\\alpha" : "") };
  assert.equal(workspaceRowDirectory(row, envs), "D:\\proj\\alpha");
});

test("workspaceRowDirectory: mainDirectory 抛错时回退 resources[0].path", () => {
  const row = { id: "ws1", defaultEnvironmentId: "env-2" };
  const envs = {
    mainDirectory: () => {
      throw new Error("boom");
    },
    get: (id) => (id === "env-2" ? { resources: [{ path: "E:\\data\\beta" }] } : undefined),
  };
  assert.equal(workspaceRowDirectory(row, envs), "E:\\data\\beta");
});

test("workspaceRowDirectory: 无 path 也无可用环境 → undefined", () => {
  assert.equal(workspaceRowDirectory({ id: "ws1", title: "x" }, undefined), undefined);
  assert.equal(workspaceRowDirectory({ id: "ws2", defaultEnvironmentId: "missing" }, { mainDirectory: () => "" }), undefined);
});

test("workspaceRowsFromList: 0.4+ 行 → wire rows + sessionId 账户映射 + 跳过不可用行", () => {
  const envs = {
    mainDirectory: (id) => (id === "env-a" ? "C:\\work\\alpha" : id === "env-b" ? "C:\\work\\beta" : ""),
  };
  const { rows, bySession, skipped } = workspaceRowsFromList(
    [
      { id: "ws-a", title: " Alpha ", defaultEnvironmentId: "env-a", sessionIds: ["s1", "s2"] },
      { id: "ws-b", title: "", defaultEnvironmentId: "env-b", sessionIds: ["s3"] },
      { id: "", title: "bad", defaultEnvironmentId: "env-a" }, // 空 id → 跳过
      { id: "ws-c", title: "broken", defaultEnvironmentId: "env-x" }, // 无目录 → 跳过
    ],
    envs,
  );
  assert.equal(rows.length, 2);
  assert.deepEqual(rows[0], { workspaceId: "ws-a", path: "C:\\work\\alpha", title: "Alpha" });
  assert.deepEqual(rows[1], { workspaceId: "ws-b", path: "C:\\work\\beta" });
  assert.equal(skipped, 2);
  assert.equal(bySession.get("s1"), "ws-a");
  assert.equal(bySession.get("s2"), "ws-a");
  assert.equal(bySession.get("s3"), "ws-b");
});

test("workspaceRowsFromList: 旧版行（无 sessionIds）→ bySession 为空、行为与旧版一致", () => {
  const { rows, bySession, skipped } = workspaceRowsFromList([
    { id: "ws-old", path: "C:/work/alpha", title: "Alpha" },
    { id: "ws-empty-id", path: "", title: "x" },
  ]);
  assert.equal(rows.length, 1);
  assert.equal(bySession.size, 0);
  assert.equal(skipped, 1);
});
