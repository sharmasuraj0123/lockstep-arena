## Dedicated lockstep server (run headless). It
##   - waits in a lobby until the expected players have joined, then starts the match;
##   - collects each player's tick-tagged inputs and finalizes frame T once it has them all
##     (or after MAX_WAIT_FRAMES, repeating a missing player's last input);
##   - adds the drones' AI inputs (navmesh pathing) to every frame;
##   - sends frames to each client redundantly until acknowledged;
##   - runs the same simulation, keeps its own state hash every HASH_EVERY ticks, and when a
##     client reports a different hash it orders a global resync: everyone, server included,
##     rebuilds the world from the server's snapshot at the same tick.
## Late joiners (and reconnects) come in through the same resync.
extends Node

const Proto := preload("res://scripts/net/proto.gd")
const Sim := preload("res://scripts/sim/sim.gd")
const Arena := preload("res://scripts/sim/arena.gd")
const Authority := preload("res://scripts/net/authority.gd")
const Brain := preload("res://scripts/ai/brain.gd")
const ReplayLog := preload("res://scripts/net/replay_log.gd")

enum { LOBBY, PLAYING, ENDED }

const MAX_WAIT_FRAMES := 20       # ~333 ms: then a missing input is repeated so others don't freeze
const START_DELAY := 3            # initial input delay in ticks, adapted per client from its RTT
const MIN_DELAY := 2
const MAX_DELAY := 15

var opts := {}
var cfg := {}
var expected := 2
var duration := 0.0
var mp: SceneMultiplayer
var enet := ENetMultiplayerPeer.new()
var sim := Sim.new()
var auth := Authority.new()
var brain := Brain.new()
var state := LOBBY
var clients := {}                       # peer id -> Dictionary
var slot_peer := PackedInt32Array([0, 0, 0, 0])
var slot_name := ["", "", "", ""]
var slot := -1                           # the server has no player (for the HUD/camera API)

var wait_frames := 0
var stall_frames := 0
var forced_frames := 0
var forcing := false
var server_hashes := {}
var resync_reason := ""
var last_resync_tick := -1
var desync_events := 0
var mismatch_reports := 0
var resyncs: Array = []                 # {tick, reason, bytes, ms}
var started_usec := 0
var next_log := 0.0
var log_every := 2.0
var record: ReplayLog
var history := []                       # periodic log samples for the summary


func start(o: Dictionary) -> int:
	opts = o
	expected = clampi(int(o.get("players", 2)), 1, 4)
	duration = float(o.get("duration", 0.0))
	log_every = float(o.get("log-every", 2.0))
	var port := int(o.get("port", Proto.DEFAULT_PORT))
	if o.has("bind"):
		enet.set_bind_ip(str(o.bind))
	var err := enet.create_server(port, 8)
	if err != OK:
		push_error("[server] cannot listen on UDP %d (error %d)" % [port, err])
		return err
	mp = multiplayer as SceneMultiplayer
	mp.multiplayer_peer = enet
	mp.peer_connected.connect(_on_connected)
	mp.peer_disconnected.connect(_on_disconnected)
	mp.peer_packet.connect(_on_packet)
	Engine.max_fps = 500   # poll ENet every ~2 ms without spinning a core
	print("[server] listening on UDP %d (%s), waiting for %d player(s)" % [port, o.get("bind", "*"), expected])
	return OK


# ------------------------------------------------------------------ connections

func _on_connected(id: int) -> void:
	# Drop a silent peer after 3-5 s instead of ENet's default ~30 s, so its seat frees up quickly.
	enet.get_peer(id).set_timeout(32, 3000, 5000)
	print("[server] peer %d connected" % id)


func _on_disconnected(id: int) -> void:
	if not clients.has(id):
		return
	var c: Dictionary = clients[id]
	if c.slot >= 0:
		slot_peer[c.slot] = 0
		auth.required[c.slot] = false
	clients.erase(id)
	print("[server] %s (slot %d) disconnected" % [c.name, c.slot])
	if state == LOBBY:
		_broadcast_lobby()


func _on_packet(id: int, data: PackedByteArray) -> void:
	if data.is_empty():
		return
	match data[0]:
		Proto.HELLO:
			_on_hello(id, Proto.unpack_var(data))
		Proto.INPUTS:
			_on_inputs(id, data)
		Proto.STATUS:
			_on_status(id, data)
		Proto.PING:
			var s := Proto.reader(data)
			var w := Proto.writer(Proto.PONG)
			w.put_u64(s.get_u64())
			w.put_32(sim.tick)
			mp.send_bytes(w.data_array, id, MultiplayerPeer.TRANSFER_MODE_UNRELIABLE, 0)
			enet.get_host().flush()


