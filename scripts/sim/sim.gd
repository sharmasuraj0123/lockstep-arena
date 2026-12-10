## The deterministic arena simulation.
##
## Everything that can change the outcome lives here and is driven only by input frames.
## Bodies are created through PhysicsServer3D, in a fixed order, on a private Jolt space that
## this object owns. The space is inactive except on physics frames where advance() ran, so
## Godot's physics loop steps it exactly once per simulated tick and never on its own.
##
## A tick T goes: logic(T) (scoring, respawns, round timer) -> apply frame T's inputs as forces
## and impulses -> one Jolt step. "State at tick T" (hash and snapshot) is taken before logic(T).
##
## load_snapshot() frees the whole space and builds a new one, so after a resync every peer has
## the same Jolt internals too (body IDs, contact cache, broadphase), not just the same positions.
extends RefCounted

const Arena := preload("res://scripts/sim/arena.gd")

enum { ROLLER, CORE, DRONE }
enum { PLAY, OVER }

const TICK_RATE := 60
const SNAP_MAGIC := 0x50414E53   # "SNAP"

# Input bytes per player: buttons, move x (s8), move z (s8). Drones: flags, dir x, dir z.
const BTN_DASH := 1
const BTN_BRAKE := 2
const BTN_HOP := 4
const DRONE_SPRINT := 1
const FRAME_RESYNC := 1

const GRAVITY := 16.0
const FALL_Y := -1.6

const ROLLER_R := 0.6
const ROLLER_MASS := 3.0
const ROLL_SPEED := 10.0     # m/s the stick asks for
const ROLL_GAIN := 5.0       # 1/s, velocity error -> acceleration
const ROLL_ACCEL := 24.0     # m/s^2 cap
const AIR_CONTROL := 0.35
const BRAKE_GAIN := 4.0
const DASH_DV := 9.0
const DASH_CD := 70
const HOP_DV := 6.5
const HOP_CD := 45

const CORE_R := 0.85
const CORE_MASS := 2.0

const DRONE_R := 0.45
const DRONE_H := 1.7
const DRONE_MASS := 5.0
const DRONE_SPEED := 4.8
const DRONE_SPRINT_SPEED := 6.6
const DRONE_GAIN := 6.0
const DRONE_ACCEL := 20.0

const PARK_TICKS := [75, 90, 120]   # by kind: roller, core, drone
const OVER_TICKS := 300

var cfg := {}
var tick := 0
var space := RID()
var shapes: Array[RID] = []
var statics: Array[RID] = []
var rids: Array[RID] = []
var kinds := PackedInt32Array()
var owners := PackedInt32Array()     # roller: slot, core: index, drone: index
var radii := PackedFloat32Array()
var park := PackedInt32Array()       # > 0: parked below the arena, ticks until respawn
var roller_of := PackedInt32Array([-1, -1, -1, -1])
var cores := PackedInt32Array()
var drones := PackedInt32Array()

# Game state (all integers, so it hashes and restores exactly).
var rng := RandomNumberGenerator.new()
var lives := PackedInt32Array([0, 0, 0, 0])
var phase := PLAY
var phase_ticks := 0
var round_no := 1
var winner := -1
var dash_cd := PackedInt32Array([0, 0, 0, 0])
var hop_cd := PackedInt32Array([0, 0, 0, 0])
var prev_buttons := PackedInt32Array([0, 0, 0, 0])

# For the view (not part of the state).
var prev_xf: Array[Transform3D] = []
var stepped := false
var keep_events := false
var events: Array = []
var rebuilds := 0


func is_built() -> bool:
	return space.is_valid()


func frame_size() -> int:
	return 1 + 3 * Arena.SLOTS + 3 * int(cfg.get("drones", 0))


func empty_frame() -> PackedByteArray:
	var f := PackedByteArray()
	f.resize(frame_size())
	return f


static func pack_input(buttons: int, move: Vector2) -> PackedByteArray:
	var b := PackedByteArray([buttons & 0xFF, 0, 0])
	b.encode_s8(1, clampi(roundi(move.x * 127.0), -127, 127))
	b.encode_s8(2, clampi(roundi(move.y * 127.0), -127, 127))
	return b


