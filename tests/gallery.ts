import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import crypto from 'node:crypto';
import assert from 'node:assert/strict';
import { promisify } from 'node:util';
import { parse } from 'acorn';
import sharp from 'sharp';
import yauzl from 'yauzl';
import { config, list } from '../src/adapter/node-fs.ts';
import { build } from '../src/adapter/node-http.ts';

async function data(u: string): Promise<Buffer> {
  const r = await fetch(u);
  assert.equal(r.status, 200);
  return Buffer.from(await r.arrayBuffer());
}

async function hash(stream: AsyncIterable<Buffer>): Promise<string> {
  const h = crypto.createHash('sha256');
  for await (const chunk of stream) h.update(chunk);
  return h.digest('hex');
}

async function main(): Promise<void> {
  const { server } = build({ address: '127.0.0.1', netmask: '255.255.255.255' }, 0);
  await new Promise<void>(ok => server.listen(0, '127.0.0.1', ok));
  const addr = server.address() as { port: number };
  const url = `http://127.0.0.1:${addr.port}/`;

  try {
    const photos = list();
    assert(photos.length > 0, 'Expected at least 1 shared file');

    // 1. Trusted LAN direct passwordless access on root / (no login.html!)
    const page = (await data(url)).toString('utf8');
    assert(!page.includes('action="/enter"'), 'Login page must be removed in trusted LAN mode');
    assert(page.includes('btn-download-all'), 'Expected sequential download button in index.html');
    assert(page.includes('btn-upload'), 'Expected upload button in index.html');
    const scriptMatches = [...page.matchAll(/<script>([\s\S]*?)<\/script>/g)];
    assert(scriptMatches.length > 0, 'Expected inline script in index.html');
    for (const match of scriptMatches) {
      parse(match[1], { ecmaVersion: 5, sourceType: 'script' });
    }

    // 2. Health endpoint reports both read & write enabled
    const healthRes = await fetch(`${url}api/health`);
    assert.equal(healthRes.status, 200);
    assert.deepEqual(await healthRes.json(), { ok: true, read: true, write: true });

    // 3. Unknown routes -> 404; unsupported methods -> 405
    assert.equal((await fetch(`${url}config.json`)).status, 404);
    assert.equal((await fetch(url, { method: 'PUT' })).status, 405);

    // 4. Write flow: POST /api/mkdir + collision-free POST /api/upload + chunked append + POST /api/delete
    const mkdirRes = await fetch(`${url}api/mkdir?folder=${encodeURIComponent('2026-上传测试')}`, {
      method: 'POST'
    });
    assert.equal(mkdirRes.status, 200);
    assert.deepEqual(await mkdirRes.json(), { ok: true, folder: '2026-上传测试' });

    const bufA = Buffer.from('first camera roll photo');
    const up1 = await fetch(
      `${url}api/upload?name=${encodeURIComponent('image.jpg')}&folder=${encodeURIComponent('2026-上传测试')}&append=0`,
      { method: 'POST', body: bufA }
    );
    assert.equal(up1.status, 200);
    const up1Json = (await up1.json()) as { ok: boolean; fileName: string; relPath: string };
    assert.equal(up1Json.ok, true);
    assert.equal(up1Json.fileName, 'image.jpg');

    // Second upload with identical "image.jpg" (iOS 7 Safari Camera Roll behavior) must auto-rename to image_1.jpg
    const part1 = Buffer.from('chunk-one-');
    const part2 = Buffer.from('chunk-two-complete');
    const up2Chunk0 = await fetch(
      `${url}api/upload?name=${encodeURIComponent('image.jpg')}&folder=${encodeURIComponent('2026-上传测试')}&append=0`,
      { method: 'POST', body: part1 }
    );
    assert.equal(up2Chunk0.status, 200);
    const up2Json0 = (await up2Chunk0.json()) as { ok: boolean; fileName: string; relPath: string };
    assert.equal(up2Json0.fileName, 'image_1.jpg');

    const up2Chunk1 = await fetch(
      `${url}api/upload?name=${encodeURIComponent(up2Json0.fileName)}&folder=${encodeURIComponent('2026-上传测试')}&append=1`,
      { method: 'POST', body: part2 }
    );
    assert.equal(up2Chunk1.status, 200);

    // Verify uploaded files via GET /api/files and download round-trip
    const afterUpRes = await fetch(`${url}api/files`);
    assert.equal(afterUpRes.status, 200);
    const afterUpPayload = (await afterUpRes.json()) as {
      canWrite: boolean;
      folders: string[];
      files: Array<{ id: string; name: string; fileName: string; downloadUrl: string }>;
    };
    assert.equal(afterUpPayload.canWrite, true);
    assert(afterUpPayload.folders.includes('2026-上传测试'));
    const uploadedDto1 = afterUpPayload.files.find(f => f.name === '2026-上传测试/image.jpg');
    const uploadedDto2 = afterUpPayload.files.find(f => f.name === '2026-上传测试/image_1.jpg');
    assert(uploadedDto1 && uploadedDto2, 'Uploaded files missing from /api/files');

    assert.deepEqual(await data(`${url}${uploadedDto1.downloadUrl}`), bufA);
    assert.deepEqual(await data(`${url}${uploadedDto2.downloadUrl}`), Buffer.concat([part1, part2]));

    // Delete both uploaded test files via POST /api/delete
    for (const dto of [uploadedDto1, uploadedDto2]) {
      const delRes = await fetch(`${url}api/delete?id=${dto.id}`, { method: 'POST' });
      assert.equal(delRes.status, 200);
    }

    // 4b. Large >2 MB single-shot streaming upload (atomic .part -> rename) + abort cleanup
    const uploadDirFull = path.join(config.source, '2026-上传测试');
    const largeBuf = crypto.randomBytes(3.5 * 1024 * 1024);
    const largeHash = crypto.createHash('sha256').update(largeBuf).digest('hex');
    const largeRes = await fetch(
      `${url}api/upload?name=${encodeURIComponent('large.bin')}&folder=${encodeURIComponent('2026-上传测试')}&append=0&final=1`,
      { method: 'POST', body: largeBuf }
    );
    assert.equal(largeRes.status, 200);
    const largeJson = (await largeRes.json()) as { ok: boolean; fileName: string; relPath: string };
    assert.equal(largeJson.ok, true);
    assert.equal(largeJson.fileName, 'large.bin');
    const afterLarge = (await (await fetch(`${url}api/files`)).json()) as {
      files: Array<{ id: string; name: string; downloadUrl: string }>;
    };
    const largeDto = afterLarge.files.find(f => f.name === '2026-上传测试/large.bin');
    assert(largeDto, 'Large streamed file missing from /api/files');
    const downloadedLarge = await data(`${url}${largeDto.downloadUrl}`);
    assert.equal(crypto.createHash('sha256').update(downloadedLarge).digest('hex'), largeHash);
    assert.equal(fs.readdirSync(uploadDirFull).filter(f => f.endsWith('.part')).length, 0);
    assert.equal((await fetch(`${url}api/delete?id=${largeDto.id}`, { method: 'POST' })).status, 200);

    // 4c. Chunked upload with final=0 followed by append=1&final=1
    const c0 = await fetch(
      `${url}api/upload?name=${encodeURIComponent('chunked.bin')}&folder=${encodeURIComponent('2026-上传测试')}&append=0&final=0`,
      { method: 'POST', body: Buffer.from('alpha-') }
    );
    assert.equal(c0.status, 200);
    const c1 = await fetch(
      `${url}api/upload?name=${encodeURIComponent('chunked.bin')}&folder=${encodeURIComponent('2026-上传测试')}&append=1&final=1`,
      { method: 'POST', body: Buffer.from('omega') }
    );
    assert.equal(c1.status, 200);
    const afterChunked = (await (await fetch(`${url}api/files`)).json()) as {
      files: Array<{ id: string; name: string; downloadUrl: string }>;
    };
    const chunkedDto = afterChunked.files.find(f => f.name === '2026-上传测试/chunked.bin');
    assert(chunkedDto, 'Chunked file missing from /api/files');
    assert.equal((await data(`${url}${chunkedDto.downloadUrl}`)).toString('utf8'), 'alpha-omega');
    assert.equal((await fetch(`${url}api/delete?id=${chunkedDto.id}`, { method: 'POST' })).status, 200);

    // 4d. Aborted single-shot upload must leave neither target file nor .upload-*.part behind
    await new Promise<void>(resolve => {
      const abortReq = http.request(
        {
          hostname: '127.0.0.1',
          port: addr.port,
          path: `/api/upload?name=${encodeURIComponent('aborted.bin')}&folder=${encodeURIComponent('2026-上传测试')}&append=0&final=1`,
          method: 'POST',
          headers: { 'Content-Length': String(2 * 1024 * 1024) }
        },
        () => resolve()
      );
      abortReq.on('error', () => resolve());
      abortReq.write(Buffer.alloc(64 * 1024, 0x41));
      setTimeout(() => {
        abortReq.destroy();
        resolve();
      }, 40);
    });
    await new Promise(resolve => setTimeout(resolve, 150));
    assert(!fs.existsSync(path.join(uploadDirFull, 'aborted.bin')), 'Aborted upload must not create final file');
    assert.equal(
      fs.readdirSync(uploadDirFull).filter(f => f.startsWith('.upload-') && f.endsWith('.part')).length,
      0,
      'Aborted upload must clean up .part temp file'
    );

    // 4e. Portrait thumbnail aspect ratio preservation (200x600 -> 1:3 inside 440x440)
    const tallBuf = await sharp({ create: { width: 200, height: 600, channels: 3, background: 'green' } })
      .jpeg()
      .toBuffer();
    const tallRes = await fetch(
      `${url}api/upload?name=${encodeURIComponent('tall_ratio.jpg')}&folder=${encodeURIComponent('2026-上传测试')}&append=0&final=1`,
      { method: 'POST', body: tallBuf }
    );
    assert.equal(tallRes.status, 200);
    const afterTall = (await (await fetch(`${url}api/files`)).json()) as {
      files: Array<{ id: string; name: string }>;
    };
    const tallDto = afterTall.files.find(f => f.name === '2026-上传测试/tall_ratio.jpg');
    assert(tallDto, 'Portrait image missing from /api/files');
    const tallThumb = await data(`${url}thumb/${tallDto.id}`);
    const tallMeta = await sharp(tallThumb).metadata();
    assert(tallMeta.width && tallMeta.height, 'Expected valid thumbnail dimensions');
    assert(Math.max(tallMeta.width, tallMeta.height) <= 440, 'Thumbnail exceeded 440px max side');
    assert(
      Math.abs(tallMeta.width / tallMeta.height - 200 / 600) < 0.02,
      `Expected thumbnail aspect ratio ~0.333, got ${tallMeta.width}x${tallMeta.height}`
    );
    assert.equal((await fetch(`${url}api/delete?id=${tallDto.id}`, { method: 'POST' })).status, 200);

    // 4f. Nested folder upload preserves relative directory path
    const nestedFolder = '2026-上传测试/子目录';
    const nestedRes = await fetch(
      `${url}api/upload?name=${encodeURIComponent('nested_01.txt')}&folder=${encodeURIComponent(nestedFolder)}&append=0&final=1`,
      { method: 'POST', body: Buffer.from('nested-folder-content') }
    );
    assert.equal(nestedRes.status, 200);
    const nestedJson = (await nestedRes.json()) as { ok: boolean; relPath: string };
    assert.equal(nestedJson.ok, true);
    assert.equal(nestedJson.relPath, `${nestedFolder}/nested_01.txt`);
    const afterNested = (await (await fetch(`${url}api/files`)).json()) as {
      folders: string[];
      files: Array<{ id: string; name: string }>;
    };
    assert(afterNested.folders.includes(nestedFolder), 'Nested uploaded folder missing from /api/files folders');
    const nestedDto = afterNested.files.find(f => f.name === `${nestedFolder}/nested_01.txt`);
    assert(nestedDto, 'Nested uploaded file missing from /api/files');
    assert.equal((await fetch(`${url}api/delete?id=${nestedDto.id}`, { method: 'POST' })).status, 200);
    fs.rmdirSync(path.join(config.source, '2026-上传测试', '子目录'));

    // 5. Read flow: verify initial catalog items, image previews, Range header, and ZIP archive
    const apiRes = await fetch(`${url}api/files`);
    const apiPayload = (await apiRes.json()) as {
      host: string;
      hasZip: boolean;
      canWrite: boolean;
      totalCount: number;
      files: Array<{
        id: string;
        name: string;
        fileName: string;
        isImage: boolean;
        downloadUrl: string;
      }>;
    };
    assert.equal(apiPayload.host, 'node');
    assert.equal(apiPayload.hasZip, true);
    assert.equal(apiPayload.canWrite, true);
    assert.equal(apiPayload.totalCount, photos.length);

    const map = new Map<string, string>();
    for (let i = 0; i < photos.length; i++) {
      const p = photos[i];
      const dto = apiPayload.files[i];
      assert.equal(dto.id, p.id);

      if (p.isImage) {
        for (const kind of ['thumb', 'view'] as const) {
          const b = await data(`${url}${kind}/${p.id}`);
          const meta = await sharp(b).metadata();
          assert(
            meta.format === 'jpeg' &&
              !meta.exif &&
              Math.max(meta.width || 0, meta.height || 0) <= (kind === 'thumb' ? 440 : 2048)
          );
        }
      }

      const fileHash = await hash(fs.createReadStream(p.full));
      map.set(`${path.basename(config.source)}/${p.name}`, fileHash);

      for (const dlPath of [`original/${p.id}`, `download/${p.id}`]) {
        const dlRes = await fetch(`${url}${dlPath}`);
        assert.equal(dlRes.status, 200);
        const cd = dlRes.headers.get('content-disposition') || '';
        assert(cd.includes('attachment'));
        assert(cd.includes("filename*=UTF-8''"));
        const dlBytes = Buffer.from(await dlRes.arrayBuffer());
        assert.equal(crypto.createHash('sha256').update(dlBytes).digest('hex'), fileHash);
      }

      // HTTP Range check
      const rangeRes = await fetch(`${url}original/${p.id}`, { headers: { Range: 'bytes=0-3' } });
      assert.equal(rangeRes.status, 206);
      assert.equal((await rangeRes.arrayBuffer()).byteLength, 4);
    }

    const bytes = await data(`${url}album.zip`);
    const z = await (promisify(yauzl.fromBuffer) as any)(bytes, { lazyEntries: true });
    await new Promise<void>((resolve, reject) => {
      z.on('error', reject);
      z.on('end', resolve);
      z.on('entry', async (e: any) => {
        try {
          const s = await promisify(z.openReadStream.bind(z))(e);
          assert.equal(await hash(s as AsyncIterable<Buffer>), map.get(e.fileName));
          map.delete(e.fileName);
          z.readEntry();
        } catch (err) {
          reject(err);
        }
      });
      z.readEntry();
    });
    assert.equal(map.size, 0);
    console.log('Trusted LAN passwordless index.html + Read/Write upload/mkdir/delete + Range + ZIP OK');
  } finally {
    server.closeAllConnections();
    server.close();
  }
}

main().catch(e => {
  console.error(e);
  process.exitCode = 1;
});
