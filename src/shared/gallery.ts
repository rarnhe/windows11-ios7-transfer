import type {
  HostKind,
  ShareFileDTO,
  ShareFilesPayload,
  ShareMetaDTO,
  SharedItem
} from '../port/catalog';
import type { ShareRequest, ShareResponse } from '../port/sharing';
import {
  encodeContentDisposition,
  padLeft,
  replaceAllStr,
  startsWithStr
} from './media';

declare const __EMBEDDED_ALBUM_HTML__: string | undefined;
declare const __EMBEDDED_LOGIN_HTML__: string | undefined;

var FALLBACK_ALBUM_HTML =
  '<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>@@TITLE@@</title></head>' +
  '<body><h1>@@TITLE@@</h1><p id="share-url">@@SHARE_URL@@</p>' +
  '<button id="download-all" type="button">Download All</button><div id="list"></div>' +
  '<script>var META=@@META@@,FILES=@@LIST@@;</script></body></html>';

var FALLBACK_LOGIN_HTML =
  '<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Album</title></head>' +
  '<body><form method="post" action="/enter"><input name="pin" type="password" maxlength="8" required><button type="submit">Open</button></form><p id="err">@@ERROR@@</p></body></html>';

export function getEmbeddedAlbumTemplate(): string {
  if (typeof __EMBEDDED_ALBUM_HTML__ === 'string' && __EMBEDDED_ALBUM_HTML__.length > 0) {
    return __EMBEDDED_ALBUM_HTML__;
  }
  return FALLBACK_ALBUM_HTML;
}

export function getEmbeddedLoginTemplate(): string {
  if (typeof __EMBEDDED_LOGIN_HTML__ === 'string' && __EMBEDDED_LOGIN_HTML__.length > 0) {
    return __EMBEDDED_LOGIN_HTML__;
  }
  return FALLBACK_LOGIN_HTML;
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

export function buildSharePayload(
  title: string,
  shareUrl: string,
  items: SharedItem[],
  hasZip: boolean,
  host: HostKind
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
    host: host,
    files: files
  };
}

export function renderAlbumPage(template: string, payload: ShareFilesPayload): string {
  var meta: ShareMetaDTO = {
    title: payload.title,
    shareUrl: payload.shareUrl,
    totalCount: payload.totalCount,
    totalSize: payload.totalSize,
    hasZip: payload.hasZip,
    host: payload.host
  };
  var out = replaceAllStr(template, '@@TITLE@@', escapeHtml(payload.title));
  out = replaceAllStr(out, '@@SHARE_URL@@', escapeHtml(payload.shareUrl));
  out = replaceAllStr(out, '@@META@@', serializeForInlineScript(meta));
  out = replaceAllStr(out, '@@LIST@@', serializeForInlineScript(payload.files));
  return out;
}

export function renderLoginPage(template: string, errorMessage: string): string {
  return replaceAllStr(template, '@@ERROR@@', escapeHtml(errorMessage));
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

export interface SimpleRouterOptions {
  host: HostKind;
  title: string;
  getShareUrl: () => string;
  listItems: () => SharedItem[];
  albumTemplate: string;
}

export function createSimpleShareRouter(opts: SimpleRouterOptions): (req: ShareRequest) => ShareResponse {
  var cachedMap: { [id: string]: SharedItem } = {};

  function refresh(): SharedItem[] {
    var items = opts.listItems();
    var next: { [id: string]: SharedItem } = {};
    for (var i = 0; i < items.length; i++) {
      next[items[i].id] = items[i];
    }
    cachedMap = next;
    return items;
  }

  refresh();

  return function handleRequest(req: ShareRequest): ShareResponse {
    var method = (req.method || 'GET').toUpperCase();
    if (method !== 'GET' && method !== 'HEAD') {
      return {
        status: 405,
        headers: securityHeaders({ 'Content-Type': 'text/plain; charset=utf-8' }),
        bodyText: 'Method Not Allowed'
      };
    }

    var rawPath = req.path || req.url || '/';
    var qIdx = rawPath.indexOf('?');
    if (qIdx >= 0) rawPath = rawPath.slice(0, qIdx);

    if (rawPath === '/' || rawPath === '/index.html') {
      var items = refresh();
      var payload = buildSharePayload(opts.title, opts.getShareUrl(), items, false, opts.host);
      var html = renderAlbumPage(opts.albumTemplate, payload);
      return {
        status: 200,
        headers: securityHeaders({
          'Content-Type': 'text/html; charset=utf-8',
          'Content-Security-Policy':
            "default-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src 'self' data:; media-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'"
        }),
        bodyText: method === 'HEAD' ? '' : html
      };
    }

    if (rawPath === '/api/health') {
      return {
        status: 200,
        headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
        bodyText: method === 'HEAD' ? '' : '{"ok":true}'
      };
    }

    if (rawPath === '/api/files') {
      var listed = refresh();
      var apiPayload = buildSharePayload(opts.title, opts.getShareUrl(), listed, false, opts.host);
      return {
        status: 200,
        headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
        bodyText: method === 'HEAD' ? '' : toJsonEs3(apiPayload)
      };
    }

    var prefix = '';
    var id = '';
    if (startsWithStr(rawPath, '/thumb/')) {
      prefix = 'thumb';
      id = rawPath.slice(7);
    } else if (startsWithStr(rawPath, '/view/')) {
      prefix = 'view';
      id = rawPath.slice(6);
    } else if (startsWithStr(rawPath, '/original/')) {
      prefix = 'original';
      id = rawPath.slice(10);
    } else if (startsWithStr(rawPath, '/download/')) {
      prefix = 'download';
      id = rawPath.slice(10);
    }

    if (prefix && /^[0-9a-f]{24}$/i.test(id)) {
      var item = cachedMap[id];
      if (!item) {
        refresh();
        item = cachedMap[id];
      }
      if (!item) {
        return {
          status: 404,
          headers: securityHeaders({ 'Content-Type': 'text/plain; charset=utf-8' }),
          bodyText: 'Not Found'
        };
      }
      if (prefix === 'thumb' && !item.isImage) {
        return {
          status: 404,
          headers: securityHeaders({ 'Content-Type': 'text/plain; charset=utf-8' }),
          bodyText: 'No thumbnail for non-image file'
        };
      }
      var isDownload = prefix === 'original' || prefix === 'download';
      var headers: { [key: string]: string } = securityHeaders({
        'Content-Type': isDownload ? 'application/octet-stream' : item.mime,
        'Content-Disposition': encodeContentDisposition(item.fileName, isDownload ? 'attachment' : 'inline')
      });
      if (!isDownload) {
        headers['Cache-Control'] = 'private, max-age=1800';
      }
      return {
        status: 200,
        headers: headers,
        filePath: item.full
      };
    }

    return {
      status: 404,
      headers: securityHeaders({ 'Content-Type': 'text/plain; charset=utf-8' }),
      bodyText: 'Not Found'
    };
  };
}