func active_slots() -> Array:
	var out := []
	for s in Arena.SLOTS:
		if Arena.is_active(int(cfg.get("slots", 0)), s):
			out.append(s)
	return out


# ------------------------------------------------------------------ build / teardown

## Fresh match from a config: {seed, slots (bitmask), cores, drones, lives, round_s}.
func build(c: Dictionary) -> void:
	free_world()
	cfg = c.duplicate(true)
	rng.seed = int(cfg.get("seed", 1))
	tick = 0
	_reset_game_state()
	round_no = 1
	_create_world()
	_capture_prev()


func free_world() -> void:
	for r in rids:
		PhysicsServer3D.free_rid(r)
	for r in statics:
		PhysicsServer3D.free_rid(r)
	for r in shapes:
		PhysicsServer3D.free_rid(r)
	if space.is_valid():
		PhysicsServer3D.free_rid(space)
	rids.clear()
	statics.clear()
	shapes.clear()
	space = RID()
	stepped = false


func _reset_game_state() -> void:
	var mask := int(cfg.get("slots", 0))
	for s in Arena.SLOTS:
		lives[s] = int(cfg.get("lives", 5)) if Arena.is_active(mask, s) else 0
		dash_cd[s] = 0
		hop_cd[s] = 0
		prev_buttons[s] = 0
	phase = PLAY
	phase_ticks = int(cfg.get("round_s", 180)) * TICK_RATE
	winner = -1


func _create_world() -> void:
	space = PhysicsServer3D.space_create()
	PhysicsServer3D.space_set_active(space, false)
	PhysicsServer3D.area_set_param(space, PhysicsServer3D.AREA_PARAM_GRAVITY, GRAVITY)
	PhysicsServer3D.area_set_param(space, PhysicsServer3D.AREA_PARAM_GRAVITY_VECTOR, Vector3.DOWN)
	var mask := int(cfg.get("slots", 0))

	# Static arena, always in this order.
	for b in Arena.floor_boxes(mask):
		_static(_box_shape(b[1]), Transform3D(Basis(), b[0]), 0.8, 0.15)
	for b in Arena.wall_boxes():
		_static(_box_shape(b[1]), Transform3D(Basis(), b[0]), 0.3, 0.55)
	var pillar := PhysicsServer3D.cylinder_shape_create()
	PhysicsServer3D.shape_set_data(pillar, {"radius": Arena.PILLAR_R, "height": Arena.PILLAR_H})
	shapes.append(pillar)
	for p in Arena.PILLARS:
		_static(pillar, Transform3D(Basis(), Vector3(p.x, Arena.PILLAR_H * 0.5, p.y)), 0.3, 0.6)
	var baffle := _box_shape(Arena.BAFFLE_SIZE)
	for b in Arena.baffles():
		_static(baffle, b[0], 0.3, 0.5)

	# Dynamic bodies: rollers (active slots), cores, drones.
	rids.clear()
	kinds.clear()
	owners.clear()
	radii.clear()
	park.clear()
	cores.clear()
	drones.clear()
	roller_of = PackedInt32Array([-1, -1, -1, -1])
	var ball := PhysicsServer3D.sphere_shape_create()
	PhysicsServer3D.shape_set_data(ball, ROLLER_R)
	shapes.append(ball)
	for s in Arena.SLOTS:
		if Arena.is_active(mask, s):
			roller_of[s] = _dynamic(ROLLER, s, ball, ROLLER_R, ROLLER_MASS, Arena.roller_spawn(s, ROLLER_R), 0.9, 0.35, 0.15, 0.6)
	var core := PhysicsServer3D.sphere_shape_create()
	PhysicsServer3D.shape_set_data(core, CORE_R)
	shapes.append(core)
	var n_cores := int(cfg.get("cores", 4))
	for k in n_cores:
		cores.append(_dynamic(CORE, k, core, CORE_R, CORE_MASS, Arena.core_spawn(k, n_cores, CORE_R), 0.7, 0.45, 0.25, 0.8))
	var capsule := PhysicsServer3D.capsule_shape_create()
	PhysicsServer3D.shape_set_data(capsule, {"radius": DRONE_R, "height": DRONE_H})
	shapes.append(capsule)
	for d in int(cfg.get("drones", 0)):
		var i := _dynamic(DRONE, d, capsule, DRONE_R, DRONE_MASS, Arena.drone_spawn(d, DRONE_H * 0.5), 0.25, 0.1, 0.4, 0.0)
		for axis in [PhysicsServer3D.BODY_AXIS_ANGULAR_X, PhysicsServer3D.BODY_AXIS_ANGULAR_Y, PhysicsServer3D.BODY_AXIS_ANGULAR_Z]:
			PhysicsServer3D.body_set_axis_lock(rids[i], axis, true)
		drones.append(i)
	rebuilds += 1


