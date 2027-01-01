import * as T from './three.module.js';
import {compile} from './animation.js';
const fixture=await (await fetch('/launch-strike.json')).json();
const vectors=await (await fetch('/vectors.json')).json();
const bindings={actor:vectors.actor};
const effects=['landing-dust'];
const clip=compile(fixture,bindings,effects);

const canvas=document.querySelector('canvas');
const renderer=new T.WebGLRenderer({canvas,antialias:true});
const scene=new T.Scene();
scene.background=new T.Color(0x1c293e);
const camera=new T.OrthographicCamera(-2.2,2.2,1.1,-1.1,.01,100);
camera.position.set(-5,2.8,1.6);
camera.lookAt(0,.55,-1);
const grid=new T.GridHelper(10,40,0x3a7485,0x30445d);
grid.position.y=-.16;
scene.add(grid);
const light=new T.DirectionalLight(0xfff7eb,3);
light.position.set(-3,5,3);
scene.add(light,new T.HemisphereLight(0xd2ebff,0x536b96,1.6));
const parent=new T.Group(),actor=new T.Group(),socket=new T.Group();
scene.add(parent);
parent.position.x=.35;
parent.add(actor);
actor.add(socket);
socket.position.z=.32;
function mesh(root,geometry,color,x,y,z){
  const obj=new T.Mesh(geometry,new T.MeshStandardMaterial({color}));
  obj.position.set(x,y,z);
  root.add(obj);
  return obj;
}
for(const z of [0,-2]) mesh(scene,new T.CylinderGeometry(.34,.39,.08,48),0x43868c,0,-.15,z);
mesh(actor,new T.CapsuleGeometry(.11,.34,6,16),0xe1ecff,0,0,0).rotation.x=Math.PI/2;
mesh(actor,new T.BoxGeometry(.52,.055,.15),0xff8f46,0,0,.08);
mesh(actor,new T.SphereGeometry(.09,20,12),0x226790,0,.065,-.1);
mesh(socket,new T.CylinderGeometry(.06,.09,.12,12),0x53dbcf,0,0,0).rotation.x=Math.PI/2;
const path=new T.Line(new T.BufferGeometry(),new T.LineDashedMaterial({color:0x82d9cb,dashSize:.04,gapSize:.04}));
const ghost=mesh(scene,new T.SphereGeometry(.1,12,8),0x82d9cb,0,0,0);
ghost.material.wireframe=true;
ghost.visible=false;
scene.add(path);
function trajectory(clip) {
  path.geometry.dispose();
  path.geometry=new T.BufferGeometry().setFromPoints(Array.from({length:61},(_,i)=>
    new T.Vector3(...clip.sample(clip.durationMs*i/60).actor.position)));
  path.computeLineDistances();
}
function pick(e) {
  const rect=canvas.getBoundingClientRect(), ray=new T.Raycaster();
  ray.setFromCamera(new T.Vector2(2*(e.clientX-rect.left)/rect.width-1,1-2*(e.clientY-rect.top)/rect.height),camera);
  if(!ray.intersectObject(actor,true).length)return;
  actor.getWorldPosition(ghost.position);
  ghost.visible=true;
  const top=ghost.position.clone().add(new T.Vector3(0,1,0)).project(camera);
  const bottom=ghost.position.clone().project(camera);
  return (top.y-bottom.y)*rect.height/2;
}
function draw(pose,clean=false) {
  path.visible=!clean;
  actor.position.copy(parent.worldToLocal(new T.Vector3(...pose.position)));
  actor.rotation.set(pose.pitch*Math.PI/180,pose.spin*Math.PI/180,0,'YXZ');
  actor.scale.fromArray(pose.scale);
  renderer.render(scene,camera);
}
function read() {
  const xyz=new T.Vector3(),q=new T.Quaternion(),scale=new T.Vector3();
  actor.matrixWorld.decompose(xyz,q,scale);
  return {position:xyz.toArray(),scale:scale.toArray(),q:q.toArray(),socket:socket.getWorldPosition(new T.Vector3()).toArray()};
}
draw(clip.sample(300).actor);
function screenPoint(){
  const p=actor.getWorldPosition(new T.Vector3()).project(camera);
  const r=canvas.getBoundingClientRect();
  return [r.left+(1+p.x)*r.width/2,r.top+(1-p.y)*r.height/2];
}
window.study={draw,read,screenPoint,clip,vectors,bindings,fixture,effects,canvas,trajectory,ghost,pick};

const {mount}=await import('./editor.js');
window.workshop=await mount(window.study);
