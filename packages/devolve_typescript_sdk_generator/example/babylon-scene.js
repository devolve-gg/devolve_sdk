import {compile} from './animation.js';
const B=globalThis.BABYLON;
const fixture=await (await fetch('/launch-strike.json')).json();
const vectors=await (await fetch('/vectors.json')).json();
const clip=compile(fixture,{actor:vectors.actor},['landing-dust']);
const engine=new B.Engine(document.querySelector('canvas'),true);
const scene=new B.Scene(engine);
const camera=new B.ArcRotateCamera('view',3.6,1.13,4,new B.Vector3(0,.6,1),scene);
scene.activeCamera=camera;
new B.HemisphericLight('sky',new B.Vector3(0,1,0),scene);
const parent=new B.TransformNode('rack',scene);
parent.position.set(1,0,1);
parent.rotation.y=.35;
const actor=B.MeshBuilder.CreateBox('actor',{width:.28,height:.18,depth:.46},scene);
actor.parent=parent;
const socket=B.MeshBuilder.CreateSphere('socket',{diameter:.13},scene);
socket.parent=actor;
socket.position.z=-.25;
socket.material=new B.StandardMaterial('beacon',scene);
socket.material.emissiveColor=new B.Color3(.1,.8,.6);
for(const z of [0,2]){
  const pad=B.MeshBuilder.CreateCylinder('pad'+z,{height:.08,diameter:.72},scene);
  pad.position.set(0,-.135,z);
}
function apply(pose){
  // Reflect Z and reverse axial X/Y rotations for left-handed scenes.
  const sign=scene.useRightHandedSystem?1:-1;
  const [x,y,z]=pose.position;
  const world=B.Matrix.Compose(B.Vector3.FromArray(pose.scale),
    B.Quaternion.RotationYawPitchRoll(sign*pose.spin*Math.PI/180,sign*pose.pitch*Math.PI/180,0),
    new B.Vector3(x,y,sign*z));
  const local=world.multiply(B.Matrix.Invert(parent.computeWorldMatrix(true)));
  actor.rotationQuaternion??=B.Quaternion.Identity();
  local.decompose(actor.scaling,actor.rotationQuaternion,actor.position);
  scene.render();
  const pos=new B.Vector3(),scale=new B.Vector3(),q=new B.Quaternion();
  actor.computeWorldMatrix(true).decompose(scale,q,pos);
  return {position:[pos.x,pos.y,sign*pos.z],scale:scale.asArray(),q:[sign*q.x,sign*q.y,q.z,q.w]};
}
const input=document.querySelector('input');
input.oninput=()=>apply(clip.sample(+input.value).actor);
input.oninput();
window.demo={clip,apply,scene,fixture,vectors};
window.addEventListener('pagehide',()=>{scene.dispose();engine.dispose()},{once:true});
