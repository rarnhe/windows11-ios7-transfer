import type { CatalogPort, SharedItem, WriteChunkResult } from '../port/catalog.ts';
import type {
  BrowserLaunchPort,
  LogPort,
  ShareRequest,
  ShareResponse,
  ShareRouteHandler,
  ShareServerPort,
  TimerPort
} from '../port/sharing.ts';
import {
  classifyMediaKind,
  compareSharedNames,
  computeItemId,
  getBaseName,
  getExtension,
  getPosixDirName,
  guessMimeType,
  isImageExtension,
  nextCollisionFreeName,
  sanitizeRelPath,
  sanitizeUploadFileName,
  startsWithStr
} from '../shared/media.ts';

export interface NativeIos7FileEntry {
  name: string;
  path: string;
  isDirectory: boolean;
  size: number;
  mtimeMs: number;
}

export interface NativeIos7StatResult {
  exists: boolean;
  isDirectory: boolean;
  isFile: boolean;
  size: number;
  mtimeMs: number;
}

declare function __ios7Log(msg: string): void;
declare function __ios7GetLanIp(): string;
declare function __ios7IsUserToggle(): boolean;
declare function __ios7OpenUrl(url: string): boolean;
declare function __ios7SetTimeout(fn: () => void, ms: number): number;
declare function __ios7ClearTimeout(id: number): void;
declare function __ios7ListFiles(dirPath: string): NativeIos7FileEntry[];
declare function __ios7StatFile(path: string): NativeIos7StatResult;
declare function __ios7WriteFileBase64(path: string, b64: string, append: boolean): boolean;
declare function __ios7Mkdirp(path: string): boolean;
declare function __ios7DeleteFile(path: string): boolean;
declare function __ios7HttpStart(port: number, jsHandler: (req: ShareRequest) => ShareResponse): number;
declare function __ios7HttpStop(): void;

declare function galleryAddress(): string;
declare function galleryOpen(url: string): void;
declare function galleryReport(message: string): void;

function normalizeRoot(dirPath: string): string {
  var s = String(dirPath || '/var/mobile/Media/DCIM');
  while (s.length > 1 && s.charAt(s.length - 1) === '/') {
    s = s.slice(0, s.length - 1);
  }
  return s;
}

function joinPosixUnderRoot(cleanRoot: string, relPath: string): string {
  var safeRel = sanitizeRelPath(relPath);
  if (!safeRel) return cleanRoot;
  return cleanRoot === '/' ? '/' + safeRel : cleanRoot + '/' + safeRel;
}

export function createIos7Log(): LogPort {
  function write(prefix: string, msg: string): void {
    var line = prefix + msg;
    if (typeof __ios7Log === 'function') {
      __ios7Log(line);
    } else if (typeof console !== 'undefined' && console && typeof console.log === 'function') {
      console.log(line);
    }
  }
  return {
    info: function (msg: string) {
      write('[info] ', msg);
    },
    error: function (msg: string) {
      write('[error] ', msg);
    }
  };
}

export function createIos7Timers(): TimerPort & { clearAll(): void } {
  var activeIds: number[] = [];
  return {
    setTimeout: function (fn: () => void, ms: number): number {
      if (typeof __ios7SetTimeout === 'function') {
        var id = __ios7SetTimeout(fn, ms);
        activeIds.push(id);
        return id;
      }
      return 0;
    },
    clearTimeout: function (id: number): void {
      if (typeof __ios7ClearTimeout === 'function') {
        __ios7ClearTimeout(id);
      }
    },
    clearAll: function (): void {
      if (typeof __ios7ClearTimeout === 'function') {
        for (var i = 0; i < activeIds.length; i++) {
          __ios7ClearTimeout(activeIds[i]);
        }
      }
      activeIds = [];
    }
  };
}

