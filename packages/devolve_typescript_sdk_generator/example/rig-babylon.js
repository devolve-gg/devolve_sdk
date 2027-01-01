async function load(url) {
  return new Promise((resolve, reject) => {
    const tag = document.createElement('script');
    tag.src = url;
    tag.onload = resolve;
    tag.onerror = reject;
    document.head.append(tag);
  });
}
export async function mount(canvas, buffer) {
  await load('/babylon.js');
  await load('/babylon-loader.js');
  const B = globalThis.BABYLON;
  const engine = new B.Engine(canvas, true);
  const scene = new B.Scene(engine);
  // This example owns its new scene. The independent /babylon example
  // demonstrates converting to a game's existing left-handed scene.
  scene.useRightHandedSystem = true;
  scene.clearColor = new B.Color4(0.11, 0.16, 0.24, 1);
  const camera = new B.FreeCamera('camera', new B.Vector3(-4, 2.1, 1), scene);
  camera.setTarget(new B.Vector3(0, 0.8, -1));
  camera.mode = B.Camera.ORTHOGRAPHIC_CAMERA;
  camera.orthoLeft = -2.2;
  camera.orthoRight = 2.2;
  camera.orthoBottom = -1.1;
  camera.orthoTop = 1.1;
  const light = new B.HemisphericLight('sky', new B.Vector3(-1, 1, 1), scene);
  light.intensity = 0.72;
  const lines = [];
  for (let i = -5; i <= 5; i += 0.25) {
    lines.push(
      [new B.Vector3(i, 0, -5), new B.Vector3(i, 0, 5)],
      [new B.Vector3(-5, 0, i), new B.Vector3(5, 0, i)],
    );
  }
  const grid = B.MeshBuilder.CreateLineSystem('grid', { lines }, scene);
  grid.color = new B.Color3(0.18, 0.26, 0.36);
  const url = URL.createObjectURL(new Blob([buffer], { type: 'model/gltf-binary' }));
  let loaded;
  try {
    loaded = await B.SceneLoader.ImportMeshAsync('', '', url, scene, undefined, '.glb');
  } finally {
    URL.revokeObjectURL(url);
  }
  for (const group of loaded.animationGroups) group.stop();
  const mesh = loaded.meshes.find((m) => m.skeleton);
  const actor = loaded.meshes[0];
  const socket = scene.getNodeByName('outlet');
  const beacon = B.MeshBuilder.CreatePolyhedron('beacon', { type: 1, size: 0.12 }, scene);
  const spark = B.MeshBuilder.CreateSphere('spark', { diameter: 0.14 }, scene);
  for (const obj of [beacon, spark]) {
    obj.material = new B.StandardMaterial(obj.name, scene);
    obj.material.diffuseColor = B.Color3.Black();
    obj.material.specularColor = B.Color3.Black();
    obj.material.emissiveColor =
      obj === beacon ? new B.Color3(0.88, 0.42, 0.15) : new B.Color3(1, 0.85, 0.34);
  }
  const nodes = {
    actor,
    beacon,
    shell: mesh,
    outlet: socket,
    base: scene.getNodeByName('base'),
    hinge: scene.getNodeByName('hinge'),
  };
  const color = mesh.material.emissiveColor.scale(0.21);
  const link = B.MeshBuilder.CreateLines(
    'beam',
    { points: [B.Vector3.Zero(), B.Vector3.One()], updatable: true },
    scene,
  );
  link.color = new B.Color3(0.95, 0.65, 0.43);
  link.alwaysSelectAsActiveMesh = true;
  await scene.whenReadyAsync();
  function draw({ poses, activeEffects }) {
    for (const [id, p] of Object.entries(poses)) {
      const node = nodes[id];
      node.position.set(...p.position);
      node.rotationQuaternion = B.Quaternion.FromArray(p.rotation);
      node.scaling.set(...p.scale);
      node.setEnabled(p.visible);
    }
    mesh.material.emissiveColor = color.scale(poses.shell.emissive);
    mesh.material.alpha = poses.shell.opacity;
    const fx = activeEffects[0];
    spark.setEnabled(!!fx);
    link.setEnabled(!!fx);
    if (fx) {
      B.MeshBuilder.CreateLines(
        'beam',
        {
          points: [B.Vector3.FromArray(fx.origin), B.Vector3.FromArray(fx.destination)],
          instance: link,
        },
        scene,
      );
      spark.position = B.Vector3.Lerp(
        B.Vector3.FromArray(fx.origin),
        B.Vector3.FromArray(fx.destination),
        fx.ageMs / fx.durationMs,
      );
      spark.scaling.setAll(fx.intensity);
    }
    scene.render();
  }
  function read() {
    const vertex = B.Vector3.FromArray(mesh.getVerticesData(B.VertexBuffer.PositionKind), 96 * 3);
    const skin = B.Matrix.FromArray(mesh.skeleton.getTransformMatrices(mesh), 16);
    const world = B.Vector3.TransformCoordinates(
      B.Vector3.TransformCoordinates(vertex, skin),
      mesh.getWorldMatrix(),
    );
    return {
      socket: socket.getAbsolutePosition().asArray(),
      vertex: world.asArray(),
      effect: spark.isEnabled(),
      beacon: beacon.isEnabled(),
    };
  }
  return {
    draw,
    read,
    dispose() {
      scene.dispose();
      engine.dispose();
    },
  };
}
