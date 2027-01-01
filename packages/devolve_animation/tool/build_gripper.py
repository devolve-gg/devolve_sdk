"""Generate the SDK's original, untextured two-joint calibration model."""
import json
import math
from pathlib import Path
import struct

buffer = bytearray()
views = []
accessors = []


def accessor(rows, shape, component=5126, bounds=False):
    while len(buffer) % 4:
        buffer.append(0)
    offset = len(buffer)
    fmt = {5126: 'f', 5123: 'H', 5121: 'B'}[component]
    for row in rows:
        buffer.extend(struct.pack('<' + fmt * len(row), *row))
    views.append(dict(buffer=0, byteOffset=offset, byteLength=len(buffer) - offset))
    item = dict(bufferView=len(views) - 1, componentType=component,
                count=len(rows), type=shape)
    if bounds:
        item.update(min=list(map(min, zip(*rows))), max=list(map(max, zip(*rows))))
    accessors.append(item)
    return len(accessors) - 1


positions, normals, joints, indices = [], [], [], []


def block(center, size, bone):
    for axis in range(3):
        for sign in (-1, 1):
            start = len(positions)
            for u, v in [(-1, -1), (1, -1), (1, 1), (-1, 1)]:
                point = list(center)
                for i, f in enumerate((sign, u * sign, v)):
                    k = (axis + i) % 3
                    point[k] += f * size[k] / 2
                positions.append(point)
                normals.append([sign if i == axis else 0 for i in range(3)])
                joints.append([bone, 0, 0, 0])
            indices.extend([[start + i] for i in [0, 1, 2, 0, 2, 3]])


# Benchtop clamp. Lower rail and base remain still. Upper rail rotates about X.
block((0, .1, .05), (.7, .2, .65), 0)
block((0, .38, .06), (.36, .48, .3), 0)
block((0, .28, -.48), (.38, .12, 1.06), 0)
block((0, .36, -.93), (.38, .10, .16), 0)
block((0, .6, -.48), (.32, .12, 1.06), 1)
block((0, .52, -.93), (.32, .1, .16), 1)
block((0, .6, 0), (.58, .2, .2), 1)
attributes = {
    "POSITION": accessor(positions, "VEC3", bounds=True),
    "NORMAL": accessor(normals, "VEC3"),
    "JOINTS_0": accessor(joints, "VEC4", 5121),
    "WEIGHTS_0": accessor([[1, 0, 0, 0]] * len(joints), "VEC4")
}
primitive = dict(attributes=attributes, indices=accessor(indices, "SCALAR", 5123), material=0)
ibm = accessor([[1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, dy, 0, 1]
                for dy in [0, -.6]], 'MAT4')
sampler = dict(input=accessor([[0], [.375], [.75]], 'SCALAR', bounds=True),
               output=accessor([[math.sin(a), 0, 0, math.cos(a)]
                                 for a in [0, math.pi / 6, 0]], 'VEC4'))
model = dict(
    asset=dict(version="2.0", generator="Devolve gripper fixture"),
    scene=0, scenes=[dict(nodes=[0, 3])],
    nodes=[dict(name="base", children=[1]),
           dict(name="hinge", translation=[0, .6, 0], children=[2]),
           dict(name="outlet", translation=[0, 0, -1]),
           dict(name="shell", mesh=0, skin=0)],
    skins=[dict(inverseBindMatrices=ibm, skeleton=0, joints=[0, 1])],
    materials=[dict(name='alloy', pbrMetallicRoughness=dict(
        baseColorFactor=[.1, .69, .61, 1], metallicFactor=.25, roughnessFactor=.4),
        emissiveFactor=[.01, .07, .06])],
    meshes=[dict(primitives=[primitive])],
    animations=[dict(name="open", samplers=[sampler], channels=[
        dict(sampler=0, target=dict(node=1, path="rotation"))])],
    buffers=[dict(byteLength=len(buffer))], bufferViews=views, accessors=accessors)
payload = json.dumps(model, separators=(',', ':')).encode()
payload += b' ' * (-len(payload) % 4)
buffer += bytes(-len(buffer) % 4)
data = (struct.pack('<4sIII4s', b'glTF', 2, 28 + len(payload) + len(buffer),
                    len(payload), b'JSON') + payload +
        struct.pack('<I4s', len(buffer), b'BIN\0') + buffer)
(Path(__file__).resolve().parent.parent / 'lib/src/spec/gripper.glb').write_bytes(data)
