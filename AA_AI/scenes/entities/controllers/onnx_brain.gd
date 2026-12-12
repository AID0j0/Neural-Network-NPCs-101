## [ONNX] — Drives one entity from a trained BTR policy exported to `.onnx` (Path B of onnx_plan.md).
##
## No C#, no Python, no Sync bridge: the model runs in-process through the godot-onnx-loader
## GDExtension, and the Entity drives this controller every physics frame exactly like the human one.
##
## Two things MUST match training, or a policy that behaved one way in training behaves differently
## here — both are cheap to get wrong and neither shows up as an error:
##
##  1. The observation. 84x84 L8 frames, `framestack` deep, **newest last**. Reset fills all slots
##     with the same frame; on our own death the older frames are zeroed and the newest kept. This
##     reproduces `BTRGodotEnv` (see onnx_plan.md 2.9b) — the Python side built that stack, Godot
##     never did, so this is where the port lives.
##  2. The decision rate. Training held each action for `action_repeat` physics ticks (issue M), so
##     inference runs once per `action_repeat` frames and the cached action is replayed in between.
##     Running inference every frame would decide ~8x faster than the policy was trained to.
class_name OnnxBrain
extends EntityController

@export_file("*.onnx") var model_path: String = "res://models/m42_17M5_peak.onnx"
@export var action_repeat: int = 8    ## must equal the training value (see known_issues.md M)
@export var framestack: int = 4
@export var image_width: int = 84     ## camera sub-viewport must render at this width
@export var image_height: int = 84    ## ...and this height — must match the model's expected input
@export var turn_speed: float = AgentActions.TURN_SPEED
@export var verbose: bool = false     ## print the action id + inference time every decision

## Injected by Entity._ready() because this controller exposes get_obs(). Nothing consumes the
## dictionary — the pixel path reads the SubViewport directly, as RLTrainingController does.
var camera_sensor: RGBCameraSensor3D
## Injected alongside it; used only to reset the stack when this entity dies.
var game_manager: GameManager

var _loader: OnnxLoader
var _model_ok: bool = false
var _buffer: PackedByteArray = PackedByteArray()   ## framestack frames, newest last
var _have_reset: bool = false
var _tick: int = 0
var _action: EntityAction = EntityAction.new()
var _last_id: int = -1
var _runs: int = 0
var _last_ms: float = 0.0
var _death_connected: bool = false
## Name of the model's recurrent-state INPUT, learned from the input descriptors at
## load ("state_ins" on local exports, "state_outs" on cloud exports).
var _state_input_name: String = "state_ins"


func _ready() -> void:
	_loader = OnnxLoader.new()
	_model_ok = _load_any_model()
	if not _model_ok:
		push_error("OnnxBrain: could not load a model from any of %s" % str(_model_candidates()))


## Path B cannot fopen() a model that lives inside the PCK: in an exported build,
## `res://models/x.onnx` fails while the same file beside the executable loads fine. So try, in order:
## the configured path (works from source), a real file beside the executable, and a copy extracted
## into user:// at first run. See onnx_plan.md B7 and section 5.3.
func _model_candidates() -> Array[String]:
	var file_name: String = model_path.get_file()
	return [
		model_path,
		OS.get_executable_path().get_base_dir() + "/" + file_name,
		"user://models/" + file_name,
	]


func _load_any_model() -> bool:
	for p: String in _model_candidates():
		if not _loader.load_model(p):
			continue
		_state_input_name = "state_ins"
		for d: Dictionary in _loader.get_input_descriptors():
			if d.has("name") and d["name"] != "obs":
				_state_input_name = d["name"]
				break
		# The one-time load line is ALWAYS printed (not gated by verbose): the
		# console must name which model is driving the entity — a wrong-file
		# accident is otherwise invisible until you've wasted a session on it.
		print("[ONNX] loaded %s | inputs %s | state input: %s" % [p, _loader.get_input_descriptors(), _state_input_name])
		return true
	return false


