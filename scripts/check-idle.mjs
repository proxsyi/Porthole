import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createHash} from 'node:crypto';

const [root, bootstrap, expectedToken]=(await readFile(process.argv[2],'utf8')).trim().split('\n');
const origin=new URL(root).origin, code=new URL(bootstrap).hash.slice('#connect-'.length);
const auth={Authorization:'Bearer '+expectedToken};
const pause=ms=>new Promise(resolve=>setTimeout(resolve,ms));
const post=(path,body,headers={})=>fetch(origin+path,{method:'POST',
  headers:{...headers,Origin:origin,'Content-Type':'application/json'},
  body:JSON.stringify(body),signal:AbortSignal.timeout(8000)});
const frame=async()=>{
  const response=await fetch(origin+'/frame',{headers:auth,signal:AbortSignal.timeout(8000)});
  assert.equal(response.status,200);
  assert.equal(response.headers.get('content-type'),'image/jpeg');
  const bytes=Buffer.from(await response.arrayBuffer());
  assert(bytes.length>4&&bytes[0]===255&&bytes[1]===216,'native JPEG');
  return createHash('sha256').update(bytes).digest('hex');
};
const exchange=await post('/bootstrap',{code});
assert.equal(exchange.status,200);
let record=await exchange.json();
assert(record.token===expectedToken&&record.reconnect!==expectedToken);
let ticket=record.reconnect;
assert.equal((await post('/bootstrap',{code})).status,403);
const started=Date.now();
let renewed=false, samples=0;
while(Date.now()-started<185000){
  await frame();samples++;
  if(!renewed&&Date.now()-started>=120000){
    const response=await post('/renew',{previous:ticket},auth);
    assert.equal(response.status,200);
    const previous=ticket;ticket=(await response.json()).reconnect;
    assert(ticket!==previous&&ticket!==expectedToken);
    assert.equal((await post('/resume',{code:previous})).status,403);
    renewed=true;
  }
  await pause(Math.min(10000,Math.max(0,185000-(Date.now()-started))));
}
assert(renewed);
const resumed=await post('/resume',{code:ticket});
assert.equal(resumed.status,200);
record=await resumed.json();
assert(record.token===expectedToken&&record.reconnect!==ticket);
assert.equal((await post('/resume',{code:ticket})).status,403);
const before=await frame(), response=await fetch(origin+'/state',{headers:auth});
assert.equal(response.status,200);
const item=(await response.json()).elements.find(e=>e.role==='button');
assert(item,'synthetic native counter button');
assert.equal((await post('/input',{type:'click',x:item.x+item.width/2,y:item.y+item.height/2},auth)).status,204);
let changed=false;
for(let i=0;i<20&&!changed;i++){await pause(150);changed=(await frame())!==before;}
assert(changed,'native rendered pixel digest changed after click');
console.log('PASS: '+Math.round((Date.now()-started)/1000)+' seconds native HTTP idle, '+samples+' live JPEG checks, renewal and rotated reconnect grant, replay rejected, real native click changed frame. No external app accessed.');
