## Server-side AI for the drones. Runs only on the server (and in offline/record mode): it reads
## the simulation, plans paths on a Recast navmesh through NavigationServer3D, and outputs one
## small input per drone per tick. Those inputs go into the frame like a player's, so clients
## never run the AI or the navmesh and still simulate the drones bit-identically.
##
## Behaviour: each drone picks a core and herds it toward the pocket of the player with the most
## lives left (a rubber band that keeps the leader busy). It paths to the far side of the core,
## then drives through it toward the pocket.
extends RefCounted

const Arena := preload("res://scripts/sim/arena.gd")
const Sim := preload("res://scripts/sim/sim.gd")

const REPATH_TICKS := 12
const RETARGET_TICKS := 30

var map := RID()
var region := RID()
var navmesh: NavigationMesh
var bake_ms := 0.0
var think_us_total := 0
var think_calls := 0
var paths_planned := 0
var brains: Array = []   # per drone: {core, path, idx, repath, retarget, stuck}


func setup(cfg: Dictionary) -> void:
	teardown()
	var t0 := Time.get_ticks_usec()
	navmesh = NavigationMesh.new()
	navmesh.cell_size = 0.2
	navmesh.cell_height = 0.1
	navmesh.agent_radius = 0.6
	navmesh.agent_height = 1.6
	navmesh.agent_max_climb = 0.3
	navmesh.agent_max_slope = 30.0
	navmesh.filter_low_hanging_obstacles = true
	navmesh.filter_ledge_spans = true
	navmesh.filter_walkable_low_height_spans = true
	var geo := NavigationMeshSourceGeometryData3D.new()
	geo.add_faces(Arena.nav_faces(int(cfg.get("slots", 0))), Transform3D.IDENTITY)
	NavigationServer3D.bake_from_source_geometry_data(navmesh, geo)
	map = NavigationServer3D.map_create()
	NavigationServer3D.map_set_cell_size(map, navmesh.cell_size)
	NavigationServer3D.map_set_cell_height(map, navmesh.cell_height)
	NavigationServer3D.map_set_use_async_iterations(map, false)
	NavigationServer3D.map_set_active(map, true)
	region = NavigationServer3D.region_create()
	NavigationServer3D.region_set_map(region, map)
	NavigationServer3D.region_set_navigation_mesh(region, navmesh)
	NavigationServer3D.map_force_update(map)
	bake_ms = (Time.get_ticks_usec() - t0) / 1000.0
	brains.clear()
	for d in int(cfg.get("drones", 0)):
		brains.append({"core": -1, "path": PackedVector3Array(), "idx": 0, "repath": 0, "retarget": 0,
			"stuck": 0, "last": Vector3.ZERO, "wiggle": 0})
	print("[ai] navmesh baked in %.1f ms: %d polygons, %d vertices" % [bake_ms, navmesh.get_polygon_count(), navmesh.get_vertices().size()])


func teardown() -> void:
	if region.is_valid():
		NavigationServer3D.free_rid(region)
	if map.is_valid():
		NavigationServer3D.free_rid(map)
	region = RID()
	map = RID()


func ready() -> bool:
	return map.is_valid() and NavigationServer3D.map_get_iteration_id(map) > 0


## Drone inputs for the sim's current tick (3 bytes per drone).
func think(sim: Sim) -> PackedByteArray:
	var out := PackedByteArray()
	out.resize(3 * sim.drones.size())
	if sim.phase != Sim.PLAY or not ready():
		return out
	var t0 := Time.get_ticks_usec()
	var victims := _leaders(sim)
	var taken := {}
	for d in sim.drones.size():
		var i: int = sim.drones[d]
		var b: Dictionary = brains[d]
		if sim.park[i] > 0:
			b.core = -1
			continue
		var victim: int = victims[d % victims.size()] if not victims.is_empty() else -1
		if victim < 0:
			continue
		_pick_core(sim, d, b, taken)
		if b.core < 0:
			continue
		taken[b.core] = true
		var mv := _steer(sim, i, b, Arena.pocket_center(victim))
		out[d * 3] = mv[0]
		out.encode_s8(d * 3 + 1, clampi(roundi(mv[1].x * 127.0), -127, 127))
		out.encode_s8(d * 3 + 2, clampi(roundi(mv[1].y * 127.0), -127, 127))
	think_us_total += Time.get_ticks_usec() - t0
	think_calls += 1
	return out


