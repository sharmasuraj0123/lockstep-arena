## Lockstep client. Each physics frame it
##   - samples its input (keyboard or bot) and tags it for tick (current + input delay);
##   - sends every input the server hasn't acknowledged (unreliable, redundant);
##   - steps the simulation only if it holds the server's complete frame for the next tick,
##     and otherwise waits (a "stall"), never predicting;
##   - every HASH_EVERY ticks reports its state hash, RTT and buffer to the server;
##   - on a RESYNC frame, waits for the snapshot and rebuilds the world from it at that tick.
## If it falls behind (a backlog of frames), it runs physics at 2x until caught up: twice the
## ticks per second with time_scale 2, so each Jolt step still gets exactly 1/60 s.
extends Node

const Proto := preload("res://scripts/net/proto.gd")
const Sim := preload("res://scripts/sim/sim.gd")
const ReplayLog := preload("res://scripts/net/replay_log.gd")

enum { CONNECTING, LOBBY, PLAYING, ENDED }

var opts := {}
var mp: SceneMultiplayer
var enet := ENetMultiplayerPeer.new()
var sim := Sim.new()
var state := CONNECTING
var status_text := "connecting..."
var slot := -1
var delay := 3
var names: Array = ["", "", "", ""]
var input_provider: Callable           # -> PackedByteArray(3)

var frames := {}                        # tick -> frame bytes, received but not simulated yet
var frame_contig := -1                  # every frame up to this tick has been received
var snapshots := {}                     # tick -> snapshot bytes
var loaded_tick := -1
var my_inputs := {}                     # tick -> input bytes, sent but not acknowledged
var next_input_tick := 0
var input_start := 0
var input_ack := -1
var server_tick := 0

var lag_ms := 0.0                       # --lag: artificial round trip, half each way
var _out_q: Array = []
var _in_q: Array = []
var rtt := 0.0
var jitter := 0.0
var rtt_sum := 0.0
var rtt_n := 0
var rtt_max := 0.0
var _ping_at := 0.0

var stalls := 0
var stepped_ticks := 0
var resyncs := 0
var catchup := false
var catchup_frames := 0
var _catchup_count := 0
var delay_min := 99
var delay_max := 0
var delay_sum := 0
var fps_sum := 0.0
var fps_n := 0
var inject_tick := -1
var hitch_tick := -1                    # --hitch tick:ms freezes this process once (a debug hiccup)
var hitch_ms := 0
var record: ReplayLog
var hash_file: FileAccess
var started_usec := 0
var last_toast := ""


func start(o: Dictionary) -> int:
	opts = o
	lag_ms = float(o.get("lag", 0.0))
	inject_tick = int(o.get("inject-desync", -1))
	if o.has("hitch"):
		var hp := str(o.hitch).split(":")
		hitch_tick = int(hp[0])
		hitch_ms = int(hp[1]) if hp.size() > 1 else 500
	var host := str(o.get("host", "127.0.0.1"))
	var port := int(o.get("port", Proto.DEFAULT_PORT))
	var err := enet.create_client(host, port)
	if err != OK:
		status_text = "cannot connect to %s:%d (error %d)" % [host, port, err]
		push_error(status_text)
		return err
	mp = multiplayer as SceneMultiplayer
	mp.multiplayer_peer = enet
	mp.connected_to_server.connect(_on_connected)
	mp.connection_failed.connect(func(): _fail("connection to %s:%d failed" % [host, port]))
	mp.server_disconnected.connect(func(): _fail("server disconnected"))
	mp.peer_packet.connect(_on_packet)
	if DisplayServer.get_name() == "headless":
		Engine.max_fps = 500   # no vsync to pace a headless client
	if o.has("hash-out"):
		DirAccess.make_dir_recursive_absolute(str(o["hash-out"]).get_base_dir())
		hash_file = FileAccess.open(str(o["hash-out"]), FileAccess.WRITE)
	status_text = "connecting to %s:%d..." % [host, port]
	print("[client %s] connecting to %s:%d%s" % [_name(), host, port, " with %.0f ms artificial lag" % lag_ms if lag_ms > 0 else ""])
	return OK


