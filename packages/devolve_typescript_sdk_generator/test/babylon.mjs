import assert from 'node:assert/strict';
import {chromium} from '../../../tool/integration/node_modules/playwright/index.mjs';
import {serve} from '../example/serve.mjs';
const browser=await chromium.launch({channel:process.env.CHROME_CHANNEL??'chrome'});
const server=await serve();
try{
  const page=await browser.newPage();
  page.on('pageerror',console.error);
  await page.goto('http://127.0.0.1:'+server.address().port+'/babylon');
  await page.waitForFunction(()=>window.demo!=null,null,{timeout:10000});
  const result=await page.evaluate(async()=>{
    const {apply,clip,scene,fixture,vectors}=window.demo;
    const {compile}=await import('/animation.js');
    let max=0;
    function check(a,b){
      for(let i=0;i<b.length;i++)max=Math.max(max,Math.abs(a[i]-b[i]));
    }
    function events(list){
      if(JSON.stringify(list.map(e=>[e.id,e.t]))!==JSON.stringify(vectors.events))throw new Error('cue mismatch');
    }
    const initial=scene.useRightHandedSystem;
    for(const [t,...xyz] of vectors.samples)check(apply(clip.sample(t).actor).position,xyz);
    for(const hz of [30,60,120]){
      const cursor=clip.start(),other=clip.start();
      const cues=[];
      for(let i=0;i<=hz;i++){
        const frame=cursor.advance(i*1000/hz);
        const actual=apply(frame.poses.actor);
        check(actual.position,frame.poses.actor.position);
        check(actual.scale,[1,1,1]);check(actual.q,[0,0,0,1]);
        cues.push(...frame.events);
      }
      events(cues);
      other.advance(550);events(other.advance(850).events);
      const reverse=cursor.seek(300);
      if(reverse.events.length)throw new Error('seek emitted cues');
      check(apply(reverse.poses.actor).position,[0,1.2,-.9]);
      cursor.dispose();other.dispose();
    }
    const doc=structuredClone(fixture);
    for(const [channel,value] of [['spin',450],['pitch',30],['scale',[2,3,4]]]){
      doc.tracks.push({id:channel,target:'actor',channel,keys:[{id:channel+'0',t:0,value}]});
    }
    const pose=apply(compile(doc,{actor:vectors.actor}).sample(300).actor);
    check(pose.scale,[2,3,4]);
    const a=Math.SQRT1_2*Math.sin(Math.PI/12),b=Math.SQRT1_2*Math.cos(Math.PI/12);
    check(pose.q.map(v=>v*Math.sign(pose.q[3])),[a,b,-a,b]);
    return {max,unchanged:initial===scene.useRightHandedSystem};
  });
  assert.ok(result.unchanged&&result.max<.0001,JSON.stringify(result));
  console.log('Babylon.js world parity',result);
}finally{await browser.close();server.close();}
