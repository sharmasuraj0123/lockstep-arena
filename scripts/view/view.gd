## Everything you see and hear. Purely a reader of the simulation: it never touches physics.
## Bodies are drawn from the sim's state, interpolated between the state before the last step
## and the live (post-step) state, and held still while the client waits for a frame.
extends Node3D

const Arena := preload("res://scripts/sim/arena.gd")
const Sim := preload("res://scripts/sim/sim.gd")

const DRONE_MODELS := ["res://art/kaykit/Knight.glb", "res://art/kaykit/Barbarian.glb"]
const DRONE_LOOPS := ["Idle", "Running_A", "Walking_A", "Running_B"]

var host: Node
var _built_for := {}
var _arena: Node3D
var _bodies: Array = []        # per sim body: {node, kind, anim, yaw, speed}
var _pocket_labels := {}
var _last_vel: Array = []
var _last_tick := -1
var _sfx := {}
var _players: Array[AudioStreamPlayer3D] = []
var _ui_player: AudioStreamPlayer


func _ready() -> void:
	_environment()
	for n in ["impact", "coin", "jump", "land"]:
		_sfx[n] = load("res://audio/kenney/%s.ogg" % n)
	_sfx["chime"] = load("res://audio/synth/chime.wav")
	_sfx["firework"] = load("res://audio/synth/firework.wav")
	for k in 12:
		var p := AudioStreamPlayer3D.new()
		p.unit_size = 12.0
		p.max_db = 3.0
		add_child(p)
		_players.append(p)
	_ui_player = AudioStreamPlayer.new()
	add_child(_ui_player)


func _environment() -> void:
	var env := Environment.new()
	var sky := Sky.new()
	var mat := ProceduralSkyMaterial.new()
	mat.sky_top_color = Color(0.02, 0.03, 0.08)
	mat.sky_horizon_color = Color(0.12, 0.1, 0.2)
	mat.ground_bottom_color = Color(0.01, 0.01, 0.02)
	mat.ground_horizon_color = Color(0.1, 0.08, 0.16)
	mat.sun_angle_max = 8.0
	sky.sky_material = mat
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.ambient_light_energy = 0.55
	env.tonemap_mode = Environment.TONE_MAPPER_AGX
	env.glow_enabled = true
	env.glow_intensity = 0.9
	env.glow_bloom = 0.05
	env.glow_hdr_threshold = 0.9
	env.ssao_enabled = true
	env.ssao_intensity = 1.2
	env.fog_enabled = true
	env.fog_light_color = Color(0.08, 0.07, 0.14)
	env.fog_density = 0.006
	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)
	var sun := DirectionalLight3D.new()
	sun.rotation = Vector3(deg_to_rad(-52.0), deg_to_rad(35.0), 0.0)
	sun.light_energy = 0.9
	sun.light_color = Color(0.75, 0.82, 1.0)
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 90.0
	add_child(sun)


# ------------------------------------------------------------------ building

