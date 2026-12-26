import type { CatalogPort, HostKind } from '../port/file-port.ts';
import type { AlbumHost, BrowserLaunchPort, LogPort, ShareServerPort } from '../port/http-port.ts';
import { createSimpleShareRouter } from './router.ts';
import { getEmbeddedIndexTemplate } from '../shared/gallery.ts';
import { isValidShareUrl } from '../shared/pairing.ts';

export function openAlbum(host: AlbumHost): void {
  var url = host.address();
  if (isValidShareUrl(url)) host.open(url);
  else host.report('Enter the HTTP or HTTPS gallery URL.');
}

export interface ShareSessionDeps {
  hostKind: HostKind;
  catalog: CatalogPort;
  server: ShareServerPort;
  browser?: BrowserLaunchPort;
  log?: LogPort;
  albumTemplate?: string;
}

export interface ShareSessionOptions {
  port: number;
  openBrowser: boolean;
}

export interface ActiveShareSession {
  port: number;
  url: string;
  count: number;
  rootDir: string;
  stop: () => void;
}

export function startShareSession(deps: ShareSessionDeps, opts: ShareSessionOptions): ActiveShareSession {
  var boundPort = 0;
  var lanIp = deps.server.lanIp();
  var rootDir = deps.catalog.rootDir();
  var template = deps.albumTemplate || getEmbeddedIndexTemplate();

  function getShareUrl(): string {
    var effectivePort = boundPort > 0 ? boundPort : opts.port;
    return 'http://' + lanIp + ':' + String(effectivePort) + '/';
  }

  var router = createSimpleShareRouter({
    host: deps.hostKind,
    title: deps.catalog.title(),
    getShareUrl: getShareUrl,
    listItems: function () {
      return deps.catalog.list(rootDir);
    },
    listFolders: deps.catalog.listFolders
      ? function () {
          return deps.catalog.listFolders!(rootDir);
        }
      : undefined,
    writeFileChunk: deps.catalog.writeFileChunk
      ? function (relFolder: string, fileName: string, bodyBase64: string, append: boolean, isFinal?: boolean) {
          return deps.catalog.writeFileChunk!(relFolder, fileName, bodyBase64, append, isFinal);
        }
      : undefined,
    commitUploadFile: deps.catalog.commitUploadFile
      ? function (relFolder: string, fileName: string, tempFilePath: string, append: boolean, isFinal?: boolean) {
          return deps.catalog.commitUploadFile!(relFolder, fileName, tempFilePath, append, isFinal);
        }
      : undefined,
    createFolder: deps.catalog.createFolder
      ? function (relFolder: string) {
          return deps.catalog.createFolder!(relFolder);
        }
      : undefined,
    deleteItem: deps.catalog.deleteItem
      ? function (item) {
          return deps.catalog.deleteItem!(item);
        }
      : undefined,
    listSyncedAlbums: deps.catalog.listSyncedAlbums
      ? function () {
          return deps.catalog.listSyncedAlbums!();
        }
      : undefined,
    deleteSyncedAlbum: deps.catalog.deleteSyncedAlbum
      ? function (id: string, name: string) {
          return deps.catalog.deleteSyncedAlbum!(id, name);
        }
      : undefined,
    notifyUploadComplete: deps.catalog.notifyUploadComplete
      ? function (title: string, message: string, album?: string, target?: string, video?: string) {
          return deps.catalog.notifyUploadComplete!(title, message, album, target, video);
        }
      : undefined,
    resolveThumbnail: deps.catalog.resolveThumbnail
      ? function (item) {
          return deps.catalog.resolveThumbnail!(item);
        }
      : undefined,
    albumTemplate: template
  });

  boundPort = deps.server.start(opts.port, router);
  if (boundPort <= 0) {
    throw new Error('Failed to start share server on port ' + String(opts.port));
  }

  var shareUrl = getShareUrl();
  if (deps.log) {
    deps.log.info('Share ready (read/write): ' + shareUrl + ' (root=' + rootDir + ')');
  }
  if (opts.openBrowser && deps.browser) {
    deps.browser.open(shareUrl);
  }

  return {
    port: boundPort,
    url: shareUrl,
    count: 0,
    rootDir: rootDir,
    stop: function () {
      deps.server.stop();
      if (deps.log) {
        deps.log.info('Share stopped: ' + shareUrl);
      }
    }
  };
}
