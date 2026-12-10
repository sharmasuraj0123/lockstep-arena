## Fixed arena layout, shared by the simulation (collision bodies), the view (meshes)
## and the server's navmesh baker. Pure data and geometry helpers: nothing here has state.
extends RefCounted

const HALF := 16.0          # the floor spans -HALF..HALF on X and Z
const POCKET := 4.2         # side of the square hole in each owned corner
const FLOOR_T := 1.0
const WALL_H := 1.4         # above the floor
const WALL_T := 1.0
const SLOTS := 4

## Corner (x, z signs) of each player slot. Slots 0 and 1 are opposite corners,
## so a 2-player match plays across the diagonal.
const CORNER := [Vector2(-1, 1), Vector2(1, -1), Vector2(1, 1), Vector2(-1, -1)]
const COLORS := [Color(1.0, 0.45, 0.18), Color(0.22, 0.72, 1.0), Color(0.55, 0.92, 0.28), Color(0.82, 0.45, 1.0)]
const NAMES := ["Ember", "Tide", "Moss", "Dusk"]

const PILLAR_R := 1.1
const PILLAR_H := 2.6
const PILLARS := [Vector2(7.5, 0.0), Vector2(-7.5, 0.0), Vector2(0.0, 7.5), Vector2(0.0, -7.5)]
## Baffles: short angled walls between the centre and each corner, so a pocket can't be
## hit in a straight line from the middle.
const BAFFLE_SIZE := Vector3(3.6, 0.9, 0.5)
const BAFFLE_DIST := 12.0   # from the centre, along the diagonal

const DRONE_SPAWNS := [Vector2(0.0, 12.0), Vector2(0.0, -12.0), Vector2(12.0, 0.0), Vector2(-12.0, 0.0)]


static func is_active(mask: int, slot: int) -> bool:
	return (mask >> slot) & 1 == 1


static func corner3(slot: int) -> Vector3:
	var c: Vector2 = CORNER[slot]
	return Vector3(c.x, 0.0, c.y)


static func pocket_center(slot: int) -> Vector3:
	return corner3(slot) * (HALF - POCKET * 0.5)


## Slot whose pocket contains this XZ position (with a margin), or -1.
static func pocket_at(p: Vector3, mask: int) -> int:
	var m := POCKET * 0.5 + 0.7
	for s in SLOTS:
		if is_active(mask, s):
			var c := pocket_center(s)
			if absf(p.x - c.x) <= m and absf(p.z - c.z) <= m:
				return s
	return -1


static func roller_spawn(slot: int, radius: float) -> Vector3:
	return corner3(slot) * 5.0 + Vector3.UP * (radius + 0.02)


static func core_spawn(k: int, n: int, radius: float) -> Vector3:
	var a := PI * 0.25 + TAU * float(k) / float(maxi(n, 1))
	var r := 2.2 if n > 1 else 0.0
	return Vector3(cos(a) * r, radius + 0.02, sin(a) * r)


static func drone_spawn(d: int, half_height: float) -> Vector3:
	var p: Vector2 = DRONE_SPAWNS[d % DRONE_SPAWNS.size()] * (1.0 - 0.18 * float(d / DRONE_SPAWNS.size()))
	return Vector3(p.x, half_height + 0.02, p.y)


## Floor slabs as [center, size]; the corners of active slots are left open (the pockets).
static func floor_boxes(mask: int) -> Array:
	var h := HALF
	var p := POCKET
	var y := -FLOOR_T * 0.5
	var out := [
		[Vector3(0, y, 0), Vector3(2.0 * (h - p), FLOOR_T, 2.0 * h)],
		[Vector3(-(h - p * 0.5), y, 0), Vector3(p, FLOOR_T, 2.0 * (h - p))],
		[Vector3(h - p * 0.5, y, 0), Vector3(p, FLOOR_T, 2.0 * (h - p))],
	]
	for s in SLOTS:
		if not is_active(mask, s):
			var c := corner3(s) * (h - p * 0.5)
			out.append([Vector3(c.x, y, c.z), Vector3(p, FLOOR_T, p)])
	return out


