// Run only in a new headless Chromium profile with a loopback fixture.
import {createServer} from 'node:http';
import {spawn} from 'node:child_process';
import {once} from 'node:events';
import {mkdtemp,readFile,writeFile,copyFile,rm,mkdir} from 'node:fs/promises';
import assert from 'node:assert/strict';
const root = await mkdtemp('/private/tmp/aa-tabs-');
const folder = root+'/extension';
const source = 'Sources/AutoApproveCore/Resources/ChromeBridge/';
const server = createServer((req,res)=>{
  res.setHeader('content-type','text/html');
  if(req.method==='POST'){
    let data='';
    req.on('data',part=>data+=part);
    req.on('end',()=>{res.end('ok');server.emit('report',JSON.parse(data))});
  } else res.end('<body>Fixture<input id="q"><button id="go" onclick="document.body.append(document.querySelector(\'#q\').value)">Go</button></body>');
});
server.listen(0,'127.0.0.1');
await once(server,'listening');
const url = 'http://127.0.0.1:'+server.address().port+'/';
await mkdir(folder);
const manifest = JSON.parse(await readFile(source+'manifest.json'));
manifest.host_permissions=['http://127.0.0.1/*'];
delete manifest.optional_host_permissions;
await writeFile(folder+'/manifest.json',JSON.stringify(manifest));
await copyFile(source+'tabs.js',folder+'/tabs.js');
await writeFile(folder+'/worker.js',`
import {perform} from './tabs.js';
const url=${JSON.stringify(url)};
const wait = () => new Promise(r=>setTimeout(r,150));
async function exercise(){
  try {
    await wait();
    const active = async () => (await chrome.tabs.query({active:true})).map(t=>t.id).join(',');
    const before = await active();
    const run = (action,tabID,extra={})=>perform(chrome,{action,session:'test',tabID,url,...extra});
    const {tabID} = await run('open');
    const other = await run('open');
    for(let i=0;i<60 && (await chrome.tabs.get(tabID)).status!=='complete';i++) await wait();
    const group = await chrome.tabGroups.get((await chrome.tabs.get(tabID)).groupId);
    await run('fill',tabID,{selector:'#q',value:'Background OK'});
    await run('click',tabID,{selector:'#go'});
    const {text} = await run('read',tabID);
    const during = await active();
    const together = (await chrome.tabs.get(other.tabID)).groupId===group.id;
    await run('close',tabID);await run('close',other.tabID);
    await fetch(url,{method:'POST',body:JSON.stringify({before,during,after:await active(),text,together,title:group.title})});
  } catch(e) {await fetch(url,{method:'POST',body:JSON.stringify({error:String(e)})});}
} exercise();
`);
const child=spawn('/Applications/Chromium.app/Contents/MacOS/Chromium',[
  '--enable-logging=stderr','--vmodule=extension*=1','--headless=new','--user-data-dir='+root+'/profile','--no-first-run','--disable-background-networking',
  '--disable-extensions-except='+folder,'--load-extension='+folder,'about:blank'
],{stdio:['ignore','ignore','pipe']});
let log='';
child.stderr.on('data',d=>log=(log+String(d).split('\n').filter(x=>/extension|ERROR|Failed/i.test(x)).join('\n')).slice(-2000));
const exit=once(child,'exit');
let timer;
try {
  const [report]=await Promise.race([once(server,'report'),exit.then(()=>{throw Error(log)}),
      new Promise((_,reject)=>{timer=setTimeout(()=>reject(Error(log||'timeout')),80000)})]);
  console.log(report);
  assert.ok(!report.error && report.before && report.together);
  assert.equal(report.title,'Codex · test');
  assert.equal(report.before,report.during);
  assert.equal(report.before,report.after);
  assert.match(report.text,/Background OK/);
} finally {
  clearTimeout(timer);
  if(child.exitCode===null) child.kill();
  await exit;
  server.close();
  await rm(root,{recursive:true,force:true,maxRetries:3});
}
