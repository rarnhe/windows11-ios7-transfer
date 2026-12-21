import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import assert from 'node:assert/strict';
import {
  classifyMediaKind,
  computeItemId,
  encodeContentDisposition,
  guessMimeType,
  isImageExtension,
  sanitizeRelPath
} from '../src/shared/media';
import {
  buildSharePayload,
  renderAlbumPage,
  renderLoginPage,
  serializeForInlineScript,
  toJsonEs3
} from '../src/shared/gallery';
import { isRateLimited, isSameLanSubnet, isValidHostKeyLine, isValidShareUrl } from '../src/shared/pairing';
import { openAlbum } from '../src/core/album';
import { copyPhotos } from '../src/core/transfer';
import { clientKey, device } from '../src/adapter/pairing';
import { utils } from 'ssh2';

function testHexagonalLayout(): void {
  const srcRoot = path.resolve(process.cwd(), 'src');
  const topEntries = fs.readdirSync(srcRoot, { withFileTypes: true });
  const allowedTopDirs = new Set(['adapter', 'port', 'shared', 'core', 'host', 'native']);

  for (const entry of topEntries) {
    assert(entry.isDirectory(), `Unexpected top-level file in src/: ${entry.name}`);
    assert(allowedTopDirs.has(entry.name), `Unexpected top-level directory in src/: ${entry.name}`);
  }
  for (const dir of ['adapter', 'port', 'shared', 'core', 'host']) {
    assert(fs.existsSync(path.join(srcRoot, dir)), `Missing required src/${dir}/ directory`);
  }

  const forbiddenTechNames = new Set([
    'http.ts',
    'ssh.ts',
    'fs.ts',
    'tcp.ts',
    'crypto.ts',
    'sharp.ts',
    'ios7.ts',
    'wsh.ts',
    'node.ts'
  ]);

  for (const layer of ['adapter', 'port', 'shared', 'core']) {
    const dirPath = path.join(srcRoot, layer);
    const entries = fs.readdirSync(dirPath, { withFileTypes: true });
    assert(entries.length > 0, `src/${layer}/ must not be empty`);
    for (const e of entries) {
      assert(!e.isDirectory(), `Nested subfolder forbidden in src/${layer}/: ${e.name}`);
      assert(e.name.endsWith('.ts'), `Only .ts files allowed in src/${layer}/: ${e.name}`);
      assert(!forbiddenTechNames.has(e.name), `Technical filename forbidden in src/${layer}/: ${e.name}`);
    }
  }

  const hostEntries = fs.readdirSync(path.join(srcRoot, 'host'), { withFileTypes: true });
  for (const e of hostEntries) {
    assert(!e.isDirectory(), `Nested subfolder forbidden in src/host/: ${e.name}`);
  }
  const hostNames = hostEntries.map(e => e.name).sort();
  assert.deepEqual(hostNames, ['ios7.ts', 'node.ts', 'wsh.ts', 'wsh_legacy.js']);
}

function testSharedPureAlgorithms(): void {
  const id1 = computeItemId('100APPLE/IMG_0001.JPG', 1024, 1700000000000);
  const id2 = computeItemId('100APPLE/IMG_0001.JPG', 1024, 1700000000000);
  const id3 = computeItemId('100APPLE/IMG_0002.JPG', 1024, 1700000000000);
  assert.match(id1, /^[0-9a-f]{24}$/);
  assert.equal(id1, id2);
  assert.notEqual(id1, id3);

  assert.equal(classifyMediaKind('photo.JPG'), 'image');
  assert.equal(classifyMediaKind('clip.MOV'), 'video');
  assert.equal(classifyMediaKind('readme.txt'), 'file');
  assert.equal(isImageExtension('.jpeg'), true);
  assert.equal(isImageExtension('.mp4'), false);
  assert.equal(guessMimeType('a.png'), 'image/png');
  assert.equal(guessMimeType('a.mp4'), 'video/mp4');
  assert.equal(guessMimeType('a.unknown'), 'application/octet-stream');

  const cd = encodeContentDisposition('风景 01.jpg', 'attachment');
  assert(cd.startsWith('attachment; filename="'));
  assert(cd.includes("filename*=UTF-8''"));
  assert(cd.includes(encodeURIComponent('风景 01.jpg')));

  assert.equal(sanitizeRelPath('../a/./b\\c.jpg'), 'a/b/c.jpg');

  const es3Json = toJsonEs3({ a: 1, b: '你好<script>', c: [true, null] });
  assert(!es3Json.includes('<script>'));
  assert.deepEqual(JSON.parse(es3Json), { a: 1, b: '你好<script>', c: [true, null] });

  const scriptSafe = serializeForInlineScript(['</script>']);
  assert(!scriptSafe.includes('</script>'));

  const payload = buildSharePayload(
    '测试 <Album>',
    'http://192.168.1.10:8787/',
    [
      {
        id: id1,
        full: '/tmp/a.jpg',
        name: '100APPLE/IMG_0001.JPG',
        fileName: 'IMG_0001.JPG',
        folder: '100APPLE',
        size: 1024,
        mtimeMs: 1700000000000,
        mime: 'image/jpeg',
        kind: 'image',
        isImage: true
      }
    ],
    false,
    'ios7'
  );
  const html = renderAlbumPage('<title>@@TITLE@@</title><p>@@SHARE_URL@@</p><script>var M=@@META@@,L=@@LIST@@;</script>', payload);
  assert(html.includes('&lt;Album&gt;'));
  assert(html.includes('http://192.168.1.10:8787/'));
  assert(html.includes(id1));

  const loginHtml = renderLoginPage('<p>@@ERROR@@</p>', 'Bad <PIN>');
  assert.equal(loginHtml, '<p>Bad &lt;PIN&gt;</p>');
}

