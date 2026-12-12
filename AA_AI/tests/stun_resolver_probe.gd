## [TEST] — End-to-end check of the punch-stun wiring.
##
## Run via the editor game view (run_scene / F5 on this scene).
##
## What it proves, through the REAL boot chain (arena -> game_manager ->
## DifficultyConfig):
##   1. A punch on a NON-BLOCKING victim resolves to stagger_duration == 0.0
##      and never staggers the victim.
##   2. The guard crush is live: a punch on a BLOCKING NPC resolves to the
##      course's authored duration (difficulty_1: 10.0 s); an AGENT victim
##      resolves to the fixed 2.5 constant (resolver check).
##
## Reading: "D. open-victim punch: graded stagger=0.0 ... (expect NO
## 'staggered')" = an open victim takes no punch stun, by design. Any nonzero
## open-victim stun is a REGRESSION.
## "E. ... move=staggered duration=10.0" = the crush course is live.
extends Node

const LOG_PATH := "user://stun_resolver_check.txt"

func _ready() -> void:
	var log := FileAccess.open(LOG_PATH, FileAccess.WRITE)
	var arena: Node = (load("res://scenes/levels/arena.tscn") as PackedScene).instantiate()
	arena.set("test_npcs_per_team", [0, 3])
	# Pin L1 exactly like ai_main does in training: set BEFORE the tree
	# entry so the arena's _ready() resolves it, regardless of what the
	# hub's EnvSetup happens to hold right now.
	arena.set("initial_difficulty", load("res://scenes/levels/difficulty_1.tres"))
	get_tree().root.add_child.call_deferred(arena)
	for i in range(4):
		await get_tree().process_frame

	var player: Entity = arena.get_node("Entities/Player") as Entity
	var npcs: Node = arena.get_node("Entities/Npcs")
	var lines: Array[String] = []
	lines.append("A. arena difficulty: %s" % (arena as ArenaController).initial_difficulty.display_name)
	if npcs.get_child_count() == 0:
		lines.append("B. NO MASTERS SPAWNED - probe invalid")
		_finish(log, lines)
		return

	var npc: Entity = npcs.get_child(0) as Entity
	var hb: Hurtbox = (npc.find_children("*", "Hurtbox", true, false) as Array[Hurtbox])[0] if npc.find_children("*", "Hurtbox", true, false).size() > 0 else null
	if hb == null:
		lines.append("B. NPC has no Hurtbox child - probe invalid")
		_finish(log, lines)
		return
	lines.append("B. npc=%s is_npc=%s hurtbox=%s" % [npc.name, npc.is_npc, hb.name])
	var cfg: DifficultyConfig = hb._current_difficulty()
	lines.append("C. resolver cfg: %s | crush(NPC)=%s crush(AGENT)=%s | counter(NPC)=%s" % [
		cfg.display_name if cfg != null else "NULL",
		str(hb._current_crush_stun(true)), str(hb._current_crush_stun(false)),
		str(cfg.npc_counter_stun if cfg != null else "cfg-null")])

	# D. The open-victim punch: grade a real hit on the non-blocking NPC and
	# read back that NO stun happens.
	var move_before: Node = npc.combat.get("current_move")
	var hit: HitData = HitData.new()
	hit.stagger_duration = 5.0  # fallback value _grade_hit must zero
	hit.weapon = player.combat.weapon  # the real pipeline always carries the attacker's weapon
	hb._grade_hit(hit, player)
	npc.react_on_hit(hit)
	for i in range(6):
		await get_tree().physics_frame
	var move_after: Node = npc.combat.get("current_move")
	lines.append("D. open-victim punch: graded stagger=%s | move %s -> %s duration=%s (expect graded 0.0; 'staggered' here is the normal 0.6 s hit-FLINCH, not a stun)" % [
		str(hit.stagger_duration),
		move_before.move_name if move_before != null else "?",
		move_after.move_name if move_after != null else "?",
		str(move_after.duration) if move_after != null else "?"])

	# E. The blocking-victim punch: force the NPC into a stance, then grade
	# the hit - the crush course value (L1: 10.0) must come out.
	npc.combat.switch_move("block")
	for i in range(4):
		await get_tree().physics_frame
	var blocking_move: Node = npc.combat.get("current_move")
	var hit2: HitData = HitData.new()
	hit2.stagger_duration = 5.0  # punch always arrives nonzero; _grade_hit re-grades it to the crush
	hit2.weapon = player.combat.weapon
	hb._grade_hit(hit2, player)
	npc.react_on_hit(hit2)
	for i in range(6):
		await get_tree().physics_frame
	var crushed_move: Node = npc.combat.get("current_move")
	lines.append("E. blocking-victim punch: stance was %s | graded stagger=%s | move=%s duration=%s (expect staggered / 10.0)" % [
		blocking_move.move_name if blocking_move != null else "?",
		str(hit2.stagger_duration),
		crushed_move.move_name if crushed_move != null else "?",
		str(crushed_move.duration) if crushed_move != null else "?"])

	# F. punch-damage grading: the punch's chip damage must stay FLAT — no
	# rear multiplier, never a crit — while a rear STAB keeps the full x6
	# backstab identity. Position the player directly behind the NPC (both
	# facing the same way, honest aim -> t = 1) and read the graded payloads.
	# Grading is synchronous: no physics frames between positioning and the
	# read, so the brains cannot move the fighters mid-case.
	var npc_rig: Node3D = npc.get_node_or_null("CharacterRig") as Node3D
	var player_rig: Node3D = player.get_node_or_null("CharacterRig") as Node3D
	if npc_rig == null or player_rig == null:
		lines.append("F. rigs missing - probe invalid")
		_finish(log, lines)
		return
	npc_rig.look_at(npc.global_position + Vector3(100.0, 0.0, 0.0), Vector3.UP)
	player.global_position = npc.global_position + Vector3(-2.0, 0.0, 0.0)
	player_rig.look_at(player.global_position + Vector3(100.0, 0.0, 0.0), Vector3.UP)
	var fp: HitData = HitData.new()
	fp.damage = 1.0
	fp.is_punch = true
	fp.stagger_duration = 0.0
	fp.weapon = player.combat.weapon
	hb._grade_hit(fp, player)
	var fs: HitData = HitData.new()
	fs.damage = 20.0
	fs.is_punch = false
	fs.stagger_duration = 0.0
	fs.weapon = player.combat.weapon
	hb._grade_hit(fs, player)
	lines.append("F. rear-punch: dmg=%s (expect 1.0) crit=%s (expect False) t=%.2f | rear-stab: dmg=%s (expect 120.0) crit=%s (expect True)" % [
		str(fp.damage), fp.is_crit, fp.alignment, str(fs.damage), fs.is_crit])
	_finish(log, lines)

func _finish(log: FileAccess, lines: Array[String]) -> void:
	for ln: String in lines:
		log.store_line(ln)
		print("[STUN-PROBE] %s" % ln)
	print("[STUN-PROBE] DONE (also written to %s)" % LOG_PATH)
	get_tree().quit()
