# Lockstep Arena

A small multiplayer physics game for 1–4 players. You roll a glowing ball around a walled arena and
shove heavy **cores** into the other players' corner **pockets**. Each core that drops into your pocket
costs you a life. Three knight-shaped **drones** run around the arena too: the server steers them
along a Recast navmesh, and they herd cores toward whoever is leading. The last player with lives
left wins the round (or the player with the most lives when the 3-minute clock runs out).

The game is a test bed for **deterministic lockstep** netcode on **Godot 4.7.2 + Jolt Physics**.
Peers send each other only their inputs, never positions. Every peer runs the same Jolt simulation
from the same inputs and gets bit-identical results. A headless dedicated server adds the AI and
catches any peer that drifts.

| | |
|---|---|
| ![overview](docs/arena_overview.png) | ![follow camera](docs/arena_follow.png) |

Both screenshots come from bot client P1 during `test.ps1 -Session`. `run.ps1 -Clip` renders a 12 s
replay of that session to `shots\gameplay.mp4`.

## Setup (Windows)

Requirements: Windows 10/11, PowerShell 5.1+, a Vulkan-capable GPU, about 300 MB of disk.

```powershell
powershell -ExecutionPolicy Bypass -File .\setup.ps1
```

`setup.ps1` downloads Godot 4.7.2-stable (win64) from GitHub, checks its SHA-256 and unpacks it to
`.tools/godot/`. It then runs Godot's first import. Jolt and the navmesh baker are built into Godot,
so there are no add-ons. If you already have the zip, `-CacheFrom <folder>` copies it after checking
the same hash (for example `-CacheFrom ..\openworld\.tools\downloads`). To use a Godot you already
installed, set `$env:GODOT` to its executable.

## Run

```powershell
.\run.ps1                         # offline practice: you + 1 bot + 3 drones, no network
.\run.ps1 -Local 2                # headless server + 2 client windows on localhost (up to 4)
.\run.ps1 -Local 2 -Bots          # same, but the clients play themselves
.\run.ps1 -Server -Players 2      # dedicated headless server in this console (UDP 7777)
.\run.ps1 -Client -Host 192.168.1.20 -Name Ana
.\run.ps1 -Replay test_out\session_c1.lsrec
.\run.ps1 -Clip                   # 12 s gameplay clip with Movie Maker -> shots\gameplay.mp4 (needs ffmpeg)
.\test.ps1                        # determinism test + scripted localhost session (see Verification)
.\edit.ps1                        # open the project in the Godot editor
```

The server waits until `-Players` clients have joined and then starts the match. A client that
connects mid-match takes a seat whose player has left, or else watches as a spectator.
`-Server` listens on all interfaces, so another machine on your LAN can join. Windows may ask once to
let Godot through the firewall. `-Local` binds to 127.0.0.1 only.

### Controls

| Key / pad | Action |
|---|---|
| WASD, arrows / left stick | roll (relative to the camera) |
| Space / A | dash (1.2 s cooldown) |
| Shift / X, LT | brake |
| E / B | hop |
| C / Y | camera: follow, overview, wide |
| H / Back | toggle help |
| F11 | fullscreen |

Your camera always looks from your own corner toward the middle, so "up" means "toward the arena".

## How the netcode works

```
 client (each player)                        server (headless)                         every peer
 --------------------                        -----------------                         ----------
 sample input at tick t                      collect inputs per tick                   frame T in hand?
 tag it for tick t + D  ── INPUTS ─────────► all players' input for T?                 ├ no: wait (stall)
 (resent until acked)       (unreliable,     + drone AI inputs for T (navmesh)         └ yes: logic(T),
                             redundant)      = frame T                                      apply inputs,
                                             broadcast ◄── FRAMES ── (resent until acked)   one Jolt step
 every 30 ticks: STATUS ── hash, rtt ──────► compare with own hash at T
                                             mismatch -> RESYNC snapshot at tick K ──► rebuild world at K
```

