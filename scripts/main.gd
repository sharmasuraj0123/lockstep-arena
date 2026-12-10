## Entry point. Picks a mode from the user command-line arguments (after `--`):
##   --server            dedicated lockstep server (run with --headless)
##   --client            networked player (or spectator)
##   --replay <log>      replay a recorded log
##   (default)           offline practice: you + bots + drones, all in-process
## and adds the view, HUD and camera unless running headless. See README.md for all flags.
extends Node

const Sim := preload("res://scripts/sim/sim.gd")
const NetServer := preload("res://scripts/net/server.gd")
const NetClient := preload("res://scripts/net/client.gd")
const Offline := preload("res://scripts/net/offline.gd")
const Replay := preload("res://scripts/net/replay.gd")
const Bot := preload("res://scripts/ai/bot.gd")
const View := preload("res://scripts/view/view.gd")
const Hud := preload("res://scripts/view/hud.gd")
const CameraRig := preload("res://scripts/view/camera_rig.gd")
const Controls := preload("res://scripts/view/controls.gd")

var opts := {}
var mode := "offline"
var host_node: Node
var view: Node3D
var hud: CanvasLayer
var cam: Camera3D
var bot: Bot
var headless := false
var _shot_plan := {}
var _shots_dir := ""


func _ready() -> void:
	opts = parse_args(OS.get_cmdline_user_args())
	headless = DisplayServer.get_name() == "headless"
	Controls.setup()
	if opts.has("turbo"):
		# 8 Jolt steps per frame, each still exactly 1/60 s: ticks 480 x time_scale 8.
		Engine.max_physics_steps_per_frame = 8
		Engine.physics_ticks_per_second = 480
		Engine.time_scale = 8.0
	if opts.has("server"):
		mode = "server"
		host_node = NetServer.new()
	elif opts.has("client"):
		mode = "client"
		host_node = NetClient.new()
	elif opts.has("replay"):
		mode = "replay"
		host_node = Replay.new()
	else:
		host_node = Offline.new()
	host_node.name = mode.capitalize()
	host_node.process_physics_priority = -100
	add_child(host_node)
	if host_node.start(opts) != OK:
		await get_tree().process_frame
		get_tree().quit(1)
		return
	print("[main] mode %s, physics %s @ %d Hz, %s" % [mode, ProjectSettings.get_setting("physics/3d/physics_engine"),
		Engine.physics_ticks_per_second, "headless" if headless else DisplayServer.get_name()])

	if opts.has("bot"):
		bot = Bot.new(0, int(opts.get("bot-seed", hash(str(opts.get("name", "bot"))))))
	if mode == "client" or mode == "offline":
		host_node.input_provider = _sample_input
	if headless or mode == "server":
		return

	var title := "Lockstep Arena"
	if opts.has("name"):
		title += " - " + str(opts.name)
	get_window().title = title
	view = View.new()
	view.host = host_node
	add_child(view)
	cam = CameraRig.new()
	cam.host = host_node
	if opts.has("camera"):
		cam.mode = str(opts.camera)
	add_child(cam)
	cam.make_current()
	hud = Hud.new()
	hud.host = host_node
	hud.bot = opts.has("bot")
	add_child(hud)
	if opts.has("shots"):
		_shots_dir = str(opts.shots)
		if not _shots_dir.is_absolute_path():
			_shots_dir = ProjectSettings.globalize_path("res://").path_join(_shots_dir)
		DirAccess.make_dir_recursive_absolute(_shots_dir)
		var prefix := str(opts.get("shot-prefix", "arena"))
		_shot_plan = {480: [prefix + "_1_follow", "follow"], 900: [prefix + "_2_overview", "overview"],
			1500: [prefix + "_3_follow", "follow"], 2100: [prefix + "_4_wide", "wide"]}


static func parse_args(args: PackedStringArray) -> Dictionary:
	var o := {}
	var i := 0
	while i < args.size():
		var a := args[i]
		if a.begins_with("--"):
			var key := a.substr(2)
			if i + 1 < args.size() and not args[i + 1].begins_with("--"):
				o[key] = args[i + 1]
				i += 1
			else:
				o[key] = true
		i += 1
	return o


func _sample_input() -> PackedByteArray:
	if bot:
		bot.slot = host_node.slot
		return bot.think(host_node.sim)
	if cam == null:
		return Sim.pack_input(0, Vector2.ZERO)
	return Controls.sample(cam)


func _process(_delta: float) -> void:
	if _shot_plan.is_empty() or host_node == null:
		return
	var t: int = host_node.sim.tick
	for at in _shot_plan.keys():
		if t >= at:
			var plan: Array = _shot_plan[at]
			_shot_plan.erase(at)
			_take_shot(plan[0], plan[1])
			break


func _take_shot(file: String, cam_mode: String) -> void:
	var old: String = cam.mode
	cam.mode = cam_mode
	cam.snap()
	for k in 3:
		await RenderingServer.frame_post_draw
	var path := _shots_dir.path_join(file + ".png")
	get_viewport().get_texture().get_image().save_png(path)
	print("[main] saved %s (tick %d)" % [path, host_node.sim.tick])
	cam.mode = old
	cam.snap()


func _unhandled_input(event: InputEvent) -> void:
	if event.is_action_pressed("toggle_camera") and cam:
		cam.cycle()
	elif event.is_action_pressed("toggle_help") and hud:
		hud.toggle_help()
	elif event.is_action_pressed("fullscreen"):
		var w := get_window()
		w.mode = Window.MODE_WINDOWED if w.mode == Window.MODE_FULLSCREEN else Window.MODE_FULLSCREEN
