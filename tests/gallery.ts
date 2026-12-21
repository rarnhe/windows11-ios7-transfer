import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import assert from 'node:assert/strict';
import { promisify } from 'node:util';
import { parse } from 'acorn';
import sharp from 'sharp';
import yauzl from 'yauzl';
import { config, list } from '../src/adapter/catalog';
import { build, key } from '../src/adapter/sharing';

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
  const token = key();
  const { server, pin } = build({ address: '127.0.0.1', netmask: '255.255.255.255' }, token, 0);
  await new Promise<void>(ok => server.listen(0, '127.0.0.1', ok));
  const addr = server.address() as { port: number };
  const base = `http://127.0.0.1:${addr.port}/`;
  const url = `${base}${token}/`;

  try {
    const photos = list();
    assert(photos.length > 0, 'Expected at least 1 shared file');

    // Login page & PIN flow
    const loginRes = await fetch(base);
    assert.equal(loginRes.status, 200);
    const loginHtml = await loginRes.text();
    assert(loginHtml.includes('action="/enter"'));

    const badPinRes = await fetch(`${base}enter`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: 'pin=00000000'
    });
    assert.equal(badPinRes.status, 403);

    const okPinRes = await fetch(`${base}enter`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: `pin=${pin}`,
      redirect: 'manual'
    });
    assert.equal(okPinRes.status, 303);
    assert.equal(okPinRes.headers.get('location'), `/${token}/`);

    // Access restrictions
    assert.equal((await fetch(`${base}wrong/`)).status, 404);
    assert.equal((await fetch(url, { method: 'POST' })).status, 405);
    assert.equal((await fetch(`${url}config.json`)).status, 404);

    // Health endpoint
    const healthRes = await fetch(`${url}api/health`);
    assert.equal(healthRes.status, 200);
    assert.deepEqual(await healthRes.json(), { ok: true });

    // Album page & inline ES5 JS validation
    const page = (await data(url)).toString('utf8');
    const scriptMatches = [...page.matchAll(/<script>([\s\S]*?)<\/script>/g)];
    assert(scriptMatches.length > 0, 'Expected inline script in album.html');
    for (const match of scriptMatches) {
      parse(match[1], { ecmaVersion: 5, sourceType: 'script' });
    }

    // JSON files API contract
    const apiRes = await fetch(`${url}api/files`);
    assert.equal(apiRes.status, 200);
    const apiPayload = (await apiRes.json()) as {
      title: string;
      shareUrl: string;
      totalCount: number;
      totalSize: number;
      hasZip: boolean;
      host: string;
      files: Array<{
        id: string;
        name: string;
        fileName: string;
        folder: string;
        size: number;
        mime: string;
        kind: string;
        isImage: boolean;
        url: string;
        thumbUrl: string;
        downloadUrl: string;
      }>;
    };
    assert.equal(apiPayload.host, 'node');
    assert.equal(apiPayload.hasZip, true);
    assert.equal(apiPayload.totalCount, photos.length);
    assert.equal(apiPayload.files.length, photos.length);

    const map = new Map<string, string>();
    for (let i = 0; i < photos.length; i++) {
      const p = photos[i];
      const dto = apiPayload.files[i];
      assert.equal(dto.id, p.id);
      assert.equal(dto.downloadUrl, `original/${p.id}`);
      assert(page.includes(p.id));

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

      // Verify sequential download endpoints (original/<id> and download/<id>)
      for (const dlPath of [`original/${p.id}`, `download/${p.id}`]) {
        const dlRes = await fetch(`${url}${dlPath}`);
        assert.equal(dlRes.status, 200);
        const cd = dlRes.headers.get('content-disposition') || '';
        assert(cd.includes('attachment'), `Missing attachment Content-Disposition: ${cd}`);
        assert(cd.includes("filename*=UTF-8''"), `Missing RFC5987 UTF-8 filename: ${cd}`);
        const dlBytes = Buffer.from(await dlRes.arrayBuffer());
        const dlHash = crypto.createHash('sha256').update(dlBytes).digest('hex');
        assert.equal(dlHash, fileHash);
      }
    }

    console.log('Access restrictions + ES5 JS + API + Downloads OK. Verified files:', photos.length);

    // ZIP archive integrity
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
    console.log('ZIP exact SHA-256 match:', photos.length, 'files, archive bytes:', bytes.length);
  } finally {
    server.closeAllConnections();
    server.close();
  }
}

main().catch(e => {
  console.error(e);
  process.exitCode = 1;
});
