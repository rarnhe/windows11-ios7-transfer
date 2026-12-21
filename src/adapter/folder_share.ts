import type { CatalogPort, SharedItem } from '../port/catalog';
import type {
  BrowserLaunchPort,
  LogPort,
  ShareRequest,
  ShareResponse,
  ShareRouteHandler,
  ShareServerPort
} from '../port/sharing';
import {
  buildSharePayload,
  getEmbeddedAlbumTemplate,
  renderAlbumPage,
  toJsonEs3
} from '../shared/gallery';
import {
  classifyMediaKind,
  compareSharedNames,
  computeItemId,
  encodeContentDisposition,
  getBaseName,
  getExtension,
  getPosixDirName,
  guessMimeType,
  isImageExtension,
  startsWithStr
} from '../shared/media';
import { isPrivateLanIpv4 } from '../shared/pairing';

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

interface FsoFile {
  Name: string;
  Path: string;
  Size: number;
  DateLastModified: unknown;
}

interface FsoFolder {
  Name: string;
  Path: string;
  Files: unknown;
  SubFolders: unknown;
}

interface FileSystemObject {
  FolderExists(path: string): boolean;
  FileExists(path: string): boolean;
  GetFolder(path: string): FsoFolder;
  GetParentFolderName(path: string): string;
  GetAbsolutePathName(path: string): string;
  CreateFolder(path: string): void;
  OpenTextFile(path: string, iomode?: number, create?: boolean): { ReadAll(): string; Close(): void };
}

interface AdodbStream {
  Type: number;
  Charset: string;
  Position: number;
  Open(): void;
  Close(): void;
  WriteText(data: string): void;
  CopyTo(dest: AdodbStream): void;
  SaveToFile(path: string, opt: number): void;
}

