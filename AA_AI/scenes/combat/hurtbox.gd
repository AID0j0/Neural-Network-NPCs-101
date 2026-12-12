## Hurtbox — Area3D that detects incoming weapon hits each physics frame.
## Attach to the character's body. Monitors overlapping areas for attacking weapons.
class_name Hurtbox
extends Area3D

## The node whose current_move.react_on_hit() will be called on hit.
## The node that receives the hit — set to the owning Entity for every fighter.
@export var processor: Node

## Weapon groups to ignore (e.g. own team's weapons).
@export var ignored_weapon_groups: Array[String] = []

## Spell groups to ignore.
@export var ignored_spell_groups: Array[String] = []


## Detection is polled every physics tick (not driven by enter/exit signals), so a
## weapon that is briefly in range can't be missed between events.
func _physics_process(_delta: float) -> void:
	if not monitoring:
		return
	if has_overlapping_areas():
		for area: Area3D in get_overlapping_areas():
			on_area_contact(area)
	if has_overlapping_bodies():
		for body: PhysicsBody3D in get_overlapping_bodies():
			on_body_contact(body)


## Apply a hit from an attacking weapon: remember it for this swing (so one swing
## hits once), then hand the damage to the owner's combat component.
func on_area_contact(area: Node3D) -> void:
	if is_eligible_attacking_weapon(area):
		area.hitbox_ignore_list.append(self)
		# Get hit data from the weapon's holder (has damage, move info)
		var wpn: Weapon = area as Weapon
		var hit_data: HitData
		if wpn.holder and wpn.holder.has_method("form_hit_data"):
			hit_data = wpn.holder.form_hit_data(wpn)
		else:
			hit_data = area.get_hit_data()
		# Graded hits: the continuous dot-product metric, computed at delivery
		# where BOTH facings are in scope.
		_grade_hit(hit_data, wpn.holder)
		if processor and processor.has_method("react_on_hit"):
			processor.react_on_hit(hit_data)
		elif processor and processor.has_method("current_move"):
			var current_move: Node = processor.get("current_move")
			if current_move and current_move.has_method("react_on_hit"):
				current_move.react_on_hit(hit_data)


## Graded-hit metrics: damage x (1 + (CRIT_MULT−1)·t) for damage > 0 (backstab =
## death lives here, gameplay-only — the reward side ignores alignment); the
## punch carries minimal flat chip damage (1 HP, never multiplied, never a
## crit) and its stun is graded by the victim's stance (blocking = the crush,
## anyone else = nothing — see the constants below); crit flag when BOTH the
## facing dot AND the aim dot exceed GRADED_CRIT_DOT (deep rear AND actually
## looking at the victim); knockback on the punch. t is the COMPOSITE grade:
## facing-alignment × aim
## (aim = attacker's facing · direction-to-victim, the position-dependent leg).
## The facing-vs-facing dot never touches the 3D hit direction, so weapon
## height cannot tilt the alignment (no Y-skew).
const GRADED_CRIT_MULT: float = 6.0  # full-behind = 120 dmg — always lethal at 100 HP (the backstab identity)
const GRADED_CRIT_DOT: float = 0.5   # facing dot above this = crit (deep rear)
const KNOCKBACK_SPEED: float = 4.0    # m/s — a ~2 m shove; the x4 follow-up re-approach fits inside the frontal stun window
## COURSE design: backstab = death stays as GAMEPLAY — a cool mechanic for the
## player, one the agent may plausibly discover even though the rewards do not
## point at it. Damage is alignment-graded continuously (deep-rear = 120,
## always lethal). The REWARD side ignores all of it (game_manager's dense has
## no alignment term), so nothing in the economy points here — the rear
## one-shot is an emergent player trick, not an objective.
const PUNCH_STUN_SECONDS: float = 5.0
## The punch's stun lengths, graded by the victim's stance AND identity: the
## ONLY family is the guard crush — a punch pays through a held stance and
## nothing else. An NPC victim takes the course's per-level duration
## (npc_guard_crush_stun). The agent/human victim takes 2.5 s flat at EVERY
## level: the anti-turtle bite on the training agent is deliberately decoupled
## from the NPC-side ramp (10 s at L1 tapering to 2.5 s at L15) — the NPC ramp
## buys the training agent reward windows, while its own stun stays constant
## so no early level can stun-lock it. A punch on a non-blocking victim
## (either side) deals its minimal 1 chip damage and NOTHING else — no stun,
## no dense, no once-pay, so spamming the punch has no payoff.
const PUNCH_CRUSH_STUN_AGENT: float = 2.5

