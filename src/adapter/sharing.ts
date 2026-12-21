import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { pipeline } from 'node:stream';
import { ZipFile } from 'yazl';
import QR from 'qrcode';
import type { LanInterface, SharedItem } from '../port/catalog';
import {
  buildSharePayload,
  escapeHtml,
  getEmbeddedAlbumTemplate,
  getEmbeddedLoginTemplate,
  renderAlbumPage,
  renderLoginPage
} from '../shared/gallery';
import { encodeContentDisposition } from '../shared/media';
import { isRateLimited, isSameLanSubnet } from '../shared/pairing';
import { config, getAssetPath, image, list, state, wifi } from './catalog';

const HTML_MIME = 'text/html; charset=utf-8';
const JSON_MIME = 'application/json; charset=utf-8';
const keyfile = path.join(state, 'access');

function txt(code: number, res: http.ServerResponse, data = '', type = 'text/plain; charset=utf-8'): void {
  res.writeHead(code, { 'Content-Type': type, 'Content-Length': Buffer.byteLength(data) });
  res.end(data);
}

function loadTemplate(fileName: string, fallback: () => string): string {
  const diskPath = getAssetPath(fileName);
  if (fs.existsSync(diskPath)) {
    return fs.readFileSync(diskPath, 'utf8');
  }
  return fallback();
}

export function key(): string {
  if (!fs.existsSync(keyfile)) {
    fs.writeFileSync(keyfile, crypto.randomBytes(18).toString('base64url'), { flag: 'wx', mode: 0o600 });
  }
  const k = fs.readFileSync(keyfile, 'utf8').trim();
  if (!/^[\w-]{24}$/.test(k)) throw new Error('invalid access file');
  return k;
}

export interface BuildServerOptions {
  openMode?: boolean;
  rootDir?: string;
  title?: string;
}

export function build(
  nic: LanInterface,
  token: string,
  port: number = config.port,
  options?: BuildServerOptions
): { server: http.Server; pin: string; url: string } {
  const openMode = options?.openMode ?? false;
  const rootDir = options?.rootDir ?? config.source;
  const title = options?.title ?? config.title;
  const base = openMode ? '/' : `/${token}/`;
  const attempts = new Map<string, number[]>();
  const pin = String(crypto.randomInt(10000000, 100000000));
  const loginTemplate = loadTemplate('login.html', getEmbeddedLoginTemplate);
  const albumTemplate = loadTemplate('album.html', getEmbeddedAlbumTemplate);

  let photos = new Map<string, SharedItem>();
  let busy = false;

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
        "default-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src 'self' data:; media-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'"
      );
      res.setHeader('Cache-Control', 'private, no-store');

      const addrInfo = server.address();
      const boundPort = typeof addrInfo === 'object' && addrInfo ? addrInfo.port : port;
      const effectiveHost = `${nic.address}:${port || boundPort}`;

      if (req.headers.host !== effectiveHost || !isSameLanSubnet(req.socket.remoteAddress, nic)) {
        return txt(403, res);
      }

      if (!openMode && req.method === 'POST' && req.url === '/enter') {
        if (req.headers.origin && req.headers.origin !== `http://${effectiveHost}`) {
          return txt(403, res);
        }
        const ip = req.socket.remoteAddress || '';
        const now = Date.now();
        const check = isRateLimited(attempts.get(ip) || [], now);
        if (check.limited) {
          return txt(429, res, renderLoginPage(loginTemplate, '请过两分钟再试。'), HTML_MIME);
        }
        check.recent.push(now);
        attempts.set(ip, check.recent);

        const contentLen = Number(req.headers['content-length']);
        if (!contentLen || contentLen > 40) return txt(400, res);

        let body = '';
        for await (const chunk of req) {
          body += chunk;
          if (body.length > 40) return txt(400, res);
        }
        if (body !== `pin=${pin}`) {
          return txt(403, res, renderLoginPage(loginTemplate, '访问码不正确，请查看电脑上的访问卡。'), HTML_MIME);
        }
        attempts.delete(ip);
        res.writeHead(303, { Location: base });
        res.end();
        return;
      }

      if (!req.method || !['GET', 'HEAD'].includes(req.method)) {
        return txt(405, res);
      }

      const route = (req.url || '/').split('?')[0];
      if (!openMode && route === '/') {
        return txt(200, res, renderLoginPage(loginTemplate, ''), HTML_MIME);
      }
      if (!openMode && route === `/${token}`) {
        res.writeHead(302, { Location: base });
        res.end();
        return;
      }
      if (!route.startsWith(base)) {
        return txt(404, res);
      }

      const part = route.slice(base.length);
      const shareUrl = `http://${effectiveHost}${base}`;

      if (!part || part === 'index.html') {
        const arr = refresh();
        const payload = buildSharePayload(title, shareUrl, arr, true, 'node');
        const rendered = renderAlbumPage(albumTemplate, payload);
        return txt(200, res, req.method === 'HEAD' ? '' : rendered, HTML_MIME);
      }

      if (part === 'api/health') {
        return txt(200, res, req.method === 'HEAD' ? '' : '{"ok":true}', JSON_MIME);
      }

      if (part === 'api/files') {
        const arr = refresh();
        const payload = buildSharePayload(title, shareUrl, arr, true, 'node');
        return txt(200, res, req.method === 'HEAD' ? '' : JSON.stringify(payload), JSON_MIME);
      }

      if (part === 'album.zip') {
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

      const m = /^(thumb|view|original|download)\/([0-9a-f]{24})$/.exec(part);
      const p = m ? photos.get(m[2]) : undefined;
      if (!p || fs.realpathSync(p.full) !== p.full) {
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
      res.writeHead(200, {
        'Content-Type': contentType,
        'Content-Length': fs.statSync(file).size
      });
      if (req.method === 'HEAD') return res.end();
      pipeline(fs.createReadStream(file), res, () => {});
    } catch {
      if (!res.headersSent) txt(500, res, '此图片暂时无法读取');
      else res.destroy();
    }
  });

  server.maxConnections = 18;
  server.requestTimeout = 15000;
  server.headersTimeout = 10000;

  return { server, pin, url: `http://${nic.address}:${port}${base}` };
}