func _on_hello(id: int, v: Variant) -> void:
	var info: Dictionary = v if v is Dictionary else {}
	if int(info.get("version", -1)) != Proto.VERSION:
		print("[server] peer %d has protocol %s, expected %d: dropping" % [id, info.get("version"), Proto.VERSION])
		enet.get_peer(id).peer_disconnect_later()
		return
	var c := {"id": id, "name": str(info.get("name", "P%d" % id)), "slot": -1, "ack": -1, "started": false,
		"joining": false, "rtt": 0.0, "jitter": 0.0, "rtt_max": 0.0, "delay": START_DELAY, "delay_low": 0,
		"delay_min": START_DELAY, "delay_max": START_DELAY, "reports": 0, "matched": 0, "mismatches": 0,
		"desyncs": 0, "stalls": 0, "backlog": 0, "catchup": 0, "fps": 0, "last_tick": 0, "bot": bool(info.get("bot", false))}
	clients[id] = c
	if state == LOBBY:
		c.slot = _free_slot(false)
		if c.slot >= 0:
			slot_peer[c.slot] = id
			slot_name[c.slot] = c.name
		mp.send_bytes(Proto.pack_var(Proto.WELCOME, {"slot": c.slot, "late": false, "expected": expected}), id)
		print("[server] %s joined the lobby as slot %d" % [c.name, c.slot])
		_broadcast_lobby()
		if _joined() >= expected:
			_start_match()
	elif state == PLAYING:
		c.slot = _free_slot(true)   # a seat whose player left, else spectate
		if c.slot >= 0:
			slot_peer[c.slot] = id
			slot_name[c.slot] = c.name
		c.joining = true
		mp.send_bytes(Proto.pack_var(Proto.WELCOME, {"slot": c.slot, "late": true, "expected": expected}), id)
		print("[server] %s joined mid-match as %s: ordering a resync" % [c.name, "slot %d" % c.slot if c.slot >= 0 else "spectator"])
		_request_resync("join %s" % c.name)


func _free_slot(in_match: bool) -> int:
	for s in Arena.SLOTS:
		if slot_peer[s] != 0:
			continue
		if not in_match or Arena.is_active(int(cfg.get("slots", 0)), s):
			return s
	return -1


func _joined() -> int:
	var n := 0
	for s in Arena.SLOTS:
		if slot_peer[s] != 0:
			n += 1
	return n


func _broadcast_lobby() -> void:
	mp.send_bytes(Proto.pack_var(Proto.LOBBY, {"names": slot_name, "expected": expected, "joined": _joined()}), 0)


func _start_match() -> void:
	var mask := 0
	for s in Arena.SLOTS:
		if slot_peer[s] != 0:
			mask |= 1 << s
	cfg = {"seed": int(opts.get("seed", Time.get_ticks_usec() % 100000)), "slots": mask,
		"cores": int(opts.get("cores", 4)), "drones": int(opts.get("drones", 3)),
		"lives": int(opts.get("lives", 5)), "round_s": int(opts.get("round", 180)), "names": slot_name.duplicate()}
	sim.build(cfg)
	brain.setup(cfg)
	auth.setup(sim.frame_size())
	for s in Arena.SLOTS:
		auth.required[s] = slot_peer[s] != 0
		auth.start_tick[s] = 0
	for c in clients.values():
		c.ack = -1
		c.started = true
		mp.send_bytes(Proto.pack_var(Proto.START, {"cfg": cfg, "slot": c.slot, "delay": c.delay, "names": slot_name}), c.id)
	if opts.has("record"):
		record = ReplayLog.new()
		record.open_write(str(opts.record), {"cfg": cfg, "who": "server"})
	state = PLAYING
	started_usec = Time.get_ticks_usec()
	next_log = log_every
	print("[server] match started: slots %s, %d cores, %d drones, seed %d" % [sim.active_slots(), cfg.cores, cfg.drones, cfg.seed])


# ------------------------------------------------------------------ client messages

func _on_inputs(id: int, data: PackedByteArray) -> void:
	if not clients.has(id):
		return
	var c: Dictionary = clients[id]
	var s := Proto.reader(data)
	c.ack = maxi(c.ack, s.get_32())
	var first := s.get_32()
	var n := s.get_u8()
	if c.slot < 0 or c.joining or state != PLAYING:
		return
	var off := s.get_position()
	for k in n:
		auth.submit(c.slot, first + k, data.slice(off + k * 3, off + k * 3 + 3))


