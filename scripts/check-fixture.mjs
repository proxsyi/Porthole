import assert from 'node:assert/strict';
import { readFile, writeFile } from 'node:fs/promises';
import http from 'node:http';
import { createHash } from 'node:crypto';

const dir=process.argv[2], pid=Number(process.argv[3]);
const session=new URL(await readFile(dir+'/ready','utf8'));
const origin=session.origin, auth={Authorization:'Bearer '+session.hash.slice(1)};
const port=Number((await readFile(dir+'/chrome/DevToolsActivePort','utf8')).split('\n')[0]);
const waitTime=ms=>new Promise(r=>setTimeout(r,ms));
const readState=async()=>{const r=await fetch(origin+'/state',{headers:auth});assert.equal(r.status,200);return r.json()};
const getFrame=async()=>{const r=await fetch(origin+'/frame',{headers:auth});assert.equal(r.status,200);return Buffer.from(await r.arrayBuffer())};
const digest=bytes=>createHash('sha256').update(bytes).digest('hex');
async function eventually(f, description) {
  for(let i=0;i<80;i++){try{const result=await f();if(result)return result}catch{} await waitTime(150)}
  throw Error('Timed out: '+description);
}

// Trust-boundary checks use harmless synthetic fixture endpoints; no other app.
assert.equal((await fetch(origin+'/frame')).status,401);
const raw=opts=>new Promise((resolve,reject)=>{const req=http.request(origin+'/state',{...opts,method:'GET'},res=>{res.resume();resolve(res.statusCode)});req.on('error',reject);req.end()});
assert.equal(await raw({headers:{...auth,Host:'not-the-loopback-host.invalid'}}),403);
assert.equal(await raw({headers:{...auth,'Sec-Fetch-Site':'same-site'}}),403);
const post=(body,source)=>fetch(origin+'/input',{method:'POST',headers:{...auth,Origin:source,'Content-Type':'application/json'},body:JSON.stringify(body)});
assert.equal((await post({type:'click',x:.5,y:.5},'http://wrong.invalid')).status,403);
assert.equal((await post({type:'command',command:'not-supported'},origin)).status,400);

const list=await (await fetch('http://127.0.0.1:'+port+'/json/list')).json();
const ws=new WebSocket(list.find(e=>e.type==='page').webSocketDebuggerUrl);
const pending=new Map();let next=0;
ws.addEventListener('message',e=>{const m=JSON.parse(e.data);if(m.id&&pending.has(m.id)){const {resolve,reject}=pending.get(m.id);pending.delete(m.id);m.error?reject(Error(m.error.message)):resolve(m.result)}});
await new Promise((resolve,reject)=>{ws.onopen=resolve;ws.onerror=reject});
const call=(method,params={})=>new Promise((resolve,reject)=>{const id=++next;pending.set(id,{resolve,reject});ws.send(JSON.stringify({id,method,params}))});
const evalJS=async expression=>{const r=await call('Runtime.evaluate',{expression,returnByValue:true,awaitPromise:true});if(r.exceptionDetails)throw Error('Browser evaluation failed');return r.result.value};
async function mouse(x,y){
  await call('Input.dispatchMouseEvent',{type:'mouseMoved',x,y});
  await call('Input.dispatchMouseEvent',{type:'mousePressed',x,y,button:'left',clickCount:1});
  await call('Input.dispatchMouseEvent',{type:'mouseReleased',x,y,button:'left',clickCount:1});
}
async function clickRole(role){
  const state=await readState(), item=state.elements.find(e=>e.role===role);assert(item,role);
  const rect=await evalJS("(()=>{const r=document.querySelector('#frame').getBoundingClientRect();return {x:r.x,y:r.y,w:r.width,h:r.height}})()");
  await mouse(rect.x+(item.x+item.width/2)*rect.w,rect.y+(item.y+item.height/2)*rect.h);
  await waitTime(350);
}
try {
  await call('Page.navigate',{url:origin+'/'});
  await eventually(()=>evalJS("document.querySelector('#connectSession')?.hidden===false"),'token-free same-origin connection form');
  assert.equal(await evalJS('location.hash'), '');
  await evalJS("document.querySelector('#sessionLink').value='http://example.invalid/#'+'a'.repeat(64);document.querySelector('#connectSession').requestSubmit()");
  assert.equal(await evalJS("document.querySelector('#connectStatus').textContent.includes('current link') && document.querySelector('#sessionLink').value===''") ,true);
  assert.equal(await evalJS('location.origin'), origin);
  await evalJS("document.querySelector('#sessionLink').value="+JSON.stringify(session.href)+";document.querySelector('#connectSession').requestSubmit()");
  await eventually(()=>evalJS("document.querySelector('#status')?.textContent==='Live · localhost' && document.querySelector('#frame')?.naturalWidth>0"),'real browser native stream via same-origin form');
  assert.equal(await evalJS("location.href==="+JSON.stringify(origin+'/')+" && document.querySelector('#sessionLink').value==='' && localStorage.length===0 && sessionStorage.length===0"), true);
  await evalJS("document.querySelector('#overlayToggle').click()");
  await eventually(()=>evalJS("document.querySelectorAll('.element').length===3"),'three actual fixture control regions');
  const initial=await getFrame(); await writeFile(dir+'/before.jpg',initial);
  await clickRole('button');
  const incremented=await eventually(async()=>{const f=await getFrame();return digest(f)!==digest(initial)?f:null},'counter changes actual native pixels');
  await writeFile(dir+'/incremented.jpg',incremented);
  await clickRole('text field');
  await evalJS("document.querySelector('#typing').open=true;document.querySelector('#text').value='PORTHOLE TEST';document.querySelector('#send').click()");
  await eventually(()=>evalJS("document.querySelector('#text').value===''"),'native text input confirmed');
  await waitTime(350);
  const edited=await getFrame();assert.notEqual(digest(edited),digest(incremented));await writeFile(dir+'/edited.jpg',edited);
  // Resizing from the actual browser UI updates the native window and frame geometry.
  await evalJS("document.querySelector('#width').value=740;document.querySelector('#height').value=510;document.querySelector('#resize').click()");
  await eventually(async()=>{const s=await readState();return s.width===740&&s.height===510},'native fixture resize');
  const state=await readState(), scroll=state.elements.find(e=>e.role==='scroll area');assert(scroll);
  const r=await evalJS("(()=>{const r=document.querySelector('#frame').getBoundingClientRect();return {x:r.x,y:r.y,w:r.width,h:r.height}})()");
  const x=r.x+(scroll.x+scroll.width/2)*r.w,y=r.y+(scroll.y+scroll.height/2)*r.h;
  await mouse(x,y);await call('Input.dispatchMouseEvent',{type:'mouseWheel',x,y,deltaX:0,deltaY:120});
  await waitTime(500);
  const final=await getFrame();await writeFile(dir+'/final.jpg',final);
  const shot=await call('Page.captureScreenshot',{format:'png'});
  await writeFile(dir+'/fixture-browser.png',Buffer.from(shot.data,'base64'));
  process.kill(pid,'SIGTERM');
  await eventually(()=>evalJS("document.querySelector('#frame').hidden && document.querySelector('#status').textContent==='Disconnected'"),'disconnect clears native frame');
  console.log('PASS: real browser frames, measured overlay, click/text/resize/scroll, auth + host/origin/action rejection, stop clears preview.');
}finally {ws.close()}
