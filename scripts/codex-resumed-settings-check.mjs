// Run against an explicitly supplied official CLI, an empty home and an owned PTY.
// No Terminal.app, existing server, login, provider calls or user threads.
import assert from 'node:assert/strict';
import {execFileSync, spawn} from 'node:child_process';
import {once} from 'node:events';
import {mkdir, mkdtemp, realpath, rm, stat, symlink, unlink, writeFile} from 'node:fs/promises';
import path from 'node:path';
import {setTimeout as delay} from 'node:timers/promises';
import {coreLinkArguments, coreSwiftObjects} from './swift-core-link.mjs';

const supplied = process.argv.find(arg => arg.startsWith('--codex='))?.slice(8);
assert.ok(supplied && path.isAbsolute(supplied), 'Provide --codex=/absolute/path/to/codex');
const cli = await realpath(supplied);
execFileSync('/usr/bin/codesign', ['--verify', '--strict',
  '-R=anchor apple generic and identifier "codex" and certificate leaf[subject.OU] = "2DC432GLL2"', cli]);
const root = await mkdtemp('/private/tmp/aa-resumed-');
const home = root + '/home', socket = home + '/app-server-control/app-server-control.sock';
const build = path.resolve(process.env.AUTOAPPROVE_CHECK_BUILD ?? '.build/debug');
const proxy = 'http://127.0.0.1:9';
const env = {HOME: root, CODEX_HOME: home, PATH: '/usr/bin:/bin', HTTPS_PROXY: proxy, HTTP_PROXY: proxy, ALL_PROXY: proxy};
let server, client;
try {
  await mkdir(home + '/app-server-control', {recursive: true});
  const bin = home + '/packages/app-server-daemon/current/bin';
  await mkdir(bin, {recursive: true});
  await writeFile(home + '/config.toml', 'cli_auth_credentials_store="file"\ncheck_for_update_on_startup=false\n[features]\nhooks=false\napps=false\nplugins=false\ndaemon_auto_start=false\n[analytics]\nenabled=false\n');
  execFileSync('/usr/bin/xcrun', ['clang', 'Tests/fixtures/codex-server-discovery.c', '-o', root + '/codex']);
  execFileSync('/usr/bin/xcrun', ['swiftc', '-package-name', 'autoapprove', '-parse-as-library', '-module-cache-path',
    path.resolve('.build/cache/ServerDiscovery'), '-I', build + '/Modules', '-I', path.resolve('Sources/CSQLite'),
    '-lsqlite3', ...await coreLinkArguments(build), ...await coreSwiftObjects(build),
    'Sources/AutoApproveApp/WindowViewUpdates.swift', 'Tests/fixtures/codex-resumed-settings.swift',
    '-o', root + '/check'], {stdio: 'inherit', timeout: 120000});
  server = spawn(cli, ['app-server', '--listen', 'unix://' + socket], {cwd: root, env, stdio: 'ignore'});
  const deadline = Date.now() + 15000;
  while (!(await stat(socket).catch(() => null))?.isSocket()) {
    assert.ok(server.exitCode === null && Date.now() < deadline, 'Owned server did not start');
    await delay(50);
  }
  client = spawn(root + '/codex', [await realpath(socket), root + '/codex', 'codex', '--websocket'], {cwd: root, env, stdio: ['pipe', 'pipe', 'ignore']});
  const [line] = await once(client.stdout, 'data', {signal: AbortSignal.timeout(5000)});
  const pid = line.toString().trim();
  assert.match(pid, /^[1-9][0-9]+$/);
  await unlink(root + '/codex');
  const check = expected => execFileSync(root + '/check', [root, pid, String(server.pid), expected],
    {cwd: root, env, stdio: 'inherit', timeout: 30000});
  await symlink('/usr/bin/true', bin + '/codex');
  check('--reject');
  await unlink(bin + '/codex');
  await symlink(cli, bin + '/codex');
  check(cli);
} finally {
  for (const process of [client, server]) {
    if (!process || process.exitCode !== null || process.signalCode !== null) continue;
    const closed = once(process, 'close');
    if (process === client) process.stdin.end();
    else process.kill();
    const timer = setTimeout(() => process.kill('SIGKILL'), 3000);
    await closed;
    clearTimeout(timer);
  }
  await rm(root, {recursive: true, force: true});
}
