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
  host: HostKind;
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

export interface CatalogPort {
  list(root?: string): SharedItem[];
  title(): string;
  rootDir(): string;
  hasArchive(): boolean;
  resolveImage?(item: SharedItem, kind: 'thumb' | 'view'): Promise<string>;
}