func _box_shape(size: Vector3) -> RID:
	var s := PhysicsServer3D.box_shape_create()
	PhysicsServer3D.shape_set_data(s, size * 0.5)
	shapes.append(s)
	return s


func _static(shape: RID, xf: Transform3D, friction: float, bounce: float) -> void:
	var b := PhysicsServer3D.body_create()
	PhysicsServer3D.body_set_mode(b, PhysicsServer3D.BODY_MODE_STATIC)
	PhysicsServer3D.body_add_shape(b, shape)
	PhysicsServer3D.body_set_param(b, PhysicsServer3D.BODY_PARAM_FRICTION, friction)
	PhysicsServer3D.body_set_param(b, PhysicsServer3D.BODY_PARAM_BOUNCE, bounce)
	PhysicsServer3D.body_set_state(b, PhysicsServer3D.BODY_STATE_TRANSFORM, xf)
	PhysicsServer3D.body_set_space(b, space)
	statics.append(b)


func _dynamic(kind: int, owner: int, shape: RID, radius: float, mass: float, at: Vector3,
		friction: float, bounce: float, lin_damp: float, ang_damp: float) -> int:
	var b := PhysicsServer3D.body_create()
	PhysicsServer3D.body_set_mode(b, PhysicsServer3D.BODY_MODE_RIGID)
	PhysicsServer3D.body_add_shape(b, shape)
	PhysicsServer3D.body_set_param(b, PhysicsServer3D.BODY_PARAM_MASS, mass)
	PhysicsServer3D.body_set_param(b, PhysicsServer3D.BODY_PARAM_FRICTION, friction)
	PhysicsServer3D.body_set_param(b, PhysicsServer3D.BODY_PARAM_BOUNCE, bounce)
	PhysicsServer3D.body_set_param(b, PhysicsServer3D.BODY_PARAM_LINEAR_DAMP_MODE, PhysicsServer3D.BODY_DAMP_MODE_REPLACE)
	PhysicsServer3D.body_set_param(b, PhysicsServer3D.BODY_PARAM_ANGULAR_DAMP_MODE, PhysicsServer3D.BODY_DAMP_MODE_REPLACE)
	PhysicsServer3D.body_set_param(b, PhysicsServer3D.BODY_PARAM_LINEAR_DAMP, lin_damp)
	PhysicsServer3D.body_set_param(b, PhysicsServer3D.BODY_PARAM_ANGULAR_DAMP, ang_damp)
	PhysicsServer3D.body_set_enable_continuous_collision_detection(b, kind != DRONE)
	PhysicsServer3D.body_set_state(b, PhysicsServer3D.BODY_STATE_TRANSFORM, Transform3D(Basis(), at))
	PhysicsServer3D.body_set_space(b, space)
	rids.append(b)
	kinds.append(kind)
	owners.append(owner)
	radii.append(radius)
	park.append(0)
	return rids.size() - 1


# ------------------------------------------------------------------ stepping

## Call at the start of every physics frame: closes the previous step (if any) so the space
## only moves on frames where advance() is called again.
func begin_frame() -> void:
	stepped = false
	if space.is_valid():
		PhysicsServer3D.space_set_active(space, false)


