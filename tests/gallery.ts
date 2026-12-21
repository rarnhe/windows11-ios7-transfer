import fs from 'node:fs';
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
