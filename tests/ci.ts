import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { buildSync } from 'esbuild';
import sharp from 'sharp';

function runBundledTest(entry: string, outFile: string, env: NodeJS.ProcessEnv): void {
  buildSync({
    entryPoints: [entry],
    outfile: outFile,
    bundle: true,
    platform: 'node',
    format: 'cjs',
    packages: 'external',
    target: 'node22'
  });
  execFileSync(process.execPath, [outFile], { env, stdio: 'inherit' });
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
      NODE_PATH: path.resolve(process.cwd(), 'node_modules'),
      GALLERY_CONFIG: config,
      GALLERY_STATE: path.join(temp, 'state')
    };

    // 1. Hexagonal architecture invariants & pure shared/core unit tests
    runBundledTest('tests/architecture.ts', path.join(temp, 'test-arch.js'), env);

    // 2. Node.js gallery & SFTP transfer integration tests
    for (const test of ['test', 'test-sync']) {
      execFileSync(process.execPath, [`dist/${test}.js`], { env, stdio: 'inherit' });
    }

    // 3. Simulated iOS 7 JSC (ES5) and Windows WSH (ES3) host sandbox tests
    runBundledTest('tests/hosts.ts', path.join(temp, 'test-hosts.js'), env);

    if (process.platform === 'win32') {
      const { spawnSync } = await import('node:child_process');
      const result = spawnSync('cscript.exe', ['//nologo', 'dist/transfer_cscript.js'], {
        encoding: 'utf8'
      });
      if (result.status !== 2 || !result.stdout.includes('HTTP')) {
        throw new Error('cscript smoke test failed');
      }
    }
  } finally {
    fs.rmSync(temp, { recursive: true, force: true });
  }
}

run().catch(e => {
  console.error(e);
  process.exitCode = 1;
});