## Simulate tick `tick` with this input frame. The Jolt step itself runs right after the
## current _physics_process, inside Godot's physics loop.
func advance(frame: PackedByteArray) -> void:
	assert(frame.size() == frame_size(), "frame size mismatch")
	if not keep_events:
		events.clear()
	_logic()
	_apply_inputs(frame)
	_capture_prev()
	PhysicsServer3D.space_set_active(space, true)
	stepped = true
	tick += 1


func _capture_prev() -> void:
	prev_xf.resize(rids.size())
	for i in rids.size():
		prev_xf[i] = xform(i)


func xform(i: int) -> Transform3D:
	return PhysicsServer3D.body_get_state(rids[i], PhysicsServer3D.BODY_STATE_TRANSFORM)


func pos(i: int) -> Vector3:
	return xform(i).origin


func vel(i: int) -> Vector3:
	return PhysicsServer3D.body_get_state(rids[i], PhysicsServer3D.BODY_STATE_LINEAR_VELOCITY)


# ------------------------------------------------------------------ rules

func _logic() -> void:
	var mask := int(cfg.get("slots", 0))
	for i in rids.size():
		if park[i] > 0:
			park[i] -= 1
			if park[i] == 0:
				_respawn(i)
			continue
		var p := pos(i)
		if p.y < FALL_Y or absf(p.x) > Arena.HALF + 6.0 or absf(p.z) > Arena.HALF + 6.0:
			if kinds[i] == CORE and phase == PLAY:
				var s := Arena.pocket_at(p, mask)
				if s >= 0 and lives[s] > 0:
					lives[s] -= 1
					events.append({"type": "goal", "slot": s, "core": owners[i]})
			elif kinds[i] == ROLLER:
				events.append({"type": "fell", "slot": owners[i]})
			_park(i)
	for s in Arena.SLOTS:
		if dash_cd[s] > 0:
			dash_cd[s] -= 1
		if hop_cd[s] > 0:
			hop_cd[s] -= 1

	if phase == PLAY:
		phase_ticks -= 1
		var active := active_slots()
		var alive := []
		for s in active:
			if lives[s] > 0:
				alive.append(s)
		var done := phase_ticks <= 0
		if active.size() >= 2 and alive.size() <= 1:
			done = true
		elif active.size() == 1 and alive.is_empty():
			done = true
		if done:
			phase = OVER
			phase_ticks = OVER_TICKS
			winner = _leader(active)
			events.append({"type": "over", "winner": winner})
	else:
		phase_ticks -= 1
		if phase_ticks <= 0:
			_reset_round()


## Slot with the most lives left, or -1 on a tie (or a solo game).
func _leader(active: Array) -> int:
	if active.size() < 2:
		return -1
	var best := -1
	var tie := false
	for s in active:
		if best < 0 or lives[s] > lives[best]:
			best = s
			tie = false
		elif lives[s] == lives[best]:
			tie = true
	return -1 if tie else best


func _reset_round() -> void:
	_reset_game_state()
	round_no += 1
	for i in rids.size():
		park[i] = 0
		PhysicsServer3D.body_set_param(rids[i], PhysicsServer3D.BODY_PARAM_GRAVITY_SCALE, 1.0)
		_place(i, _spawn_point(i))
	events.append({"type": "round", "round": round_no})


func _spawn_point(i: int) -> Vector3:
	match kinds[i]:
		ROLLER:
			return Arena.roller_spawn(owners[i], ROLLER_R)
		CORE:
			return Arena.core_spawn(owners[i], cores.size(), CORE_R)
		_:
			return Arena.drone_spawn(owners[i], DRONE_H * 0.5)


func _park(i: int) -> void:
	_place(i, Vector3(-40.0 + 3.0 * i, -60.0, 40.0))
	PhysicsServer3D.body_set_param(rids[i], PhysicsServer3D.BODY_PARAM_GRAVITY_SCALE, 0.0)
	park[i] = PARK_TICKS[kinds[i]]


