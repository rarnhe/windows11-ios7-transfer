export interface ShareRequest {
  method: string;
  url: string;
  path: string;
  query: string;
  headers: { [key: string]: string };
  bodyText: string;
  bodyBase64?: string;
  bodyFilePath?: string;
  remoteAddress: string;
}

export interface ShareResponse {
  status: number;
  headers: { [key: string]: string };
  bodyText?: string;
  bodyBase64?: string;
  filePath?: string;
  appendTargetPath?: string;
}

export type ShareRouteHandler = (req: ShareRequest) => ShareResponse | Promise<ShareResponse>;

export interface ShareServerPort {
  start(port: number, handler: ShareRouteHandler): number;
  stop(): void;
  lanIp(): string;
}

export interface BrowserLaunchPort {
  address(): string;
  open(url: string): void;
  report(message: string): void;
}

export interface AlbumHost {
  address(): string;
  open(url: string): void;
  report(message: string): void;
}

export interface LogPort {
  info(msg: string): void;
  error(msg: string): void;
}

export interface TimerPort {
  setTimeout(fn: () => void, ms: number): number;
  clearTimeout(id: number): void;
}

export interface HostStartOptions {
  isUserToggle?: boolean;
  rootDir?: string;
  port?: number;
  title?: string;
  openBrowser?: boolean;
}

export interface HostStatus {
  running: boolean;
  url: string;
  port: number;
  count: number;
  rootDir: string;
}
