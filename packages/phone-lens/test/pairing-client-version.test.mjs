// Static contract checks for the hand-written browser half (lib/client.js).
// There is no bundler/test harness for it (it registers into
// window.__ModuleLoader__), so these assertions pin the H2 version fix and
// the H1 add-device wiring that the host protocol depends on.
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

// lib/client.js is checked in with CRLF line endings on Windows — normalize
// before matching multi-line snippets.
const clientSrc = readFileSync(new URL("../lib/client.js", import.meta.url), "utf8").replace(/\r\n/g, "\n");

test("no raw v-prefixed version templates survive (H2: vv1.2.3)", () => {
  assert.ok(!clientSrc.includes("v${upd.latest}"), "旧模板 v${upd.latest} 必须移除");
  assert.ok(!clientSrc.includes("v${app}"), "手机 App 版本必须走 verLabel");
  assert.ok(!clientSrc.includes("v${host}"), "电脑端版本必须走 verLabel");
});

test("version display goes through verKey/verLabel", () => {
  assert.match(clientSrc, /function verKey\(/);
  assert.match(clientSrc, /function verLabel\(/);
  assert.ok(clientSrc.includes("verLabel(upd.latest)"), "更新提示用 verLabel(upd.latest)");
  assert.ok(clientSrc.includes("verKey(app) !== verKey(host)"), "一致性判断用 verKey 归一化后比较");
  assert.ok(clientSrc.includes("手机 App ${appV} · 电脑端 ${hostV}"), "正常行同时显示两端版本");
  assert.ok(clientSrc.includes("`手机 App ${appV}`"), "host 版本未知时只显示 App");
});

test("add-device flow (H1) is wired end to end", () => {
  for (const needle of [
    "const [addMode, setAddMode] = useState(false)",
    "const [streamPaused, setStreamPaused] = useState(false)",
    "const addModeRef = useRef(false)",
    "function sendView(",
    "function enterAddMode(",
    "function exitAddMode(",
    "set_view_paused",
    "set_add_device_mode",
    'm.type === "stream_paused"',
  ]) {
    assert.ok(clientSrc.includes(needle), `client.js 缺少: ${needle}`);
  }
});

test("QR card stays visible while connected in add mode", () => {
  assert.ok(clientSrc.includes("if (!open || (camOn && !addMode)) return;"), "二维码 effect 条件");
  assert.ok(clientSrc.includes("[open, camOn, addMode, qr]"), "effect 依赖包含 addMode");
  assert.ok(clientSrc.includes("!camOn || addMode"), "二维码区块在 addMode 下也要渲染");
  assert.ok(clientSrc.includes('addMode ? h("div", { className: "lm-qr-title" }, "添加新设备") : null'));
  assert.ok(clientSrc.includes("用新手机扫码配对；配对成功后自动切换为活动设备"));
  assert.ok(clientSrc.includes("← 返回主页"));
});

test("QR button has the three states", () => {
  assert.ok(clientSrc.includes('!camOn ? "↻ 二维码" : addMode ? "↻ 刷新二维码" : "＋ 新增设备"'));
  assert.ok(clientSrc.includes("onClick: camOn && !addMode ? enterAddMode : manualRefreshQr"));
});

test("paused preview has its own placeholders and status order", () => {
  assert.ok(clientSrc.includes("添加新设备中，取景已暂停"));
  assert.ok(clientSrc.includes("取景已暂停（另一窗口正在添加设备）"));
  assert.ok(clientSrc.includes("已连接手机已离线，配对成功后将以新设备为准"));
  // 状态行顺序:addMode → !camOn → previewOffline → previewOff → streamPaused → 预览中
  const addModeAt = clientSrc.indexOf("addMode\n");
  assert.ok(addModeAt > 0);
  assert.ok(clientSrc.indexOf("已连接手机已离线") > addModeAt);
});

test("leaving the add-device view also happens on panel close / WS open", () => {
  assert.ok(clientSrc.includes("if (addModeRef.current) exitAddMode();\n\t\t\t\tsetOpen(!open);"), "FAB 收起前退出");
  assert.ok(clientSrc.includes("if (addModeRef.current) exitAddMode(); setOpen(false);"), "✕ 收起前退出");
  assert.ok(clientSrc.includes("if (addModeRef.current) {"), "onopen 重连后重发暂停/模式");
  assert.ok(clientSrc.includes("if (addModeRef.current && activeId && activeId !== lastActiveId.current) exitAddMode();"), "活动设备变化自动回主页");
});

test("network change auto-refresh is wired (需求3)", () => {
  const idx = clientSrc.indexOf('m.type === "network_changed"');
  assert.ok(idx > 0, "client.js 缺少 network_changed 分支");
  // Inspect the branch body only: it must re-fetch /qr.json, and must NEVER
  // rotate the pairing code on this automatic path.
  const branch = clientSrc.slice(idx, idx + 420);
  assert.ok(branch.includes("void refreshQr(true)"), "网络变化必须重拉 /qr.json");
  assert.ok(!branch.includes("manualRefreshQr"), "自动路径不得作废旧配对码");
  assert.ok(!branch.includes("refresh_pairing"), "自动路径不得发送 refresh_pairing");

  // ws.onopen must re-fetch the QR (covers sleep wake / reconnect / missed broadcast)
  const openIdx = clientSrc.indexOf("ws.onopen = () =>");
  assert.ok(openIdx > 0, "client.js 缺少 ws.onopen");
  const openBody = clientSrc.slice(openIdx, openIdx + 500);
  assert.ok(openBody.includes("void refreshQr()"), "ws.onopen 需重拉二维码");

  // the QR effect must re-fetch a QR cached >10s ago (panel reopened after a
  // network change while disconnected)
  assert.ok(clientSrc.includes("Date.now() - lastQrFetchAt.current > 10_000"), "二维码 effect 缺少 stale 检查");
});

