import type { LanInterface } from '../port/catalog.ts';

export function isPrivateLanIpv4(ip: string): boolean {
  return /^(192\.168\.|10\.|172\.(1[6-9]|2\d|3[01])\.)/.test(ip);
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
