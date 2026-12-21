import type { HostStartOptions, HostStatus } from '../port/sharing';
import { openAlbum, startShareSession, type ActiveShareSession } from '../core/album';
import {
  createWshBridgeServer,
  createWshBrowser,
  createWshCatalog,
  createWshLog,
  isWshBridgeAvailable,
  resolveWshFolderArgument,
  startWshBackgroundShare
} from '../adapter/folder_share';
import { isValidShareUrl } from '../shared/pairing';

var DEFAULT_PORT = 8787;
var activeSession: ActiveShareSession | null = null;

export function stop(): void {
  if (activeSession) {
    activeSession.stop();
    activeSession = null;
  }
}

export function start(opts?: HostStartOptions): HostStatus {
  stop();
  var options = opts || {};
  var browser = createWshBrowser();
  var log = createWshLog();
  var rawTarget = options.rootDir || browser.address();
  if (!rawTarget) {
    browser.report('Usage: wscript //nologo //E:JScript "dist\\transfer_cscript.js" "<folder-path>" (HTTP share path missing)');
    return { running: false, url: '', port: 0, count: 0, rootDir: '' };
  }

  if (isValidShareUrl(rawTarget)) {
    openAlbum(browser);
    return { running: true, url: rawTarget, port: 0, count: 0, rootDir: '' };
  }

  var folderPath = resolveWshFolderArgument(rawTarget);
  if (!folderPath) {
    browser.report('Folder does not exist: ' + rawTarget);
    return { running: false, url: '', port: 0, count: 0, rootDir: '' };
  }

  var port = typeof options.port === 'number' ? options.port : DEFAULT_PORT;
  var openBrowser = typeof options.openBrowser === 'boolean' ? options.openBrowser : true;
  var catalog = createWshCatalog(folderPath, options.title);

  if (isWshBridgeAvailable()) {
    activeSession = startShareSession(
      {
        hostKind: 'wsh',
        catalog: catalog,
        server: createWshBridgeServer(),
        browser: browser,
        log: log
      },
      {
        port: port,
        openBrowser: openBrowser
      }
    );
    return {
      running: true,
      url: activeSession.url,
      port: activeSession.port,
      count: activeSession.count,
      rootDir: activeSession.rootDir
    };
  }

  var started = startWshBackgroundShare(catalog, port, browser);
  return {
    running: true,
    url: started.url,
    port: started.port,
    count: started.count,
    rootDir: catalog.rootDir()
  };
}

export function run(opts?: HostStartOptions): HostStatus {
  return start(opts);
}

(function attachGlobals() {
  var g: Record<string, unknown> = Function('return this')() as Record<string, unknown>;
  var hostApi = {
    start: start,
    stop: stop,
    run: run
  };
  g.TransferHost = hostApi;
  g.GalleryHost = hostApi;
})();
