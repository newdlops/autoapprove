import assert from 'node:assert/strict';
import {execFile} from 'node:child_process';
import {once} from 'node:events';
import {lstat, realpath} from 'node:fs/promises';
import path from 'node:path';
import {promisify} from 'node:util';

// A watchdog or Ctrl-C must follow the same teardown as a successful check.
export function fixtureCleanup(cleanup) {
  let pending;
  const finish = () => pending ??= Promise.resolve().then(cleanup);
  for (const [signal, code] of [['SIGINT', 130], ['SIGTERM', 143]]) {
    process.once(signal, () => finish().then(() => process.exit(code), error => {
      console.error(error.message);
      process.exit(1);
    }));
  }
  return finish;
}

export async function stopFixtureChild(child) {
  if (!child?.pid || child.exitCode !== null || child.signalCode !== null) return;
  const exited = once(child, 'exit');
  const timer = setTimeout(() => child.kill('SIGKILL'), 3_000);
  try {
    child.kill('SIGTERM');
    await exited;
  } finally {
    clearTimeout(timer);
  }
}

// A managed daemon and its updater detach from the CLI's process group.
// Stop them through the CLI for this fixture's home before removing its files.
export async function stopFixtureDaemons(cli, root, homes) {
  const owned = await realpath(root);
  for (const home of homes) {
    const locks = ['daemon.pid.lock', 'daemon-updater.pid.lock'];
    const present = await Promise.all(locks.map(name =>
      lstat(path.join(home, 'app-server-daemon', name)).then(() => true, error => {
        if (error.code !== 'ENOENT') throw error;
        return false;
      })));
    if (!present.includes(true)) continue;
    assert.ok((await realpath(home)).startsWith(owned + path.sep), 'Expected an owned fixture home');
    const {stdout} = await promisify(execFile)(cli, ['app-server', 'daemon', 'stop'], {
      cwd: owned, env: {...process.env, HOME: owned, CODEX_HOME: home}, timeout: 30_000,
    });
    assert.ok(['notRunning', 'stopped'].includes(JSON.parse(stdout).status), 'Fixture daemon did not stop');
  }
}
