// Opt-in because the live check creates a disposable window in the user's Terminal.
import {execFileSync} from 'node:child_process';
import {mkdtemp, rm} from 'node:fs/promises';
import path from 'node:path';
import {coreLinkArguments, coreSwiftObjects} from './swift-core-link.mjs';

if (process.env.AUTOAPPROVE_LIVE_TERMINAL !== '1') {
  console.log('SKIP live Terminal check (AUTOAPPROVE_LIVE_TERMINAL=1 to run)');
} else {
  const build = path.resolve(process.env.AUTOAPPROVE_CHECK_BUILD ?? path.join('.build', process.argv.includes('--release') ? 'release' : 'debug'));
  const root = await mkdtemp('/private/tmp/aa-terminal-live-');
  try {
    const exe = path.join(root, 'aa-codex-smoke');
    execFileSync('/usr/bin/xcrun', ['swiftc', '-parse-as-library', '-package-name', 'autoapprove',
      '-I', path.join(build, 'Modules'), '-I', 'Sources/CSQLite', '-lsqlite3',
      ...await coreLinkArguments(build), ...await coreSwiftObjects(build),
      'Tests/fixtures/terminal-background-live.swift', '-o', exe], {stdio: 'inherit'});
    execFileSync(exe, [], {cwd: root, stdio: 'inherit'});
  } finally {
    await rm(root, {recursive: true, force: true});
  }
}
