import fs from 'node:fs';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { setTimeout as wait } from 'node:timers/promises';
import { config, state, wifi, list, image } from '../adapter/catalog';
import { build, key, startServer } from '../adapter/sharing';
import { runPairCli } from '../adapter/pairing';
import { connect, digest, remoteAPI, runSyncCli, transfer } from '../adapter/transfer';

const marker = path.join(state, 'stop');
const pidFile = path.join(state, 'server.pid');
const openFile = path.join(state, 'open.html');

export async function isUp(): Promise<boolean> {
  try {
    const url = `http://${wifi().address}:${config.port}/${key()}/`;
    if (!fs.existsSync(openFile) || !fs.readFileSync(openFile, 'utf8').includes(url)) {
      return false;
    }
    const res = await fetch(url, { method: 'HEAD', signal: AbortSignal.timeout(1000) });
    return res.ok;
  } catch {
    return false;
  }
}

export async function stopDaemon(): Promise<void> {
  if (!fs.existsSync(pidFile)) return;
  const p = fs.readFileSync(pidFile, 'utf8');
  fs.writeFileSync(marker, p);
  for (let i = 0; i < 20; i++) {
    if (!fs.existsSync(pidFile)) return;
    await wait(200);
  }
  throw new Error('Stop not confirmed. Check state/server.log');
}

export async function startDaemon(): Promise<void> {
  if (await isUp()) return;
  if (fs.existsSync(marker)) fs.unlinkSync(marker);
  const fd = fs.openSync(path.join(state, 'server.log'), 'a');
  const serverJs = path.join(__dirname, 'server.js');
  const entryArgs = fs.existsSync(serverJs) ? [serverJs] : [__filename, 'serve'];
  const child = spawn(process.execPath, entryArgs, {
    cwd: __dirname,
    detached: true,
    windowsHide: true,
    stdio: ['ignore', fd, fd]
  });
  child.unref();
  fs.closeSync(fd);
  for (let i = 0; i < 25; i++) {
    await wait(240);
    if (await isUp()) {
      console.log('Ready');
      return;
    }
  }
  throw new Error('Start failed. Check state/server.log and WLAN');
}

export async function runControl(argv: string[] = process.argv.slice(2)): Promise<void> {
  const cmd = argv[0];
  if (cmd === 'stop') {
    await stopDaemon();
    return;
  }
  if (cmd === 'serve') {
    await startServer();
    return;
  }
  if (cmd === 'sync') {
    await runSyncCli();
    return;
  }
  if (cmd === 'pair') {
    await runPairCli(argv.slice(1));
    return;
  }
  if (cmd === 'prepare') {
    const items = list();
    for (const kind of ['thumb', 'view'] as const) {
      for (const p of items) {
        if (p.isImage) await image(p, kind);
      }
    }
    console.log('Prepared', items.length, 'files', wifi().address);
    return;
  }
  await startDaemon();
}

export {
  build,
  config,
  connect,
  digest,
  image,
  key,
  list,
  remoteAPI,
  startServer,
  state,
  transfer,
  wifi
};

const mainBase = require.main ? path.basename(require.main.filename) : '';
if (require.main === module && (mainBase === 'node.js' || mainBase === 'control.js' || mainBase === 'node.ts')) {
  runControl().catch(e => {
    console.error(e.message);
    process.exitCode = 1;
  });
}
