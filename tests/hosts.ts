import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import vm from 'node:vm';
import assert from 'node:assert/strict';
import { parse } from 'acorn';
import { validateClassicJScript } from '../build.ts';

function extractEmbeddedPayload(code: string, varName: string): Buffer {
  const re = new RegExp('var ' + varName + '=\\[([\\s\\S]*?)\\]\\.join\\(""\\);');
  const match = re.exec(code);
  assert(match, `Missing embedded Base64 payload ${varName}`);
  const joined = (JSON.parse('[' + match[1] + ']') as string[]).join('');
  return Buffer.from(joined, 'base64');
}

function testIos7VmSandbox(sampleDir: string): void {
  const bundlePath = path.resolve(process.cwd(), 'dist/transfer_ios7.js');
  assert(fs.existsSync(bundlePath), 'Missing dist/transfer_ios7.js');
  const code = fs.readFileSync(bundlePath, 'utf8');

  // Strict ES5 syntax check & exact embedded index.html byte verification
  parse(code, { ecmaVersion: 5, sourceType: 'script' });
  assert.deepEqual(
    extractEmbeddedPayload(code, 'transferHtmlBase64'),
    fs.readFileSync(path.resolve(process.cwd(), 'assets/index.html'))
  );

  let openedUrl = '';
  let userToggle = true;
  let stoppedCount = 0;
  let boundPort = 0;
  let httpHandler: ((req: any) => any) | null = null;
  const logs: string[] = [];
  let timerSeq = 0;

  const ctx = vm.createContext({
    __ios7Log: (msg: string) => logs.push(msg),
    __ios7GetLanIp: () => '192.168.1.42',
    __ios7IsUserToggle: () => userToggle,
    __ios7OpenUrl: (url: string) => {
      openedUrl = url;
      return true;
    },
    __ios7SetTimeout: (_fn: () => void, _ms: number) => ++timerSeq,
    __ios7ClearTimeout: (_id: number) => {},
    __ios7StatFile: (p: string) => {
      if (!fs.existsSync(p)) {
        return { exists: false, isDirectory: false, isFile: false, size: 0, mtimeMs: 0 };
      }
      const st = fs.statSync(p);
      return {
        exists: true,
        isDirectory: st.isDirectory(),
        isFile: st.isFile(),
        size: st.size,
        mtimeMs: st.mtimeMs
      };
    },
    __ios7ListFiles: (dirPath: string) => {
      if (!fs.existsSync(dirPath)) return [];
      return fs.readdirSync(dirPath, { withFileTypes: true }).map(ent => {
        const full = path.posix.join(dirPath, ent.name);
        const st = fs.statSync(full);
        return {
          name: ent.name,
          path: full,
          isDirectory: ent.isDirectory(),
          size: st.size,
          mtimeMs: st.mtimeMs
        };
      });
    },
    __ios7Mkdirp: (dirPath: string) => {
      fs.mkdirSync(dirPath, { recursive: true });
      return true;
    },
    __ios7WriteFileBase64: (filePath: string, b64: string, append: boolean) => {
      const buf = Buffer.from(b64, 'base64');
      fs.writeFileSync(filePath, buf, { flag: append ? 'a' : 'w' });
      return true;
    },
    __ios7DeleteFile: (filePath: string) => {
      if (!fs.existsSync(filePath)) return false;
      fs.unlinkSync(filePath);
      return true;
    },
    __ios7GetThumbnail: (filePath: string, maxPx: number) => {
      if (!filePath || maxPx !== 320) return '';
      return `${filePath}.thumb320.jpg`;
    },
    __ios7HttpStart: (port: number, handler: (req: any) => any) => {
      boundPort = port || 8787;
      httpHandler = handler;
      return boundPort;
    },
    __ios7HttpStop: () => {
      stoppedCount++;
      httpHandler = null;
    }
  });

  vm.runInContext(code, ctx);
  assert(ctx.TransferHost && typeof ctx.TransferHost.start === 'function');

  const status = ctx.TransferHost.start({ isUserToggle: true, rootDir: sampleDir, port: 8787 });
  assert.equal(status.running, true);
  assert.equal(status.url, 'http://192.168.1.42:8787/');
  assert.equal(openedUrl, 'http://192.168.1.42:8787/');
  assert(httpHandler !== null);

  // GET / -> index.html with inline ES5 script
  const homeResp = httpHandler!({ method: 'GET', url: '/', path: '/', query: '', headers: {}, bodyText: '', remoteAddress: '192.168.1.10' });
  assert.equal(homeResp.status, 200);
  assert(String(homeResp.bodyText).includes('btn-upload'));
  assert(String(homeResp.bodyText).includes('api/import-status'));
  const scriptMatches = [...String(homeResp.bodyText).matchAll(/<script>([\s\S]*?)<\/script>/g)];
  assert(scriptMatches.length > 0);
  for (const m of scriptMatches) {
    parse(m[1], { ecmaVersion: 5, sourceType: 'script' });
  }

  // Write on iOS 7: mkdir + chunked upload + collision-safe rename + delete
  const mkdirResp = httpHandler!({
    method: 'POST',
    url: '/api/mkdir?folder=101APPLE',
    path: '/api/mkdir',
    query: 'folder=101APPLE',
    headers: {},
    bodyText: '',
    remoteAddress: '192.168.1.10'
  });
  assert.equal(mkdirResp.status, 200);
  assert.equal(JSON.parse(mkdirResp.bodyText).folder, '101APPLE');

  const upData = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x01, 0x02, 0x03]);
  const upResp1 = httpHandler!({
    method: 'POST',
    url: '/api/upload?name=image.jpg&folder=101APPLE&append=0',
    path: '/api/upload',
    query: 'name=image.jpg&folder=101APPLE&append=0',
    headers: {},
    bodyText: '',
    bodyBase64: upData.toString('base64'),
    remoteAddress: '192.168.1.10'
  });
  assert.equal(upResp1.status, 200);
  assert.equal(JSON.parse(upResp1.bodyText).fileName, 'image.jpg');

  const upResp2 = httpHandler!({
    method: 'POST',
    url: '/api/upload?name=image.jpg&folder=101APPLE&append=0',
    path: '/api/upload',
    query: 'name=image.jpg&folder=101APPLE&append=0',
    headers: {},
    bodyText: '',
    bodyBase64: upData.toString('base64'),
    remoteAddress: '192.168.1.10'
  });
  assert.equal(upResp2.status, 200);
  assert.equal(JSON.parse(upResp2.bodyText).fileName, 'image_1.jpg');

  const apiResp = httpHandler!({ method: 'GET', url: '/api/files', path: '/api/files', query: '', headers: {}, bodyText: '', remoteAddress: '192.168.1.10' });
  const apiJson = JSON.parse(apiResp.bodyText);
  assert.equal(apiJson.canWrite, true);
  assert.equal(apiJson.totalCount, 5);
  const uploaded1 = apiJson.files.find((f: any) => f.name === '101APPLE/image.jpg');
  const uploaded2 = apiJson.files.find((f: any) => f.name === '101APPLE/image_1.jpg');
  assert(uploaded1 && uploaded2);

  // GET /thumb/:id -> resolved via __ios7GetThumbnail(full, 320)
  const thumbResp = httpHandler!({
    method: 'GET',
    url: `/thumb/${uploaded1.id}`,
    path: `/thumb/${uploaded1.id}`,
    query: '',
    headers: {},
    bodyText: '',
    remoteAddress: '192.168.1.10'
  });
  assert.equal(thumbResp.status, 200);
  assert.equal(thumbResp.headers['Content-Type'], 'image/jpeg');
  assert(String(thumbResp.filePath).endsWith('.thumb320.jpg'));

  for (const dto of [uploaded1, uploaded2]) {
    const delResp = httpHandler!({
      method: 'POST',
      url: `/api/delete?id=${dto.id}`,
      path: '/api/delete',
      query: `id=${dto.id}`,
      headers: {},
      bodyText: '',
      remoteAddress: '192.168.1.10'
    });
    assert.equal(delResp.status, 200);
  }

  ctx.TransferHost.stop();
  assert.equal(stoppedCount, 1);

  openedUrl = '';
  userToggle = false;
  ctx.TransferHost.start({ isUserToggle: false, rootDir: sampleDir, port: 8787 });
  assert.equal(openedUrl, '');
  ctx.TransferHost.stop();
  assert(logs.length > 0);
  console.log('iOS 7 JSC ES5 single-file bundle OK: embedded index.html + lifecycle + Read/Write');
}

