# Devolve animation 2 · Articulated profile

This optional extension uses the same document envelope, stable IDs, time and budgets as the [rigid profile](README.md). The game passes an AnimationRig to opt in. Clients without the matching profile must retain the previous compatible action. The game pins the exact model and manifest in its own versioned catalog. No document fields specify files, URLs or executable behavior.

## Binding contract

In Dart import `package:devolve_animation/devolve_animation.dart`. Supply `rig: AnimationRig.fromJson(manifest)` or `rig: AnimationRig.fromGlb(bytes, root: 'actor', sockets: {'outlet'}, sounds: {'click'})` to AnimationClip.compile or AnimationDraft. Keep actor and destination roots in the ordinary binding map. A manifest is game-owned data, for example

```json
{
  "nodes": [
    {"id":"hinge","parent":"actor","joint":true,"position":[0,1,0]},
    {"id":"outlet","parent":"hinge","socket":true,"position":[0,0,-1]}
  ],
  "sounds":["click"],
  "animations":[]
}
```

Nodes are in parent-first order. Parents are binding IDs or earlier node IDs. Child position is parent-local in binding units before unit conversion. Rotation is a unit XYZW quaternion and scale is XYZ. Defaults are zero position, identity rotation, unit scale and false for joint and socket. Optional `material` names an approved material on this node. Sockets are read-only and inherit their hierarchy. Up to 128 nodes, 64 joints and 24 levels are supported.

Use `clip.sampleFrame(ms)` or a playback cursor. `poses` contains local TRS for nodes and world TRS for roots. Apply the supplied `rotation` quaternion directly. The angles are informational, never apply them a second time. `world` contains right-handed column-major 4×4 matrices, including nonuniform parent scale. Indices 12–14 are the world translation. Use these for effect locations, never as a second transform on a parented object. For a root with a non-identity renderer parent, convert world to parent space. Reset from rest on every sample.

## Additional channels

- `rotation` uses normalized [x,y,z,w], shortest-arc spherical interpolation and rest × offset. Reject simultaneous pitch or spin writers. Use unwrapped spin for full turns.
- `visible` is Boolean with step interpolation. Default true. Hide descendants through ordinary scene hierarchy visibility.
- `material.opacity` and `material.emissive` are linear scalar multipliers in [0,1] and [0,16], default 1. Only apply to the named material instance. Restore original material state when leaving rehearsal.
- Any numeric or quaternion key can use `ease:[x1,y1,x2,y2]`. All control coordinates lie in [0,1], x1 ≤ x2. Solve cubic X for normalized time and evaluate cubic Y. For [0.25,0,0.75,1], halfway gives 0.5.
- Child XYZ position offsets add to rest. Scale multiplies rest. Only binding roots can write path channels. Local transform order is translation × rest rotation × authored rotation × scale.

## Imported clips and events

The optional top-level `native:{"ref":"open","t":200}` starts one named embedded clip at 200 ms. Before that instant use rest. Sample by absolute clip time minus start and hold the final pose. Only local nodes can be animated. The caller's root always owns path motion. A track and native channel cannot both own a node's translation, scale or rotation. Native output replaces corresponding local rest values. Native animations are arrays of `{id,channels}` with channels `{target,path,times,values,interpolation}`. Times are milliseconds, including fractional millisecond values. Paths are translation, rotation and scale. Interpolation is LINEAR or STEP.

A timed effect uses `{"id":"jet","kind":"effect","ref":"pulse","target":"outlet","destination":"beacon","t":300,"durationMs":400,"seed":7,"intensity":1,"optional":true}`. Destination can also be an XYZ point in world coordinates. Duration is positive and ends by the clip boundary. Seed is a nonnegative signed 32-bit integer. Intensity is in [0,4]. Defaults are 0 and 1. `activeEffects` lists the half-open interval [start,end) with ageMs and current world origin and destination. Reconcile instances by ID every frame and destroy absent instances. A skipped interval must leave no lingering instance. Seeking reconstructs active intervals silently. A cue without duration remains a one-shot.

`{"id":"snap","kind":"audio","ref":"click","target":"hinge","t":300,"gain":0.5,"optional":true}` uses a game-declared sound ID and gain in [0,1], default 1. Playback filters audio unless explicitly started with audio enabled. The game checks consent, mute and volume again at delivery. Seek, automated previews and comparisons stay silent. Missing optional assets or targets emit diagnostics and skip only their cues.

The import subset follows [glTF 2.0](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html). See the SDK guide for input limits and the runnable demonstration.
