import type {
  DeleteSyncedAlbumResult,
  HostKind,
  SharedItem,
  SyncedAlbumDTO,
  WriteChunkResult
} from '../port/file-port.ts';
import type { ShareRequest, ShareResponse } from '../port/http-port.ts';
import {
  encodeContentDisposition,
  encodeUtf8Base64,
  parseQueryParam,
  sanitizeRelPath,
  sanitizeUploadFileName,
  startsWithStr
} from '../shared/media.ts';

import { buildSharePayload, renderIndexPage, securityHeaders, toJsonEs3 } from '../shared/gallery.ts';

export interface SimpleRouterOptions {
  host: HostKind;
  title: string;
  getShareUrl: () => string;
  listItems: () => SharedItem[];
  listFolders?: () => string[];
  writeFileChunk?: (relFolder: string, fileName: string, bodyBase64: string, append: boolean, isFinal?: boolean) => WriteChunkResult;
  commitUploadFile?: (
    relFolder: string,
    fileName: string,
    tempFilePath: string,
    append: boolean,
    isFinal?: boolean
  ) => WriteChunkResult & { appendTargetPath?: string };
  createFolder?: (relFolder: string) => string;
  deleteItem?: (item: SharedItem) => boolean;
  listSyncedAlbums?: () => SyncedAlbumDTO[];
  deleteSyncedAlbum?: (id: string, name: string) => DeleteSyncedAlbumResult;
  notifyUploadComplete?: (title: string, message: string, album?: string, target?: string, video?: string) => boolean;
  resolveThumbnail?: (item: SharedItem) => { filePath: string; mime: string } | null;
  albumTemplate: string;
}

