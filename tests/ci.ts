import { execFileSync, spawnSync } from 'node:child_process';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import sharp from 'sharp';

function runTsTest(testFile: string, env: NodeJS.ProcessEnv): void {
  execFileSync(process.execPath, [testFile], { env, stdio: 'inherit' });
}

async function run(): Promise<void> {
  const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'ipad-ci-'));
  try {
    const root = path.join(temp, '旅行');
    fs.mkdirSync(root);
    await sharp({ create: { width: 30, height: 24, channels: 3, background: 'blue' } })
      .jpeg()
      .toFile(path.join(root, '海.jpeg'));
    fs.writeFileSync(path.join(root, '说明.txt'), 'hello from ci');

    const config = path.join(temp, 'config.json');
    fs.writeFileSync(config, JSON.stringify({ source: root, title: 'CI', port: 0 }));
    const env: NodeJS.ProcessEnv = {
      ...process.env,
      GALLERY_CONFIG: config,
      GALLERY_STATE: path.join(temp, 'state')
    };

    // 1. Hexagonal architecture, flat dist/, single index.html, UTF-16LE .reg & Babel ES3 unit tests
    runTsTest('tests/architecture.ts', env);

    // 2. Trusted LAN Node.js Read/Write HTTP server & SFTP transfer integration tests
    runTsTest('tests/gallery.ts', env);
    runTsTest('tests/transfer.ts', env);

    // 3. Single-file iOS 7 JSC (ES5) and Windows WSH (ES3) host sandbox Read/Write tests
    runTsTest('tests/hosts.ts', env);

    if (process.platform === 'win32') {
      const result = spawnSync('cscript.exe', ['//nologo', '//E:JScript', 'dist/transfer_cscript.js'], {
        encoding: 'utf8'
      });
      if (result.status !== 2 || !result.stdout.includes('HTTP')) {
        throw new Error('cscript smoke test failed');
      }
    }

    // 4. Final dist/ cleanliness assertion: zero subdirectories and only 2 .js files
    const distEntries = fs.readdirSync(path.resolve(process.cwd(), 'dist'), { withFileTypes: true });
    for (const entry of distEntries) {
      assert(!entry.isDirectory(), `Subdirectory forbidden in dist/: ${entry.name}`);
    }
    const jsFiles = distEntries.filter(e => e.name.endsWith('.js')).map(e => e.name).sort();
    assert.deepEqual(jsFiles, ['transfer_cscript.js', 'transfer_ios7.js']);
  } finally {
    fs.rmSync(temp, { recursive: true, force: true });
  }
}

run().catch(e => {
  console.error(e);
  process.exitCode = 1;
});
