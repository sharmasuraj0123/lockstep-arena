## In-process host: the same authority logic as the server (frames = player inputs + drone AI)
## with no network. Used for practice (you vs bots), for recording the determinism-test log,
## and for the fallback gameplay clip. Inputs apply on the next tick (no delay needed).
extends Node

const Sim := preload("res://scripts/sim/sim.gd")
const Arena := preload("res://scripts/sim/arena.gd")
const Brain := preload("res://scripts/ai/brain.gd")
const Bot := preload("res://scripts/ai/bot.gd")
const ReplayLog := preload("res://scripts/net/replay_log.gd")

var opts := {}
var sim := Sim.new()
var brain := Brain.new()
var bots := {}                 # slot -> Bot
var slot := -1                 # the local human's slot, -1 if all bots
var input_provider: Callable
var max_ticks := 0
var record: ReplayLog
var hash_file: FileAccess
var t_start := 0
var names: Array = []


func start(o: Dictionary) -> int:
	opts = o
	var players := clampi(int(o.get("players", 2)), 1, 4)
	var seed_value := int(o.get("seed", 1234))
	slot = -1 if o.has("bots-only") else 0
	var mask := (1 << players) - 1
	names = []
	for s in Arena.SLOTS:
		names.append(("You" if s == slot else "Bot " + Arena.NAMES[s]) if Arena.is_active(mask, s) else "")
	var cfg := {"seed": seed_value, "slots": mask, "cores": int(o.get("cores", 4)), "drones": int(o.get("drones", 3)),
		"lives": int(o.get("lives", 5)), "round_s": int(o.get("round", 180)), "names": names}
	sim.build(cfg)
	brain.setup(cfg)
	for s in Arena.SLOTS:
		if Arena.is_active(mask, s) and s != slot:
			bots[s] = Bot.new(s, seed_value * 31 + s)
	max_ticks = int(o.get("ticks", 0))
	if o.has("record"):
		record = ReplayLog.new()
		record.open_write(str(o.record), {"cfg": cfg, "who": "offline"})
	if o.has("hash-out"):
		DirAccess.make_dir_recursive_absolute(str(o["hash-out"]).get_base_dir())
		hash_file = FileAccess.open(str(o["hash-out"]), FileAccess.WRITE)
	t_start = Time.get_ticks_usec()
	print("[offline] %d player(s) (%s), %d drones, seed %d%s" % [players, "all bots" if slot < 0 else "you are slot 0",
		cfg.drones, seed_value, ", %d ticks" % max_ticks if max_ticks > 0 else ""])
	return OK


func _physics_process(_delta: float) -> void:
	if not sim.is_built():
		return
	sim.begin_frame()
	if max_ticks > 0 and sim.tick >= max_ticks:
		_finish()
		return
	var f := sim.empty_frame()
	for s in Arena.SLOTS:
		var inp := PackedByteArray([0, 0, 0])
		if s == slot and input_provider.is_valid():
			inp = input_provider.call()
		elif bots.has(s):
			inp = bots[s].think(sim)
		for k in 3:
			f[1 + s * 3 + k] = inp[k]
	var ai := brain.think(sim)
	for k in ai.size():
		f[1 + 3 * Arena.SLOTS + k] = ai[k]
	if hash_file:
		hash_file.store_line("%d %016x" % [sim.tick, sim.state_hash()])
	if record:
		record.add_frame(sim.tick, f)
	sim.advance(f)


func _finish() -> void:
	var secs := (Time.get_ticks_usec() - t_start) / 1e6
	if record:
		record.close()
		record = null
	if hash_file:
		hash_file.close()
		hash_file = null
	print("[offline] done: %d ticks in %.1f s (%.0f ticks/s), lives %s, round %d, navmesh %d polys, ai %.0f us/tick, %d paths" % [
		sim.tick, secs, sim.tick / maxf(secs, 0.001), Array(sim.lives), sim.round_no, brain.navmesh.get_polygon_count(),
		brain.think_us_total / maxf(1.0, brain.think_calls), brain.paths_planned])
	sim.free_world()
	brain.teardown()
	get_tree().quit()


func hud_stats() -> Dictionary:
	return {"role": "offline", "tick": sim.tick}