func _name() -> String:
	return str(opts.get("name", "P"))


func _on_connected() -> void:
	_send(Proto.pack_var(Proto.HELLO, {"name": _name(), "version": Proto.VERSION, "bot": opts.has("bot")}), true)
	status_text = "connected, waiting for the lobby..."


func _fail(why: String) -> void:
	if state == ENDED:
		return
	print("[client %s] %s" % [_name(), why])
	status_text = why
	if opts.has("exit-on-end"):
		_finish(why)


# ------------------------------------------------------------------ transport (with --lag)

func _send(bytes: PackedByteArray, reliable: bool) -> void:
	if lag_ms > 0.0:
		_out_q.append([Time.get_ticks_usec() + int(lag_ms * 500.0), bytes, reliable])
	else:
		_send_now(bytes, reliable)


func _send_now(bytes: PackedByteArray, reliable: bool) -> void:
	if enet.get_connection_status() != MultiplayerPeer.CONNECTION_CONNECTED:
		return
	var mode := MultiplayerPeer.TRANSFER_MODE_RELIABLE if reliable else MultiplayerPeer.TRANSFER_MODE_UNRELIABLE_ORDERED
	mp.send_bytes(bytes, 1, mode, 0)


func _on_packet(_id: int, data: PackedByteArray) -> void:
	if lag_ms > 0.0:
		_in_q.append([Time.get_ticks_usec() + int(lag_ms * 500.0), data])
	else:
		_handle(data)


func _pump_lag() -> void:
	var now := Time.get_ticks_usec()
	while not _in_q.is_empty() and _in_q[0][0] <= now:
		_handle(_in_q.pop_front()[1])
	while not _out_q.is_empty() and _out_q[0][0] <= now:
		var p: Array = _out_q.pop_front()
		_send_now(p[1], p[2])


# ------------------------------------------------------------------ server messages

func _handle(data: PackedByteArray) -> void:
	if data.is_empty():
		return
	match data[0]:
		Proto.WELCOME:
			var v: Dictionary = Proto.unpack_var(data)
			slot = int(v.slot)
			status_text = "joined as %s, waiting for players..." % ("slot %d" % slot if slot >= 0 else "spectator")
			if v.late:
				state = PLAYING
				status_text = "joining a match in progress..."
			else:
				state = LOBBY
		Proto.LOBBY:
			var v: Dictionary = Proto.unpack_var(data)
			names = v.names
			status_text = "lobby: %d / %d players" % [v.joined, v.expected]
		Proto.START:
			var v: Dictionary = Proto.unpack_var(data)
			slot = int(v.slot)
			delay = int(v.delay)
			names = v.names
			sim.build(v.cfg)
			_open_record()
			frames.clear()
			frame_contig = -1
			next_input_tick = 0
			input_start = 0
			state = PLAYING
			started_usec = Time.get_ticks_usec()
			status_text = ""
			print("[client %s] match started as slot %d, input delay %d ticks" % [_name(), slot, delay])
		Proto.FRAMES:
			_on_frames(data)
		Proto.RESYNC:
			var v: Dictionary = Proto.unpack_var(data)
			var t := int(v.tick)
			snapshots[t] = v.snap
			if int(v.start_tick) >= 0:
				input_start = int(v.start_tick)
				next_input_tick = maxi(next_input_tick, input_start)
			if not sim.is_built():
				frame_contig = maxi(frame_contig, t - 1)
			print("[client %s] resync ordered at tick %d (%s), %d bytes" % [_name(), t, v.reason, v.snap.size()])
			last_toast = "resync @%d: %s" % [t, v.reason]
		Proto.PONG:
			var s := Proto.reader(data)
			var sample := (Time.get_ticks_usec() - s.get_u64()) / 1000.0
			server_tick = s.get_32()
			if rtt_n == 0:
				rtt = sample
			jitter = lerpf(jitter, absf(sample - rtt), 0.2)
			rtt = lerpf(rtt, sample, 0.2)
			rtt_sum += sample
			rtt_n += 1
			rtt_max = maxf(rtt_max, sample)
		Proto.END:
			var v: Dictionary = Proto.unpack_var(data)
			_finish(str(v.get("reason", "server ended the session")))