## [Entity] Called every physics frame. Decides only every `action_repeat` ticks.
func get_entity_action(_obs: EntityObservation) -> EntityAction:
	_connect_death_signal()
	_tick += 1
	if _tick % maxi(1, action_repeat) != 0:
		return _action          # replay the cached action between decision ticks
	var frame: PackedByteArray = _current_frame()
	if frame.is_empty():
		return _action
	_push_frame(frame)
	_last_id = _infer()
	_action = AgentActions.to_entity_action(_last_id, turn_speed)
	if verbose:
		print("[ONNX] decision %d: id=%d  (%.1f ms, %d runs)" % [_tick, _last_id, _last_ms, _runs])
	return _action


## Only here so Entity injects the camera sensor (it checks `has_method("get_obs")`).
func get_obs() -> Dictionary:
	return {"obs": ""}


## One L8 frame straight off the camera sub-viewport, exactly as RLTrainingController reads it.
func _current_frame() -> PackedByteArray:
	if not camera_sensor or not is_instance_valid(camera_sensor.sub_viewport):
		return PackedByteArray()
	var texture: ViewportTexture = camera_sensor.sub_viewport.get_texture()
	if texture == null:
		return PackedByteArray()
	var img: Image = texture.get_image()
	if img.get_width() != image_width or img.get_height() != image_height:
		push_error("OnnxBrain: camera renders %dx%d, policy expects %dx%d (see onnx_plan.md 2.9)"
				% [img.get_width(), img.get_height(), image_width, image_height])
		return PackedByteArray()
	img.convert(Image.FORMAT_L8)
	return img.get_data()


## Push a frame into the ring buffer: newest LAST, first four pushes on reset = the same frame.
func _push_frame(frame: PackedByteArray) -> void:
	if not _have_reset:
		_buffer = PackedByteArray()
		for i in framestack:
			_buffer.append_array(frame)
		_have_reset = true
		return
	_buffer = _buffer.slice(frame.size())   # drop the oldest
	_buffer.append_array(frame)             # newest last


## Episode end for this entity: zero the older frames, keep the newest (matches BTRGodotEnv).
func _reset_after_death() -> void:
	if _buffer.is_empty():
		_have_reset = false
		return
	var fs: int = image_width * image_height
	for i in framestack - 1:
		for b in fs:
			_buffer[i * fs + b] = 0


func _connect_death_signal() -> void:
	if _death_connected or not game_manager or not is_instance_valid(game_manager):
		return
	if not game_manager.entity_died.is_connected(_on_entity_died):
		game_manager.entity_died.connect(_on_entity_died)
	_death_connected = true


func _on_entity_died(entity: Entity, _killer: Entity) -> void:
	if entity == get_parent():
		_reset_after_death()


## Run the model on the buffered stack and return the argmax action id.
## Bytes are fed as 0..255 floats — the net divides by 255 internally, so do NOT pre-normalise.
func _infer() -> int:
	if not _model_ok or _buffer.is_empty():
		return -1
	var n: int = _buffer.size()
	var obs := PackedFloat32Array()
	obs.resize(n)
	for i in n:
		obs[i] = float(_buffer[i])

	var t0: int = Time.get_ticks_msec()
	if not _loader.set_input("obs", obs, PackedInt64Array([1, n])):
		push_error("OnnxBrain: set_input failed (%s)" % _loader.get_last_error())
		return -1
	# Recurrent state input NAME differs between export paths (local export:
	# "state_ins"; cloud export: "state_outs"). Bind whichever this model has.
	_loader.set_input(_state_input_name, PackedFloat32Array([0.0]), PackedInt64Array([1]))
	if not _loader.run(PackedStringArray(["output", "state_outs"])):
		push_error("OnnxBrain: run failed (%s)" % _loader.get_last_error())
		return -1
	var out: PackedFloat32Array = _loader.get_output("output")
	_last_ms = float(Time.get_ticks_msec() - t0)
	_runs += 1
	if out.is_empty():
		return -1
	var best: int = 0
	for i in out.size():
		if out[i] > out[best]:
			best = i
	return best
