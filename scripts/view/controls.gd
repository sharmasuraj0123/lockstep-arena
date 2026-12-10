## Input actions (created in code) and sampling the local player's input as the 3 bytes the
## lockstep sends: buttons, and the move direction in world XZ (camera-relative stick/WASD).
extends RefCounted

const Sim := preload("res://scripts/sim/sim.gd")


static func setup() -> void:
	_action("move_left", [KEY_A, KEY_LEFT], [], [JOY_AXIS_LEFT_X, -1.0])
	_action("move_right", [KEY_D, KEY_RIGHT], [], [JOY_AXIS_LEFT_X, 1.0])
	_action("move_forward", [KEY_W, KEY_UP], [], [JOY_AXIS_LEFT_Y, -1.0])
	_action("move_back", [KEY_S, KEY_DOWN], [], [JOY_AXIS_LEFT_Y, 1.0])
	_action("dash", [KEY_SPACE], [JOY_BUTTON_A])
	_action("brake", [KEY_SHIFT], [JOY_BUTTON_X], [JOY_AXIS_TRIGGER_LEFT, 1.0])
	_action("hop", [KEY_E], [JOY_BUTTON_B])
	_action("toggle_camera", [KEY_C], [JOY_BUTTON_Y])
	_action("toggle_help", [KEY_H], [JOY_BUTTON_BACK])
	_action("fullscreen", [KEY_F11], [])


static func _action(action: String, keys: Array, buttons: Array, axis: Array = []) -> void:
	if InputMap.has_action(action):
		return
	InputMap.add_action(action, 0.2)
	for k in keys:
		var e := InputEventKey.new()
		e.physical_keycode = k
		InputMap.action_add_event(action, e)
	for b in buttons:
		var e := InputEventJoypadButton.new()
		e.button_index = b
		InputMap.action_add_event(action, e)
	if not axis.is_empty():
		var e := InputEventJoypadMotion.new()
		e.axis = axis[0]
		e.axis_value = axis[1]
		InputMap.action_add_event(action, e)


static func sample(cam: Camera3D) -> PackedByteArray:
	var v := Input.get_vector("move_left", "move_right", "move_forward", "move_back")
	var fwd := -cam.global_basis.z
	fwd.y = 0.0
	fwd = fwd.normalized()
	var right := Vector3(-fwd.z, 0.0, fwd.x)
	var w := right * v.x - fwd * v.y
	var buttons := 0
	if Input.is_action_pressed("dash"):
		buttons |= Sim.BTN_DASH
	if Input.is_action_pressed("brake"):
		buttons |= Sim.BTN_BRAKE
	if Input.is_action_pressed("hop"):
		buttons |= Sim.BTN_HOP
	return Sim.pack_input(buttons, Vector2(w.x, w.z))
