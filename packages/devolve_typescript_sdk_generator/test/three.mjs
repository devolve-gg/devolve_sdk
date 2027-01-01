import assert from 'node:assert/strict';
import {chromium} from '../../../tool/integration/node_modules/playwright/index.mjs';
import {serve} from '../example/serve.mjs';
const browser=await chromium.launch({channel:process.env.CHROME_CHANNEL??'chrome'});
const server=await serve();
try {
  const page=await browser.newPage();
  page.on('pageerror',console.error);
  await page.goto('http://127.0.0.1:'+server.address().port);
  await page.waitForFunction(()=>window.workshop!=null,null,{timeout:10000});
  const report=await page.evaluate(async()=>{
    const {clip,vectors,draw,read,fixture,bindings}=window.study;
    let maxError=0;
    const near=(a,b)=>a.forEach((x,i)=>{
      const error=Math.abs(x-b[i]);
      if(!(error<1e-4))throw new Error(JSON.stringify({a,b}));
      maxError=Math.max(maxError,error);
    });
    for (const [t,...xyz] of vectors.samples) {
      draw(clip.sample(t).actor);
      near(read().position,xyz);
      near(read().scale,[1,1,1]);
      near(read().q,[0,0,0,1]);
      near(read().socket,[xyz[0],xyz[1],xyz[2]+.32]);
    }
    const sequences=[];
    for(const hz of [30,60,120]){
      const player=clip.start(),other=clip.start(),cues=[];
      for(let i=0;i<=hz;i++){
        const t=i*1000/hz;
        const {events,poses}=player.advance(t);
        cues.push(...events);
        draw(poses.actor);
        const smooth=x=>x*x*(3-2*x);
        const progress=t<600?.9*t/600:.9+.1*smooth((t-600)/400);
        const lift=t>600?0:1.2*smooth(Math.min(t,600-t)/300);
        near(read().position,[0,lift,-2*progress]);
      }
      sequences.push(cues);
      other.advance(550);
      sequences.push(other.advance(850).events);
      const frame=player.seek(300);
      if(frame.events.length)throw new Error('audible seek');
      draw(frame.poses.actor);
      near(read().position,[0,1.2,-.9]);
      player.dispose();other.dispose();
    }
    const {compile}=await import('/animation.js');
    const doc=structuredClone(fixture);
    for(const [channel,value] of [['spin',450],['pitch',30],['scale',[2,3,4]]]){
      doc.tracks.push({id:channel,target:'actor',channel,keys:[{id:channel+'0',t:0,value}]});
    }
    draw(compile(doc,bindings).sample(300).actor);
    near(read().scale,[2,3,4]);
    const a=Math.SQRT1_2*Math.sin(Math.PI/12),b=Math.SQRT1_2*Math.cos(Math.PI/12);
    const q=read().q;
    near(q.map(x=>x*Math.sign(q[3])),[a,b,-a,b]);
    return {maxError,sequences:sequences.map(seq=>seq.map(e=>[e.id,e.t]))};
  });
  for(const seq of report.sequences)assert.deepEqual(seq,[['hit',600],['dust',600]]);
  console.log('Three.js parity',report.maxError,browser.version());
  await page.waitForFunction(()=>window.workshop!=null,null,{timeout:5000});
  await page.fill('#at','650');
  await page.click('#apply');
  const stats=await page.evaluate(async()=>{
    const d=window.workshop;
    const call=(name,args={})=>d.tools['animation_'+name].handler(args);
    const {session,slot,revision}=await call('get');
    const patch={session,slot,expectedRevision:revision,requestId:'raise',
      operations:[{op:'setKeyValue',track:'jump',key:'j1',value:1.5}]};
    const stale=await call('patch',{...patch,requestId:'old',expectedRevision:0});
    const edit=await call('patch',patch);
    const retry=await call('patch',patch);
    const jump=d.clip.sample(300).actor.position;
    await call('preview',{action:'seek',timeMs:600});
    const before=window.study.read();
    const image=await call('storyboard');
    const after=window.study.read();
    if(JSON.stringify(before)!==JSON.stringify(after))throw new Error('capture changed frame');
    const data=btoa(Array.from(image.bytes,b=>String.fromCharCode(b)).join(''));
    const wire=JSON.stringify([{type:'text',text:JSON.stringify(image.metadata)},{type:'image',mimeType:'image/png',data}]);
    return {revision,stale,edit,retry,jump,data,wire:wire.length,size:image.bytes.length,ms:window.study.canvas.dataset.captureMs};
  });
  assert.equal(stats.revision,1);
  assert.equal(stats.stale.code,'revision_conflict');
  assert.equal(stats.edit.revision,2);
  assert.deepEqual(stats.retry,stats.edit);
  assert.equal(stats.jump[1],1.5);
  assert.ok(stats.size<131072);
  assert.match(stats.data,/^iVBOR/);
  if(process.env.STORYBOARD) (await import('node:fs')).writeFileSync(process.env.STORYBOARD,Buffer.from(stats.data,'base64'));
  console.log('PNG bytes',stats.size,'MCP bytes',stats.wire,'ms',stats.ms);
  await page.click('#undo');
  assert.equal(await page.evaluate(()=>window.workshop.clip.sample(300).actor.position[1]),1.2);
  await page.click('#redo');
  await page.click('#save');
  await page.reload();
  await page.waitForFunction(()=>window.workshop!=null,null,{timeout:5000});
  assert.deepEqual(await page.evaluate(()=>window.workshop.document.tracks.map(t=>t.keys[1].t)),[650,300]);
  assert.equal(await page.evaluate(()=>window.workshop.clip.sample(300).actor.position[1]),1.5);
  await page.click('#propose');
  await page.waitForSelector('#accept:enabled');
  assert.equal(await page.evaluate(()=>window.workshop.revision),0);
  await page.click('#accept');
  assert.equal(await page.evaluate(()=>window.workshop.clip.sample(500).actor.position[1]),1);
  await page.click('#undo');
  await page.check('#auto');
  const point=await page.evaluate(async()=>{
    await window.workshop.tools.animation_preview.handler({action:'seek',timeMs:600});
    return window.study.screenPoint();
  });
  await page.mouse.move(...point);
  await page.mouse.down();
  await page.mouse.move(point[0],point[1]-35,{steps:5});
  await page.mouse.up();
  assert.equal(await page.evaluate(()=>window.workshop.revision),3);
  assert.ok(await page.evaluate(()=>window.workshop.clip.sample(600).actor.position[1]>.05));
  const key=await page.locator('[data-id="a1"]').boundingBox();
  await page.mouse.move(key.x+20,key.y+20);
  await page.mouse.down();
  await page.mouse.move(key.x-60,key.y+20,{steps:4});
  await page.keyboard.press('Escape');
  await page.mouse.up();
  assert.equal(await page.evaluate(()=>window.workshop.revision),3);
  await page.setViewportSize({width:375,height:812});
  assert.ok(await page.evaluate(()=>document.documentElement.scrollWidth<=375));

  // Roll back local writes before disabling the saved-document reader.
  const stored=()=>page.evaluate(()=>localStorage.getItem('launch-study/v2'));
  const snapshot=await stored();
  assert.ok(snapshot);
  const openStudy=async(query,height,locked)=>{
    await page.goto('http://127.0.0.1:'+server.address().port+'/'+query);
    await page.waitForFunction(()=>window.workshop!=null,null,{timeout:5000});
    assert.equal(await page.evaluate(()=>window.workshop.clip.sample(300).actor.position[1]),height);
    assert.equal(await page.isDisabled('#save'),locked);
  };
  await openStudy('?write=0',1.5,true);
  await page.click('#reset');
  await page.evaluate(()=>document.getElementById('save').onclick());
  assert.equal(await stored(),snapshot);
  await openStudy('?read=0',1.2,true);
  assert.equal(await stored(),snapshot);
  await openStudy('?write=0',1.5,true);
  await openStudy('',1.5,false);
  assert.equal(await stored(),snapshot);
  await page.goto('http://127.0.0.1:'+server.address().port+'/?editor=0');
  await page.waitForFunction(()=>window.workshop===null);
  assert.equal(await page.isVisible('#editor'),false);
  assert.equal(await page.evaluate(()=>window.study.read().position[1]),1.5);
  await openStudy('?effects=0',1.5,false);
  assert.deepEqual(await page.evaluate(()=>window.workshop.clip.eventsBetween(0,700).map(e=>e.id)),['hit']);
  await openStudy('',1.5,false);

  // A newer writer or an incompatible payload must survive an older tab.
  const future=JSON.stringify({...JSON.parse(snapshot),version:999});
  await page.evaluate(raw=>localStorage.setItem('launch-study/v2',raw),future);
  await page.click('#save');
  assert.equal(await page.isDisabled('#save'),true);
  assert.equal(await stored(),future);
  await openStudy('',1.2,true);
  assert.equal(await stored(),future);
  await page.evaluate(()=>localStorage.setItem('launch-study/v2','{'));
  await openStudy('',1.2,true);
  assert.equal(await stored(),'{');
  console.log('Read-only rehearsal, rollback, recovery and incompatible local copies passed');
} finally { await browser.close();server.close(); }
