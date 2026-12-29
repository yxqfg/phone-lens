/**
 * Workspace-registry row normalization across dsh generations.
 *
 * - dsh ≤ 0.3.x: one workspace record carries its directory as `path`
 *   (fs.realpath at create) plus `title`.
 * - dsh 0.4.0+: the Workspace record names no directory — it holds
 *   `defaultEnvironmentId` and an explicit `sessionIds` account; the
 *   directory lives on `workspaceRegistry.environments.mainDirectory(id)`
 *   (or, as a last-ditch fallback, `environments.get(id).resources[0].path`).
 *
 * The phone's session_list still speaks `{ workspaceId, path, title }` rows
 * (plus an optional `workspaceId` on each session riding the explicit
 * account), so this module adapts both shapes to that wire contract.
 */
import type { WorkWorkspaceRow } from "../types.js";

export interface WorkspaceEnvironmentsLike {
  mainDirectory?: (id: unknown) => string;
  get?: (id: unknown) => { resources?: readonly { path?: unknown }[] } | undefined;
}

/** Physical directory of one workspace row, or undefined when unrecognizable. */
export function workspaceRowDirectory(
  row: any,
  envs?: WorkspaceEnvironmentsLike,
): string | undefined {
  if (typeof row?.path === "string" && row.path) return row.path;
  if (row?.defaultEnvironmentId !== undefined && row.defaultEnvironmentId !== null && envs) {
    try {
      if (typeof envs.mainDirectory === "function") {
        const p = envs.mainDirectory(row.defaultEnvironmentId);
        if (typeof p === "string" && p) return p;
      }
    } catch {
      // fall through to the resources fallback
    }
    try {
      if (typeof envs.get === "function") {
        const p = envs.get(row.defaultEnvironmentId)?.resources?.[0]?.path;
        if (typeof p === "string" && p) return p;
      }
    } catch {
      // unreadable environment — treat the row as unusable
    }
  }
  return undefined;
}

/**
 * Convert raw registry rows (either generation) into wire rows + a
 * sessionId → workspaceId membership map (0.4.0+ only; older rows omit
 * `sessionIds`, leaving the map empty so the phone falls back to cwd).
 */
export function workspaceRowsFromList(
  rows: readonly any[],
  envs?: WorkspaceEnvironmentsLike,
): { rows: WorkWorkspaceRow[]; bySession: Map<string, string>; skipped: number } {
  const out: WorkWorkspaceRow[] = [];
  const bySession = new Map<string, string>();
  let skipped = 0;
  for (const r of rows) {
    // A1F-01: empty/whitespace ids are filtered here so host and phone agree.
    const wid = String(r?.id ?? "").trim();
    const path = workspaceRowDirectory(r, envs);
    if (!wid || typeof path !== "string" || !path) {
      skipped++;
      continue;
    }
    const title = typeof r?.title === "string" && r.title.trim() ? r.title.trim() : undefined;
    out.push({ workspaceId: wid, path, ...(title !== undefined ? { title } : {}) });
    if (Array.isArray(r?.sessionIds)) {
      for (const sid of r.sessionIds) {
        const s = String(sid ?? "").trim();
        if (s) bySession.set(s, wid);
      }
    }
  }
  return { rows: out, bySession, skipped };
}