func _on_status(id: int, data: PackedByteArray) -> void:
	if not clients.has(id):
		return
	var c: Dictionary = clients[id]
	var s := Proto.reader(data)
	var t := s.get_32()
	var h := s.get_64()
	c.rtt = s.get_float()
	c.jitter = s.get_float()
	s.get_u8()
	c.stalls = s.get_u32()
	c.backlog = s.get_u16()
	c.catchup = s.get_u32()
	c.fps = s.get_u16()
	c.last_tick = t
	c.rtt_max = maxf(c.rtt_max, c.rtt)
	c.reports += 1
	_adapt_delay(c)
	if not server_hashes.has(t):
		return
	if server_hashes[t] == h:
		c.matched += 1
		return
	mismatch_reports += 1
	c.mismatches += 1
	if t < last_resync_tick:
		return   # from before a resync that already fixed it
	print("[server] DESYNC: %s hash at tick %d is %016x, server has %016x" % [c.name, t, h, server_hashes[t]])
	if resync_reason == "":
		desync_events += 1
		c.desyncs += 1
		_request_resync("desync %s @%d" % [c.name, t])


## Input delay per client: enough ticks to cover its round trip plus jitter. Raised at once,
## lowered one tick at a time after 2 s of headroom.
func _adapt_delay(c: Dictionary) -> void:
	var want := clampi(ceili((c.rtt + 2.0 * c.jitter + 4.0) / Proto.TICK_MS), MIN_DELAY, MAX_DELAY)
	if want > c.delay:
		c.delay = want
		c.delay_low = 0
	elif want < c.delay and c.last_tick - int(c.get("bumped_at", -1000)) > 180:
		c.delay_low += 1
		if c.delay_low >= 2:
			c.delay -= 1
			c.delay_low = 0
	else:
		c.delay_low = 0
	c.delay_min = mini(c.delay_min, c.delay)
	c.delay_max = maxi(c.delay_max, c.delay)


## While frames are being forced, a client that is caught up but still misses the deadline gets
## one more tick of input delay (at most every 20 ticks), so its inputs start arriving in time
## and the server can go back to waiting for everyone.
func _bump_late(t: int) -> void:
	for s in auth.missing(t):
		var id: int = slot_peer[s]
		if not clients.has(id):
			continue
		var c: Dictionary = clients[id]
		if sim.tick - c.ack <= c.delay + 4 and t - int(c.get("bumped_at", -1000)) >= 20 and c.delay < MAX_DELAY:
			c.delay += 1
			c.bumped_at = t
			c.bumps = int(c.get("bumps", 0)) + 1
			c.delay_low = 0
			c.delay_max = maxi(c.delay_max, c.delay)


func _request_resync(reason: String) -> void:
	if resync_reason == "":
		resync_reason = reason


# ------------------------------------------------------------------ tick loop

func _physics_process(_delta: float) -> void:
	mp.poll()
	if state != PLAYING:
		return
	sim.begin_frame()
	var t := sim.tick
	if not auth.frames.has(t):
		var ready := auth.ready(t)
		if ready or forcing or wait_frames >= MAX_WAIT_FRAMES:
			# Once a player has gone silent for MAX_WAIT_FRAMES, keep the match moving without
			# them (repeating their last input) until their inputs arrive on time again.
			if not ready:
				forced_frames += 1
				_bump_late(t)
				if not forcing:
					forcing = true
					print("[server] tick %d: no input from slot(s) %s for %d frames, repeating their last input" % [t, auth.missing(t), wait_frames])
			elif forcing:
				forcing = false
				print("[server] tick %d: all inputs on time again (%d frames forced so far)" % [t, forced_frames])
			var flags := Sim.FRAME_RESYNC if resync_reason != "" else 0
			auth.finalize(t, brain.think(sim), flags)
			wait_frames = 0
			if flags:
				_do_resync(t)
		else:
			wait_frames += 1
			stall_frames += 1
	if auth.frames.has(t):
		if t % Proto.HASH_EVERY == 0:
			server_hashes[t] = sim.state_hash()
			server_hashes.erase(t - Proto.HASH_EVERY * 40)
		if record:
			record.add_frame(t, auth.frames[t])
		sim.advance(auth.frames[t])
	_send_frames()
	enet.get_host().flush()
	var elapsed := (Time.get_ticks_usec() - started_usec) / 1e6
	if elapsed >= next_log:
		next_log += log_every
		_log_line(elapsed)
	if duration > 0.0 and elapsed >= duration:
		_end_session("duration reached")


func _do_resync(t: int) -> void:
	var t0 := Time.get_ticks_usec()
	var snap := sim.snapshot()
	for c in clients.values():
		var start_at := -1
		if c.joining:
			c.joining = false
			c.started = true
			c.ack = t - 1
			if c.slot >= 0:
				start_at = t + c.delay + 2
				auth.required[c.slot] = true
				auth.start_tick[c.slot] = start_at
		if c.started:
			mp.send_bytes(Proto.pack_var(Proto.RESYNC, {"tick": t, "snap": snap, "reason": resync_reason, "start_tick": start_at}), c.id)
	if record:
		record.add_snapshot(t, snap)
	sim.load_snapshot(snap)
	var ms := (Time.get_ticks_usec() - t0) / 1000.0
	resyncs.append({"tick": t, "reason": resync_reason, "bytes": snap.size(), "ms": snappedf(ms, 0.01)})
	print("[server] RESYNC #%d at tick %d (%s): %d-byte snapshot, rebuilt in %.2f ms" % [resyncs.size(), t, resync_reason, snap.size(), ms])
	last_resync_tick = t
	resync_reason = ""


