import { verifyLifetime } from './lifetime.ts';
import { spawn } from 'node:child_process';
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { createInterface } from 'node:readline';

for (const args of [[], ['dist']]) {
  const child = spawn(process.execPath, ['src/host/node.ts', ...args], {
    env: { ...process.env, TRANSFER_NO_BROWSER: '1', TRANSFER_LOOPBACK: '1' }, stdio: ['ignore', 'pipe', 'inherit']
  });
  const timer = setTimeout(() => child.kill(), 60000);
  try {
    let checked = false;
    for await (const line of createInterface({input: child.stdout})) {
      const port = /http:\/\/[\d.]+:(\d+)/.exec(line)?.[1];
      if (!port) continue;
      const url = 'http://127.0.0.1:' + port + '/';
      assert((await (await fetch(url)).text()).includes('btn-upload'));
      const data = await (await fetch(url + 'api/files')).json() as {files: {name: string}[]};
      const names = data.files.map(f => f.name);
      assert(names.includes(args.length ? 'transfer_cscript.js' : 'index.html'));
      assert(!names.includes('说明.txt'));
      await verifyLifetime(url, !args.length);
      checked = true;
      break;
    }
    assert(checked, 'Node CLI did not serve ' + (args[0] || 'assets'));
  } finally {
    clearTimeout(timer);
    if (child.exitCode === null && !child.signalCode) {
      const exit = once(child, 'exit');
      child.kill();
      await exit;
    }
  }
}
console.log('Node CLI assets and dist HTTP checks passed');
