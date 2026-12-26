import type { CatalogPort } from '../port/file-port.ts';
import { getFso } from './activex-fs.ts';
import { httpSource } from './activex-http-source.ts';
import { encodeUtf8Base64, decodeBase64Utf8 } from '../shared/media.ts';
import type {
  BrowserLaunchPort,
  LogPort,
  ShareRequest,
  ShareResponse,
  ShareRouteHandler,
  ShareServerPort
} from '../port/http-port.ts';
import {
  isPrivateLanIpv4,
  isUsableLanIpv4,
  isVirtualAdapterName,
  isWirelessAdapterName
} from '../shared/pairing.ts';

declare const __HTTP_SOURCE_HASH__: string;

interface WshArguments {
  length: number;
  Item(index: number): string;
}

interface WshShell {
  Run(cmd: string, windowStyle?: number, waitOnReturn?: boolean): number;
  ExpandEnvironmentStrings(str: string): string;
}

interface ShellApplication {
  ShellExecute(file: string, args?: string, dir?: string, op?: string, show?: number): void;
}
interface XmlHttpObject {
  setTimeouts(resolve: number, connect: number, send: number, receive: number): void;
  open(method: string, url: string, async: boolean): void;
  send(body?: string): void;
}

declare const WScript: {
  Arguments: WshArguments;
  ScriptFullName: string;
  StdIn: { ReadLine(): string; AtEndOfStream: boolean };
  StdOut: { WriteLine(s: string): void };
  Echo(msg: string): void;
  Quit(code: number): void;
  Sleep(ms: number): void;
};

declare var ActiveXObject: { new (name: string): unknown };
declare var Enumerator: {
  new (collection: unknown): {
    atEnd(): boolean;
    moveNext(): void;
    item(): unknown;
  };
};
declare var VBArray: {
  new (safeArray: unknown): {
    toArray(): unknown[];
  };
};
declare function GetObject(moniker: string): {
  ExecQuery(query: string): unknown;
};

declare function __wshGetLanIp(): string;
declare function __wshOpenUrl(url: string): void;
declare function __wshHttpStart(port: number, handler: (req: ShareRequest) => ShareResponse): number;
declare function __wshHttpStop(): void;
function hasWshRuntime(): boolean {
  return typeof WScript !== 'undefined' && typeof ActiveXObject !== 'undefined';
}

function safeArrayToJsArray(val: unknown): unknown[] {
  if (val === null || val === undefined) return [];
  if (typeof VBArray !== 'undefined') {
    try {
      return new VBArray(val).toArray();
    } catch (e) {
      // Fall through for plain JS arrays in mocks
    }
  }
  if (typeof val === 'object' && val !== null && typeof (val as { length?: unknown }).length === 'number') {
    return val as unknown[];
  }
  return [];
}

export function discoverWindowsLanIp(): string {
  if (typeof __wshGetLanIp === 'function') {
    return __wshGetLanIp() || '127.0.0.1';
  }
  var bestIp = '';
  var bestScore = -1;
  try {
    if (typeof GetObject === 'function' && typeof Enumerator !== 'undefined') {
      var wmi = GetObject('winmgmts:\\\\.\\root\\cimv2');
      var rows = wmi.ExecQuery(
        'SELECT Description, IPAddress, DefaultIPGateway FROM Win32_NetworkAdapterConfiguration WHERE IPEnabled = True'
      );
      var e = new Enumerator(rows);
      while (!e.atEnd()) {
        var row = e.item() as { Description?: unknown; IPAddress?: unknown; DefaultIPGateway?: unknown };
        if (row && row.IPAddress !== null && row.IPAddress !== undefined) {
          var desc = row.Description ? String(row.Description) : '';
          var isVirtual = isVirtualAdapterName(desc);
          var isWireless = isWirelessAdapterName(desc);
          var ips = safeArrayToJsArray(row.IPAddress);
          var gateways = safeArrayToJsArray(row.DefaultIPGateway);
          var hasGateway = gateways.length > 0;
          for (var i = 0; i < ips.length; i++) {
            var ip = String(ips[i]);
            if (/^\d+\.\d+\.\d+\.\d+$/.test(ip) && isUsableLanIpv4(ip)) {
              var score = 0;
              if (!isVirtual) score += 100;
              if (hasGateway) score += 40;
              if (isWireless) score += 20;
              if (isPrivateLanIpv4(ip)) score += 10;
              if (score > bestScore) {
                bestScore = score;
                bestIp = ip;
              }
            }
          }
        }
        e.moveNext();
      }
    }
  } catch (err) {
    // Fallback below
  }
  return bestIp || '127.0.0.1';
}

