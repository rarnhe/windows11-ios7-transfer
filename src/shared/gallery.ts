import type {
  HostKind,
  ShareFileDTO,
  ShareFilesPayload,
  ShareMetaDTO,
  SharedItem,
  WriteChunkResult
} from '../port/file-port.ts';
import type { ShareRequest, ShareResponse } from '../port/http-port.ts';
import {
  decodeBase64Utf8,
  encodeContentDisposition,
  encodeUtf8Base64,
  padLeft,
  parseQueryParam,
  replaceAllStr,
  sanitizeRelPath,
  sanitizeUploadFileName,
  startsWithStr
} from './media.ts';

declare const __TRANSFER_HTML_BASE64__: string | undefined;

var FALLBACK_INDEX_HTML =
  '<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>@@TITLE@@</title></head>' +
  '<body><h1>@@TITLE@@</h1><p id="share-url">@@SHARE_URL@@</p>' +
  '<button id="btn-download-all" type="button">顺序下载全部</button>' +
  '<button id="btn-upload" type="button">上传照片 / 文件</button><div id="content"></div>' +
  '<script>var META=@@META@@,FILES=@@LIST@@;</script></body></html>';

var cachedDecodedIndexHtml = '';

export function getEmbeddedIndexTemplate(): string {
  if (cachedDecodedIndexHtml) {
    return cachedDecodedIndexHtml;
  }
  if (typeof __TRANSFER_HTML_BASE64__ === 'string' && __TRANSFER_HTML_BASE64__.length > 0) {
    cachedDecodedIndexHtml = decodeBase64Utf8(__TRANSFER_HTML_BASE64__);
    return cachedDecodedIndexHtml;
  }
  return FALLBACK_INDEX_HTML;
}

export function getEmbeddedAlbumTemplate(): string {
  return getEmbeddedIndexTemplate();
}

export function escapeHtml(value: string): string {
  var s = String(value);
  s = s.split('&').join('&amp;');
  s = s.split('<').join('&lt;');
  s = s.split('>').join('&gt;');
  s = s.split('"').join('&quot;');
  s = s.split("'").join('&#39;');
  return s;
}

function escapeJsonString(str: string): string {
  var out = '"';
  for (var i = 0; i < str.length; i++) {
    var ch = str.charAt(i);
    var code = str.charCodeAt(i);
    if (ch === '"') out += '\\"';
    else if (ch === '\\') out += '\\\\';
    else if (ch === '\b') out += '\\b';
    else if (ch === '\f') out += '\\f';
    else if (ch === '\n') out += '\\n';
    else if (ch === '\r') out += '\\r';
    else if (ch === '\t') out += '\\t';
    else if (code < 0x20 || ch === '<' || ch === '>' || ch === '&' || code === 0x2028 || code === 0x2029) {
      out += '\\u' + padLeft(code.toString(16), 4, '0');
    } else {
      out += ch;
    }
  }
  return out + '"';
}

export function toJsonEs3(value: unknown): string {
  if (value === null || value === undefined) return 'null';
  var t = typeof value;
  if (t === 'boolean') return value ? 'true' : 'false';
  if (t === 'number') return isFinite(value as number) ? String(value) : 'null';
  if (t === 'string') return escapeJsonString(value as string);
  if (value instanceof Array) {
    var arrParts: string[] = [];
    for (var i = 0; i < value.length; i++) {
      arrParts.push(toJsonEs3(value[i]));
    }
    return '[' + arrParts.join(',') + ']';
  }
  var obj = value as { [key: string]: unknown };
  var props: string[] = [];
  for (var k in obj) {
    if (Object.prototype.hasOwnProperty.call(obj, k) && obj[k] !== undefined && typeof obj[k] !== 'function') {
      props.push(escapeJsonString(k) + ':' + toJsonEs3(obj[k]));
    }
  }
  return '{' + props.join(',') + '}';
}

export function serializeForInlineScript(value: unknown): string {
  var raw = toJsonEs3(value);
  return raw.replace(/[<>&\u2028\u2029]/g, function (c) {
    return '\\u' + padLeft(c.charCodeAt(0).toString(16), 4, '0');
  });
}

export function toShareFileDTO(item: SharedItem): ShareFileDTO {
  return {
    id: item.id,
    name: item.name,
    fileName: item.fileName,
    folder: item.folder,
    size: item.size,
    mtimeMs: item.mtimeMs,
    mime: item.mime,
    kind: item.kind,
    isImage: item.isImage,
    url: 'view/' + item.id,
    thumbUrl: item.isImage ? 'thumb/' + item.id : '',
    downloadUrl: 'original/' + item.id
  };
}

export function collectFoldersFromItems(items: SharedItem[], extraFolders?: string[]): string[] {
  var seen: { [dir: string]: boolean } = {};
  var dirs: string[] = [];
  var i: number;
  for (i = 0; i < items.length; i++) {
    var f = items[i].folder;
    if (f && f !== '.' && !seen[f]) {
      seen[f] = true;
      dirs.push(f);
    }
  }
  if (extraFolders) {
    for (i = 0; i < extraFolders.length; i++) {
      var ef = sanitizeRelPath(extraFolders[i]);
      if (ef && ef !== '.' && !seen[ef]) {
        seen[ef] = true;
        dirs.push(ef);
      }
    }
  }
  dirs.sort();
  return dirs;
}

export function buildSharePayload(
  title: string,
  shareUrl: string,
  items: SharedItem[],
  hasZip: boolean,
  host: HostKind,
  canWrite: boolean = true,
  extraFolders?: string[]
): ShareFilesPayload {
  var files: ShareFileDTO[] = [];
  var totalSize = 0;
  for (var i = 0; i < items.length; i++) {
    totalSize += items[i].size;
    files.push(toShareFileDTO(items[i]));
  }
  return {
    title: title,
    shareUrl: shareUrl,
    totalCount: files.length,
    totalSize: totalSize,
    hasZip: hasZip,
    canWrite: canWrite,
    host: host,
    folders: collectFoldersFromItems(items, extraFolders),
    files: files
  };
}

export function renderIndexPage(template: string, payload: ShareFilesPayload): string {
  var meta: ShareMetaDTO = {
    title: payload.title,
    shareUrl: payload.shareUrl,
    totalCount: payload.totalCount,
    totalSize: payload.totalSize,
    hasZip: payload.hasZip,
    canWrite: payload.canWrite,
    host: payload.host,
    folders: payload.folders || []
  };
  var out = replaceAllStr(template, '@@TITLE@@', escapeHtml(payload.title));
  out = replaceAllStr(out, '@@SHARE_URL@@', escapeHtml(payload.shareUrl));
  out = replaceAllStr(out, '@@META@@', serializeForInlineScript(meta));
  out = replaceAllStr(out, '@@LIST@@', serializeForInlineScript(payload.files));
  return out;
}

export function renderAlbumPage(template: string, payload: ShareFilesPayload): string {
  return renderIndexPage(template, payload);
}

export function securityHeaders(extra?: { [key: string]: string }): { [key: string]: string } {
  var headers: { [key: string]: string } = {
    'X-Content-Type-Options': 'nosniff',
    'Referrer-Policy': 'no-referrer',
    'X-Frame-Options': 'DENY',
    'Cache-Control': 'private, no-store'
  };
  if (extra) {
    for (var k in extra) {
      if (Object.prototype.hasOwnProperty.call(extra, k)) {
        headers[k] = extra[k];
      }
    }
  }
  return headers;
}
