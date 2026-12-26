import { build, type Plugin } from 'esbuild';
import { writeWindowsRegistryFiles } from './script/registry.ts';
import ts from 'typescript';
import { createHash } from 'node:crypto';
import { httpSource } from './src/adapter/activex-http-source.ts';
import babel from '@babel/core';
import type { PluginObj } from '@babel/core';
import { parse } from 'acorn';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = fileURLToPath(new URL('.', import.meta.url));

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

  // Classic JScript leaks inferred function names into the enclosing scope.
  // A property like rootDir: function rootDir() {} can replace a parameter.
  const result = babel.transformSync(source, {
    babelrc: false,
    configFile: false,
    sourceType: 'script',
    comments: false,
    compact: false,
    presets: [['@babel/preset-env', { targets: { ie: '6' }, exclude: ['@babel/plugin-transform-function-name'], modules: false, loose: true, useBuiltIns: false }]],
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

export async function buildRelease(options: { projectRoot?: string; outputDir?: string } = {}): Promise<void> {
  const projectRoot = options.projectRoot ?? ROOT;
  const distDir = options.outputDir ?? path.join(projectRoot, 'dist');
  await mkdir(distDir, { recursive: true });

  const indexHtmlPath = path.join(projectRoot, 'assets/index.html');
  const htmlBytes = await readFile(indexHtmlPath);
  if (!htmlBytes.length || htmlBytes.length > 4 * 1024 * 1024) {
    throw new Error('Invalid embedded assets/index.html size');
  }
  validateHtmlInlineScriptsEs5(htmlBytes.toString('utf8'));

  const payload = embedBase64('transferHtmlBase64', htmlBytes);
  const define = {
    __TRANSFER_HTML_BASE64__: 'transferHtmlBase64',
    __HTTP_SOURCE_HASH__: JSON.stringify(createHash('sha256').update(httpSource()).digest('hex'))
  };
  const tsEs5Plugin: Plugin = {
    name: 'ts-es5-transpile',
    setup(api) {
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

  async function link(host: 'ios7' | 'wsh') {
    const result = await build({
      ...common, entryPoints: ['src/host/' + host + '.ts'],
      write: false, target: 'es5', charset: 'ascii'
    });
    return result.outputFiles[0].text;
  }

  const [ios, windows, legacy] = await Promise.all([
    link('ios7'), link('wsh'), readFile(path.join(projectRoot, 'src/host/wsh_legacy.js'), 'utf8')
  ]);
  const ios7Code = payload + ios + '\n';
  parse(ios7Code, { ecmaVersion: 5, sourceType: 'script' });
  const lowered = lowerClassicJScript(legacy + '\n' + windows);
  const patterns = JSON.stringify(lowered.regexes).replace(
    /[^\x00-\x7f]/g,
    c => '\\u' + c.charCodeAt(0).toString(16).padStart(4, '0')
  );
  const probe = '(function(){var p=' + patterns + ';for(var i=0;i<p.length;i++)new RegExp(p[i][0],p[i][1]);})();\n';
  const cscript = '/* Classic JScript / ASCII, ES3 checked */\n' + probe + payload + lowered.code + '\n';
  validateClassicJScript(cscript);
  await writeFile(path.join(distDir, 'transfer_ios7.js'), ios7Code, 'utf8');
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
