// One ephemeral app-server, terminal and helper per CLI. All credentials,
// model responses and PTY input are confined to the owned fixture.
import assert from 'node:assert/strict';
import {execFileSync, spawn} from 'node:child_process';
import {once} from 'node:events';
import {mkdtemp, mkdir, writeFile, readFile, rm, stat, copyFile, chmod} from 'node:fs/promises';
import http from 'node:http';
import {createRequire} from 'node:module';
import path from 'node:path';
import {setTimeout as delay} from 'node:timers/promises';
import {coreLinkArguments, coreSwiftObjects} from './swift-core-link.mjs';

const WS = createRequire(import.meta.url)(process.env.AUTOAPPROVE_WEBSOCKET_MODULE || 'ws');
const build = path.resolve('.build/debug');
const mcp = process.argv.includes('--mcp');
const bins = process.argv.slice(2).filter(arg => arg !== '--mcp');
assert.ok(bins.length);
const scratch = await mkdtemp('/private/tmp/aa-helper-');
async function stop(child) {
  if (!child || child.exitCode !== null || child.signalCode) return;
  const done = once(child, 'exit');
  if (child.stdin) child.stdin.end();
  else child.kill();
  await Promise.race([done, delay(4500)]);
  if (child.exitCode === null && !child.signalCode) child.kill('SIGKILL');
}

