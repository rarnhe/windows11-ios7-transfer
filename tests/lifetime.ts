import assert from 'node:assert/strict';
import { setTimeout as wait } from 'node:timers/promises';
import { execFileSync } from 'node:child_process';
import { createServer } from 'node:net';
import { createRequire } from 'node:module';

async function browserTabs(url: string) {
  const { chromium } = createRequire(import.meta.url)('../.ci/node_modules/playwright-core');
  const browser = await chromium.launch({channel: 'chrome', headless: true});
  try {
    const context = await browser.newContext();
    async function visit(page: any, reload = false) {
      const stream = page.waitForResponse(url + 'api/owner', {timeout: 8000});
      if (reload) await page.reload();
      else await page.goto(url);
      const response = await stream;
      assert.equal(response.status(), 200);
      assert.equal(response.headers()['content-type'], 'text/event-stream');
      assert(await page.locator('#btn-upload').count());
    }
    const first = await context.newPage();
    await visit(first);
    await visit(first, true);
    const second = await context.newPage();
    await visit(second);
    await first.close();
    await wait(2600);
    assert.equal((await fetch(url + 'api/health')).status, 200);
    await second.close();
    await verifyRebind(url);
    console.log('Chrome reload and last tab close passed');
  } finally {
    await browser.close();
  }
}

export async function verifyLifetime(url: string, browser = false) {
  async function open() {
    const controller = new AbortController();
    const r = await fetch(url + 'api/owner', {
      headers: { Accept: 'text/event-stream', Origin: new URL(url).origin },
      signal: controller.signal
    });
    assert.equal(r.status, 200);
    assert.equal(r.headers.get('content-type'), 'text/event-stream');
    return () => controller.abort();
  }
  const denied = await fetch(url + 'api/owner', { headers: { Accept: 'text/event-stream', Origin: 'http://example.org' } });
  assert.equal(denied.status, 403);
  if (browser && process.env.TRANSFER_TEST_CHROME === 'true') return browserTabs(url);
  const first = await open();
  first();
  await wait(300);
  const replacement = await open();
  const last = await open();
  replacement();
  await wait(2300);
  assert.equal((await fetch(url + 'api/health')).status, 200);
  last();
  await verifyRebind(url);
}

async function verifyRebind(url: string) {
  const port = Number(new URL(url).port);
  let failure = '';
  for (let i = 0; i < 32; i++) {
    await wait(200);
    const available = await new Promise<boolean>(resolve => {
      const probe = createServer();
      probe.once('error', error => { failure = error.message; resolve(false); });
      probe.listen(port, '0.0.0.0', () => probe.close(() => resolve(true)));
    });
    if (available) {
      console.log('Reload, multiple tabs, foreign origin rejection and port rebind passed', port);
      return;
    }
  }
  if (process.platform === 'win32') {
    const lines = execFileSync('netstat.exe', ['-ano'], {encoding: 'utf8'}).split('\n');
    console.error(lines.filter(line => line.includes(':' + port + ' ')).join('\n'));
  }
  assert.fail('Cannot rebind after last page close: ' + failure);
}
