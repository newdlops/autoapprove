// Isolated stdin and local Unix socket only. No running app or agent receives a request.
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {once} from 'node:events';
import {mkdtemp, rm} from 'node:fs/promises';
import {createServer} from 'node:net';
import path from 'node:path';
import {createInterface} from 'node:readline';

const binary = path.resolve(process.argv[2] || '.build/debug/autoapprove');
const home = await mkdtemp('/private/tmp/aa-cancel-');
const held = [], calls = [], replies = [];
const sockets = new Set();
const reply = socket => socket.end(JSON.stringify({result: {ok: true}}) + '\n');
let resume;
const full = new Promise(resolve => { resume = resolve; });
const server = createServer(socket => {
  sockets.add(socket);
  socket.on('close', () => sockets.delete(socket));
  const input = createInterface({input: socket});
  input.once('line', line => {
    const {tool, probe} = JSON.parse(line).params;
    if (tool === 'disconnect') { reply(socket); return; }
    assert.equal(tool, 'get_diagnostics');
    calls.push(probe);
    if (calls.length > 4) reply(socket);
    else {
      held.push(socket);
      if (held.length === 4) resume();
    }
  });
});
let child, closed, timeout;
try {
  server.listen(path.join(home, 'bridge.sock'));
  await once(server, 'listening');
  child = spawn(binary, ['--home', home, 'mcp'], {
    cwd: home, env: {HOME: home, CFFIXED_USER_HOME: home, AUTOAPPROVE_HOME: home, TMPDIR: home, PATH: '/usr/bin:/bin'},
    stdio: ['pipe', 'pipe', 'inherit']
  });
  closed = once(child, 'close');
  const reader = createInterface({input: child.stdout});
  const send = message => child.stdin.write(JSON.stringify({jsonrpc: '2.0', ...message}) + '\n');
  const run = id => send({id, method: 'tools/call', params: {name: 'get_diagnostics', arguments: {probe: id}}});
  const test = async () => {
    const ping = new Promise(resolve => reader.on('line', line => {
      const response = JSON.parse(line);
      replies.push(response.id);
      if (response.id === 'ready') resolve();
    }));
    for (let i = 1; i <= 4; i++) run(i);
    await full;
    run(99);
    send({method: 'notifications/cancelled', params: {requestId: 99}});
    run('99');
    send({id: 'ready', method: 'ping'});
    await ping;
    reply(held.shift());
    const answer = new Promise(resolve => reader.on('line', line => {
      if (JSON.parse(line).id === '99') resolve();
    }));
    await answer;
    assert.deepEqual(calls.slice(4), ['99']);
    child.stdin.end();
    for (const socket of held) reply(socket);
    assert.equal((await closed)[0], 0);
    assert.ok(!replies.includes(99));
    assert.equal(replies.length, 6);
  };
  await Promise.race([test(), new Promise((_, reject) => {
    timeout = setTimeout(() => reject(new Error('Timed out waiting for isolated MCP calls')), 45000);
  })]);
  console.log('PASS MCP cancellation discards pending work and distinguishes numeric and string IDs');
} finally {
  clearTimeout(timeout);
  if (child && child.exitCode === null && child.signalCode === null) { child.kill(); await closed; }
  for (const socket of sockets) socket.destroy();
  if (server.listening) await new Promise(resolve => server.close(resolve));
  await rm(home, {recursive: true, force: true});
}
