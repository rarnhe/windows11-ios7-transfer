import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import assert from 'node:assert/strict';
import {
  classifyMediaKind,
  compareSharedNames,
  computeItemId,
  decodeBase64Utf8,
  encodeContentDisposition,
  encodeUtf8Base64,
  guessMimeType,
  isImageExtension,
  nextCollisionFreeName,
  parseQueryParam,
  sanitizeRelPath,
  sanitizeUploadFileName
} from '../src/shared/media.ts';
import {
  buildSharePayload,
  renderIndexPage,
  serializeForInlineScript,
  toJsonEs3
} from '../src/shared/gallery.ts';
import {
  isPrivateLanIpv4,
  isSameLanSubnet,
  isTrustedLanClient,
  isUsableLanIpv4,
  isValidHostKeyLine,
  isValidShareUrl,
  isVirtualAdapterName
} from '../src/shared/pairing.ts';
import { openAlbum } from '../src/core/album.ts';
import { copyPhotos } from '../src/core/transfer.ts';
import { selectLanInterface } from '../src/adapter/node-fs.ts';
import { clientKey, device } from '../src/adapter/node-pairing.ts';
import { lowerClassicJScript, validateClassicJScript } from '../build.ts';
import ssh2 from 'ssh2';
const { utils } = ssh2;

function testHexagonalAndAssetDistLayout(): void {
  const projectRoot = process.cwd();
  const srcRoot = path.resolve(projectRoot, 'src');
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

  assert.deepEqual(fs.readdirSync(path.join(srcRoot, 'port')).sort(), ['file-port.ts', 'http-port.ts']);
  for (const platform of ['activex', 'cocoa', 'node']) {
    for (const api of ['fs', 'http']) assert(fs.existsSync(path.join(srcRoot, 'adapter', platform + '-' + api + '.ts')));
  }
  const hostEntries = fs.readdirSync(path.join(srcRoot, 'host'), { withFileTypes: true });
  for (const e of hostEntries) {
    assert(!e.isDirectory(), `Nested subfolder forbidden in src/host/: ${e.name}`);
  }
  const hostNames = hostEntries.map(e => e.name).sort();
  assert.deepEqual(hostNames, ['ios7.ts', 'node.ts', 'wsh.ts', 'wsh_legacy.js']);

  // assets/ must have index.html as its ONLY .html file (no album.html, no login.html)
  const assetsDir = path.resolve(projectRoot, 'assets');
  const assetEntries = fs.readdirSync(assetsDir, { withFileTypes: true });
  const htmlFiles = assetEntries.filter(e => e.name.endsWith('.html')).map(e => e.name);
  assert.deepEqual(htmlFiles, ['index.html'], 'assets/ must contain only index.html as HTML file');
  assert(!fs.existsSync(path.join(assetsDir, 'album.html')));
  assert(!fs.existsSync(path.join(assetsDir, 'login.html')));

  // dist/ must have ZERO subdirectories, ONLY transfer_cscript.js and transfer_ios7.js as .js files,
  // and UTF-16LE .reg files saved directly in dist/
  const distDir = path.resolve(projectRoot, 'dist');
  assert(fs.existsSync(distDir), 'Missing dist/ directory');
  const distEntries = fs.readdirSync(distDir, { withFileTypes: true });
  for (const e of distEntries) {
    if (e.isDirectory() && e.name.startsWith('libimobiledevice')) continue;
    assert(!e.isDirectory(), `Subdirectory forbidden in dist/: ${e.name}`);
  }
  const jsOutputs = distEntries
    .filter(e => e.isFile() && e.name.endsWith('.js'))
    .map(e => e.name)
    .sort();
  assert.deepEqual(jsOutputs, ['transfer_cscript.js', 'transfer_ios7.js']);

  const installRegPath = path.join(distDir, 'install-folder-share.reg');
  const uninstallRegPath = path.join(distDir, 'uninstall-folder-share.reg');
  assert(fs.existsSync(installRegPath), 'Missing dist/install-folder-share.reg');
  assert(fs.existsSync(uninstallRegPath), 'Missing dist/uninstall-folder-share.reg');

  const regBytes = fs.readFileSync(installRegPath);
  assert.equal(regBytes[0], 0xff, 'install-folder-share.reg must start with UTF-16LE BOM 0xFF');
  assert.equal(regBytes[1], 0xfe, 'install-folder-share.reg must start with UTF-16LE BOM 0xFE');
  const regText = regBytes.subarray(2).toString('utf16le');
  assert(regText.startsWith('Windows Registry Editor Version 5.00'));
  assert(regText.includes('Directory\\shell\\Windows11Ios7Transfer'));
  assert(regText.includes('Directory\\Background\\shell\\Windows11Ios7Transfer'));
  assert(regText.includes('LibraryFolder\\Background\\shell\\Windows11Ios7Transfer'));
  assert(regText.includes('*\\shell\\Windows11Ios7Transfer'));
  assert(regText.includes('Drive\\shell\\Windows11Ios7Transfer'));
  assert(regText.includes('"Position"="Top"'));
  assert(regText.includes('transfer_cscript.js'));
}

