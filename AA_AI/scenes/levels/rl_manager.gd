## [TRAINING] — Training-knob puller for RL agents.
##
## The ControlHub's TrainingSetup owns speed_up / action_repeat / control_mode
## (scenes/control/control_hub.tscn — the single editing place); this node pulls
## them at boot and pushes them to the Sync node. It stays the consumer side
## because Sync needs a per-tree push and RLTrainingController reads
## `action_repeat` from here at handshake.
##
## ai_main forces control_mode to HUMAN for editor (F5) sessions AFTER this
## pull — same pattern as the player-brain override. The [RL CONFIG] line
## (arena 0) reports the effective values; it is the export-verification
## ritual, so it stays.
##
## Only active in training mode. In human mode (editor F5), Sync has no agents
## and these values are unused.
class_name RLManager
extends Node

## Effective values, hub-pulled in _ready(). Setters keep the live push to Sync
## (used by ai_main's F5 override and any future tooling).

var speed_up: float = 1.0:
	set(v):
		speed_up = v
		_apply_to_sync()

var action_repeat: int = 8:
	set(v):
		action_repeat = v
		_apply_to_sync()

var control_mode: Sync.ControlModes = Sync.ControlModes.TRAINING:
	set(v):
		control_mode = v
		_apply_to_sync()

func _ready() -> void:
	# Pull the run knobs from the hub — the sole author. A missing hub is loud:
	# silently shipping script defaults is exactly the config accident the boot
	# line exists to catch.
	var setup: TrainingSetup = TrainingSetup.instance()
	if setup:
		speed_up = setup.speed_up
		action_repeat = setup.action_repeat
		# TrainingSetup.Mode values are aliases of Sync.ControlModes — bridge
		# the enum types through int (the ints are identical).
		control_mode = setup.control_mode as int
	else:
		push_error("RLManager: ControlHub missing — training knobs stay at script defaults. Check the ControlHub autoload in Project Settings.")

	# Apply settings to the Sync node (sibling under AiMain root).
	# Sync._ready() awaits get_parent().ready, so it hasn't initialized yet —
	# our values will be read by Sync._initialize().
	_apply_to_sync()
	# Deferred: the entities and their controllers (which own the reward table) are not ready yet
	# when this node's _ready() runs.
	_print_effective_config.call_deferred()
	_report_vram()


## Per-process VRAM, one line per game process, ~1 s after startup (arena 0 only).
##
## The one-second delay lets ArenaController free its idle environment variants
## first (see arena_controller.gd), so this number reflects what the process
## actually needs while stepping. 4 x this line + torch + the desktop should add
## up to the external monitor's VRAM reading — a higher reading means something
## new is resident.
## SceneTreeTimer fires even while Sync has the tree paused for the handshake.
func _report_vram() -> void:
	await get_tree().create_timer(1.0).timeout
	var arena: ArenaController = get_parent() as ArenaController
	if arena == null or arena.arena_index != 0:
		return
	var video: int = RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_VIDEO_MEM_USED)
	var tex: int = RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TEXTURE_MEM_USED)
	var buf: int = RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_BUFFER_MEM_USED)
	print("[VRAM] video=%dMB texture=%dMB buffer=%dMB"
		% [roundi(video / 1048576.0), roundi(tex / 1048576.0), roundi(buf / 1048576.0)])


## Print the effective training config once at startup. `control_mode` is included:
## a wrong-mode export is otherwise completely silent — the game boots, never
## handshakes with the trainer, and looks identical to a host-side hang. The boot
## check must be able to see it (it is also the first thing to glance at in the
## editor after a manual-play session).
## The REWARD TABLE is printed by the Python side (BTR prints "[REWARD DICT]"
## from the handshake data — the table the run actually trains with), not here.
## This block covers the two training knobs only.
## Only arena 0 does this: every arena carries an RLManager and the config is identical.
func _print_effective_config() -> void:
	var arena: ArenaController = get_parent() as ArenaController
	if arena and arena.arena_index != 0:
		return
	var report: Dictionary = {
		"action_repeat": action_repeat,
		"speed_up": speed_up,
		"control_mode": Sync.ControlModes.keys()[control_mode],
	}
	print("[RL CONFIG] " + JSON.stringify(report, "  ", false))


## The first RLTrainingController under `node`. Currently uncalled (the
## reward table is printed by the Python side) — kept as a generic controller lookup
## for future per-arena diagnostics.
func _find_rl_controller(node: Node) -> Node:
	if node == null:
		return null
	for child: Node in node.get_children():
		if child is RLTrainingController:
			return child
		var found: Node = _find_rl_controller(child)
		if found:
			return found
	return null


## Push this arena's speed_up / action_repeat / control_mode onto the Sync bridge.
func _apply_to_sync() -> void:
	if not is_inside_tree():
		return
	var sync: Sync = _find_sync()
	if not sync:
		return
	sync.speed_up = speed_up
	sync.action_repeat = action_repeat
	sync.control_mode = control_mode


## Find the Sync bridge node (parented under AiMain).
func _find_sync() -> Sync:
	# RL_manager is under Level, which is under AiMain (alongside Sync)
	var root: Node = get_tree().root
	var aimain: Node = root.get_node_or_null("AiMain")
	if aimain:
		return aimain.get_node_or_null("Sync") as Sync
	return null