func _send_frames() -> void:
	for c in clients.values():
		if not c.started:
			continue
		var first: int = c.ack + 1
		if first > auth.latest:
			continue
		if not auth.frames.has(first):
			_request_resync("history lost for %s" % c.name)
			c.ack = auth.latest
			continue
		var last := mini(auth.latest, first + Proto.MAX_FRAMES_PER_PACKET - 1)
		var w := Proto.writer(Proto.FRAMES)
		w.put_32(sim.tick)
		w.put_32(auth.input_ack[c.slot] if c.slot >= 0 else -1)
		w.put_u8(c.delay)
		w.put_32(first)
		w.put_u8(last - first + 1)
		w.put_u8(auth.frame_size)
		for k in range(first, last + 1):
			w.put_data(auth.frames[k])
		mp.send_bytes(w.data_array, c.id, MultiplayerPeer.TRANSFER_MODE_UNRELIABLE_ORDERED, 0)


func _log_line(elapsed: float) -> void:
	var parts := []
	var sample := {"t": snappedf(elapsed, 0.1), "tick": sim.tick, "clients": {}}
	for c in clients.values():
		var lag: int = sim.tick - 1 - c.ack
		parts.append("%s[%s] ping %.1f ms D=%d (%.0f ms) behind %d late %d hash %d/%d" % [c.name,
			"s%d" % c.slot if c.slot >= 0 else "spec", c.rtt, c.delay, c.delay * Proto.TICK_MS, lag,
			auth.late_fills[c.slot] if c.slot >= 0 else 0, c.matched, c.reports])
		sample.clients[c.name] = {"rtt": snappedf(c.rtt, 0.01), "delay": c.delay, "behind": lag}
	history.append(sample)
	var ai_us := brain.think_us_total / maxf(1.0, brain.think_calls)
	print("[server] t=%5.1fs tick %d | %s | desyncs %d resyncs %d | waits %d forced %d | ai %.0f us/tick | %d fps" % [
		elapsed, sim.tick, " | ".join(parts), desync_events, resyncs.size(), stall_frames, forced_frames, ai_us,
		Engine.get_frames_per_second()])


func _end_session(reason: String) -> void:
	state = ENDED
	print("[server] ending session: %s" % reason)
	mp.send_bytes(Proto.pack_var(Proto.END, {"reason": reason}), 0)
	enet.get_host().flush()
	if record:
		record.close()
	var summary := {"role": "server", "ticks": sim.tick, "seconds": (Time.get_ticks_usec() - started_usec) / 1e6,
		"cfg": cfg, "desync_events": desync_events, "mismatch_reports": mismatch_reports, "resyncs": resyncs,
		"server_waits": stall_frames, "forced_frames": forced_frames, "late_fills": Array(auth.late_fills),
		"stale_inputs": Array(auth.stale_inputs), "ai_us_per_tick": brain.think_us_total / maxf(1.0, brain.think_calls),
		"paths_planned": brain.paths_planned, "navmesh_ms": brain.bake_ms, "navmesh_polygons": brain.navmesh.get_polygon_count(),
		"lives": Array(sim.lives), "round": sim.round_no, "clients": {}, "history": history}
	for c in clients.values():
		summary.clients[c.name] = {"slot": c.slot, "rtt_ms": c.rtt, "rtt_max_ms": c.rtt_max, "jitter_ms": c.jitter,
			"delay": c.delay, "delay_min": c.delay_min, "delay_max": c.delay_max, "hash_reports": c.reports,
			"hash_matched": c.matched, "hash_mismatches": c.mismatches, "desyncs": c.desyncs,
			"client_stalls": c.stalls, "catchup_frames": c.catchup, "fps": c.fps, "late_bumps": c.get("bumps", 0),
			"late_fills": auth.late_fills[c.slot] if c.slot >= 0 else 0}
	if opts.has("summary"):
		var f := FileAccess.open(str(opts.summary), FileAccess.WRITE)
		f.store_string(JSON.stringify(summary, "  "))
		f.close()
	print("[server] summary: ticks %d, desync events %d (mismatched reports %d), resyncs %d, forced frames %d" % [
		sim.tick, desync_events, mismatch_reports, resyncs.size(), forced_frames])
	await get_tree().create_timer(0.5).timeout
	get_tree().quit()


# ------------------------------------------------------------------ for the HUD

func hud_stats() -> Dictionary:
	return {"role": "server", "tick": sim.tick, "resyncs": resyncs.size(), "desyncs": desync_events}