function testIos7MediaLibraryRouting(sampleDir: string): void {
  const bundlePath = path.resolve(process.cwd(), 'dist/transfer_ios7.js');
  const code = fs.readFileSync(bundlePath, 'utf8');
  const baseDir = fs.mkdtempSync(path.join(os.tmpdir(), 'ios7-media-base-'));
  try {
    let httpHandler: ((req: any) => any) | null = null;
    let timerSeq = 0;
    const photosCalls: Array<{ path: string; album: string; isVideo: boolean; bytes: Buffer }> = [];
    const videosCalls: Array<{ path: string; fileName: string; album: string; bytes: Buffer }> = [];
    const albumCalls: string[] = [];
    const notifyCalls: Array<{ title: string; message: string; album: string; target: string; video: string }> = [];
    let rejectPhotosVideo = false;
    let syncedAlbumsStore = [
      { id: 'sync-uuid-1', name: '京都旅行', count: 3 },
      { id: 'sync-uuid-2', name: '家庭聚会', count: 5 }
    ];

    const ctx = vm.createContext({
      __ios7Log: () => {},
      __ios7GetLanIp: () => '192.168.1.42',
      __ios7IsUserToggle: () => false,
      __ios7OpenUrl: () => true,
      __ios7SetTimeout: () => ++timerSeq,
      __ios7ClearTimeout: () => {},
      __ios7GetBaseDir: () => baseDir.split(path.sep).join('/'),
      __ios7StatFile: (p: string) => {
        if (!fs.existsSync(p)) {
          return { exists: false, isDirectory: false, isFile: false, size: 0, mtimeMs: 0 };
        }
        const st = fs.statSync(p);
        return { exists: true, isDirectory: st.isDirectory(), isFile: st.isFile(), size: st.size, mtimeMs: st.mtimeMs };
      },
      __ios7ListFiles: (dirPath: string) => {
        if (!fs.existsSync(dirPath)) return [];
        return fs.readdirSync(dirPath, { withFileTypes: true }).map(ent => {
          const full = path.posix.join(dirPath, ent.name);
          const st = fs.statSync(full);
          return { name: ent.name, path: full, isDirectory: ent.isDirectory(), size: st.size, mtimeMs: st.mtimeMs };
        });
      },
      __ios7Mkdirp: (dirPath: string) => {
        fs.mkdirSync(dirPath, { recursive: true });
        return true;
      },
      __ios7WriteFileBase64: (filePath: string, b64: string, append: boolean) => {
        fs.writeFileSync(filePath, Buffer.from(b64, 'base64'), { flag: append ? 'a' : 'w' });
        return true;
      },
      __ios7DeleteFile: (filePath: string) => {
        if (!fs.existsSync(filePath)) return false;
        fs.unlinkSync(filePath);
        return true;
      },
      __ios7SaveToPhotos: (filePath: string, album: string, isVideo: boolean) => {
        const bytes = fs.existsSync(filePath) ? fs.readFileSync(filePath) : Buffer.alloc(0);
        photosCalls.push({ path: filePath, album, isVideo, bytes });
        if (isVideo && rejectPhotosVideo) {
          return { ok: false, error: 'Video not compatible with Photos' };
        }
        return { ok: true, target: 'photos', album, assetUrl: 'assets-library://asset/asset.JPG?id=1&ext=JPG' };
      },
      __ios7SaveToVideos: (filePath: string, fileName: string, album: string) => {
        const bytes = fs.existsSync(filePath) ? fs.readFileSync(filePath) : Buffer.alloc(0);
        videosCalls.push({ path: filePath, fileName, album, bytes });
        if (fs.existsSync(filePath)) fs.unlinkSync(filePath);
        return { ok: true, target: 'videos' };
      },
      __ios7CreatePhotoAlbum: (album: string) => {
        albumCalls.push(album);
        return { ok: true, album };
      },
      __ios7ListSyncedAlbums: () => syncedAlbumsStore.slice(),
      __ios7DeleteSyncedAlbum: (id: string, name: string) => {
        const idx = syncedAlbumsStore.findIndex(a => (id && a.id === id) || (name && a.name === name));
        if (idx < 0) return { ok: false, error: 'Synced photo folder not found' };
        const [removed] = syncedAlbumsStore.splice(idx, 1);
        return { ok: true, name: removed.name, deletedAssets: removed.count, deletedFiles: removed.count };
      },
      __ios7NotifyUploadComplete: (title: string, message: string, album?: string, target?: string, video?: string) => {
        notifyCalls.push({
          title,
          message,
          album: album || '',
          target: target || '',
          video: video || ''
        });
        return true;
      },
      __ios7HttpStart: (port: number, handler: (req: any) => any) => {
        httpHandler = handler;
        return port || 8787;
      },
      __ios7HttpStop: () => {
        httpHandler = null;
      }
    });

    vm.runInContext(code, ctx);
    ctx.TransferHost.start({ isUserToggle: false, rootDir: sampleDir, port: 8787 });
    assert(httpHandler !== null);

    // 1. Standalone image uploaded in 2 chunks -> staged in inbox, imported ONCE on final=1, cleaned up
    const part1 = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x11, 0x22]);
    const part2 = Buffer.from([0x33, 0x44, 0xff, 0xd9]);
    const rImg0 = httpHandler!({
      method: 'POST',
      url: '/api/upload?name=single.jpg&folder=&append=0&final=0',
      path: '/api/upload',
      query: 'name=single.jpg&folder=&append=0&final=0',
      headers: {},
      bodyText: '',
      bodyBase64: part1.toString('base64'),
      remoteAddress: '192.168.1.10'
    });
    assert.equal(rImg0.status, 200);
    assert.equal(photosCalls.length, 0, 'Must NOT import to Photos before final=1');
    const rImg1 = httpHandler!({
      method: 'POST',
      url: '/api/upload?name=single.jpg&folder=&append=1&final=1',
      path: '/api/upload',
      query: 'name=single.jpg&folder=&append=1&final=1',
      headers: {},
      bodyText: '',
      bodyBase64: part2.toString('base64'),
      remoteAddress: '192.168.1.10'
    });
    assert.equal(rImg1.status, 200);
    const rImg1Json = JSON.parse(rImg1.bodyText);
    assert.equal(rImg1Json.target, 'photos');
    assert.equal(photosCalls.length, 1);
    assert.equal(photosCalls[0].album, '');
    assert.equal(photosCalls[0].isVideo, false);
    assert.deepEqual(photosCalls[0].bytes, Buffer.concat([part1, part2]));
    assert(!fs.existsSync(photosCalls[0].path), 'Staged inbox file must be cleaned up after import');
    assert(!fs.existsSync(path.join(sampleDir, 'single.jpg')), 'Must not leave duplicate copy in DCIM');

    // 2. Folder image -> Photos App custom album named after folder
    const folderImgRes = httpHandler!({
      method: 'POST',
      url: `/api/upload?name=01.png&folder=${encodeURIComponent('京都旅行')}&append=0&final=1`,
      path: '/api/upload',
      query: `name=01.png&folder=${encodeURIComponent('京都旅行')}&append=0&final=1`,
      headers: {},
      bodyText: '',
      bodyBase64: Buffer.from('png-data').toString('base64'),
      remoteAddress: '192.168.1.10'
    });
    assert.equal(folderImgRes.status, 200);
    assert.equal(JSON.parse(folderImgRes.bodyText).target, 'photos');
    assert.equal(JSON.parse(folderImgRes.bodyText).album, '京都旅行');
    assert.equal(photosCalls.length, 2);
    assert.equal(photosCalls[1].album, '京都旅行');
    assert.equal(photosCalls[1].isVideo, false);

    // 3. Standalone videos (.mp4 and .mov) -> Videos.app (NOT Photos)
    for (const vName of ['demo.mp4', 'clip.mov']) {
      const vRes = httpHandler!({
        method: 'POST',
        url: `/api/upload?name=${vName}&folder=&append=0&final=1`,
        path: '/api/upload',
        query: `name=${vName}&folder=&append=0&final=1`,
        headers: {},
        bodyText: '',
        bodyBase64: Buffer.from('video-' + vName).toString('base64'),
        remoteAddress: '192.168.1.10'
      });
      assert.equal(vRes.status, 200);
      assert.equal(JSON.parse(vRes.bodyText).target, 'videos');
    }
    assert.equal(videosCalls.length, 2);
    assert.equal(videosCalls[0].fileName, 'demo.mp4');
    assert.equal(videosCalls[0].album, '');
    assert.equal(videosCalls[1].fileName, 'clip.mov');
    assert.equal(photosCalls.length, 2, 'Standalone videos must not go to Photos.app');

    // 4. Folder video -> Photos.app independent album strictly; must NOT divert to Videos.app
    const fvRes = httpHandler!({
      method: 'POST',
      url: `/api/upload?name=v1.mp4&folder=${encodeURIComponent('京都旅行')}&append=0&final=1`,
      path: '/api/upload',
      query: `name=v1.mp4&folder=${encodeURIComponent('京都旅行')}&append=0&final=1`,
      headers: {},
      bodyText: '',
      bodyBase64: Buffer.from('folder-vid-1').toString('base64'),
      remoteAddress: '192.168.1.10'
    });
    assert.equal(fvRes.status, 200);
    assert.equal(JSON.parse(fvRes.bodyText).target, 'photos');
    assert.equal(photosCalls.length, 3);
    assert.equal(photosCalls[2].album, '京都旅行');
    assert.equal(photosCalls[2].isVideo, true);

    rejectPhotosVideo = true;
    const fvRejectRes = httpHandler!({
      method: 'POST',
      url: `/api/upload?name=v2.mov&folder=${encodeURIComponent('京都旅行')}&append=0&final=1`,
      path: '/api/upload',
      query: `name=v2.mov&folder=${encodeURIComponent('京都旅行')}&append=0&final=1`,
      headers: {},
      bodyText: '',
      bodyBase64: Buffer.from('folder-vid-2').toString('base64'),
      remoteAddress: '192.168.1.10'
    });
    assert.equal(fvRejectRes.status, 500, 'Folder video must NOT fall back to Videos.app');
    assert.equal(videosCalls.length, 2, 'Videos.app must only receive standalone videos');

    // 5. Plain file -> direct write to DCIM, no Photos/Videos bridge calls
    const plainRes = httpHandler!({
      method: 'POST',
      url: '/api/upload?name=readme_upload.txt&folder=&append=0&final=1',
      path: '/api/upload',
      query: 'name=readme_upload.txt&folder=&append=0&final=1',
      headers: {},
      bodyText: '',
      bodyBase64: Buffer.from('plain-content').toString('base64'),
      remoteAddress: '192.168.1.10'
    });
    assert.equal(plainRes.status, 200);
    assert.equal(JSON.parse(plainRes.bodyText).target, 'file');
    assert.equal(fs.readFileSync(path.join(sampleDir, 'readme_upload.txt'), 'utf8'), 'plain-content');
    assert.equal(photosCalls.length, 4);
    assert.equal(videosCalls.length, 2);
    fs.unlinkSync(path.join(sampleDir, 'readme_upload.txt'));

    // 6. POST /api/mkdir creates directory AND triggers Photos album creation
    const mkRes = httpHandler!({
      method: 'POST',
      url: `/api/mkdir?folder=${encodeURIComponent('旅行2026')}`,
      path: '/api/mkdir',
      query: `folder=${encodeURIComponent('旅行2026')}`,
      headers: {},
      bodyText: '',
      remoteAddress: '192.168.1.10'
    });
    assert.equal(mkRes.status, 200);
    assert(fs.existsSync(path.join(sampleDir, '旅行2026')));
    assert.deepEqual(albumCalls, ['旅行2026']);

    // 7. POST /api/upload-done invokes native iOS 7 system notification bridge for Photos (album) and Videos (video)
    const notifyPhotosRes = httpHandler!({
      method: 'POST',
      url: `/api/upload-done?title=${encodeURIComponent('照片')}&message=${encodeURIComponent('旅行2026相簿已上传')}&album=${encodeURIComponent('旅行2026')}&target=photos`,
      path: '/api/upload-done',
      query: `title=${encodeURIComponent('照片')}&message=${encodeURIComponent('旅行2026相簿已上传')}&album=${encodeURIComponent('旅行2026')}&target=photos`,
      headers: {},
      bodyText: '',
      remoteAddress: '192.168.1.10'
    });
    assert.equal(notifyPhotosRes.status, 200);
    assert.deepEqual(JSON.parse(notifyPhotosRes.bodyText), { ok: true, notified: true });

    const notifyVideosRes = httpHandler!({
      method: 'POST',
      url: `/api/upload-done?title=${encodeURIComponent('视频')}&message=${encodeURIComponent('demo 已导入视频')}&target=videos&video=${encodeURIComponent('demo.mp4')}`,
      path: '/api/upload-done',
      query: `title=${encodeURIComponent('视频')}&message=${encodeURIComponent('demo 已导入视频')}&target=videos&video=${encodeURIComponent('demo.mp4')}`,
      headers: {},
      bodyText: '',
      remoteAddress: '192.168.1.10'
    });
    assert.equal(notifyVideosRes.status, 200);
    assert.deepEqual(JSON.parse(notifyVideosRes.bodyText), { ok: true, notified: true });
    assert.deepEqual(notifyCalls, [
      { title: '照片', message: '旅行2026相簿已上传', album: '旅行2026', target: 'photos', video: '' },
      { title: '视频', message: 'demo 已导入视频', album: '', target: 'videos', video: 'demo.mp4' }
    ]);

    // 8. Independent synced photo folders: list & delete accessible from BOTH 127.0.0.1 and LAN 192.168.1.10
    const listLoop = httpHandler!({
      method: 'GET',
      url: '/api/synced-albums',
      path: '/api/synced-albums',
      query: '',
      headers: {},
      bodyText: '',
      remoteAddress: '127.0.0.1'
    });
    assert.equal(listLoop.status, 200);
    assert.equal(JSON.parse(listLoop.bodyText).albums.length, 2);

    const listLan = httpHandler!({
      method: 'GET',
      url: '/api/synced-albums',
      path: '/api/synced-albums',
      query: '',
      headers: {},
      bodyText: '',
      remoteAddress: '192.168.1.10'
    });
    assert.equal(listLan.status, 200);
    assert.equal(JSON.parse(listLan.bodyText).albums.length, 2);

    const delLoop = httpHandler!({
      method: 'POST',
      url: `/api/delete-synced-album?id=sync-uuid-1&name=${encodeURIComponent('京都旅行')}`,
      path: '/api/delete-synced-album',
      query: `id=sync-uuid-1&name=${encodeURIComponent('京都旅行')}`,
      headers: {},
      bodyText: '',
      remoteAddress: '127.0.0.1'
    });
    assert.equal(delLoop.status, 200);
    assert.equal(JSON.parse(delLoop.bodyText).ok, true);
    assert.equal(JSON.parse(delLoop.bodyText).deletedAssets, 3);
    assert.equal(syncedAlbumsStore.length, 1);

    const delLan = httpHandler!({
      method: 'POST',
      url: `/api/delete-synced-album?id=sync-uuid-2&name=${encodeURIComponent('家庭聚会')}`,
      path: '/api/delete-synced-album',
      query: `id=sync-uuid-2&name=${encodeURIComponent('家庭聚会')}`,
      headers: {},
      bodyText: '',
      remoteAddress: '192.168.1.10'
    });
    assert.equal(delLan.status, 200);
    assert.equal(JSON.parse(delLan.bodyText).ok, true);
    assert.equal(JSON.parse(delLan.bodyText).deletedAssets, 5);
    assert.equal(syncedAlbumsStore.length, 0);

    const delMissing = httpHandler!({
      method: 'POST',
      url: '/api/delete-synced-album?id=nonexistent',
      path: '/api/delete-synced-album',
      query: 'id=nonexistent',
      headers: {},
      bodyText: '',
      remoteAddress: '192.168.1.10'
    });
    assert.equal(delMissing.status, 500);

    ctx.TransferHost.stop();

    // 9. Zero-Base64 streaming upload via bodyFilePath + __ios7MoveFile + __ios7EnqueueMediaImport (strict FIFO order)
    let streamHandler: ((req: any) => any) | null = null;
    const queuedImports: Array<{ stagedPath: string; fileName: string; albumName: string; routeKind: string; bytes: Buffer }> = [];
    let writeB64Calls = 0;
    const streamCtx = vm.createContext({
      __ios7Log: () => {},
      __ios7GetLanIp: () => '192.168.1.42',
      __ios7IsUserToggle: () => false,
      __ios7OpenUrl: () => true,
      __ios7SetTimeout: () => ++timerSeq,
      __ios7ClearTimeout: () => {},
      __ios7GetBaseDir: () => baseDir.split(path.sep).join('/'),
      __ios7StatFile: (p: string) => {
        if (!fs.existsSync(p)) {
          return { exists: false, isDirectory: false, isFile: false, size: 0, mtimeMs: 0 };
        }
        const st = fs.statSync(p);
        return { exists: true, isDirectory: st.isDirectory(), isFile: st.isFile(), size: st.size, mtimeMs: st.mtimeMs };
      },
      __ios7ListFiles: () => [],
      __ios7Mkdirp: (dirPath: string) => {
        fs.mkdirSync(dirPath, { recursive: true });
        return true;
      },
      __ios7WriteFileBase64: () => {
        writeB64Calls++;
        throw new Error('Base64 write must not be called for streaming bodyFilePath uploads');
      },
      __ios7MoveFile: (src: string, dest: string, append: boolean) => {
        const data = fs.readFileSync(src);
        fs.writeFileSync(dest, data, { flag: append ? 'a' : 'w' });
        fs.unlinkSync(src);
        return true;
      },
      __ios7EnqueueMediaImport: (stagedPath: string, fileName: string, albumName: string, routeKind: string) => {
        const bytes = fs.readFileSync(stagedPath);
        queuedImports.push({ stagedPath, fileName, albumName, routeKind, bytes });
        return { ok: true, queued: true, target: routeKind === 'videos' ? 'videos' : 'photos', album: albumName };
      },
      __ios7DeleteFile: (p: string) => {
        if (fs.existsSync(p)) fs.unlinkSync(p);
        return true;
      },
      __ios7HttpStart: (port: number, handler: (req: any) => any) => {
        streamHandler = handler;
        return port || 8787;
      },
      __ios7HttpStop: () => {
        streamHandler = null;
      }
    });
    vm.runInContext(code, streamCtx);
    streamCtx.TransferHost.start({ isUserToggle: false, rootDir: sampleDir, port: 8787 });
    for (const [name, marker] of [['IMG_001.JPG', 'AAA'], ['IMG_002.JPG', 'BBB'], ['IMG_001.JPG', 'CCC']] as const) {
      const tmpIn = path.join(baseDir, `stream-${Math.random().toString(16).slice(2)}.part`);
      fs.writeFileSync(tmpIn, Buffer.from(marker));
      const res = streamHandler!({
        method: 'POST',
        url: `/api/upload?name=${name}&folder=${encodeURIComponent('京都')}&append=0&final=1`,
        path: '/api/upload',
        query: `name=${name}&folder=${encodeURIComponent('京都')}&append=0&final=1`,
        headers: {},
        bodyText: '',
        bodyBase64: '',
        bodyFilePath: tmpIn,
        remoteAddress: '192.168.1.10'
      });
      assert.equal(res.status, 200);
      const body = JSON.parse(res.bodyText);
      assert.equal(body.ok, true);
      assert.equal(body.queued, true);
      assert.equal(body.target, 'photos');
      assert.equal(body.album, '京都');
      assert(!fs.existsSync(tmpIn));
    }
    assert.equal(writeB64Calls, 0);
    assert.equal(queuedImports.length, 3);
    assert.equal(new Set(queuedImports.map(q => q.stagedPath)).size, 3, 'Each queued file must have a unique staged path');
    assert.deepEqual(
      queuedImports.map(q => q.bytes.toString()),
      ['AAA', 'BBB', 'CCC']
    );
    streamCtx.TransferHost.stop();

    console.log('iOS 7 media routing OK: inbox staging, Photos+albums, Videos.app, fallback, plain file, mkdir->album, synced album list/delete, system notify, zero-Base64 FIFO queue');
  } finally {
    fs.rmSync(baseDir, { recursive: true, force: true });
  }
}

