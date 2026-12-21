import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import vm from 'node:vm';
import assert from 'node:assert/strict';
import { parse } from 'acorn';

function testIos7VmSandbox(sampleDir: string): void {
  const bundlePath = path.resolve(process.cwd(), 'dist/transfer_ios7.js');
  assert(fs.existsSync(bundlePath), 'Missing dist/transfer_ios7.js');
  const code = fs.readFileSync(bundlePath, 'utf8');

  // Strict ES5 syntax check
  parse(code, { ecmaVersion: 5, sourceType: 'script' });

  let openedUrl = '';
  let userToggle = true;
  let stoppedCount = 0;
  let boundPort = 0;
  let httpHandler: ((req: any) => any) | null = null;
  const logs: string[] = [];
  let timerSeq = 0;

  const ctx = vm.createContext({
    // Explicitly omit globalThis to simulate iOS 7 JavaScriptCore ES5.1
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
        const full = path.join(dirPath, ent.name);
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
  assert(ctx.TransferHost && typeof ctx.TransferHost.start === 'function', 'TransferHost.start missing');
  assert(typeof ctx.TransferHost.stop === 'function', 'TransferHost.stop missing');

  // 1. Toggle ON -> starts server + opens Safari URL
  const status = ctx.TransferHost.start({ isUserToggle: true, rootDir: sampleDir, port: 8787 });
  assert.equal(status.running, true);
  assert.equal(status.port, 8787);
  assert.equal(status.url, 'http://192.168.1.42:8787/');
  assert.equal(status.count, 3);
  assert.equal(openedUrl, 'http://192.168.1.42:8787/');
  assert(httpHandler !== null, 'HTTP handler was not registered');

  // 2. GET / (album.html) + inline ES5 check
  const homeResp = httpHandler!({ method: 'GET', url: '/', path: '/', query: '', headers: {}, bodyText: '', remoteAddress: '192.168.1.10' });
  assert.equal(homeResp.status, 200);
  assert(String(homeResp.headers['Content-Type']).includes('text/html'));
  const scriptMatches = [...String(homeResp.bodyText).matchAll(/<script>([\s\S]*?)<\/script>/g)];
  assert(scriptMatches.length > 0);
  for (const m of scriptMatches) {
    parse(m[1], { ecmaVersion: 5, sourceType: 'script' });
  }

  // 3. GET /api/files
  const apiResp = httpHandler!({ method: 'GET', url: '/api/files', path: '/api/files', query: '', headers: {}, bodyText: '', remoteAddress: '192.168.1.10' });
  assert.equal(apiResp.status, 200);
  const apiJson = JSON.parse(apiResp.bodyText);
  assert.equal(apiJson.host, 'ios7');
  assert.equal(apiJson.hasZip, false);
  assert.equal(apiJson.totalCount, 3);
  assert.equal(apiJson.files.length, 3);

  const imgDto = apiJson.files.find((f: any) => f.isImage);
  const txtDto = apiJson.files.find((f: any) => !f.isImage);
  assert(imgDto && txtDto);

  // 4. GET /original/<id> & /download/<id> -> attachment header + filePath streaming
  for (const route of [`/${imgDto.downloadUrl}`, `/download/${txtDto.id}`]) {
    const dlResp = httpHandler!({ method: 'GET', url: route, path: route, query: '', headers: {}, bodyText: '', remoteAddress: '192.168.1.10' });
    assert.equal(dlResp.status, 200);
    assert(String(dlResp.headers['Content-Disposition']).includes('attachment'));
    assert(String(dlResp.headers['Content-Disposition']).includes("filename*=UTF-8''"));
    assert(fs.existsSync(dlResp.filePath));
  }

  // 5. Non-image thumb -> 404; POST -> 405
  const thumbMissing = httpHandler!({ method: 'GET', url: `/thumb/${txtDto.id}`, path: `/thumb/${txtDto.id}`, query: '', headers: {}, bodyText: '', remoteAddress: '192.168.1.10' });
  assert.equal(thumbMissing.status, 404);
  const badMethod = httpHandler!({ method: 'POST', url: '/', path: '/', query: '', headers: {}, bodyText: '', remoteAddress: '192.168.1.10' });
  assert.equal(badMethod.status, 405);

  // 6. Toggle OFF -> clean teardown
  ctx.TransferHost.stop();
  assert.equal(stoppedCount, 1);
  assert.equal(ctx.TransferHost.status().running, false);

  // 7. Daemon boot with isUserToggle=false must NOT open Safari
  openedUrl = '';
  userToggle = false;
  ctx.TransferHost.start({ isUserToggle: false, rootDir: sampleDir, port: 8787 });
  assert.equal(openedUrl, '');
  ctx.TransferHost.stop();
  assert(logs.length > 0);
  console.log('iOS 7 JSC ES5 sandbox OK: lifecycle, Safari openUrl, HTTP API, streaming download');
}

function makeEs3VmBase(extra: Record<string, unknown>): vm.Context {
  const ctx = vm.createContext({ ...extra });
  // Strip ES5-only features inside the isolated VM realm to guarantee pure ES3 execution
  vm.runInContext(
    `
    Object.defineProperty = function() { throw new Error("ES5 Object.defineProperty forbidden in ES3"); };
    Object.keys = undefined;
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
  function toFolder(dirPath: string) {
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
    GetFolder: (p: string) => toFolder(p),
    GetParentFolderName: (p: string) => path.dirname(p),
    GetAbsolutePathName: (p: string) => path.resolve(p),
    CreateFolder: (p: string) => fs.mkdirSync(p, { recursive: true }),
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

  // Strict ASCII + ES3 syntax check
  assert.equal(/[^\x00-\x7f]/.test(code), false, 'dist/transfer_cscript.js must be pure ASCII');
  parse(code, { ecmaVersion: 3, sourceType: 'script' });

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
  assert(echoed.includes('HTTP'), `Expected usage hint, got: ${echoed}`);

  // 2. Folder sharing via WSH FSO + HTTP bridge
  let openedUrl = '';
  let wshHandler: ((req: any) => any) | null = null;
  const tempWork = fs.mkdtempSync(path.join(os.tmpdir(), 'wsh-vm-'));
  try {
    const fso = makeMockFso(tempWork);
    const bridgeCtx = makeEs3VmBase({
      WScript: {
        Arguments: { length: 1, Item: () => sampleDir },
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
        return {};
      },
      Enumerator: makeStrictEnumeratorCtor(),
      __wshGetLanIp: () => '192.168.1.88',
      __wshOpenUrl: (u: string) => {
        openedUrl = u;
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

    const apiResp = wshHandler!({ method: 'GET', url: '/api/files', path: '/api/files', query: '', headers: {}, bodyText: '', remoteAddress: '192.168.1.5' });
    assert.equal(apiResp.status, 200);
    const apiJson = JSON.parse(apiResp.bodyText);
    assert.equal(apiJson.host, 'wsh');
    assert.equal(apiJson.totalCount, 3);

    const dlResp = wshHandler!({ method: 'GET', url: `/${apiJson.files[0].downloadUrl}`, path: `/${apiJson.files[0].downloadUrl}`, query: '', headers: {}, bodyText: '', remoteAddress: '192.168.1.5' });
    assert.equal(dlResp.status, 200);
    assert(String(dlResp.headers['Content-Disposition']).includes('attachment'));

    // 3. Real Windows WMI SAFEARRAY + PowerShell background path (no __wshGetLanIp shortcut)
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

    const psCtx = makeEs3VmBase({
      WScript: {
        Arguments: { length: 1, Item: () => sampleDir },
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
            // Virtual adapter without gateway should be skipped in favor of gateway adapter
            { IPAddress: wrapSafe(['192.168.56.1']), DefaultIPGateway: null },
            // Primary Wi-Fi adapter with IPv6 + private IPv4 + DefaultIPGateway
            { IPAddress: wrapSafe(['fe80::1', '192.168.1.88']), DefaultIPGateway: wrapSafe(['192.168.1.1']) }
          ]
        };
      },
      ActiveXObject: function (name: string) {
        if (!new.target) throw new Error('E_NOTIMPL: ActiveXObject must be called with new');
        if (name === 'Scripting.FileSystemObject') {
          return {
            ...fso,
            FolderExists: (p: string) => (p.includes('win11-ios7-share-') ? fs.existsSync(p) : fso.FolderExists(p)),
            FileExists: (p: string) => savedFiles.has(p) || fso.FileExists(p),
            OpenTextFile: (p: string) => ({
              ReadAll: () => savedFiles.get(p)?.content || fs.readFileSync(p, 'utf8'),
              Close: () => {}
            })
          };
        }
        if (name === 'ADODB.Stream') {
          const state = { text: '', position: 0, type: 2 };
          return {
            get Type() {
              return state.type;
            },
            set Type(v: number) {
              state.type = v;
            },
            Charset: 'utf-8',
            get Position() {
              return state.position;
            },
            set Position(v: number) {
              state.position = v;
            },
            Open: () => {},
            Close: () => {},
            WriteText: (t: string) => {
              state.text = t;
            },
            CopyTo: (dest: any) => {
              dest._copied = state.text;
              dest._strippedBom = state.type === 1 && state.position === 3;
            },
            SaveToFile: function (p: string) {
              const hasBom = (this as any)._strippedBom ? false : true;
              savedFiles.set(p, { content: (this as any)._copied || state.text, bom: hasBom });
            }
          };
        }
        if (name === 'WScript.Shell') {
          return {
            ExpandEnvironmentStrings: (s: string) => (s === '%TEMP%' ? tempWork : s),
            Run: (cmd: string, style: number) => {
              launchedCmd = cmd;
              launchedWindowStyle = style;
              const match = /-File "([^"]+)"/.exec(cmd);
              if (match) {
                const workDir = path.dirname(match[1]);
                savedFiles.set(workDir + '\\ready.txt', { content: '8787', bom: false });
              }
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
        return {};
      }
    });

    vm.runInContext(code, psCtx);
    assert.equal(launchedWindowStyle, 0, 'Must launch hidden without CMD popup');
    assert(launchedCmd.includes('powershell.exe') && launchedCmd.includes('-WindowStyle Hidden'));
    assert.equal(shellExecutedUrl, 'http://192.168.1.88:8787/');

    const ps1Entry = [...savedFiles.entries()].find(([k]) => k.endsWith('server.ps1'));
    const htmlEntry = [...savedFiles.entries()].find(([k]) => k.endsWith('index.html'));
    const manifestEntry = [...savedFiles.entries()].find(([k]) => k.endsWith('manifest.json'));
    const routesEntry = [...savedFiles.entries()].find(([k]) => k.endsWith('routes.json'));
    assert(ps1Entry && htmlEntry && manifestEntry && routesEntry);
    assert.equal(ps1Entry[1].bom, true, 'server.ps1 must be saved with UTF-8 BOM for PowerShell 5.1');
    assert.equal(htmlEntry[1].bom, false, 'index.html must be saved without UTF-8 BOM');
    assert.equal(manifestEntry[1].bom, false, 'manifest.json must be saved without UTF-8 BOM');
  } finally {
    fs.rmSync(tempWork, { recursive: true, force: true });
  }

  console.log('Windows WSH ES3 sandbox OK: ASCII, ES3, FSO + hidden PowerShell server + browser launch');
}

function main(): void {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'hosts-test-'));
  try {
    const sub = path.join(tmp, '100APPLE');
    fs.mkdirSync(sub);
    fs.writeFileSync(path.join(sub, 'IMG_0001.JPG'), Buffer.from([0xff, 0xd8, 0xff, 0xd9]));
    fs.writeFileSync(path.join(sub, '测试视频.mp4'), Buffer.from('mp4-stub'));
    fs.writeFileSync(path.join(tmp, 'notes.txt'), 'hello');

    testIos7VmSandbox(tmp);
    testWshEs3Sandbox(tmp);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

main();
