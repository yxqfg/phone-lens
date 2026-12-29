import * as os from "node:os";
import { isIP } from "node:net";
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

/**
 * 本机全局 IPv6(Global Unicast 2000::/3,排除 link-local fe80::/10、
 * ULA fc00::/7、回环、IPv4 映射 ::ffff:)。用于 1.3.7 远程 IPv6 自动直连码。
 */
export function globalIpv6Addresses(): string[] {
  const seen = new Set<string>();
  for (const addrs of Object.values(os.networkInterfaces())) {
    for (const addr of addrs ?? []) {
      if (addr.family !== "IPv6" || addr.internal) continue;
      // drop an IPv6 zone suffix (%iface) and normalize case
      const ip = (addr.address.split("%")[0] ?? "").toLowerCase();
      if (!ip) continue;
      const first = parseInt(ip.split(":")[0] ?? "", 16);
      if (!Number.isFinite(first) || first < 0x2000 || first > 0x3fff) continue;
      seen.add(ip);
    }
  }
  return [...seen];
}

/** 1.3.7: virtual-network interface name pattern (EasyTier / TUN / TAP / WireGuard …).
 * Windows EasyTier 的 wintun 网卡叫 `et_1` / `et_2`（不叫 EasyTier，Node 的
 * os.networkInterfaces() 只给友好名）→ 用 `^et_\d+$` 兜住这个平台差异。 */
const VIRTUAL_IFACE_RE = /easy|tier|tun|tap|utun|wg|wireguard|^et_\d+$/i;

/**
 * 从网卡表里挑虚拟网/组网地址:接口名匹配 /easy|tier|tun|tap|utun|wg|wireguard|^et_\d+$/i
 * 的非内部 IPv4,再加 extraHosts(去重保序)。
 */
export function pickVirtualAddresses(
  ifaces: NodeJS.Dict<os.NetworkInterfaceInfo[]> = os.networkInterfaces(),
  extraHosts: string[] = [],
): string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  for (const [iface, addrs] of Object.entries(ifaces)) {
    if (!VIRTUAL_IFACE_RE.test(iface)) continue;
    for (const addr of addrs ?? []) {
      if (addr.family !== "IPv4" || addr.internal) continue;
      if (seen.has(addr.address)) continue;
      seen.add(addr.address);
      out.push(addr.address);
    }
  }
  for (const raw of extraHosts) {
    const host = typeof raw === "string" ? raw.trim() : "";
    if (!host || seen.has(host)) continue;
    seen.add(host);
    out.push(host);
  }
  return out;
}

/**
 * 1.3.7: 判断一条连接的本端地址（req.socket.localAddress）是否落在虚拟网卡
 * IPv4 上 —— 即这条请求是经 EasyTier 等虚拟网进来的。/status 用它给出
 * `viaVirtual`，App 据此给已有/手动输入的虚拟网记录补上「远程(虚拟网)」标志。
 */
export function isVirtualAddress(
  local: string | undefined,
  virtualAddrs: string[] = pickVirtualAddresses(),
): boolean {
  let s = String(local ?? "").trim().toLowerCase();
  if (s.startsWith("[")) {
    const end = s.indexOf("]");
    s = end > 0 ? s.slice(1, end) : s.slice(1);
  }
  const zone = s.indexOf("%");
  if (zone >= 0) s = s.slice(0, zone);
  if (s.startsWith("::ffff:")) s = s.slice(7);
  if (!s) return false;
  return virtualAddrs.some((a) => String(a).trim().toLowerCase() === s);
}

/** 1.3.7: virtual-network pairing payload (protocol v2, always plain http).
 * `lan=1` marks it as a virtual-LAN record on the App side: scanning needs
 * no remote-access toggle and stores transport=lan (preview streaming stays
 * allowed — the virtual network is a direct peer link, not a slow relay). */
export function virtualPairingPayload(code: string, host: string, port: number): string {
  return `lensmate://pair?v=2&scheme=http&host=${encodeURIComponent(host)}&port=${port}&code=${code}&lan=1`;
}

