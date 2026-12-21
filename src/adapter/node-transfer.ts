import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import os from 'node:os';
import { promisify } from 'node:util';
import { pipeline } from 'node:stream/promises';
import { fileURLToPath } from 'node:url';
import ssh2, { type SFTPWrapper } from 'ssh2';
const { Client } = ssh2;
import type { Destination, FileDetails, PhotoSource, SyncResult, SyncTarget } from '../port/file-port.ts';
import { copyPhotos } from '../core/transfer.ts';
import { config, list, state, wifi } from './node-fs.ts';
import { device } from './node-pairing.ts';

function getKeyBox(): string {
  const base = process.env.LOCALAPPDATA || os.homedir();
  return path.join(base, 'iPadGallery');
}

export async function digest(stream: AsyncIterable<Buffer | string>): Promise<string> {
  const h = crypto.createHash('sha256');
  for await (const b of stream) h.update(b);
  return h.digest('hex');
}

export async function connect(
  target: Pick<SyncTarget, 'host' | 'port' | 'hostKey'>,
  privateKey: Buffer | string
): Promise<{ sftp: SFTPWrapper; close(): void }> {
  return new Promise<{ sftp: SFTPWrapper; close(): void }>((resolve, reject) => {
    const c = new Client();
    c.once('error', reject).once('ready', () => {
      c.sftp((err, sftp) => {
        if (err) {
          c.end();
          return reject(err);
        }
        resolve({ sftp, close: () => c.end() });
      });
    });
    c.connect({
      host: target.host,
      port: target.port,
      username: 'mobile',
      privateKey,
      hostVerifier: (key: Buffer) => key.toString('base64') === target.hostKey,
      readyTimeout: 10000,
      keepaliveInterval: 10000,
      keepaliveCountMax: 3
    });
  });
}

export function remoteAPI(sftp: SFTPWrapper): Destination {
  const call = (name: keyof SFTPWrapper) => promisify((sftp[name] as Function).bind(sftp));
  const lstat = call('lstat') as (p: string) => Promise<FileDetails>;
  const mkdir = call('mkdir') as (p: string) => Promise<void>;
  const rename = call('rename') as (a: string, b: string) => Promise<void>;
  const unlink = call('unlink') as (p: string) => Promise<void>;

  return {
    stat: lstat,
    mkdir,
    rename,
    remove: unlink,
    hash: (name: string) => digest(sftp.createReadStream(name)),
    write: (local: string, remote: string) =>
      pipeline(
        fs.createReadStream(local),
        sftp.createWriteStream(remote, { flags: 'wx', mode: 0o644 })
      )
  };
}

export function transfer(
  api: Destination,
  photos: PhotoSource[],
  album: string,
  log: (line: string) => void = console.log
): Promise<SyncResult> {
  return copyPhotos(
    api,
    {
      hash: (p: string) => digest(fs.createReadStream(p)),
      temporaryName: () => crypto.randomBytes(10).toString('hex'),
      splitName: (p: string) => path.posix.parse(p)
    },
    photos,
    album,
    log
  );
}

export async function runSyncCli(): Promise<void> {
  const settings = path.join(state, 'device.json');
  if (!fs.existsSync(settings)) {
    throw new Error('尚未完成 iPad SFTP 配对。请先看 README.md。');
  }
  const target: SyncTarget = JSON.parse(fs.readFileSync(settings, 'utf8'));
  const nic = wifi();
  if (nic.address !== target.pc) {
    throw new Error('局域网地址变化，已暂停。请检查配对配置。');
  }
  const keyFile = path.join(getKeyBox(), 'client.key');
  if (!fs.existsSync(keyFile)) {
    throw new Error('找不到本机密钥');
  }
  device(target.host, target.port, `ssh-ed25519 ${target.hostKey}`, nic);
  const link = await connect(target, fs.readFileSync(keyFile));
  try {
    const r = await transfer(remoteAPI(link.sftp), list(config.source, { photosOnly: true }), path.basename(config.source));
    console.log(`完成，已传输 ${r.copied} 张，相同跳过 ${r.skipped} 张。`);
  } finally {
    link.close();
  }
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  runSyncCli().catch(e => {
    console.error(e.message);
    process.exitCode = 1;
  });
}
