import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { pipeline } from 'node:stream';
import { pipeline as pipelineAsync } from 'node:stream/promises';
import yazl from 'yazl';
const { ZipFile } = yazl;
import QR from 'qrcode';
import type { LanInterface, SharedItem } from '../port/file-port.ts';
import {
  buildSharePayload,
  escapeHtml,
  getEmbeddedIndexTemplate,
  renderIndexPage
} from '../shared/gallery.ts';
import {
  encodeContentDisposition,
  parseQueryParam
} from '../shared/media.ts';
import { isTrustedLanClient, normalizeIpv4 } from '../shared/pairing.ts';
import {
  config,
  getAssetPath,
  image,
  list,
  listFolders,
  listPhysicalLanInterfaces,
  resolveSafeSubdir,
  uploadTarget,
  createNodeCatalog,
  state,
  wifi
} from './node-fs.ts';

const HTML_MIME = 'text/html; charset=utf-8';
const JSON_MIME = 'application/json; charset=utf-8';

async function streamRequestToFile(
  req: http.IncomingMessage,
  filePath: string,
  flags: 'w' | 'a',
  idleMs = 30000
): Promise<void> {
  let idleTimer: NodeJS.Timeout | undefined;
  const resetIdle = (): void => {
    if (idleTimer) clearTimeout(idleTimer);
    idleTimer = setTimeout(() => {
      req.destroy(new Error('Upload idle timeout'));
    }, idleMs);
  };
  resetIdle();
  req.on('data', resetIdle);
  const ws = fs.createWriteStream(filePath, { flags, highWaterMark: 256 * 1024 });
  const closed = new Promise<void>(resolve => {
    ws.once('close', () => resolve());
  });
  try {
    await pipelineAsync(req, ws);
    await closed;
  } catch (err) {
    await closed;
    throw err;
  } finally {
    req.off('data', resetIdle);
    if (idleTimer) clearTimeout(idleTimer);
  }
}

function txt(code: number, res: http.ServerResponse, data = '', type = 'text/plain; charset=utf-8'): void {
  res.writeHead(code, { 'Content-Type': type, 'Content-Length': Buffer.byteLength(data) });
  res.end(data);
}

function loadIndexTemplate(): string {
  const diskPath = getAssetPath('index.html');
  if (fs.existsSync(diskPath)) {
    return fs.readFileSync(diskPath, 'utf8');
  }
  return getEmbeddedIndexTemplate();
}

export interface BuildServerOptions {
  rootDir?: string;
  title?: string;
  canWrite?: boolean;
}

