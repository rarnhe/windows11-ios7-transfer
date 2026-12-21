import fs from 'node:fs';
import path from 'node:path';
import { build } from 'esbuild';
import ts from 'typescript';
import { parse } from 'acorn';

const ES3_RESERVED_WORDS = new Set([
  // ES3 Keywords (ECMA-262 3rd Ed. 7.5.2)
  'break',
  'case',
  'catch',
  'continue',
  'default',
  'delete',
  'do',
  'else',
  'finally',
  'for',
  'function',
  'if',
  'in',
  'instanceof',
  'new',
  'return',
  'switch',
  'this',
  'throw',
  'try',
  'typeof',
  'var',
  'void',
  'while',
  'with',
  // ES3 FutureReservedWords (ECMA-262 3rd Ed. 7.5.3)
  'abstract',
  'boolean',
  'byte',
  'char',
  'class',
  'const',
  'debugger',
  'double',
  'enum',
  'export',
  'extends',
  'final',
  'float',
  'goto',
  'implements',
  'import',
  'int',
  'interface',
  'long',
  'native',
  'package',
  'private',
  'protected',
  'public',
  'short',
  'static',
  'super',
  'synchronized',
  'throws',
  'transient',
  'volatile',
  // Literals
  'null',
  'true',
  'false'
]);

const JSCRIPT_ES3_JSON_SHIM = [
  'if (typeof JSON === "undefined") {',
  '  JSON = {',
  '    stringify: function (val) {',
  '      function esc(s) {',
  '        var out = "\\"", i, c, hex;',
  '        for (i = 0; i < s.length; i++) {',
  '          c = s.charCodeAt(i);',
  '          if (c === 34) out += "\\\\\\"";',
  '          else if (c === 92) out += "\\\\\\\\";',
  '          else if (c === 8) out += "\\\\b";',
  '          else if (c === 9) out += "\\\\t";',
  '          else if (c === 10) out += "\\\\n";',
  '          else if (c === 12) out += "\\\\f";',
  '          else if (c === 13) out += "\\\\r";',
  '          else if (c < 32 || c > 126) {',
  '            hex = c.toString(16);',
  '            while (hex.length < 4) hex = "0" + hex;',
  '            out += "\\\\u" + hex;',
  '          } else out += s.charAt(i);',
  '        }',
  '        return out + "\\"";',
  '      }',
  '      if (val === null) return "null";',
  '      var t = typeof val;',
  '      if (t === "number") return isFinite(val) ? String(val) : "null";',
  '      if (t === "boolean") return val ? "true" : "false";',
  '      if (t === "string") return esc(val);',
  '      if (t === "object") {',
  '        var parts = [], i, k, v;',
  '        if (Object.prototype.toString.call(val) === "[object Array]") {',
  '          for (i = 0; i < val.length; i++) {',
  '            v = JSON.stringify(val[i]);',
  '            parts.push(typeof v === "undefined" ? "null" : v);',
  '          }',
  '          return "[" + parts.join(",") + "]";',
  '        }',
  '        for (k in val) {',
  '          if (Object.prototype.hasOwnProperty.call(val, k)) {',
  '            v = JSON.stringify(val[k]);',
  '            if (typeof v !== "undefined") parts.push(esc(k) + ":" + v);',
  '          }',
  '        }',
  '        return "{" + parts.join(",") + "}";',
  '      }',
  '      return undefined;',
  '    },',
  '    parse: function (text) {',
  '      var s = String(text);',
  '      return Function("return (" + s + ");")();',
  '    }',
  '  };',
  '}'
].join('\n');

interface TextEdit {
  start: number;
  end: number;
  replacement: string;
}

function escapeStringContentsToAscii(raw: string): string {
  let out = '';
  for (let i = 0; i < raw.length; i++) {
    const code = raw.charCodeAt(i);
    if (code > 0x7e) {
      out += '\\u' + code.toString(16).padStart(4, '0');
    } else {
      out += raw.charAt(i);
    }
  }
  return out;
}

function findTrailingCommaOffset(source: string, afterPos: number, beforeClosePos: number): number {
  for (let i = afterPos; i < beforeClosePos; i++) {
    const ch = source.charAt(i);
    if (ch === ',') {
      return i;
    }
  }
  return -1;
}