**Fixed tick, gated stepping.** The simulation runs at 60 ticks per second. Every body lives on a
private Jolt space that `scripts/sim/sim.gd` creates through `PhysicsServer3D` in a fixed order. The
space is switched off (`space_set_active(false)`) except on physics frames where the sim advances, so
Godot's physics loop steps it exactly once per tick and never by itself. A tick applies the game rules
(scoring, respawns, the clock), applies that tick's inputs as forces and impulses, then takes the step.
All game state is integers or float32 bit patterns, and the only random source is a seeded
`RandomNumberGenerator` whose state is part of the snapshot.

**Inputs, frames, input delay.** Each player's input is 3 bytes: buttons, and the move direction in
world space as two signed bytes. A client tags the input it samples at tick `t` for tick `t + D`, where
`D` is its input delay. The server waits until it has every connected player's input for tick `T`,
adds 3 bytes per drone from the AI, and sends the finished frame to everyone. Peers step tick `T` only
when they hold frame `T`, and there is no prediction or rollback. The server picks each client's `D`
from that client's measured round trip (`ceil((rtt + 2·jitter + 4 ms) / 16.7 ms)`, 2 to 15 ticks).
`D` goes up at once and comes down one tick per second. A player on localhost gets 2 ticks (33 ms),
and a player 100 ms away gets 7, without slowing anyone else's controls.

**Transport.** Everything goes through `SceneMultiplayer.send_bytes()` on an `ENetMultiplayerPeer`.
Inputs and frames are unreliable, but every packet repeats everything the other side hasn't
acknowledged yet (up to 32 ticks), so a lost packet costs only the latency of the next one. Control
messages (lobby, start, status, resync) are reliable.

**Slow or frozen players.** If a player's input is missing for 20 frames (333 ms), the server stops
waiting. It repeats that player's last input and keeps forcing frames until the player is on time
again. A client that comes back from a freeze has a backlog of frames. It runs at 2x until it catches
up, using `physics_ticks_per_second = 120` with `time_scale = 2`, so every Jolt step still gets exactly
1/60 s (the determinism test covers the same trick at 8x). While frames are being forced, a caught-up
client that still misses the deadline gets one more tick of `D`, so the server can go back to waiting.

