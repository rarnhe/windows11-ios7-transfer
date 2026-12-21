import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import os from 'node:os';
import { fileURLToPath } from 'node:url';
import sharp from 'sharp';
import type { AlbumConfig, CatalogPort, LanInterface, SharedItem, WriteChunkResult } from '../port/file-port.ts';
import {
  classifyMediaKind,
  getBaseName,
  getExtension,
  guessMimeType,
  isImageExtension,
  isPhotoAssetName,
  nextCollisionFreeName,
  sanitizeRelPath,
  sanitizeUploadFileName
} from '../shared/media.ts';
import {
  isPrivateLanIpv4,
  isUsableLanIpv4,
  isVirtualAdapterName,
  isWirelessAdapterName
} from '../shared/pairing.ts';

const currentDir = path.dirname(fileURLToPath(import.meta.url));

function resolveProjectRoot(): string {
  const candidates = [
    path.resolve(currentDir, '..'),
    path.resolve(currentDir, '..', '..'),
    process.cwd()
  ];
  for (const dir of candidates) {
    if (fs.existsSync(path.join(dir, 'package.json'))) {
      return dir;
    }
  }
  return process.cwd();
}

const projectRoot = resolveProjectRoot();
const configPath = process.env.GALLERY_CONFIG || path.join(projectRoot, 'config.json');

export const config: AlbumConfig = fs.existsSync(configPath)
  ? JSON.parse(fs.readFileSync(configPath, 'utf8'))
  : { source: process.cwd(), port: 8787, title: 'Album' };

export const state: string = process.env.GALLERY_STATE || path.join(projectRoot, 'state');
fs.mkdirSync(state, { recursive: true });

export function getAssetPath(fileName: string): string {
  return path.join(projectRoot, 'assets', fileName);
}

export function selectLanInterface(
  ifaces: NodeJS.Dict<os.NetworkInterfaceInfo[]>,
  preferredAdapter?: string
): LanInterface | null {
  const pref = preferredAdapter ? preferredAdapter.trim().toLowerCase() : '';
  let bestScore = -1;
  let best: LanInterface | null = null;

  for (const [name, entries] of Object.entries(ifaces)) {
    if (!entries) continue;
    const isVirtual = isVirtualAdapterName(name);
    const isWireless = isWirelessAdapterName(name);
    const lowerName = name.toLowerCase();
    const matchesPref = Boolean(pref && (lowerName === pref || lowerName.endsWith(' ' + pref)));

    for (const n of entries) {
      if (n.family !== 'IPv4' || n.internal || !isUsableLanIpv4(n.address)) continue;
      let score = 0;
      if (!isVirtual) score += 100;
      if (matchesPref) score += isVirtual ? 5 : 40;
      if (isWireless) score += 20;
      if (isPrivateLanIpv4(n.address)) score += 10;
      if (n.address.startsWith('192.168.')) score += 2;

      if (score > bestScore) {
        bestScore = score;
        best = { address: n.address, netmask: n.netmask };
      }
    }
  }
  return best;
}

export function listPhysicalLanInterfaces(): LanInterface[] {
  const out: LanInterface[] = [];
  for (const [name, entries] of Object.entries(os.networkInterfaces())) {
    if (!entries || isVirtualAdapterName(name)) continue;
    for (const n of entries) {
      if (n.family === 'IPv4' && !n.internal && isUsableLanIpv4(n.address)) {
        out.push({ address: n.address, netmask: n.netmask });
      }
    }
  }
  return out;
}

export function wifi(): LanInterface {
  if (process.env.TRANSFER_LOOPBACK === '1') return { address: '127.0.0.1', netmask: '255.0.0.0' };
  const selected = selectLanInterface(os.networkInterfaces(), config.adapter);
  if (selected) return selected;
  throw new Error('未连接到局域网，请检查 Wi-Fi / 以太网或 config.json 的 adapter');
}

export interface ListOptions {
  photosOnly?: boolean;
}

export function list(root: string = config.source, options?: ListOptions): SharedItem[] {
  const resolvedRoot = fs.realpathSync(root);
  const items: SharedItem[] = [];
  const photosOnly = options?.photosOnly ?? false;

  function visit(dir: string): void {
    for (const f of fs.readdirSync(dir, { withFileTypes: true })) {
      if (f.name.startsWith('.') || f.isSymbolicLink()) continue;
      const full = path.join(dir, f.name);
      const realFull = fs.realpathSync(full);
      const rel = path.relative(resolvedRoot, realFull);
      if (rel.startsWith('..') || path.isAbsolute(rel)) continue;
      if (f.isDirectory()) {
        visit(full);
        continue;
      }
      if (!f.isFile()) continue;
      if (photosOnly && !isPhotoAssetName(f.name)) continue;

      const { size, mtimeMs } = fs.statSync(full);
      const name = rel.split(path.sep).join('/');
      const id = crypto
        .createHash('sha256')
        .update(JSON.stringify([name, size, mtimeMs]))
        .digest('hex')
        .slice(0, 24);
      const ext = getExtension(f.name);
      items.push({
        id,
        full: realFull,
        name,
        fileName: getBaseName(name),
        folder: path.posix.dirname(name),
        size,
        mtimeMs,
        mime: guessMimeType(f.name),
        kind: classifyMediaKind(f.name),
        isImage: isImageExtension(ext)
      });
    }
  }

  visit(resolvedRoot);
  return items.sort((a, b) => a.name.localeCompare(b.name, 'zh-CN', { numeric: true }));
}

