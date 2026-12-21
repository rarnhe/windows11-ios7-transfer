import type {
  HostKind,
  ShareFileDTO,
  ShareFilesPayload,
  ShareMetaDTO,
  SharedItem,
  WriteChunkResult
} from '../port/catalog.ts';
import type { ShareRequest, ShareResponse } from '../port/sharing.ts';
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

export interface SimpleRouterOptions {
  host: HostKind;
  title: string;
  getShareUrl: () => string;
  listItems: () => SharedItem[];
  listFolders?: () => string[];
  writeFileChunk?: (relFolder: string, fileName: string, bodyBase64: string, append: boolean) => WriteChunkResult;
  createFolder?: (relFolder: string) => string;
  deleteItem?: (item: SharedItem) => boolean;
  albumTemplate: string;
}

export function createSimpleShareRouter(opts: SimpleRouterOptions): (req: ShareRequest) => ShareResponse {
  var cachedMap: { [id: string]: SharedItem } = {};
  var canWrite = Boolean(opts.writeFileChunk);

  function refresh(): SharedItem[] {
    var items = opts.listItems();
    var next: { [id: string]: SharedItem } = {};
    for (var i = 0; i < items.length; i++) {
      next[items[i].id] = items[i];
    }
    cachedMap = next;
    return items;
  }

  function listExtraFolders(): string[] {
    return opts.listFolders ? opts.listFolders() : [];
  }

  refresh();

  return function handleRequest(req: ShareRequest): ShareResponse {
    var method = (req.method || 'GET').toUpperCase();
    var rawUrl = req.url || req.path || '/';
    var rawPath = req.path || rawUrl;
    var qIdx = rawPath.indexOf('?');
    var queryStr = req.query || '';
    if (qIdx >= 0) {
      if (!queryStr) queryStr = rawPath.slice(qIdx + 1);
      rawPath = rawPath.slice(0, qIdx);
    } else if (!queryStr && rawUrl.indexOf('?') >= 0) {
      queryStr = rawUrl.slice(rawUrl.indexOf('?') + 1);
    }

    // ===== WRITE Endpoints (POST) =====
    if (method === 'POST') {
      if (rawPath === '/api/upload') {
        if (!opts.writeFileChunk) {
          return {
            status: 403,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: '{"ok":false,"error":"Write disabled"}'
          };
        }
        var rawName = parseQueryParam(queryStr, 'name');
        var rawFolder = parseQueryParam(queryStr, 'folder');
        var isAppend = parseQueryParam(queryStr, 'append') === '1';
        var cleanName = sanitizeUploadFileName(rawName || 'upload.bin');
        var cleanFolder = sanitizeRelPath(rawFolder);
        var b64 = typeof req.bodyBase64 === 'string'
          ? req.bodyBase64
          : req.bodyText
          ? encodeUtf8Base64(req.bodyText)
          : '';
        try {
          var saved = opts.writeFileChunk(cleanFolder, cleanName, b64, isAppend);
          refresh();
          return {
            status: 200,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: toJsonEs3({
              ok: true,
              fileName: saved.fileName,
              relPath: saved.relPath
            })
          };
        } catch (err) {
          return {
            status: 500,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: toJsonEs3({ ok: false, error: String((err as Error)?.message || err) })
          };
        }
      }

      if (rawPath === '/api/mkdir') {
        if (!opts.createFolder) {
          return {
            status: 403,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: '{"ok":false,"error":"Mkdir disabled"}'
          };
        }
        var folderArg = sanitizeRelPath(parseQueryParam(queryStr, 'folder'));
        if (!folderArg) {
          return {
            status: 400,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: '{"ok":false,"error":"Invalid folder name"}'
          };
        }
        try {
          var created = opts.createFolder(folderArg);
          return {
            status: 200,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: toJsonEs3({ ok: true, folder: created })
          };
        } catch (err) {
          return {
            status: 500,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: toJsonEs3({ ok: false, error: String((err as Error)?.message || err) })
          };
        }
      }

      if (rawPath === '/api/delete') {
        if (!opts.deleteItem) {
          return {
            status: 403,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: '{"ok":false,"error":"Delete disabled"}'
          };
        }
        var delId = parseQueryParam(queryStr, 'id');
        if (!/^[0-9a-f]{24}$/i.test(delId)) {
          return {
            status: 400,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: '{"ok":false,"error":"Invalid file id"}'
          };
        }
        var targetItem = cachedMap[delId];
        if (!targetItem) {
          refresh();
          targetItem = cachedMap[delId];
        }
        if (!targetItem) {
          return {
            status: 404,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: '{"ok":false,"error":"File not found"}'
          };
        }
        var deletedOk = opts.deleteItem(targetItem);
        refresh();
        if (!deletedOk) {
          return {
            status: 500,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: '{"ok":false,"error":"Delete failed"}'
          };
        }
        return {
          status: 200,
          headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
          bodyText: toJsonEs3({ ok: true, deleted: targetItem.name })
        };
      }

      return {
        status: 405,
        headers: securityHeaders({ 'Content-Type': 'text/plain; charset=utf-8' }),
        bodyText: 'Method Not Allowed'
      };
    }

    // ===== READ Endpoints (GET / HEAD) =====
    if (method !== 'GET' && method !== 'HEAD') {
      return {
        status: 405,
        headers: securityHeaders({ 'Content-Type': 'text/plain; charset=utf-8' }),
        bodyText: 'Method Not Allowed'
      };
    }

    if (rawPath === '/' || rawPath === '/index.html') {
      var items = refresh();
      var payload = buildSharePayload(
        opts.title,
        opts.getShareUrl(),
        items,
        false,
        opts.host,
        canWrite,
        listExtraFolders()
      );
      var html = renderIndexPage(opts.albumTemplate, payload);
      return {
        status: 200,
        headers: securityHeaders({
          'Content-Type': 'text/html; charset=utf-8',
          'Content-Security-Policy':
            "default-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src 'self' data:; media-src 'self'; connect-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'"
        }),
        bodyText: method === 'HEAD' ? '' : html
      };
    }

    if (rawPath === '/api/health') {
      return {
        status: 200,
        headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
        bodyText: method === 'HEAD' ? '' : toJsonEs3({ ok: true, read: true, write: canWrite })
      };
    }

    if (rawPath === '/api/files') {
      var listed = refresh();
      var apiPayload = buildSharePayload(
        opts.title,
        opts.getShareUrl(),
        listed,
        false,
        opts.host,
        canWrite,
        listExtraFolders()
      );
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
