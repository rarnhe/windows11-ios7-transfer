import type { CatalogPort, SharedItem, WriteChunkResult } from '../port/file-port.ts';
import {
  describeFile,
  compareSharedNames,
  getBaseName,
  nextCollisionFreeName,
  sanitizeRelPath,
  sanitizeUploadFileName,
  startsWithStr
} from '../shared/media.ts';

interface FsoFile {
  Attributes?: number;
  Name: string;
  Path: string;
  Size: number;
  DateLastModified: unknown;
}

interface FsoFolder {
  Attributes?: number;
  Name: string;
  Path: string;
  Files: unknown;
  SubFolders: unknown;
}

interface FileSystemObject {
  GetTempName(): string;
  CreateTextFile(path: string, overwrite: boolean, unicode: boolean): { Write(data: string): void; Close(): void };
  FolderExists(path: string): boolean;
  FileExists(path: string): boolean;
  GetFile(path: string): FsoFile;
  GetFolder(path: string): FsoFolder;
  GetParentFolderName(path: string): string;
  GetAbsolutePathName(path: string): string;
  CreateFolder(path: string): void;
  CopyFile(source: string, destination: string, overwrite: boolean): void;
  MoveFile(source: string, destination: string): void;
  DeleteFolder(path: string): void;
  DeleteFile(path: string, force?: boolean): void;
  OpenTextFile(path: string, iomode?: number, create?: boolean, format?: number): { ReadAll(): string; Close(): void };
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

declare const WScript: {
  Arguments: unknown;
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
declare function __wshWriteFileBase64(path: string, b64: string, append: boolean): boolean;

function hasWshRuntime(): boolean {
  return typeof WScript !== 'undefined' && typeof ActiveXObject !== 'undefined';
}

export function getFso(): FileSystemObject {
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
    if (fso.FolderExists(cur) && (Number(fso.GetFolder(cur).Attributes) & 1024)) throw new Error("Invalid folder");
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
        if ((Number(file.Attributes) & 1024) || !fname || fname.charAt(0) === '.') continue;
        var rel = relPrefix ? relPrefix + '/' + fname : fname;
        var size = Number(file.Size) || 0;
        var mtimeMs = file.DateLastModified ? Number(new Date(file.DateLastModified as string).getTime()) || 0 : 0;
        items.push(describeFile(String(file.Path), rel, size, mtimeMs));
      }

      var subEnum = new Enumerator(folder.SubFolders);
      while (!subEnum.atEnd()) {
        var sub = subEnum.item() as FsoFolder;
        subEnum.moveNext();
        var sname = String(sub.Name);
        if ((Number(sub.Attributes) & 1024) || !sname || sname.charAt(0) === '.') continue;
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
        if ((Number(sub.Attributes) & 1024) || !sname || sname.charAt(0) === '.') continue;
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
    if (fso.FileExists(destFull) && (Number(fso.GetFile(destFull).Attributes) & 1024)) throw new Error('Invalid file');
    writeBase64WithActiveX(destFull, bodyBase64, append, fso);
    return {
      fileName: finalName,
      relPath: cleanFolder ? cleanFolder + '/' + finalName : finalName
    };
  }

  function commitUpload(
    relFolder: string,
    fileName: string,
    tempFilePath: string,
    append: boolean
  ): WriteChunkResult & { appendTargetPath?: string } {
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
    if (fso.FileExists(destFull) && (Number(fso.GetFile(destFull).Attributes) & 1024)) throw new Error('Invalid file');
    var relPath = cleanFolder ? cleanFolder + '/' + finalName : finalName;
    if (append) {
      return {
        fileName: finalName,
        relPath: relPath,
        appendTargetPath: destFull
      };
    }
    fso.MoveFile(tempFilePath, destFull);
    return {
      fileName: finalName,
      relPath: relPath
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
    commitUploadFile: commitUpload,
    createFolder: mkdirRel,
    deleteItem: removeItem
  };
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