func _respawn(i: int) -> void:
	var at := _spawn_point(i)
	if kinds[i] == CORE:   # dropped back in near the centre
		at = Vector3(rng.randf_range(-1.6, 1.6), 4.5, rng.randf_range(-1.6, 1.6))
	PhysicsServer3D.body_set_param(rids[i], PhysicsServer3D.BODY_PARAM_GRAVITY_SCALE, 1.0)
	_place(i, at)
	events.append({"type": "spawn", "body": i})


func _place(i: int, at: Vector3) -> void:
	var r := rids[i]
	PhysicsServer3D.body_set_state(r, PhysicsServer3D.BODY_STATE_TRANSFORM, Transform3D(Basis(), at))
	PhysicsServer3D.body_set_state(r, PhysicsServer3D.BODY_STATE_LINEAR_VELOCITY, Vector3.ZERO)
	PhysicsServer3D.body_set_state(r, PhysicsServer3D.BODY_STATE_ANGULAR_VELOCITY, Vector3.ZERO)
	PhysicsServer3D.body_set_state(r, PhysicsServer3D.BODY_STATE_SLEEPING, false)


func _apply_inputs(frame: PackedByteArray) -> void:
	for s in Arena.SLOTS:
		var i := roller_of[s]
		var o := 1 + s * 3
		var buttons := frame[o]
		if i >= 0 and park[i] == 0:
			_drive_roller(s, i, buttons, Vector2(frame.decode_s8(o + 1), frame.decode_s8(o + 2)) / 127.0)
		prev_buttons[s] = buttons
	for d in drones.size():
		var i := drones[d]
		var o := 1 + 3 * Arena.SLOTS + d * 3
		if park[i] == 0:
			_drive_drone(i, frame[o], Vector2(frame.decode_s8(o + 1), frame.decode_s8(o + 2)) / 127.0)


func _drive_roller(s: int, i: int, buttons: int, move: Vector2) -> void:
	var r := rids[i]
	var v := vel(i)
	var vxz := Vector2(v.x, v.z)
	var p := pos(i)
	var grounded := p.y < ROLLER_R + 0.12 and p.y > -0.3
	if move.length_squared() > 1.0:
		move = move.normalized()
	var acc := Vector2.ZERO
	if move.length_squared() > 0.0025:
		acc = ((move * ROLL_SPEED - vxz) * ROLL_GAIN).limit_length(ROLL_ACCEL)
		if not grounded:
			acc *= AIR_CONTROL
	if buttons & BTN_BRAKE:
		acc -= vxz * BRAKE_GAIN
	if acc != Vector2.ZERO:
		PhysicsServer3D.body_apply_central_force(r, Vector3(acc.x, 0.0, acc.y) * ROLLER_MASS)
	var pressed := buttons & ~prev_buttons[s]
	if pressed & BTN_DASH and dash_cd[s] == 0:
		var dir := move if move.length_squared() > 0.01 else vxz
		if dir.length_squared() > 0.01:
			dir = dir.normalized()
			PhysicsServer3D.body_apply_central_impulse(r, Vector3(dir.x, 0.0, dir.y) * DASH_DV * ROLLER_MASS)
			dash_cd[s] = DASH_CD
			events.append({"type": "dash", "slot": s})
	if pressed & BTN_HOP and hop_cd[s] == 0 and grounded:
		PhysicsServer3D.body_apply_central_impulse(r, Vector3.UP * HOP_DV * ROLLER_MASS)
		hop_cd[s] = HOP_CD
		events.append({"type": "hop", "slot": s})


func _drive_drone(i: int, flags: int, dir: Vector2) -> void:
	var v := vel(i)
	if dir.length_squared() > 1.0:
		dir = dir.normalized()
	var speed := DRONE_SPRINT_SPEED if flags & DRONE_SPRINT else DRONE_SPEED
	var acc := ((dir * speed - Vector2(v.x, v.z)) * DRONE_GAIN).limit_length(DRONE_ACCEL)
	PhysicsServer3D.body_apply_central_force(rids[i], Vector3(acc.x, 0.0, acc.y) * DRONE_MASS)


