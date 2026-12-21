import { spawnSync } from 'node:child_process';
import { writeFileSync } from 'node:fs';

const lines = ['# Transfer test report', '', process.platform + ' / ' + process.version + ' / ' +
  (process.env.GITHUB_SHA || 'local'), ''];
function save(status: string) {
  writeFileSync('test_report.md', lines.join('\n') + '\n\n**' + status + '**\n');
}
save('FAIL — incomplete');
for (const [label, ...args] of [
  ['TypeScript', 'node_modules/typescript/bin/tsc', '--noEmit'],
  ['Standalone ES3 and ES5 build', 'build.ts'],
  ['Integration tests', 'tests/ci.ts']
]) {
  const result = spawnSync(process.execPath, args, {encoding: 'utf8', timeout: 300000});
  const log = [result.stdout, result.stderr, result.error?.message].filter(Boolean).join('\n');
  console.log(label, log);
  lines.push('## ' + label + (result.status === 0 ? ' PASS' : ' FAIL'), '', '~~~', log.trim(), '~~~', '');
  if (result.status !== 0) {
    save('FAIL');
    process.exit(1);
  }
}
save('PASS');
