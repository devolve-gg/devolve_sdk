---
title: Custom WebAssembly
description: Bundle a zero-dependency WebAssembly referee or custom simulation loop inside your Game Build, save private checkpoints, and send frames from your client.
---

<a id="when-to-add-authoritative-rules-or-physics"></a>
<a id="authoritative-wasm-module"></a>
Running game rules purely in players' browsers hits a limit as soon as no single client should have the final word. Even if Alice's browser acts as the host in a casual chess match, that breaks down if Alice disconnects, opens two tabs, or plays against strangers who shouldn't have to trust her client. The same problem shows up with hidden state like a shuffled deck of cards, or competitive rules that need a fair referee.

When your game needs an independent referee or custom server loop, compile your logic to a zero-import `wasm32-unknown-unknown` binary and bundle it inside your Game Build. Compiled modules can be up to `512 KiB` in size and use up to `8 MiB` of memory.

When players join a World, Devolve wakes one isolated WebAssembly instance for that World and puts it back to sleep after everyone leaves. Your worker can save private checkpoints across idle restarts, and write official AT Protocol records under your game's [Game Authority](/docs/worlds/#game-authority) account (`game.authorityDid`).

## Enabling a WebAssembly worker

Before your game can run a managed WebAssembly worker, enable Managed Realtime in the [publisher portal](https://devolve.gg/publish/) or with the CLI (`devolve realtime enable GAME_ID`).

Next, place your compiled `.wasm` file inside `./dist` and declare it under `worker` in `devolve.json`. Including `worker.world` enables a **`stateful-worker`** (a persistent WebAssembly instance while players are connected; see [Stateless vs. stateful workers](/docs/publisher-cli/#stateless-vs-stateful-workers)). Set `"tickHz": 0` for turn-based games that only step when a player sends an event, or set it between `1` and `60` for real-time loops:

```json
{
  "format": 1,
  "name": "My Chess Game",
  "entry": "index.html",
  "worker": {
    "module": "chess_referee.wasm",
    "abi": 1,
    "operations": {},
    "world": { "callers": ["player", "guest"], "tickHz": 0, "capacity": 8 }
  }
}
```

Run `devolve check ./dist` to validate your module and manifest before uploading.

## Writing a worker module

Every worker module exports `memory`, `alloc(len) -> ptr`, and `on_step(tick, now_ms, events_ptr, events_len) -> header_ptr`. You can also export optional `on_init`, `on_restore`, and `on_close` hooks. See **[Wasm worker ABI](/docs/worker-abi/)** for every signature and flag.

### Minimal turn referee in Rust

Copy [`packages/devolve_wasm_abi/abi.rs`](https://github.com/devolve-gg/devolve_sdk/blob/master/packages/devolve_wasm_abi/abi.rs) next to your Rust crate. It provides `#![no_std]` helpers for `WasmEventHeader`, `DevolveStepHeader`, and event strides.

This two-player referee does four things:

- Assigns White and Black slots when players join (`TAG_JOIN`).
- Accepts `TAG_INPUT` moves only from the player whose turn it is.
- Broadcasts the updated state back to clients with `FLAG_SEND`.
- Saves a private checkpoint with `FLAG_CHECKPOINT_BYTES` so `on_restore` can reload the match after an idle restart.

```rust
#![no_std]

#[path = "abi.rs"]
mod abi;

use abi::{
    event_stride, DevolveStepHeader, WasmEventHeader, FLAG_CHECKPOINT_BYTES,
    FLAG_SEND, MAX_MESSAGE_BYTES, TAG_INPUT, TAG_JOIN, TAG_RECONNECT,
};
use core::panic::PanicInfo;
use core::slice;

#[panic_handler]
fn panic(_: &PanicInfo) -> ! {
    core::arch::wasm32::unreachable()
}

#[repr(C, align(8))]
struct InputBuffer([u8; MAX_MESSAGE_BYTES]);
static mut IN_BUF: InputBuffer = InputBuffer([0; MAX_MESSAGE_BYTES]);
static mut OUT_BUF: [u8; 1024] = [0; 1024];
static mut HEADER: DevolveStepHeader = DevolveStepHeader {
    flags: 0, reserved: 0, out_ptr: 0, out_len: 0,
    records_ptr: 0, records_len: 0, targets_mask: 0, kick_mask: 0, wake_at_ms: 0,
};

// [turn (0 = White, 1 = Black), last_move_len, ...last_move_bytes]
static mut STATE: [u8; 256] = [0; 256];
static mut STATE_LEN: usize = 2;
static mut WHITE_SLOT: u8 = 0;
static mut BLACK_SLOT: u8 = 0;

#[unsafe(no_mangle)]
pub extern "C" fn alloc(len: i32) -> i32 {
    if len <= 0 || (len as usize) > MAX_MESSAGE_BYTES { return 0; }
    core::ptr::addr_of_mut!(IN_BUF) as i32
}

#[unsafe(no_mangle)]
pub extern "C" fn on_restore(ptr: i32, len: i32) {
    let n = len as usize;
    if ptr > 0 && (2..=256).contains(&n) {
        unsafe {
            STATE[..n].copy_from_slice(slice::from_raw_parts(ptr as *const u8, n));
            STATE_LEN = n;
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn on_step(_tick: i32, _now_ms: i64, events_ptr: i32, events_len: i32) -> i32 {
    if events_ptr <= 0 || events_len < WasmEventHeader::SIZE as i32 { return 0; }
    let buf = unsafe { slice::from_raw_parts(events_ptr as *const u8, events_len as usize) };
    let (mut off, mut dirty, mut send_mask) = (0usize, false, 0u64);

    unsafe {
        while let Some(ev) = buf.get(off..).and_then(WasmEventHeader::decode) {
            let start = off + WasmEventHeader::SIZE;
            let len = ev.length as usize;
            let Some(payload) = buf.get(start..start + len) else { break };

            match ev.tag {
                TAG_JOIN => {
                    if WHITE_SLOT == 0 { WHITE_SLOT = ev.slot; }
                    else if BLACK_SLOT == 0 && ev.slot != WHITE_SLOT { BLACK_SLOT = ev.slot; }
                    send_mask |= 1u64 << (ev.slot - 1);
                }
                TAG_RECONNECT => send_mask |= 1u64 << (ev.slot - 1),
                TAG_INPUT => {
                    let expected = if STATE[0] == 0 { WHITE_SLOT } else { BLACK_SLOT };
                    if ev.slot == expected && !payload.is_empty() && payload.len() <= 254 {
                        STATE[0] ^= 1;
                        STATE[1] = payload.len() as u8;
                        STATE[2..2 + payload.len()].copy_from_slice(payload);
                        STATE_LEN = 2 + payload.len();
                        send_mask = u64::MAX;
                        dirty = true;
                    }
                }
                _ => {}
            }
            off += event_stride(len);
        }

        if send_mask == 0 && !dirty { return 0; }

        OUT_BUF[..STATE_LEN].copy_from_slice(&STATE[..STATE_LEN]);
        HEADER = DevolveStepHeader {
            flags: (if send_mask != 0 { FLAG_SEND } else { 0 })
                | (if dirty { FLAG_CHECKPOINT_BYTES } else { 0 }),
            reserved: 0,
            out_ptr: core::ptr::addr_of!(OUT_BUF) as u32,
            out_len: STATE_LEN as u32,
            records_ptr: if dirty { core::ptr::addr_of!(STATE) as u32 } else { 0 },
            records_len: if dirty { STATE_LEN as u32 } else { 0 },
            targets_mask: send_mask,
            kick_mask: 0,
            wake_at_ms: 0,
        };
        core::ptr::addr_of!(HEADER) as i32
    }
}
```

> Store players' verified DIDs inside your checkpoint bytes rather than relying on slot numbers. Each player's DID arrives as the UTF-8 payload of `TAG_JOIN`. If a World wakes up after going idle, Bob might reconnect first and get slot `1` even though he's still playing Black.

Compile the crate for `wasm32-unknown-unknown` and copy the `.wasm` binary into `./dist`:

```sh
rustup target add wasm32-unknown-unknown
cargo build --target wasm32-unknown-unknown --release
cp target/wasm32-unknown-unknown/release/chess_referee.wasm ../dist/chess_referee.wasm
```

## Connecting from your client

Call `user.connectWasm(world)` to open a raw binary WebSocket channel to `/wasm/<did>/<rkey>`. Any bytes your client sends with `sendBytes` arrive in `on_step` as a `TAG_INPUT` event:

### Dart

```dart
final channel = await user.connectWasm(world);
final sub = channel.messages.listen(renderRefereeState);

// Delivered to `on_step` as TAG_INPUT:
channel.sendBytes(Uint8List.fromList(utf8.encode('e2e4')));
```

### TypeScript

```ts
const channel = await user.connectWasm(world);
const stop = channel.onBytes(renderRefereeState);

// Delivered to `on_step` as TAG_INPUT:
channel.sendBytes(new TextEncoder().encode('e2e4'));
```

## Going further

Workers also support targeted message batches (`FLAG_SEND_BATCH`), turn timers (`FLAG_WAKE`), writing official AT Protocol records (`FLAG_WRITE_RECORDS`), and outbound HTTPS calls (`FLAG_HTTP_REQUEST`, which requires `"abi": 2` and an `http` allowlist in `devolve.json`). See **[Wasm worker ABI](/docs/worker-abi/)** and **[Managed limits & quotas](/docs/limits/)** for the full details.

You're never locked into WebAssembly either. If you'd rather run your own backend, you can connect Worlds to a custom WebSocket server in any language.
