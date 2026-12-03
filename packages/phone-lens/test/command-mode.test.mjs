// Pure host-side tests for the slash-command catalog helpers (1.2.3).
// Runtime: Node's built-in test runner + type stripping (node --test test/).
// command-mode.ts imports types only, so no dsh/host boot is required.
import test from "node:test";
import assert from "node:assert/strict";
import {
  BUILTIN_COMMAND_TOKENS,
  commandAliases,
  commandInputMode,
  resolveCommandToken,
  standaloneSplitPlan,
} from "../src/work/command-mode.ts";

const EXPECTED_MODES = {
  goal: "commandText",
  plan: "commandWithPrompt",
  feedback: "commandText",
  compact: "standalone",
  permission: "parameter",
  export: "standalone",
};

test("builtin tokens carry the six first-party identities and modes", () => {
  assert.equal(BUILTIN_COMMAND_TOKENS.length, 6);
  const byName = new Map(BUILTIN_COMMAND_TOKENS.map((c) => [c.en, c.inputMode]));
  for (const [name, mode] of Object.entries(EXPECTED_MODES)) {
    assert.equal(byName.get(name), mode, `builtin ${name}`);
  }
});

test("definitionId classification wins", () => {
  for (const token of BUILTIN_COMMAND_TOKENS) {
    assert.equal(commandInputMode({ definitionId: token.pkg, name: "renamed-by-host" }), token.inputMode);
  }
});

test("name classification covers hosts that strip definitionId", () => {
  for (const [name, mode] of Object.entries(EXPECTED_MODES)) {
    assert.equal(commandInputMode({ name }), mode);
  }
  assert.equal(commandInputMode({ name: "COMPACT" }), "standalone");
});

test("third-party and malformed descriptors default to parameter", () => {
  assert.equal(commandInputMode({ definitionId: "acme/plugin", name: "deploy" }), "parameter");
  assert.equal(commandInputMode({ name: "unknown-command" }), "parameter");
  assert.equal(commandInputMode({}), "parameter");
  assert.equal(commandInputMode(null), "parameter");
  assert.equal(commandInputMode({ name: 42 }), "parameter");
  // A third-party descriptor that reuses a builtin NAME is classified by that
  // name (the requirement's "definitionId/name 一方" fallback).
  assert.equal(commandInputMode({ definitionId: "acme/plugin", name: "compact" }), "standalone");
});

test("commandAliases only enriches first-party definitionIds", () => {
  assert.deepEqual(commandAliases({ definitionId: "@deepseek-ai/dsh-command-compact" }), ["compact", "压缩"]);
  assert.deepEqual(commandAliases({ definitionId: "acme/plugin", name: "deploy" }), []);
  assert.deepEqual(commandAliases({ name: "compact" }), []);
});

test("resolveCommandToken prefers an exact canonical name", () => {
  const descriptors = [
    { name: "compact", definitionId: "@deepseek-ai/dsh-command-compact" },
    { name: "deploy", definitionId: "acme/plugin" },
  ];
  assert.equal(resolveCommandToken("compact", descriptors), descriptors[0]);
  assert.equal(resolveCommandToken("deploy", descriptors), descriptors[1]);
});

test("resolveCommandToken resolves zh/en builtin aliases to the first-party definition", () => {
  const descriptors = [
    { name: "compact", definitionId: "@deepseek-ai/dsh-command-compact" },
    { name: "plan", definitionId: "@deepseek-ai/dsh-plan-mode" },
  ];
  assert.equal(resolveCommandToken("压缩", descriptors), descriptors[0]);
  assert.equal(resolveCommandToken("compress", descriptors), undefined);
  assert.equal(resolveCommandToken("plan", descriptors), descriptors[1]);
});

test("resolveCommandToken refuses an alias whose definition is not mounted", () => {
  const descriptors = [{ name: "deploy", definitionId: "acme/plugin" }];
  assert.equal(resolveCommandToken("压缩", descriptors), undefined);
  assert.equal(resolveCommandToken("nope", descriptors), undefined);
});

test("standalone split classification uses the canonical name's mode", () => {
  // The shipped `/compact 正文` defense: the resolved descriptor is standalone,
  // so any non-empty trailing text produces the split plan (not execution).
  const compact = { name: "compact", definitionId: "@deepseek-ai/dsh-command-compact" };
  assert.equal(commandInputMode(compact), "standalone");
  assert.equal(commandInputMode({ name: "plan", definitionId: "@deepseek-ai/dsh-plan-mode" }), "commandWithPrompt");
});

test("standaloneSplitPlan returns the exact commandPlan payload for text after a bare command", () => {
  const compact = { name: "compact", definitionId: "@deepseek-ai/dsh-command-compact" };
  assert.deepEqual(standaloneSplitPlan(compact, "  分析一下这段代码  "), {
    command: "/compact",
    prompt: "分析一下这段代码",
  });
  // Bare command / whitespace-only body → execute normally.
  assert.equal(standaloneSplitPlan(compact, ""), undefined);
  assert.equal(standaloneSplitPlan(compact, "   \n\t"), undefined);
  // Parameter / commandWithPrompt / third-party modes keep the whole line.
  assert.equal(standaloneSplitPlan({ name: "plan", definitionId: "@deepseek-ai/dsh-plan-mode" }, "修复登录页"), undefined);
  assert.equal(standaloneSplitPlan({ name: "permission", definitionId: "@deepseek-ai/dsh-permission-presets" }, "auto"), undefined);
  assert.equal(standaloneSplitPlan({ name: "deploy", definitionId: "acme/plugin" }, "prod"), undefined);
});

test("standaloneSplitPlan aliases resolve to the canonical command name", () => {
  // resolveCommandToken maps /压缩 to the compact descriptor; the plan must
  // carry the canonical /compact (dsh only resolves canonical names).
  const descriptors = [{ name: "compact", definitionId: "@deepseek-ai/dsh-command-compact" }];
  const cmd = resolveCommandToken("压缩", descriptors);
  assert.deepEqual(standaloneSplitPlan(cmd, "清理旧记录"), { command: "/compact", prompt: "清理旧记录" });
});