func _leaders(sim: Sim) -> Array:
	var best := 0
	for s in sim.active_slots():
		best = maxi(best, sim.lives[s])
	var out := []
	if best > 0:
		for s in sim.active_slots():
			if sim.lives[s] == best:
				out.append(s)
	return out


func _pick_core(sim: Sim, d: int, b: Dictionary, taken: Dictionary) -> void:
	b.retarget -= 1
	if b.core >= 0 and sim.park[b.core] == 0 and b.retarget > 0:
		return
	b.retarget = RETARGET_TICKS
	var me := sim.pos(sim.drones[d])
	var best := -1
	var best_score := INF
	for c in sim.cores:
		if sim.park[c] > 0:
			continue
		var p := sim.pos(c)
		if p.y < -0.5:
			continue
		var score := me.distance_to(p) + (8.0 if taken.has(c) else 0.0)
		if c == b.core:
			score *= 0.7   # stick with the current target unless another is much closer
		if score < best_score:
			best_score = score
			best = c
	if best != b.core:
		b.path = PackedVector3Array()
	b.core = best


## Returns [flags, direction] for one drone.
func _steer(sim: Sim, i: int, b: Dictionary, goal: Vector3) -> Array:
	var me := sim.pos(i)
	var feet := Vector3(me.x, 0.0, me.z)
	var core := sim.pos(b.core)
	core.y = 0.0
	var push := goal - core
	push.y = 0.0
	if push.length() < 0.5:
		return [0, Vector2.ZERO]
	push = push.normalized()
	var reach := Sim.CORE_R + Sim.DRONE_R + 0.35
	var behind := core - push * reach

	# Unstick: if barely moving for a while, sidestep for a moment.
	if feet.distance_to(b.last) < 0.02:
		b.stuck += 1
	else:
		b.stuck = maxi(0, b.stuck - 2)
	b.last = feet
	if b.stuck > 45:
		b.stuck = 0
		b.wiggle = 25
		b.path = PackedVector3Array()
	if b.wiggle > 0:
		b.wiggle -= 1
		var side := Vector3(-push.z, 0.0, push.x) * (1.0 if b.core % 2 == 0 else -1.0)
		return [0, Vector2(side.x, side.z)]

	var to_core := core - feet
	var along := to_core.dot(push)
	var lateral := (to_core - push * along).length()
	if along > 0.3 and lateral < 0.7 and feet.distance_to(behind) < 1.4:
		# Lined up behind the core: drive through it toward the pocket.
		var aim := (goal - feet)
		aim.y = 0.0
		var dir := (aim.normalized() * 0.6 + to_core.normalized() * 0.4).normalized()
		return [Sim.DRONE_SPRINT, Vector2(dir.x, dir.z)]

	b.repath -= 1
	if b.repath <= 0 or b.path.is_empty():
		b.repath = REPATH_TICKS
		b.path = NavigationServer3D.map_get_path(map, feet, behind, true)
		b.idx = 0
		paths_planned += 1
	var target := behind
	while b.idx < b.path.size():
		var wp: Vector3 = b.path[b.idx]
		if Vector2(wp.x - feet.x, wp.z - feet.z).length() > 0.5:
			target = wp
			break
		b.idx += 1
	var dir := target - feet
	dir.y = 0.0
	if dir.length() < 0.05:
		return [0, Vector2.ZERO]
	dir = dir.normalized()
	# The navmesh doesn't know about the core (it moves), so walk around it instead of
	# shoving it the wrong way while getting behind it.
	var clearance := Sim.CORE_R + Sim.DRONE_R + 0.25
	var t := clampf(to_core.dot(dir), 0.0, feet.distance_to(target))
	if t > 0.0 and (feet + dir * t).distance_to(core) < clearance and along < 0.0:
		var side := Vector3(-dir.z, 0.0, dir.x)
		if side.dot(feet - core) < 0.0:
			side = -side
		dir = (dir * 0.3 + side).normalized()
	var sprint := Sim.DRONE_SPRINT if feet.distance_to(behind) > 6.0 else 0
	return [sprint, Vector2(dir.x, dir.z)]
