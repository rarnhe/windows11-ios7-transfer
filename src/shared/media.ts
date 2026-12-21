import type { MediaKind, SharedItem } from '../port/file-port.ts';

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
  var norm = String(relPath || '').replace(/\\/g, '/');
  var parts = norm.split('/');
  var out: string[] = [];
  for (var i = 0; i < parts.length; i++) {
    var seg = trimStr(parts[i]).replace(/[<>:"|?*\x00-\x1f]/g, '_').replace(/[. ]+$/g, '');
    if (!seg || seg === '.' || seg === '..' || seg.charAt(0) === '.') continue;
    out.push(seg);
  }
  return out.join('/');
}

export function sanitizeUploadFileName(rawName: string): string {
  var base = getBaseName(String(rawName || ''));
  var clean = trimStr(base)
    .replace(/[<>:"/\\|?*\x00-\x1f]/g, '_')
    .replace(/^\.+/, '')
    .replace(/[. ]+$/g, '');
  if (!clean || clean === '.' || clean === '..') {
    return 'upload.bin';
  }
  var upper = clean.split('.')[0].toUpperCase();
  if (/^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$/.test(upper)) {
    clean = '_' + clean;
  }
  return clean;
}

export function nextCollisionFreeName(
  fileName: string,
  existsFn: (candidate: string) => boolean
): string {
  var clean = sanitizeUploadFileName(fileName);
  if (!existsFn(clean)) return clean;
  var ext = getExtension(clean);
  var stem = ext ? clean.slice(0, clean.length - ext.length) : clean;
  for (var i = 1; i <= 9999; i++) {
    var candidate = stem + '_' + String(i) + ext;
    if (!existsFn(candidate)) return candidate;
  }
  return stem + '_' + String(new Date().getTime()) + ext;
}

export function parseQueryParam(queryOrUrl: string, key: string): string {
  var raw = String(queryOrUrl || '');
  var qIdx = raw.indexOf('?');
  var qs = qIdx >= 0 ? raw.slice(qIdx + 1) : raw;
  if (!qs) return '';
  var pairs = qs.split('&');
  for (var i = 0; i < pairs.length; i++) {
    var pair = pairs[i];
    if (!pair) continue;
    var eq = pair.indexOf('=');
    var k = eq >= 0 ? pair.slice(0, eq) : pair;
    var v = eq >= 0 ? pair.slice(eq + 1) : '';
    try {
      k = decodeURIComponent(k.replace(/\+/g, '%20'));
    } catch (e) {
      // ignore malformed key
    }
    if (k === key) {
      try {
        return decodeURIComponent(v.replace(/\+/g, '%20'));
      } catch (e) {
        return v;
      }
    }
  }
  return '';
}

var B64_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

export function decodeBase64Bytes(b64: string): number[] {
  var clean = String(b64 || '').replace(/[^A-Za-z0-9+/=]/g, '');
  var bytes: number[] = [];
  for (var i = 0; i < clean.length; i += 4) {
    var c1 = B64_CHARS.indexOf(clean.charAt(i));
    var c2 = B64_CHARS.indexOf(clean.charAt(i + 1));
    var ch3 = clean.charAt(i + 2);
    var ch4 = clean.charAt(i + 3);
    var c3 = ch3 === '=' || !ch3 ? 0 : B64_CHARS.indexOf(ch3);
    var c4 = ch4 === '=' || !ch4 ? 0 : B64_CHARS.indexOf(ch4);
    if (c1 < 0 || c2 < 0) break;
    var triple = (c1 << 18) | (c2 << 12) | ((c3 < 0 ? 0 : c3) << 6) | (c4 < 0 ? 0 : c4);
    bytes.push((triple >> 16) & 0xff);
    if (ch3 && ch3 !== '=') bytes.push((triple >> 8) & 0xff);
    if (ch4 && ch4 !== '=') bytes.push(triple & 0xff);
  }
  return bytes;
}

export function decodeBase64Utf8(b64: string): string {
  var bytes = decodeBase64Bytes(b64);
  var chunks: string[] = [];
  var chunkCodes: number[] = [];
  var i = 0;
  var len = bytes.length;

  while (i < len) {
    var b0 = bytes[i++];
    var codePoint: number;
    if (b0 < 0x80) {
      codePoint = b0;
    } else if ((b0 & 0xe0) === 0xc0 && i < len) {
      codePoint = ((b0 & 0x1f) << 6) | (bytes[i++] & 0x3f);
    } else if ((b0 & 0xf0) === 0xe0 && i + 1 < len) {
      codePoint = ((b0 & 0x0f) << 12) | ((bytes[i++] & 0x3f) << 6) | (bytes[i++] & 0x3f);
    } else if ((b0 & 0xf8) === 0xf0 && i + 2 < len) {
      codePoint =
        ((b0 & 0x07) << 18) |
        ((bytes[i++] & 0x3f) << 12) |
        ((bytes[i++] & 0x3f) << 6) |
        (bytes[i++] & 0x3f);
    } else {
      codePoint = 0xfffd;
    }

    if (codePoint > 0xffff) {
      codePoint -= 0x10000;
      chunkCodes.push(0xd800 + ((codePoint >> 10) & 0x3ff));
      chunkCodes.push(0xdc00 + (codePoint & 0x3ff));
    } else {
      chunkCodes.push(codePoint);
    }

    if (chunkCodes.length >= 2048) {
      chunks.push(String.fromCharCode.apply(null, chunkCodes));
      chunkCodes = [];
    }
  }

  if (chunkCodes.length > 0) {
    chunks.push(String.fromCharCode.apply(null, chunkCodes));
  }
  return chunks.join('');
}

export function encodeUtf8Base64(text: string): string {
  var bytes: number[] = [];
  var str = String(text || '');
  for (var i = 0; i < str.length; i++) {
    var cp = str.charCodeAt(i);
    if (cp >= 0xd800 && cp <= 0xdbff && i + 1 < str.length) {
      var low = str.charCodeAt(i + 1);
      if (low >= 0xdc00 && low <= 0xdfff) {
        cp = 0x10000 + ((cp - 0xd800) << 10) + (low - 0xdc00);
        i++;
      }
    }
    if (cp < 0x80) {
      bytes.push(cp);
    } else if (cp < 0x800) {
      bytes.push(0xc0 | (cp >> 6), 0x80 | (cp & 0x3f));
    } else if (cp < 0x10000) {
      bytes.push(0xe0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
    } else {
      bytes.push(
        0xf0 | (cp >> 18),
        0x80 | ((cp >> 12) & 0x3f),
        0x80 | ((cp >> 6) & 0x3f),
        0x80 | (cp & 0x3f)
      );
    }
  }

  var out: string[] = [];
  for (var j = 0; j < bytes.length; j += 3) {
    var b1 = bytes[j];
    var has2 = j + 1 < bytes.length;
    var has3 = j + 2 < bytes.length;
    var b2 = has2 ? bytes[j + 1] : 0;
    var b3 = has3 ? bytes[j + 2] : 0;
    var n = (b1 << 16) | (b2 << 8) | b3;
    out.push(
      B64_CHARS.charAt((n >> 18) & 63),
      B64_CHARS.charAt((n >> 12) & 63),
      has2 ? B64_CHARS.charAt((n >> 6) & 63) : '=',
      has3 ? B64_CHARS.charAt(n & 63) : '='
    );
  }
  return out.join('');
}

export function compareSharedNames(a: string, b: string): number {
  var sa = String(a || '');
  var sb = String(b || '');
  var la = sa.toLowerCase();
  var lb = sb.toLowerCase();
  var ia = 0;
  var ib = 0;
  var lenA = la.length;
  var lenB = lb.length;

  while (ia < lenA && ib < lenB) {
    var ca = la.charCodeAt(ia);
    var cb = lb.charCodeAt(ib);
    var isDigA = ca >= 48 && ca <= 57;
    var isDigB = cb >= 48 && cb <= 57;

    if (isDigA && isDigB) {
      var ea = ia;
      while (ea < lenA) {
        var da = la.charCodeAt(ea);
        if (da < 48 || da > 57) break;
        ea++;
      }
      var eb = ib;
      while (eb < lenB) {
        var db = lb.charCodeAt(eb);
        if (db < 48 || db > 57) break;
        eb++;
      }
      var za = ia;
      while (za < ea && la.charCodeAt(za) === 48) za++;
      var zb = ib;
      while (zb < eb && lb.charCodeAt(zb) === 48) zb++;
      var na = la.slice(za, ea);
      var nb = lb.slice(zb, eb);
      if (na.length !== nb.length) {
        return na.length < nb.length ? -1 : 1;
      }
      if (na !== nb) {
        return na < nb ? -1 : 1;
      }
      ia = ea;
      ib = eb;
      continue;
    }

    if (ca !== cb) {
      return ca < cb ? -1 : 1;
    }
    ia++;
    ib++;
  }

  if (lenA !== lenB) return lenA < lenB ? -1 : 1;
  if (la < lb) return -1;
  if (la > lb) return 1;
  if (sa < sb) return -1;
  if (sa > sb) return 1;
  return 0;
}

export function describeFile(full: string, name: string, size: number, mtimeMs: number): SharedItem {
  var fileName = getBaseName(name);
  return {
    id: computeItemId(name, size, mtimeMs),
    full: full,
    name: name,
    fileName: fileName,
    folder: getPosixDirName(name),
    size: size,
    mtimeMs: mtimeMs,
    mime: guessMimeType(fileName),
    kind: classifyMediaKind(fileName),
    isImage: isImageExtension(getExtension(fileName))
  };
}