export function createWshLog(): LogPort {
  return {
    info: function (msg: string): void {
      if (typeof console !== 'undefined' && console && typeof console.log === 'function') {
        console.log(msg);
      }
    },
    error: function (msg: string): void {
      if (typeof WScript !== 'undefined' && WScript && typeof WScript.Echo === 'function') {
        WScript.Echo(msg);
      } else if (typeof console !== 'undefined' && console && typeof console.error === 'function') {
        console.error(msg);
      }
    }
  };
}

export function createWshBrowser(): BrowserLaunchPort {
  return {
    address: function (): string {
      if (typeof WScript !== 'undefined' && WScript.Arguments && WScript.Arguments.length > 0) {
        return String(WScript.Arguments.Item(0));
      }
      return typeof WScript !== 'undefined' && WScript.ScriptFullName ? getFso().GetParentFolderName(WScript.ScriptFullName) : '';
    },
    open: function (url: string): void {
      if (typeof __wshOpenUrl === 'function') {
        __wshOpenUrl(url);
        return;
      }
      if (typeof ActiveXObject !== 'undefined') {
        var shellApp = new ActiveXObject('Shell.Application') as ShellApplication;
        shellApp.ShellExecute(url);
      }
    },
    report: function (message: string): void {
      if (typeof WScript !== 'undefined') {
        WScript.Echo(message);
        WScript.Quit(2);
      } else {
        throw new Error(message);
      }
    }
  };
}

export function stopWshBackgroundShare(port: number): void {
  if (!hasWshRuntime()) return;
  try {
    var xhr = new ActiveXObject('MSXML2.ServerXMLHTTP.6.0') as XmlHttpObject;
    xhr.setTimeouts(500, 500, 500, 2000);
    xhr.open('GET', 'http://127.0.0.1:' + String(port) + '/api/stop', false);
    xhr.send('');
  } catch (e) {
    // Ignore when no previous background server is listening on port
  }
}

export function createWshBridgeServer(): ShareServerPort {
  return {
    start: function (port: number, handler: ShareRouteHandler): number {
      if (typeof __wshHttpStart !== 'function') return 0;
      return __wshHttpStart(port, function (req: ShareRequest): ShareResponse {
        var res = handler(req);
        return res as ShareResponse;
      });
    },
    stop: function (): void {
      if (typeof __wshHttpStop === 'function') {
        __wshHttpStop();
      }
    },
    lanIp: discoverWindowsLanIp
  };
}

export function isWshBridgeAvailable(): boolean {
  return typeof __wshHttpStart === 'function';
}

