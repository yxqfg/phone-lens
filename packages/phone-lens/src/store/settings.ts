import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";

/**
 * Legacy tri-state projection of the two independent flags. Kept on the HTTP
 * wire so an older cached Web UI page can still read something meaningful.
 */
export type SaveMode = "composer" | "folder" | "both";

export const SAVE_MODES: readonly SaveMode[] = ["composer", "folder", "both"];

export interface AppSettings {
  /** Stage the received photo into the chat composer draft (注入本对话). */
  saveToComposer: boolean;
  /** Write the received photo into saveDir (存至文件夹). Independent of composer. */
  saveToFolder: boolean;
  /** Absolute target folder for saveToFolder. Empty = built-in default (工作目录). */
  saveDir: string;
  /**
   * Master switch for the model-facing camera tools (phone_take_photo /
   * phone_camera_pause / phone_camera_resume). Privacy-sensitive: off means
   * the model can never drive the phone camera; tool calls are denied with a
   * visible reason.
   */
  modelToolsEnabled: boolean;
  /**
   * When true, model-initiated camera tool calls are auto-approved inside the
   * plugin (the host approval dialog is bypassed). When false every call
   * falls through to the host's per-call confirmation. **Defaults to false**:
   * the model must ask before driving the user's phone camera — confirm-free
   * is an explicit opt-IN.
   */
  modelToolsConfirmFree: boolean;
  /**
   * 「工作(Beta)」master switch. **Defaults to false**: the whole work domain
   * (session mirror bridge + /ws/work endpoint + host-side event taps) stays
   * inert until explicitly enabled in the web UI settings — testing code must
   * never lean on the camera receiver's main paths.
   */
  workBetaEnabled: boolean;
}

/**
 * User-facing capture settings, persisted as JSON under the plugin data dir.
 * Stored host-side on purpose: the folder save happens on this machine, and
 * every loopback view (overlay, /view.html) must see the same mode.
 */
export class AppSettingsStore {
  private data: AppSettings;

  constructor(
    /** e.g. ~/.dsh/phone-lens/settings.json */
    private readonly file: string,
    /** Built-in default folder when saveDir is empty. */
    private readonly defaultSaveDir: string,
  ) {
    this.data = { saveToComposer: true, saveToFolder: false, saveDir: "", modelToolsEnabled: true, modelToolsConfirmFree: false, workBetaEnabled: false };
    this.load();
  }

  private load(): void {
    if (!existsSync(this.file)) return;
    try {
      const raw = JSON.parse(readFileSync(this.file, "utf8")) as Partial<AppSettings> & { saveMode?: unknown };
      const hasComposer = typeof raw.saveToComposer === "boolean";
      const hasFolder = typeof raw.saveToFolder === "boolean";
      if (hasComposer) this.data.saveToComposer = raw.saveToComposer as boolean;
      if (hasFolder) this.data.saveToFolder = raw.saveToFolder as boolean;
      // Migration: settings written before the two independent checkboxes
      // carried one tri-state saveMode. Map it once; the new booleans win
      // whenever either of them is present.
      if (!hasComposer && !hasFolder && SAVE_MODES.includes(raw.saveMode as SaveMode)) {
        const mode = raw.saveMode as SaveMode;
        this.data.saveToComposer = mode !== "folder";
        this.data.saveToFolder = mode !== "composer";
      }
      if (typeof raw.saveDir === "string") this.data.saveDir = raw.saveDir;
      if (typeof raw.modelToolsEnabled === "boolean") this.data.modelToolsEnabled = raw.modelToolsEnabled;
      if (typeof raw.modelToolsConfirmFree === "boolean") this.data.modelToolsConfirmFree = raw.modelToolsConfirmFree;
      if (typeof raw.workBetaEnabled === "boolean") this.data.workBetaEnabled = raw.workBetaEnabled;
    } catch {
      // corrupt settings file: start with defaults rather than refuse to boot
    }
  }

  get(): AppSettings {
    return { ...this.data };
  }

  /** Effective absolute folder (resolved default when unset). */
  effectiveSaveDir(): string {
    return this.data.saveDir.trim() || this.defaultSaveDir;
  }

  /** Tri-state projection for the legacy HTTP field (older Web UI pages). */
  legacySaveMode(): SaveMode {
    if (this.data.saveToComposer && this.data.saveToFolder) return "both";
    if (this.data.saveToFolder) return "folder";
    return "composer";
  }

  set(patch: Partial<AppSettings> & { saveMode?: SaveMode }): AppSettings {
    if (typeof patch.saveToComposer === "boolean") this.data.saveToComposer = patch.saveToComposer;
    if (typeof patch.saveToFolder === "boolean") this.data.saveToFolder = patch.saveToFolder;
    // Legacy tri-state patch (an old cached Web UI page): only honoured when
    // the caller sent no booleans of its own.
    if (patch.saveMode && SAVE_MODES.includes(patch.saveMode) &&
        typeof patch.saveToComposer !== "boolean" && typeof patch.saveToFolder !== "boolean") {
      this.data.saveToComposer = patch.saveMode !== "folder";
      this.data.saveToFolder = patch.saveMode !== "composer";
    }
    if (typeof patch.saveDir === "string") {
      // strip wrapping quotes (right-click "copy path" often adds them)
      this.data.saveDir = patch.saveDir.replace(/^["']|["']$/g, "").trim();
    }
    if (typeof patch.modelToolsEnabled === "boolean") this.data.modelToolsEnabled = patch.modelToolsEnabled;
    if (typeof patch.modelToolsConfirmFree === "boolean") this.data.modelToolsConfirmFree = patch.modelToolsConfirmFree;
    if (typeof patch.workBetaEnabled === "boolean") this.data.workBetaEnabled = patch.workBetaEnabled;
    this.persist();
    return this.get();
  }

  private persist(): void {
    try {
      mkdirSync(join(this.file, ".."), { recursive: true });
      const tmp = `${this.file}.tmp`;
      writeFileSync(tmp, JSON.stringify(this.data, null, 2), "utf8");
      renameSync(tmp, this.file);
    } catch {
      // persistence is best-effort; runtime keeps working with in-memory values
    }
  }
}