function lowerEs5ToStrictAsciiEs3(es5Source: string): string {
  const ast = parse(es5Source, { ecmaVersion: 5, sourceType: 'script' }) as any;
  const edits: TextEdit[] = [];

  function walk(node: any): void {
    if (!node || typeof node !== 'object') return;

    if (node.type === 'MemberExpression') {
      if (!node.computed && node.property && node.property.type === 'Identifier') {
        const propName: string = node.property.name;
        if (ES3_RESERVED_WORDS.has(propName)) {
          edits.push({
            start: node.object.end,
            end: node.end,
            replacement: `[${JSON.stringify(propName)}]`
          });
        }
      }
    } else if (node.type === 'Property') {
      if (node.kind === 'get' || node.kind === 'set') {
        throw new Error(`ES5 getter/setter property cannot be lowered to ES3 at offset ${node.start}`);
      }
      if (!node.computed && node.key && node.key.type === 'Identifier') {
        const keyName: string = node.key.name;
        if (ES3_RESERVED_WORDS.has(keyName)) {
          edits.push({
            start: node.key.start,
            end: node.key.end,
            replacement: JSON.stringify(keyName)
          });
        }
      }
    } else if (node.type === 'ObjectExpression') {
      const props: any[] = node.properties || [];
      if (props.length > 0) {
        const last = props[props.length - 1];
        const commaIdx = findTrailingCommaOffset(es5Source, last.end, node.end - 1);
        if (commaIdx !== -1) {
          edits.push({ start: commaIdx, end: commaIdx + 1, replacement: '' });
        }
      }
    } else if (node.type === 'ArrayExpression') {
      const els: any[] = node.elements || [];
      if (els.length > 0 && els[els.length - 1] !== null) {
        const last = els[els.length - 1];
        const commaIdx = findTrailingCommaOffset(es5Source, last.end, node.end - 1);
        if (commaIdx !== -1) {
          edits.push({ start: commaIdx, end: commaIdx + 1, replacement: '' });
        }
      }
    } else if (node.type === 'CallExpression' || node.type === 'NewExpression') {
      const args: any[] = node.arguments || [];
      if (args.length > 0 && es5Source.charAt(node.end - 1) === ')') {
        const last = args[args.length - 1];
        const commaIdx = findTrailingCommaOffset(es5Source, last.end, node.end - 1);
        if (commaIdx !== -1) {
          edits.push({ start: commaIdx, end: commaIdx + 1, replacement: '' });
        }
      }
    } else if (node.type === 'Literal') {
      const rawSlice = es5Source.slice(node.start, node.end);
      if (/[^\x00-\x7e]/.test(rawSlice)) {
        edits.push({
          start: node.start,
          end: node.end,
          replacement: escapeStringContentsToAscii(rawSlice)
        });
      }
    }

    for (const key of Object.keys(node)) {
      if (key === 'type' || key === 'start' || key === 'end') continue;
      const val = node[key];
      if (Array.isArray(val)) {
        for (const child of val) walk(child);
      } else if (val && typeof val === 'object' && typeof val.type === 'string') {
        walk(val);
      }
    }
  }

  walk(ast);

  edits.sort((a, b) => b.start - a.start || b.end - a.end);
  let out = es5Source;
  let lastStart = Infinity;
  for (const edit of edits) {
    if (edit.end > lastStart) {
      throw new Error(`Overlapping ES3 AST edit at [${edit.start}, ${edit.end}]`);
    }
    out = out.slice(0, edit.start) + edit.replacement + out.slice(edit.end);
    lastStart = edit.start;
  }

  if (/[^\x00-\x7f]/.test(out)) {
    out = escapeStringContentsToAscii(out);
  }
  return out;
}

function validateHtmlInlineScriptsEs5(filePath: string, html: string): void {
  const scriptRegex = /<script\b[^>]*>([\s\S]*?)<\/script>/gi;
  let match: RegExpExecArray | null;
  while ((match = scriptRegex.exec(html)) !== null) {
    parse(match[1], { ecmaVersion: 5, sourceType: 'script' });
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

function writeWindowsRegistryFiles(projectRoot: string, distDir: string): void {
  const regDir = path.join(distDir, 'reg');
  fs.mkdirSync(regDir, { recursive: true });

  const winRoot = toWindowsPath(projectRoot);
  const winCscriptPath = `${winRoot}\\dist\\transfer_cscript.js`;
  const folderCmdRaw = `wscript //nologo //E:JScript "${winCscriptPath}" "%1"`;
  const bgCmdRaw = `wscript //nologo //E:JScript "${winCscriptPath}" "%V"`;

  const installLines = [
    'Windows Registry Editor Version 5.00',
    '',
    '; Windows 11 / 10 Explorer Folder Context Menu - LAN Folder Share',
    `; Command: ${folderCmdRaw}`,
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\Directory\\shell\\Windows11Ios7Transfer]',
    '@="Share Folder via LAN (Windows 11 / iOS 7)"',
    '"Icon"="shell32.dll,275"',
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\Directory\\shell\\Windows11Ios7Transfer\\command]',
    `@="${escapeRegString(folderCmdRaw)}"`,
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\Directory\\Background\\shell\\Windows11Ios7Transfer]',
    '@="Share Current Folder via LAN (Windows 11 / iOS 7)"',
    '"Icon"="shell32.dll,275"',
    '',
    '[HKEY_CURRENT_USER\\Software\\Classes\\Directory\\Background\\shell\\Windows11Ios7Transfer\\command]',
    `@="${escapeRegString(bgCmdRaw)}"`,
    ''
  ];

  const uninstallLines = [
    'Windows Registry Editor Version 5.00',
    '',
    '; Remove Windows 11 / 10 Explorer Folder Context Menu - LAN Folder Share',
    '',
    '[-HKEY_CURRENT_USER\\Software\\Classes\\Directory\\shell\\Windows11Ios7Transfer]',
    '',
    '[-HKEY_CURRENT_USER\\Software\\Classes\\Directory\\Background\\shell\\Windows11Ios7Transfer]',
    ''
  ];

  fs.writeFileSync(path.join(regDir, 'install-folder-share.reg'), installLines.join('\r\n'), 'utf8');
  fs.writeFileSync(path.join(regDir, 'uninstall-folder-share.reg'), uninstallLines.join('\r\n'), 'utf8');
}

