---
title: Player Agents & Harnesses
description: Use Design Mode to let players connect their local AI harness to your game's preview camera, canvas capture, and MCP tools.
---

If you want players to create their own 3D models, skins, or levels for your game, you normally have to build a complex in-game editor, or wire up AI APIs and pay the inference costs yourself.

With Devolve, players can connect their own local AI harness (DeepSeek Harness, Codex, Antigravity, etc) directly to your running game in the browser. You expose a set of MCP tools from your game, and their agent calls those tools and inspects screenshots of your `<canvas>` as it works. The player doesn't need to install any extra plugins, and their agent never gets access to their AT Protocol credentials.

To keep this out of the way of normal gameplay, Devolve wraps it in an explicit **Design Mode**. When a player enters Design Mode, your game gets a callback to pause or leave a match and point the camera at a preview stage. Devolve then displays a pairing command the player can copy into their local harness.

If you want players and their harnesses to author custom piece or character animations without designing your own MCP tool schema, the optional [`devolve_animation`](/docs/animations/#refine-animations-in-design-mode) module ships prebuilt Design Mode tools for shared drafts, numeric pose sampling, and opt-in PNG storyboards.

## Register Design Mode at runtime

Design Mode is optional. If you want to support it, call `devolve.registerDesignMode(...)` **in your game client at runtime**, usually once when the game starts up in the browser.

This has to run at runtime rather than build time because your tool handlers, `canvas`, `render`, and `onEnter` / `onExit` hooks are live callbacks inside the browser tab. Calling `registerDesignMode` doesn't open a network connection by itself. It just registers your tools locally and tells Devolve's player shell to show the **Craft with Agent** button in the bottom-right corner of the viewport.

Tool handlers take plain JSON arguments and return plain JSON results:

### Dart

```dart
devolve.registerDesignMode(
  label: 'Craft Chess Pieces',
  instructions:
      'Update pieces with set_piece_mesh, then call capture_viewport to inspect them.',
  canvas: canvasElement,
  render: () => renderer.render(workshopScene, turntableCamera),
  onEnter: () => game.openPieceTurntable(),
  onExit: () => game.returnToLobby(),
  tools: [
    DesignTool(
      name: 'set_piece_mesh',
      description: 'Replace one chess piece mesh in the current draft.',
      inputSchema: const {
        'type': 'object',
        'properties': {
          'piece': {
            'type': 'string',
            'enum': ['pawn', 'knight', 'bishop', 'rook', 'queen', 'king'],
          },
          'glbBase64': {'type': 'string'},
        },
        'required': ['piece', 'glbBase64'],
      },
      handler: (args) async {
        final stats = await workshop.previewGlb(
          args['piece'] as String,
          args['glbBase64'] as String,
        );
        return {'ok': true, 'triangles': stats.triangles};
      },
    ),
  ],
);
```

### TypeScript

```ts
devolve.registerDesignMode({
  label: 'Craft Chess Pieces',
  instructions:
    'Update pieces with set_piece_mesh, then call capture_viewport to inspect them.',
  canvas: renderer.domElement,
  render: () => renderer.render(workshopScene, turntableCamera),
  onEnter: () => game.openPieceTurntable(),
  onExit: () => game.returnToLobby(),
  tools: {
    set_piece_mesh: {
      description: 'Replace one chess piece mesh in the current draft.',
      inputSchema: {
        type: 'object',
        properties: {
          piece: { type: 'string', enum: ['pawn', 'knight', 'bishop', 'rook', 'queen', 'king'] },
          glbBase64: { type: 'string' },
        },
        required: ['piece', 'glbBase64'],
      },
      handler: async (args) => {
        const stats = await workshop.previewGlb(
          args.piece as string,
          args.glbBase64 as string,
        );
        return { ok: true, triangles: stats.triangles };
      },
    },
  },
});
```

When your game is hosted on `devolve.gg` (or a self-hosted Game CDN), Devolve's player shell wraps your game iframe and displays a **Craft with Agent** button in the bottom-right corner once Design Mode is registered. Clicking it lets the player enter Design Mode, copy the pairing command (currently labeled as the Codex MCP command), and disconnect when finished.

If you host your game on your own domain or run locally outside the Game CDN shell, there is no Devolve overlay. Call `await devolve.enterDesignMode()` from your own UI instead (it returns an `AgentPairing` with `endpoint`, `bearer`, `id`, `prompt`, `claudeCommand`, `codexCommand`, and `mcpConfigJson` for you to display), and call `await devolve.exitDesignMode()` to disconnect.

## Canvas capture and saving

When you pass `canvas`, the SDK automatically exposes a `capture_viewport` MCP tool. It reads pixels only from that `<canvas>` element and downscales Retina screens for you. If you're using WebGL or Three.js, also pass `render` so the game draws a fresh frame right before capture instead of reading an empty buffer.

Even if the player's local harness runs Blender or Python on their computer and sends `.glb` bytes over MCP, **your browser client** still handles the actual AT Protocol save via [`user.uploadBlob` and `user.setRecord`](/docs/player-content/#upload-files-and-save-a-record). Trigger that when the player clicks **Save** in your UI, or after they confirm a `save_*` tool call. The harness never sees the player's account credentials.

<a id="how-it-works"></a>
## How the relay connects the harness

A browser tab can't open a `localhost` HTTP server for a CLI harness to connect to. Instead, when the player enters Design Mode, the tab opens an outbound WebSocket to Devolve's in-memory `AgentRelay` on `realtime.devolve.gg`.

`AgentRelay` generates a temporary HTTPS MCP URL and bearer token and bridges tool calls back and forth to the browser tab. As soon as the player exits Design Mode or closes the tab, the WebSocket drops and that MCP URL stops working immediately.