**Server AI as inputs.** Only the server (and the offline host) runs `scripts/ai/brain.gd`. It bakes
a navmesh from the arena layout with `NavigationServer3D` (Godot's Recast baker): 119 polygons in
about 5 ms. It plans paths with `map_get_path`. Each tick it picks a core for each drone, paths to the
far side of that core, and drives through it toward the leader's pocket. What enters the simulation is
just a direction and a sprint bit per drone, inside the frame. Clients never load the navmesh, and
they still simulate the drones exactly.

**Desync detection and resync.** Every 30 ticks each client sends the MD5 of its state at that tick
(all body transforms and velocities as float32 bits, plus the game state) to the server. The server
compares it with its own hash for that tick. On a mismatch it orders a **global resync**. It snapshots
its state at the next tick boundary `K` (about 1 KB) and sends it to every client. It marks frame `K`
so no peer can step past `K` without the snapshot. Then **every peer, the server included, frees its
whole physics space and rebuilds it from those bytes**. Moving the bodies back is not enough: Jolt keeps
contact caches, warm-start impulses and body IDs that would differ between the drifted peer and the
rest, so the drift would come back. After a rebuild from identical bytes in a fresh space, everyone is
identical again. A rebuild takes about 0.35 ms. **Late join and reconnect use the same mechanism:**
the newcomer builds its world straight from the snapshot, and everyone else rebuilds with it.

**Replays.** A client can record every frame it simulated, plus any snapshot it loaded, into a
`.lsrec` log (`--record`). Replaying the log reproduces the match bit-for-bit. That is how the
determinism test works and where the gameplay clip comes from.

## Verification

`.\test.ps1` runs both checks and exits non-zero on failure. Logs, hashes and JSON summaries go to
`test_out\`.

**Determinism** (`-Determinism`, headless). Records a 4-bot match with 3 navmesh drones to an input
log, with the state hash of every tick. It then replays the log twice in one process (each run on a
fresh physics space). At the same time, a second process replays it at 8x turbo stepping. Every tick's
hash is compared, and the first divergent tick is printed if there is one.

**Session** (`-Session`). A headless server and two bot clients over ENet on 127.0.0.1. Client 1 has a
window and saves screenshots to `shots\`. Client 2 has 80 ms of artificial round-trip lag. Three faults
are added on purpose: a 1 mm nudge on client 2 at tick 2400, an 800 ms freeze of client 1 at tick 1800,
and a spectator joining a third of the way in. The test prints the server's periodic log (ping, input
delay, how far behind each client is, forced inputs, hash matches) and a per-peer table. It also checks
three things: both clients' per-tick hashes match except in the injected window, the late spectator
matches client 1, and replaying client 1's recorded log reproduces its live hashes.

### Results (this machine: RTX 4090, 32 threads, 2026-12-09)

**Determinism**: identical on every tick. The 3,600-tick default and an 18,000-tick run (5 game-minutes,
4 rounds with resets, 3,420 navmesh paths) matched in all of these: the recording, two replays in one
process, and a concurrent second process stepping at 8x. Headless, the simulation runs at about
3,000–3,800 ticks per second.

**60 s session** (server + P1 + P2 with 80 ms artificial lag + late spectator, all bots):

| peer | ping (avg / max) | input delay | hash reports matched | stalls | resyncs applied | 2x catch-up frames |
|---|---|---|---|---|---|---|
| P1 | 8.1 / 16 ms | 2 ticks (5 briefly after its freeze) | 118 / 118 | 64 | 2 | 36 |
| P2 (+80 ms lag) | 101 / 199 ms | 7 ticks (up to 14 while its RTT settled at startup) | 116 / 117 | 86 | 2 | 0 |
| Spectator (joined at 20 s) | 6.8 / 7.0 ms | 2 ticks | 81 / 81 | 62 | 1 | 0 |

- **Natural desyncs: 0.** The only hash mismatch was the injected one. P2 was nudged 1 mm at tick 2400,
  the server caught it at the next report (tick 2430) and resynced everyone at tick 2437. Client 1's
  and client 2's per-tick hashes match on all 3,514 ticks except 2401–2436.
- **Resyncs: 2**: the spectator's join (tick 1105) and the injected desync. Each snapshot was 991 bytes
  and the rebuild took 0.35 ms.
- **The 800 ms freeze of P1**: the server waited 20 frames, then forced 49 frames with P1's last input.
  P1 caught up at 2x in 36 frames and was on time again by tick 1851. One late input was dropped and
  nobody desynced.
- The late spectator matched client 1 on all 2,409 ticks after joining. Replaying client 1's recorded
  log reproduces all 3,514 of its live hashes.
- Server AI cost about 43 µs per tick. "Stalls" are physics frames where a peer had no frame to step
  yet: mostly the startup handshake, plus a frame now and then when a packet lands just after a
  physics tick.
- Ping is measured in the application, so it includes each side's frame scheduling. On localhost that
  is about 7–8 ms, not ENet's sub-millisecond RTT.

**How often does the resync fire on its own?** In a 5-minute headless session with no injected faults
(`.	est.ps1 -Session -Seconds 300 -NoWindows -InjectAt -1 -Hitch none`), the server played 17,984
ticks. All 1,600 hash reports from P1, P2 (100 ms ping) and a spectator matched, and there were
**0 desyncs**. The one resync was the spectator joining. Client 1, client 2 and the spectator agree on
every tick they share. On one binary and one machine, Jolt in Godot 4.7.2 has been fully deterministic
in every run so far, and the resync has only ever fired for joins and deliberately injected faults.

## Project layout

```
main.tscn, scripts/main.gd     entry point: picks server / client / offline / replay from the arguments
scripts/sim/sim.gd             deterministic simulation: private Jolt space, rules, snapshot, hash
scripts/sim/arena.gd           arena layout shared by physics, view and navmesh
scripts/net/proto.gd           packet formats
scripts/net/server.gd          dedicated server: lobby, frame assembly, hashes, resyncs, stats
scripts/net/client.gd          client: input delay, gated stepping, catch-up, status reports
scripts/net/authority.gd       per-tick frame assembly (used by server and offline host)
scripts/net/offline.gd         in-process host for practice, recording and the clip
scripts/net/replay.gd          log playback (--runs, --hash-out, --turbo)
scripts/net/replay_log.gd      .lsrec read/write
scripts/ai/brain.gd            server AI for the drones (NavigationServer3D / Recast)
scripts/ai/bot.gd              player bot (used with --bot)
scripts/view/                  view (meshes, KayKit drones, effects, sound), HUD, camera, controls
art/, audio/                   KayKit characters and Kenney sounds (CC0), two synthesized sounds
docs/                          README screenshots
setup.ps1, run.ps1, test.ps1, edit.ps1, tools/godot.ps1
```

Useful command-line flags (after `--`): `--server --players N --drones N --cores N --lives N --round S
--seed N --port P --bind IP --duration S --summary F --record F`, `--client --host H --name N --bot
--lag MS --record F --hash-out F --summary F --inject-desync T --hitch T:MS --exit-on-end --shots DIR`,
`--replay F --runs N --hash-out F --seconds S --follow SLOT`, `--turbo`, `--camera follow|overview|wide`.

## Known limits

- **Determinism means "same binary, same platform".** Godot's stock Jolt build isn't compiled for
  cross-platform determinism, and GDScript does its game math in float32/float64. A Windows client and
  a Linux client, or two different Godot builds, can drift apart. The hash check then catches it
  within 30 ticks and resyncs, possibly over and over. The protocol version doesn't include a build hash yet, so mismatched builds aren't
  refused at the door.
- **No prediction or rollback.** Your own input shows up `D` ticks later: 33 ms on a LAN, more on the
  internet. That is fine for shoving balls around and would feel sluggish for a twitch game.
- **The slowest player sets the pace**, up to the 333 ms timeout. After that the server plays them with
  their last input until they catch up. A player whose process dies is dropped by ENet after 3–5 s.
  Their ball then sits idle, and the next client to connect takes the seat through a resync. There
  are no accounts, so anyone can take a free seat.
- **The server is a single point of trust and failure.** There's no authentication, no encryption and
  no host migration, and clients can't check the AI inputs the server sends.
- **The resync is a stop-the-world rebuild** at about 1 KB and 0.35 ms here. That is fine for this body
  count. A big world would need a compressed or incremental snapshot.
- **Hashes are sampled**, every 30 ticks by default. A drift is caught within half a second, but a
  drift that cancels out between samples would be missed.
- **Only one physics space is gated.** Anything placed in the normal scene tree's physics world would
  step every frame and isn't part of the simulation. All gameplay bodies go through `sim.gd`.
- The `--lag` option delays packets inside the client process. It is not a network emulator: it adds no
  loss or reordering.
- Windows-only helper scripts. On Linux or macOS, run `godot --path . -- --server` and so on by hand.

## Credits

- Drones: KayKit Adventurers (Knight, Barbarian) by Kay Lousberg, CC0 (`art/kaykit/LICENSE.txt`).
- Sounds: Kenney (impact, coin, jump, land), CC0 (`audio/kenney/LICENSE.txt`). `chime.wav` and
  `firework.wav` were synthesized for the sibling `openworld` project.
- Godot Engine (MIT), Jolt Physics (MIT), Recast Navigation (zlib), ENet (MIT): all built into Godot.

## License

The code and the generated content in this repository are released under the [MIT License](LICENSE).
Third-party assets keep their own licenses, listed under Credits and in the license file next to each
asset folder (KayKit, Kenney and the Effekseer samples are CC0). Godot and the add-ons that `setup.ps1`
downloads are not part of this repository and keep their own licenses.