func _build(sim: Sim) -> void:
	if _arena:
		_arena.queue_free()
	for b in _bodies:
		b.node.queue_free()
	_bodies.clear()
	_pocket_labels.clear()
	_arena = Node3D.new()
	add_child(_arena)
	var mask := int(sim.cfg.get("slots", 0))

	var floor_mat := ShaderMaterial.new()
	floor_mat.shader = _floor_shader()
	for b in Arena.floor_boxes(mask):
		_box(_arena, b[0], b[1], floor_mat)
	var wall_mat := _mat(Color(0.13, 0.14, 0.19), 0.55, 0.3)
	for b in Arena.wall_boxes():
		_box(_arena, b[0], b[1], wall_mat)
	var trim := _mat(Color(0.5, 0.7, 1.0), 0.3, 0.0, Color(0.35, 0.6, 1.0), 1.6)
	var inner := Arena.HALF + 0.08
	var span := 2.0 * Arena.HALF + 0.3
	for k in 4:   # thin glowing strip along the inner top edge of each wall
		var along_x := k < 2
		var sgn := 1.0 if k % 2 == 0 else -1.0
		var at := Vector3(0, Arena.WALL_H + 0.02, sgn * inner) if along_x else Vector3(sgn * inner, Arena.WALL_H + 0.02, 0)
		_box(_arena, at, Vector3(span, 0.05, 0.16) if along_x else Vector3(0.16, 0.05, span), trim)
	var pillar_mat := _mat(Color(0.32, 0.34, 0.42), 0.38, 0.55)
	for p in Arena.PILLARS:
		var mi := MeshInstance3D.new()
		var cm := CylinderMesh.new()
		cm.top_radius = Arena.PILLAR_R
		cm.bottom_radius = Arena.PILLAR_R
		cm.height = Arena.PILLAR_H
		cm.radial_segments = 32
		mi.mesh = cm
		mi.material_override = pillar_mat
		mi.position = Vector3(p.x, Arena.PILLAR_H * 0.5, p.y)
		_arena.add_child(mi)
		var ring := MeshInstance3D.new()
		var tm := TorusMesh.new()
		tm.inner_radius = Arena.PILLAR_R - 0.02
		tm.outer_radius = Arena.PILLAR_R + 0.07
		ring.mesh = tm
		ring.material_override = trim
		ring.position = Vector3(p.x, Arena.PILLAR_H - 0.25, p.y)
		_arena.add_child(ring)
	var baffle_mat := _mat(Color(0.2, 0.16, 0.08), 0.5, 0.2, Color(1.0, 0.62, 0.15), 0.55)
	for b in Arena.baffles():
		var mi := MeshInstance3D.new()
		var bm := BoxMesh.new()
		bm.size = b[1]
		mi.mesh = bm
		mi.material_override = baffle_mat
		mi.transform = b[0]
		_arena.add_child(mi)
	var spot := MeshInstance3D.new()
	var ring := TorusMesh.new()
	ring.inner_radius = 3.3
	ring.outer_radius = 3.45
	ring.rings = 64
	spot.mesh = ring
	spot.scale = Vector3(1.0, 0.15, 1.0)
	spot.material_override = _mat(Color(0.3, 0.2, 0.1), 0.5, 0.0, Color(1.0, 0.6, 0.2), 1.4)
	spot.position = Vector3(0, 0.0, 0)
	_arena.add_child(spot)

	for s in Arena.SLOTS:
		if Arena.is_active(mask, s):
			_pocket(s)
		else:
			var c := Arena.pocket_center(s)
			_box(_arena, Vector3(c.x, 0.015, c.z), Vector3(Arena.POCKET - 0.4, 0.03, Arena.POCKET - 0.4),
				_mat(Color(0.06, 0.065, 0.08), 0.9, 0.0))

	for i in sim.rids.size():
		_bodies.append(_body_visual(sim, i))
	_last_vel.resize(sim.rids.size())
	_last_vel.fill(Vector3.ZERO)
	_built_for = sim.cfg.duplicate()


func _pocket(s: int) -> void:
	var col: Color = Arena.COLORS[s]
	var c := Arena.pocket_center(s)
	var h := Arena.POCKET * 0.5
	var rim := _mat(col, 0.3, 0.0, col, 2.5)
	var cx := Arena.corner3(s)
	# Glowing rim along the two open edges (the other two are walls).
	_box(_arena, Vector3(c.x - cx.x * h, 0.02, c.z), Vector3(0.14, 0.05, Arena.POCKET), rim)
	_box(_arena, Vector3(c.x, 0.02, c.z - cx.z * h), Vector3(Arena.POCKET, 0.05, 0.14), rim)
	# Pit walls and a light at the bottom.
	var pit := _mat(col.darkened(0.75), 0.8, 0.0, col, 0.25)
	_box(_arena, Vector3(c.x - cx.x * h, -2.5, c.z), Vector3(0.1, 4.0, Arena.POCKET), pit)
	_box(_arena, Vector3(c.x, -2.5, c.z - cx.z * h), Vector3(Arena.POCKET, 4.0, 0.1), pit)
	_box(_arena, Vector3(c.x, -4.5, c.z), Vector3(Arena.POCKET, 0.1, Arena.POCKET), pit)
	var light := OmniLight3D.new()
	light.light_color = col
	light.light_energy = 2.5
	light.omni_range = 6.0
	light.position = c + Vector3(0, -2.0, 0)
	_arena.add_child(light)
	var label := Label3D.new()
	label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	label.font_size = 96
	label.pixel_size = 0.01
	label.outline_size = 18
	label.modulate = col
	label.position = c + Vector3(0, 2.6, 0)
	label.no_depth_test = true
	_arena.add_child(label)
	_pocket_labels[s] = label


