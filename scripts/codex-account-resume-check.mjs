import {execFileSync} from 'node:child_process';
import {mkdtemp, rm} from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import {coreLinkArguments, coreSwiftObjects} from './swift-core-link.mjs';

// Use the actual build being shipped. Recompiling the Core here can hide
// optimizer-dependent failures in the account transition coordinator.
const build = path.resolve(process.env.AUTOAPPROVE_CHECK_BUILD || '.build/release');
const directory = await mkdtemp(path.join(os.tmpdir(), 'aa-account-resume-'));
try {
  const checker = path.join(directory, 'check');
  execFileSync('/usr/bin/xcrun', ['swiftc', '-O', '-parse-as-library',
    '-I', path.join(build, 'Modules'), '-I', path.resolve('Sources/CSQLite'), '-lsqlite3',
    ...await coreLinkArguments(build), ...await coreSwiftObjects(build),
    'Tests/fixtures/codex-account-resume-release.swift', '-o', checker],
    {stdio: 'inherit', timeout: 120000});
  execFileSync(checker, [], {stdio: 'inherit', timeout: 30000});
} finally {
  await rm(directory, {recursive: true, force: true});
}