func _grade_hit(hit: HitData, attacker: Node) -> void:
	var victim: Node = processor
	if hit == null or attacker == null or victim == null:
		return
	var a_face: Vector3 = _facing_of(attacker)
	var v_face: Vector3 = _facing_of(victim)
	if a_face.length_squared() < 0.001 or v_face.length_squared() < 0.001:
		return
	var facing_dot: float = a_face.dot(v_face)
	# AIM leg: the direction TO the victim — the only position-dependent
	# term in the grade. facing·facing alone is translation-invariant, so any
	# alignment could be satisfied by turning in place while the generous hit
	# area still lands the swing. t_eff = facing-alignment × aim keeps every
	# honest hit at its exact value (honest rear = 1 × 1) and collapses both
	# fake channels (front + turned away, behind + looking away) to frontal pay.
	var to_victim: Vector3 = victim.global_position - attacker.global_position
	to_victim.y = 0.0
	var aim_dot: float = 0.0
	if to_victim.length_squared() > 0.001:
		aim_dot = maxf(0.0, a_face.dot(to_victim.normalized()))
	var t: float = clampf(0.5 * (facing_dot + 1.0), 0.0, 1.0) * aim_dot
	hit.alignment = t
	hit.aim = aim_dot
	hit.facing_dot = facing_dot
	# The rear multiplier is ATTACKER-side — read from the attacker's
	# CombatComponent so the NPC's rear lethality can scale per curriculum level,
	# while the player/agent keeps the full x6 backstab identity.
	# GRADED_CRIT_MULT remains the default for attackers without the property.
	var crit_mult: float = GRADED_CRIT_MULT
	var attacker_combat: Node = attacker.get_node_or_null("CombatComponent")
	if attacker_combat and "attack_crit_mult" in attacker_combat:
		crit_mult = attacker_combat.attack_crit_mult
	# The punch never crits and never takes the rear multiplier: a flat
	# minimal chip on every contact; the stance-graded crush below is its only
	# variable effect.
	hit.is_crit = not hit.is_punch and facing_dot > GRADED_CRIT_DOT and aim_dot > GRADED_CRIT_DOT
	if hit.damage > 0.0 and not hit.is_punch:
		# Backstab = death (gameplay only — the economy never points here).
		hit.damage = hit.damage * (1.0 + (crit_mult - 1.0) * t)
	if hit.stagger_duration > 0.0:
		# The punch's stun length is graded by the victim's stance AND identity:
		# a BLOCKING victim takes the guard crush (the anti-turtle tool); a
		# non-blocking victim takes NOTHING — a punch never crowd-controls an
		# open victim, on either side. NPC victims take the course's per-level
		# crush duration; the AGENT victim takes the fixed normal constant — a
		# boosted NPC stun must never stun-lock the training agent.
		var vm: Node = victim.get("combat") if victim != null else null
		var vmove: Node = vm.get("current_move") if vm != null else null
		var blocking: bool = vmove != null and vmove.move_name in ["block", "block_reaction"]
		var npc_victim: bool = bool(victim.get("is_npc"))
		var crush_stun: float = _current_crush_stun(npc_victim)
		hit.stagger_duration = crush_stun if blocking else 0.0
		# F5 playtest line (same gate family as [HIT]): punches deal their
		# 1 chip damage, so the [HIT] line prints for them too; this line is
		# the stance read. Reading: "CRUSH" = the victim held a stance at
		# contact and takes the course's crush; "OPEN 0.0 s" = a non-blocking
		# victim, no stun by design. A stun with no visible kneel, or any
		# nonzero OPEN duration, is a real bug — report the console line.
		if victim.has_method("is_reward_logging") and victim.call("is_reward_logging"):
			var attacker_name: String = attacker.name if attacker != null else "?"
			print("[PUNCH] %s hit %s (stance at contact: %s) -> %s" % [
				attacker_name, victim.name,
				vmove.move_name if vmove != null else "none",
				"CRUSH %.1f s" % crush_stun if blocking else "OPEN %.1f s" % hit.stagger_duration])
	if hit.knocks_back and victim.has_method("start_knockback"):
		victim.start_knockback(a_face, KNOCKBACK_SPEED)


