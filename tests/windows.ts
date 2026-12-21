import { verifyLifetime } from './lifetime.ts';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';

const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'transfer test-'));
const dist = path.join(temp, 'dist');
const folder = "旅行 [2026] O'Brien";
const script = path.join(dist, 'transfer_cscript.js');
fs.mkdirSync(dist);
fs.mkdirSync(path.join(temp, folder));
fs.copyFileSync('dist/transfer_cscript.js', script);
function run(...args: string[]) {
  console.log('Starting WSH', args);
  execFileSync('cscript.exe', ['//nologo', '//E:JScript', script, ...args], {
    cwd: temp, env: {...process.env, TRANSFER_NO_BROWSER: '1'}, stdio: 'inherit', timeout: 50000
  });
}
async function request(route: string, init?: RequestInit) {
  const r = await fetch('http://127.0.0.1:8787/' + route, { ...init, signal: AbortSignal.timeout(15000) });
  assert.equal(r.status, 200, route);
  return r;
}
try {
  for (const args of [[], ['dist'], [folder]]) {
    const root = path.join(temp, args[0] || 'dist');
    const marker = args[0] === folder ? '照片.txt' : 'default.txt';
    fs.writeFileSync(path.join(root, marker), 'hello');
    run(...args);
    assert((await (await request('')).text()).includes('btn-upload'));
    const list = await (await request('api/files')).json() as {host:string, files:{name:string,downloadUrl:string}[]};
    assert.equal(list.host, 'wsh');
    const file = list.files.find(f => f.name === marker);
    assert(file);
    assert.equal(await (await request(file.downloadUrl)).text(), 'hello');
    const name = '接收' + args.length + '.bin';
    await request('api/upload?name=' + encodeURIComponent(name), {method:'POST', body: Buffer.from([0, 128, 255])});
    assert.deepEqual(fs.readFileSync(path.join(root, name)), Buffer.from([0, 128, 255]));
    if (args[0] === folder) run('--stop');
    else await verifyLifetime('http://127.0.0.1:8787/', !args.length);
    await assert.rejects(fetch('http://127.0.0.1:8787/api/health', {signal: AbortSignal.timeout(2000)}));
  }
  console.log('Windows cscript default, relative, Unicode, GET, binary POST and stop passed');
} finally {
  run('--stop');
  fs.rmSync(temp, {recursive: true, force: true});
}
