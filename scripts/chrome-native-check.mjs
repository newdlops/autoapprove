import {spawn} from 'node:child_process';
import {mkdtemp,rm,stat} from 'node:fs/promises';
import {once} from 'node:events';
import {setTimeout as wait} from 'node:timers/promises';
import assert from 'node:assert/strict';
const home=await mkdtemp('/private/tmp/aa-chrome-native-');
const binary=process.argv[2]||'.build/release/autoapprove';
const start=args=>spawn(binary,[...args,'--home',home],{stdio:['pipe','pipe','inherit']});
const host=start(['chrome-extension://gaolmfegdbebjiiiejliflpjlamipemo/']);
const mcp=start(['mcp','--profile','desktop']);
const timer=setTimeout(()=>{host.kill();mcp.kill()},30000);
try {
  for(let n=0;n<150 && !await stat(home+'/chrome.sock').catch(()=>null);n++)await wait(100);
  assert.ok((await stat(home+'/chrome.sock')).isSocket());
  const threadId='09999999-9999-4999-8999-999999999999';
  const params={name:'desktop_chrome',arguments:{action:'status'},_meta:{threadId}};
  mcp.stdin.write(JSON.stringify({jsonrpc:'2.0',id:1,method:'tools/call',params})+'\n');
  let bytes=Buffer.alloc(0);
  while(bytes.length<4 || bytes.length<4+bytes.readUInt32LE(0)){
    const chunk=await Promise.race([once(host.stdout,'data'),once(mcp.stdout,'data').then(([d])=>{throw Error(String(d))}),once(host,'exit').then(()=>{throw Error('Host disconnected')})]);
    bytes=Buffer.concat([bytes,chunk[0]]);
  }
  const {id,command}=JSON.parse(bytes.subarray(4));
  assert.deepEqual(command,{action:'status',session:threadId});
  const reply=Buffer.from(JSON.stringify({id,result:{connected:true}}));
  const length=Buffer.alloc(4);length.writeUInt32LE(reply.length);
  host.stdin.write(length);host.stdin.write(reply);
  const [response]=await once(mcp.stdout,'data');
  assert.equal(JSON.parse(response).result.structuredContent.connected,true);
  console.log('MCP → native host → MCP passed');
} finally {
  clearTimeout(timer);
  mcp.stdin.end();host.stdin.end();
  await Promise.all([host,mcp].map(c=>c.exitCode===null && !c.signalCode?once(c,'exit'):null));
  await rm(home,{recursive:true,force:true});
}
