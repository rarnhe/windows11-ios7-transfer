import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import assert from 'node:assert/strict';
import ssh2 from 'ssh2';
const { Server, utils } = ssh2;
import { connect, remoteAPI, transfer } from '../src/adapter/node-transfer.ts';

const home = fs.mkdtempSync(path.join(os.tmpdir(), 'gallery-test-'));
const root = path.join(home, 'Pictures');
fs.mkdirSync(root);

const host = utils.generateKeyPairSync('ed25519');
const user = utils.generateKeyPairSync('ed25519');
const pub = utils.parseKey(user.public);
if (pub instanceof Error) throw pub;

const { STATUS_CODE: S } = utils.sftp;

function safe(name: string): string {
  if (!name.startsWith('/Pictures/') || name.includes('..') || name.includes('\\')) {
    throw new Error('Path');
  }
  return path.join(home, name);
}

const server = new Server({ hostKeys: [host.private] }, client => {
  client
    .on('error', () => {})
    .on('authentication', c => {
      if (
        c.method === 'publickey' &&
        c.username === 'mobile' &&
        pub.getPublicSSH().equals(c.key.data) &&
        (!c.signature || pub.verify(c.blob, c.signature) === true)
      ) {
        c.accept();
      } else {
        c.reject();
      }
    })
    .on('ready', () =>
      client.on('session', accept =>
        accept().on('sftp', open => {
          const s = open();
          const fds = new Map<string, number>();
          let id = 0;
          function on(event: string, cb: (n: number, ...args: any[]) => void): void {
            s.on(event as any, (n: number, ...args: any[]) => {
              try {
                cb(n, ...args);
              } catch (e: any) {
                s.status(n, e.code === 'ENOENT' ? S.NO_SUCH_FILE : S.FAILURE);
              }
            });
          }
          on('LSTAT', (n, p) => s.attrs(n, fs.lstatSync(safe(p)) as any));
          on('MKDIR', (n, p) => {
            fs.mkdirSync(safe(p));
            s.status(n, S.OK);
          });
          on('OPEN', (n, p, flags) => {
            const handle = String(++id);
            fds.set(handle, fs.openSync(safe(p), flags & 2 ? 'wx' : 'r'));
            s.handle(n, Buffer.from(handle));
          });
          on('WRITE', (n, h, o, b) => {
            fs.writeSync(fds.get(h.toString())!, b, 0, b.length, o);
            s.status(n, S.OK);
          });
          on('READ', (n, h, o, len) => {
            const buf = Buffer.alloc(Math.min(len, 65536));
            const k = fs.readSync(fds.get(h.toString())!, buf, 0, buf.length, o);
            if (k) s.data(n, buf.subarray(0, k));
            else s.status(n, S.EOF);
          });
          on('CLOSE', (n, h) => {
            fs.closeSync(fds.get(h.toString())!);
            fds.delete(h.toString());
            s.status(n, S.OK);
          });
          on('RENAME', (n, a, b) => {
            fs.renameSync(safe(a), safe(b));
            s.status(n, S.OK);
          });
          on('REMOVE', (n, p) => {
            fs.unlinkSync(safe(p));
            s.status(n, S.OK);
          });
        })
      )
    );
});

async function runTest(): Promise<void> {
  const addr = server.address() as { port: number };
  const t = { host: '127.0.0.1', port: addr.port, hostKey: host.public.split(' ')[1] };
  await assert.rejects(connect({ ...t, hostKey: 'wrong' }, user.private));
  const link = await connect(t, user.private);
  try {
    const api = remoteAPI(link.sftp);
    const local = path.join(home, 'sample.jpg');
    const remote = path.join(root, '测试', '子目录', '风景.jpg');
    const p = { full: local, size: 500000, name: '子目录/风景.jpg' };
    const run = () => transfer(api, [p], '测试', () => {});

    fs.writeFileSync(local, Buffer.alloc(p.size, 1));
    assert.equal((await run()).copied, 1);
    assert.equal((await run()).skipped, 1);

    fs.writeFileSync(local, Buffer.alloc(p.size, 2));
    assert.equal((await run()).copied, 1);
    assert.equal((await run()).skipped, 1);
    assert.equal(fs.readFileSync(remote)[0], 1);
    assert.equal(fs.readdirSync(path.dirname(remote)).length, 2);

    const broken = { ...api, hash: async () => '' };
    await assert.rejects(transfer(broken, [{ ...p, name: '子目录/失败.jpg' }], '测试', () => {}), /SHA-256/);
    assert.equal(fs.readdirSync(path.dirname(remote)).length, 2);
    console.log('Loopback SFTP OK: host pinning, Chinese folders, copy, verified skip, collision preservation, cleanup');
  } finally {
    link.close();
  }
}

server.listen(0, '127.0.0.1', () => {
  runTest()
    .catch(e => {
      console.error(e);
      process.exitCode = 1;
    })
    .finally(() => {
      server.close();
      fs.rmSync(home, { recursive: true, force: true });
    });
});
