/**
 * Pure in-memory dedupe for command execution attempts (1.2.3).
 *
 * Why: `commands.execute()` mints its own commandId and has no host-level
 * requestId idempotency, so a phone retry reusing the same requestId could run
 * a side-effecting command (e.g. /compact) twice.
 *
 * Semantics:
 * - while an attempt is in flight, every caller with the same key shares the
 *   same promise — a timeout retry cannot start a second execution;
 * - a settled SUCCESS stays replayable until `ttlMs` (so a retry after a lost
 *   ack returns the same commandId instead of executing again);
 * - a settled FAILURE is removed immediately (0 ms retention). A transient
 *   failure (host hiccup, check the readable ack) must be retryable: keeping
 *   it for the full TTL would trap the user in the same error forever;
 * - completed entries are capped (oldest-first eviction); in-flight entries
 *   are never evicted because that would allow the duplicate execution this
 *   cache exists to prevent.
 *
 * Kept dependency-free so it can be unit-tested with node --test.
 */

/** Settled ack payload of one command attempt (ok + optional reason/data). */
export interface CommandAttemptOutcome {
  ok: boolean;
  reason?: string;
  data?: Record<string, unknown>;
}

interface AttemptEntry<T> {
  outcome: Promise<T>;
  /** Set only for settled SUCCESSES; failures are deleted on settle. */
  completedAt?: number;
}

export interface CommandAttemptCacheOptions {
  /** Replay window for settled successes. */
  ttlMs: number;
  /** Maximum retained entries (settled successes; in-flight entries are kept
   *  beyond the cap rather than dropped). */
  maxEntries: number;
  /** Injectable clock for tests. Defaults to Date.now. */
  now?: () => number;
}

export class CommandAttemptCache<T extends CommandAttemptOutcome> {
  private entries = new Map<string, AttemptEntry<T>>();
  private readonly ttlMs: number;
  private readonly maxEntries: number;
  private readonly now: () => number;

  constructor(options: CommandAttemptCacheOptions) {
    this.ttlMs = options.ttlMs;
    this.maxEntries = options.maxEntries;
    this.now = options.now ?? Date.now;
  }

  get size(): number {
    return this.entries.size;
  }

  has(key: string): boolean {
    return this.entries.has(key);
  }

  clear(): void {
    this.entries.clear();
  }

  /**
   * Run `run` once per key, or join/replay an existing attempt.
   * The returned promise never gains an extra rejection path from this cache
   * (bookkeeping handlers are attached without replacing `run`'s outcome).
   */
  async run(key: string, run: () => Promise<T>): Promise<T> {
    const now = this.now();
    this.prune(now);
    const existing = this.entries.get(key);
    if (existing) return existing.outcome;

    const outcome = Promise.resolve().then(run);
    const entry: AttemptEntry<T> = { outcome };
    this.entries.set(key, entry);
    // Settle bookkeeping. This handler is registered before the caller's await
    // continuation, so by the time the bridge writes the ack the cache state
    // already matches the outcome (success kept, failure dropped).
    void outcome.then(
      (value) => {
        if (value?.ok === true) {
          const settledAt = this.now();
          entry.completedAt = settledAt;
          this.prune(settledAt);
          this.enforceCap();
          return;
        }
        // Failure: 0 ms retention → an explicit retry starts a fresh attempt.
        // Concurrent waiters already hold the same promise and still get the
        // failure; only a NEW caller after this point re-executes.
        if (this.entries.get(key) === entry) this.entries.delete(key);
      },
      () => {
        // A rejection from the executor is surfaced to the caller unchanged;
        // just drop the entry so a later retry can run again.
        if (this.entries.get(key) === entry) this.entries.delete(key);
      },
    );
    this.enforceCap();
    return outcome;
  }

  /** Drop settled successes older than the replay window. */
  private prune(now: number): void {
    for (const [key, entry] of this.entries) {
      if (entry.completedAt !== undefined && now - entry.completedAt > this.ttlMs) {
        this.entries.delete(key);
      }
    }
  }

  /** Evict the oldest settled successes; never an in-flight attempt. */
  private enforceCap(): void {
    if (this.entries.size <= this.maxEntries) return;
    for (const [key, entry] of this.entries) {
      if (this.entries.size <= this.maxEntries) return;
      if (entry.completedAt !== undefined) this.entries.delete(key);
    }
  }
}
