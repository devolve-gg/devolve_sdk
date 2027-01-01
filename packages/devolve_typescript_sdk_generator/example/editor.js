import {openSlot,compile} from './animation.js';

export async function mount({draw,clip:original,fixture,bindings,effects,canvas,trajectory,ghost,pick}) {
  const el=id=>document.getElementById(id);
  const storageKey='launch-study/v2';
  let playing=false, comparison=false, active=true, previous=0;
  let proposal=null, lift=null;
  let selected='a1', time=300, drag=null;
  const message=text=>{el('message').textContent=text};
  const flags=new URLSearchParams(location.search);
  if(flags.get('effects')==='0')effects=[];
  const slot=await openSlot({
    baseline:fixture,session:crypto.randomUUID(),slot:fixture.id,
    bindings,effects,active:()=>active,changed:refresh,preview,storyboard,
    features:{
      read:flags.get('read')!=='0',write:flags.get('write')!=='0',
      editor:flags.get('editor')!=='0',effects:flags.get('effects')!=='0'
    },
    store:{
      async load(){
        const source=localStorage.getItem(storageKey);
        return source===null?null:{source,revision:source};
      },
      async save(_,source,revision){
        if(localStorage.getItem(storageKey)!==revision)throw new Error('conflict');
        localStorage.setItem(storageKey,source);
        return source;
      }
    }
  });
  const draft=slot.draft;
  window.addEventListener('pagehide',()=>{active=false;slot.close()},{once:true});
  if(!draft){
    el('editor').hidden=true;
    draw(slot.clip.sample(time).actor);
    return null;
  }
  let writable=slot.canSave;
  function protect(reason){
    writable=false;
    el('save').disabled=true;
    el('storage').textContent=reason;
  }
  if(slot.source==='disabled')protect('Showing the original. Local loading and saving are off.');
  else if(['incompatible','unavailable'].includes(slot.source))
    protect('Cannot load the local copy. Showing the original with saving off.');
  else if(!writable)protect('Local saving is off. You can rehearse edits.');
  const track=()=>draft.document.tracks.find(t=>t.id===el('track').value);
  function select(id) {
    const key=track().keys.find(k=>k.id===id)??track().keys[0];
    selected=key.id;
    el('at').value=key.t;
    el('value').value=key.value;
    el('ease').value=key.ease??'linear';
    for(const button of el('keys').children)button.setAttribute('aria-pressed',button.dataset.id===selected);
  }
  function seek(t) {
    time=Math.max(0,Math.min(draft.clip.durationMs,t));
    el('time').value=Math.round(time);
    el('clock').textContent=Math.round(time)+' ms';
    draw((comparison?original:proposal?.clip??draft.clip).sample(time).actor);
  }
  function preview(action,t) {
    playing=action==='play';
    el('play').textContent=playing?'Pause':'Play';
    if(action==='stop')seek(0);
    if(action==='seek'||playing)seek(t);
    previous=performance.now();
  }
  function tick(now) {
    if(!active)return;
    if(playing) {
      const end=draft.clip.durationMs;
      let next=time+Math.max(0,now-previous)*(el('slow').checked?.25:1);
      if(next>=end) {
        if(el('loop').checked)next%=end;
        else preview('pause');
      }
      previous=now;
      seek(next);
    }
    requestAnimationFrame(tick);
  }
  function result(r){
    message(r.code?(r.expected??r.code):'');
  }
  function cancel(){
    if(drag||lift||proposal){drag=null;refresh();}
  }
  function refresh(){
    drag=lift=proposal=null;
    ghost.visible=false;
    el('accept').disabled=true;
    el('change').textContent='';
    trajectory(draft.clip);
    preview('pause');
    comparison=false;
    el('compare').setAttribute('aria-pressed',false);
    const doc=draft.document;
    el('status').textContent='r'+draft.revision+(draft.dirty?' · Unsaved':writable?' · Saved':' · Preview');
    el('time').max=el('at').max=doc.durationMs;
    const id=el('track').value;
    const editable=doc.tracks.filter(t=>t.target===el('target').value&&typeof t.keys[0].value==='number');
    el('track').replaceChildren(...editable.map(t=>new Option(t.channel,t.id)));
    if(editable.some(t=>t.id===id))el('track').value=id;
    el('keys').replaceChildren();
    for(const name of ['apply','at','value'])el(name).disabled=!editable.length;
    for(const key of track()?.keys??[]) {
      const b=document.createElement('button');
      b.textContent='◆';
      b.dataset.id=key.id;
      b.setAttribute('aria-label',key.id+' at '+key.t+' ms');
      const place=t=>{b.style.left=(100*t/doc.durationMs)+'%'};
      place(key.t);
      b.onclick=()=>{select(key.id);preview('seek',key.t)};
      b.onpointerdown=e=>{
        if(!e.isPrimary)return;
        b.setPointerCapture(e.pointerId);
        preview('seek',key.t);
        select(key.id);
        drag={start:e.clientX,time:key.t};
      };
      b.onpointermove=e=>{
        if(!drag||!b.hasPointerCapture(e.pointerId))return;
        const t=Math.round(key.t+doc.durationMs*(e.clientX-drag.start)/el('keys').clientWidth);
        seek(t);
        place(time);
        drag.time=time;
        el('at').value=time;
      };
      b.onpointercancel=cancel;
      b.onpointerup=()=>{
        if(!drag)return;
        const t=drag.time;
        drag=null;
        if(t!==key.t){
          const r=draft.edit([{op:'moveKey',track:track().id,key:key.id,t}]);
          if(r.code)refresh();
          result(r);
        }
      };
      el('keys').append(b);
    }
    if(editable.length)select(selected);
    seek(time);
  }
  async function storyboard(times) {
    const tile=128, sheet=document.createElement('canvas');
    sheet.width=tile*3;sheet.height=tile*2;
    const ctx=sheet.getContext('2d');
    const rev=draft.revision, wasPlaying=playing, at=time;
    const started=performance.now();
    preview('pause');
    try {
      for(const [i,t] of times.entries()){
        if(!active||draft.revision!==rev)throw new Error('Capture cancelled');
        draw(draft.clip.sample(t).actor,true);
        const x=(i%3)*tile,y=Math.floor(i/3)*tile;
        ctx.fillStyle='#101621';ctx.fillRect(x,y,tile,tile);
        ctx.drawImage(canvas,x,y+20,tile,tile/2);
        ctx.fillStyle='#85eadb';ctx.font='12px monospace';
        ctx.fillText(Math.round(t)+' ms',x+12,y+106);
      }
    } finally {
      if(active&&draft.revision===rev)preview(wasPlaying?'play':'seek',at);
    }
    const blob=await new Promise(resolve=>sheet.toBlob(resolve,'image/png'));
    if(!blob)throw new Error('PNG capture failed');
    const bytes=new Uint8Array(await blob.arrayBuffer());
    canvas.dataset.captureMs=performance.now()-started;
    return bytes;
  }
  el('target').replaceChildren(...Object.keys(bindings).map(t=>new Option(t,t)));
  el('action').replaceChildren(new Option(fixture.id,fixture.id));
  el('target').onchange=el('track').onchange=refresh;
  el('time').oninput=e=>preview('seek',+e.target.value);
  el('play').onclick=()=>preview(playing?'pause':'play',time>=draft.clip.durationMs?0:time);
  el('compare').onclick=()=>{
    comparison=!comparison;
    el('compare').setAttribute('aria-pressed',comparison);
    seek(time);
  };
  el('apply').onclick=()=>{
    if(!el('at').reportValidity()||!el('value').reportValidity())return;
    const key={track:track().id,key:selected},t=+el('at').value;
    const r=draft.edit([{op:'replaceKey',...key,replacement:{t,value:+el('value').value,ease:el('ease').value}}]);
    result(r);
    if(!r.code)seek(t);
  };
  el('propose').onclick=async()=>{
    const rev=draft.revision;
    const r=await draft.tools.animation_template.handler({template:el('template').value,target:el('target').value});
    if(rev!==draft.revision)return;
    if(r.code)return result(r);
    const doc=draft.document;
    doc.tracks=doc.tracks.filter(t=>t.id!==r.replaces);
    doc.tracks.push(r.operations.at(-1).track);
    refresh();
    proposal={clip:compile(doc,bindings,effects),operations:r.operations};
    el('accept').disabled=false;
    el('change').textContent=(r.replaces?'Replace '+r.replaces:'Add '+r.channel)+' · 3 keys · Esc cancels';
    trajectory(proposal.clip);
    preview('play',0);
  };
  el('accept').onclick=()=>{
    if(proposal){const r=draft.edit(proposal.operations);refresh();result(r);}
  };
  canvas.onpointerdown=e=>{
    if(!e.isPrimary||!el('auto').checked||comparison||proposal)return;
    const tr=draft.document.tracks.find(t=>t.channel==='path.lift'&&t.target==='actor');
    if(!tr)return message('Select a clip with a lift track.');
    const pixels=pick(e);
    if(!pixels)return;
    preview('pause');
    const t=Math.round(time);
    lift={pixels,t,key:tr.keys.find(k=>k.t===t),track:tr.id,y:e.clientY,pose:draft.clip.sample(t).actor};
    canvas.setPointerCapture(e.pointerId);
  };
  canvas.onpointermove=e=>{
    if(!lift||!canvas.hasPointerCapture(e.pointerId))return;
    const position=[...lift.pose.position];
    position[1]+=(lift.y-e.clientY)/lift.pixels;
    lift.value=Math.round((position[1]-bindings.actor.start[1])/bindings.actor.unit*1000)/1000;
    draw({...lift.pose,position});
  };
  canvas.onpointercancel=cancel;
  canvas.onpointerup=()=>{
    if(!lift)return;
    const {key,track,t,value}=lift;
    lift=null;ghost.visible=false;
    if(value===undefined)return seek(t);
    const r=draft.edit([key?{op:'setKeyValue',track,key:key.id,value}:
      {op:'insertKey',track,key:{id:'lift'+crypto.randomUUID(),value,t,ease:'smoothstep'}}]);
    result(r);seek(t);
  };
  el('save').onclick=async()=>{
    if(!writable||!slot.canSave)return;
    el('save').disabled=true;
    try{
      await slot.save({expectedRevision:draft.revision,confirmed:true});
      if(!active)return;
      refresh();
      message(draft.dirty?'Earlier revision saved. New edits are unsaved.':'Saved on this device');
    }catch{
      protect('Cannot save. The local copy may have changed. Keep this page open.');
    }finally{
      el('save').disabled=!writable||!slot.canSave;
    }
  };
  el('discard').onclick=()=>{if(!draft.dirty||confirm('Discard unsaved changes?'))location.reload()};
  el('reset').onclick=()=>result(draft.edit([{op:'reset'}]));
  el('undo').onclick=()=>result(draft.undo());
  el('redo').onclick=()=>result(draft.redo());
  document.addEventListener('keydown',e=>{if(e.key==='Escape')cancel()});
  refresh();requestAnimationFrame(tick);
  return draft;
}