function makeEs3VmBase(extra: Record<string, unknown>): vm.Context {
  const ctx = vm.createContext({ ...extra });
  vm.runInContext(
    `
    Object.defineProperty = function() { throw new Error("ES5 Object.defineProperty forbidden in ES3"); };
    Object.keys = undefined;
    Array.isArray = undefined;
    Array.prototype.indexOf = undefined;
    Array.prototype.forEach = undefined;
    Array.prototype.map = undefined;
    Array.prototype.filter = undefined;
    String.prototype.trim = undefined;
    String.prototype.startsWith = undefined;
    String.prototype.endsWith = undefined;
    `,
    ctx
  );
  return ctx;
}

function makeMockFso(baseTempDir: string) {
  function toFolder(dirPath: string): any {
    const entries = fs.readdirSync(dirPath, { withFileTypes: true });
    const files = entries
      .filter(e => e.isFile())
      .map(e => {
        const full = path.join(dirPath, e.name);
        const st = fs.statSync(full);
        return { Name: e.name, Path: full, Size: st.size, DateLastModified: st.mtime.toUTCString() };
      });
    const subFolders = entries
      .filter(e => e.isDirectory())
      .map(e => toFolder(path.join(dirPath, e.name)));
    return {
      Name: path.basename(dirPath),
      Path: dirPath,
      Files: files,
      SubFolders: subFolders
    };
  }

  return {
    FolderExists: (p: string) => fs.existsSync(p) && fs.statSync(p).isDirectory(),
    FileExists: (p: string) => fs.existsSync(p) && fs.statSync(p).isFile(),
    GetFile: () => ({ Attributes: 0 }),
    GetFolder: (p: string) => toFolder(p),
    GetParentFolderName: (p: string) => path.dirname(p),
    GetAbsolutePathName: (p: string) => path.resolve(p),
    CreateFolder: (p: string) => fs.mkdirSync(p, { recursive: true }),
    MoveFile: (src: string, dst: string) => fs.renameSync(src, dst),
    DeleteFile: (p: string) => fs.unlinkSync(p),
    OpenTextFile: (p: string) => {
      const content = fs.readFileSync(p, 'utf8');
      return { ReadAll: () => content, Close: () => {} };
    },
    _temp: baseTempDir
  };
}