export function build(
  nic: LanInterface,
  port: number = config.port,
  options?: BuildServerOptions
): { server: http.Server; url: string } {
  const rootDir = options?.rootDir ?? config.source;
  const catalog = createNodeCatalog(rootDir);
  const title = options?.title ?? config.title;
  const canWrite = options?.canWrite ?? true;
  const indexTemplate = loadIndexTemplate();

  let photos = new Map<string, SharedItem>();
  let busy = false;
  let owners = 0;
  let closing: NodeJS.Timeout | undefined;

  function watchPage(res: http.ServerResponse) {
    clearTimeout(closing);
    owners++;
    res.writeHead(200, {'Content-Type': 'text/event-stream', 'Cache-Control': 'no-store'});
    res.write('retry: 500\n: connected\n\n');
    const ping = setInterval(() => res.write(': alive\n\n'), 1000);
    res.once('close', () => {
      clearInterval(ping);
      // A refresh briefly disconnects the old document before attaching the new one.
      if (--owners === 0 && server.listening) {
        closing = setTimeout(() => {
          if (!owners && server.listening) {
            server.close();
            server.closeAllConnections();
          }
        }, 2000);
      }
    });
  }

  function refresh(): SharedItem[] {
    const arr = list(rootDir);
    photos = new Map(arr.map(p => [p.id, p]));
    return arr;
  }

  refresh();

  const server = http.createServer(async (req, res) => {
    try {
      res.setHeader('X-Content-Type-Options', 'nosniff');
      res.setHeader('Referrer-Policy', 'no-referrer');
      res.setHeader('X-Frame-Options', 'DENY');
      res.setHeader(
        'Content-Security-Policy',
        "default-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src 'self' data:; media-src 'self'; connect-src 'self' http://127.0.0.1:8787; object-src 'none'; base-uri 'none'; frame-ancestors 'none'"
      );
      res.setHeader('Cache-Control', 'private, no-store');

      const addrInfo = server.address();
      const boundPort = typeof addrInfo === 'object' && addrInfo ? addrInfo.port : port;
      const effectivePort = port || boundPort;
      const effectiveHost = `${nic.address}:${effectivePort}`;
      const localhostHost = `127.0.0.1:${effectivePort}`;

      // A second physical adapter may have received the request.
      const localIp = normalizeIpv4(req.socket.localAddress);
      const localHost = localIp + ':' + effectivePort;
      const reqHost = req.headers.host || '';
      if (
        (reqHost !== localHost && reqHost !== effectiveHost && reqHost !== localhostHost && reqHost !== `localhost:${effectivePort}`) ||
        !isTrustedLanClient(req.socket.remoteAddress, nic, listPhysicalLanInterfaces())
      ) {
        return txt(403, res);
      }

      const rawUrl = req.url || '/';
      const qPos = rawUrl.indexOf('?');
      const route = qPos >= 0 ? rawUrl.slice(0, qPos) : rawUrl;
      const queryStr = qPos >= 0 ? rawUrl.slice(qPos + 1) : '';
      if (route === '/api/owner') {
        if (req.method !== 'GET' || normalizeIpv4(req.socket.remoteAddress) !== '127.0.0.1' ||
            reqHost !== localhostHost || req.headers.accept !== 'text/event-stream' ||
            (req.headers.origin && req.headers.origin !== 'http://' + localhostHost)) return txt(403, res);
        return watchPage(res);
      }
      const shareUrl = 'http://' + (reqHost === localHost && reqHost !== localhostHost ? reqHost : effectiveHost) + '/';

      // ===== WRITE Endpoints (POST) =====
      if (req.method === 'POST') {
        if (!canWrite) {
          return txt(403, res, '{"ok":false,"error":"Write disabled"}', JSON_MIME);
        }

        if (route === '/api/upload') {
          const isClientDisconnect = (err: unknown): boolean => {
            if (!err || typeof err !== 'object') return false;
            const e = err as { code?: string; message?: string };
            if (e.code === 'ECONNRESET' || e.code === 'EPIPE' || e.code === 'ERR_STREAM_PREMATURE_CLOSE') {
              return true;
            }
            if (e.message === 'aborted' || e.message === 'Premature close') {
              return true;
            }
            return Boolean(req.destroyed && !req.complete);
          };

          const rawName = parseQueryParam(queryStr, 'name') || 'upload.bin';
          const rawFolder = parseQueryParam(queryStr, 'folder');
          const isAppend = parseQueryParam(queryStr, 'append') === '1';
          const isFinal = parseQueryParam(queryStr, 'final') !== '0';

          if (!isAppend && isFinal) {
            const { cleanFolder, targetDir } = resolveSafeSubdir(rootDir, rawFolder);
            fs.mkdirSync(targetDir, { recursive: true });
            const tmpFull = path.join(targetDir, `.upload-${process.pid}-${crypto.randomBytes(6).toString('hex')}.part`);
            let finalName = '';
            try {
              await streamRequestToFile(req, tmpFull, 'w');
              const target = uploadTarget(rootDir, rawFolder, rawName, false);
              finalName = target.finalName;
              fs.renameSync(tmpFull, target.destFull);
            } catch (err) {
              try {
                if (fs.existsSync(tmpFull)) fs.unlinkSync(tmpFull);
              } catch {
                // Ignore temp cleanup failure
              }
              if (!isClientDisconnect(err)) {
                console.error('[upload]', err);
              }
              if (!res.headersSent) {
                return txt(
                  500,
                  res,
                  JSON.stringify({ ok: false, error: err instanceof Error ? err.message : 'Upload failed' }),
                  JSON_MIME
                );
              }
              return;
            }
            const relPath = cleanFolder ? `${cleanFolder}/${finalName}` : finalName;
            return txt(200, res, JSON.stringify({ ok: true, fileName: finalName, relPath }), JSON_MIME);
          }

          const { cleanFolder, finalName, destFull } = uploadTarget(rootDir, rawFolder, rawName, isAppend);
          try {
            await streamRequestToFile(req, destFull, isAppend ? 'a' : 'w');
          } catch (err) {
            if (!isClientDisconnect(err)) {
              console.error('[upload]', err);
            }
            if (!res.headersSent) {
              return txt(
                500,
                res,
                JSON.stringify({ ok: false, error: err instanceof Error ? err.message : 'Upload failed' }),
                JSON_MIME
              );
            }
            return;
          }

          const relPath = cleanFolder ? `${cleanFolder}/${finalName}` : finalName;
          return txt(200, res, JSON.stringify({ ok: true, fileName: finalName, relPath }), JSON_MIME);
        }

        if (route === '/api/mkdir') {
          const rawFolder = parseQueryParam(queryStr, 'folder');
          let cleanFolder: string;
          try { cleanFolder = catalog.createFolder!(rawFolder); }
          catch { return txt(400, res, '{"ok":false,"error":"Invalid folder name"}', JSON_MIME); }
          return txt(200, res, JSON.stringify({ ok: true, folder: cleanFolder }), JSON_MIME);
        }

        if (route === '/api/delete') {
          const id = parseQueryParam(queryStr, 'id');
          if (!/^[0-9a-f]{24}$/i.test(id)) {
            return txt(400, res, '{"ok":false,"error":"Invalid file id"}', JSON_MIME);
          }
          let target = photos.get(id);
          if (!target) {
            refresh();
            target = photos.get(id);
          }
          if (!target || !fs.existsSync(target.full)) {
            return txt(404, res, '{"ok":false,"error":"File not found"}', JSON_MIME);
          }
          if (!catalog.deleteItem!(target)) {
            return txt(403, res, '{"ok":false,"error":"Forbidden path"}', JSON_MIME);
          }
          refresh();
          return txt(200, res, JSON.stringify({ ok: true, deleted: target.name }), JSON_MIME);
        }

        return txt(405, res);
      }

      if (!req.method || !['GET', 'HEAD'].includes(req.method)) {
        return txt(405, res);
      }

      if (route === '/' || route === '/index.html') {
        const arr = refresh();
        const folders = listFolders(rootDir);
        const payload = buildSharePayload(title, shareUrl, arr, true, 'node', canWrite, folders);
        const rendered = renderIndexPage(indexTemplate, payload);
        return txt(200, res, req.method === 'HEAD' ? '' : rendered, HTML_MIME);
      }

      if (route === '/api/health') {
        return txt(
          200,
          res,
          req.method === 'HEAD' ? '' : JSON.stringify({ ok: true, read: true, write: canWrite }),
          JSON_MIME
        );
      }

      if (route === '/api/files') {
        const arr = refresh();
        const folders = listFolders(rootDir);
        const payload = buildSharePayload(title, shareUrl, arr, true, 'node', canWrite, folders);
        return txt(200, res, req.method === 'HEAD' ? '' : JSON.stringify(payload), JSON_MIME);
      }

      if (route === '/album.zip') {
        if (busy) return txt(429, res, '请稍后再试');
        const arr = refresh();
        if (!arr.length) return txt(404, res);
        res.setHeader('Content-Type', 'application/zip');
        res.setHeader(
          'Content-Disposition',
          `attachment; filename=album.zip; filename*=UTF-8''${encodeURIComponent(path.basename(rootDir))}.zip`
        );
        if (req.method === 'HEAD') return res.end();
        busy = true;
        const z = new ZipFile();
        z.on('error', err => z.outputStream.destroy(err));
        pipeline(z.outputStream, res, () => {
          busy = false;
        });
        for (const p of arr) {
          z.addFile(p.full, `${path.basename(rootDir)}/${p.name}`, { compress: false });
        }
        z.end();
        return;
      }

      const m = /^\/(thumb|view|original|download)\/([0-9a-f]{24})$/.exec(route);
      let p = m ? photos.get(m[2]) : undefined;
      if (m && !p) {
        refresh();
        p = photos.get(m[2]);
      }
      if (!p || !fs.existsSync(p.full) || fs.realpathSync(p.full) !== p.full) {
        return txt(404, res);
      }

      const mode = m![1];
      if (mode === 'thumb' && !p.isImage) {
        return txt(404, res, 'No thumbnail for non-image file');
      }

      const isDownload = mode === 'original' || mode === 'download';
      const file = isDownload || !p.isImage ? p.full : await image(p, mode as 'thumb' | 'view');

      if (isDownload) {
        res.setHeader('Content-Disposition', encodeContentDisposition(p.fileName, 'attachment'));
      } else {
        res.setHeader('Content-Disposition', encodeContentDisposition(p.fileName, 'inline'));
        res.setHeader('Cache-Control', 'private, max-age=1800');
      }

      const contentType = isDownload ? 'application/octet-stream' : p.isImage ? 'image/jpeg' : p.mime;
      const totalSize = fs.statSync(file).size;
      res.setHeader('Accept-Ranges', 'bytes');

      const rangeHeader = req.headers.range;
      if (rangeHeader && /^bytes=\d*-\d*$/i.test(rangeHeader.trim()) && totalSize > 0) {
        const spec = rangeHeader.trim().slice(6);
        const [left, right] = spec.split('-');
        let start = left ? Number(left) : 0;
        let end = right ? Math.min(Number(right), totalSize - 1) : totalSize - 1;
        if (!left && right) {
          const suffix = Number(right);
          start = Math.max(0, totalSize - suffix);
          end = totalSize - 1;
        }
        if (Number.isNaN(start) || Number.isNaN(end) || start < 0 || start >= totalSize || end < start) {
          res.writeHead(416, { 'Content-Range': `bytes */${totalSize}` });
          return res.end();
        }
        res.writeHead(206, {
          'Content-Type': contentType,
          'Content-Range': `bytes ${start}-${end}/${totalSize}`,
          'Content-Length': end - start + 1
        });
        if (req.method === 'HEAD') return res.end();
        pipeline(fs.createReadStream(file, { start, end }), res, () => {});
        return;
      }

      res.writeHead(200, {
        'Content-Type': contentType,
        'Content-Length': totalSize
      });
      if (req.method === 'HEAD') return res.end();
      pipeline(fs.createReadStream(file), res, () => {});
    } catch (err) {
      console.error('[http]', err);
      if (!res.headersSent) txt(500, res, '请求处理失败');
      else res.destroy();
    }
  });

  server.once('close', () => clearTimeout(closing));
  server.on('connection', sock => { sock.setNoDelay(true); });
  server.maxConnections = 64;
  server.requestTimeout = 0;
  server.headersTimeout = 15000;

  return { server, url: `http://${nic.address}:${port}/` };
}