export function createIos7Catalog(rootDir: string, shareTitle?: string): CatalogPort {
  var cleanRoot = normalizeRoot(rootDir);
  var title = shareTitle || getBaseName(cleanRoot) || 'iPad Photos';

  function scan(targetRoot?: string): SharedItem[] {
    var base = normalizeRoot(targetRoot || cleanRoot);
    var items: SharedItem[] = [];
    if (typeof __ios7ListFiles !== 'function') {
      return items;
    }

    function walk(dir: string): void {
      var entries = __ios7ListFiles(dir);
      if (!entries || !entries.length) return;
      for (var i = 0; i < entries.length; i++) {
        var entry = entries[i];
        if (!entry || !entry.name || entry.name.charAt(0) === '.') continue;
        var full = entry.path || (dir === '/' ? '/' + entry.name : dir + '/' + entry.name);
        if (entry.isDirectory) {
          walk(full);
          continue;
        }
        var rel = startsWithStr(full, base + '/') ? full.slice(base.length + 1) : entry.name;
        var ext = getExtension(entry.name);
        var size = Number(entry.size) || 0;
        var mtimeMs = Number(entry.mtimeMs) || 0;
        items.push({
          id: computeItemId(rel, size, mtimeMs),
          full: full,
          name: rel,
          fileName: getBaseName(rel),
          folder: getPosixDirName(rel),
          size: size,
          mtimeMs: mtimeMs,
          mime: guessMimeType(entry.name),
          kind: classifyMediaKind(entry.name),
          isImage: isImageExtension(ext)
        });
      }
    }

    if (typeof __ios7StatFile === 'function') {
      var st = __ios7StatFile(base);
      if (!st || !st.exists || !st.isDirectory) {
        return items;
      }
    }

    walk(base);
    items.sort(function (a, b) {
      return compareSharedNames(a.name, b.name);
    });
    return items;
  }

  function scanFolders(targetRoot?: string): string[] {
    var base = normalizeRoot(targetRoot || cleanRoot);
    var folders: string[] = [];
    if (typeof __ios7ListFiles !== 'function') {
      return folders;
    }
    function walkDirs(dir: string): void {
      var entries = __ios7ListFiles(dir);
      if (!entries || !entries.length) return;
      for (var i = 0; i < entries.length; i++) {
        var entry = entries[i];
        if (!entry || !entry.name || entry.name.charAt(0) === '.' || !entry.isDirectory) continue;
        var full = entry.path || (dir === '/' ? '/' + entry.name : dir + '/' + entry.name);
        var rel = startsWithStr(full, base + '/') ? full.slice(base.length + 1) : entry.name;
        folders.push(rel);
        walkDirs(full);
      }
    }
    if (typeof __ios7StatFile === 'function') {
      var st = __ios7StatFile(base);
      if (!st || !st.exists || !st.isDirectory) return folders;
    }
    walkDirs(base);
    folders.sort(compareSharedNames);
    return folders;
  }

  function writeChunk(relFolder: string, fileName: string, bodyBase64: string, append: boolean): WriteChunkResult {
    if (typeof __ios7WriteFileBase64 !== 'function') {
      throw new Error('__ios7WriteFileBase64 unavailable');
    }
    var cleanFolder = sanitizeRelPath(relFolder);
    var targetDir = joinPosixUnderRoot(cleanRoot, cleanFolder);
    if (typeof __ios7Mkdirp === 'function') {
      __ios7Mkdirp(targetDir);
    }
    var safeName = sanitizeUploadFileName(fileName);
    var finalName = safeName;
    if (!append && typeof __ios7StatFile === 'function') {
      finalName = nextCollisionFreeName(safeName, function (candidate: string) {
        var candidatePath = targetDir === '/' ? '/' + candidate : targetDir + '/' + candidate;
        var st = __ios7StatFile(candidatePath);
        return Boolean(st && st.exists);
      });
    }
    var destFull = targetDir === '/' ? '/' + finalName : targetDir + '/' + finalName;
    var ok = __ios7WriteFileBase64(destFull, bodyBase64 || '', append);
    if (!ok) {
      throw new Error('Failed to write file: ' + destFull);
    }
    var relPath = cleanFolder ? cleanFolder + '/' + finalName : finalName;
    return { fileName: finalName, relPath: relPath };
  }

  function mkdirRel(relFolder: string): string {
    var cleanFolder = sanitizeRelPath(relFolder);
    if (!cleanFolder) throw new Error('Invalid folder name');
    var targetDir = joinPosixUnderRoot(cleanRoot, cleanFolder);
    if (typeof __ios7Mkdirp === 'function') {
      if (!__ios7Mkdirp(targetDir)) {
        throw new Error('Failed to create folder: ' + cleanFolder);
      }
    }
    return cleanFolder;
  }

  function removeItem(item: SharedItem): boolean {
    if (typeof __ios7DeleteFile !== 'function') return false;
    if (!startsWithStr(item.full, cleanRoot === '/' ? '/' : cleanRoot + '/')) {
      return false;
    }
    return Boolean(__ios7DeleteFile(item.full));
  }

  return {
    list: scan,
    listFolders: scanFolders,
    title: function () {
      return title;
    },
    rootDir: function () {
      return cleanRoot;
    },
    hasArchive: function () {
      return false;
    },
    canWrite: function () {
      return typeof __ios7WriteFileBase64 === 'function';
    },
    writeFileChunk: writeChunk,
    createFolder: mkdirRel,
    deleteItem: removeItem
  };
}

export function createIos7Server(log: LogPort): ShareServerPort {
  return {
    start: function (port: number, handler: ShareRouteHandler): number {
      if (typeof __ios7HttpStart !== 'function') {
        log.error('__ios7HttpStart is unavailable');
        return 0;
      }
      return __ios7HttpStart(port, function (req: ShareRequest): ShareResponse {
        var res = handler(req);
        if (res && typeof (res as Promise<ShareResponse>).then === 'function') {
          return {
            status: 500,
            headers: { 'Content-Type': 'text/plain; charset=utf-8' },
            bodyText: 'Async handler unsupported in synchronous JSC bridge'
          };
        }
        return res as ShareResponse;
      });
    },
    stop: function (): void {
      if (typeof __ios7HttpStop === 'function') {
        __ios7HttpStop();
      }
    },
    lanIp: function (): string {
      if (typeof __ios7GetLanIp === 'function') {
        return __ios7GetLanIp() || '127.0.0.1';
      }
      return '127.0.0.1';
    }
  };
}

export function createIos7Browser(log: LogPort): BrowserLaunchPort {
  return {
    address: function (): string {
      if (typeof galleryAddress === 'function') return galleryAddress();
      return '';
    },
    open: function (url: string): void {
      if (typeof __ios7OpenUrl === 'function') {
        __ios7OpenUrl(url);
      } else if (typeof galleryOpen === 'function') {
        galleryOpen(url);
      } else {
        log.info('Open URL: ' + url);
      }
    },
    report: function (message: string): void {
      if (typeof galleryReport === 'function') {
        galleryReport(message);
      } else {
        log.error(message);
      }
    }
  };
}

export function isUserToggleLaunch(): boolean {
  if (typeof __ios7IsUserToggle === 'function') {
    return Boolean(__ios7IsUserToggle());
  }
  return false;
}
