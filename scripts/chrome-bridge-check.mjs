import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {perform,site} from '../Sources/AutoApproveCore/Resources/ChromeBridge/tabs.js';

const files = new URL('../Sources/AutoApproveCore/', import.meta.url);
const manifest = JSON.parse(await readFile(new URL('Resources/ChromeBridge/manifest.json',files)));
const id = createHash('sha256').update(Buffer.from(manifest.key,'base64')).digest('hex')
  .slice(0,32).replace(/./g,c=>String.fromCharCode(97+parseInt(c,16)));
assert.ok((await readFile(new URL('ChromeBridge.swift',files),'utf8')).includes('chrome-extension://'+id+'/'));
assert.equal(manifest.host_permissions,undefined);
assert.throws(()=>site('file:///tmp/'));
assert.throws(()=>site('https://person@example.org'));
const state = {}, groups = [], tabs = [{id:1,active:true,windowId:7,groupId:-1}];
let last = 1;
const api = {
  storage:{session:{get:async key=>({[key]:state[key]}),set:async values=>Object.assign(state,values)}},
  permissions:{contains:async ({origins})=>origins[0]==='https://example.org/*'},
  tabs:{
    query:async()=>tabs,
    create:async opts=>{
      assert.equal(opts.active,false);
      const tab = {...opts,windowId:7,id:++last,status:'complete'};
      tabs.push(tab);
      return tab;
    },
    group:async ({tabIds,groupId})=>tabs.find(t=>t.id===tabIds[0]).groupId=groupId ?? groups.length+1,
    update:async (id,patch)=>{
      assert.equal(patch.active,false);
      return Object.assign(tabs.find(t=>t.id===id),patch);
    },
    get:async id=>tabs.find(t=>t.id===id),
    remove:async id=>tabs.splice(tabs.findIndex(t=>t.id===id),1)
  },
  tabGroups:{update:async (id,info)=>groups.push({id,...info})},
  scripting:{executeScript:async opts=>[{result:{read:opts.target.tabId}}]}
};
const call=(action,tabID,session='alpha',url='https://example.org/')=>perform(api,{action,session,tabID,url});
await assert.rejects(call('open',null,'alpha','https://other.example/'));
await call('open'); await call('open'); await call('open',null,'beta');
assert.equal(groups.length,2);
assert.equal((await call('list')).tabs.length,2);
assert.deepEqual(await call('read',2),{read:2});
await assert.rejects(call('read',2,'beta'));
await assert.rejects(call('close',1));
tabs.push({id:5,groupId:1,active:false});
await assert.rejects(call('close',5));
tabs[1].active=true;
await assert.rejects(call('click',2));
await assert.rejects(call('close',2));
tabs[1].active=false;
tabs[1].groupId=-1;
await assert.rejects(call('fill',2));
tabs[2].url='https://other.example/';
await assert.rejects(call('read',3));
await call('close',3);
assert.deepEqual(tabs.map(t=>t.id),[1,2,4,5]);
console.log('Chrome permissions, group isolation and focus checks passed');