async function compile(): Promise<void> {
  const projectRoot = process.cwd();
  const distDir = path.join(projectRoot, 'dist');
  fs.mkdirSync(distDir, { recursive: true });

  // Remove any legacy filenames from earlier branch iterations
  for (const stale of ['iPadGallery_ios7.js', 'iPadGallery_cscript.js', 'iPadGallery.ipa']) {
    const p = path.join(distDir, stale);
    if (fs.existsSync(p)) fs.rmSync(p, { force: true });
  }

  const albumHtmlPath = path.join(projectRoot, 'assets/album.html');
  const loginHtmlPath = path.join(projectRoot, 'assets/login.html');
  const albumHtml = fs.readFileSync(albumHtmlPath, 'utf8');
  const loginHtml = fs.readFileSync(loginHtmlPath, 'utf8');

  validateHtmlInlineScriptsEs5(albumHtmlPath, albumHtml);
  validateHtmlInlineScriptsEs5(loginHtmlPath, loginHtml);

  const defines: Record<string, string> = {
    __EMBEDDED_ALBUM_HTML__: JSON.stringify(albumHtml),
    __EMBEDDED_LOGIN_HTML__: JSON.stringify(loginHtml)
  };

  // 1. Node.js CJS entrypoints
  const nodeEntries: Record<string, string> = {
    node: 'src/host/node.ts',
    server: 'src/adapter/sharing.ts',
    control: 'src/host/node.ts',
    sync: 'src/adapter/transfer.ts',
    pair: 'src/adapter/pairing.ts',
    test: 'tests/gallery.ts',
    'test-sync': 'tests/transfer.ts'
  };

  await build({
    entryPoints: nodeEntries,
    outdir: distDir,
    bundle: true,
    platform: 'node',
    format: 'cjs',
    packages: 'external',
    target: 'node22',
    define: defines
  });

  // 2. Standalone iOS 7 JavaScriptCore ES5 deliverable (dist/transfer_ios7.js)
  const ios7Bundle = await build({
    stdin: {
      contents: "import './src/host/ios7';",
      resolveDir: projectRoot
    },
    bundle: true,
    format: 'iife',
    write: false,
    target: 'es2015',
    legalComments: 'none',
    define: defines
  });

  const ios7Transpiled = ts.transpileModule(ios7Bundle.outputFiles[0].text, {
    compilerOptions: {
      target: ts.ScriptTarget.ES5,
      module: ts.ModuleKind.None,
      removeComments: true
    }
  }).outputText;

  parse(ios7Transpiled, { ecmaVersion: 5, sourceType: 'script' });
  fs.writeFileSync(path.join(distDir, 'transfer_ios7.js'), ios7Transpiled, 'utf8');

  // 3. Standalone Windows Script Host (cscript / wscript JScript 5.8) pure ASCII ES3 deliverable (dist/transfer_cscript.js)
  const wshBundle = await build({
    stdin: {
      contents: "import './src/host/wsh';",
      resolveDir: projectRoot
    },
    bundle: true,
    format: 'iife',
    write: false,
    target: 'es2015',
    legalComments: 'none',
    define: defines
  });

  const wshEs5 = ts.transpileModule(wshBundle.outputFiles[0].text, {
    compilerOptions: {
      target: ts.ScriptTarget.ES5,
      module: ts.ModuleKind.None,
      removeComments: true
    }
  }).outputText;

  const wshLegacyGlue = fs.readFileSync(path.join(projectRoot, 'src/host/wsh_legacy.js'), 'utf8');
  const combinedWshEs5 = `${JSCRIPT_ES3_JSON_SHIM}\n${wshEs5}\n${wshLegacyGlue}`;
  const cscriptEs3 = lowerEs5ToStrictAsciiEs3(combinedWshEs5);

  if (/[^\x00-\x7f]/.test(cscriptEs3)) {
    throw new Error('dist/transfer_cscript.js contains non-ASCII bytes after ES3 lowering');
  }
  if (cscriptEs3.includes('defineProperty')) {
    throw new Error('dist/transfer_cscript.js contains forbidden ES5 Object.defineProperty');
  }
  parse(cscriptEs3, { ecmaVersion: 3, sourceType: 'script' });
  fs.writeFileSync(path.join(distDir, 'transfer_cscript.js'), cscriptEs3, 'utf8');

  // 4. Windows Explorer context-menu .reg files (dist/reg/)
  writeWindowsRegistryFiles(projectRoot, distDir);
}

compile().catch(e => {
  console.error(e);
  process.exitCode = 1;
});
