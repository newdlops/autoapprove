import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const { Terminal } = require(process.env.AUTOAPPROVE_XTERM_HEADLESS_MODULE || '../extensions/vscode/node_modules/@xterm/headless');
const fixture = JSON.parse(await readFile(new URL('../Tests/fixtures/deletion-guard-codex-wrap.json', import.meta.url), 'utf8'));

async function approvalRows(frame) {
  const terminal = new Terminal({ cols: frame.columns, rows: fixture.rows, allowProposedApi: true });
  try {
    await new Promise(resolve => terminal.write(frame.ansi, resolve));
    const screen = Array.from({ length: fixture.rows }, (_, i) => {
      const row = terminal.buffer.active.getLine(i);
      return { text: row.translateToString(true), wrapped: row.isWrapped };
    });
    const start = screen.findIndex(row => row.text.includes('Would you like to run the following command?'));
    const end = screen.findIndex(row => row.text.includes('Press enter to confirm or esc to cancel'));
    assert.ok(start >= 0 && end > start, 'The raw fixture must contain the approval header and footer');
    return screen.slice(start, end + 1);
  } finally {
    terminal.dispose();
  }
}

function commandRows(dialog) {
  const start = dialog.findIndex(row => row.text.trimStart().startsWith('$ '));
  const menu = dialog.findIndex(row => row.text.includes('1. Yes, proceed'));
  assert.ok(start >= 0 && menu > start);
  return dialog.slice(start, menu).filter(row => row.text.trim().length > 0);
}

for (const columns of [80, 120, 200]) {
  const atWidth = fixture.frames.filter(frame => frame.columns === columns);
  const single = atWidth.find(frame => frame.kind === 'singleLine');
  const hard = atWidth.find(frame => frame.kind === 'hardNewline');
  const path = atWidth.find(frame => frame.kind === 'unbrokenPath');
  assert.equal(atWidth.length, 3);
  assert.ok(single && hard && path);
  assert.ok(!single.command.includes('\n') && hard.command.includes('\n'));
  assert.equal(hard.command.replace('\n', ' '), single.command);

  const singleDialog = await approvalRows(single);
  const hardDialog = await approvalRows(hard);
  assert.deepEqual(singleDialog, hardDialog, 'The full approval and terminal wrap flags must coincide at ' + columns + ' columns');
  const rows = commandRows(singleDialog);
  assert.equal(rows[0].text.trimStart().slice(2), hard.command.split('\n')[0]);
  assert.ok(rows[0].text.length + 1 + rows[1].text.trimStart().split(' ')[0].length > columns);
  assert.ok(rows.every(row => !row.wrapped));

  const pathRows = commandRows(await approvalRows(path));
  assert.equal(pathRows[0].text.trim(), '$ printf %s');
  assert.ok(pathRows.length > 2 && pathRows.every(row => !row.wrapped));
  assert.equal('printf %s ' + pathRows.slice(1).map(row => row.text.trim()).join(''), path.command);
  console.log(columns + ' columns: equal approval for distinct commands, unbroken path spans ' + (pathRows.length - 1) + ' rows');
}
