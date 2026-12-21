import type { HostStartOptions, HostStatus } from '../port/http-port.ts';
import { openAlbum, startShareSession, type ActiveShareSession } from '../core/album.ts';
import {
  createWshBridgeServer,
  createWshBrowser,
  createWshLog,
  runHttpWorker,
  isWshBridgeAvailable,
  startWshBackgroundShare,
  stopWshBackgroundShare
} from '../adapter/activex-http.ts';
import { createWshCatalog, resolveWshFolderArgument } from '../adapter/activex-fs.ts';
import { isValidShareUrl } from '../shared/pairing.ts';

declare const __wshSkipAutoRun: boolean | undefined;

var DEFAULT_PORT = 8787;
var activeSession: ActiveShareSession | null = null;

export function stop(port?: number): void {
  if (activeSession) {
    activeSession.stop();
    activeSession = null;
  }
  stopWshBackgroundShare(typeof port === 'number' ? port : DEFAULT_PORT);
}

export function start(opts?: HostStartOptions): HostStatus {
  var options = opts || {};
  var port = typeof options.port === 'number' ? options.port : DEFAULT_PORT;
  var browser = createWshBrowser();
  var log = createWshLog();
  var rawTarget = options.rootDir || browser.address();

  if (rawTarget === '--stop' || rawTarget === 'stop') {
    stop(port);
    return { running: false, url: '', port: 0, count: 0, rootDir: '' };
  }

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

  stop(port);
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

  var started = startWshBackgroundShare(catalog, port, browser, openBrowser);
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

(function attachGlobalsAndRun() {
  var g: Record<string, unknown> = Function('return this')() as Record<string, unknown>;
  var hostApi = {
    start: start,
    stop: stop,
    run: run
  };
  g.TransferHost = hostApi;
  g.GalleryHost = hostApi;
  if (typeof __wshSkipAutoRun === 'undefined' || !__wshSkipAutoRun) {
    var browser = createWshBrowser();
    try {
      if (browser.address() === '--http-worker') {
        runHttpWorker(function (root, port, server) {
          startShareSession({ hostKind: 'wsh', catalog: createWshCatalog(root), server: server },
            { port: port, openBrowser: false });
        });
      } else {
        run();
      }
    } catch (error) {
      var detail = error as { number?: number; description?: string; message?: string };
      browser.report('LAN HTTP server failed (' + String(detail.number) + '): ' +
        (detail.message || detail.description || String(error)));
    }
  }
})();