function testClassicJScriptCompilerAndSharedCodecs(): void {
  const sample = 'var o={default:1,delete:2}; var r=o.default+o.delete; var re=/[\\/](foo)(?:bar)/gi; var cn="局域网";';
  const { code, regexes } = lowerClassicJScript(sample);
  validateClassicJScript(code);
  assert.equal(regexes.length, 1);
  assert.match(code, /new RegExp/);
  assert.throws(() => validateClassicJScript('var f = () => 1;'));
  assert.throws(() => validateClassicJScript('var r = /x/;'));
  assert.throws(() => lowerClassicJScript('var r = /(?<=x)y/;'));

  const text = '你好 Windows 11 & iOS 7 🚀 <script>';
  assert.equal(decodeBase64Utf8(encodeUtf8Base64(text)), text);
  assert.equal(decodeBase64Utf8(Buffer.from(text, 'utf8').toString('base64')), text);

  assert.equal(parseQueryParam('name=%E9%A3%8E%E6%99%AF+01.jpg&folder=2026%2Ftrip&append=1', 'name'), '风景 01.jpg');
  assert.equal(parseQueryParam('name=a&folder=2026%2Ftrip&append=1', 'folder'), '2026/trip');
  assert.equal(parseQueryParam('?append=1', 'append'), '1');

  assert.equal(sanitizeUploadFileName('../bad:name?.jpg '), 'bad_name_.jpg');
  assert.equal(sanitizeUploadFileName('CON.txt'), '_CON.txt');
  const existing = new Set(['image.jpg', 'image_1.jpg']);
  assert.equal(nextCollisionFreeName('image.jpg', c => existing.has(c)), 'image_2.jpg');

  const id1 = computeItemId('100APPLE/IMG_0001.JPG', 1024, 1700000000000);
  assert.match(id1, /^[0-9a-f]{24}$/);
  assert.equal(classifyMediaKind('photo.JPG'), 'image');
  assert.equal(classifyMediaKind('clip.MOV'), 'video');
  assert.equal(classifyMediaKind('readme.txt'), 'file');
  assert.equal(isImageExtension('.jpeg'), true);
  assert.equal(guessMimeType('a.png'), 'image/png');

  const cd = encodeContentDisposition('风景 01.jpg', 'attachment');
  assert(cd.startsWith('attachment; filename="'));
  assert(cd.includes("filename*=UTF-8''"));

  assert.equal(sanitizeRelPath('../a/./b\\c.jpg'), 'a/b/c.jpg');

  const es3Json = toJsonEs3({ a: 1, b: '你好<script>', c: [true, null] });
  assert(!es3Json.includes('<script>'));
  assert.deepEqual(JSON.parse(es3Json), { a: 1, b: '你好<script>', c: [true, null] });
  assert(!serializeForInlineScript(['</script>']).includes('</script>'));

  const payload = buildSharePayload(
    '测试 <Share>',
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
    'ios7',
    true,
    ['EmptySubfolder']
  );
  assert.equal(payload.canWrite, true);
  assert.deepEqual(payload.folders, ['100APPLE', 'EmptySubfolder']);
  const html = renderIndexPage('<title>@@TITLE@@</title><p>@@SHARE_URL@@</p><script>var M=@@META@@,L=@@LIST@@;</script>', payload);
  assert(html.includes('&lt;Share&gt;'));
  assert(html.includes('http://192.168.1.10:8787/'));
  assert(html.includes(id1));

  // Natural sorting check (ES3 shared helper + index.html) & aspect-ratio-preserving thumbnail CSS
  assert.deepEqual(
    ['IMG_10.JPG', 'IMG_2.JPG', 'IMG_1.JPG', 'img_20.jpg', '照片10.png', '照片2.png'].sort(compareSharedNames),
    ['IMG_1.JPG', 'IMG_2.JPG', 'IMG_10.JPG', 'img_20.jpg', '照片2.png', '照片10.png']
  );
  const indexHtml = fs.readFileSync(path.resolve(process.cwd(), 'assets/index.html'), 'utf8');
  assert(indexHtml.includes('function compareNatural('), 'assets/index.html must include compareNatural');
  assert(
    indexHtml.includes('background-size:cover'),
    'assets/index.html .tile-img must fill frame with background-size:cover'
  );
  assert(
    indexHtml.includes('syncTileFrameFromFirstImage') && indexHtml.includes('tile-ratio-style'),
    'assets/index.html must unify frame ratio from first visible image and screen ratio'
  );
  assert(
    indexHtml.includes('#screen{position:absolute;left:0;right:0;top:0;bottom:0') &&
      indexHtml.includes("el('stage').className = 'clean'"),
    'assets/index.html lightbox must open in-page fullscreen with floating controls hidden'
  );
  assert(
    indexHtml.includes('id="stage-close"') &&
      !indexHtml.includes('‹ 返回') &&
      indexHtml.includes("el('stage-index').textContent = (stagePos + 1) + '/' + previewFiles.length") &&
      indexHtml.includes('x < w * 0.3') &&
      indexHtml.includes('x > w * 0.7') &&
      !indexHtml.includes('ontouchstart') &&
      !indexHtml.includes('ontouchend') &&
      !indexHtml.includes('edgeTop') &&
      !indexHtml.includes('edgeBottom') &&
      !indexHtml.includes('sideZone') &&
      !indexHtml.includes('id="play"') &&
      !indexHtml.includes('id="btn-slideshow"'),
    'assets/index.html lightbox must use < icon, 2/100 counter, left/right click turn, center toggle, and remove swipe/slideshow'
  );
  assert(
    indexHtml.includes('id="stage-info-btn"') &&
      indexHtml.includes('id="stage-save"') &&
      indexHtml.includes('id="stage-del"') &&
      indexHtml.includes('stage-icon-btn') &&
      indexHtml.includes("btn.className = stageInfoOpen ? 'stage-icon-btn is-active' : 'stage-icon-btn';") &&
      indexHtml.includes('-webkit-appearance:none;appearance:none;outline:none;') &&
      indexHtml.includes('background:transparent;border:none;') &&
      indexHtml.includes('r="7.5"') &&
      indexHtml.includes('stroke-width="1.8"') &&
      indexHtml.includes('id="stage-info-pop"') &&
      indexHtml.includes('renderStageInfo'),
    'assets/index.html top-right bar must show unified borderless monochrome wireframe info, download, and delete icons with preserved button class'
  );
  const daemonSource = fs.readFileSync(path.resolve(process.cwd(), 'src/native/daemon/main.m'), 'utf8');
  assert(
    daemonSource.includes('SSDownloadKindMovie') &&
      daemonSource.includes('@"feature-movie"') &&
      !daemonSource.includes('@"kind": @"music-video"'),
    'src/native/daemon/main.m must import single videos using SSDownloadKindMovie (feature-movie) instead of music-video'
  );
  const photosHelperSource = fs.readFileSync(path.resolve(process.cwd(), 'src/native/photos/TransferPhotos.m'), 'utf8');
  assert(
    photosHelperSource.includes('RemoveAssetFromAlbum') &&
      photosHelperSource.includes('IsAssetInAlbum') &&
      photosHelperSource.includes('IsSpecificCameraRollPredicate') &&
      photosHelperSource.includes('savedPhotosAlbum') &&
      photosHelperSource.includes('albKind == 1000') &&
      photosHelperSource.includes('Asset albums after move:'),
    'src/native/photos/TransferPhotos.m must exclude synced album assets from Camera Roll (kind=1000/1613) and verify inverse albums relationship'
  );
  assert(
    indexHtml.includes('id="stage-strip"') &&
      indexHtml.includes('renderStageStrip') &&
      indexHtml.includes('strip-slot is-empty') &&
      indexHtml.includes('is-current') &&
      indexHtml.includes('width:60px') &&
      indexHtml.includes('UPLOAD_CONCURRENCY_WIN') &&
      indexHtml.includes('16 * 1024 * 1024') &&
      indexHtml.includes('pumpUploadPool'),
    'assets/index.html bottom bar must be full-width centered wider-current filmstrip and include fast upload pool'
  );
  assert(
    indexHtml.includes('id="resume-bar"') &&
      indexHtml.includes('id="btn-resume-open"') &&
      indexHtml.includes('w11_ios7_last_view') &&
      indexHtml.includes('saveLastViewedItem') &&
      indexHtml.includes('readLastViewedRecord') &&
      indexHtml.includes('resumeLastViewed'),
    'assets/index.html must support localStorage resume-viewing bar'
  );
  assert(indexHtml.includes('orientationchange'), 'assets/index.html must handle orientationchange');
  assert(
    indexHtml.includes('上传照片 / 视频') &&
      indexHtml.includes('上传文件夹') &&
      indexHtml.includes('id="btn-upload-folder"') &&
      indexHtml.includes('id="folder-input"') &&
      indexHtml.includes('webkitdirectory') &&
      indexHtml.includes('webkitGetAsEntry') &&
      !indexHtml.includes('id="btn-mkdir"') &&
      !indexHtml.includes('新建文件夹'),
    'assets/index.html must expose standalone photo/video and folder upload buttons without mkdir button'
  );
  assert(
    indexHtml.includes('return compareNatural(a.sortKey, b.sortKey);'),
    'assets/index.html upload queue must naturally sort files before sequential upload'
  );
  assert(
    !indexHtml.includes('id="upload-notify"') &&
      !indexHtml.includes('window.Notification') &&
      indexHtml.includes('api/upload-done') &&
      indexHtml.includes('相簿已上传') &&
      indexHtml.includes('&album=') &&
      indexHtml.includes("meta.host !== 'ios7'"),
    'assets/index.html must not show HTML/Web completion popups and must trigger api/upload-done with album message only for ios7'
  );
  assert(
    indexHtml.includes('上传相簿') &&
      indexHtml.includes('id="album-picker"') &&
      indexHtml.includes('http://127.0.0.1:8787') &&
      indexHtml.includes('/api/local-albums') &&
      indexHtml.includes('/api/push-album') &&
      indexHtml.includes('/api/push-status') &&
      indexHtml.includes('/api/push-cancel'),
    'assets/index.html must support iPad local album picker calling loopback daemon APIs'
  );
  assert(
    indexHtml.includes('function isLoopbackPage()') &&
      indexHtml.includes('isLocalControlPage') &&
      indexHtml.includes("el('btn-download-all').className = isLocalControlPage ? 'btn btn-primary btn-hidden' : 'btn btn-primary'"),
    'assets/index.html must hide download-all and upload buttons on loopback control page'
  );
  assert(
    indexHtml.includes('id="btn-synced-albums"') &&
      indexHtml.includes('id="synced-albums-modal"') &&
      indexHtml.includes('api/synced-albums') &&
      indexHtml.includes('api/delete-synced-album'),
    'assets/index.html must expose synced photo folder management UI'
  );
  const routerSrc = fs.readFileSync(path.resolve(process.cwd(), 'src/core/router.ts'), 'utf8');
  const nodeHttpSrc = fs.readFileSync(path.resolve(process.cwd(), 'src/adapter/node-http.ts'), 'utf8');
  assert(
    routerSrc.includes("connect-src 'self' http://127.0.0.1:8787"),
    'src/core/router.ts CSP must allow connect-src http://127.0.0.1:8787'
  );
  assert(
    nodeHttpSrc.includes("connect-src 'self' http://127.0.0.1:8787"),
    'src/adapter/node-http.ts CSP must allow connect-src http://127.0.0.1:8787'
  );
}

