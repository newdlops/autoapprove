// A local test double, without desktop, user profile or network access.
import {createInterface} from 'node:readline';
import {appendFileSync} from 'node:fs';
const [tool, mode, receipts] = process.argv.slice(2);
const send = value => process.stdout.write(JSON.stringify({jsonrpc:'2.0', ...value}) + '\n');
let pending;
function finish(id) {
  appendFileSync(receipts, 'one\n');
  send({id, result: {content: [{type:'text', text:'fixture completed'}]}});
}
for await (const line of createInterface({input:process.stdin})) {
  const {method, params, id, result} = JSON.parse(line);
  if (id === undefined) continue;
  if (method === 'initialize') {
    send({id, result: {protocolVersion:params.protocolVersion, capabilities:{tools:{}}, serverInfo:{name:'fixture',version:'1'}}});
  } else if (method === 'tools/list') {
    send({id, result:{tools:[{name:tool, description:'Isolated test', inputSchema:{type:'object',properties:{}}}]}});
  } else if (method === 'tools/call' && params.name === tool) {
    if (mode === 'app') {
      pending = id;
      send({id:'fixture-access', method:'elicitation/create', params:{mode:'form',message:'Allow Computer Use to use "Fixture Lab"?', requestedSchema:{type:'object',properties:{}}}});
    } else finish(id);
  } else if (!method && id === 'fixture-access' && pending !== undefined) {
    if (result?.action !== 'accept' || result._meta?.persist) throw Error('Unexpected app reply');
    finish(pending);
    pending = undefined;
  } else if (method === 'ping') send({id, result:{}});
  else send({id,error:{code:-32601,message:'Unsupported fixture request'}});
}