## Debug only (--inject-desync): move one core by a millimetre on this peer.
func debug_nudge() -> void:
	if cores.size() > 0:
		var i := cores[0]
		var t := xform(i)
		t.origin.x += 0.001
		PhysicsServer3D.body_set_state(rids[i], PhysicsServer3D.BODY_STATE_TRANSFORM, t)


# ------------------------------------------------------------------ snapshot / hash

func snapshot() -> PackedByteArray:
	var s := StreamPeerBuffer.new()
	s.put_u32(SNAP_MAGIC)
	s.put_var(cfg)
	_write_state(s)
	return s.data_array


func load_snapshot(bytes: PackedByteArray) -> void:
	var s := StreamPeerBuffer.new()
	s.data_array = bytes
	assert(s.get_u32() == SNAP_MAGIC, "not a snapshot")
	var c: Dictionary = s.get_var()
	free_world()
	cfg = c
	_create_world()
	_read_state(s)
	_capture_prev()


## MD5 of the exact state bytes (float32 bit patterns), folded to 64 bits.
func state_hash() -> int:
	var s := StreamPeerBuffer.new()
	_write_state(s)
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_MD5)
	ctx.update(s.data_array)
	return ctx.finish().decode_s64(0)


func _write_state(s: StreamPeerBuffer) -> void:
	s.put_u32(tick)
	s.put_64(rng.state)
	s.put_8(phase)
	s.put_32(phase_ticks)
	s.put_32(round_no)
	s.put_8(winner)
	for k in Arena.SLOTS:
		s.put_32(lives[k])
		s.put_32(dash_cd[k])
		s.put_32(hop_cd[k])
		s.put_u8(prev_buttons[k])
	s.put_32(rids.size())
	for i in rids.size():
		var r := rids[i]
		s.put_32(park[i])
		var t: Transform3D = PhysicsServer3D.body_get_state(r, PhysicsServer3D.BODY_STATE_TRANSFORM)
		for c in [t.basis.x, t.basis.y, t.basis.z, t.origin,
				PhysicsServer3D.body_get_state(r, PhysicsServer3D.BODY_STATE_LINEAR_VELOCITY),
				PhysicsServer3D.body_get_state(r, PhysicsServer3D.BODY_STATE_ANGULAR_VELOCITY)]:
			s.put_float(c.x)
			s.put_float(c.y)
			s.put_float(c.z)
		s.put_u8(1 if PhysicsServer3D.body_get_state(r, PhysicsServer3D.BODY_STATE_SLEEPING) else 0)


func _read_state(s: StreamPeerBuffer) -> void:
	tick = s.get_u32()
	rng.state = s.get_64()
	phase = s.get_8()
	phase_ticks = s.get_32()
	round_no = s.get_32()
	winner = s.get_8()
	for k in Arena.SLOTS:
		lives[k] = s.get_32()
		dash_cd[k] = s.get_32()
		hop_cd[k] = s.get_32()
		prev_buttons[k] = s.get_u8()
	var n := s.get_32()
	assert(n == rids.size(), "snapshot body count mismatch")
	for i in n:
		var r := rids[i]
		park[i] = s.get_32()
		var v := []
		for k in 6:
			v.append(Vector3(s.get_float(), s.get_float(), s.get_float()))
		var sleeping := s.get_u8() == 1
		PhysicsServer3D.body_set_param(r, PhysicsServer3D.BODY_PARAM_GRAVITY_SCALE, 0.0 if park[i] > 0 else 1.0)
		PhysicsServer3D.body_set_state(r, PhysicsServer3D.BODY_STATE_TRANSFORM, Transform3D(Basis(v[0], v[1], v[2]), v[3]))
		PhysicsServer3D.body_set_state(r, PhysicsServer3D.BODY_STATE_LINEAR_VELOCITY, v[4])
		PhysicsServer3D.body_set_state(r, PhysicsServer3D.BODY_STATE_ANGULAR_VELOCITY, v[5])
		PhysicsServer3D.body_set_state(r, PhysicsServer3D.BODY_STATE_SLEEPING, sleeping)
