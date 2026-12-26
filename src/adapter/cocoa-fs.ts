import type { CatalogPort, DeleteSyncedAlbumResult, SharedItem, SyncedAlbumDTO, WriteChunkResult } from '../port/file-port.ts';
import {
  classifyMediaKind,
  computeItemId,
  describeFile,
  compareSharedNames,
  getBaseName,
  getExtension,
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

export interface NativeIos7MediaResult {
  ok: boolean;
  target?: string;
  album?: string;
  assetUrl?: string;
  queued?: boolean;
  error?: string;
}

declare function __ios7ListFiles(dirPath: string): NativeIos7FileEntry[];
declare function __ios7StatFile(path: string): NativeIos7StatResult;
declare function __ios7WriteFileBase64(path: string, b64: string, append: boolean): boolean;
declare function __ios7MoveFile(srcPath: string, destPath: string, append: boolean): boolean;
declare function __ios7Mkdirp(path: string): boolean;
declare function __ios7DeleteFile(path: string): boolean;
declare function __ios7GetBaseDir(): string;
declare function __ios7SaveToPhotos(filePath: string, albumName: string, isVideo: boolean): NativeIos7MediaResult;
declare function __ios7SaveToVideos(filePath: string, fileName: string, albumName: string): NativeIos7MediaResult;
declare function __ios7EnqueueMediaImport(
  stagedPath: string,
  fileName: string,
  albumName: string,
  routeKind: string
): NativeIos7MediaResult;
declare function __ios7CreatePhotoAlbum(albumName: string): NativeIos7MediaResult;
declare function __ios7ListSyncedAlbums(): SyncedAlbumDTO[];
declare function __ios7DeleteSyncedAlbum(albumId: string, albumName: string): DeleteSyncedAlbumResult;
declare function __ios7NotifyUploadComplete(
  title: string,
  message: string,
  album?: string,
  target?: string,
  video?: string
): boolean;
declare function __ios7GetThumbnail(filePath: string, maxPixelSize: number): string;

var stagedSeq = 0;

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

function getInboxDir(): string {
  var base = '/var/mobile/Library/Transfer';
  if (typeof __ios7GetBaseDir === 'function') {
    var custom = __ios7GetBaseDir();
    if (custom) base = String(custom);
  }
  return normalizeRoot(base) + '/inbox';
}

function makeStagedFileName(cleanFolder: string, safeName: string): string {
  var folderHash = computeItemId(cleanFolder || '.', 0, 0).slice(0, 8);
  var ext = getExtension(safeName);
  var stem = ext ? safeName.slice(0, safeName.length - ext.length) : safeName;
  var cleanStem = stem.replace(/[^A-Za-z0-9._-]/g, '_');
  if (!cleanStem) cleanStem = 'media';
  if (cleanStem.length > 48) cleanStem = cleanStem.slice(0, 48);
  var nameHash = computeItemId(cleanFolder + '/' + safeName, safeName.length, 0).slice(0, 8);
  return folderHash + '-' + nameHash + '-' + cleanStem + ext;
}

function makeUniqueStagedFileName(cleanFolder: string, safeName: string): string {
  stagedSeq += 1;
  var base = makeStagedFileName(cleanFolder, safeName);
  var ext = getExtension(base);
  var stem = ext ? base.slice(0, base.length - ext.length) : base;
  return stem + '-q' + String(new Date().getTime()) + '-' + String(stagedSeq) + ext;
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
        var size = Number(entry.size) || 0;
        var mtimeMs = Number(entry.mtimeMs) || 0;
        items.push(describeFile(full, rel, size, mtimeMs));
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

  function writeChunk(
    relFolder: string,
    fileName: string,
    bodyBase64: string,
    append: boolean,
    isFinal?: boolean
  ): WriteChunkResult {
    if (typeof __ios7WriteFileBase64 !== 'function') {
      throw new Error('__ios7WriteFileBase64 unavailable');
    }
    var cleanFolder = sanitizeRelPath(relFolder);
    var safeName = sanitizeUploadFileName(fileName);
    var relPath = cleanFolder ? cleanFolder + '/' + safeName : safeName;
    var finalFlag = isFinal === undefined ? true : Boolean(isFinal);
    var kind = classifyMediaKind(safeName);
    var hasPhotos = typeof __ios7SaveToPhotos === 'function';
    var hasVideos = typeof __ios7SaveToVideos === 'function';

    var route: 'photos-image' | 'photos-video' | 'videos' | 'file' = 'file';
    if (kind === 'image' && hasPhotos) {
      route = 'photos-image';
    } else if (kind === 'video') {
      if (!cleanFolder && hasVideos) {
        route = 'videos';
      } else if (cleanFolder && hasPhotos) {
        route = 'photos-video';
      } else if (hasVideos) {
        route = 'videos';
      }
    }

    if (route !== 'file') {
      var inboxDir = getInboxDir();
      if (typeof __ios7Mkdirp === 'function') {
        __ios7Mkdirp(inboxDir);
      }
      var stagedPath = inboxDir + '/' + makeStagedFileName(cleanFolder, safeName);
      var stagedOk = __ios7WriteFileBase64(stagedPath, bodyBase64 || '', append);
      if (!stagedOk) {
        throw new Error('Failed to stage media file: ' + stagedPath);
      }
      if (!finalFlag) {
        return { fileName: safeName, relPath: relPath };
      }

      var mediaRes: NativeIos7MediaResult | null = null;
      var effectiveTarget: 'photos' | 'videos' = 'photos';
      try {
        if (route === 'photos-image') {
          effectiveTarget = 'photos';
          mediaRes = __ios7SaveToPhotos(stagedPath, cleanFolder, false);
        } else if (route === 'videos') {
          effectiveTarget = 'videos';
          mediaRes = __ios7SaveToVideos(stagedPath, safeName, cleanFolder);
        } else {
          effectiveTarget = 'photos';
          mediaRes = __ios7SaveToPhotos(stagedPath, cleanFolder, true);
        }
      } finally {
        if (typeof __ios7DeleteFile === 'function') {
          try {
            __ios7DeleteFile(stagedPath);
          } catch (_e) {
            // File may already have been moved into video_queue by native bridge
          }
        }
      }

      if (!mediaRes || !mediaRes.ok) {
        var errMsg = mediaRes && mediaRes.error ? String(mediaRes.error) : 'Media library import failed';
        throw new Error(errMsg);
      }

      if (mediaRes.target === 'videos') {
        effectiveTarget = 'videos';
      } else if (mediaRes.target === 'photos') {
        effectiveTarget = 'photos';
      }

      var out: WriteChunkResult = {
        fileName: safeName,
        relPath: relPath,
        target: effectiveTarget
      };
      if (cleanFolder) {
        out.album = cleanFolder;
      }
      return out;
    }

    var targetDir = joinPosixUnderRoot(cleanRoot, cleanFolder);
    if (typeof __ios7Mkdirp === 'function') {
      __ios7Mkdirp(targetDir);
    }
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
    var finalRelPath = cleanFolder ? cleanFolder + '/' + finalName : finalName;
    return { fileName: finalName, relPath: finalRelPath, target: 'file' };
  }

  function commitUpload(
    relFolder: string,
    fileName: string,
    tempFilePath: string,
    append: boolean,
    isFinal?: boolean
  ): WriteChunkResult & { appendTargetPath?: string } {
    if (typeof __ios7MoveFile !== 'function') {
      throw new Error('__ios7MoveFile unavailable');
    }
    var cleanFolder = sanitizeRelPath(relFolder);
    var safeName = sanitizeUploadFileName(fileName);
    var relPath = cleanFolder ? cleanFolder + '/' + safeName : safeName;
    var finalFlag = isFinal === undefined ? true : Boolean(isFinal);
    var kind = classifyMediaKind(safeName);
    var hasPhotos = typeof __ios7SaveToPhotos === 'function';
    var hasVideos = typeof __ios7SaveToVideos === 'function';
    var hasEnqueue = typeof __ios7EnqueueMediaImport === 'function';

    var route: 'photos-image' | 'photos-video' | 'videos' | 'file' = 'file';
    if (kind === 'image' && (hasPhotos || hasEnqueue)) {
      route = 'photos-image';
    } else if (kind === 'video') {
      if (!cleanFolder && (hasVideos || hasEnqueue)) {
        route = 'videos';
      } else if (cleanFolder && (hasPhotos || hasEnqueue)) {
        route = 'photos-video';
      } else if (hasVideos || hasEnqueue) {
        route = 'videos';
      }
    }

    if (route !== 'file') {
      var inboxDir = getInboxDir();
      if (typeof __ios7Mkdirp === 'function') {
        __ios7Mkdirp(inboxDir);
      }
      var uniqueStagedPath = inboxDir + '/' + makeUniqueStagedFileName(cleanFolder, safeName);
      if (!append && finalFlag) {
        if (!__ios7MoveFile(tempFilePath, uniqueStagedPath, false)) {
          throw new Error('Failed to stage media file: ' + uniqueStagedPath);
        }
      } else {
        var stagedPath = inboxDir + '/' + makeStagedFileName(cleanFolder, safeName);
        if (!__ios7MoveFile(tempFilePath, stagedPath, append)) {
          throw new Error('Failed to append staged media file: ' + stagedPath);
        }
        if (!finalFlag) {
          return { fileName: safeName, relPath: relPath };
        }
        if (!__ios7MoveFile(stagedPath, uniqueStagedPath, false)) {
          throw new Error('Failed to finalize staged media file: ' + uniqueStagedPath);
        }
      }

      var effectiveTarget: 'photos' | 'videos' = route === 'videos' ? 'videos' : 'photos';
      if (hasEnqueue) {
        var enqRes = __ios7EnqueueMediaImport(uniqueStagedPath, safeName, cleanFolder, route);
        if (!enqRes || !enqRes.ok) {
          if (typeof __ios7DeleteFile === 'function') {
            try { __ios7DeleteFile(uniqueStagedPath); } catch (_de) {}
          }
          var enqErr = enqRes && enqRes.error ? String(enqRes.error) : 'Failed to enqueue media import';
          throw new Error(enqErr);
        }
        if (enqRes.target === 'videos') effectiveTarget = 'videos';
        else if (enqRes.target === 'photos') effectiveTarget = 'photos';
        var enqOut: WriteChunkResult = {
          fileName: safeName,
          relPath: relPath,
          target: effectiveTarget,
          queued: Boolean(enqRes.queued)
        };
        if (cleanFolder) enqOut.album = cleanFolder;
        return enqOut;
      }

      var mediaRes: NativeIos7MediaResult | null = null;
      try {
        if (route === 'photos-image') {
          effectiveTarget = 'photos';
          mediaRes = __ios7SaveToPhotos(uniqueStagedPath, cleanFolder, false);
        } else if (route === 'videos') {
          effectiveTarget = 'videos';
          mediaRes = __ios7SaveToVideos(uniqueStagedPath, safeName, cleanFolder);
        } else {
          effectiveTarget = 'photos';
          mediaRes = __ios7SaveToPhotos(uniqueStagedPath, cleanFolder, true);
        }
      } finally {
        if (typeof __ios7DeleteFile === 'function') {
          try { __ios7DeleteFile(uniqueStagedPath); } catch (_e2) {}
        }
      }
      if (!mediaRes || !mediaRes.ok) {
        var mErr = mediaRes && mediaRes.error ? String(mediaRes.error) : 'Media library import failed';
        throw new Error(mErr);
      }
      if (mediaRes.target === 'videos') effectiveTarget = 'videos';
      else if (mediaRes.target === 'photos') effectiveTarget = 'photos';
      var syncOut: WriteChunkResult = {
        fileName: safeName,
        relPath: relPath,
        target: effectiveTarget
      };
      if (cleanFolder) syncOut.album = cleanFolder;
      return syncOut;
    }

    var targetDir = joinPosixUnderRoot(cleanRoot, cleanFolder);
    if (typeof __ios7Mkdirp === 'function') {
      __ios7Mkdirp(targetDir);
    }
    var finalName = safeName;
    if (!append && typeof __ios7StatFile === 'function') {
      finalName = nextCollisionFreeName(safeName, function (candidate: string) {
        var candidatePath = targetDir === '/' ? '/' + candidate : targetDir + '/' + candidate;
        var st = __ios7StatFile(candidatePath);
        return Boolean(st && st.exists);
      });
    }
    var destFull = targetDir === '/' ? '/' + finalName : targetDir + '/' + finalName;
    if (!__ios7MoveFile(tempFilePath, destFull, append)) {
      throw new Error('Failed to commit uploaded file: ' + destFull);
    }
    var finalRelPath = cleanFolder ? cleanFolder + '/' + finalName : finalName;
    return { fileName: finalName, relPath: finalRelPath, target: 'file' };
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
    if (typeof __ios7CreatePhotoAlbum === 'function') {
      try {
        __ios7CreatePhotoAlbum(cleanFolder);
      } catch (_e) {
        // Best-effort Photos album creation so folder creation in UI still succeeds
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

  function notifyComplete(
    titleText: string,
    message: string,
    album?: string,
    target?: string,
    video?: string
  ): boolean {
    if (typeof __ios7NotifyUploadComplete !== 'function') return false;
    var safeTarget = String(target || '');
    var defaultTitle = safeTarget === 'videos' ? '视频' : '照片';
    return Boolean(
      __ios7NotifyUploadComplete(
        String(titleText || defaultTitle),
        String(message || ''),
        String(album || ''),
        safeTarget,
        String(video || '')
      )
    );
  }

  function listSyncedAlbums(): SyncedAlbumDTO[] {
    if (typeof __ios7ListSyncedAlbums !== 'function') return [];
    var raw = __ios7ListSyncedAlbums();
    var out: SyncedAlbumDTO[] = [];
    if (!raw || !raw.length) return out;
    for (var i = 0; i < raw.length; i++) {
      var item = raw[i];
      if (!item || !item.name) continue;
      out.push({
        id: String(item.id || ''),
        name: String(item.name || ''),
        count: Number(item.count) || 0
      });
    }
    return out;
  }

  function deleteSyncedAlbum(albumId: string, albumName: string): DeleteSyncedAlbumResult {
    if (typeof __ios7DeleteSyncedAlbum !== 'function') {
      return { ok: false, error: '__ios7DeleteSyncedAlbum unavailable' };
    }
    var res = __ios7DeleteSyncedAlbum(String(albumId || ''), String(albumName || ''));
    if (!res) return { ok: false, error: 'Empty response from native bridge' };
    return {
      ok: Boolean(res.ok),
      name: res.name ? String(res.name) : undefined,
      deletedAssets: typeof res.deletedAssets === 'number' ? res.deletedAssets : undefined,
      deletedFiles: typeof res.deletedFiles === 'number' ? res.deletedFiles : undefined,
      error: res.error ? String(res.error) : undefined
    };
  }

  function resolveThumbnail(item: SharedItem): { filePath: string; mime: string } | null {
    if (!item || !item.isImage || !item.full) return null;
    if (typeof __ios7GetThumbnail !== 'function') return null;
    try {
      var thumbPath = __ios7GetThumbnail(item.full, 320);
      if (thumbPath && String(thumbPath).length > 0) {
        return { filePath: String(thumbPath), mime: 'image/jpeg' };
      }
    } catch (_e) {
      // Fallback to original file if ImageIO cannot decode
    }
    return null;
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
      return typeof __ios7WriteFileBase64 === 'function' || typeof __ios7MoveFile === 'function';
    },
    resolveThumbnail: resolveThumbnail,
    writeFileChunk: writeChunk,
    commitUploadFile: typeof __ios7MoveFile === 'function' ? commitUpload : undefined,
    createFolder: mkdirRel,
    deleteItem: removeItem,
    listSyncedAlbums: listSyncedAlbums,
    deleteSyncedAlbum: deleteSyncedAlbum,
    notifyUploadComplete: notifyComplete
  };
}
