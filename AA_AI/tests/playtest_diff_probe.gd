## [TEST] — Reproduces the F5/editor playtest path exactly: arena.tscn is
## instantiated and added WITHOUT pinning initial_difficulty (ai_main's
## training path pins difficulty_1; the editor path does not — the arena then
## resolves the hub's EnvSetup selection). Waits for the first episode reset,
## then reads back what the NPCs ACTUALLY received.
extends Node

func _ready() -> void:
	var arena: Node = (load("res://scenes/levels/arena.tscn") as PackedScene).instantiate()
	# NO initial_difficulty pin — this IS the F5 path.
	get_tree().root.add_child.call_deferred(arena)
	for i in range(30):
		await get_tree().physics_frame
	var lines: Array[String] = []
	var ac := arena as ArenaController
	lines.append("A. arena initial_difficulty: %s" % (ac.initial_difficulty.display_name if ac.initial_difficulty != null else "NULL"))
	var cur: DifficultyConfig = ac.get_current_difficulty()
	lines.append("B. current difficulty: %s" % (cur.display_name if cur != null else "NULL"))
	var npcs: Node = arena.get_node("Entities/Npcs")
	lines.append("C. npcs spawned: %d" % npcs.get_child_count())
	for i in range(min(2, npcs.get_child_count())):
		var npc: Entity = npcs.get_child(i) as Entity
		var res: NpcResources = npc.get_node_or_null("CombatComponent/Resources") as NpcResources
		var brain: Node = npc.controller
		var combat: Node = npc.get_node_or_null("CombatComponent")
		var atk_dmg: String = "?"
		if combat != null:
			var moves: Dictionary = combat.get("player_moves")
			if moves.has("longsword_1"):
				atk_dmg = str((moves["longsword_1"] as AttackMove).hit_damage)
		lines.append("D%d. %s: HP %.0f/%.0f | cooldown %s | block %s | punch_share %s | shuffle %s | move/rot/atk %s/%s/%s | attack dmg %s" % [
			i, npc.name, res.health if res != null else -1.0, res.max_health if res != null else -1.0,
			str(brain.get("attack_cooldown_max")) if brain != null else "?",
			str(brain.get("reactive_block_chance")) if brain != null else "?",
			str(brain.get("punch_share")) if brain != null else "?",
			str(brain.get("shuffle_chance")) if brain != null else "?",
			str(brain.get("can_move")) if brain != null else "?",
			str(brain.get("can_rotate")) if brain != null else "?",
			str(brain.get("can_attack")) if brain != null else "?",
			atk_dmg])
	# The PLAYER side of the course: the difficulty's player_attack_damage
	# (agent dmg edge) must have landed on the player's stab move, and the
	# punch must carry its 1 chip damage on both sides.
	var player: Node = arena.get_node_or_null("Entities/Player")
	if player != null:
		var pc: Node = player.get_node_or_null("CombatComponent")
		if pc != null:
			var pmoves: Dictionary = pc.get("player_moves")
			var stab = pmoves.get("longsword_1")
			var punch_move = pmoves.get("punch")
			lines.append("P. player stab dmg %s (stamina %s) | punch dmg %s (stamina %s)" % [
				str(stab.hit_damage) if stab != null else "?",
				str(stab.stamina_cost) if stab != null else "?",
				str(punch_move.hit_damage) if punch_move != null else "?",
				str(punch_move.stamina_cost) if punch_move != null else "?"])
	for ln: String in lines:
		print("[PLAYTEST-PROBE] %s" % ln)
	print("[PLAYTEST-PROBE] DONE")
	get_tree().quit()
