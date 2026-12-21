import { execFileSync } from 'node:child_process';
import path from 'node:path';

execFileSync(process.execPath, [path.resolve(process.cwd(), 'script/build.ts')], {
  stdio: 'inherit'
});

const windows = process.platform === 'win32';
let project = process.cwd();
if (windows) {
  project = execFileSync('wsl.exe', ['--exec', 'pwd'], { encoding: 'utf8' }).trim();
}

const args = ['bash', `${project}/script/package-ios.sh`, project];
execFileSync(windows ? 'wsl.exe' : args.shift()!, args, { stdio: 'inherit' });