export async function startServer(): Promise<void> {
  const nic = wifi();
  const { server, pin, url } = build(nic, key());
  await new Promise<void>((resolve, reject) => {
    server.once('error', reject);
    server.listen(config.port, nic.address, () => resolve());
  });
  const png = await QR.toDataURL(url, { width: 300, margin: 2 });
  const panel =
    '<!doctype html><html lang="zh"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>iPad 相册 · 局域网</title><style>body{background:#efece4;color:#173934;font:17px/1.65 "Microsoft YaHei",sans-serif;margin:5vh 6vw}main{margin:auto;max-width:680px;text-align:center;background:#fff;padding:32px;border-radius:18px}h1{font-size:30px}a{color:#13675a;word-break:break-all}small{color:#626661}img{max-width:90%}</style><main><small>本机访问卡　/　只读相册</small><h1>' +
    escapeHtml(config.title) +
    '</h1><p>iPad 与电脑连接同一 Wi-Fi，在 Safari 中打开</p><h2>http://' +
    nic.address +
    ':' +
    config.port +
    '</h2><h2>访问码　' +
    pin +
    '</h2><p>也可扫码或点击专属链接。</p><img src="' +
    png +
    '" alt="相册二维码"><p><a href="' +
    url +
    '">' +
    url +
    '</a></p><small>仅在可信网络使用。持有链接的同网段设备可浏览和下载原图。<br>电脑休眠或相册服务停止后，链接将不可用。</small></main></html>';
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
  console.log('Gallery ready', nic.address, config.port, list().length);
  process.on('exit', () => {
    if (fs.existsSync(pid) && fs.readFileSync(pid, 'utf8') === String(process.pid)) {
      fs.unlinkSync(pid);
    }
  });
}

if (require.main === module && path.basename(require.main.filename) === 'server.js') {
  startServer().catch(err => {
    console.error(err.message);
    process.exit(1);
  });
}
