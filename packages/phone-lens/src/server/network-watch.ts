/**
 * LAN address watcher (需求3): the pairing QR embeds `lanAddresses()[0]`, so a
 * Wi-Fi switch / DHCP lease change silently invalidates every already-open
 * panel's QR. The server binds 0.0.0.0 (no rebind needed), so the host can
 * simply notice the address set changed and tell the views to re-fetch.
 *
 * Design constraints:
 * - The snapshot is a pure signature string — same addresses + port = same QR
 *   content, so compare signatures, never interface names.
 * - DHCP / APIPA flaps produce transient one-off changes; require the new
 *   signature to be observed `confirmations` times in a row (default 2) before
 *   firing. An A→B→A flap never fires (B is never seen twice).
 * - Every callback is contained: a throwing snapshot/onChange must never kill
 *   the host (setInterval callback throws are fatal).
 */

/** Stable signature of everything the pairing payload depends on. */
export function networkSignature(addrs: { ip: string }[], port: number): string {
  return `${port}|${addrs.map((a) => a.ip).join(",")}`;
}

export interface ObserveResult {
  /** Baseline to persist for the next observation. */
  prev: string;
  /** The pending new signature (null when back at baseline). */
  candidate: string | null;
  /** Consecutive identical observations of `candidate`. */
  count: number;
  /** true exactly once, when the candidate has been confirmed. */
  fire: boolean;
}

/**
 * Pure confirmation state machine (exported so tests need no real 5s clock).
 *
 * `candidate` defaults to null, which keeps the classic 4-argument form
 * (`observe(prev, next, count, confirmations)`) working: any two consecutive
 * differing readings fire. The watcher passes its own candidate so a B→D→D
 * sequence confirms D, while B→D→A does not fire at all.
 */
export function observe(
  prev: string,
  next: string,
  count: number,
  confirmations = 2,
  candidate: string | null = null,
): ObserveResult {
  const need = Math.max(1, Math.floor(confirmations));
  if (next === prev) return { prev, candidate: null, count: 0, fire: false };
  // When the caller supplies no candidate (the classic 4-arg form), any two
  // consecutive differing readings confirm. Otherwise the new signature must
  // repeat identically; a different value restarts the confirmation count.
  const continued = candidate === null || candidate === next;
  const confirmed = continued ? count + 1 : 1;
  if (confirmed >= need) return { prev: next, candidate: null, count: 0, fire: true };
  return { prev, candidate: next, count: confirmed, fire: false };
}

export interface NetworkWatcherOptions {
  /** Current signature (lanAddresses + port); called every tick. */
  snapshot: () => string;
  /** Called once per confirmed change, with the new signature. */
  onChange: (signature: string) => void;
  intervalMs?: number;
  confirmations?: number;
}

/**
 * Start polling the network signature. The first snapshot only primes the
 * baseline (never fires). Returns a disposer; the interval is unref'd so a
 * linked dev host can still exit on its own.
 */
export function startNetworkWatcher(opts: NetworkWatcherOptions): () => void {
  const intervalMs = opts.intervalMs ?? 5_000;
  const confirmations = opts.confirmations ?? 2;
  let prev = "";
  let primed = false;
  try {
    prev = opts.snapshot();
    primed = true;
  } catch {
    // first read failed: adopt the first successful one as the baseline
  }
  let candidate: string | null = null;
  let count = 0;
  let stopped = false;

  const tick = () => {
    if (stopped) return;
    let next: string;
    try {
      next = opts.snapshot();
    } catch {
      return;
    }
    if (!primed) {
      prev = next;
      primed = true;
      return;
    }
    const result = observe(prev, next, count, confirmations, candidate);
    prev = result.prev;
    candidate = result.candidate;
    count = result.count;
    if (result.fire) {
      try {
        opts.onChange(result.prev);
      } catch {
        // a broken consumer must not take the interval down
      }
    }
  };

  const timer = setInterval(tick, intervalMs);
  const unref = (timer as unknown as { unref?: () => void }).unref;
  if (typeof unref === "function") unref.call(timer);

  return () => {
    stopped = true;
    clearInterval(timer);
  };
}