func _on_frames(data: PackedByteArray) -> void:
	var s := Proto.reader(data)
	server_tick = s.get_32()
	var iack := s.get_32()
	delay = s.get_u8()
	var first := s.get_32()
	var n := s.get_u8()
	var size := s.get_u8()
	var off := s.get_position()
	var floor_tick := sim.tick if sim.is_built() else frame_contig + 1
	for k in n:
		var t := first + k
		if t >= floor_tick and t > frame_contig and not frames.has(t):
			frames[t] = data.slice(off + k * size, off + (k + 1) * size)
	while frames.has(frame_contig + 1):
		frame_contig += 1
	if iack > input_ack:
		input_ack = iack
		for t in my_inputs.keys():
			if t <= input_ack:
				my_inputs.erase(t)


func _open_record() -> void:
	if opts.has("record") and record == null:
		record = ReplayLog.new()
		record.open_write(str(opts.record), {"cfg": sim.cfg, "who": _name(), "slot": slot})


# ------------------------------------------------------------------ tick loop

func _physics_process(_delta: float) -> void:
	mp.poll()
	_pump_lag()
	if state == PLAYING:
		if not sim.is_built():
			_try_join()
		if sim.is_built():
			sim.begin_frame()
			_queue_inputs()
			_try_step()
			_check_catchup()
	if state == PLAYING or state == LOBBY:
		_send_inputs()
		_ping()
	_pump_lag()
	enet.get_host().flush()


## Late join: the world is built straight from the first snapshot we are sent.
func _try_join() -> void:
	if snapshots.is_empty():
		return
	var t: int = snapshots.keys().min()
	var snap: PackedByteArray = snapshots[t]
	sim.load_snapshot(snap)
	snapshots.erase(t)
	loaded_tick = t
	_open_record()
	if record:
		record.add_snapshot(t, snap)
	started_usec = Time.get_ticks_usec()
	status_text = ""
	print("[client %s] joined at tick %d from a snapshot" % [_name(), t])


func _queue_inputs() -> void:
	if slot < 0:
		return
	var inp: PackedByteArray = input_provider.call() if input_provider.is_valid() else Sim.pack_input(0, Vector2.ZERO)
	while next_input_tick <= sim.tick + delay:
		if next_input_tick >= input_start:
			my_inputs[next_input_tick] = inp
		next_input_tick += 1


func _try_step() -> void:
	var t := sim.tick
	if not frames.has(t):
		stalls += 1
		return
	var f: PackedByteArray = frames[t]
	if f[0] & Sim.FRAME_RESYNC and loaded_tick != t:
		if not snapshots.has(t):
			stalls += 1
			return
		var snap: PackedByteArray = snapshots[t]
		sim.load_snapshot(snap)
		snapshots.erase(t)
		loaded_tick = t
		resyncs += 1
		if record:
			record.add_snapshot(t, snap)
	var h := 0
	if t % Proto.HASH_EVERY == 0 or hash_file:
		h = sim.state_hash()
	if hash_file:
		hash_file.store_line("%d %016x" % [t, h])
	if t % Proto.HASH_EVERY == 0:
		_send_status(t, h)
	if t == inject_tick:
		sim.debug_nudge()
		print("[client %s] injected a 1 mm desync at tick %d" % [_name(), t])
	if t == hitch_tick:
		print("[client %s] freezing for %d ms at tick %d" % [_name(), hitch_ms, t])
		OS.delay_msec(hitch_ms)
	if record:
		record.add_frame(t, f)
	sim.advance(f)
	frames.erase(t)
	stepped_ticks += 1
	delay_min = mini(delay_min, delay)
	delay_max = maxi(delay_max, delay)
	delay_sum += delay