func _body_visual(sim: Sim, i: int) -> Dictionary:
	var root := Node3D.new()
	add_child(root)
	var d := {"node": root, "kind": sim.kinds[i], "anim": null, "yaw": 0.0, "label": null}
	match sim.kinds[i]:
		Sim.ROLLER:
			var s: int = sim.owners[i]
			var col: Color = Arena.COLORS[s]
			root.add_child(_sphere(Sim.ROLLER_R, _mat(col, 0.25, 0.35, col, 0.6)))
			var halo := OmniLight3D.new()
			halo.light_color = col
			halo.light_energy = 1.2
			halo.omni_range = 4.0
			root.add_child(halo)
			var band := MeshInstance3D.new()
			var tm := TorusMesh.new()
			tm.inner_radius = Sim.ROLLER_R - 0.03
			tm.outer_radius = Sim.ROLLER_R + 0.03
			band.mesh = tm
			band.material_override = _mat(Color(0.95, 0.95, 1.0), 0.3, 0.0, Color(1, 1, 1), 0.6)
			band.rotation.x = PI * 0.5
			root.add_child(band)
			var band2 := band.duplicate()
			band2.rotation = Vector3(0, 0, PI * 0.5)
			root.add_child(band2)
			var label := Label3D.new()
			label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
			label.font_size = 64
			label.pixel_size = 0.01
			label.outline_size = 14
			label.modulate = col
			label.no_depth_test = true
			add_child(label)
			d.label = label
		Sim.CORE:
			var glow := Color(1.0, 0.55, 0.12)
			root.add_child(_sphere(Sim.CORE_R, _mat(Color(0.9, 0.45, 0.08), 0.3, 0.2, glow, 0.9)))
			var band := MeshInstance3D.new()
			var tm := TorusMesh.new()
			tm.inner_radius = Sim.CORE_R - 0.02
			tm.outer_radius = Sim.CORE_R + 0.06
			band.mesh = tm
			band.material_override = _mat(Color(0.15, 0.12, 0.1), 0.6, 0.6)
			root.add_child(band)
			var light := OmniLight3D.new()
			light.light_color = glow
			light.light_energy = 0.8
			light.omni_range = 3.5
			root.add_child(light)
		Sim.DRONE:
			var path: String = DRONE_MODELS[sim.owners[i] % DRONE_MODELS.size()]
			var scene: PackedScene = load(path) if ResourceLoader.exists(path) else null
			if scene:
				var m: Node3D = scene.instantiate()
				m.scale = Vector3.ONE * 1.1
				m.position = Vector3(0, -Sim.DRONE_H * 0.5, 0)
				m.rotation.y = PI
				root.add_child(m)
				for slot_node in m.find_children("handslot*", "BoneAttachment3D", true, false):
					for c in slot_node.get_children():
						c.visible = false
				var ap: AnimationPlayer = m.find_child("AnimationPlayer", true, false)
				if ap:
					for n in DRONE_LOOPS:
						if ap.has_animation(n):
							ap.get_animation(n).loop_mode = Animation.LOOP_LINEAR
					d.anim = ap
			else:
				var mi := MeshInstance3D.new()
				var cap := CapsuleMesh.new()
				cap.radius = Sim.DRONE_R
				cap.height = Sim.DRONE_H
				mi.mesh = cap
				mi.material_override = _mat(Color(0.6, 0.6, 0.65), 0.4, 0.4)
				root.add_child(mi)
			var ring := MeshInstance3D.new()
			var tm := TorusMesh.new()
			tm.inner_radius = 0.55
			tm.outer_radius = 0.66
			ring.mesh = tm
			ring.material_override = _mat(Color(1, 0.3, 0.25), 0.3, 0.0, Color(1, 0.25, 0.2), 2.0)
			ring.position = Vector3(0, -Sim.DRONE_H * 0.5 + 0.04, 0)
			root.add_child(ring)
	return d