// Use ASCII frames on redirected stdio, independent of the Windows console code page.
export function runHttpWorker(start: (root: string, port: number, server: ShareServerPort) => void): void {
  var cfg = WScript.StdIn.ReadLine().split('|');
  var handler: ShareRouteHandler;
  start(decodeBase64Utf8(cfg[0]), Number(cfg[1]), {
    lanIp: function () { return cfg[2]; },
    start: function (port, router) { handler = router; return port; },
    stop: function () {}
  });
  WScript.StdOut.WriteLine('READY');
  while (!WScript.StdIn.AtEndOfStream) {
    var frame = WScript.StdIn.ReadLine().split('|');
    try {
      var url = decodeBase64Utf8(frame[1]);
      var bodyFilePath = frame.length > 4 && frame[4] ? decodeBase64Utf8(frame[4]) : '';
      var response = handler({
        method: decodeBase64Utf8(frame[0]), url: url, path: url, query: '',
        headers: {}, remoteAddress: frame[2], bodyText: '', bodyBase64: frame[3],
        bodyFilePath: bodyFilePath
      }) as ShareResponse;
      var headers = '';
      for (var key in response.headers) {
        if (Object.prototype.hasOwnProperty.call(response.headers, key)) {
          headers += key + ': ' + response.headers[key] + '\r\n';
        }
      }
      WScript.StdOut.WriteLine([
        String(response.status),
        encodeUtf8Base64(headers),
        encodeUtf8Base64(response.filePath || ''),
        response.bodyBase64 || encodeUtf8Base64(response.bodyText || ''),
        encodeUtf8Base64(response.appendTargetPath || '')
      ].join('|'));
    } catch (error) {
      WScript.StdOut.WriteLine('500||||');
    }
  }
}

export function startWshBackgroundShare(catalog: CatalogPort, port: number, browser: BrowserLaunchPort, open: boolean) {
  var fso = getFso();
  var shell = new ActiveXObject('WScript.Shell') as WshShell;
  var dir = shell.ExpandEnvironmentStrings('%TEMP%') + '\\win11-ios7-share-' + fso.GetTempName();
  fso.CreateFolder(dir);
  function write(name: string, text: string): void {
    var file = fso.CreateTextFile(dir + '\\' + name, false, true);
    file.Write(text);
    file.Close();
  }
  var ip = discoverWindowsLanIp();
  var compiler = shell.ExpandEnvironmentStrings('%SystemRoot%\\Microsoft.NET\\Framework\\v4.0.30319\\csc.exe');
  var cache = shell.ExpandEnvironmentStrings('%LOCALAPPDATA%') + '\\TransferHttp';
  if (!fso.FolderExists(cache)) fso.CreateFolder(cache);
  var binary = cache + '\\' + __HTTP_SOURCE_HASH__ + '-http.exe';
  if (!fso.FileExists(binary)) {
    write('http.cs', httpSource());
    var output = dir + '\\http.exe';
    var compile = '"' + compiler + '" /nologo /target:winexe /out:"' + output + '" "' + dir + '\\http.cs"';
    if (shell.Run(compile, 0, true) !== 0) throw new Error('Cannot compile .NET HTTP host: ' + dir);
    fso.CopyFile(output, binary, false);
    fso.DeleteFile(output);
    fso.DeleteFile(dir + '\\http.cs');
  }
  write('config.txt', [encodeUtf8Base64(String(WScript.ScriptFullName)),
    encodeUtf8Base64(catalog.rootDir()), String(port), ip].join('|'));
  shell.Run('"' + binary + '" "' + dir + '"', 0, false);
  var ready = dir + '\\ready.txt';
  var error = dir + '\\error.txt';
  for (var i = 0; i < 300; i++) {
    WScript.Sleep(100);
    if (fso.FileExists(error)) {
      var err = fso.OpenTextFile(error, 1, false, -1);
      var message = err.ReadAll();
      err.Close();
      throw new Error(message);
    }
    if (!fso.FileExists(ready)) continue;
    var file = fso.OpenTextFile(ready, 1, false);
    var fields = file.ReadAll().split('|');
    var bound = Number(fields[0]);
    if (fields[1]) ip = fields[1];
    file.Close();
    if (!(bound > 0)) continue;
    var url = 'http://' + ip + ':' + String(bound) + '/';
    fso.DeleteFile(ready);
    fso.DeleteFolder(dir);
    if (open && shell.ExpandEnvironmentStrings('%TRANSFER_NO_BROWSER%') !== '1') {
      browser.open('http://127.0.0.1:' + String(bound) + '/');
    }
    return { url: url, port: bound, count: catalog.list().length };
  }
  throw new Error('HTTP host startup timeout: ' + dir);
}