function testPairingAndCore(): void {
  const nic = { address: '192.168.1.10', netmask: '255.255.255.0' };
  assert.equal(isSameLanSubnet('192.168.1.42', nic), true);
  assert.equal(isSameLanSubnet('192.168.2.42', nic), false);
  assert.equal(isSameLanSubnet('bad-ip', nic), false);

  assert.equal(isValidShareUrl('http://192.168.1.10:8787/'), true);
  assert.equal(isValidShareUrl('ftp://192.168.1.10/'), false);

  const rl = isRateLimited([1000, 2000, 3000, 4000, 5000], 6000, 120000, 5);
  assert.equal(rl.limited, true);
  const rlOk = isRateLimited([1000, 2000], 200000, 120000, 5);
  assert.equal(rlOk.limited, false);
  assert.equal(rlOk.recent.length, 0);

  let opened = '';
  let reported = '';
  openAlbum({
    address: () => 'http://192.168.1.10:8787/',
    open: u => {
      opened = u;
    },
    report: m => {
      reported = m;
    }
  });
  assert.equal(opened, 'http://192.168.1.10:8787/');
  assert.equal(reported, '');

  openAlbum({
    address: () => 'not-a-url',
    open: () => {
      throw new Error('Should not open invalid URL');
    },
    report: m => {
      reported = m;
    }
  });
  assert(reported.length > 0);

  // Pairing keygen & device validation
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'pair-unit-'));
  try {
    const pubPath = clientKey(tmp);
    assert(fs.existsSync(pubPath));
    const pubText = fs.readFileSync(pubPath, 'utf8');
    assert.equal(isValidHostKeyLine(pubText), true);

    const kp = utils.generateKeyPairSync('ed25519');
    const target = device('192.168.1.55', 2222, kp.public, nic);
    assert.equal(target.host, '192.168.1.55');
    assert.equal(target.pc, '192.168.1.10');

    assert.throws(() => device('10.0.0.5', 2222, kp.public, nic));
    assert.throws(() => device('192.168.1.10', 2222, kp.public, nic));
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

async function testCopyPhotosEdgeCases(): Promise<void> {
  const files = new Map<string, { data: string; isDir: boolean }>();
  files.set('/Pictures', { data: '', isDir: true });

  const dest = {
    async stat(p: string) {
      const e = files.get(p);
      if (!e) {
        const err = new Error('ENOENT') as Error & { code: string };
        err.code = 'ENOENT';
        throw err;
      }
      return {
        size: e.data.length,
        isFile: () => !e.isDir,
        isDirectory: () => e.isDir
      };
    },
    async mkdir(p: string) {
      files.set(p, { data: '', isDir: true });
    },
    async hash(p: string) {
      return 'hash:' + (files.get(p)?.data || '');
    },
    async write(src: string, dst: string) {
      files.set(dst, { data: src, isDir: false });
    },
    async rename(a: string, b: string) {
      const v = files.get(a)!;
      files.delete(a);
      files.set(b, v);
    },
    async remove(p: string) {
      files.delete(p);
    }
  };

  const local = {
    hash: async (s: string) => 'hash:' + s,
    temporaryName: () => 'tmp123',
    splitName: (n: string) => path.posix.parse(n)
  };

  await assert.rejects(
    copyPhotos(dest, local, [{ full: 'x', name: '../escape.jpg', size: 1 }], 'album', () => {}),
    /Invalid name/
  );

  const res = await copyPhotos(dest, local, [{ full: 'abc', name: 'sub/photo.jpg', size: 3 }], 'trip', () => {});
  assert.deepEqual(res, { copied: 1, skipped: 0 });
  assert.equal(files.has('/Pictures/trip/sub/photo.jpg'), true);
}

async function main(): Promise<void> {
  testHexagonalLayout();
  testSharedPureAlgorithms();
  testPairingAndCore();
  await testCopyPhotosEdgeCases();
  console.log('Architecture invariants + shared/core unit tests OK');
}

main().catch(e => {
  console.error(e);
  process.exitCode = 1;
});
