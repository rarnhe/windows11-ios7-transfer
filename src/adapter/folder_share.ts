import type { CatalogPort, SharedItem, WriteChunkResult } from '../port/catalog.ts';
import type {
  BrowserLaunchPort,
  LogPort,
  ShareRequest,
  ShareResponse,
  ShareRouteHandler,
  ShareServerPort
} from '../port/sharing.ts';
import {
  getEmbeddedIndexTemplate,
  toJsonEs3
} from '../shared/gallery.ts';
import {
  classifyMediaKind,
  compareSharedNames,
  computeItemId,
  getBaseName,
  getExtension,
  getPosixDirName,
  guessMimeType,
  isImageExtension,
  nextCollisionFreeName,
  sanitizeRelPath,
  sanitizeUploadFileName,
  startsWithStr
} from '../shared/media.ts';
import { isPrivateLanIpv4 } from '../shared/pairing.ts';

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
  DeleteFile(path: string, force?: boolean): void;
  OpenTextFile(path: string, iomode?: number, create?: boolean): { ReadAll(): string; Close(): void };
}

interface AdodbStream {
  Type: number;
  Charset: string;
  Position: number;
  Size?: number;
  Open(): void;
  Close(): void;
  WriteText(data: string): void;
  Write(binary: unknown): void;
  LoadFromFile(path: string): void;
  CopyTo(dest: AdodbStream): void;
  SaveToFile(path: string, opt: number): void;
}

interface XmlDomElement {
  dataType: string;
  text: string;
  nodeTypedValue: unknown;
}

interface XmlDomDocument {
  createElement(tag: string): XmlDomElement;
}

