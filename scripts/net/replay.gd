## Replays a log recorded by a client, the server or the offline host: builds the world from the
## logged config (or the first logged snapshot), feeds the logged frames one per tick, and loads
## logged snapshots at their ticks. With --hash-out it writes the state hash of every tick, and
## with --runs N it plays the log N times in this process, each on a fresh physics space.
extends Node

const Sim := preload("res://scripts/sim/sim.gd")
const ReplayLog := preload("res://scripts/net/replay_log.gd")

var opts := {}
var sim := Sim.new()
var rlog := ReplayLog.new()
var slot := -1
var names: Array = []
var runs := 1
var run := 0
var stop_tick := -1
var hash_file: FileAccess
var t_run := 0
var loaded_tick := -1


func start(o: Dictionary) -> int:
	opts = o
	if not rlog.open_read(str(o.replay)):
		get_tree().quit(1)
		return FAILED
	runs = maxi(1, int(o.get("runs", 1)))
	var cfg: Dictionary = rlog.header.get("cfg", {})
	names = cfg.get("names", ["", "", "", ""])
	slot = int(o.get("follow", rlog.header.get("slot", -1)))
	if o.has("seconds"):
		stop_tick = rlog.first_tick + int(float(o.seconds) * 60.0)
	print("[replay] %s: recorded by %s, ticks %d..%d, %d snapshot(s), %d run(s)" % [str(o.replay).get_file(),
		rlog.header.get("who", "?"), rlog.first_tick, rlog.last_tick, rlog.snapshots.size(), runs])
	_begin_run()
	return OK


func _begin_run() -> void:
	run += 1
	sim.free_world()
	if rlog.snapshots.has(rlog.first_tick):
		sim.load_snapshot(rlog.snapshots[rlog.first_tick])
		loaded_tick = rlog.first_tick
	else:
		sim.build(rlog.header.cfg)
		loaded_tick = -1
	if opts.has("hash-out"):
		var path := str(opts["hash-out"])
		if runs > 1:
			path = path.get_basename() + ".run%d." % run + path.get_extension()
		DirAccess.make_dir_recursive_absolute(path.get_base_dir())
		hash_file = FileAccess.open(path, FileAccess.WRITE)
	t_run = Time.get_ticks_usec()


func _physics_process(_delta: float) -> void:
	if not sim.is_built():
		return
	sim.begin_frame()
	var t := sim.tick
	if rlog.snapshots.has(t) and loaded_tick != t:
		sim.load_snapshot(rlog.snapshots[t])
		loaded_tick = t
	if not rlog.frames.has(t) or (stop_tick >= 0 and t >= stop_tick):
		_end_run()
		return
	if hash_file:
		hash_file.store_line("%d %016x" % [t, sim.state_hash()])
	sim.advance(rlog.frames[t])


func _end_run() -> void:
	var secs := (Time.get_ticks_usec() - t_run) / 1e6
	if hash_file:
		hash_file.close()
		hash_file = null
	print("[replay] run %d/%d: %d ticks in %.1f s (%.0f ticks/s), final hash %016x, lives %s" % [run, runs,
		sim.tick - rlog.first_tick, secs, (sim.tick - rlog.first_tick) / maxf(secs, 0.001), sim.state_hash(), Array(sim.lives)])
	if run < runs:
		_begin_run()
	else:
		sim.free_world()
		get_tree().quit()


func hud_stats() -> Dictionary:
	return {"role": "replay", "tick": sim.tick, "last": rlog.last_tick}
