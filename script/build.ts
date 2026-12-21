import { build } from 'esbuild';
import ts from 'typescript';
import babel from '@babel/core';
import type { PluginObj } from '@babel/core';
import { parse } from 'acorn';
import { mkdir, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = fileURLToPath(new URL('..', import.meta.url));

/**
 * Reference: rarnhe/faci-not-fancy Babel IE6 target and reserved-word / regex lowering.
 * esbuild links TypeScript modules; Babel lowers the entire host bundle, including
 * generated helpers and the legacy compatibility preamble, to pure ASCII ES3.
 */
export function lowerClassicJScript(source: string): { code: string; regexes: [string, string][] } {
  const regexes: [string, string][] = [];
  const legacyRegex = (): PluginObj => ({
    visitor: {
      RegExpLiteral: {
        exit(nodePath) {
          const { pattern, flags } = nodePath.node;
          if (/[^gim]/.test(flags) || /\(\?<|\\[pP]\{/.test(pattern)) {
            throw new Error('Unsupported classic JScript regular expression: ' + pattern);
          }
          regexes.push([pattern, flags]);
          nodePath.replaceWith(
            babel.types.newExpression(babel.types.identifier('RegExp'), [
              babel.types.stringLiteral(pattern),
              babel.types.stringLiteral(flags)
            ])
          );
        }
      }
    }
  });

  const result = babel.transformSync(source, {
    babelrc: false,
    configFile: false,
    sourceType: 'script',
    comments: false,
    compact: false,
    presets: [['@babel/preset-env', { targets: { ie: '6' }, modules: false, loose: true, useBuiltIns: false }]],
    plugins: [
      legacyRegex,
      '@babel/plugin-transform-property-literals',
      '@babel/plugin-transform-member-expression-literals',
      '@babel/plugin-transform-reserved-words'
    ],
    generatorOpts: { jsescOption: { minimal: false } }
  });

  if (!result?.code) {
    throw new Error('Babel classic JScript output missing');
  }

  const code = result.code.replace(/[^\x00-\x7f]/g, c => '\\u' + c.charCodeAt(0).toString(16).padStart(4, '0'));
  return { code, regexes };
}

export function validateClassicJScript(code: string): void {
  if (/[^\x00-\x7f]/.test(code)) {
    throw new Error('Classic JScript must be pure ASCII');
  }
  const ast = parse(code, { ecmaVersion: 3, sourceType: 'script', allowReserved: false });
  const visit = (value: unknown): void => {
    if (!value || typeof value !== 'object') return;
    if (Array.isArray(value)) {
      value.forEach(visit);
      return;
    }
    const n = value as Record<string, unknown>;
    if (n.type === 'Literal' && n.regex) {
      throw new Error('Unconverted JScript regex literal');
    }
    for (const key of Object.keys(n)) {
      visit(n[key]);
    }
  };
  visit(ast);
}

export function embedBase64(name: string, value: string | Uint8Array): string {
  const encoded = (typeof value === 'string' ? Buffer.from(value, 'utf8') : Buffer.from(value)).toString('base64');
  const chunks: string[] = [];
  for (let i = 0; i < encoded.length; i += 4096) {
    chunks.push(JSON.stringify(encoded.slice(i, i + 4096)));
  }
  return 'var ' + name + '=[\n' + chunks.join(',\n') + '\n].join("");\n';
}

function validateHtmlInlineScriptsEs5(html: string): void {
  const scriptRegex = /<script\b[^>]*>([\s\S]*?)<\/script>/gi;
  let match: RegExpExecArray | null;
  let count = 0;
  while ((match = scriptRegex.exec(html)) !== null) {
    count++;
    parse(match[1], { ecmaVersion: 5, sourceType: 'script' });
  }
  if (count === 0) {
    throw new Error('Expected inline ES5 <script> in assets/index.html');
  }
}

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

async function writeWindowsRegistryFiles(projectRoot: string, distDir: string): Promise<void> {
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

export async function buildRelease(options: { projectRoot?: string; outputDir?: string } = {}): Promise<void> {
  const projectRoot = options.projectRoot ?? ROOT;
  const distDir = options.outputDir ?? path.join(projectRoot, 'dist');
  await mkdir(distDir, { recursive: true });

  // Ensure dist/ has zero subdirectories and no obsolete Node/legacy .js outputs
  const existing = await readdir(distDir, { withFileTypes: true });
  for (const entry of existing) {
    const full = path.join(distDir, entry.name);
    if (entry.isDirectory()) {
      await rm(full, { recursive: true, force: true });
      continue;
    }
    if (entry.name.endsWith('.js') && entry.name !== 'transfer_ios7.js' && entry.name !== 'transfer_cscript.js') {
      await rm(full, { force: true });
      continue;
    }
    if (entry.name === 'iPadGallery.ipa') {
      await rm(full, { force: true });
    }
  }

  const indexHtmlPath = path.join(projectRoot, 'assets/index.html');
  const htmlBytes = await readFile(indexHtmlPath);
  if (!htmlBytes.length || htmlBytes.length > 4 * 1024 * 1024) {
    throw new Error('Invalid embedded assets/index.html size');
  }
  validateHtmlInlineScriptsEs5(htmlBytes.toString('utf8'));

  const payload = embedBase64('transferHtmlBase64', htmlBytes);
  const define = { __TRANSFER_HTML_BASE64__: 'transferHtmlBase64' };
  const tsEs5Plugin = {
    name: 'ts-es5-transpile',
    setup(api: any) {
      api.onLoad({ filter: /\.ts$/ }, async (args: { path: string }) => ({
        contents: ts.transpileModule(await readFile(args.path, 'utf8'), {
          compilerOptions: {
            target: ts.ScriptTarget.ES5,
            module: ts.ModuleKind.ESNext
          }
        }).outputText,
        loader: 'js'
      }));
    }
  };

  const common = {
    absWorkingDir: projectRoot,
    bundle: true,
    platform: 'neutral' as const,
    format: 'iife' as const,
    mainFields: ['module', 'main'],
    legalComments: 'none' as const,
    define,
    plugins: [tsEs5Plugin]
  };

  // 1. Single-file iOS 7 JavaScriptCore ES5.1 bundle (dist/transfer_ios7.js)
  const ios7Linked = await build({
    ...common,
    entryPoints: ['src/host/ios7.ts'],
    write: false,
    target: 'es5'
  });
  const ios7Lowered = babel.transformSync(ios7Linked.outputFiles[0].text, {
    babelrc: false,
    configFile: false,
    sourceType: 'script',
    comments: false,
    compact: false,
    presets: [['@babel/preset-env', { targets: { ie: '9' }, modules: false, loose: true, useBuiltIns: false }]]
  });
  if (!ios7Lowered?.code) {
    throw new Error('Babel iOS 7 ES5 output missing');
  }
  const ios7Code = '/* iOS 7 JavaScriptCore ES5.1 single-file bundle */\n' + payload + ios7Lowered.code + '\n';
  parse(ios7Code, { ecmaVersion: 5, sourceType: 'script' });
  await writeFile(path.join(distDir, 'transfer_ios7.js'), ios7Code, 'utf8');

  // 2. Single-file Windows Script Host (cscript / wscript) pure ASCII ES3 bundle (dist/transfer_cscript.js)
  const legacy = await readFile(path.join(projectRoot, 'src/host/wsh_legacy.js'), 'utf8');
  const wshLinked = await build({
    ...common,
    entryPoints: ['src/host/wsh.ts'],
    write: false,
    target: 'es5',
    charset: 'ascii'
  });
  const lowered = lowerClassicJScript(legacy + '\n' + wshLinked.outputFiles[0].text);
  const patterns = JSON.stringify(lowered.regexes).replace(
    /[^\x00-\x7f]/g,
    c => '\\u' + c.charCodeAt(0).toString(16).padStart(4, '0')
  );
  const probe = '(function(){var p=' + patterns + ';for(var i=0;i<p.length;i++)new RegExp(p[i][0],p[i][1]);})();\n';
  const cscript = '/* Classic JScript / ASCII, ES3 checked */\n' + probe + payload + lowered.code + '\n';
  validateClassicJScript(cscript);
  await writeFile(path.join(distDir, 'transfer_cscript.js'), cscript.replace(/\r?\n/g, '\r\n'), 'ascii');

  // 3. Flat Windows 11 Explorer .reg files directly in dist/ (UTF-16LE with BOM)
  await writeWindowsRegistryFiles(projectRoot, distDir);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  buildRelease().catch(e => {
    console.error(e);
    process.exitCode = 1;
  });
}
