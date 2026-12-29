// Verify the shipped worker and native messaging registration in a disposable Chromium profile.
import {spawn} from 'node:child_process';
import {once} from 'node:events';
import {mkdtemp, mkdir, writeFile, rm, stat} from 'node:fs/promises';
import {setTimeout as wait} from 'node:timers/promises';
import {resolve} from 'node:path';
import assert from 'node:assert/strict';
const root = await mkdtemp('/private/tmp/aa-chrome-integration-');
const binary=resolve(process.argv[2]||'.build/release/autoapprove');
const extension=resolve(process.argv[3]||'Sources/AutoApproveCore/Resources/ChromeBridge');
const host=root+'/host';
const profile=root+'/profile';
const dir=profile+'/NativeMessagingHosts';
const name='com.autoapprove.codex';
await mkdir(dir,{recursive:true});
assert.ok(!binary.includes("'"));
await writeFile(host,"#!/bin/sh\nexec '"+binary+"' \"$@\" --home '"+root+"'\n",{mode:0o700});
await writeFile(dir+'/'+name+'.json',JSON.stringify({name,description:'AutoApprove test',type:'stdio',path:host,
  allowed_origins:['chrome-extension://gaolmfegdbebjiiiejliflpjlamipemo/']}));
const browser=spawn('/Applications/Chromium.app/Contents/MacOS/Chromium',[
  '--headless=new','--user-data-dir='+profile,'--no-first-run','--disable-background-networking',
  '--disable-extensions-except='+extension,'--load-extension='+extension,'--enable-logging=stderr','about:blank'
],{stdio:['ignore','ignore','pipe']});
let log='';
browser.stderr.on('data',data=>log=(log+data).slice(-1200));
const exit=once(browser,'exit');
try {
  for(let n=0;n<180 && !await stat(root+'/chrome.sock').catch(()=>null);n++)await wait(250);
  assert.ok(await stat(root+'/chrome.sock').catch(()=>null),log);
  const cli=spawn(binary,['mcp','--profile','desktop','--home',root],{stdio:['pipe','pipe','inherit'],timeout:25000});
  const finished=once(cli,'exit');
  cli.stdin.write(JSON.stringify({jsonrpc:'2.0',id:1,method:'tools/call',params:{name:'desktop_chrome',arguments:{action:'status'}}})+'\n');
  const [response]=await Promise.race([once(cli.stdout,'data'),finished.then(()=>{throw Error(log)})]);
  cli.stdin.end();
  const result=JSON.parse(response);
  assert.equal(result.result.structuredContent?.connected,true,JSON.stringify(result));
  await finished;
  console.log('Native Chromium extension connection passed');
} finally {
  if(browser.exitCode===null)browser.kill();
  await exit;
  await rm(root,{recursive:true,force:true,maxRetries:3});
}
