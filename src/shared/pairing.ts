import type { LanInterface } from '../port/file-port.ts';

export function isPrivateLanIpv4(ip: string): boolean {
  return /^(192\.168\.|10\.|172\.(1[6-9]|2\d|3[01])\.|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.)/.test(ip);
}

export function isValidIpv4(ip: string): boolean {
  var parts = ip.split('.');
  if (parts.length !== 4) return false;
  for (var i = 0; i < 4; i++) {
    if (!/^\d{1,3}$/.test(parts[i])) return false;
    var n = Number(parts[i]);
    if (n < 0 || n > 255) return false;
  }
  return true;
}

export function isUsableLanIpv4(ip: string): boolean {
  if (!isValidIpv4(ip)) return false;
  var parts = ip.split('.');
  var a = Number(parts[0]);
  var b = Number(parts[1]);
  if (a === 0 || a === 127 || a >= 224 || (a === 169 && b === 254)) return false;
  return true;
}

export function isVirtualAdapterName(name: string): boolean {
  return /virtual|vmware|vethernet|hyper-v|\bwsl\b|vbox|vpn|tunnel|tailscale|docker|wintun|wireguard|zerotier|clash|mihomo|sing-box|tap-windows|loopback|teredo|isatap|\u672c\u5730\u8fde\u63a5\*/i.test(
    String(name || '')
  );
}

export function isWirelessAdapterName(name: string): boolean {
  return /\b(wlan|wi-?fi|wireless)\b|802\.11|\u65e0\u7ebf/i.test(String(name || ''));
}

export function ipv4NetworkPrefix(ip: string, netmask: string): string {
  var a = ip.split('.');
  var m = netmask.split('.');
  if (a.length !== 4 || m.length !== 4) return '';
  var out: string[] = [];
  for (var i = 0; i < 4; i++) {
    out.push(String(Number(a[i]) & Number(m[i])));
  }
  return out.join('.');
}

export function isSameLanSubnet(ip: string | undefined, nic: LanInterface): boolean {
  if (!ip || !isValidIpv4(ip)) return false;
  return ipv4NetworkPrefix(ip, nic.netmask) === ipv4NetworkPrefix(nic.address, nic.netmask);
}

export function isValidShareUrl(url: string): boolean {
  return /^https?:\/\/[a-z0-9.-]+(:\d+)?(\/[^\s]*)?$/i.test(url);
}

export function isValidHostKeyLine(text: string): boolean {
  return /^ssh-ed25519 [A-Za-z0-9+/=]+(?:[ \t].*)?$/.test(text.replace(/^\s+|\s+$/g, ''));
}

export function isRateLimited(timestamps: number[], nowMs: number, windowMs = 120000, maxAttempts = 5): {
  limited: boolean;
  recent: number[];
} {
  var recent: number[] = [];
  for (var i = 0; i < timestamps.length; i++) {
    if (nowMs - timestamps[i] < windowMs) {
      recent.push(timestamps[i]);
    }
  }
  return {
    limited: recent.length >= maxAttempts,
    recent: recent
  };
}

export function normalizeIpv4(raw: string | undefined): string {
  if (!raw) return '';
  if (raw.slice(0, 7) === '::ffff:') return raw.slice(7);
  return raw;
}

export function isTrustedLanClient(
  rawIp: string | undefined,
  nic: LanInterface,
  extraIfaces?: LanInterface[]
): boolean {
  var ip = normalizeIpv4(rawIp);
  if (!ip) return false;
  if (ip === '127.0.0.1' || ip === '::1') return true;
  if (isSameLanSubnet(ip, nic) || isPrivateLanIpv4(ip)) return true;
  if (extraIfaces) {
    for (var i = 0; i < extraIfaces.length; i++) {
      if (isSameLanSubnet(ip, extraIfaces[i])) return true;
    }
  }
  return false;
}