function makeStrictEnumeratorCtor() {
  return function StrictEnumerator(this: any, arr: any) {
    if (!new.target) {
      throw new Error('E_NOTIMPL: Enumerator must be called with new');
    }
    let idx = 0;
    const list = Array.isArray(arr) ? arr : [];
    this.atEnd = () => idx >= list.length;
    this.moveNext = () => {
      idx++;
    };
    this.item = () => list[idx];
  };
}

function makeStrictVBArrayCtor(token: symbol) {
  return function StrictVBArray(this: any, safeArr: any) {
    if (!new.target) {
      throw new Error('E_NOTIMPL: VBArray must be called with new');
    }
    const items = safeArr && safeArr[token];
    if (!Array.isArray(items)) {
      throw new Error('Type mismatch: expected SAFEARRAY');
    }
    this.toArray = () => items.slice();
  };
}

function testWshEs3Sandbox(sampleDir: string): void {
  const bundlePath = path.resolve(process.cwd(), 'dist/transfer_cscript.js');
  assert(fs.existsSync(bundlePath), 'Missing dist/transfer_cscript.js');
  const code = fs.readFileSync(bundlePath, 'utf8');

  // Strict ASCII + ES3 + zero regex literal check + exact embedded index.html byte check
  validateClassicJScript(code);
  assert.doesNotMatch(code, /:\s*function\s+(?:rootDir|start)\s*\(/);
  assert.deepEqual(
    extractEmbeddedPayload(code, 'transferHtmlBase64'),
    fs.readFileSync(path.resolve(process.cwd(), 'assets/index.html'))
  );

  // 1. Missing folder argument -> Echo + Quit(2)
  let echoed = '';
  let quitCode = -1;
  const noArgsCtx = makeEs3VmBase({
    WScript: {
      Arguments: { length: 0, Item: () => '' },
      Echo: (m: string) => {
        echoed = m;
      },
      Quit: (c: number) => {
        quitCode = c;
      },
      Sleep: () => {}
    },
    ActiveXObject: function () {
      if (!new.target) throw new Error('E_NOTIMPL: ActiveXObject must be called with new');
      return {};
    }
  });
  vm.runInContext(code, noArgsCtx);
  assert.equal(quitCode, 2);
  assert(echoed.includes('HTTP'));

  // 2. Folder Read + Write sharing via WSH FSO + HTTP bridge (including trailing space "%V " arg!)
  let openedUrl = '';
  let wshHandler: ((req: any) => any) | null = null;
  const tempWork = fs.mkdtempSync(path.join(os.tmpdir(), 'wsh-vm-'));
  try {
    const fso = makeMockFso(tempWork);
    const bridgeCtx = makeEs3VmBase({
      WScript: {
        Arguments: { length: 1, Item: () => sampleDir + ' ' },
        Echo: (m: string) => {
          throw new Error(`Unexpected WScript.Echo: ${m}`);
        },
        Quit: (c: number) => {
          throw new Error(`Unexpected WScript.Quit: ${c}`);
        },
        Sleep: () => {}
      },
      ActiveXObject: function (name: string) {
        if (!new.target) throw new Error('E_NOTIMPL: ActiveXObject must be called with new');
        if (name === 'Scripting.FileSystemObject') return fso;
        if (name === 'Shell.Application') {
          return {
            ShellExecute: (u: string) => {
              openedUrl = u;
            }
          };
        }
        return {
          open: () => {},
          send: () => {}
        };
      },
      Enumerator: makeStrictEnumeratorCtor(),
      __wshGetLanIp: () => '192.168.1.88',
      __wshOpenUrl: (u: string) => {
        openedUrl = u;
      },
      __wshWriteFileBase64: (filePath: string, b64: string, append: boolean) => {
        fs.writeFileSync(filePath, Buffer.from(b64, 'base64'), { flag: append ? 'a' : 'w' });
        return true;
      },
      __wshHttpStart: (port: number, handler: (req: any) => any) => {
        wshHandler = handler;
        return port || 8787;
      },
      __wshHttpStop: () => {
        wshHandler = null;
      }
    });

    vm.runInContext(code, bridgeCtx);
    assert.equal(openedUrl, 'http://192.168.1.88:8787/');
    assert(wshHandler !== null);

    // Test Write (mkdir + upload + delete) inside pure ES3 WSH VM!
    const mkResp = wshHandler!({
      method: 'POST',
      url: '/api/mkdir?folder=WinInbox',
      path: '/api/mkdir',
      query: 'folder=WinInbox',
      headers: {},
      bodyText: '',
      remoteAddress: '192.168.1.5'
    });
    assert.equal(mkResp.status, 200);

    const upResp = wshHandler!({
      method: 'POST',
      url: '/api/upload?name=from-ipad.txt&folder=WinInbox&append=0',
      path: '/api/upload',
      query: 'name=from-ipad.txt&folder=WinInbox&append=0',
      headers: {},
      bodyText: '',
      bodyBase64: Buffer.from('hello from ipad safari').toString('base64'),
      remoteAddress: '192.168.1.5'
    });
    assert.equal(upResp.status, 200);
    assert.equal(
      fs.readFileSync(path.join(sampleDir, 'WinInbox', 'from-ipad.txt'), 'utf8'),
      'hello from ipad safari'
    );

    const apiResp = wshHandler!({ method: 'GET', url: '/api/files', path: '/api/files', query: '', headers: {}, bodyText: '', remoteAddress: '192.168.1.5' });
    const apiJson = JSON.parse(apiResp.bodyText);
    assert.equal(apiJson.host, 'wsh');
    assert.equal(apiJson.canWrite, true);
    assert.equal(apiJson.totalCount, 4);
    const upItem = apiJson.files.find((f: any) => f.name === 'WinInbox/from-ipad.txt');
    assert(upItem);

    const delResp = wshHandler!({
      method: 'POST',
      url: `/api/delete?id=${upItem.id}`,
      path: '/api/delete',
      query: `id=${upItem.id}`,
      headers: {},
      bodyText: '',
      remoteAddress: '192.168.1.5'
    });
    assert.equal(delResp.status, 200);

    // WSH/CScript must NOT trigger system notification on /api/upload-done
    const wshNotifyResp = wshHandler!({
      method: 'POST',
      url: '/api/upload-done?title=x&message=y',
      path: '/api/upload-done',
      query: 'title=x&message=y',
      headers: {},
      bodyText: '',
      remoteAddress: '192.168.1.5'
    });
    assert.equal(wshNotifyResp.status, 204);

    // 3. WMI SAFEARRAY + no-argument .NET launcher from a different working directory
    const savedFiles = new Map<string, { content: string; bom: boolean }>();
    let launchedCmd = '';
    let launchedWindowStyle = -1;
    let shellExecutedUrl = '';
    const safeToken = Symbol('SAFEARRAY');
    const wrapSafe = (vals: unknown[]) =>
      new Proxy(
        {},
        {
          get(_t, prop) {
            if (prop === safeToken) return vals;
            throw new Error(`SAFEARRAY property access forbidden: ${String(prop)}`);
          }
        }
      );

    const launchCtx = makeEs3VmBase({
      WScript: {
        ScriptFullName: path.join(sampleDir, 'transfer_cscript.js'),
        Arguments: { length: 0, Item: () => '' },
        Echo: (m: string) => {
          throw new Error(`Unexpected WScript.Echo: ${m}`);
        },
        Quit: (c: number) => {
          throw new Error(`Unexpected WScript.Quit: ${c}`);
        },
        Sleep: () => {}
      },
      Enumerator: makeStrictEnumeratorCtor(),
      VBArray: makeStrictVBArrayCtor(safeToken),
      GetObject: (moniker: string) => {
        assert.equal(moniker, 'winmgmts:\\\\.\\root\\cimv2');
        return {
          ExecQuery: () => [
            {
              Description: 'Hyper-V Virtual Ethernet Adapter',
              IPAddress: wrapSafe(['172.22.224.1']),
              DefaultIPGateway: wrapSafe(['172.22.224.254'])
            },
            { IPAddress: wrapSafe(['192.168.56.1']), DefaultIPGateway: null },
            { IPAddress: wrapSafe(['fe80::1', '192.168.1.88']), DefaultIPGateway: wrapSafe(['192.168.1.1']) }
          ]
        };
      },
      ActiveXObject: function (name: string) {
        if (!new.target) throw new Error('E_NOTIMPL: ActiveXObject must be called with new');
        if (name === 'Scripting.FileSystemObject') {
          return {
            ...fso,
            GetTempName: () => 'session',
            CreateFolder: () => {},
            CopyFile: () => {},
            DeleteFile: () => {},
            DeleteFolder: () => {},
            CreateTextFile: (name: string, overwrite: boolean, unicode: boolean) => ({
              Write: (content: string) => savedFiles.set(name, {content, bom: unicode}), Close: () => {}
            }),
            FolderExists: (p: string) => (p.includes('win11-ios7-share-') ? fs.existsSync(p) : fso.FolderExists(p)),
            FileExists: (p: string) => savedFiles.has(p) || fso.FileExists(p),
            OpenTextFile: (p: string) => ({
              ReadAll: () => savedFiles.get(p)?.content || fs.readFileSync(p, 'utf8'),
              Close: () => {}
            })
          };
        }
        if (name === 'WScript.Shell') {
          return {
            ExpandEnvironmentStrings: (s: string) => (s === '%TEMP%' ? tempWork : s),
            Run: (cmd: string, style: number) => {
              launchedCmd = cmd;
              launchedWindowStyle = style;
              if (cmd.includes('csc.exe')) assert(cmd.includes('http.cs'));
              else savedFiles.set(tempWork + '\\win11-ios7-share-session\\ready.txt', {content: '8787', bom: false});
              return 0;
            }
          };
        }
        if (name === 'Shell.Application') {
          return {
            ShellExecute: (u: string) => {
              shellExecutedUrl = u;
            }
          };
        }
        return {
          open: () => {},
          send: () => {}
        };
      }
    });

    vm.runInContext(code, launchCtx);
    assert.equal(launchedWindowStyle, 0);
    assert(launchedCmd.includes('http.exe'));
    assert.equal(shellExecutedUrl, 'http://127.0.0.1:8787/');
    const config = [...savedFiles.entries()].find(([k]) => k.endsWith('config.txt'))![1];
    assert.equal(Buffer.from(config.content.split('|')[1], 'base64').toString(), sampleDir);
    assert.equal(config.content.split('|')[3], '192.168.1.88');
    assert(config.bom);
    assert(!code.includes('powershell.exe'));
    assert(code.includes('TcpListener'));
    assert(code.includes('FileStream'));
    assert(code.includes('ReceiveTimeout = 30000'));
    assert(!code.includes('ReceiveTimeout = 5000'));

    const streamTmp0 = path.join(tempWork, '.upload-stream-0.part');
    const streamTmp1 = path.join(tempWork, '.upload-stream-1.part');
    const largeUploadBuf = Buffer.alloc(2.5 * 1024 * 1024, 0x5a);
    fs.writeFileSync(streamTmp0, largeUploadBuf);
    fs.writeFileSync(streamTmp1, Buffer.from('tail'));

    const frames = [
      Buffer.from(sampleDir).toString('base64') + '|8787|127.0.0.1',
      'R0VU|Lw==|127.0.0.1|',
      [
        Buffer.from('POST').toString('base64'),
        Buffer.from('/api/upload?name=streamed.bin&folder=StreamDir&append=0&final=1').toString('base64'),
        '127.0.0.1',
        '',
        Buffer.from(streamTmp0).toString('base64')
      ].join('|'),
      [
        Buffer.from('POST').toString('base64'),
        Buffer.from('/api/upload?name=streamed.bin&folder=StreamDir&append=1&final=1').toString('base64'),
        '127.0.0.1',
        '',
        Buffer.from(streamTmp1).toString('base64')
      ].join('|')
    ];
    const replies: string[] = [];
    const worker = makeEs3VmBase({
      WScript: {
        Arguments: {length: 1, Item: () => '--http-worker'},
        StdIn: { ReadLine: () => frames.shift(), get AtEndOfStream() { return !frames.length; } },
        StdOut: { WriteLine: (line: string) => replies.push(line) }
      },
      ActiveXObject: function () { return fso; },
      Enumerator: makeStrictEnumeratorCtor()
    });
    vm.runInContext(code, worker);
    assert.equal(replies[0], 'READY');
    assert(Buffer.from(replies[1].split('|')[3], 'base64').toString().includes('btn-upload'));

    // Verify 5-field streaming commit (append=0 moved atomically via MoveFile, empty 5th field)
    const r0 = replies[2].split('|');
    assert.equal(r0[0], '200');
    assert.equal(r0.length, 5);
    assert.equal(r0[4], '');
    const movedDest = path.join(sampleDir, 'StreamDir', 'streamed.bin');
    assert(fs.existsSync(movedDest), 'Expected temp upload to be moved via FSO MoveFile');
    assert.equal(fs.statSync(movedDest).size, largeUploadBuf.length);
    assert(!fs.existsSync(streamTmp0), 'Expected source temp file to be moved away');

    // Verify 5-field streaming append (append=1 returns appendTargetPath in 5th field for .NET FileStream)
    const r1 = replies[3].split('|');
    assert.equal(r1[0], '200');
    assert.equal(r1.length, 5);
    assert.equal(Buffer.from(r1[4], 'base64').toString(), movedDest);
    assert(fs.existsSync(streamTmp1), 'Expected append temp file to stay for .NET FileStream copy');
    fs.unlinkSync(movedDest);
    fs.rmdirSync(path.join(sampleDir, 'StreamDir'));
  } finally {
    fs.rmSync(tempWork, { recursive: true, force: true });
  }

  console.log('Windows WSH ES3 single-file bundle OK: ASCII, ES3, embedded index.html, Read/Write, FileStream worker');
}

function main(): void {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'hosts-test-'));
  try {
    const sub = path.join(tmp, '100APPLE');
    fs.mkdirSync(sub);
    fs.writeFileSync(path.join(sub, 'IMG_0001.JPG'), Buffer.from([0xff, 0xd8, 0xff, 0xd9]));
    fs.writeFileSync(path.join(sub, '测试视频.mp4'), Buffer.from('mp4-stub'));
    fs.writeFileSync(path.join(tmp, 'notes.txt'), 'hello');

    testIos7VmSandbox(tmp.split(path.sep).join('/'));
    testIos7MediaLibraryRouting(tmp.split(path.sep).join('/'));
    testWshEs3Sandbox(tmp);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

main();