declare const WScript: {
  Arguments: WshArguments;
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

function getFso(): FileSystemObject {
  return new ActiveXObject('Scripting.FileSystemObject') as FileSystemObject;
}

function writeUtf8WithBom(filePath: string, content: string): void {
  var textStream = new ActiveXObject('ADODB.Stream') as AdodbStream;
  textStream.Type = 2;
  textStream.Charset = 'utf-8';
  textStream.Open();
  textStream.WriteText(content);
  textStream.SaveToFile(filePath, 2);
  textStream.Close();
}

function writeUtf8NoBom(filePath: string, content: string): void {
  var textStream = new ActiveXObject('ADODB.Stream') as AdodbStream;
  textStream.Type = 2;
  textStream.Charset = 'utf-8';
  textStream.Open();
  textStream.WriteText(content);
  textStream.Position = 0;
  textStream.Type = 1;
  textStream.Position = 3;

  var binStream = new ActiveXObject('ADODB.Stream') as AdodbStream;
  binStream.Type = 1;
  binStream.Open();
  textStream.CopyTo(binStream);
  binStream.SaveToFile(filePath, 2);
  binStream.Close();
  textStream.Close();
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
  var fallbackIp = '';
  try {
    if (typeof GetObject === 'function' && typeof Enumerator !== 'undefined') {
      var wmi = GetObject('winmgmts:\\\\.\\root\\cimv2');
      var rows = wmi.ExecQuery(
        'SELECT IPAddress, DefaultIPGateway FROM Win32_NetworkAdapterConfiguration WHERE IPEnabled = True'
      );
      var e = new Enumerator(rows);
      while (!e.atEnd()) {
        var row = e.item() as { IPAddress?: unknown; DefaultIPGateway?: unknown };
        if (row && row.IPAddress !== null && row.IPAddress !== undefined) {
          var ips = safeArrayToJsArray(row.IPAddress);
          var gateways = safeArrayToJsArray(row.DefaultIPGateway);
          var hasGateway = gateways.length > 0;
          for (var i = 0; i < ips.length; i++) {
            var ip = String(ips[i]);
            if (/^\d+\.\d+\.\d+\.\d+$/.test(ip) && isPrivateLanIpv4(ip)) {
              if (hasGateway) {
                return ip;
              }
              if (!fallbackIp) {
                fallbackIp = ip;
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
  return fallbackIp || '127.0.0.1';
}

export function createWshCatalog(rootDir: string, shareTitle?: string): CatalogPort {
  var fso = getFso();
  var absRoot = fso.GetAbsolutePathName(rootDir);
  var title = shareTitle || getBaseName(absRoot) || 'Shared Folder';

  function scan(target?: string): SharedItem[] {
    var base = target ? fso.GetAbsolutePathName(target) : absRoot;
    var items: SharedItem[] = [];
    if (!fso.FolderExists(base)) return items;

    function visit(folderPath: string, relPrefix: string): void {
      var folder = fso.GetFolder(folderPath);
      var fileEnum = new Enumerator(folder.Files);
      while (!fileEnum.atEnd()) {
        var file = fileEnum.item() as FsoFile;
        fileEnum.moveNext();
        var fname = String(file.Name);
        if (!fname || fname.charAt(0) === '.') continue;
        var rel = relPrefix ? relPrefix + '/' + fname : fname;
        var size = Number(file.Size) || 0;
        var mtimeMs = file.DateLastModified ? Number(new Date(file.DateLastModified as string).getTime()) || 0 : 0;
        var ext = getExtension(fname);
        items.push({
          id: computeItemId(rel, size, mtimeMs),
          full: String(file.Path),
          name: rel,
          fileName: fname,
          folder: getPosixDirName(rel),
          size: size,
          mtimeMs: mtimeMs,
          mime: guessMimeType(fname),
          kind: classifyMediaKind(fname),
          isImage: isImageExtension(ext)
        });
      }

      var subEnum = new Enumerator(folder.SubFolders);
      while (!subEnum.atEnd()) {
        var sub = subEnum.item() as FsoFolder;
        subEnum.moveNext();
        var sname = String(sub.Name);
        if (!sname || sname.charAt(0) === '.') continue;
        var nextPrefix = relPrefix ? relPrefix + '/' + sname : sname;
        visit(String(sub.Path), nextPrefix);
      }
    }

    visit(base, '');
    items.sort(function (a, b) {
      return compareSharedNames(a.name, b.name);
    });
    return items;
  }

  return {
    list: scan,
    title: function () {
      return title;
    },
    rootDir: function () {
      return absRoot;
    },
    hasArchive: function () {
      return false;
    }
  };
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
      return '';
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

function buildPowerShellHttpScript(workDir: string, preferredPort: number): string {
  var lines = [
    '$ErrorActionPreference = "Stop"',
    '$workDir = ' + toJsonEs3(workDir),
    '$indexFile = Join-Path $workDir "index.html"',
    '$manifestFile = Join-Path $workDir "manifest.json"',
    '$routesFile = Join-Path $workDir "routes.json"',
    '$readyFile = Join-Path $workDir "ready.txt"',
    '$routesObj = Get-Content -LiteralPath $routesFile -Raw -Encoding UTF8 | ConvertFrom-Json',
    '$fileMap = @{}',
    'foreach ($f in $routesObj) { $fileMap[$f.id] = $f }',
    '$listener = $null',
    '$boundPort = 0',
    'foreach ($tryPort in @(' + String(preferredPort) + ', 0)) {',
    '  try {',
    '    $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Any, [int]$tryPort)',
    '    $l.Start()',
    '    $listener = $l',
    '    $boundPort = ([System.Net.IPEndPoint]$l.LocalEndpoint).Port',
    '    break',
    '  } catch {}',
    '}',
    'if (-not $listener) { throw "Cannot bind TCP listener" }',
    '[System.IO.File]::WriteAllText($readyFile, [string]$boundPort, [System.Text.Encoding]::ASCII)',
    'function Send-Bytes($stream, [string]$status, [string]$contentType, [byte[]]$body, [hashtable]$extraHeaders) {',
    '  $sb = New-Object System.Text.StringBuilder',
    '  [void]$sb.Append("HTTP/1.1 $status`r`n")',
    '  [void]$sb.Append("Content-Type: $contentType`r`n")',
    '  [void]$sb.Append("Content-Length: $($body.Length)`r`n")',
    '  [void]$sb.Append("X-Content-Type-Options: nosniff`r`n")',
    '  [void]$sb.Append("Cache-Control: private, no-store`r`n")',
    '  [void]$sb.Append("Connection: close`r`n")',
    '  if ($extraHeaders) { foreach ($k in $extraHeaders.Keys) { [void]$sb.Append("${k}: $($extraHeaders[$k])`r`n") } }',
    '  [void]$sb.Append("`r`n")',
    '  $hdr = [System.Text.Encoding]::ASCII.GetBytes($sb.ToString())',
    '  $stream.Write($hdr, 0, $hdr.Length)',
    '  if ($body.Length -gt 0) { $stream.Write($body, 0, $body.Length) }',
    '}',
    '$running = $true',
    'while ($running) {',
    '  $client = $listener.AcceptTcpClient()',
    '  try {',
    '    $stream = $client.GetStream()',
    '    $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::ASCII, $false, 4096, $true)',
    '    $reqLine = $reader.ReadLine()',
    '    if ([string]::IsNullOrEmpty($reqLine)) { continue }',
    '    while ($true) { $h = $reader.ReadLine(); if ([string]::IsNullOrEmpty($h)) { break } }',
    '    $parts = $reqLine.Split(" ")',
    '    $method = $parts[0].ToUpper()',
    '    $rawPath = if ($parts.Length -ge 2) { $parts[1] } else { "/" }',
    '    $qIdx = $rawPath.IndexOf("?")',
    '    if ($qIdx -ge 0) { $rawPath = $rawPath.Substring(0, $qIdx) }',
    '    if ($method -ne "GET" -and $method -ne "HEAD") {',
    '      Send-Bytes $stream "405 Method Not Allowed" "text/plain; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("Method Not Allowed")) $null',
    '      continue',
    '    }',
    '    if ($rawPath -eq "/" -or $rawPath -eq "/index.html") {',
    '      $bytes = if ($method -eq "HEAD") { [byte[]]@() } else { [System.IO.File]::ReadAllBytes($indexFile) }',
    '      Send-Bytes $stream "200 OK" "text/html; charset=utf-8" $bytes $null',
    '      continue',
    '    }',
    '    if ($rawPath -eq "/api/files") {',
    '      $bytes = if ($method -eq "HEAD") { [byte[]]@() } else { [System.IO.File]::ReadAllBytes($manifestFile) }',
    '      Send-Bytes $stream "200 OK" "application/json; charset=utf-8" $bytes $null',
    '      continue',
    '    }',
    '    if ($rawPath -eq "/api/health") {',
    '      $bytes = if ($method -eq "HEAD") { [byte[]]@() } else { [System.Text.Encoding]::UTF8.GetBytes("{""ok"":true}") }',
    '      Send-Bytes $stream "200 OK" "application/json; charset=utf-8" $bytes $null',
    '      continue',
    '    }',
    '    if ($rawPath -eq "/api/stop") {',
    '      $running = $false',
    '      Send-Bytes $stream "200 OK" "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("{""stopped"":true}")) $null',
    '      continue',
    '    }',
    '    if ($rawPath -match "^/(thumb|view|original|download)/([0-9a-fA-F]{24})$") {',
    '      $mode = $matches[1]',
    '      $id = $matches[2]',
    '      $item = $fileMap[$id]',
    '      if (-not $item -or -not (Test-Path -LiteralPath $item.full)) {',
    '        Send-Bytes $stream "404 Not Found" "text/plain; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("Not Found")) $null',
    '        continue',
    '      }',
    '      if ($mode -eq "thumb" -and -not $item.isImage) {',
    '        Send-Bytes $stream "404 Not Found" "text/plain; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("No thumbnail")) $null',
    '        continue',
    '      }',
    '      $isDl = ($mode -eq "original" -or $mode -eq "download")',
    '      $ctype = if ($isDl) { "application/octet-stream" } else { [string]$item.mime }',
    '      $disp = if ($isDl) { [string]$item.disposition } else { [string]$item.inlineDisposition }',
    '      $fi = New-Object System.IO.FileInfo($item.full)',
    '      $sb = New-Object System.Text.StringBuilder',
    '      [void]$sb.Append("HTTP/1.1 200 OK`r`n")',
    '      [void]$sb.Append("Content-Type: $ctype`r`n")',
    '      [void]$sb.Append("Content-Length: $($fi.Length)`r`n")',
    '      [void]$sb.Append("Content-Disposition: $disp`r`n")',
    '      [void]$sb.Append("X-Content-Type-Options: nosniff`r`n")',
    '      [void]$sb.Append("Connection: close`r`n`r`n")',
    '      $hdr = [System.Text.Encoding]::ASCII.GetBytes($sb.ToString())',
    '      $stream.Write($hdr, 0, $hdr.Length)',
    '      if ($method -ne "HEAD") {',
    '        $fs = [System.IO.File]::OpenRead($item.full)',
    '        try { $fs.CopyTo($stream) } finally { $fs.Dispose() }',
    '      }',
    '      continue',
    '    }',
    '    Send-Bytes $stream "404 Not Found" "text/plain; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("Not Found")) $null',
    '  } catch {} finally {',
    '    try { $client.Close() } catch {}',
    '  }',
    '}',
    '$listener.Stop()'
  ];
  return lines.join('\r\n');
}

export function startWshBackgroundShare(
  catalog: CatalogPort,
  preferredPort: number,
  browser: BrowserLaunchPort
): { url: string; port: number; count: number } {
  var lanIp = discoverWindowsLanIp();
  var items = catalog.list();
  var fso = getFso();
  var shell = new ActiveXObject('WScript.Shell') as WshShell;
  var tempRoot = shell.ExpandEnvironmentStrings('%TEMP%');
  var sessionId = computeItemId(catalog.rootDir(), items.length, new Date().getTime());
  var workDir = tempRoot + '\\win11-ios7-share-' + sessionId.slice(0, 12);
  if (!fso.FolderExists(workDir)) {
    fso.CreateFolder(workDir);
  }

  var routeEntries: Array<{
    id: string;
    full: string;
    mime: string;
    isImage: boolean;
    disposition: string;
    inlineDisposition: string;
  }> = [];
  for (var i = 0; i < items.length; i++) {
    routeEntries.push({
      id: items[i].id,
      full: items[i].full,
      mime: items[i].mime,
      isImage: items[i].isImage,
      disposition: encodeContentDisposition(items[i].fileName, 'attachment'),
      inlineDisposition: encodeContentDisposition(items[i].fileName, 'inline')
    });
  }

  var readyFile = workDir + '\\ready.txt';
  var ps1File = workDir + '\\server.ps1';
  var routesFile = workDir + '\\routes.json';
  var manifestFile = workDir + '\\manifest.json';
  var indexFile = workDir + '\\index.html';

  writeUtf8NoBom(routesFile, toJsonEs3(routeEntries));
  writeUtf8WithBom(ps1File, buildPowerShellHttpScript(workDir, preferredPort));

  var cmd = 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + ps1File + '"';
  shell.Run(cmd, 0, false);

  var boundPort = preferredPort;
  var waited = 0;
  while (waited < 6000) {
    if (fso.FileExists(readyFile)) {
      var rf = fso.OpenTextFile(readyFile, 1, false);
      var txt = rf.ReadAll().replace(/\s+/g, '');
      rf.Close();
      var parsed = Number(txt);
      if (parsed > 0) {
        boundPort = parsed;
        break;
      }
    }
    WScript.Sleep(100);
    waited += 100;
  }

  var finalUrl = 'http://' + lanIp + ':' + String(boundPort) + '/';
  var finalPayload = buildSharePayload(catalog.title(), finalUrl, items, false, 'wsh');
  writeUtf8NoBom(indexFile, renderAlbumPage(getEmbeddedAlbumTemplate(), finalPayload));
  writeUtf8NoBom(manifestFile, toJsonEs3(finalPayload));

  browser.open(finalUrl);
  return { url: finalUrl, port: boundPort, count: items.length };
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

export function resolveWshFolderArgument(rawArg: string): string {
  var trimmed = String(rawArg || '').replace(/^\s+|\s+$/g, '').replace(/^"|"$/g, '');
  if (!trimmed) return '';
  if (!hasWshRuntime()) return trimmed;
  var fso = getFso();
  if (fso.FolderExists(trimmed)) return fso.GetAbsolutePathName(trimmed);
  if (fso.FileExists(trimmed)) return fso.GetParentFolderName(fso.GetAbsolutePathName(trimmed));
  return '';
}
