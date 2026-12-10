## Binary log of everything a peer simulated: the match config plus every input frame and every
## snapshot it loaded, in tick order. Replaying it reproduces the match exactly, which is what
## the determinism test and the gameplay clip use.
##
##   u32 magic "LSAR", u32 version, u32 header size, header (var_to_bytes)
##   records: u8 type (1 = frame, 2 = snapshot), u32 tick, u32 size, bytes
extends RefCounted

const MAGIC := 0x5241534C
const FRAME := 1
const SNAPSHOT := 2

var header := {}
var frames := {}
var snapshots := {}
var first_tick := 0
var last_tick := -1
var _f: FileAccess


func open_write(path: String, hdr: Dictionary) -> bool:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	_f = FileAccess.open(path, FileAccess.WRITE)
	if _f == null:
		push_error("cannot write %s" % path)
		return false
	header = hdr
	var h := var_to_bytes(hdr)
	_f.store_32(MAGIC)
	_f.store_32(1)
	_f.store_32(h.size())
	_f.store_buffer(h)
	return true


func add_frame(t: int, bytes: PackedByteArray) -> void:
	_record(FRAME, t, bytes)


func add_snapshot(t: int, bytes: PackedByteArray) -> void:
	_record(SNAPSHOT, t, bytes)


func _record(type: int, t: int, bytes: PackedByteArray) -> void:
	if _f == null:
		return
	_f.store_8(type)
	_f.store_32(t)
	_f.store_32(bytes.size())
	_f.store_buffer(bytes)


func close() -> void:
	if _f:
		_f.close()
		_f = null


func open_read(path: String) -> bool:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null or f.get_32() != MAGIC:
		push_error("not a replay log: %s" % path)
		return false
	f.get_32()
	header = bytes_to_var(f.get_buffer(f.get_32()))
	first_tick = -1
	while f.get_position() < f.get_length():
		var type := f.get_8()
		var t := f.get_32()
		var bytes := f.get_buffer(f.get_32())
		if type == FRAME:
			frames[t] = bytes
			last_tick = maxi(last_tick, t)
		else:
			snapshots[t] = bytes
		if first_tick < 0:
			first_tick = t
	return true