export interface PairingPayload {
  payload: string;
  urls: string[];
  host: string;
}

/**
 * 1.3.7 remote pairing payload (protocol v2): points at the public
 * scheme/host/port of the remote-access surface.
 *
 * Rules:
 * - remote disabled → null.
 * - explicit publicHost (trimmed, outer [] stripped): IP literal → port is
 *   publicPort || remote.port; domain → port is publicPort || scheme default
 *   (https 443 / http 80). Scheme = remote.scheme.
 * - no publicHost → auto IPv6 direct: first global IPv6 address with scheme
 *   forced to "http" (an IP literal has no certificate) and port
 *   publicPort || remote.port; no global IPv6 → null.
 */
export function remotePairingPayload(code: string, config: LensConfig, ipv6Addrs: string[] = globalIpv6Addresses()): string | null {
  const r = config.remote;
  if (!r || !r.enabled) return null;
  let publicHost = (r.publicHost ?? "").trim();
  publicHost = publicHost.replace(/^\[/, "").replace(/\]$/, "").trim();
  if (publicHost) {
    const scheme = r.scheme === "http" ? "http" : "https";
    const port = r.publicPort > 0 ? r.publicPort : isIP(publicHost) !== 0 ? r.port : scheme === "https" ? 443 : 80;
    return `lensmate://pair?v=2&scheme=${scheme}&host=${encodeURIComponent(publicHost)}&port=${port}&code=${code}`;
  }
  const auto = (ipv6Addrs ?? []).map((a) => String(a ?? "").trim().replace(/^\[/, "").replace(/\]$/, "")).find((a) => a.length > 0);
  if (!auto) return null;
  const port = r.publicPort > 0 ? r.publicPort : r.port;
  // auto IPv6 direct is a bare IP literal with no certificate → always http
  return `lensmate://pair?v=2&scheme=http&host=${encodeURIComponent(auto)}&port=${port}&code=${code}`;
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
  /** 1.3.7: v2 remote payload, or null when the remote surface is off/unconfigured. */
  remotePayload: string | null;
  remotePngDataUrl: string | null;
  remoteAscii: string | null;
  /** 1.3.7: v2 virtual-network (EasyTier etc.) payload + QR; null when no virtual address. */
  virtualPayload: string | null;
  virtualPngDataUrl: string | null;
  virtualAscii: string | null;
  virtualHost: string | null;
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
  // v1 output above stays byte-identical; the remote (v2) QR is additive and
  // only rendered when a remote pairing payload exists.
  const remotePayload = remotePairingPayload(code, config);
  let remotePngDataUrl: string | null = null;
  let remoteAscii: string | null = null;
  if (remotePayload) {
    [remotePngDataUrl, remoteAscii] = await Promise.all([
      QRCode.toDataURL(remotePayload, { errorCorrectionLevel: "M", margin: 2, width: 320 }),
      QRCode.toString(remotePayload, { type: "terminal", small: true }),
    ]);
  }
  // 1.3.7: virtual-network pairing QR — auto-detected virtual adapters or
  // pairing.extraHosts; same rendering parameters as the LAN QR.
  const virtualHost = pickVirtualAddresses(undefined, config.pairing.extraHosts)[0] ?? null;
  const virtualPayload = virtualHost ? virtualPairingPayload(code, virtualHost, port) : null;
  let virtualPngDataUrl: string | null = null;
  let virtualAscii: string | null = null;
  if (virtualPayload) {
    [virtualPngDataUrl, virtualAscii] = await Promise.all([
      QRCode.toDataURL(virtualPayload, { errorCorrectionLevel: "M", margin: 2, width: 320 }),
      QRCode.toString(virtualPayload, { type: "terminal", small: true }),
    ]);
  }
  return {
    code,
    expiresAt,
    payload,
    urls,
    pngDataUrl,
    ascii,
    remotePayload,
    remotePngDataUrl,
    remoteAscii,
    virtualPayload,
    virtualPngDataUrl,
    virtualAscii,
    virtualHost,
  };
}
