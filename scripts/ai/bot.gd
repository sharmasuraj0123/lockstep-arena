## Player bot: produces the same 3-byte input a human would, from the peer's own view of the
## simulation. Used for scripted sessions, the determinism log, and empty seats offline.
## It does not need to be deterministic: its output is the input, and inputs are what the
## lockstep shares.
extends RefCounted

const Arena := preload("res://scripts/sim/arena.gd")
const Sim := preload("res://scripts/sim/sim.gd")

var slot := 0
var rng := RandomNumberGenerator.new()
var target := -1
var retarget := 0
var stuck := 0
var wander := 0
var wander_dir := Vector2.ZERO
var last_pos := Vector3.ZERO
var held := 0   # buttons held for a few ticks so the press registers


func _init(s: int, seed_value: int) -> void:
	slot = s
	rng.seed = seed_value


func think(sim: Sim) -> PackedByteArray:
	var i: int = sim.roller_of[slot]
	if i < 0 or sim.park[i] > 0 or not sim.is_built():
		return Sim.pack_input(0, Vector2.ZERO)
	var me := sim.pos(i)
	var mask := int(sim.cfg.get("slots", 0))

	# Stuck against a pillar or wall: roll somewhere random for a bit.
	if me.distance_to(last_pos) < 0.03:
		stuck += 1
	else:
		stuck = maxi(0, stuck - 1)
	last_pos = me
	if stuck > 50:
		stuck = 0
		wander = 30
		wander_dir = Vector2.from_angle(rng.randf() * TAU)
	if wander > 0:
		wander -= 1
		return Sim.pack_input(0, wander_dir)

	_pick_target(sim, me)
	if target < 0:
		var home := Arena.corner3(slot) * 5.0 - me
		return Sim.pack_input(0, Vector2(home.x, home.z).limit_length(1.0))
	var core := sim.pos(target)
	# Defend: a core near my pocket gets pushed back to the middle; otherwise attack the
	# nearest opponent's pocket.
	var mine := Arena.pocket_center(slot)
	var goal := Vector3.ZERO
	if Vector2(core.x - mine.x, core.z - mine.z).length() > 9.0:
		goal = _victim_pocket(sim, core, mask)
	var push := goal - core
	push.y = 0.0
	push = push.normalized() if push.length() > 0.1 else -Arena.corner3(slot).normalized()
	var reach := Sim.ROLLER_R + Sim.CORE_R + 0.3
	var behind := core - push * reach
	var to_core := core - me
	to_core.y = 0.0
	var along := to_core.dot(push)
	var lateral := (to_core - push * along).length()
	var buttons := 0
	var dir: Vector3
	if along > 0.2 and lateral < 0.6:
		dir = (push * 0.7 + to_core.normalized() * 0.3).normalized()
		if along < 3.0 and sim.dash_cd[slot] == 0 and rng.randf() < 0.04:
			held = 4
	else:
		dir = behind - me
		dir.y = 0.0
		var t := clampf(to_core.dot(dir.normalized()), 0.0, dir.length())
		if along < 0.0 and (me + dir.normalized() * t).distance_to(core) < reach:
			var side := Vector3(-dir.z, 0.0, dir.x).normalized()
			if side.dot(me - core) < 0.0:
				side = -side
			dir = dir.normalized() * 0.3 + side
		dir = dir.normalized()
	if held > 0:
		held -= 1
		buttons |= Sim.BTN_DASH
	var jitter := Vector2.from_angle(rng.randf() * TAU) * 0.08
	return Sim.pack_input(buttons, (Vector2(dir.x, dir.z) + jitter).limit_length(1.0))


func _pick_target(sim: Sim, me: Vector3) -> void:
	retarget -= 1
	if target >= 0 and sim.park[target] == 0 and retarget > 0:
		return
	retarget = 40 + rng.randi_range(0, 20)
	var best := -1
	var best_d := INF
	var mine := Arena.pocket_center(slot)
	for c in sim.cores:
		if sim.park[c] > 0:
			continue
		var p := sim.pos(c)
		if p.y < -0.3:
			continue
		var d := me.distance_to(p)
		if p.distance_to(mine) < 9.0:
			d *= 0.5   # threats first
		if d < best_d:
			best_d = d
			best = c
	target = best


func _victim_pocket(sim: Sim, core: Vector3, mask: int) -> Vector3:
	var best := Vector3.ZERO
	var best_d := INF
	for s in Arena.SLOTS:
		if s == slot or not Arena.is_active(mask, s) or sim.lives[s] <= 0:
			continue
		var p := Arena.pocket_center(s)
		var d := core.distance_to(p)
		if d < best_d:
			best_d = d
			best = p
	return best
