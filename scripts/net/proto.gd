## Wire format shared by the server and clients. Every packet is sent with
## SceneMultiplayer.send_bytes() over ENet and starts with one type byte.
##
##   HELLO    C->S reliable    var {name, version, bot}
##   WELCOME  S->C reliable    var {slot, late, expected}
##   LOBBY    S->C reliable    var {names, expected}
##   START    S->C reliable    var {cfg, slot, delay, names}
##   INPUTS   C->S unreliable  s32 frame_ack, s32 first_tick, u8 n, n * (u8 buttons, s8 x, s8 z)
##   FRAMES   S->C unreliable  s32 server_tick, s32 input_ack, u8 delay, s32 first_tick, u8 n, u8 size, n * frame
##   STATUS   C->S reliable    s32 tick, s64 hash, f32 rtt, f32 jitter, u8 delay, u32 stalls, u16 backlog, u32 catchup, u16 fps
##   RESYNC   S->C reliable    var {tick, snap, reason, start_tick}
##   PING     C->S unreliable  u64 usec          PONG  S->C unreliable  u64 usec, s32 server_tick
##   END      S->C reliable    var {reason}
##
## Inputs and frames are unreliable but redundant: every packet repeats everything the other
## side hasn't acknowledged yet, so a lost packet costs nothing but the next one's latency.
extends RefCounted

const VERSION := 1
const DEFAULT_PORT := 7777

const HELLO := 1
const WELCOME := 2
const LOBBY := 3
const START := 4
const INPUTS := 5
const FRAMES := 6
const STATUS := 7
const RESYNC := 8
const PING := 9
const PONG := 10
const END := 11

const MAX_FRAMES_PER_PACKET := 32
const MAX_INPUTS_PER_PACKET := 32
const HASH_EVERY := 30          # ticks between state-hash reports (0.5 s)
const TICK_MS := 1000.0 / 60.0


static func pack_var(type: int, v: Variant) -> PackedByteArray:
	var b := PackedByteArray([type])
	b.append_array(var_to_bytes(v))
	return b


static func unpack_var(b: PackedByteArray) -> Variant:
	return bytes_to_var(b.slice(1))


static func writer(type: int) -> StreamPeerBuffer:
	var s := StreamPeerBuffer.new()
	s.put_u8(type)
	return s


static func reader(b: PackedByteArray) -> StreamPeerBuffer:
	var s := StreamPeerBuffer.new()
	s.data_array = b
	s.seek(1)
	return s