export async function startServer(): Promise<void> {
  const nic = wifi();
  const { server, url } = build(nic, config.port);
  await new Promise<void>((resolve, reject) => {
    server.once('error', reject);
    server.listen(config.port, nic.address === '127.0.0.1' ? nic.address : '0.0.0.0', () => resolve());
  });
  const png = await QR.toDataURL(url, { width: 300, margin: 2 });
  const panel =
    '<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>局域网读写共享</title><style>body{background:#efece4;color:#173934;font:17px/1.65 "Microsoft YaHei",sans-serif;margin:5vh 6vw}main{margin:auto;max-width:680px;text-align:center;background:#fff;padding:32px;border-radius:18px}h1{font-size:30px}a{color:#13675a;word-break:break-all}small{color:#626661}img{max-width:90%}</style><main><small>本机访问卡　/　可信局域网免密读写</small><h1>' +
    escapeHtml(config.title) +
    '</h1><p>iPad 与电脑连接同一局域网，在浏览器中直接打开</p><h2><a href="' +
    url +
    '">' +
    url +
    '</a></h2><p>也可直接扫码进入（支持浏览、上传、顺序下载全部与删除）。</p><img src="' +
    png +
    '" alt="共享二维码"><p><small>电脑休眠或服务停止后，链接将不可用。</small></p></main></html>';
  fs.writeFileSync(path.join(state, 'open.html'), panel);
  const pid = path.join(state, 'server.pid');
  fs.writeFileSync(pid, String(process.pid));
  const marker = path.join(state, 'stop');
  setInterval(() => {
    if (fs.existsSync(marker) && fs.readFileSync(marker, 'utf8') === String(process.pid)) {
      fs.unlinkSync(marker);
      server.close();
      server.closeAllConnections();
      process.exit(0);
    }
  }, 500).unref();
  console.log('Share ready (read/write)', url, list().length);
  process.on('exit', () => {
    if (fs.existsSync(pid) && fs.readFileSync(pid, 'utf8') === String(process.pid)) {
      fs.unlinkSync(pid);
    }
  });
}