## The course config in reach of this hurtbox, or null (editor/test scenes
## with no curriculum).
func _current_difficulty() -> DifficultyConfig:
	var victim: Node = processor
	if victim == null or not victim.has_method("_find_game_manager"):
		return null
	var gm: Node = victim.call("_find_game_manager")
	var arena: Node = gm.get_parent() if gm != null else null
	if arena != null and arena.has_method("get_current_difficulty"):
		return arena.call("get_current_difficulty") as DifficultyConfig
	return null


## The guard-crush length for THIS hit: NPC victim = the course's ramp
## (npc_guard_crush_stun); agent/human victim = the flat 2.5 s constant.
func _current_crush_stun(npc_victim: bool) -> float:
	if npc_victim:
		var cfg: DifficultyConfig = _current_difficulty()
		if cfg != null:
			return cfg.npc_guard_crush_stun
	return PUNCH_CRUSH_STUN_AGENT


## A fighter's facing = its CharacterRig's forward (-basis.z), same convention
## as BlockMove. Horizontal by construction — the rig only rotates around Y.
func _facing_of(fighter: Node) -> Vector3:
	var skin: Node3D = fighter.get_node_or_null("CharacterRig") if fighter is Node else null
	if skin:
		return -skin.global_transform.basis.z
	return Vector3.ZERO


## Reserved for future spell projectiles (bodies, not areas).
func on_body_contact(_body: PhysicsBody3D) -> void:
	# Reserved for spell projectiles (future).
	pass


## The single rule for "may this weapon hit me?": it must be mid-attack, not our
## own weapon, not already landed this swing, its owner must be allowed to deal
## damage — and, when the arena has friendly fire off, it must not be a teammate.
func is_eligible_attacking_weapon(area: Node3D) -> bool:
	if not area is Weapon:
		return false
	# Ignore own weapon (self-hit)
	if (area as Weapon).holder == processor:
		return false
	if not is_not_ignored(area):
		return false
	if area.hitbox_ignore_list.has(self):
		return false
	if not area.is_attacking:
		return false
	# Holder must be in a valid attacking state (not staggered/dead)
	var holder: Node = (area as Weapon).holder
	if holder and holder.has_method("can_deal_damage") and not holder.can_deal_damage():
		return false
	# Friendly fire: when the arena turns it off, allies can't damage each other.
	if not _friendly_fire_ok(holder):
		return false
	return true


## Friendly-fire policy lives on the arena (ArenaController.friendly_fire).
## Absent or true (the default) leaves behaviour completely unchanged.
func _friendly_fire_ok(holder: Node) -> bool:
	if holder == null or processor == null:
		return true
	if not (holder is Entity) or not (processor is Entity):
		return true
	var arena: Node = (processor as Entity).arena
	if arena != null and "friendly_fire" in arena and arena.friendly_fire == false:
		return (holder as Entity).team != (processor as Entity).team
	return true


## Group filters — lets a hurtbox ignore whole weapon/spell groups.
func is_not_ignored(area: Node3D) -> bool:
	for group: String in ignored_weapon_groups:
		if area.is_in_group(group):
			return false
	for group: String in ignored_spell_groups:
		if area.is_in_group(group):
			return false
	return true
