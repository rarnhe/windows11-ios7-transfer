import path from 'node:path';
import { writeFile } from 'node:fs/promises';

function toWindowsPath(projectRoot: string): string {
  if (process.env.TRANSFER_WINDOWS_ROOT) {
    return process.env.TRANSFER_WINDOWS_ROOT.replace(/\//g, '\\').replace(/\\+$/, '');
  }
  if (process.platform === 'win32') {
    return path.win32.resolve(projectRoot);
  }
  const wslMatch = /^\/mnt\/([a-zA-Z])\/(.*)$/.exec(projectRoot);
  if (wslMatch) {
    return `${wslMatch[1].toUpperCase()}:\\${wslMatch[2].replace(/\//g, '\\')}`;
  }
  return projectRoot.replace(/\//g, '\\');
}

function escapeRegString(value: string): string {
  return value.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}

function encodeRegUtf16LeWithBom(lines: string[]): Buffer {
  return Buffer.from('\uFEFF' + lines.join('\r\n'), 'utf16le');
}

export async function writeWindowsRegistryFiles(projectRoot: string, distDir: string): Promise<void> {
  const winRoot = toWindowsPath(projectRoot);
  const winWscriptExe = 'C:\\Windows\\System32\\wscript.exe';
  const winCscriptPath = `${winRoot}\\dist\\transfer_cscript.js`;

  // Trailing space inside "%V " prevents root drive paths like "D:\" from escaping the closing quote
  const folderCmdRaw = `"${winWscriptExe}" //nologo //E:JScript "${winCscriptPath}" "%V "`;
  const fileCmdRaw = `"${winWscriptExe}" //nologo //E:JScript "${winCscriptPath}" "%1"`;
  const stopCmdRaw = `"${winWscriptExe}" //nologo //E:JScript "${winCscriptPath}" "--stop"`;

  const shareTitle = '通过局域网共享此文件夹 (Win11 / iOS 7)';
  const stopTitle = '停止局域网文件夹共享 (Win11 / iOS 7)';
  const shareIcon = 'shell32.dll,3';
  const stopIcon = 'shell32.dll,219';

  const installLines = [
    'Windows Registry Editor Version 5.00',
    '',
    '; Windows 11 / 10 File Explorer Context Menu - LAN Folder Read/Write Share',
    `; Script: ${winCscriptPath}`,
    '; Covers: Folder, Folder Background, Library Background (Pictures/Documents), File (parent folder), and Drive.',
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\Directory\\shell\\Windows11Ios7Transfer]',
    `@="${escapeRegString(shareTitle)}"`,
    `"Icon"="${escapeRegString(shareIcon)}"`,
    '"Position"="Top"',
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\Directory\\shell\\Windows11Ios7Transfer\\command]',
    `@="${escapeRegString(folderCmdRaw)}"`,
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\Directory\\Background\\shell\\Windows11Ios7Transfer]',
    `@="${escapeRegString(shareTitle)}"`,
    `"Icon"="${escapeRegString(shareIcon)}"`,
    '"Position"="Top"',
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\Directory\\Background\\shell\\Windows11Ios7Transfer\\command]',
    `@="${escapeRegString(folderCmdRaw)}"`,
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\Directory\\Background\\shell\\Windows11Ios7TransferStop]',
    `@="${escapeRegString(stopTitle)}"`,
    `"Icon"="${escapeRegString(stopIcon)}"`,
    '"Position"="Top"',
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\Directory\\Background\\shell\\Windows11Ios7TransferStop\\command]',
    `@="${escapeRegString(stopCmdRaw)}"`,
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\LibraryFolder\\Background\\shell\\Windows11Ios7Transfer]',
    `@="${escapeRegString(shareTitle)}"`,
    `"Icon"="${escapeRegString(shareIcon)}"`,
    '"Position"="Top"',
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\LibraryFolder\\Background\\shell\\Windows11Ios7Transfer\\command]',
    `@="${escapeRegString(folderCmdRaw)}"`,
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\LibraryFolder\\Background\\shell\\Windows11Ios7TransferStop]',
    `@="${escapeRegString(stopTitle)}"`,
    `"Icon"="${escapeRegString(stopIcon)}"`,
    '"Position"="Top"',
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\LibraryFolder\\Background\\shell\\Windows11Ios7TransferStop\\command]',
    `@="${escapeRegString(stopCmdRaw)}"`,
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\*\\shell\\Windows11Ios7Transfer]',
    `@="${escapeRegString(shareTitle)}"`,
    `"Icon"="${escapeRegString(shareIcon)}"`,
    '"Position"="Top"',
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\*\\shell\\Windows11Ios7Transfer\\command]',
    `@="${escapeRegString(fileCmdRaw)}"`,
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\Drive\\shell\\Windows11Ios7Transfer]',
    `@="${escapeRegString(shareTitle)}"`,
    `"Icon"="${escapeRegString(shareIcon)}"`,
    '"Position"="Top"',
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\Drive\\shell\\Windows11Ios7Transfer\\command]',
    `@="${escapeRegString(folderCmdRaw)}"`,
    ''
  ];

  const uninstallLines = [
    'Windows Registry Editor Version 5.00',
    '',
    '; Remove Windows 11 / 10 File Explorer Context Menu - LAN Folder Read/Write Share',
    '',
    '[-HKEY_CURRENT_USER\\Software\\Classes\\Directory\\shell\\Windows11Ios7Transfer]',
    '',
    '[-HKEY_CURRENT_USER\\Software\\Classes\\Directory\\Background\\shell\\Windows11Ios7Transfer]',
    '',
    '[-HKEY_CURRENT_USER\\Software\\Classes\\Directory\\Background\\shell\\Windows11Ios7TransferStop]',
    '',
    '[-HKEY_CURRENT_USER\\Software\\Classes\\LibraryFolder\\Background\\shell\\Windows11Ios7Transfer]',
    '',
    '[-HKEY_CURRENT_USER\\Software\\Classes\\LibraryFolder\\Background\\shell\\Windows11Ios7TransferStop]',
    '',
    '[-HKEY_CURRENT_USER\\Software\\Classes\\*\\shell\\Windows11Ios7Transfer]',
    '',
    '[-HKEY_CURRENT_USER\\Software\\Classes\\Drive\\shell\\Windows11Ios7Transfer]',
    ''
  ];

  await writeFile(path.join(distDir, 'install-folder-share.reg'), encodeRegUtf16LeWithBom(installLines));
  await writeFile(path.join(distDir, 'uninstall-folder-share.reg'), encodeRegUtf16LeWithBom(uninstallLines));
}