# ------------------------------------------------------------------ per frame

func _process(_delta: float) -> void:
	if host == null:
		return
	var sim: Sim = host.sim
	if not sim.is_built():
		return
	if _built_for != sim.cfg or _bodies.size() != sim.rids.size():
		_build(sim)
	sim.keep_events = true
	var f := Engine.get_physics_interpolation_fraction() if sim.stepped else 1.0
	var names: Array = host.names if "names" in host and host.names is Array and host.names.size() == 4 else sim.cfg.get("names", [])
	for i in _bodies.size():
		var d: Dictionary = _bodies[i]
		var node: Node3D = d.node
		var parked: bool = sim.park[i] > 0
		node.visible = not parked
		var live := sim.xform(i)
		var xf: Transform3D = sim.prev_xf[i].interpolate_with(live, f) if sim.stepped and i < sim.prev_xf.size() else live
		var v := sim.vel(i)
		match d.kind:
			Sim.DRONE:
				var hv := Vector2(v.x, v.z)
				if hv.length() > 0.4:
					d.yaw = lerp_angle(d.yaw, atan2(hv.x, hv.y), 0.2)
				node.transform = Transform3D(Basis(Vector3.UP, d.yaw), xf.origin)
				if d.anim:
					var ap: AnimationPlayer = d.anim
					var clip := "Running_A" if hv.length() > 2.5 else ("Walking_A" if hv.length() > 0.5 else "Idle")
					if ap.current_animation != clip:
						ap.play(clip, 0.2)
					ap.speed_scale = clampf(hv.length() / 4.0, 0.7, 1.5) if clip != "Idle" else 1.0
			_:
				node.transform = xf
		if d.label:
			var s: int = sim.owners[i]
			var lb: Label3D = d.label
			lb.visible = not parked
			lb.position = xf.origin + Vector3.UP * 1.3
			lb.text = names[s] if s < names.size() and names[s] != "" else Arena.NAMES[s]
	for s in _pocket_labels:
		var pips := ""
		for k in int(sim.cfg.get("lives", 5)):
			pips += "●" if k < sim.lives[s] else "○"
		_pocket_labels[s].text = pips
	if sim.tick != _last_tick:
		_last_tick = sim.tick
		_impacts(sim)
	for e in sim.events:
		_on_event(sim, e)
	sim.events.clear()


func _impacts(sim: Sim) -> void:
	for i in _bodies.size():
		var v := sim.vel(i)
		var dv: float = (v - _last_vel[i]).length()
		_last_vel[i] = v
		if sim.park[i] == 0 and dv > 3.5 and dv < 40.0:
			_play("impact", sim.pos(i), linear_to_db(clampf(dv / 12.0, 0.15, 1.0)), randf_range(0.85, 1.15))