async function exercise(bin, route, service, tool, mode = 'prompt') {
  const count = service === 'autoapprove' ? 2 : 1;
  const version = execFileSync(bin, ['--version'], {encoding: 'utf8'}).trim();
  const root = await mkdtemp('/private/tmp/aa-root-');
  const home = root + '/home', sock = home + '/app-server-control/app-server-control.sock';
  const env = {
    HOME: root, CODEX_HOME: home, PATH: '/usr/bin:/bin', TERM: 'xterm-256color',
    HTTP_PROXY: 'http://127.0.0.1:9', HTTPS_PROXY: 'http://127.0.0.1:9', NO_PROXY: '127.0.0.1,localhost'
  };
  let server, tui, ws, helper, posts = 0, request, resolved = 0, completed = false, ran = false;
  const model = http.createServer(async (req, res) => {
    let body = '';
    for await (const chunk of req) body += chunk;
    posts++;
    const tools = (JSON.parse(body).tools || []).flatMap(t => t.type === 'namespace' ?
      (t.tools || []).map(x => ({...x, namespace:t.name})) : [t]);
    const spec = service && tools.find(x => x.name?.includes(tool));
    if (service && posts <= count) assert.ok(spec, 'Missing fixture tool ' + tool);
    const item = posts <= count ? (service ? {
      type: 'function_call', id: 'fixture-tool-' + posts, call_id: 'owned-' + posts, name:spec.name,
      ...(spec.namespace ? {namespace:spec.namespace} : {}), arguments:'{}'
    } : {
      type: 'function_call', id: 'fixture-tool', call_id: 'owned', name: 'exec_command',
      arguments: JSON.stringify({cmd: 'printf ROOT_APPROVAL_OK', sandbox_permissions: 'require_escalated', justification: 'Owned test'})
    }) : {id: 'fixture-done', type: 'message', role: 'assistant', status: 'completed', content: [{type: 'output_text', text: 'done'}]};
    res.writeHead(200, {'Content-Type': 'text/event-stream'});
    for (const event of [
      {type: 'response.created', response: {id: 'owned-' + posts, status: 'in_progress', output: []}},
      {type: 'response.output_item.added', output_index: 0, item},
      {type: 'response.output_item.done', output_index: 0, item},
      {type: 'response.completed', response: {id: 'owned-' + posts, status: 'completed', output: [item], usage: {input_tokens: 1, output_tokens: 1, total_tokens: 2}}}
    ]) res.write('data: ' + JSON.stringify(event) + '\n\n');
    res.end();
  });
  async function until(test, label) {
    for (let i = 0; i < 300; i++) {
      if (await test()) return;
      await delay(75);
    }
    throw Error('Timed out waiting for ' + label);
  }
  try {
    await mkdir(home + '/app-server-control', {recursive: true});
    model.listen(0, '127.0.0.1');
    await once(model, 'listening');
    await writeFile(home + '/config.toml', 'model="fixture-model"\nmodel_provider="fixture"\napproval_policy="on-request"\nsandbox_mode="read-only"\ncheck_for_update_on_startup=false\n[model_providers.fixture]\nname="Fixture"\nbase_url="http://127.0.0.1:' + model.address().port + '/v1"\nwire_api="responses"\nrequires_openai_auth=false\n[analytics]\nenabled=false\n');
    if (service) {
      const args = [path.resolve('Tests/fixtures/codex-approval-mcp.mjs'), tool, mode, root + '/receipts'];
      await writeFile(home + '/config.toml', '\n[mcp_servers.' + service + ']\ncommand=' + JSON.stringify(process.execPath) +
        '\nargs=' + JSON.stringify(args) + '\ndefault_tools_approval_mode="' + (mode === 'app' ? 'approve' : 'prompt') + '"\n', {flag:'a'});
    }
    for (const name of ['owned-server', 'codex']) {
      await copyFile(bin, root + '/' + name);
      await chmod(root + '/' + name, 0o700);
    }
    server = spawn(root + '/owned-server', ['app-server', '--listen', 'unix://' + sock], {env, cwd: root, stdio: 'ignore'});
    await until(() => stat(sock).then(s => s.isSocket(), () => false), 'isolated socket');
    ws = new WS('ws+unix://' + sock + ':/');
    await once(ws, 'open');
    let serial = 0;
    const calls = new Map();
    ws.on('message', bytes => {
      const m = JSON.parse(bytes);
      if (m.method === (service ? 'mcpServer/elicitation/request' : 'item/commandExecution/requestApproval')) request = m;
      if (m.method === 'serverRequest/resolved' && request && m.params.requestId === request.id) resolved++;
      if (m.method === 'item/completed' && m.params.item?.type === 'commandExecution') {
        ran = m.params.item.status === 'completed' && m.params.item.aggregatedOutput?.includes('ROOT_APPROVAL_OK');
      }
      if (m.method === 'turn/completed' && request) completed = true;
      if (!m.method) calls.get(m.id)?.(m);
    });
    function rpc(method, params) {
      return new Promise((resolve, reject) => {
        const id = ++serial;
        const timeout = setTimeout(() => reject(Error('Timeout ' + method)), 15000);
        calls.set(id, response => {
          clearTimeout(timeout);
          calls.delete(id);
          if (response.error) reject(Error(method + ' ' + response.error.code));
          else resolve(response.result);
        });
        ws.send(JSON.stringify({method, params, id}));
      });
    }
    await rpc('initialize', {clientInfo: {name: 'fixture', version: '1'}, capabilities: {experimentalApi: true}});
    ws.send(JSON.stringify({method: 'initialized'}));
    const {thread} = await rpc('thread/start', {cwd: root, approvalPolicy: 'on-request', sandbox: 'read-only'});
    if (route === 'named') await rpc('thread/name/set', {threadId: thread.id, name: 'Fixture'});
    await rpc('turn/start', {threadId: thread.id, input: [{type: 'text', text: 'owned fixture'}]});
    await until(() => request, 'test command');
    assert.equal(request.params.threadId, thread.id);
    tui = spawn('/usr/bin/python3', [path.resolve('Tests/fixtures/codex-approval-pty.py'), root + '/codex',
      '--remote', 'unix://' + sock, '--no-alt-screen', 'resume', thread.id], {env, cwd: root, stdio: ['pipe', 'pipe', 'inherit']});
    let display = '', buffer = '';
    tui.stdout.on('data', data => {
      buffer += data;
      const lines = buffer.split('\n');
      buffer = lines.pop();
      for (const line of lines) display = (display + Buffer.from(JSON.parse(line).bytes, 'base64').toString()).slice(-100000);
    });
    await until(() => display.includes(service ? 'Allow' : 'proceed'), 'approval in the owned PTY');
    const cli = execFileSync('/usr/bin/pgrep', ['-P', String(tui.pid), '-x', 'codex'], {encoding: 'utf8'}).trim();
    assert.match(cli, /^\d+$/);
    const {thread: waiting} = await rpc('thread/read', {threadId: thread.id, includeTurns: false});
    assert.ok(waiting.status.activeFlags?.includes('waitingOnApproval'));
    helper = spawn(scratch + '/AutoApproveApp', [home, cli, thread.id, waiting.cwd, route, String(count)], {env, cwd: root, stdio: ['ignore', 'pipe', 'inherit']});
    let output = '';
    helper.stdout.on('data', data => output += data);
    const [code] = await once(helper, 'exit');
    assert.equal(code, 0, output);
    await until(() => completed, 'original turn completion');
    assert.equal(resolved, count);
    if (service) {
      assert.equal(JSON.parse(output).mcpConfirmed, count);
      ran = (await readFile(root + '/receipts','utf8')) === 'one\n'.repeat(count);
    }
    assert.equal(ran, true);
    assert.equal(posts, count + 1);
    assert.equal(tui.exitCode, null);
    console.log('PASS root daemon', version, route, service || 'command', JSON.stringify({resolved, ran, terminalInputs: 0}));
  } finally {
    await stop(helper);
    await stop(tui);
    ws?.terminate();
    await stop(server);
    model.closeAllConnections();
    model.close();
    await rm(root, {recursive: true, force: true});
  }
}

try {
  execFileSync('/usr/bin/xcrun', ['swiftc', '-package-name', 'autoapprove', '-parse-as-library',
    '-module-cache-path', path.resolve('.build/cache/RootApproval'), '-I', build + '/Modules',
    '-I', path.resolve('Sources/CSQLite'), '-lsqlite3', ...await coreLinkArguments(build), ...await coreSwiftObjects(build),
    'Tests/fixtures/codex-root-approval.swift', '-o', scratch + '/AutoApproveApp'], {stdio: 'inherit', timeout: 150000});
  await copyFile(path.resolve(process.env.AUTOAPPROVE_DAEMON_BIN || build + '/autoapprove'), scratch + '/autoapprove');
  await chmod(scratch + '/autoapprove', 0o700);
  for (const bin of bins) {
    if (mcp) {
      await exercise(bin, 'bound', 'autoapprove', 'get_diagnostics');
      await exercise(bin, 'named', 'cua_driver', 'get_window_state');
      await exercise(bin, 'bound', 'cua_repl', 'js', 'app');
    } else {
      await exercise(bin, 'bound');
      await exercise(bin, 'named');
    }
  }
} finally {
  await rm(scratch, {recursive: true, force: true});
}
