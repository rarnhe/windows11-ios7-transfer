export type MediaKind = 'image' | 'video' | 'file';

export type HostKind = 'node' | 'ios7' | 'wsh';

export interface SharedItem {
  id: string;
  full: string;
  name: string;
  fileName: string;
  folder: string;
  size: number;
  mtimeMs: number;
  mime: string;
  kind: MediaKind;
  isImage: boolean;
}

export interface ShareFileDTO {
  id: string;
  name: string;
  fileName: string;
  folder: string;
  size: number;
  mtimeMs: number;
  mime: string;
  kind: MediaKind;
  isImage: boolean;
  url: string;
  thumbUrl: string;
  downloadUrl: string;
}

export interface ShareMetaDTO {
  title: string;
  shareUrl: string;
  totalCount: number;
  totalSize: number;
  hasZip: boolean;
  canWrite: boolean;
  host: HostKind;
  folders?: string[];
}

export interface ShareFilesPayload extends ShareMetaDTO {
  files: ShareFileDTO[];
}

export interface LanInterface {
  address: string;
  netmask: string;
}

export interface AlbumConfig {
  source: string;
  adapter?: string;
  port: number;
  title: string;
}

export interface WriteChunkResult {
  fileName: string;
  relPath: string;
  target?: 'photos' | 'videos' | 'file';
  album?: string;
  queued?: boolean;
}

export interface SyncedAlbumDTO {
  id: string;
  name: string;
  count: number;
}

export interface DeleteSyncedAlbumResult {
  ok: boolean;
  name?: string;
  deletedAssets?: number;
  deletedFiles?: number;
  error?: string;
}

export interface CatalogPort {
  list(root?: string): SharedItem[];
  listFolders?(root?: string): string[];
  title(): string;
  rootDir(): string;
  hasArchive(): boolean;
  canWrite?(): boolean;
  resolveImage?(item: SharedItem, kind: 'thumb' | 'view'): Promise<string>;
  resolveThumbnail?(item: SharedItem): { filePath: string; mime: string } | null;
  writeFileChunk?(relFolder: string, fileName: string, bodyBase64: string, append: boolean, isFinal?: boolean): WriteChunkResult;
  commitUploadFile?(
    relFolder: string,
    fileName: string,
    tempFilePath: string,
    append: boolean,
    isFinal?: boolean
  ): WriteChunkResult & { appendTargetPath?: string };
  createFolder?(relFolder: string): string;
  deleteItem?(item: SharedItem): boolean;
  listSyncedAlbums?(): SyncedAlbumDTO[];
  deleteSyncedAlbum?(id: string, name: string): DeleteSyncedAlbumResult;
  notifyUploadComplete?(title: string, message: string, album?: string, target?: string, video?: string): boolean;
}

export interface PhotoSource {
  full: string;
  name: string;
  size: number;
}

export interface FileDetails {
  size: number;
  isFile(): boolean;
  isDirectory(): boolean;
}

export interface Destination {
  stat(path: string): Promise<FileDetails>;
  mkdir(path: string): Promise<void>;
  hash(path: string): Promise<string>;
  write(source: string, destination: string): Promise<void>;
  rename(source: string, destination: string): Promise<void>;
  remove(path: string): Promise<void>;
}

export interface LocalFiles {
  hash(source: string): Promise<string>;
  temporaryName(): string;
  splitName(name: string): { name: string; ext: string };
}

export interface SyncResult {
  copied: number;
  skipped: number;
}

export interface SyncTarget {
  host: string;
  port: number;
  pc: string;
  hostKey: string;
}