interface XmlHttpObject {
  open(method: string, url: string, async: boolean): void;
  send(body?: string): void;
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
declare function __wshWriteFileBase64(path: string, b64: string, append: boolean): boolean;

function hasWshRuntime(): boolean {
  return typeof WScript !== 'undefined' && typeof ActiveXObject !== 'undefined';
}

function getFso(): FileSystemObject {
  return new ActiveXObject('Scripting.FileSystemObject') as FileSystemObject;
}

function ensureWinFolderTree(fso: FileSystemObject, absRoot: string, cleanRelFolder: string): string {
  if (!cleanRelFolder) return absRoot;
  var sep = absRoot.indexOf('/') >= 0 && absRoot.indexOf('\\') < 0 ? '/' : '\\';
  var parts = cleanRelFolder.split('/');
  var cur = absRoot.replace(/[\\/]+$/, '');
  for (var i = 0; i < parts.length; i++) {
    if (!parts[i]) continue;
    cur = cur + sep + parts[i];
    if (!fso.FolderExists(cur)) {
      fso.CreateFolder(cur);
    }
  }
  return cur;
}

function writeBase64WithActiveX(filePath: string, b64: string, append: boolean, fso: FileSystemObject): void {
  if (typeof __wshWriteFileBase64 === 'function') {
    if (!__wshWriteFileBase64(filePath, b64, append)) {
      throw new Error('Failed to write file via bridge: ' + filePath);
    }
    return;
  }
  var xml = new ActiveXObject('Microsoft.XMLDOM') as XmlDomDocument;
  var elem = xml.createElement('b64');
  elem.dataType = 'bin.base64';
  elem.text = b64 || '';
  var binBytes = elem.nodeTypedValue;

  var stream = new ActiveXObject('ADODB.Stream') as AdodbStream;
  stream.Type = 1;
  stream.Open();
  if (append && fso.FileExists(filePath)) {
    stream.LoadFromFile(filePath);
    stream.Position = Number(stream.Size) || 0;
  }
  if (b64 && b64.length > 0) {
    stream.Write(binBytes);
  }
  stream.SaveToFile(filePath, 2);
  stream.Close();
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

  function scanFolders(target?: string): string[] {
    var base = target ? fso.GetAbsolutePathName(target) : absRoot;
    var folders: string[] = [];
    if (!fso.FolderExists(base)) return folders;

    function visitDirs(folderPath: string, relPrefix: string): void {
      var folder = fso.GetFolder(folderPath);
      var subEnum = new Enumerator(folder.SubFolders);
      while (!subEnum.atEnd()) {
        var sub = subEnum.item() as FsoFolder;
        subEnum.moveNext();
        var sname = String(sub.Name);
        if (!sname || sname.charAt(0) === '.') continue;
        var nextPrefix = relPrefix ? relPrefix + '/' + sname : sname;
        folders.push(nextPrefix);
        visitDirs(String(sub.Path), nextPrefix);
      }
    }

    visitDirs(base, '');
    folders.sort(compareSharedNames);
    return folders;
  }

  function writeChunk(relFolder: string, fileName: string, bodyBase64: string, append: boolean): WriteChunkResult {
    var cleanFolder = sanitizeRelPath(relFolder);
    var targetDir = ensureWinFolderTree(fso, absRoot, cleanFolder);
    var sep = targetDir.indexOf('/') >= 0 && targetDir.indexOf('\\') < 0 ? '/' : '\\';
    var safeName = sanitizeUploadFileName(fileName);
    var finalName = append
      ? safeName
      : nextCollisionFreeName(safeName, function (candidate: string) {
          return fso.FileExists(targetDir.replace(/[\\/]+$/, '') + sep + candidate);
        });
    var destFull = targetDir.replace(/[\\/]+$/, '') + sep + finalName;
    writeBase64WithActiveX(destFull, bodyBase64, append, fso);
    return {
      fileName: finalName,
      relPath: cleanFolder ? cleanFolder + '/' + finalName : finalName
    };
  }

  function mkdirRel(relFolder: string): string {
    var cleanFolder = sanitizeRelPath(relFolder);
    if (!cleanFolder) throw new Error('Invalid folder name');
    ensureWinFolderTree(fso, absRoot, cleanFolder);
    return cleanFolder;
  }

  function removeItem(item: SharedItem): boolean {
    var normRoot = absRoot.replace(/\\/g, '/').replace(/\/+$/, '').toLowerCase() + '/';
    var normFull = String(item.full || '').replace(/\\/g, '/').toLowerCase();
    if (!startsWithStr(normFull, normRoot)) return false;
    if (!fso.FileExists(item.full)) return false;
    fso.DeleteFile(item.full, true);
    return true;
  }

  return {
    list: scan,
    listFolders: scanFolders,
    title: function () {
      return title;
    },
    rootDir: function () {
      return absRoot;
    },
    hasArchive: function () {
      return false;
    },
    canWrite: function () {
      return true;
    },
    writeFileChunk: writeChunk,
    createFolder: mkdirRel,
    deleteItem: removeItem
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

export function stopWshBackgroundShare(port: number): void {
  if (!hasWshRuntime()) return;
  try {
    var xhr = new ActiveXObject('MSXML2.ServerXMLHTTP.6.0') as XmlHttpObject;
    xhr.open('GET', 'http://127.0.0.1:' + String(port) + '/api/stop', false);
    xhr.send('');
  } catch (e) {
    // Ignore when no previous background server is listening on port
  }
}

function psQuote(value: string): string {
  return "'" + String(value || '').replace(/'/g, "''") + "'";
}

function buildPowerShellHttpScript(
  workDir: string,
  rootDir: string,
  shareTitle: string,
  lanIp: string,
  preferredPort: number
): string {
  var lines = [
    '$ErrorActionPreference = "Stop"',
    '$workDir = ' + psQuote(workDir),
    '$errFile = Join-Path $workDir "error.txt"',
    'try {',
    'Add-Type -AssemblyName System.Web',
    '$rootDir = (Resolve-Path -LiteralPath ' + psQuote(rootDir) + ').Path',
    '$shareTitle = ' + psQuote(shareTitle),
    '$lanIp = ' + psQuote(lanIp),
    'if (-not $lanIp -or $lanIp -eq "127.0.0.1") {',
    '  try {',
    '    $fallbackIp = ""',
    '    foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {',
    '      if ($ni.OperationalStatus -ne "Up" -or $ni.NetworkInterfaceType -eq "Loopback") { continue }',
    '      $ipProps = $ni.GetIPProperties()',
    '      $hasGw = ($ipProps.GatewayAddresses | Where-Object { $_.Address.AddressFamily -eq "InterNetwork" -and $_.Address.ToString() -ne "0.0.0.0" }).Count -gt 0',
    '      foreach ($ua in $ipProps.UnicastAddresses) {',
    '        if ($ua.Address.AddressFamily -ne "InterNetwork") { continue }',
    '        $addr = $ua.Address.ToString()',
    '        if ($addr -match "^(192\\.168\\.|10\\.|172\\.(1[6-9]|2[0-9]|3[01])\\.)") {',
    '          if ($hasGw) { $lanIp = $addr; break }',
    '          if (-not $fallbackIp) { $fallbackIp = $addr }',
    '        }',
    '      }',
    '      if ($lanIp -and $lanIp -ne "127.0.0.1") { break }',
    '    }',
    '    if ((-not $lanIp -or $lanIp -eq "127.0.0.1") -and $fallbackIp) { $lanIp = $fallbackIp }',
    '  } catch {}',
    '}',
    '$templateFile = Join-Path $workDir "template.html"',
    '$readyFile = Join-Path $workDir "ready.txt"',
    '$templateText = [System.IO.File]::ReadAllText($templateFile, [System.Text.Encoding]::UTF8)',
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
    '$shareUrl = "http://${lanIp}:${boundPort}/"',
    '[System.IO.File]::WriteAllText($readyFile, "${boundPort}|${lanIp}", [System.Text.Encoding]::ASCII)',
    '$script:fileMap = @{}',
    'function Get-MimeType([string]$name) {',
    '  $ext = [System.IO.Path]::GetExtension($name).ToLowerInvariant()',
    '  switch ($ext) {',
    '    ".jpg" { return "image/jpeg" } ".jpeg" { return "image/jpeg" } ".png" { return "image/png" }',
    '    ".gif" { return "image/gif" } ".webp" { return "image/webp" } ".avif" { return "image/avif" }',
    '    ".bmp" { return "image/bmp" } ".tif" { return "image/tiff" } ".tiff" { return "image/tiff" }',
    '    ".svg" { return "image/svg+xml" } ".mp4" { return "video/mp4" } ".m4v" { return "video/mp4" }',
    '    ".mov" { return "video/quicktime" } ".webm" { return "video/webm" } ".mp3" { return "audio/mpeg" }',
    '    ".m4a" { return "audio/mp4" } ".wav" { return "audio/wav" } ".pdf" { return "application/pdf" }',
    '    ".txt" { return "text/plain; charset=utf-8" } ".md" { return "text/plain; charset=utf-8" }',
    '    ".json" { return "application/json; charset=utf-8" } ".zip" { return "application/zip" }',
    '    default { return "application/octet-stream" }',
    '  }',
    '}',
    'function Test-IsImage([string]$name) {',
    '  $ext = [System.IO.Path]::GetExtension($name).ToLowerInvariant()',
    '  return @(".jpg",".jpeg",".png",".gif",".webp",".avif",".bmp",".tif",".tiff") -contains $ext',
    '}',
    'function Get-MediaKind([string]$name) {',
    '  if (Test-IsImage $name) { return "image" }',
    '  $ext = [System.IO.Path]::GetExtension($name).ToLowerInvariant()',
    '  if (@(".mp4",".mov",".m4v",".avi",".mkv",".webm") -contains $ext) { return "video" }',
    '  return "file"',
    '}',
    'function Get-ContentDisp([string]$fileName, [string]$disp) {',
    '  $ext = [System.IO.Path]::GetExtension($fileName)',
    '  $stem = if ($ext) { $fileName.Substring(0, $fileName.Length - $ext.Length) } else { $fileName }',
    '  $ascii = ($stem -replace "[^A-Za-z0-9._-]", "_")',
    '  if (-not $ascii) { $ascii = "file" }',
    '  $cleanExt = ($ext -replace "[^A-Za-z0-9.]", "")',
    '  $utf8 = [System.Uri]::EscapeDataString($fileName).Replace("\'", "%27")',
    '  return "${disp}; filename=`"${ascii}${cleanExt}`"; filename*=UTF-8\'\'${utf8}"',
    '}',
    'function Clean-RelFolder([string]$raw) {',
    '  if ([string]::IsNullOrWhiteSpace($raw)) { return "" }',
    '  $norm = $raw.Replace("\\", "/")',
    '  $segs = New-Object System.Collections.Generic.List[string]',
    '  foreach ($p in $norm.Split("/")) {',
    '    $s = ($p.Trim() -replace "[<>:`"|?*\\x00-\\x1f]", "_").TrimEnd(".", " ")',
    '    if (-not $s -or $s -eq "." -or $s -eq ".." -or $s.StartsWith(".")) { continue }',
    '    $segs.Add($s)',
    '  }',
    '  return ($segs -join "/")',
    '}',
    'function Clean-FileName([string]$raw) {',
    '  $base = [System.IO.Path]::GetFileName(($raw -replace "\\\\", "/"))',
    '  $s = ($base.Trim() -replace "[<>:`"/\\\\|?*\\x00-\\x1f]", "_").TrimStart(".").TrimEnd(".", " ")',
    '  if (-not $s -or $s -eq "." -or $s -eq "..") { return "upload.bin" }',
    '  return $s',
    '}',
    'function Refresh-Catalog() {',
    '  $sha = [System.Security.Cryptography.SHA256]::Create()',
    '  $nextMap = @{}',
    '  $dtos = New-Object System.Collections.Generic.List[object]',
    '  $folders = New-Object System.Collections.Generic.List[string]',
    '  $totalSize = [int64]0',
    '  $rootLen = $rootDir.TrimEnd("\\").Length + 1',
    '  if (Test-Path -LiteralPath $rootDir) {',
    '    foreach ($d in (Get-ChildItem -LiteralPath $rootDir -Directory -Recurse -ErrorAction SilentlyContinue)) {',
    '      $relD = $d.FullName.Substring($rootLen).Replace("\\", "/")',
    '      if ($relD.Split("/") | Where-Object { $_.StartsWith(".") }) { continue }',
    '      $folders.Add($relD)',
    '    }',
    '    foreach ($f in (Get-ChildItem -LiteralPath $rootDir -File -Recurse -ErrorAction SilentlyContinue | Sort-Object FullName)) {',
    '      $rel = $f.FullName.Substring($rootLen).Replace("\\", "/")',
    '      if ($rel.Split("/") | Where-Object { $_.StartsWith(".") }) { continue }',
    '      $mtimeMs = [int64]([DateTimeOffset]$f.LastWriteTimeUtc).ToUnixTimeMilliseconds()',
    '      $hashBytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("$rel|$($f.Length)|$mtimeMs"))',
    '      $id = ([System.BitConverter]::ToString($hashBytes).Replace("-", "").ToLowerInvariant()).Substring(0, 24)',
    '      $slashIdx = $rel.LastIndexOf("/")',
    '      $folder = if ($slashIdx -gt 0) { $rel.Substring(0, $slashIdx) } else { "." }',
    '      $isImg = Test-IsImage $f.Name',
    '      $mime = Get-MimeType $f.Name',
    '      $kind = Get-MediaKind $f.Name',
    '      $totalSize += $f.Length',
    '      $nextMap[$id] = @{ id=$id; full=$f.FullName; name=$rel; fileName=$f.Name; size=$f.Length; mime=$mime; isImage=$isImg; disp=(Get-ContentDisp $f.Name "attachment"); inlineDisp=(Get-ContentDisp $f.Name "inline") }',
    '      $dtos.Add([ordered]@{ id=$id; name=$rel; fileName=$f.Name; folder=$folder; size=$f.Length; mtimeMs=$mtimeMs; mime=$mime; kind=$kind; isImage=$isImg; url="view/$id"; thumbUrl=$(if ($isImg) { "thumb/$id" } else { "" }); downloadUrl="original/$id" })',
    '    }',
    '  }',
    '  $sha.Dispose()',
    '  $script:fileMap = $nextMap',
    '  return [ordered]@{ title=$shareTitle; shareUrl=$shareUrl; totalCount=$dtos.Count; totalSize=$totalSize; hasZip=$false; canWrite=$true; host="wsh"; folders=@($folders); files=@($dtos) }',
    '}',
    'function Escape-InlineJson([string]$json) {',
    '  return $json.Replace("<", "\\u003c").Replace(">", "\\u003e").Replace("&", "\\u0026")',
    '}',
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
    'function Read-HttpHeaders($stream) {',
    '  $ms = New-Object System.IO.MemoryStream',
    '  $state = 0',
    '  while ($ms.Length -lt 65536) {',
    '    $b = $stream.ReadByte()',
    '    if ($b -lt 0) { break }',
    '    $ms.WriteByte([byte]$b)',
    '    if ($state -eq 0 -and $b -eq 13) { $state = 1 }',
    '    elseif ($state -eq 1 -and $b -eq 10) { $state = 2 }',
    '    elseif ($state -eq 2 -and $b -eq 13) { $state = 3 }',
    '    elseif ($state -eq 3 -and $b -eq 10) { break }',
    '    else { $state = if ($b -eq 13) { 1 } else { 0 } }',
    '  }',
    '  return [System.Text.Encoding]::ASCII.GetString($ms.ToArray())',
    '}',
    '$running = $true',
    'while ($running) {',
    '  $client = $listener.AcceptTcpClient()',
    '  try {',
    '    $stream = $client.GetStream()',
    '    $rawHdr = Read-HttpHeaders $stream',
    '    if ([string]::IsNullOrWhiteSpace($rawHdr)) { continue }',
    '    $lines = $rawHdr -split "`r`n"',
    '    $parts = $lines[0].Split(" ")',
    '    if ($parts.Length -lt 2) { continue }',
    '    $method = $parts[0].ToUpperInvariant()',
    '    $rawUrl = $parts[1]',
    '    $qIdx = $rawUrl.IndexOf("?")',
    '    $rawPath = if ($qIdx -ge 0) { $rawUrl.Substring(0, $qIdx) } else { $rawUrl }',
    '    $queryStr = if ($qIdx -ge 0) { $rawUrl.Substring($qIdx + 1) } else { "" }',
    '    $headers = @{}',
    '    for ($hi = 1; $hi -lt $lines.Length; $hi++) {',
    '      $cIdx = $lines[$hi].IndexOf(":")',
    '      if ($cIdx -gt 0) { $headers[$lines[$hi].Substring(0, $cIdx).Trim().ToLowerInvariant()] = $lines[$hi].Substring($cIdx + 1).Trim() }',
    '    }',
    '    $qs = [System.Web.HttpUtility]::ParseQueryString($queryStr, [System.Text.Encoding]::UTF8)',
    '    if ($method -eq "POST") {',
    '      $cl = if ($headers.ContainsKey("content-length")) { [int64]$headers["content-length"] } else { [int64]0 }',
    '      if ($rawPath -eq "/api/upload") {',
    '        $relFolder = Clean-RelFolder $qs["folder"]',
    '        $safeName = Clean-FileName $qs["name"]',
    '        $isAppend = ($qs["append"] -eq "1")',
    '        $targetDir = if ($relFolder) { Join-Path $rootDir ($relFolder.Replace("/", "\\")) } else { $rootDir }',
    '        if (-not (Test-Path -LiteralPath $targetDir)) { [void](New-Item -ItemType Directory -Path $targetDir -Force) }',
    '        $finalName = $safeName',
    '        if (-not $isAppend -and (Test-Path -LiteralPath (Join-Path $targetDir $finalName))) {',
    '          $ext = [System.IO.Path]::GetExtension($safeName)',
    '          $stem = if ($ext) { $safeName.Substring(0, $safeName.Length - $ext.Length) } else { $safeName }',
    '          for ($ci = 1; $ci -le 9999; $ci++) {',
    '            $cand = "${stem}_${ci}${ext}"',
    '            if (-not (Test-Path -LiteralPath (Join-Path $targetDir $cand))) { $finalName = $cand; break }',
    '          }',
    '        }',
    '        $destPath = Join-Path $targetDir $finalName',
    '        $fmode = if ($isAppend) { [System.IO.FileMode]::Append } else { [System.IO.FileMode]::Create }',
    '        $fsOut = New-Object System.IO.FileStream($destPath, $fmode, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)',
    '        try {',
    '          $buf = New-Object byte[] 65536',
    '          $rem = $cl',
    '          while ($rem -gt 0) {',
    '            $toRead = if ($rem -gt 65536) { 65536 } else { [int]$rem }',
    '            $n = $stream.Read($buf, 0, $toRead)',
    '            if ($n -le 0) { break }',
    '            $fsOut.Write($buf, 0, $n)',
    '            $rem -= $n',
    '          }',
    '        } finally { $fsOut.Dispose() }',
    '        $relOut = if ($relFolder) { "$relFolder/$finalName" } else { $finalName }',
    '        $respJson = (@{ ok=$true; fileName=$finalName; relPath=$relOut } | ConvertTo-Json -Compress)',
    '        Send-Bytes $stream "200 OK" "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes($respJson)) $null',
    '        continue',
    '      }',
    '      if ($rawPath -eq "/api/mkdir") {',
    '        $relFolder = Clean-RelFolder $qs["folder"]',
    '        if (-not $relFolder) {',
    '          Send-Bytes $stream "400 Bad Request" "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("{`"ok`":false}")) $null',
    '          continue',
    '        }',
    '        $targetDir = Join-Path $rootDir ($relFolder.Replace("/", "\\"))',
    '        [void](New-Item -ItemType Directory -Path $targetDir -Force)',
    '        $respJson = (@{ ok=$true; folder=$relFolder } | ConvertTo-Json -Compress)',
    '        Send-Bytes $stream "200 OK" "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes($respJson)) $null',
    '        continue',
    '      }',
    '      if ($rawPath -eq "/api/delete") {',
    '        $delId = [string]$qs["id"]',
    '        if (-not $script:fileMap.ContainsKey($delId)) { [void](Refresh-Catalog) }',
    '        if (-not $script:fileMap.ContainsKey($delId)) {',
    '          Send-Bytes $stream "404 Not Found" "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("{`"ok`":false}")) $null',
    '          continue',
    '        }',
    '        $entry = $script:fileMap[$delId]',
    '        if (Test-Path -LiteralPath $entry.full) { Remove-Item -LiteralPath $entry.full -Force }',
    '        $respJson = (@{ ok=$true; deleted=$entry.name } | ConvertTo-Json -Compress)',
    '        Send-Bytes $stream "200 OK" "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes($respJson)) $null',
    '        continue',
    '      }',
    '      Send-Bytes $stream "405 Method Not Allowed" "text/plain; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("Method Not Allowed")) $null',
    '      continue',
    '    }',
    '    if ($method -ne "GET" -and $method -ne "HEAD") {',
    '      Send-Bytes $stream "405 Method Not Allowed" "text/plain; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("Method Not Allowed")) $null',
    '      continue',
    '    }',
    '    if ($rawPath -eq "/" -or $rawPath -eq "/index.html") {',
    '      $payload = Refresh-Catalog',
    '      $metaObj = [ordered]@{ title=$payload.title; shareUrl=$payload.shareUrl; totalCount=$payload.totalCount; totalSize=$payload.totalSize; hasZip=$false; canWrite=$true; host="wsh"; folders=$payload.folders }',
    '      $metaJson = Escape-InlineJson ($metaObj | ConvertTo-Json -Compress -Depth 5)',
    '      $listJson = if ($payload.files.Count -eq 0) { "[]" } elseif ($payload.files.Count -eq 1) { "[" + (Escape-InlineJson ($payload.files[0] | ConvertTo-Json -Compress -Depth 5)) + "]" } else { Escape-InlineJson ($payload.files | ConvertTo-Json -Compress -Depth 5) }',
    '      $safeTitle = [System.Web.HttpUtility]::HtmlEncode($shareTitle)',
    '      $safeUrl = [System.Web.HttpUtility]::HtmlEncode($shareUrl)',
    '      $html = $templateText.Replace("@@TITLE@@", $safeTitle).Replace("@@SHARE_URL@@", $safeUrl).Replace("@@META@@", $metaJson).Replace("@@LIST@@", $listJson)',
    '      $bytes = if ($method -eq "HEAD") { [byte[]]@() } else { [System.Text.Encoding]::UTF8.GetBytes($html) }',
    '      Send-Bytes $stream "200 OK" "text/html; charset=utf-8" $bytes $null',
    '      continue',
    '    }',
    '    if ($rawPath -eq "/api/files") {',
    '      $payload = Refresh-Catalog',
    '      $json = ($payload | ConvertTo-Json -Compress -Depth 6)',
    '      $bytes = if ($method -eq "HEAD") { [byte[]]@() } else { [System.Text.Encoding]::UTF8.GetBytes($json) }',
    '      Send-Bytes $stream "200 OK" "application/json; charset=utf-8" $bytes $null',
    '      continue',
    '    }',
    '    if ($rawPath -eq "/api/health") {',
    '      $bytes = if ($method -eq "HEAD") { [byte[]]@() } else { [System.Text.Encoding]::UTF8.GetBytes("{`"ok`":true,`"read`":true,`"write`":true}") }',
    '      Send-Bytes $stream "200 OK" "application/json; charset=utf-8" $bytes $null',
    '      continue',
    '    }',
    '    if ($rawPath -eq "/api/stop") {',
    '      $running = $false',
    '      Send-Bytes $stream "200 OK" "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("{`"stopped`":true}")) $null',
    '      continue',
    '    }',
    '    if ($rawPath -match "^/(thumb|view|original|download)/([0-9a-fA-F]{24})$") {',
    '      $mode = $matches[1]',
    '      $id = $matches[2].ToLowerInvariant()',
    '      if (-not $script:fileMap.ContainsKey($id)) { [void](Refresh-Catalog) }',
    '      $item = $script:fileMap[$id]',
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
    '      $disp = if ($isDl) { [string]$item.disp } else { [string]$item.inlineDisp }',
    '      $fi = New-Object System.IO.FileInfo($item.full)',
    '      $sb = New-Object System.Text.StringBuilder',
    '      [void]$sb.Append("HTTP/1.1 200 OK`r`n")',
    '      [void]$sb.Append("Content-Type: $ctype`r`n")',
    '      [void]$sb.Append("Content-Length: $($fi.Length)`r`n")',
    '      [void]$sb.Append("Content-Disposition: $disp`r`n")',
    '      [void]$sb.Append("Accept-Ranges: bytes`r`n")',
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
    '$listener.Stop()',
    '} catch {',
    '  try { [System.IO.File]::WriteAllText($errFile, $_.Exception.ToString(), [System.Text.Encoding]::UTF8) } catch {}',
    '  throw',
    '}'
  ];
  return lines.join('\r\n');
}

export function startWshBackgroundShare(
  catalog: CatalogPort,
  preferredPort: number,
  browser: BrowserLaunchPort
): { url: string; port: number; count: number } {
  stopWshBackgroundShare(preferredPort);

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

  var readyFile = workDir + '\\ready.txt';
  var errFile = workDir + '\\error.txt';
  var ps1File = workDir + '\\server.ps1';
  var templateFile = workDir + '\\template.html';

  writeUtf8NoBom(templateFile, getEmbeddedIndexTemplate());
  writeUtf8WithBom(
    ps1File,
    buildPowerShellHttpScript(workDir, catalog.rootDir(), catalog.title(), lanIp, preferredPort)
  );

  var cmd =
    'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + ps1File + '"';
  shell.Run(cmd, 0, false);

  var boundPort = 0;
  var activeIp = lanIp;
  var waited = 0;
  while (waited < 8000) {
    if (fso.FileExists(errFile)) {
      var ef = fso.OpenTextFile(errFile, 1, false);
      var errMsg = ef.ReadAll();
      ef.Close();
      browser.report('LAN HTTP server failed to start:\n' + errMsg);
      return { url: '', port: 0, count: 0 };
    }
    if (fso.FileExists(readyFile)) {
      var rf = fso.OpenTextFile(readyFile, 1, false);
      var txt = rf.ReadAll().replace(/^\s+|\s+$/g, '');
      rf.Close();
      if (txt) {
        var parts = txt.split('|');
        var parsed = Number(parts[0]);
        if (parsed > 0) {
          boundPort = parsed;
          if (parts.length > 1 && parts[1]) {
            activeIp = parts[1];
          }
          break;
        }
      }
    }
    WScript.Sleep(100);
    waited += 100;
  }

  if (boundPort <= 0) {
    browser.report('LAN HTTP server did not start within 8 seconds. Check ' + ps1File);
    return { url: '', port: 0, count: 0 };
  }

  var finalUrl = 'http://' + activeIp + ':' + String(boundPort) + '/';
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
  var trimmed = String(rawArg || '').replace(/^\s+|\s+$/g, '').replace(/^"+|"+$/g, '').replace(/\s+$/g, '');
  if (!trimmed) return '';
  if (!hasWshRuntime()) return trimmed;
  var fso = getFso();
  if (fso.FolderExists(trimmed)) return fso.GetAbsolutePathName(trimmed);
  if (fso.FileExists(trimmed)) return fso.GetParentFolderName(fso.GetAbsolutePathName(trimmed));
  return '';
}
