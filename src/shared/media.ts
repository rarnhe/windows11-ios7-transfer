import type { MediaKind } from '../port/catalog';

export function trimStr(s: string): string {
  return String(s).replace(/^\s+|\s+$/g, '');
}

export function startsWithStr(s: string, prefix: string): boolean {
  return s.length >= prefix.length && s.slice(0, prefix.length) === prefix;
}

export function endsWithStr(s: string, suffix: string): boolean {
  return suffix.length === 0 || (s.length >= suffix.length && s.slice(s.length - suffix.length) === suffix);
}

export function replaceAllStr(haystack: string, needle: string, replacement: string): string {
  if (!needle) return haystack;
  return haystack.split(needle).join(replacement);
}

export function padLeft(s: string, len: number, ch: string): string {
  var out = String(s);
  while (out.length < len) {
    out = ch + out;
  }
  return out;
}

export function toHex32(n: number): string {
  var v = n >>> 0;
  return padLeft(v.toString(16), 8, '0');
}

/**
 * Pure ES3 deterministic 24-hex-character identifier for a shared file.
 */
export function computeItemId(name: string, size: number, mtimeMs: number): string {
  var input = name + '|' + String(size) + '|' + String(Math.floor(mtimeMs || 0));
  var h1 = 0x811c9dc5;
  var h2 = 0x9e3779b9;
  var h3 = 0x85ebca6b;
  for (var i = 0; i < input.length; i++) {
    var c = input.charCodeAt(i);
    h1 ^= c;
    h1 = ((h1 & 0xffff) * 0x01000193 + ((((h1 >>> 16) * 0x01000193) & 0xffff) << 16)) >>> 0;
    h2 = ((h2 ^ (c + i)) * 2246822519) >>> 0;
    h3 = (((h3 << 5) - h3) ^ c) >>> 0;
  }
  return toHex32(h1) + toHex32(h2) + toHex32(h3);
}

export function getExtension(name: string): string {
  var idx = name.lastIndexOf('.');
  var slash = Math.max(name.lastIndexOf('/'), name.lastIndexOf('\\'));
  if (idx <= slash || idx < 0) return '';
  return name.slice(idx).toLowerCase();
}

export function getBaseName(p: string): string {
  var norm = p.replace(/\\/g, '/');
  while (norm.length > 1 && norm.charAt(norm.length - 1) === '/') {
    norm = norm.slice(0, norm.length - 1);
  }
  var idx = norm.lastIndexOf('/');
  return idx >= 0 ? norm.slice(idx + 1) : norm;
}

export function getPosixDirName(relPath: string): string {
  var idx = relPath.lastIndexOf('/');
  return idx > 0 ? relPath.slice(0, idx) : '.';
}

export function isImageExtension(ext: string): boolean {
  var e = ext.toLowerCase();
  return (
    e === '.jpg' ||
    e === '.jpeg' ||
    e === '.png' ||
    e === '.gif' ||
    e === '.webp' ||
    e === '.avif' ||
    e === '.bmp' ||
    e === '.tif' ||
    e === '.tiff'
  );
}

export function isPhotoAssetName(name: string): boolean {
  return /\.(jpe?g|png|webp|avif|tiff?)$/i.test(name);
}

export function classifyMediaKind(name: string): MediaKind {
  var ext = getExtension(name);
  if (isImageExtension(ext)) return 'image';
  if (ext === '.mp4' || ext === '.mov' || ext === '.m4v' || ext === '.avi' || ext === '.mkv' || ext === '.webm') {
    return 'video';
  }
  return 'file';
}

export function guessMimeType(name: string): string {
  var ext = getExtension(name);
  if (ext === '.jpg' || ext === '.jpeg') return 'image/jpeg';
  if (ext === '.png') return 'image/png';
  if (ext === '.gif') return 'image/gif';
  if (ext === '.webp') return 'image/webp';
  if (ext === '.avif') return 'image/avif';
  if (ext === '.bmp') return 'image/bmp';
  if (ext === '.tif' || ext === '.tiff') return 'image/tiff';
  if (ext === '.svg') return 'image/svg+xml';
  if (ext === '.mp4' || ext === '.m4v') return 'video/mp4';
  if (ext === '.mov') return 'video/quicktime';
  if (ext === '.webm') return 'video/webm';
  if (ext === '.mp3') return 'audio/mpeg';
  if (ext === '.m4a') return 'audio/mp4';
  if (ext === '.wav') return 'audio/wav';
  if (ext === '.pdf') return 'application/pdf';
  if (ext === '.txt' || ext === '.log' || ext === '.md') return 'text/plain; charset=utf-8';
  if (ext === '.json') return 'application/json; charset=utf-8';
  if (ext === '.html' || ext === '.htm') return 'text/html; charset=utf-8';
  if (ext === '.zip') return 'application/zip';
  return 'application/octet-stream';
}

export function sanitizeAsciiFilename(fileName: string): string {
  var ext = getExtension(fileName);
  var base = ext ? fileName.slice(0, fileName.length - ext.length) : fileName;
  var cleanBase = base.replace(/[^A-Za-z0-9._-]/g, '_');
  if (!cleanBase) cleanBase = 'file';
  var cleanExt = ext.replace(/[^A-Za-z0-9.]/g, '');
  return cleanBase + cleanExt;
}

export function encodeContentDisposition(fileName: string, disposition: 'attachment' | 'inline'): string {
  var ascii = sanitizeAsciiFilename(fileName);
  var utf8 = encodeURIComponent(fileName).replace(/'/g, '%27');
  return disposition + '; filename="' + ascii + '"; filename*=UTF-8\'\'' + utf8;
}

export function sanitizeRelPath(relPath: string): string {
  var norm = relPath.replace(/\\/g, '/');
  var parts = norm.split('/');
  var out: string[] = [];
  for (var i = 0; i < parts.length; i++) {
    var seg = parts[i];
    if (!seg || seg === '.' || seg === '..') continue;
    out.push(seg);
  }
  return out.join('/');
}

export function compareSharedNames(a: string, b: string): number {
  var la = a.toLowerCase();
  var lb = b.toLowerCase();
  if (la < lb) return -1;
  if (la > lb) return 1;
  if (a < b) return -1;
  if (a > b) return 1;
  return 0;
}