function testPairingAndCore(): void {
  const nic = { address: '192.168.1.10', netmask: '255.255.255.0' };
  assert.equal(isSameLanSubnet('192.168.1.42', nic), true);
  assert.equal(isSameLanSubnet('192.168.2.42', nic), false);
  assert.equal(isValidShareUrl('http://192.168.1.10:8787/'), true);
  assert.equal(isValidShareUrl('ftp://192.168.1.10/'), false);

  assert.equal(isVirtualAdapterName('vEthernet (WSL (Hyper-V firewall))'), true);
  assert.equal(isVirtualAdapterName('以太网适配器 vEthernet (WSL (Hyper-V firewall))'), true);
  assert.equal(isVirtualAdapterName('WLAN'), false);
  assert.equal(isVirtualAdapterName('无线局域网适配器 WLAN'), false);
  assert.equal(isPrivateLanIpv4('100.64.10.20'), true);
  assert.equal(isUsableLanIpv4('169.254.1.2'), false);
  assert.equal(isUsableLanIpv4('127.0.0.1'), false);
  assert.equal(isUsableLanIpv4('59.66.10.20'), true);

  const makeEntry = (address: string, netmask = '255.255.255.0') => [
    {
      address,
      netmask,
      family: 'IPv4' as const,
      mac: '00:00:00:00:00:00',
      internal: false,
      cidr: `${address}/24`
    }
  ];

  for (const wifiIp of ['192.168.1.105', '100.64.10.20', '59.66.10.20']) {
    const ifaces = {
      'vEthernet (WSL (Hyper-V firewall))': makeEntry('172.22.224.1', '255.255.240.0'),
      WLAN: makeEntry(wifiIp)
    };
    assert.equal(selectLanInterface(ifaces, 'WLAN')?.address, wifiIp);
    assert.equal(selectLanInterface(ifaces, undefined)?.address, wifiIp);
  }

  assert.equal(isTrustedLanClient('59.66.10.99', { address: '59.66.10.20', netmask: '255.255.255.0' }), true);
  assert.equal(isTrustedLanClient('::ffff:100.64.10.99', { address: '100.64.10.20', netmask: '255.255.255.0' }), true);
  assert.equal(isTrustedLanClient('8.8.8.8', { address: '59.66.10.20', netmask: '255.255.255.0' }), false);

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

  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'pair-unit-'));
  try {
    const pubPath = clientKey(tmp);
    assert(fs.existsSync(pubPath));
    assert.equal(isValidHostKeyLine(fs.readFileSync(pubPath, 'utf8')), true);

    const kp = utils.generateKeyPairSync('ed25519');
    const target = device('192.168.1.55', 2222, kp.public, nic);
    assert.equal(target.host, '192.168.1.55');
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
  testHexagonalAndAssetDistLayout();
  testClassicJScriptCompilerAndSharedCodecs();
  testPairingAndCore();
  await testCopyPhotosEdgeCases();
  console.log('Architecture, flat dist/, single index.html, UTF-16LE .reg, and Babel ES3 unit tests OK');
}

main().catch(e => {
  console.error(e);
  process.exitCode = 1;
});
