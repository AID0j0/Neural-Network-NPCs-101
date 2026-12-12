## [TEST] — One-shot headless boot probe for the ControlHub wiring.
##
## Run (from the project dir):
##   Godot --headless --path . res://tests/hub_boot_probe.tscn
##
## Unlike the ziva execute_script harness (which runs inside SceneTree._init,
## where Engine.get_main_loop() is null and autoloads are absent), this probe
## boots in a REAL main loop: the ControlHub autoload exists and every
## hub pull in arena_controller / entity / ai_main runs exactly as it will in
## an F5 or training boot.
##
## This probe tests the DEFAULTS (student = EVIL/ONNX/SKELETON_WARRIOR,
## masters = GOOD/SCRIPTED/KNIGHT). The student_faction = GOOD flip is
## verified with a hub-override boot (set student_faction = GOOD in
## control_hub.tscn and boot the main scene — [HUB] and the rigs must follow).
extends Node

func _ready() -> void:
	var log := FileAccess.open("user://hub_boot.txt", FileAccess.WRITE)
	var ms: MatchSetup = MatchSetup.instance()
	log.store_line("A. MatchSetup.instance(): " + str(ms != null)); log.flush()

	var arena_ps: PackedScene = load("res://scenes/levels/arena.tscn")
	var arena: Node = arena_ps.instantiate()
	# Probe exercises the multi-master path too: 3 masters via the
	# editor-only knob (ignored in exported builds) so uniform-vs-ROSTER_POOL
	# is actually distinguishable. F5 reality at L12 is 1 master; the
	# pull mechanics are identical either way.
	var probe_counts: Array[int] = [0, 3]
	arena.set("test_npcs_per_team", probe_counts)
	log.store_line("B. arena instantiated | editor feature: " + str(OS.has_feature("editor"))
		+ " | test_npcs_per_team after set: " + str(arena.get("test_npcs_per_team"))); log.flush()
	# Deferred: root is still setting up its own children during this _ready,
	# so a direct add_child is rejected ("parent busy"). Wait a frame so the
	# boot runs to completion, plus one more for its deferred callbacks.
	get_tree().root.add_child.call_deferred(arena)
	await get_tree().process_frame
	await get_tree().process_frame
	await get_tree().process_frame
	log.store_line("C. arena booted"); log.flush()

	var player: Entity = arena.get_node("Entities/Player") as Entity
	log.store_line("D. student rig (hub pull): " + str(player.character_rig.resource_path)); log.flush()
	log.store_line("E. student controller node: " + str(player.controller)); log.flush()
	var skin: CharacterRig = player.get_node_or_null("CharacterRig") as CharacterRig
	log.store_line("F. student skin instantiated: " + str(skin)); log.flush()

	var npcs: Node = arena.get_node("Entities/Npcs")
	log.store_line("G. master count: " + str(npcs.get_child_count())); log.flush()
	for i in range(mini(npcs.get_child_count(), 8)):
		var npc: Entity = npcs.get_child(i) as Entity
		log.store_line("H. master fighter %d rig: %s" % [i + 1, npc.character_rig.resource_path]); log.flush()

	var ac: ArenaController = arena as ArenaController
	log.store_line("I. difficulty resolved: " + ac.initial_difficulty.display_name); log.flush()

	# Onnx injection test: spawn a bare entity with an onnx brain and read back
	# the model path the hub injected (must equal AgentOnnx.model_path, not the
	# brain .tscn's own default). entity._ready runs the injection; the brain's
	# _ready loads the model and prints its one-time [ONNX] line.
	var probe_agent: Entity = load("res://scenes/entities/entity.tscn").instantiate() as Entity
	probe_agent.controller_scene = load("res://scenes/entities/controllers/onnx_brain.tscn") as PackedScene
	add_child(probe_agent)
	await get_tree().process_frame
	var brain: Node = probe_agent.get_node_or_null("EntityController")
	log.store_line("J. onnx model_path injected: " + str(brain.get("model_path"))
		+ " (hub wants: " + str(AgentOnnx.instance().model_path) + ")"); log.flush()

	log.store_line("PROBE DONE"); log.flush()
	get_tree().quit()
