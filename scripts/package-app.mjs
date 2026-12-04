import { mkdir, copyFile, writeFile, readFile, chmod, access, unlink, cp, rm } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import path from 'node:path';
import {stripReleaseSymbols} from './release-symbols.mjs';

const configuration = process.argv[2] ?? 'debug';
if (!['debug', 'release'].includes(configuration)) throw new Error('Expected debug or release');
const build = path.resolve(process.argv.find(value=>value.startsWith('--build='))?.slice(8) || path.join('.build',configuration));
const webVersion = JSON.parse(await readFile('Sources/AutoApproveCore/Resources/RemoteWeb/web-version.json', 'utf8'));
const builtVersion = JSON.parse(await readFile(path.join(build,'AutoApprove_AutoApproveCore.bundle/RemoteWeb/web-version.json'), 'utf8'));
if (JSON.stringify(webVersion) !== JSON.stringify(builtVersion) || !/^\d+\.\d+\.\d+$/.test(webVersion.version) || !Number.isInteger(webVersion.build) || webVersion.build < 1) throw new Error('Build the current web resources before packaging');
await import('./package-icon.mjs');
const app = path.resolve(process.argv.slice(3).find(value=>!value.startsWith('--')) ?? 'dist/AutoApprove.app');
const macOS = path.join(app, 'Contents/MacOS');
const resources = path.join(app, 'Contents/Resources');
await mkdir(macOS, { recursive: true });
await mkdir(resources, { recursive: true });
try { await unlink(path.join(macOS, 'AutoApprove')); } catch (error) { if (error.code !== 'ENOENT') throw error; }
for (const binary of ['AutoApproveApp', 'autoapprove']) {
  const source = path.join(build,binary);
  await access(source);
  await copyFile(source, path.join(macOS, binary));
  await chmod(path.join(macOS, binary), 0o755);
}
if (configuration === 'release') {
  const archiveDirectory = path.resolve('.runtime/release-symbols', `${webVersion.version}-${webVersion.build}`);
  const symbols = stripReleaseSymbols(app, {archiveDirectory});
  const uuids = file => execFileSync('/usr/bin/dwarfdump', ['--uuid', file], {encoding: 'utf8'})
    .split('\n').flatMap(line => line.match(/^UUID: ([\da-f-]+ \([^)]+\))/i)?.[1] ?? []).sort().join(',');
  for (const {name, originalSHA256} of symbols.files) {
    const source = path.join(build, name + '.dSYM');
    const expected = uuids(path.join(macOS, name));
    if (!expected || uuids(source) !== expected) throw new Error('Diagnostic UUID mismatch for ' + name);
    const target = path.join(archiveDirectory, name + '.' + originalSHA256 + '.dSYM');
    await cp(source, target, {recursive: true});
    if (uuids(target) !== expected) throw new Error('Archived diagnostic UUID mismatch for ' + name);
  }
  console.log(`Release executable symbols: ${symbols.savedBytes} bytes removed; diagnostic originals stay in ${archiveDirectory}`);
}
await copyFile('dist/autoapprove-bridge.vsix', path.join(resources, 'autoapprove-bridge.vsix'));
await copyFile('dist/AppIcon.icns', path.join(resources, 'AppIcon.icns'));
await cp(path.join(build,'AutoApprove_AutoApproveCore.bundle'), path.join(resources, 'AutoApprove_AutoApproveCore.bundle'), { recursive: true });
const promptPlugin = path.join(resources, 'AutoApprove_AutoApproveCore.bundle/ClaudePromptBridge');
await rm(promptPlugin + '.zip', {force: true});
execFileSync('/usr/bin/zip', ['-q', '-X', promptPlugin + '.zip', '.claude-plugin/plugin.json', 'hooks/hooks.json', 'hooks/register.js'], {cwd: promptPlugin});
await rm(promptPlugin, {recursive: true});
const codexRuntime=process.argv.find(value=>value.startsWith('--codex-runtime='))?.slice('--codex-runtime='.length)
  || process.env.AUTOAPPROVE_CODEX_RUNTIME
  || await (await import('./fetch-official-codex.mjs')).ensureOfficialCodexRuntime();
await (await import('./codex-runtime-resource.mjs')).copyCodexRuntime(codexRuntime,path.join(resources,'CodexRuntime'));
for (const relative of ['Contents/MacOS/AutoApproveTTYService',
  'Contents/Library/LaunchDaemons/local.autoapprove.tty-input.plist',
  'Contents/Library/LaunchServices/local.autoapprove.tty-input']) {
  await rm(path.join(app,relative), {force:true});
}
await writeFile(path.join(app, 'Contents/Info.plist'), `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>AutoApprove</string>
  <key>CFBundleDisplayName</key><string>AutoApprove</string>
  <key>CFBundleIdentifier</key><string>local.autoapprove.mac</string>
  <key>CFBundleExecutable</key><string>AutoApproveApp</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${webVersion.version}</string>
  <key>CFBundleVersion</key><string>${webVersion.build}</string>
  <key>CFBundleDevelopmentRegion</key><string>ko</string>
  <key>CFBundleLocalizations</key><array><string>ko</string></array>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppNapDisabled</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>연결한 Terminal·iTerm2 세션의 승인 화면을 확인하고 해당 탭에 승인 입력을 전달합니다.</string>
  <key>NSScreenCaptureUsageDescription</key><string>사용자가 Mac 창 보기·테스트 화면 버튼 또는 MCP로 화면 공유를 시작할 때만 Mac 화면을 같은 네트워크로 전달합니다.</string>
  <key>NSLocalNetworkUsageDescription</key><string>개인 핫스팟의 다른 AutoApprove Mac을 발견하고 휴대폰에서 세션 상태와 터미널을 관리합니다.</string>
  <key>NSBonjourServices</key><array><string>_autoapprove._tcp</string></array>
</dict></plist>
`);
await (await import('./sign-app.mjs')).signApp(app);
console.log(app);
