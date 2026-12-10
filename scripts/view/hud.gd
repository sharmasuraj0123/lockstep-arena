## Overlay: lives per player, round clock, banner messages, and the netcode numbers
## (tick, ping, input delay, frame backlog, stalls, resyncs).
extends CanvasLayer

const Arena := preload("res://scripts/sim/arena.gd")
const Sim := preload("res://scripts/sim/sim.gd")

var host: Node
var bot := false
var _players: RichTextLabel
var _clock: Label
var _net: Label
var _banner: Label
var _help: Label
var _toast: Label
var _toast_until := 0.0
var _last_toast := ""


func _ready() -> void:
	var root := Control.new()
	root.set_anchors_preset(Control.PRESET_FULL_RECT)
	root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(root)
	_players = RichTextLabel.new()
	_players.bbcode_enabled = true
	_players.fit_content = true
	_players.scroll_active = false
	_players.autowrap_mode = TextServer.AUTOWRAP_OFF
	_players.position = Vector2(18, 14)
	_players.size = Vector2(420, 10)
	_players.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_players.add_theme_font_size_override("normal_font_size", 22)
	_players.add_theme_constant_override("outline_size", 6)
	_players.add_theme_color_override("font_outline_color", Color(0, 0, 0, 0.85))
	root.add_child(_players)
	_clock = _label(root, 30, Vector2.ZERO, HORIZONTAL_ALIGNMENT_CENTER)
	_span(_clock, 0.0, 10.0)
	_net = _label(root, 15, Vector2.ZERO, HORIZONTAL_ALIGNMENT_RIGHT)
	_net.anchor_left = 1.0
	_net.anchor_right = 1.0
	_net.offset_left = -420.0
	_net.offset_right = -18.0
	_net.offset_top = 14.0
	_banner = _label(root, 42, Vector2.ZERO, HORIZONTAL_ALIGNMENT_CENTER)
	_span(_banner, 0.5, -70.0)
	_toast = _label(root, 18, Vector2.ZERO, HORIZONTAL_ALIGNMENT_CENTER)
	_span(_toast, 0.0, 56.0)
	_toast.modulate = Color(1.0, 0.85, 0.4)
	_help = _label(root, 15, Vector2.ZERO, HORIZONTAL_ALIGNMENT_LEFT)
	_help.anchor_top = 1.0
	_help.anchor_bottom = 1.0
	_help.offset_left = 18.0
	_help.offset_top = -62.0
	_help.offset_right = 900.0
	_help.text = "WASD / stick  roll     Space  dash     Shift  brake     E  hop\nC  camera     H  help     F11  fullscreen"
	_help.modulate.a = 0.85


func _label(parent: Control, size: int, at: Vector2, align: HorizontalAlignment) -> Label:
	var l := Label.new()
	var ls := LabelSettings.new()
	ls.font_size = size
	ls.outline_size = maxi(4, size / 4)
	ls.outline_color = Color(0, 0, 0, 0.85)
	l.label_settings = ls
	l.horizontal_alignment = align
	l.position = at
	l.mouse_filter = Control.MOUSE_FILTER_IGNORE
	parent.add_child(l)
	return l


## Full-width label at a vertical anchor (0 = top, 0.5 = middle) plus an offset.
func _span(l: Label, anchor_y: float, y: float) -> void:
	l.anchor_left = 0.0
	l.anchor_right = 1.0
	l.anchor_top = anchor_y
	l.anchor_bottom = anchor_y
	l.offset_left = 0.0
	l.offset_right = 0.0
	l.offset_top = y
	l.offset_bottom = y + 60.0


func toggle_help() -> void:
	_help.visible = not _help.visible


func _process(_delta: float) -> void:
	if host == null:
		return
	var sim: Sim = host.sim
	var st: Dictionary = host.hud_stats()
	var role: String = st.role
	if not sim.is_built():
		_players.text = ""
		_clock.text = ""
		_banner.text = str(st.get("status", "")) if role == "client" else ""
		_net.text = ""
		return
	var names: Array = sim.cfg.get("names", ["", "", "", ""])
	if "names" in host and host.names is Array and host.names.size() == 4:
		names = host.names
	var lines := []
	var me: int = host.slot
	for s in sim.active_slots():
		var nm: String = names[s] if s < names.size() and names[s] != "" else Arena.NAMES[s]
		var pips := ""
		for k in int(sim.cfg.get("lives", 5)):
			pips += "● " if k < sim.lives[s] else "○ "
		lines.append("%s%-10s %s" % ["▶ " if s == me else "   ", nm, pips])
	_players.text = "\n".join(lines)
	var colors := []
	for s in sim.active_slots():
		colors.append(Arena.COLORS[s])
	_players.modulate = Color.WHITE

	var secs := maxi(0, sim.phase_ticks) / 60
	if sim.phase == Sim.PLAY:
		_clock.text = "Round %d   %d:%02d" % [sim.round_no, secs / 60, secs % 60]
		_banner.text = ""
	else:
		_clock.text = "Round %d over" % sim.round_no
		if sim.winner >= 0:
			var wn: String = names[sim.winner] if names[sim.winner] != "" else Arena.NAMES[sim.winner]
			_banner.text = "%s wins the round!" % wn
		else:
			_banner.text = "Round over"
		_banner.modulate = Arena.COLORS[sim.winner] if sim.winner >= 0 else Color.WHITE

	match role:
		"client":
			_net.text = "tick %d   server %d\nping %.1f ms  jitter %.1f\ninput delay %d ticks (%.0f ms)\nbacklog %d   stalls %d\nresyncs %d%s%s" % [
				st.tick, st.server_tick, st.ping, st.jitter, st.delay, st.delay * 1000.0 / 60.0, st.backlog, st.stalls,
				st.resyncs, "\nCATCHING UP 2x" if st.catchup else "", "\n[bot]" if bot else ""]
			if st.toast != _last_toast:
				_last_toast = st.toast
				_toast.text = _last_toast
				_toast_until = Time.get_ticks_msec() + 3000
		"replay":
			_net.text = "REPLAY\ntick %d / %d" % [st.tick, st.last]
		_:
			_net.text = "offline\ntick %d   %d fps" % [st.tick, Engine.get_frames_per_second()]
	_toast.visible = Time.get_ticks_msec() < _toast_until
