import * as os from "node:os";
import QRCode from "qrcode";
import type { LensConfig } from "../types.js";

export interface LanAddress {
  ip: string;
  iface: string;
}

/** Rank an IPv4 candidate: private LAN ranges first, virtual/tethering included. */
export function rankAddress(ip: string): number {
  if (ip.startsWith("192.168.")) return 0; // typical Wi-Fi + Android USB tethering
  if (ip.startsWith("172.")) return 1; // container/iPhone-USB ranges
  if (ip.startsWith("10.")) return 2;
  return 3;
}

/**
 * Sort addresses so the most useful LAN candidate is first. Extracted from
 * lanAddresses() (behaviour unchanged) so the payload tests can feed a fixed
 * list instead of the machine's real interfaces.
 */
export function rankAddresses(addrs: LanAddress[]): LanAddress[] {
  return [...addrs].sort((a, b) => rankAddress(a.ip) - rankAddress(b.ip) || a.ip.localeCompare(b.ip));
}

/** Enumerate LAN IPv4 candidates: private ranges first, virtual/tethering included. */
export function lanAddresses(): LanAddress[] {
  const out: LanAddress[] = [];
  for (const [iface, addrs] of Object.entries(os.networkInterfaces())) {
    for (const addr of addrs ?? []) {
      if (addr.family !== "IPv4" || addr.internal) continue;
      out.push({ ip: addr.address, iface });
    }
  }
  return rankAddresses(out);
}

export interface PairingPayload {
  payload: string;
  urls: string[];
  host: string;
}

/**
 * Pure pairing payload builder. `host` follows the exact historical rule:
 * explicit override, else the highest-ranked LAN address, else loopback.
 */
export function pairingPayload(addrs: { ip: string }[], port: number, code: string, originOverride?: string): PairingPayload {
  const host = originOverride ?? addrs[0]?.ip ?? "127.0.0.1";
  const urls = (addrs.length > 0 ? addrs : [{ ip: "127.0.0.1" }]).map((a) => `http://${a.ip}:${port}`);
  const payload = `lensmate://pair?v=1&host=${encodeURIComponent(host)}&port=${port}&code=${code}`;
  return { payload, urls, host };
}

export interface PairingQr {
  code: string;
  expiresAt: number;
  payload: string;
  urls: string[];
  pngDataUrl: string;
  ascii: string;
}

/** Build the full pairing payload + rendered QR (data URL for browsers, ASCII for terminals). */
export async function buildPairingQr(code: string, expiresAt: number, config: LensConfig, originOverride?: string): Promise<PairingQr> {
  const addrs = lanAddresses();
  const port = config.server.port;
  const { payload, urls } = pairingPayload(addrs, port, code, originOverride);
  const [pngDataUrl, ascii] = await Promise.all([
    QRCode.toDataURL(payload, { errorCorrectionLevel: "M", margin: 2, width: 320 }),
    QRCode.toString(payload, { type: "terminal", small: true }),
  ]);
  return { code, expiresAt, payload, urls, pngDataUrl, ascii };
}
