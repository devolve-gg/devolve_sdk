import * as T from 'three';
import { GLTFLoader } from './GLTFLoader.js';

export async function mount(canvas, buffer) {
  const { scene: actor } = await new GLTFLoader().parseAsync(buffer, '');
  const mesh = actor.getObjectByName('shell'),
    socket = actor.getObjectByName('outlet');
  const renderer = new T.WebGLRenderer({ canvas, antialias: true });
  const scene = new T.Scene();
  scene.background = new T.Color(0x1c293e);
  const camera = new T.OrthographicCamera(-2.2, 2.2, 1.1, -1.1, 0.01, 100);
  camera.position.set(-4, 2.1, 1);
  camera.lookAt(0, 0.8, -1);
  const light = new T.DirectionalLight(0xfff7eb, 3);
  light.position.set(-3, 5, 3);
  const floor = new T.GridHelper(10, 40, 0x3a7485, 0x30445d);
  const beacon = new T.Mesh(
    new T.OctahedronGeometry(0.14),
    new T.MeshStandardMaterial({ color: 0xff8850 }),
  );
  const spark = new T.Mesh(
    new T.SphereGeometry(0.07),
    new T.MeshBasicMaterial({ color: 0xffe284 }),
  );
  const link = new T.Line(
    new T.BufferGeometry().setFromPoints([new T.Vector3(), new T.Vector3()]),
    new T.LineBasicMaterial({ color: 0xf2a66d }),
  );
  link.frustumCulled = false;
  scene.add(
    floor,
    actor,
    beacon,
    spark,
    link,
    light,
    new T.HemisphereLight(0xd2ebff, 0x536b96, 1.6),
  );
  const nodes = { actor, beacon };
  for (const id of ['base', 'hinge', 'outlet', 'shell']) nodes[id] = actor.getObjectByName(id);
  function draw({ poses, activeEffects }) {
    for (const [id, p] of Object.entries(poses)) {
      const node = nodes[id];
      node.position.fromArray(p.position);
      node.quaternion.fromArray(p.rotation);
      node.scale.fromArray(p.scale);
      node.visible = p.visible;
    }
    mesh.material.emissiveIntensity = poses.shell.emissive;
    mesh.material.opacity = poses.shell.opacity;
    mesh.material.transparent = mesh.material.opacity < 1;
    const fx = activeEffects[0];
    spark.visible = link.visible = !!fx;
    if (fx) {
      const points = link.geometry.attributes.position;
      points.setXYZ(0, ...fx.origin);
      points.setXYZ(1, ...fx.destination);
      points.needsUpdate = true;
      spark.position
        .fromArray(fx.origin)
        .lerp(new T.Vector3(...fx.destination), fx.ageMs / fx.durationMs);
      spark.scale.setScalar(fx.intensity);
    }
    renderer.render(scene, camera);
  }
  function read() {
    const vertex = new T.Vector3().fromBufferAttribute(mesh.geometry.attributes.position, 96);
    mesh.applyBoneTransform(96, vertex);
    return {
      socket: socket.getWorldPosition(new T.Vector3()).toArray(),
      vertex: mesh.localToWorld(vertex).toArray(),
      effect: spark.visible,
      beacon: beacon.visible,
    };
  }
  function dispose() {
    scene.traverse((o) => {
      o.geometry?.dispose();
      o.material?.dispose();
    });
    mesh.skeleton.dispose();
    renderer.dispose();
  }
  return { draw, read, dispose };
}