func _check_catchup() -> void:
	var backlog := frame_contig - sim.tick + 1
	if not catchup:
		_catchup_count = _catchup_count + 1 if backlog > delay + 6 else 0
		if _catchup_count > 15:
			catchup = true
			Engine.physics_ticks_per_second = 120
			Engine.time_scale = 2.0
			print("[client %s] %d frames behind: catching up at 2x" % [_name(), backlog])
	else:
		catchup_frames += 1
		if backlog <= 1:
			catchup = false
			_catchup_count = 0
			Engine.physics_ticks_per_second = 60
			Engine.time_scale = 1.0


func _send_inputs() -> void:
	var w := Proto.writer(Proto.INPUTS)
	w.put_32(frame_contig)
	var first := maxi(input_ack + 1, input_start)
	var last := next_input_tick - 1
	first = maxi(first, last - Proto.MAX_INPUTS_PER_PACKET + 1)
	var n := 0
	if slot >= 0 and last >= first:
		n = last - first + 1
	w.put_32(first)
	w.put_u8(n)
	for k in n:
		var inp: PackedByteArray = my_inputs.get(first + k, Sim.pack_input(0, Vector2.ZERO))
		w.put_data(inp)
	_send(w.data_array, false)


func _send_status(t: int, h: int) -> void:
	var fps := Engine.get_frames_per_second()
	fps_sum += fps
	fps_n += 1
	var w := Proto.writer(Proto.STATUS)
	w.put_32(t)
	w.put_64(h)
	w.put_float(rtt)
	w.put_float(jitter)
	w.put_u8(delay)
	w.put_u32(stalls)
	w.put_u16(clampi(frame_contig - sim.tick + 1, 0, 65535))
	w.put_u32(catchup_frames)
	w.put_u16(clampi(int(fps), 0, 65535))
	_send(w.data_array, true)


func _ping() -> void:
	var now := Time.get_ticks_msec() / 1000.0
	if now < _ping_at:
		return
	_ping_at = now + 0.25
	var w := Proto.writer(Proto.PING)
	w.put_u64(Time.get_ticks_usec())
	_send(w.data_array, false)


func _finish(reason: String) -> void:
	if state == ENDED:
		return
	state = ENDED
	status_text = "session ended: %s" % reason
	Engine.physics_ticks_per_second = 60
	Engine.time_scale = 1.0
	if record:
		record.close()
	if hash_file:
		hash_file.close()
		hash_file = null
	var secs := (Time.get_ticks_usec() - started_usec) / 1e6
	var summary := {"role": "client", "name": _name(), "slot": slot, "ticks": sim.tick, "stepped": stepped_ticks,
		"seconds": secs, "rtt_avg_ms": rtt_sum / maxf(1.0, rtt_n), "rtt_max_ms": rtt_max, "jitter_ms": jitter,
		"lag_ms": lag_ms, "delay_min": delay_min, "delay_max": delay_max, "delay_avg": float(delay_sum) / maxf(1.0, stepped_ticks),
		"stalls": stalls, "resyncs_applied": resyncs, "catchup_frames": catchup_frames,
		"fps_avg": fps_sum / maxf(1.0, fps_n), "rebuilds": sim.rebuilds, "hitch_ms": hitch_ms}
	print("[client %s] %s: %d ticks, rtt avg %.1f ms (max %.1f), input delay %d-%d ticks, stalls %d, resyncs %d, catch-up frames %d" % [
		_name(), reason, sim.tick, summary.rtt_avg_ms, rtt_max, delay_min, delay_max, stalls, resyncs, catchup_frames])
	if opts.has("summary"):
		var f := FileAccess.open(str(opts.summary), FileAccess.WRITE)
		f.store_string(JSON.stringify(summary, "  "))
		f.close()
	if opts.has("exit-on-end"):
		await get_tree().create_timer(0.3).timeout
		get_tree().quit()


# ------------------------------------------------------------------ for the HUD

func hud_stats() -> Dictionary:
	return {"role": "client", "tick": sim.tick, "ping": rtt, "jitter": jitter, "delay": delay,
		"backlog": frame_contig - sim.tick + 1, "stalls": stalls, "resyncs": resyncs, "catchup": catchup,
		"server_tick": server_tick, "status": status_text, "toast": last_toast}
