import type { HostStartOptions, HostStatus } from '../port/http-port.ts';
import { openAlbum, startShareSession, type ActiveShareSession } from '../core/album.ts';
import {
  createIos7Browser,

  createIos7Log,
  createIos7Server,
  createIos7Timers,
  isUserToggleLaunch
} from '../adapter/cocoa-http.ts';
import { createIos7Catalog } from '../adapter/cocoa-fs.ts';

var DEFAULT_ROOT = '/var/mobile/Media/DCIM';
var DEFAULT_PORT = 8787;

var activeSession: ActiveShareSession | null = null;
var activeTimers: ReturnType<typeof createIos7Timers> | null = null;

export function stop(): void {
  if (activeSession) {
    try {
      activeSession.stop();
    } finally {
      activeSession = null;
    }
  }
  if (activeTimers) {
    activeTimers.clearAll();
    activeTimers = null;
  }
}

export function start(opts?: HostStartOptions): HostStatus {
  stop();
  var options = opts || {};
  var rootDir = options.rootDir || DEFAULT_ROOT;
  var port = typeof options.port === 'number' ? options.port : DEFAULT_PORT;
  var title = options.title || 'iPad Photos';
  var openBrowser =
    typeof options.openBrowser === 'boolean'
      ? options.openBrowser
      : typeof options.isUserToggle === 'boolean'
      ? options.isUserToggle
      : isUserToggleLaunch();

  var log = createIos7Log();
  activeTimers = createIos7Timers();
  var catalog = createIos7Catalog(rootDir, title);
  var server = createIos7Server(log);
  var browser = createIos7Browser(log);

  activeSession = startShareSession(
    {
      hostKind: 'ios7',
      catalog: catalog,
      server: server,
      browser: browser,
      log: log
    },
    {
      port: port,
      openBrowser: openBrowser
    }
  );

  return status();
}

export function status(): HostStatus {
  if (!activeSession) {
    return {
      running: false,
      url: '',
      port: 0,
      count: 0,
      rootDir: DEFAULT_ROOT
    };
  }
  return {
    running: true,
    url: activeSession.url,
    port: activeSession.port,
    count: activeSession.count,
    rootDir: activeSession.rootDir
  };
}

export function run(opts?: HostStartOptions): HostStatus | void {
  var log = createIos7Log();
  var browser = createIos7Browser(log);
  if (!opts && browser.address()) {
    openAlbum(browser);
    return;
  }
  return start(opts);
}

export function openGallery(): void {
  var log = createIos7Log();
  openAlbum(createIos7Browser(log));
}

(function attachGlobals() {
  var g: Record<string, unknown> =
    typeof globalThis !== 'undefined' ? (globalThis as unknown as Record<string, unknown>) : (Function('return this')() as Record<string, unknown>);
  var hostApi = {
    start: start,
    stop: stop,
    status: status,
    run: run
  };
  g.TransferHost = hostApi;
  g.GalleryHost = hostApi;
  g.openGallery = openGallery;
})();
