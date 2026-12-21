import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import os from 'node:os';
import sharp from 'sharp';
import type { AlbumConfig, CatalogPort, LanInterface, SharedItem } from '../port/catalog';
import {
  classifyMediaKind,
  getBaseName,
  getExtension,
  guessMimeType,
  isImageExtension,
  isPhotoAssetName
} from '../shared/media';
import { isPrivateLanIpv4 } from '../shared/pairing';

function resolveProjectRoot(): string {
  const candidates = [
    path.resolve(__dirname, '..'),
    path.resolve(__dirname, '..', '..'),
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

export function wifi(): LanInterface {
  const ifaces = os.networkInterfaces();
  const listIf = config.adapter ? ifaces[config.adapter] : undefined;
  const device = listIf?.find(
    n => n.family === 'IPv4' && !n.internal && isPrivateLanIpv4(n.address)
  );
  if (!device) {
    throw new Error('未连接到指定的局域网，请检查 config.json 的 adapter');
  }
  return { address: device.address, netmask: device.netmask };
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

const active = new Map<string, Promise<string>>();
sharp.cache({ memory: 48, files: 0, items: 30 });
sharp.concurrency(2);
let tail: Promise<unknown> = Promise.resolve();

export function image(item: SharedItem, kind: 'thumb' | 'view'): Promise<string> {
  const dest = path.join(state, `${kind}-${item.id}.jpg`);
  if (fs.existsSync(dest)) return Promise.resolve(dest);
  const inFlight = active.get(dest);
  if (inFlight) return inFlight;

  const work = tail
    .then(async () => {
      const tiny = kind === 'thumb';
      await sharp(item.full)
        .autoOrient()
        .resize(tiny ? 440 : 2048, tiny ? 330 : 2048, {
          fit: tiny ? 'cover' : 'inside',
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
    title: () => albumTitle,
    rootDir: () => rootDir,
    hasArchive: () => true,
    resolveImage: (item: SharedItem, kind: 'thumb' | 'view') => image(item, kind)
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
