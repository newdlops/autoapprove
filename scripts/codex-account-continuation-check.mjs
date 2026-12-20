import assert from 'node:assert/strict';
import {createRequire} from 'node:module';
import {execFileSync,spawn} from 'node:child_process';
import {mkdtemp,mkdir,readFile,rm,symlink,writeFile,chmod} from 'node:fs/promises';
import {unlinkSync,symlinkSync} from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import {coreLinkArguments,coreSwiftObjects} from './swift-core-link.mjs';
const require=createRequire(import.meta.url),module=process.env.AUTOAPPROVE_WEBSOCKET_MODULE ? null:process.env.AUTOAPPROVE_PLAYWRIGHT_MODULE||require.resolve('playwright');
const ws=module ? require(path.join(path.dirname(module),'../playwright-core/lib/utilsBundle.js')):{wsServer:require(process.env.AUTOAPPROVE_WEBSOCKET_MODULE).WebSocketServer};
const build=path.resolve(process.env.AUTOAPPROVE_CHECK_BUILD||'.build/debug');
const directory=await mkdtemp('/private/tmp/aa-account-continue-'),cli=directory+'/codex';
const ids=[1,2,3].map(v=>'00000000-0000-4000-8000-'+String(v).padStart(12,'0'));
const offscreen=process.argv.includes('--offscreen'),mode=process.argv.find(v=>v.startsWith('--race='))?.slice(7),lostAck=process.argv.includes('--lost-ack'),servers=[],clients=new Set();
const active=[true,true,false],turns=['turn-1','turn-2','turn-3'];
const rejectHistoryOnce=process.argv.includes('--reject-history-once');
const queueMode=process.argv.find(v=>v.startsWith('--queue='))?.slice(8);
if(queueMode)assert.ok(['retained','late','unavailable','incomplete','all'].includes(queueMode)&&!mode);
const queueReads=[0,0,0];
const pending={id:'pending',input:[{type:'text',text:'private-queue-fixture'}]};
const rejectHistoryAlways=process.argv.includes('--reject-history-always'),lostLoadAck=process.argv.includes('--lost-load-ack');
if(rejectHistoryOnce||rejectHistoryAlways||lostLoadAck)assert.ok(offscreen&&!mode,'Use --offscreen with no other race');
assert.ok(!(rejectHistoryAlways&&(rejectHistoryOnce||lostLoadAck||lostAck)));
let offscreenHistoryReads=0,retainedChecked=false;
let slowInventoryReads = process.argv.includes('--slow-inventory') ? 3 : 0;
let child,goalStatus='active',hydrated=!offscreen,goalPauses=0,goalResumes=0,ordinaryResumes=0,loads=0,raced=false;
const goal=status=>({threadId:ids[0],objective:raced&&mode==='goal'?'Replacement user Goal':'Finish the owned task',status,createdAt:raced&&mode==='goal'?200:100,updatedAt:100,tokenBudget:20000,tokensUsed:200,timeUsedSeconds:12});
const account={activeSessionId:'session-a',sessions:[{sessionId:'session-a',isActive:true,userId:'fixture-user',selectedWorkspaceAccountId:'workspace'}]};
try {
 await mkdir(directory+'/app-server-control');
 await writeFile(cli,`#!${process.execPath}\nimport fs from 'node:fs';import readline from 'node:readline';
const args=process.argv.slice(2),home=process.env.CODEX_HOME;
if(args.join(' ')==='app-server daemon version'){console.log(JSON.stringify({status:'running',backend:'pid',managedCodexPath:process.argv[1],managedCodexVersion:'0.166.0',socketPath:home+'/app-server-control/app-server-control.sock',cliVersion:'0.166.0',appServerVersion:'0.166.0'}));process.exit(0);}
if(args.join(' ')==='app-server daemon restart'){fs.appendFileSync(home+'/restart.log','restart\\n');fs.unlinkSync(home+'/app-server-control/app-server-control.sock');fs.symlinkSync(home+'/daemon-2.sock',home+'/app-server-control/app-server-control.sock');process.exit(0);}
if(args.join(' ')!=='app-server --listen stdio://')process.exit(91);
for await(const line of readline.createInterface({input:process.stdin})){const m=JSON.parse(line);if(m.method==='initialized')continue;let result;if(m.method==='initialize')result={userAgent:'fixture'};else if(m.method==='accountSession/list')result=${JSON.stringify(account)};else process.exit(92);console.log(JSON.stringify({id:m.id,result}));}
`);await chmod(cli,0o700);
 execFileSync('/usr/bin/xcrun',['swiftc','-parse-as-library','-module-cache-path',path.resolve('.build/cache/AccountContinuation'),'-I',build+'/Modules','-I',path.resolve('Sources/CSQLite'),'-lsqlite3',...await coreLinkArguments(build),...await coreSwiftObjects(build),'Tests/fixtures/codex-account-continuation.swift','-o',directory+'/check'],{stdio:'inherit',timeout:120000});
 for(const serverNumber of [1,2,3]){
  const server=http.createServer(),websocket=new ws.wsServer({noServer:true});servers.push({server,websocket});
  server.on('upgrade',(request,socket,head)=>websocket.handleUpgrade(request,socket,head,c=>websocket.emit('connection',c)));
  websocket.on('connection',socket=>{
   const seen=new Set();
   clients.add(socket);socket.on('close',()=>clients.delete(socket));
   socket.on('message',bytes=>{
    const m=JSON.parse(bytes.toString());if(m.method==='initialized')return;
    const index=ids.indexOf(m.params?.threadId),id=ids[index];let result;
    if(serverNumber===1&&mode==='completed'&&index===1&&m.method==='thread/read'&&!seen.has('accountSession/list')){
     raced=true;active[1]=false;
    }
    // Account verification opens a separate connection. Inject changes on the
    // next per-thread read after the retained inventory has been checked.
    if(serverNumber===2&&m.method==='thread/read'&&!seen.has('thread/loaded/list')){
     if(retainedChecked&&index===0&&mode&&mode!=='completed'&&!raced){
      raced=true;
      if(mode==='turn')turns[0]='new-user-turn';
      if(mode==='server'){
       unlinkSync(directory+'/app-server-control/app-server-control.sock');
       symlinkSync(directory+'/daemon-3.sock',directory+'/app-server-control/app-server-control.sock');
      }
     }
     if(index===2)retainedChecked=true;
    }
    seen.add(m.method);
    const row=()=>({id,source:'cli',threadSource:'user',ephemeral:false,parentThreadId:null,cwd:directory,modelProvider:'fixture',status:{type:serverNumber===2&&offscreen&&index===1&&!hydrated?'notLoaded':active[index]?'active':'idle'}});
    switch(m.method){
     case 'initialize':result={userAgent:'fixture'};break;
     case 'accountSession/list':result=mode==='account'&&raced?{...account,sessions:[{...account.sessions[0],userId:'changed-user'}]}:account;break;
     case 'thread/loaded/list':result={data:ids.filter((_,i)=>!(serverNumber===2&&offscreen&&i===1&&!hydrated)),nextCursor:null};break;
     case 'thread/read':assert.ok(index>=0);result={thread:row()};break;
     case 'thread/turns/list':
      if(serverNumber===2&&offscreen&&index===1&&!hydrated){
       assert.equal(m.params.itemsView,'notLoaded');
       offscreenHistoryReads++;
       if(rejectHistoryAlways||(rejectHistoryOnce&&offscreenHistoryReads===1)){
        socket.send(JSON.stringify({id:m.id,error:{code:-32600,message:'history temporarily unavailable'}}));return;
       }
      }
      result={data:[{id:turns[index],status:active[index]?'inProgress':index===2||mode==='completed'&&index===1?'completed':'interrupted'}],nextCursor:null};break;
     case 'thread/queue/list':
      assert.equal(serverNumber,2,'Only check input for a continuation after switching');
      assert.equal(m.params.limit,1);
      queueReads[index]++;
      if(index===1&&queueMode==='unavailable'){
       socket.send(JSON.stringify({id:m.id,error:{code:-32600,message:'queue unavailable'}}));return;
      }
      if(index===1&&queueMode==='incomplete'){result={data:[],nextCursor:'more'};break;}
      const queued = queueMode==='all' || (raced&&mode==='queue'&&index===0) ||
       (index===1&&(queueMode==='retained'||(queueMode==='late'&&queueReads[index]>1)));
      result={data:queued?[pending]:[],nextCursor:null};
      break;
     case 'thread/backgroundTerminals/list':result={data:[],nextCursor:null};break;
     case 'thread/goal/get':result={goal:index===0?goal(goalStatus):index===2?{...goal('paused'),threadId:id,objective:'Already paused control',createdAt:100}:null};break;
     case 'thread/goal/set':
      assert.equal(index,0);assert.equal(m.params.objective,undefined);assert.equal(m.params.tokenBudget,undefined);
      if(m.params.status==='paused'){assert.equal(m.params.origin,'automatic');goalPauses++;goalStatus='paused';}
      else {assert.equal(m.params.status,'active');assert.equal(serverNumber,2);goalResumes++;goalStatus='active';active[0]=true;turns[0]='resumed-goal';}
      result={goal:goal(goalStatus)};break;
     case 'turn/interrupt':assert.ok(index===0||index===1);assert.equal(m.params.turnId,turns[index]);active[index]=false;result={};break;
     case 'thread/resume':assert.equal(serverNumber,2);assert.equal(index,1);assert.equal(active[index],false);assert.equal(m.params.model,undefined);assert.equal(m.params.cwd,undefined);loads++;
      if(lostLoadAck){socket.close();return;}
      hydrated=true;result={thread:row()};break;
     case 'turn/start':
      assert.equal(serverNumber,2);assert.equal(index,1);assert.equal(active[index],false);assert.ok(hydrated);assert.equal(m.params.input.length,1);assert.ok(m.params.input[0].text.length>0);assert.match(m.params.clientUserMessageId,/^[a-f0-9-]{36}$/i);
      assert.equal(m.params.model,undefined);assert.equal(m.params.cwd,undefined);ordinaryResumes++;active[index]=true;turns[index]='resumed-ordinary';if(lostAck){socket.close();return;}result={turn:{id:turns[index],status:'inProgress',items:[]}};break;
     default:throw Error('Unexpected continuation RPC '+m.method);
    }
    const reply = JSON.stringify({id:m.id,result});
    if (serverNumber === 1 && m.method === 'thread/read' && seen.has('thread/loaded/list') && slowInventoryReads > 0) {
     slowInventoryReads--;
     setTimeout(() => socket.send(reply), 3100);
    } else { socket.send(reply); }
   });
  });
  await new Promise((resolve,reject)=>{server.once('error',reject);server.listen(directory+'/daemon-'+serverNumber+'.sock',resolve);});
 }
 await symlink(directory+'/daemon-1.sock',directory+'/app-server-control/app-server-control.sock');
 const blocked=['account','server'].includes(mode);
 const scenario=queueMode ? (queueMode==='all'?'queued-all':'queued') :
  rejectHistoryAlways?'history':lostLoadAck?'lost-load':blocked?'blocked':lostAck?'lost-ack':mode==='completed'?'completed':mode?'skip':'normal';
 child=spawn(directory+'/check',[directory,cli,scenario],{env:{HOME:directory,ZDOTDIR:directory,PATH:'/usr/bin:/bin'},stdio:['ignore','pipe','pipe']});let output='',error='';child.stdout.on('data',c=>output+=c);child.stderr.on('data',c=>error+=c);
 const status=await new Promise(resolve=>child.once('exit',resolve));assert.equal(status,0,error.slice(0,1800));
 assert.equal(JSON.parse(output).verified,true);
 assert.equal(goalPauses,1);
 assert.equal(goalResumes,blocked||mode&&mode!=='completed'||queueMode==='all'?0:1);
 assert.equal(ordinaryResumes,blocked||mode==='completed'||rejectHistoryAlways||lostLoadAck||queueMode?0:1);
 assert.equal(loads,offscreen&&mode!=='completed'&&!blocked&&!rejectHistoryAlways&&(!queueMode||queueMode==='late')?1:0);
 if(queueMode){
  assert.equal(queueReads[1],queueMode==='late'?2:1);
  assert.equal(queueReads[2],0,'Leave the originally idle thread alone');
 }
 assert.equal(await readFile(directory+'/restart.log','utf8'),'restart\n');
 assert.equal(slowInventoryReads, 0);
 if(mode)assert.ok(raced,'The selected race must occur');
 if(rejectHistoryOnce||rejectHistoryAlways)assert.equal(offscreenHistoryReads,2);
 console.log(JSON.stringify({verified:true,goalResumes,ordinaryResumes,idlePausedControlUntouched:!active[2],offscreen,mode,queueMode,queueReads,lostAck,lostLoadAck,loads,offscreenHistoryReads,rejectHistoryAlways,noConfigOverrides:true,noDuplicateOnRestore:true}));
}finally{
 if(child&&child.exitCode===null)child.kill();for(const socket of clients)socket.terminate();for(const {server,websocket} of servers){websocket.close();server.close();}await rm(directory,{recursive:true,force:true});
}
