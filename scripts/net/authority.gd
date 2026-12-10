## Assembles the authoritative input frame for each tick: one input per player slot plus the
## drones' AI inputs. Used by the dedicated server and by the in-process offline host.
##
## A frame is finalized only when every expected player has sent its input for that tick.
## The server may force it after a timeout; a missing input then repeats that player's last one.
extends RefCounted

const Arena := preload("res://scripts/sim/arena.gd")

const NEUTRAL := [0, 0, 0]
const KEEP_FRAMES := 1800

var frame_size := 13
var inputs: Array = [{}, {}, {}, {}]                  # slot -> {tick: PackedByteArray(3)}
var last: Array = [PackedByteArray(NEUTRAL), PackedByteArray(NEUTRAL), PackedByteArray(NEUTRAL), PackedByteArray(NEUTRAL)]
var required := [false, false, false, false]          # slot has a connected player we wait for
var start_tick := PackedInt32Array([0, 0, 0, 0])      # first tick we wait for that slot's input
var input_ack := PackedInt32Array([-1, -1, -1, -1])  # highest tick covered for that slot
var frames := {}                                       # tick -> PackedByteArray
var latest := -1
var late_fills := PackedInt32Array([0, 0, 0, 0])
var stale_inputs := PackedInt32Array([0, 0, 0, 0])   # arrived after their frame was forced
var _forced: Array = [{}, {}, {}, {}]


func setup(fsize: int) -> void:
	frame_size = fsize
	frames.clear()
	latest = -1
	for s in Arena.SLOTS:
		inputs[s] = {}
		last[s] = PackedByteArray(NEUTRAL)
		input_ack[s] = -1


func submit(slot: int, t: int, inp: PackedByteArray) -> void:
	if t <= latest:
		if _forced[slot].has(t):
			stale_inputs[slot] += 1
			_forced[slot].erase(t)
		return
	inputs[slot][t] = inp
	while inputs[slot].has(input_ack[slot] + 1) or input_ack[slot] + 1 <= latest:
		input_ack[slot] += 1


func ready(t: int) -> bool:
	for s in Arena.SLOTS:
		if required[s] and t >= start_tick[s] and not inputs[s].has(t):
			return false
	return true


func missing(t: int) -> Array:
	var out := []
	for s in Arena.SLOTS:
		if required[s] and t >= start_tick[s] and not inputs[s].has(t):
			out.append(s)
	return out


func finalize(t: int, ai: PackedByteArray, flags: int) -> PackedByteArray:
	var f := PackedByteArray()
	f.resize(frame_size)
	f[0] = flags
	for s in Arena.SLOTS:
		var inp: PackedByteArray
		if inputs[s].has(t):
			inp = inputs[s][t]
		elif required[s] and t >= start_tick[s]:
			inp = last[s]          # forced: repeat the player's last input
			late_fills[s] += 1
			_forced[s][t] = true
			_forced[s].erase(t - 600)
		else:
			inp = PackedByteArray(NEUTRAL)
		last[s] = inp
		for k in 3:
			f[1 + s * 3 + k] = inp[k]
		# Drop anything at or before this tick.
		for old in inputs[s].keys():
			if old <= t:
				inputs[s].erase(old)
		input_ack[s] = maxi(input_ack[s], t)
	for k in ai.size():
		f[1 + 3 * Arena.SLOTS + k] = ai[k]
	frames[t] = f
	latest = t
	frames.erase(t - KEEP_FRAMES)
	return f