## Outer walls as [center, size]. They reach down to the bottom of the floor.
static func wall_boxes() -> Array:
	var full := 2.0 * HALF + 2.0 * WALL_T
	var hgt := WALL_H + FLOOR_T
	var cy := (WALL_H - FLOOR_T) * 0.5
	var off := HALF + WALL_T * 0.5
	return [
		[Vector3(off, cy, 0), Vector3(WALL_T, hgt, full)],
		[Vector3(-off, cy, 0), Vector3(WALL_T, hgt, full)],
		[Vector3(0, cy, off), Vector3(full, hgt, WALL_T)],
		[Vector3(0, cy, -off), Vector3(full, hgt, WALL_T)],
	]


## Baffles as [transform, size], one per corner (all four, whatever the player count).
static func baffles() -> Array:
	var out := []
	for s in SLOTS:
		var d := corner3(s).normalized()
		var x := Vector3(-d.z, 0.0, d.x)
		var basis := Basis(x, Vector3.UP, x.cross(Vector3.UP))
		var center := d * BAFFLE_DIST + Vector3.UP * BAFFLE_SIZE.y * 0.5
		out.append([Transform3D(basis, center), BAFFLE_SIZE])
	return out


# ------------------------------------------------------------------ navmesh source geometry

## Triangles for the navmesh baker: floor tops (walkable) and obstacles as closed 1 m
## prisms (shorter than the agent, so the floor under them is filtered out as too low).
## Every triangle is added in both windings so the result doesn't depend on the baker's
## winding convention.
static func nav_faces(mask: int) -> PackedVector3Array:
	var f := PackedVector3Array()
	for b in floor_boxes(mask):
		var c: Vector3 = b[0]
		var sz: Vector3 = b[1]
		var y := c.y + sz.y * 0.5
		_quad(f, Vector3(c.x - sz.x * 0.5, y, c.z - sz.z * 0.5), Vector3(c.x + sz.x * 0.5, y, c.z - sz.z * 0.5),
			Vector3(c.x + sz.x * 0.5, y, c.z + sz.z * 0.5), Vector3(c.x - sz.x * 0.5, y, c.z + sz.z * 0.5))
	for b in wall_boxes():
		var c: Vector3 = b[0]
		var sz: Vector3 = b[1]
		_box(f, Transform3D(Basis(), Vector3(c.x, 0.5, c.z)), Vector3(sz.x, 1.0, sz.z))
	for p in PILLARS:
		_prism(f, Vector3(p.x, 0.0, p.y), PILLAR_R, 1.0, 16)
	for b in baffles():
		var t: Transform3D = b[0]
		var sz: Vector3 = b[1]
		_box(f, Transform3D(t.basis, Vector3(t.origin.x, 0.5, t.origin.z)), Vector3(sz.x, 1.0, sz.z))
	return f


static func _tri(f: PackedVector3Array, a: Vector3, b: Vector3, c: Vector3) -> void:
	f.append_array([a, b, c, a, c, b])


static func _quad(f: PackedVector3Array, a: Vector3, b: Vector3, c: Vector3, d: Vector3) -> void:
	_tri(f, a, b, c)
	_tri(f, a, c, d)


static func _box(f: PackedVector3Array, t: Transform3D, size: Vector3) -> void:
	var h := size * 0.5
	var v := []
	for i in 8:
		v.append(t * Vector3(h.x * (1 if i & 1 else -1), h.y * (1 if i & 2 else -1), h.z * (1 if i & 4 else -1)))
	for q in [[0, 1, 3, 2], [4, 5, 7, 6], [0, 1, 5, 4], [2, 3, 7, 6], [0, 2, 6, 4], [1, 3, 7, 5]]:
		_quad(f, v[q[0]], v[q[1]], v[q[2]], v[q[3]])


static func _prism(f: PackedVector3Array, base: Vector3, r: float, h: float, seg: int) -> void:
	var top := base + Vector3.UP * h
	for i in seg:
		var a0 := TAU * float(i) / float(seg)
		var a1 := TAU * float(i + 1) / float(seg)
		var p0 := Vector3(cos(a0) * r, 0.0, sin(a0) * r)
		var p1 := Vector3(cos(a1) * r, 0.0, sin(a1) * r)
		_quad(f, base + p0, base + p1, top + p1, top + p0)
		_tri(f, top, top + p0, top + p1)
