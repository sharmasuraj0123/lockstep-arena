## Camera modes: "follow" (behind your roller, looking from your corner toward the middle),
## "overview" (slow orbit of the whole arena) and "wide" (fixed high corner view).
extends Camera3D

const Arena := preload("res://scripts/sim/arena.gd")

const MODES := ["follow", "overview", "wide"]

var host: Node
var mode := "follow"
var _orbit := 0.6
var _look := Vector3.ZERO
var _snap := true


func _ready() -> void:
	fov = 55.0
	far = 400.0


func cycle() -> void:
	mode = MODES[(MODES.find(mode) + 1) % MODES.size()]
	_snap = true


func snap() -> void:
	_snap = true
	_update(1.0)


func _process(delta: float) -> void:
	_update(delta)


func _update(delta: float) -> void:
	var sim = host.sim if host else null
	if sim == null or not sim.is_built():
		global_position = Vector3(0, 30, 30)
		look_at(Vector3.ZERO)
		return
	var slot: int = host.slot
	var m := mode
	if m == "follow" and (slot < 0 or sim.roller_of[slot] < 0):
		m = "overview"
	var pos: Vector3
	var look: Vector3
	match m:
		"follow":
			var i: int = sim.roller_of[slot]
			var p: Vector3 = sim.prev_xf[i].origin if sim.park[i] == 0 else Arena.roller_spawn(slot, 0.6)
			var c := Arena.corner3(slot).normalized()
			# Fixed heading (from your corner toward the middle, so the controls never rotate),
			# framing clamped toward the arena so a player deep in a corner still sees the field.
			look = p - c * 2.5
			look.x = clampf(look.x, -9.0, 9.0)
			look.z = clampf(look.z, -9.0, 9.0)
			look.y = 0.0
			pos = look + c * 10.0 + Vector3.UP * 15.0
		"overview":
			_orbit += delta * 0.08
			pos = Vector3(cos(_orbit) * 27.0, 25.0, sin(_orbit) * 27.0)
			look = Vector3(0, -1.5, 0)
		_:
			pos = Vector3(-19.0, 23.0, 21.0)
			look = Vector3(1.5, -2.5, -1.5)
	var k := 1.0 if _snap else 1.0 - exp(-delta * 4.0)
	_snap = false
	global_position = global_position.lerp(pos, k)
	_look = _look.lerp(look, k)
	look_at(_look)
