/**
 * Pure slash-command helpers shared by the work bridge's catalog and command
 * dispatch. Kept free of host/cordis dependencies so the classification can be
 * unit-tested (node --test) without booting dsh.
 *
 * The host's `commands.execute()` only resolves canonical lowercase names —
 * alias resolution is a CLIENT concern (the desktop web UI ships its own copy),
 * so the phone bridge carries one too: a `/压缩` typed on the phone must select
 * the same command as on the desktop.
 */
import type { WorkCommandInputMode } from "../types.js";

/** One first-party command identity + its zh/en spellings and composer mode. */
export interface BuiltinCommandToken {
  pkg: string;
  en: string;
  zh: string;
  inputMode: WorkCommandInputMode;
}

/**
 * First-party command identities (mirrors the host's dsh-commands builtin
 * table). inputMode is this bridge's composer-grammar classification of the
 * command's own handler contract — read from the dsh command source, not
 * guessed from the hint text:
 * - plan's handler steers the trailing message into the session (`/plan <msg>`
 *   = enter plan mode + prompt), so it is commandWithPrompt;
 * - compact/export take no argument (export rejects a path), so they are
 *   standalone — the phone must split `/compact 正文` instead of dropping 正文;
 * - goal/feedback consume free-form text (`/goal <objective>`,
 *   `/feedback <text>`), so they are commandText — the whole line must ride
 *   commands.execute();
 * - permission takes one STRUCTURED parameter (a preset name the phone picks
 *   from its catalog), so it is parameter — free text is not a valid preset
 *   and a mobile composer should not pass a typed body to it.
 * The host catalog is third-party-open: a descriptor that matches neither a
 * builtin definitionId nor a builtin name defaults to `parameter` (the
 * conservative "keep passing the trailing text as command args" behavior).
 */
export const BUILTIN_COMMAND_TOKENS: BuiltinCommandToken[] = [
  { pkg: "@deepseek-ai/dsh-command-goal", en: "goal", zh: "目标", inputMode: "commandText" },
  { pkg: "@deepseek-ai/dsh-plan-mode", en: "plan", zh: "计划", inputMode: "commandWithPrompt" },
  { pkg: "@deepseek-ai/dsh-command-feedback", en: "feedback", zh: "反馈", inputMode: "commandText" },
  { pkg: "@deepseek-ai/dsh-command-compact", en: "compact", zh: "压缩", inputMode: "standalone" },
  { pkg: "@deepseek-ai/dsh-permission-presets", en: "permission", zh: "权限", inputMode: "parameter" },
  { pkg: "@deepseek-ai/dsh-session-log-export", en: "export", zh: "导出", inputMode: "standalone" },
];

const BUILTIN_INPUT_MODE_BY_PKG = new Map(BUILTIN_COMMAND_TOKENS.map((c) => [c.pkg, c.inputMode]));
const BUILTIN_INPUT_MODE_BY_NAME = new Map(BUILTIN_COMMAND_TOKENS.map((c) => [c.en, c.inputMode]));

/** Extra spellings (en+zh) selecting a first-party definition, for the phone UI. */
export function commandAliases(descriptor: any): string[] {
  const id = descriptor?.definitionId;
  if (typeof id !== "string") return [];
  const hit = BUILTIN_COMMAND_TOKENS.find((c) => c.pkg === id);
  return hit ? [hit.en, hit.zh] : [];
}

/**
 * Resolve a typed token (canonical name, zh or en alias) against the agent's
 * effective catalog — exact scoped names win, aliases only select their
 * first-party definition (same precedence as the host's resolveCommand).
 */
export function resolveCommandToken(token: string, descriptors: any[]): any | undefined {
  const lower = token.toLowerCase();
  const exact = descriptors.find((d) => typeof d?.name === "string" && d.name === lower);
  if (exact) return exact;
  const hit = BUILTIN_COMMAND_TOKENS.find((c) => c.en === lower || c.zh === token);
  if (!hit) return undefined;
  return descriptors.find((d) => d?.definitionId === hit.pkg);
}

/**
 * Composer-grammar classification for one host descriptor: definitionId wins
 * (the stable plugin identity), the canonical name is the fallback for hosts
 * that strip definitionId, and anything third-party defaults to `parameter`.
 */
export function commandInputMode(descriptor: any): WorkCommandInputMode {
  const id = typeof descriptor?.definitionId === "string" ? descriptor.definitionId : "";
  const byPkg = BUILTIN_INPUT_MODE_BY_PKG.get(id);
  if (byPkg) return byPkg;
  const name = typeof descriptor?.name === "string" ? descriptor.name.toLowerCase() : "";
  return BUILTIN_INPUT_MODE_BY_NAME.get(name) ?? "parameter";
}

/**
 * The 1.2.3 split plan for a standalone command carrying trailing text.
 * `undefined` = no split (bare command, non-standalone, or whitespace-only
 * body). The returned command is the CANONICAL name (aliases such as `/压缩`
 * resolve to `/compact` before this runs).
 */
export function standaloneSplitPlan(
  descriptor: any,
  rawInput: string,
): { command: string; prompt: string } | undefined {
  if (commandInputMode(descriptor) !== "standalone") return undefined;
  const prompt = typeof rawInput === "string" ? rawInput.trim() : "";
  if (!prompt) return undefined;
  const name = typeof descriptor?.name === "string" ? descriptor.name.trim() : "";
  if (!name) return undefined;
  return { command: `/${name}`, prompt };
}
