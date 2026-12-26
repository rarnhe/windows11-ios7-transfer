import path from 'node:path';
import fs from 'node:fs';
import crypto from 'node:crypto';
import net from 'node:net';
import os from 'node:os';
import { fileURLToPath } from 'node:url';
import ssh2 from 'ssh2';
const { utils } = ssh2;
import type { LanInterface } from '../port/file-port.ts';
import type { SyncTarget } from '../port/file-port.ts';
import { isSameLanSubnet, isValidHostKeyLine } from '../shared/pairing.ts';
import { state, wifi } from './node-fs.ts';

function getKeyBox(): string {
  const base = process.env.LOCALAPPDATA || os.homedir();
  return path.join(base, 'iPadGallery');
}

export function clientKey(dir: string = getKeyBox()): string {
  const file = path.join(dir, 'client.key');
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  if (!fs.existsSync(file)) {
    const k = utils.generateKeyPairSync('ed25519');
    fs.writeFileSync(file, k.private, { mode: 0o600, flag: 'wx' });
  }
  const parsed = utils.parseKey(fs.readFileSync(file));
  if (parsed instanceof Error || parsed.type !== 'ssh-ed25519' || !parsed.isPrivateKey()) {
    throw new Error('客户端密钥不可用');
  }
  const text = `${parsed.type} ${parsed.getPublicSSH().toString('base64')} iPadGallery\n`;
  fs.writeFileSync(file + '.pub', text);
  return file + '.pub';
}

export function device(host: string, port: number, text: string, lan: LanInterface): SyncTarget {
  if (!net.isIPv4(host) || host === lan.address || !isSameLanSubnet(host, lan)) {
    throw new Error('请输入同一局域网中的 iPad IPv4 地址');
  }
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error('端口无效');
  }
  if (!isValidHostKeyLine(text)) {
    throw new Error('需要 iPad 的 Ed25519 主机公钥文件 .pub');
  }
  const k = utils.parseKey(text.trim());
  if (k instanceof Error || k.isPrivateKey() || k.type !== 'ssh-ed25519') {
    throw new Error('无效的主机公钥');
  }
  return {
    host,
    port,
    pc: lan.address,
    hostKey: k.getPublicSSH().toString('base64')
  };
}

export async function runPairCli(argv: string[] = process.argv.slice(2)): Promise<void> {
  const [op, host, keypath, port = '2222'] = argv;
  if (op === 'init') {
    console.log('本机公钥文件：' + clientKey());
    return;
  }
  if (op !== 'verify' || !host || !keypath) {
    throw new Error('请先运行 npm run pair -- init，再运行 npm run pair -- verify <iPad-IP> <iPad主机公钥.pub> [端口]');
  }
  const pem = path.join(getKeyBox(), 'client.key');
  if (!fs.existsSync(pem)) {
    throw new Error('请先运行 npm run pair -- init');
  }
  const target = device(host, Number(port), fs.readFileSync(keypath, 'utf8'), wifi());
  const { connect, remoteAPI } = await import('./node-transfer.ts');
  const link = await connect(target, fs.readFileSync(pem));
  try {
    const root = await remoteAPI(link.sftp).stat('/Pictures');
    if (!root.isDirectory()) throw new Error('/Pictures 不可用');
    fs.writeFileSync(path.join(state, 'device.json'), JSON.stringify(target, null, 2));
    const fp = crypto
      .createHash('sha256')
      .update(Buffer.from(target.hostKey, 'base64'))
      .digest('base64')
      .replace(/=+$/, '');
    console.log(`SFTP 已验证。主机指纹 SHA256:${fp}`);
  } finally {
    link.close();
  }
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  runPairCli().catch(e => {
    console.error(e.message);
    process.exitCode = 1;
  });
}