func _on_event(sim: Sim, e: Dictionary) -> void:
	match e.type:
		"goal":
			var c := Arena.pocket_center(e.slot)
			_play("coin", c, 0.0, 0.9)
			_ui_player.stream = _sfx["chime"]
			_ui_player.volume_db = -6.0
			_ui_player.play()
			_burst(c + Vector3.UP * 0.5, Arena.COLORS[e.slot])
		"dash":
			var i: int = sim.roller_of[e.slot]
			if i >= 0:
				_play("jump", sim.pos(i), -4.0, 1.3)
		"hop":
			var i: int = sim.roller_of[e.slot]
			if i >= 0:
				_play("jump", sim.pos(i), -2.0, 1.0)
		"over":
			_ui_player.stream = _sfx["firework"]
			_ui_player.volume_db = -4.0
			_ui_player.play()
			if e.winner >= 0:
				_burst(Arena.pocket_center(e.winner) * 0.3 + Vector3.UP * 2.0, Arena.COLORS[e.winner])


func _play(n: String, at: Vector3, db: float, pitch: float) -> void:
	for p in _players:
		if not p.playing:
			p.stream = _sfx[n]
			p.global_position = at
			p.volume_db = db
			p.pitch_scale = pitch
			p.play()
			return


func _burst(at: Vector3, col: Color) -> void:
	var p := GPUParticles3D.new()
	p.one_shot = true
	p.amount = 90
	p.lifetime = 1.4
	p.explosiveness = 0.95
	var m := ParticleProcessMaterial.new()
	m.direction = Vector3.UP
	m.spread = 70.0
	m.initial_velocity_min = 5.0
	m.initial_velocity_max = 11.0
	m.gravity = Vector3(0, -12, 0)
	m.scale_min = 0.6
	m.scale_max = 1.2
	m.color = col
	p.process_material = m
	var qm := QuadMesh.new()
	qm.size = Vector2(0.18, 0.18)
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.billboard_mode = BaseMaterial3D.BILLBOARD_PARTICLES
	mat.vertex_color_use_as_albedo = true
	mat.albedo_color = col * 2.0
	qm.material = mat
	p.draw_pass_1 = qm
	p.position = at
	add_child(p)
	p.emitting = true
	get_tree().create_timer(2.0).timeout.connect(p.queue_free)


# ------------------------------------------------------------------ helpers

func _mat(albedo: Color, rough: float, metal: float, emission := Color.BLACK, energy := 0.0) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = albedo
	m.roughness = rough
	m.metallic = metal
	if energy > 0.0:
		m.emission_enabled = true
		m.emission = emission
		m.emission_energy_multiplier = energy
	return m


func _box(parent: Node3D, center: Vector3, size: Vector3, mat: Material) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var bm := BoxMesh.new()
	bm.size = size
	mi.mesh = bm
	mi.material_override = mat
	mi.position = center
	parent.add_child(mi)
	return mi


func _sphere(r: float, mat: Material) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var sm := SphereMesh.new()
	sm.radius = r
	sm.height = r * 2.0
	sm.radial_segments = 32
	sm.rings = 16
	mi.mesh = sm
	mi.material_override = mat
	return mi


func _floor_shader() -> Shader:
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
varying vec3 wpos;
void vertex() { wpos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz; }
void fragment() {
	vec2 uv = wpos.xz / 2.0;
	vec2 g = abs(fract(uv - 0.5) - 0.5) / fwidth(uv);
	float line = 1.0 - min(min(g.x, g.y), 1.0);
	vec2 uv8 = wpos.xz / 8.0;
	vec2 g8 = abs(fract(uv8 - 0.5) - 0.5) / fwidth(uv8);
	float major = 1.0 - min(min(g8.x, g8.y), 1.0);
	float r = length(wpos.xz) / 22.0;
	vec3 base = mix(vec3(0.075, 0.085, 0.11), vec3(0.04, 0.045, 0.06), clamp(r, 0.0, 1.0));
	ALBEDO = base + vec3(0.05, 0.07, 0.1) * line;
	EMISSION = vec3(0.1, 0.2, 0.45) * (line * 0.35 + major * 0.9);
	ROUGHNESS = 0.35;
	METALLIC = 0.2;
}
"""
	return sh
