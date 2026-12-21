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