export function createSimpleShareRouter(opts: SimpleRouterOptions): (req: ShareRequest) => ShareResponse {
  var cachedMap: { [id: string]: SharedItem } = {};
  var canWrite = Boolean(opts.writeFileChunk || opts.commitUploadFile);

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
        var rawName = parseQueryParam(queryStr, 'name');
        var rawFolder = parseQueryParam(queryStr, 'folder');
        var isAppend = parseQueryParam(queryStr, 'append') === '1';
        var isFinal = parseQueryParam(queryStr, 'final') !== '0';
        var cleanName = sanitizeUploadFileName(rawName || 'upload.bin');
        var cleanFolder = sanitizeRelPath(rawFolder);

        if (req.bodyFilePath && opts.commitUploadFile) {
          try {
            var committed = opts.commitUploadFile(cleanFolder, cleanName, req.bodyFilePath, isAppend, isFinal);
            var commitPayload: {
              ok: boolean;
              fileName: string;
              relPath: string;
              target?: string;
              album?: string;
              queued?: boolean;
            } = {
              ok: true,
              fileName: committed.fileName,
              relPath: committed.relPath
            };
            if (committed.target) commitPayload.target = committed.target;
            if (committed.album) commitPayload.album = committed.album;
            if (committed.queued) commitPayload.queued = true;
            return {
              status: 200,
              headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
              bodyText: toJsonEs3(commitPayload),
              appendTargetPath: committed.appendTargetPath || ''
            };
          } catch (commitErr) {
            return {
              status: 500,
              headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
              bodyText: toJsonEs3({ ok: false, error: String((commitErr as Error)?.message || commitErr) })
            };
          }
        }

        if (!opts.writeFileChunk) {
          return {
            status: 403,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: '{"ok":false,"error":"Write disabled"}'
          };
        }
        var b64 = typeof req.bodyBase64 === 'string'
          ? req.bodyBase64
          : req.bodyText
          ? encodeUtf8Base64(req.bodyText)
          : '';
        try {
          var saved = opts.writeFileChunk(cleanFolder, cleanName, b64, isAppend, isFinal);
          var respPayload: {
            ok: boolean;
            fileName: string;
            relPath: string;
            target?: string;
            album?: string;
            queued?: boolean;
          } = {
            ok: true,
            fileName: saved.fileName,
            relPath: saved.relPath
          };
          if (saved.target) respPayload.target = saved.target;
          if (saved.album) respPayload.album = saved.album;
          if (saved.queued) respPayload.queued = true;
          return {
            status: 200,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: toJsonEs3(respPayload)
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

      if (rawPath === '/api/upload-done') {
        if (!opts.notifyUploadComplete) {
          return {
            status: 204,
            headers: securityHeaders({}),
            bodyText: ''
          };
        }
        var notifyTitle = parseQueryParam(queryStr, 'title');
        var notifyMsg = parseQueryParam(queryStr, 'message');
        var notifyAlbum = parseQueryParam(queryStr, 'album');
        var notifyTarget = parseQueryParam(queryStr, 'target');
        var notifyVideo = parseQueryParam(queryStr, 'video');
        if (!notifyTitle) {
          notifyTitle = notifyTarget === 'videos' ? '视频' : '照片';
        }
        var notified = false;
        try {
          notified = Boolean(
            opts.notifyUploadComplete(notifyTitle, notifyMsg, notifyAlbum, notifyTarget, notifyVideo)
          );
        } catch (_err) {
          notified = false;
        }
        return {
          status: 200,
          headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
          bodyText: toJsonEs3({ ok: true, notified: notified })
        };
      }

      if (rawPath === '/api/delete-synced-album') {
        if (!opts.deleteSyncedAlbum) {
          return {
            status: 403,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: '{"ok":false,"error":"Synced album delete unsupported"}'
          };
        }
        var delAlbumId = parseQueryParam(queryStr, 'id');
        var delAlbumName = parseQueryParam(queryStr, 'name');
        if (!delAlbumId && !delAlbumName && req.bodyText) {
          delAlbumId = parseQueryParam(req.bodyText, 'id');
          delAlbumName = parseQueryParam(req.bodyText, 'name');
        }
        if (!delAlbumId && !delAlbumName) {
          return {
            status: 400,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: '{"ok":false,"error":"Missing album id or name"}'
          };
        }
        try {
          var delRes = opts.deleteSyncedAlbum(delAlbumId, delAlbumName);
          if (delRes && delRes.ok) {
            refresh();
            return {
              status: 200,
              headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
              bodyText: toJsonEs3(delRes)
            };
          }
          return {
            status: 500,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: toJsonEs3({ ok: false, error: (delRes && delRes.error) || 'Delete synced album failed' })
          };
        } catch (delErr) {
          return {
            status: 500,
            headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
            bodyText: toJsonEs3({ ok: false, error: String((delErr as Error)?.message || delErr) })
          };
        }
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
            "default-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src 'self' data:; media-src 'self'; connect-src 'self' http://127.0.0.1:8787; object-src 'none'; base-uri 'none'; frame-ancestors 'none'"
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

    if (rawPath === '/api/synced-albums') {
      var syncedList: SyncedAlbumDTO[] = [];
      try {
        if (opts.listSyncedAlbums) {
          syncedList = opts.listSyncedAlbums() || [];
        }
      } catch (_listErr) {
        syncedList = [];
      }
      return {
        status: 200,
        headers: securityHeaders({ 'Content-Type': 'application/json; charset=utf-8' }),
        bodyText: method === 'HEAD' ? '' : toJsonEs3({ ok: true, albums: syncedList })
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
      var servePath = item.full;
      var serveMime = isDownload ? 'application/octet-stream' : item.mime;
      if (prefix === 'thumb' && opts.resolveThumbnail) {
        var thumbResolved = opts.resolveThumbnail(item);
        if (thumbResolved && thumbResolved.filePath) {
          servePath = thumbResolved.filePath;
          serveMime = thumbResolved.mime || 'image/jpeg';
        }
      }
      var headers: { [key: string]: string } = securityHeaders({
        'Content-Type': serveMime,
        'Content-Disposition': encodeContentDisposition(item.fileName, isDownload ? 'attachment' : 'inline')
      });
      if (!isDownload) {
        headers['Cache-Control'] = 'private, max-age=1800';
      }
      return {
        status: 200,
        headers: headers,
        filePath: servePath
      };
    }

    return {
      status: 404,
      headers: securityHeaders({ 'Content-Type': 'text/plain; charset=utf-8' }),
      bodyText: 'Not Found'
    };
  };
}
