## [GAME + TRAINING] — Entry point. Detects mode and loads the right scene tree.
##
## This is the FIRST script that runs. Four launch cases:
##   Editor (F5), hub HUMAN     → single arena; the player's brain comes from
##                                the ControlHub's MatchSetup (default: the
##                                onnx policy; set HUMAN to play).
##   Editor (F5), hub TRAINING  → the training tree too: set the hub's
##                                TrainingSetup.control_mode to TRAINING and
##                                F5. Attach the Python trainer WITHOUT
##                                --env_path and with one env — it binds the
##                                default port and waits; the F5'd game
##                                connects there. Without a listening trainer,
##                                Sync warns and falls back to human controls.
##   Trainer launch (export)    → multi_arena + RLTrainingController —
##                                recognized by the trainer's always-present
##                                --port=<n> command-line argument
##                                (godot_rl's launcher passes it on every
##                                training spawn).
##   Plain double-click         → the shipped demo: single arena, human mode,
##                                same hub config as an editor F5 — the hub's
##                                control_mode is deliberately NOT consulted
##                                here, or every double-clicked demo would
##                                boot training.
##
## No other script needs to care about this distinction — the tree is built
## differently before any _ready() fires, so everything downstream just works.
extends Node

var game_manager: GameManager

const ARENA_SCENE := "res://scenes/levels/arena.tscn"
const MULTI_ARENA_SCENE := "res://scenes/levels/multi_arena.tscn"
const SHARED_ENV_SCENE := "res://scenes/levels/shared_environment.tscn"


func _ready() -> void:
	randomize()

	var in_editor: bool = OS.has_feature("editor")
	var trainer_launch: bool = false
	for arg: String in OS.get_cmdline_args():
		if arg.begins_with("--port"):
			trainer_launch = true
			break

	if in_editor and _hub_requests_training():
		_setup_training_mode()
	elif in_editor or not trainer_launch:
		_setup_human_mode()
	else:
		_setup_training_mode()


## True when the hub's TrainingSetup asks for a training boot. Only the EDITOR
## boot consults this — exported builds keep using the --port argument, and a
## double-clicked demo stays human even though TRAINING is the script default.
func _hub_requests_training() -> bool:
	var setup: TrainingSetup = TrainingSetup.instance()
	return setup != null and setup.control_mode == TrainingSetup.Mode.TRAINING


## Editor (F5): single arena; the player's brain follows the hub's MatchSetup.
func _setup_human_mode() -> void:
	print("AiMain: human mode (single arena) — editor F5 or exported double-click")

	# Load single arena, swap player to HumanController before tree-enter
	var arena_scene: PackedScene = load(ARENA_SCENE)
	var arena: Node = arena_scene.instantiate()
	arena.name = "Arena"

	# Add lighting (normally provided by multi_arena's SharedEnvironment)
	var shared_env: PackedScene = load(SHARED_ENV_SCENE)

	# Swap the controller BEFORE add_child so Entity._ready() picks it up. WHICH brain
	# drives the student seat is owned by the ControlHub's MatchSetup (single
	# source for the matchup — see scenes/control/). The seat's rig is set
	# separately by ArenaController._enter_tree(), in both editor and training boots.
	var player: Entity = arena.get_node("Entities/Player") as Entity
	var match: MatchSetup = MatchSetup.instance()
	if match == null:
		# A missing hub would otherwise silently leave the TRAINING controller on the
		# student seat (a statue that never moves). The boot console is the config
		# check surface — be loud. Check the ControlHub autoload in Project Settings.
		push_error("AiMain: ControlHub missing — student seat keeps the RL training controller in F5.")
	if player and match:
		player.controller_scene = match.get_student_brain_scene()
		print("[F5] student seat = %s (the fighter the camera follows) | masters = %s | starting level from EnvSetup"
			% [MatchSetup.StudentBrain.keys()[match.student_brain],
				MatchSetup.MasterBrain.keys()[match.master_brain]])

	add_child(arena)
	add_child(shared_env.instantiate())
	game_manager = arena.get_node_or_null("GameManager") as GameManager

	# F5 runs the window in HUMAN mode. Forced AFTER add_child: the arena's
	# RLManager pulls the hub's TrainingSetup (default TRAINING) during its
	# _ready above; Sync reads the mode at _initialize on the next idle frame,
	# so this still lands first — but only as a post-pull override, or it
	# would be silently reverted by the pull itself.
	var rlm: RLManager = arena.get_node_or_null("RLManager") as RLManager
	if rlm:
		rlm.control_mode = Sync.ControlModes.HUMAN

	# Sync will pause for ~1 sec then unpause (no training agents found).
	# Wait for it to finish, then force-unpause just in case.
	await get_tree().create_timer(1.5).timeout
	if get_tree().paused:
		get_tree().set_pause(false)
		print("AiMain: Force-unpaused after Sync")


## Export (training): load multi_arena and let the RL bridge drive every agent.
func _setup_training_mode() -> void:
	print("AiMain: Export detected — running in TRAINING mode (multi-arena)")

	var multi_scene: PackedScene = load(MULTI_ARENA_SCENE)
	var multi: Node = multi_scene.instantiate()
	multi.name = "MultiArena"
	# Training runs ALWAYS boot at level 1: the ControlHub's EnvSetup owns the
	# EDITOR-session difficulty (F5 observation sessions leave it at whatever
	# level was being watched). The Python-side pin
	# (set_curriculum(1) after env.reset()) only takes effect at the FIRST EPISODE END
	# (ArenaController queues the payload), so without this override the scene default
	# runs every arena's FIRST episode at the wrong difficulty - 3 foes instead of 1.
	# Set BEFORE add_child so each arena's _ready() resolves it — training mode,
	# not the scene default, owns the initial difficulty.
	var _l1: Resource = load("res://scenes/levels/difficulty_1.tres")
	if _l1:
		for arena: Node in multi.get_node("Arenas").get_children():
			var ac_script: Script = arena.get_script()
			if ac_script and ac_script.resource_path.ends_with("arena_controller.gd"):
				arena.set("initial_difficulty", _l1)
	# Training-start summary: what each hub field ACTUALLY does in this mode.
	# The [HUB] line names the config values; this line names their meaning —
	# student_brain is ignored here (the RL controller owns that seat) while
	# master_brain is honored, and the curriculum's promotion gates live in
	# the trainer, not in the game.
	var match: MatchSetup = MatchSetup.instance()
	if match:
		print("[TRAINING] student seat = RL controller (MatchSetup.student_brain=%s is IGNORED in training) | masters = %s (MatchSetup.master_brain) | every arena starts at difficulty_1 | promotion gates live in the trainer"
			% [MatchSetup.StudentBrain.keys()[match.student_brain],
				MatchSetup.MasterBrain.keys()[match.master_brain]])
	else:
		push_error("AiMain: ControlHub missing — masters fall back to the scripted brain; the student keeps the RL controller.")
	add_child(multi)

	await get_tree().process_frame

	var arena_0: Node = multi.get_node_or_null("Arenas/Arena_0")
	if arena_0:
		game_manager = arena_0.get_node_or_null("GameManager") as GameManager
