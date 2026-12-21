import fs from 'node:fs';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { setTimeout as wait } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { config, state, wifi, list, image, getAssetPath } from '../adapter/node-fs.ts';
import { build, startServer } from '../adapter/node-http.ts';
import { runPairCli } from '../adapter/node-pairing.ts';
import { connect, digest, remoteAPI, runSyncCli, transfer } from '../adapter/node-transfer.ts';

const currentFile = fileURLToPath(import.meta.url);
const currentDir = path.dirname(currentFile);
const marker = path.join(state, 'stop');
const pidFile = path.join(state, 'server.pid');
const openFile = path.join(state, 'open.html');

export async function isUp(): Promise<boolean> {
  try {
    const url = `http://${wifi().address}:${config.port}/`;
    if (!fs.existsSync(openFile) || !fs.readFileSync(openFile, 'utf8').includes(url)) {
      return false;
    }
    const res = await fetch(`${url}api/health`, { method: 'GET', signal: AbortSignal.timeout(1000) });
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

function openInBrowser(url: string): void {
  if (process.env.TRANSFER_NO_BROWSER === '1') return;
  try {
    if (process.platform === 'win32') {
      spawn('cmd.exe', ['/c', 'start', '', url], { detached: true, windowsHide: true, stdio: 'ignore' }).unref();
    } else if (process.platform === 'darwin') {
      spawn('open', [url], { detached: true, stdio: 'ignore' }).unref();
    }
  } catch {
    // Ignore browser launch errors in headless environments
  }
}

export async function startDaemon(): Promise<void> {
  const url = `http://${wifi().address}:${config.port}/`;
  if (await isUp()) {
    console.log('Ready:', url);
    return;
  }
  if (fs.existsSync(marker)) fs.unlinkSync(marker);
  const fd = fs.openSync(path.join(state, 'server.log'), 'a');
  const child = spawn(process.execPath, [currentFile, 'serve'], {
    cwd: path.resolve(currentDir, '..', '..'),
    detached: true,
    windowsHide: true,
    stdio: ['ignore', fd, fd]
  });
  child.unref();
  fs.closeSync(fd);
  for (let i = 0; i < 25; i++) {
    await wait(240);
    if (await isUp()) {
      console.log('Ready:', url);
      openInBrowser('http://127.0.0.1:' + config.port + '/');
      return;
    }
  }
  throw new Error('Start failed. Check state/server.log and WLAN');
}

export async function serveFolder(folderArg: string, port: number = config.port): Promise<void> {
  const targetDir = path.resolve(folderArg);
  if (!fs.existsSync(targetDir) || !fs.statSync(targetDir).isDirectory()) {
    throw new Error(`目录不存在: ${targetDir}`);
  }
  const nic = wifi();
  const { server } = build(nic, port, {
    rootDir: targetDir,
    title: path.basename(targetDir) || config.title,
    canWrite: true
  });
  // Allow an immediately preceding tab close to finish its reload grace period.
  for (let attempt = 0; ; attempt++) {
    try {
      await new Promise<void>((resolve, reject) => {
        server.once('error', reject);
        server.listen(port, nic.address === '127.0.0.1' ? nic.address : '0.0.0.0', () => {
          server.off('error', reject);
          resolve();
        });
      });
      break;
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== 'EADDRINUSE') throw error;
      if (attempt >= 12) throw new Error('端口 ' + port + ' 仍在使用，请关闭旧共享页或指定其他端口。');
      await wait(250);
    }
  }
  const addr = server.address() as { port: number };
  const activeUrl = `http://${nic.address}:${addr.port}/`;
  console.log(`Share ready (read/write): ${activeUrl}`);
  console.log(`Serving folder: ${targetDir} (${list(targetDir).length} files)`);
  console.log('Press Ctrl+C to stop.');
  const control = 'http://127.0.0.1:' + addr.port + '/';
  console.log('Local control page:', control);
  openInBrowser(control);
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
  if (cmd !== 'start') {
    const portArg = argv[1] ? Number(argv[1]) : config.port;
    await serveFolder(cmd || getAssetPath(''), Number.isFinite(portArg) && portArg > 0 ? portArg : config.port);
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
  list,
  remoteAPI,
  startServer,
  state,
  transfer,
  wifi
};

if (process.argv[1] && path.resolve(process.argv[1]) === currentFile) {
  runControl().catch(e => {
    console.error(e.message);
    process.exitCode = 1;
  });
}