export function listFolders(root: string = config.source): string[] {
  const resolvedRoot = fs.realpathSync(root);
  const folders: string[] = [];

  function visit(dir: string): void {
    for (const f of fs.readdirSync(dir, { withFileTypes: true })) {
      if (f.name.startsWith('.') || f.isSymbolicLink() || !f.isDirectory()) continue;
      const full = path.join(dir, f.name);
      const realFull = fs.realpathSync(full);
      const rel = path.relative(resolvedRoot, realFull);
      if (rel.startsWith('..') || path.isAbsolute(rel)) continue;
      folders.push(rel.split(path.sep).join('/'));
      visit(full);
    }
  }

  visit(resolvedRoot);
  return folders.sort((a, b) => a.localeCompare(b, 'zh-CN', { numeric: true }));
}

export function resolveSafeSubdir(root: string, relFolder: string): { resolvedRoot: string; cleanFolder: string; targetDir: string } {
  const resolvedRoot = fs.realpathSync(root);
  const cleanFolder = sanitizeRelPath(relFolder);
  let targetDir = resolvedRoot;
  for (const part of cleanFolder.split('/')) {
    targetDir = path.join(targetDir, part);
    if (fs.lstatSync(targetDir, {throwIfNoEntry: false})?.isSymbolicLink()) throw new Error('Invalid folder link');
  }
  const relCheck = path.relative(resolvedRoot, targetDir);
  if (relCheck.startsWith('..') || path.isAbsolute(relCheck)) {
    throw new Error('Invalid folder path');
  }
  return { resolvedRoot, cleanFolder, targetDir };
}

export function uploadTarget(rootDir: string, relFolder: string, fileName: string, append: boolean) {
  const { cleanFolder, targetDir } = resolveSafeSubdir(rootDir, relFolder);
  fs.mkdirSync(targetDir, { recursive: true });
  const safeName = sanitizeUploadFileName(fileName);
  const finalName = append
    ? safeName
    : nextCollisionFreeName(safeName, candidate => fs.existsSync(path.join(targetDir, candidate)));
  const destFull = path.join(targetDir, finalName);
  if (fs.lstatSync(destFull, {throwIfNoEntry: false})?.isSymbolicLink()) throw new Error('Invalid file link');
  return {cleanFolder, finalName, destFull};
}

const active = new Map<string, Promise<string>>();
sharp.cache({ memory: 48, files: 0, items: 30 });
sharp.concurrency(2);
let tail: Promise<unknown> = Promise.resolve();

export function image(item: SharedItem, kind: 'thumb' | 'view'): Promise<string> {
  const cachePrefix = kind === 'thumb' ? 'thumb-fit' : kind;
  const dest = path.join(state, `${cachePrefix}-${item.id}.jpg`);
  if (fs.existsSync(dest)) return Promise.resolve(dest);
  const inFlight = active.get(dest);
  if (inFlight) return inFlight;

  const work = tail
    .then(async () => {
      const tiny = kind === 'thumb';
      await sharp(item.full)
        .autoOrient()
        .resize(tiny ? 440 : 2048, tiny ? 440 : 2048, {
          fit: 'inside',
          withoutEnlargement: true
        })
        .flatten({ background: '#fff' })
        .jpeg({ quality: tiny ? 80 : 90, mozjpeg: false })
        .toFile(dest + '.tmp');
      fs.renameSync(dest + '.tmp', dest);
      return dest;
    })
    .finally(() => active.delete(dest));

  tail = work.catch(() => {});
  active.set(dest, work);
  return work;
}

export function createNodeCatalog(rootDir: string = config.source, albumTitle: string = config.title): CatalogPort {
  return {
    list: (root?: string) => list(root || rootDir),
    listFolders: (root?: string) => listFolders(root || rootDir),
    title: () => albumTitle,
    rootDir: () => rootDir,
    hasArchive: () => true,
    canWrite: () => true,
    resolveImage: (item: SharedItem, kind: 'thumb' | 'view') => image(item, kind),
    writeFileChunk: (relFolder: string, fileName: string, bodyBase64: string, append: boolean): WriteChunkResult => {
      const {cleanFolder, finalName, destFull} = uploadTarget(rootDir, relFolder, fileName, append);
      const bytes = Buffer.from(bodyBase64 || '', 'base64');
      fs.writeFileSync(destFull, bytes, { flag: append ? 'a' : 'w' });
      return {
        fileName: finalName,
        relPath: cleanFolder ? `${cleanFolder}/${finalName}` : finalName
      };
    },
    createFolder: (relFolder: string): string => {
      const { cleanFolder, targetDir } = resolveSafeSubdir(rootDir, relFolder);
      if (!cleanFolder) throw new Error('Invalid folder name');
      fs.mkdirSync(targetDir, { recursive: true });
      return cleanFolder;
    },
    deleteItem: (item: SharedItem): boolean => {
      const resolvedRoot = fs.realpathSync(rootDir);
      const realTarget = fs.realpathSync(item.full);
      const rel = path.relative(resolvedRoot, realTarget);
      if (!rel || rel.startsWith('..') || path.isAbsolute(rel)) return false;
      fs.unlinkSync(realTarget);
      for (const kind of ['thumb', 'view']) {
        const cached = path.join(state, `${kind}-${item.id}.jpg`);
        if (fs.existsSync(cached)) fs.rmSync(cached, { force: true });
      }
      return true;
    }
  };
}

export async function prepareAllPreviews(): Promise<void> {
  const items = list();
  for (const kind of ['thumb', 'view'] as const) {
    for (const p of items) {
      if (p.isImage) await image(p, kind);
    }
  }
  console.log('Prepared', items.length, 'files', wifi().address);
}
