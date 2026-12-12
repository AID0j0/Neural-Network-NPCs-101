## CombatComponent — hosts weapon, hurtbox, resources, and move state on an Entity.
## Bridges the reference project's combat patterns with our Entity+Controller architecture.
class_name CombatComponent
extends Node3D

## -- Resources --
@export var max_health: float = 100.0  # 5 hits at 20 dmg — matches the NPC pool
@export var max_stamina: float = 120.0  # jump price is 25% of max, so a jump costs 30
@export var stamina_regen_rate: float = 8.0  # shared by player and NPC (NpcResources matches this)

var health: float = 100.0
var stamina: float = 120.0  # keep in sync with max_stamina (init + reset paths)
var is_alive: bool = true

## -- Weapon --
@export var weapon_scene: PackedScene
var weapon: Weapon

## -- Hurtbox --
var hurtbox: Hurtbox

## -- Move state (shared by every fighter) --
## The active move set and which move is running. Built by _setup_moves().
var player_moves: Dictionary = {}
var current_move: Move

## -- NPC state --
var is_npc: bool = false

## NPC target (the fighter this NPC hunts). Set via assign_target().
var _assigned_target: Entity

## -- Entity reference --
var entity: Entity

## -- Signals --
signal health_changed(current: float, max_val: float)
signal stamina_changed(current: float, max_val: float)
signal died()


func _ready() -> void:
	entity = get_parent() as Entity
	health = max_health
	stamina = max_stamina

	# Weapon equip is deferred — entity may replace the character rig after this _ready().
	# Call setup_combat() from entity._ready() after the rig is finalized.
	
	# Auto-set up as an NPC if the entity is one
	if entity and entity.is_npc:
		_setup_npc()


## Called by entity._ready() after character rig is finalized.
func setup_combat() -> void:
	# Equip weapon (now that the rig is in place)
	if weapon_scene:
		_equip_weapon()
	
	# Every fighter uses the ONE shared move system.
	_setup_moves()
	if not is_npc:
		_create_hurtbox()  # NPCs get theirs in _setup_npc()


## Builds the move set every fighter shares (idle, attacks, block, stagger, death).
## Called once from setup_combat() — the ONE place combat moves are defined.
func _setup_moves() -> void:
	# Create moves container with idle, longsword_1, block, block_reaction, staggered, death
	var container: Node = Node.new()
	container.name = "MovesContainer"
	add_child(container)

	var moves_dict: Dictionary = {}
	var anim: AnimationPlayer = entity.get_node_or_null("AnimationPlayer") as AnimationPlayer

	var idle: Move = Move.new()
	idle.move_name = "idle"
	idle.priority = 1
	idle.animation = "Idle_A"
	idle.duration = 999.0
	idle.entity = entity
	idle.weapon = weapon
	idle.resources = self
	idle.animator = anim
	container.add_child(idle)
	moves_dict["idle"] = idle

	var attack: AttackMove = AttackMove.new()
	attack.move_name = "longsword_1"
	attack.priority = 3
	attack.animation = "Melee_1H_Attack_Stab"
	attack.duration = 1.6
	attack.hurt_window_start = 0.32  # perfect for Melee_1H_Attack_Stab
	attack.hurt_window_end = 0.60    # perfect for Melee_1H_Attack_Stab
	attack.stamina_cost = 25.0
	# ^ high enough that sustained stab-spam still self-exhausts (25 per 1.6 s
	# swing = 15.6/s vs 8/s regen), low enough that a full-stamina kill chain
	# doesn't force a mid-fight slump. The NPC pays this too (see the is_npc
	# exemption below) — sustained pressure creates slump windows.
	attack.hit_damage = 20.0
	attack.attack_radius = 2.5
	# Hit-trading rule: a landed hit CANCELS the victim's in-flight attack — first
	# stab wins the exchange, symmetric for player, agent and NPC.
	attack.is_interruptible = true
	attack.is_perfect_blockable = false
	attack.entity = entity
	attack.weapon = weapon
	attack.resources = self
	attack.animator = anim
	container.add_child(attack)
	moves_dict["longsword_1"] = attack

	# KICK — ignored for now: short range, suboptimal. Kept because this
	# one-shot + locks_movement pattern is reusable for future melee moves.
	var kick: Move = Move.new()
	kick.move_name = "kick"
	kick.priority = 3
	kick.animation = "Melee_Unarmed_Attack_Kick"
	kick.duration = 1.2
	kick.stamina_cost = 10.0
	kick.is_interruptible = true  # same hit-trading rule as the stab
	kick.locks_movement = true
	kick.entity = entity
	kick.weapon = weapon
	kick.resources = self
	kick.animator = anim
	container.add_child(kick)
	moves_dict["kick"] = kick

	# PUNCH — unarmed stun attack (F key). Long reach, weapon still held.
	# The sword angle during the punch lets the weapon collision shape register
	# the hit like the stab — same AttackMove setup, just a different window.
	# Deals minimal chip damage — its real effect is to stun (force-stagger) the target.
	var punch: AttackMove = AttackMove.new()
	punch.move_name = "punch"
	punch.priority = 3
	punch.animation = "Melee_Unarmed_Attack_Punch_A"
	punch.duration = 1.2
	punch.hurt_window_start = 0.38  # playtest-tuned
	punch.hurt_window_end = 0.73
	punch.stamina_cost = 40.0      # one punch = a third of the bar. The exhaustion
	# self-stun (pressing without the stamina) is the real teacher — being
	# stunned costs fights instead of nothing.
	# ^ balanced between two failure modes: cheap enough to TRY (the combo must
	#   be discoverable by exploration) but machine-gunning is impossible (40 per
	#   1.2 s swing = 33/s vs 8/s regen), so the stun cannot be farmed.
	punch.hit_damage = 1.0       # minimal chip damage (~5% of the 20-dmg stab) — the punch stays a stance-tool, never income: Entity routes it past the dense reward (HitData.is_punch), Hurtbox grades it flat (no rear multiplier, no crit), and the victim-side price is the flat punch_taken, not the hit-taken ledger
	punch.stagger_duration = 5.0  # the guard-crush stun. This authored value is the FALLBACK; Hurtbox's grading decides the real length per hit (blocking victim = the crush, anyone else = no stun).
	# The stun is CONDITIONAL: blocking victim = the crush stun,
	# anyone else = the ordinary 0.6 s hit-flinch + the shove — see Hurtbox.
	punch.knocks_back = true      # pushes the victim away (anti-crowd tool)
	punch.attack_radius = 2.5
	punch.is_interruptible = true  # same hit-trading rule as the stab
	punch.is_perfect_blockable = false
	punch.locks_movement = true
	punch.entity = entity
	punch.weapon = weapon
	punch.resources = self
	punch.animator = anim
	container.add_child(punch)
	moves_dict["punch"] = punch

	var block: BlockMove = BlockMove.new()
	block.move_name = "block"
	block.priority = 4
	block.animation = "Melee_Block"
	block.duration = 999.0
	# Entry price. Two jobs, in tension, current compromise = 10:
	# (a) Anti-fishing: a fresh block always has elapsed≈0, so an entry cost is
	#     what stops spam-toggling from turning every block into a perfect block — the
	#     lower the cost, the cheaper perfect-block-fishing by toggle-spam becomes.
	# (b) Learnability: every MISTIMED hold pays this price for nothing, so the
	#     cost is also the sampling penalty the block pays in the exploration
	#     race against spacing — a low entry price keeps random blocking from
	#     being strictly worse than random retreating. If perfect-block-fishing ever shows up in
	#     telemetry (perfect block rate far above incoming-fire rate), raise it back.
	# An entry the entity cannot afford hits switch_move's exhaustion choke
	# point instead. Symmetric: the NPC pays from NpcResources too (see the
	# _setup_moves exemption).
	block.stamina_cost = 10.0
	block.block_coefficient = 1.0  # blocked damage is paid 1:1 from stamina
	block.block_sector = deg_to_rad(30)  # 30° half-angle = 60° full front arc
	block.entity = entity
	block.weapon = weapon
	block.resources = self
	block.animator = anim
	container.add_child(block)
	moves_dict["block"] = block

	var block_reaction: Move = Move.new()
	block_reaction.move_name = "block_reaction"
	block_reaction.priority = 3
	block_reaction.animation = "Melee_Block_Hit"
	block_reaction.duration = 0.5
	block_reaction.is_vulnerable = false
	block_reaction.is_interruptible = false
	block_reaction.entity = entity
	block_reaction.weapon = weapon
	block_reaction.resources = self
	block_reaction.animator = anim
	container.add_child(block_reaction)
	moves_dict["block_reaction"] = block_reaction

	var staggered: StaggeredMove = StaggeredMove.new()
	staggered.move_name = "staggered"
	staggered.priority = 5
	staggered.animation = "Hit_B"
	staggered.duration = 0.6
	staggered.is_vulnerable = true
	staggered.is_interruptible = false
	# Rooted while staggered — a stagger that lets you keep walking isn't a stun.
	staggered.locks_movement = true
	staggered.entity = entity
	staggered.weapon = weapon
	staggered.resources = self
	staggered.animator = anim
	container.add_child(staggered)
	moves_dict["staggered"] = staggered

	# EXHAUSTED — self-stun from running out of stamina. Deliberately distinct
	# from "staggered" (the hit reaction): it goes straight to the held stun pose
	# instead of flinching, and lasts longer, so it reads as "I'm spent" rather
	# than "I was hit".
	var exhausted: Move = Move.new()
	exhausted.move_name = "exhausted"
	exhausted.priority = 5
	exhausted.animation = "Skeletons_Idle"  # semantic token: play_animation routes it to the held stun animation (the dazed sway)
	exhausted.duration = 1.0  # short slump, symmetric agent + NPC (see the is_npc exemption below). The stun animation is released when the move exits, so it ends exactly with the stun.
	exhausted.is_vulnerable = true
	exhausted.is_interruptible = false
	exhausted.locks_movement = true
	exhausted.entity = entity
	exhausted.weapon = weapon
	exhausted.resources = self
	exhausted.animator = anim
	container.add_child(exhausted)
	moves_dict["exhausted"] = exhausted

	var death_move: Move = Move.new()
	death_move.move_name = "death"
	death_move.priority = 10
	death_move.animation = "Death_A"
	death_move.duration = 2.0
	death_move.is_vulnerable = false
	death_move.is_interruptible = false
	death_move.entity = entity
	death_move.weapon = weapon
	death_move.resources = self
	death_move.animator = anim
	container.add_child(death_move)
	moves_dict["death"] = death_move

	# NPCs keep their health in an NpcResources child; route the moves'
	# damage/death through it so the existing NPC death path is preserved.
	if is_npc:
		var res_node: Node = get_node_or_null("Resources")
		for m: Move in moves_dict.values():
			if res_node:
				m.resources = res_node
			# Most NPC moves are cost-free (its AI would not budget stamina anyway),
			# but TWO costs stay by design:
			# - BLOCK entry price: the perfect block anti-fishing rule must be symmetric
			#   (a fresh block is always in the perfect block window).
			# - STAB cost (25): the NPC drains 25 per 1.6 s swing = 15.6/s vs 8/s
			#   regen and SELF-EXHAUSTS under sustained pressure — ~4 swings from a
			#   full 120 pool, then a slump. The pool restore on exhaustion exit (see
			#   switch_move) keeps the cycle from perma-looping. These slump windows
			#   are a designed, exploitable part of the fight.
			if m.move_name not in ["block", "longsword_1"]:
				m.stamina_cost = 0.0
		# Hit-trading: a landed hit cancels the victim's in-flight attack on BOTH
		# sides (parity — see the attack/kick/punch move setups). The punch
		# additionally carries a real stun (1-5 s); blocking flinches the attacker.

	container.set("moves", moves_dict)
	player_moves = moves_dict
	current_move = idle


## NPC setup: flag as an NPC and give it its own resources + hurtbox. Runs from
## _ready() when the entity is spawned as an NPC (is_npc).
func _setup_npc() -> void:
	is_npc = true

	# Create Resources (health/stamina tracking)
	var res: NpcResources = NpcResources.new()
	res.name = "Resources"
	res.character = entity
	res.health = 100.0  # 5 hits at 20 dmg — matches the player's pool
	res.max_health = 100.0
	res.stamina = max_stamina
	res.max_stamina = max_stamina
	add_child(res)

	# Create hurtbox
	_create_hurtbox()


## Attach the body hurtbox — the Area3D that incoming weapons must overlap to hit
## this fighter. One shared class for every fighter.
func _create_hurtbox() -> void:
	# One hurtbox class shared by every fighter.
	var hb: Hurtbox = Hurtbox.new()
	hb.name = "Hurtbox"
	hb.processor = entity
	add_child(hb)
	hurtbox = hb
	
	# Collision: weapon layer=4, hurtbox layer=8
	# Hurtbox mask=4 (detects weapons), weapon mask=8 (detects hurtboxes)
	hb.collision_layer = 8
	hb.collision_mask = 4

	# Position hurtbox to cover the character's body (offset up from feet)
	hb.position = Vector3(0, 1.0, 0)

	var col_shape: CollisionShape3D = CollisionShape3D.new()
	col_shape.name = "CollisionShape3D"
	var capsule: CapsuleShape3D = CapsuleShape3D.new()
	capsule.height = 2.0
	capsule.radius = 0.5
	col_shape.shape = capsule
	hb.add_child(col_shape)


func _process(delta: float) -> void:
	# Stamina regeneration — BOTH sides. The player's pool lives in this component;
	# the NPC's in its NpcResources child. Regeneration matters because jumps COST
	# 50% of max stamina for everyone: without it, an NPC's two unstuck hops would
	# leave it permanently unable to hop again — every future stuck-event would
	# instead pay the exhausted stun.
	if not is_alive:
		return
	if is_npc:
		var res: Node = get_node_or_null("Resources")
		if res and res.has_method("update"):
			res.update(delta)
	elif stamina < max_stamina:
		stamina = minf(max_stamina, stamina + stamina_regen_rate * delta)
		stamina_changed.emit(stamina, max_stamina)


## Spawn the weapon and parent it to the rig's hand bone, so the swing follows the
## animation and the hitbox is where the sword actually is.
func _equip_weapon() -> void:
	var wpn: Node = weapon_scene.instantiate()
	wpn.name = "Weapon"
	
	# Attach to character's right hand so the sword follows animations
	var hand_slot: Node3D = _find_hand_slot()
	if hand_slot:
		hand_slot.add_child(wpn)
		wpn.position = Vector3.ZERO
		wpn.rotation = Vector3.ZERO
	else:
		add_child(wpn)
	
	weapon = wpn as Weapon
	if weapon:
		weapon.holder = entity


## Find the rig's right-hand bone attachment, so the weapon can be parented to it.
func _find_hand_slot() -> Node3D:
	# Search for the right hand weapon slot in the character rig
	if not entity:
		return null
	var rig: Node = entity.get_node_or_null("CharacterRig")
	if not rig:
		return null
	# Try common hand slot paths
	for path in ["RightHand_Slot", "RightHandSlot", "handslot.r"]:
		var slot: Node3D = rig.get_node_or_null(path) as Node3D
		if slot:
			return slot
	# Search recursively for a node with "hand" in the name
	for child in rig.find_children("*", "Node3D", true, false):
		if "hand" in child.name.to_lower() and "slot" in child.name.to_lower():
			return child as Node3D
	return null


## -- Move management (player) --




## Enter a move by name — the single choke point for ALL move changes. Applies the
## exhaustion rule (a move you cannot afford never starts; you get "exhausted"
## instead), then exits the old move and enters the new one.
# --- Attack/miss statistics: lifetime counters per process, reported to Python
# per Sync exchange (RLTrainingController.get_info -> combat_stats) for the CSV;
# the trainer derives per-row deltas. Pure bookkeeping — cannot affect gameplay,
# and physics is single-threaded so the statics are race-free.
static var _stats_attacks: Dictionary = {"npc": 0, "agent": 0}
static var _stats_misses: Dictionary = {"npc": 0, "agent": 0}
static var _stats_miss_dist_sum: Dictionary = {"npc": 0.0, "agent": 0.0}


## Lifetime-counter snapshot for the trainer's combat-stats CSV columns. Every
## controller in this process reports the SAME dict (process-level statics); the
## trainer sums the streams and writes per-row deltas.
static func stats_snapshot() -> Dictionary:
	return {
		"npc_attacks": _stats_attacks["npc"],
		"npc_misses": _stats_misses["npc"],
		"npc_miss_dist_sum": _stats_miss_dist_sum["npc"],
		"agent_attacks": _stats_attacks["agent"],
		"agent_misses": _stats_misses["agent"],
		"agent_miss_dist_sum": _stats_miss_dist_sum["agent"],
	}


func switch_move(move_name: String) -> void:
	if player_moves.is_empty():
		return
	if not player_moves.has(move_name):
		return
	# Attack/miss stats: read the outgoing swing's state BEFORE _on_exit_state()
	# clears the weapon's hit list — an empty list at exit means the swing never
	# registered on anyone (a blocked swing IS in the list: not a miss).
	if current_move is AttackMove and current_move.weapon \
			and current_move.weapon.hitbox_ignore_list.is_empty():
		_combat_stats_register_miss(current_move)
		# A swing with no hit (missed or cancelled by a trade) routes notify_whiff —
		# the reward path is agent-only (NPC whiffs count in stats, not rewards).
		if entity and entity.has_method("notify_whiff"):
			entity.notify_whiff()
	if move_name in ["longsword_1", "punch"]:
		_combat_stats_register_launch()

	# Exhaustion rule: a move the entity cannot pay for never starts — the entity
	# is staggered instead. Doing it here (the single choke point for entering a
	# move) covers every costed move and any future one. Cost-free moves
	# (idle / staggered / block_reaction / death) are never affected, so
	# forced transitions keep working. For NPCs the affordability check reads
	# their REAL pool (NpcResources) — this component's own `stamina` var is a
	# phantom on the NPC side (nothing pays into it), so the un-routed check
	# would always pass.
	var pool_stamina: float = stamina
	if is_npc:
		var res_node: Node = get_node_or_null("Resources")
		if res_node and ("stamina" in res_node):
			pool_stamina = res_node.stamina
	if player_moves[move_name].stamina_cost > pool_stamina and player_moves.has("exhausted"):
		move_name = "exhausted"
		# Count self-inflicted exhaustion (controllers only, never a reward) —
		# makes stamina-mismanagement loops visible in the telemetry.
		if entity and entity.has_method("notify_exhausted"):
			entity.notify_exhausted()
	if current_move:
		# Leaving the exhaustion stun: release the held stun animation. It
		# loops on the ExtraOneShot overlay (the dazed sway), so without this
		# release it would keep playing forever — far past the 1 s stun.
		if current_move.move_name == "exhausted":
			_set_stun_pose(false)
			# ...and RESTORE the stamina pool to 50% (agent AND NPC — symmetric).
			# Without the restore, a costed-stab NPC would perma-loop: 2 s of
			# regen = +16 < 25 -> the next stab attempt instantly re-exhausts ->
			# stunned forever. With it the cycle is ~2 stabs (60 -> 35 -> 10)
			# then a 2 s slump, repeat — exploitable windows every ~5 s of
			# sustained pressure. For the agent it merely softens self-inflicted
			# spam exhaustion.
			if is_npc:
				var res_pool: Node = get_node_or_null("Resources")
				if res_pool and "stamina" in res_pool and "max_stamina" in res_pool:
					res_pool.stamina = res_pool.max_stamina * 0.5
			else:
				stamina = max_stamina * 0.5
		current_move._on_exit_state()
	current_move = player_moves[move_name]
	current_move._on_enter_state()


## Advance the active move by one physics step. Ticked once per physics frame from
## Entity. The clock is advanced here (not inside Move.update) so subclasses that
## forget to call super() can't silently freeze it.

func _combat_stats_register_launch() -> void:
	_stats_attacks["npc" if entity.is_npc else "agent"] += 1


func _combat_stats_register_miss(_exiting: AttackMove) -> void:
	var k: String = "npc" if entity.is_npc else "agent"
	_stats_misses[k] += 1
	# Nearest living opponent at the moment the swing ended - proxy for
	# "launched from too far away" (hypothesis #4).
	var nearest: float = INF
	for other: Node in entity.get_tree().get_nodes_in_group("entities"):
		if other is Entity and other != entity and other.team != entity.team \
				and other.is_alive:
			nearest = minf(nearest, entity.global_position.distance_to(other.global_position))
	if is_finite(nearest):
		_stats_miss_dist_sum[k] += nearest



func update_move(delta: float) -> void:
	if not current_move:
		return
	# Advance the move clock here (outside Move.update) so it ticks even though
	# AttackMove.update() overrides the base without calling super().
	current_move.advance(delta)
	current_move.update(delta)


## Held stun animation (the dazed sway) on/off — used by the "exhausted" move.
func _set_stun_pose(active: bool) -> void:
	var skin: Node = entity.get_node_or_null("CharacterRig") if entity else null
	if skin and skin.has_method("stun_idle"):
		skin.stun_idle(active)




## -- NPC target (set by ArenaController / Entity) --

## Remember the fighter this NPC hunts. Assigned by ArenaController at spawn;
## hardcoded_brain prefers the nearest non-teammate but falls back to this.
func assign_target(player_entity: Entity) -> void:
	_assigned_target = player_entity


## The target assigned via assign_target() (may be null).
func get_target() -> Entity:
	return _assigned_target


## -- Hit detection / damage (unified for all fighters) --

## An incoming weapon hit. Delegated to the fighter's active move, so damage and
## stagger are defined per move (see Move.react_on_hit) rather than here.
func react_on_hit(hit: HitData) -> void:
	if not is_alive:
		return
	# Disable the weapon so it can't trade damage in the same frame.
	if weapon:
		weapon.is_attacking = false
	if current_move:
		current_move.react_on_hit(hit)


## Damage payload for a weapon hit — built by the attacker's active move, so the
## numbers live with the move (stabs do damage, punches only stun).
func form_hit_data(wpn: Weapon) -> HitData:
	if current_move:
		return current_move.form_hit_data(wpn)
	return HitData.blank()


## The ATTACKER-side graded-crit multiplier for this fighter's sword hits (rear
## damage = hit_damage x mult at full-behind alignment). Hurtbox reads this when
## grading incoming hits FROM this fighter. The player/agent never has it changed
## (stays 6.0 — the backstab identity); the arena sets it per NPC from
## DifficultyConfig.npc_rear_multiplier.
@export var attack_crit_mult: float = 6.0


## Apply a curriculum loadout to an NPC (ArenaController._apply_difficulty step 2b):
## frontal sword damage + rear multiplier. The punch's minimal chip damage is
## authored in _setup_moves and course-independent (same for both sides).
func apply_npc_loadout(damage: float, rear_mult: float) -> void:
	var attack: AttackMove = player_moves.get("longsword_1") as AttackMove
	if attack:
		attack.hit_damage = damage
	attack_crit_mult = rear_mult


## Apply a curriculum loadout to the PLAYER (ArenaController._apply_difficulty
## step 5b): frontal stab damage. The agent
## out-damages the NPC early (25 vs 20) so high-HP targets stay winnable by a
## novice; the ladder tapers back to full mirror-ness (20) by L10. The rear
## multiplier is deliberately untouched: the agent's x6 backstab identity is a
## fixed code constant, never curriculum-scaled.
func apply_player_loadout(damage: float) -> void:
	var attack: AttackMove = player_moves.get("longsword_1") as AttackMove
	if attack:
		attack.hit_damage = damage


## True while this fighter's weapon can deal damage (hurt window open).
func is_attacking() -> bool:
	return weapon != null and weapon.is_attacking


## True while this entity is staggered/stunned — including a stagger that a hit
## has just REQUESTED but that only takes effect on the next tick (try_force_move):
## the Move system defers the state switch, so the pending request must count too
## (same-frame checks after react_on_hit() depend on it).
func is_stunned() -> bool:
	if current_move == null:
		return false
	if current_move.move_name == "staggered":
		return true
	return current_move.has_forced_move and current_move.forced_move == "staggered"


## Reach of the active attack in metres — used by the AI's range checks.
func current_attack_radius() -> float:
	if current_move and current_move is AttackMove:
		return (current_move as AttackMove).attack_radius
	return 0.0


## -- Health / Stamina --

## Deduct health; emits `died` at 0. This pool is the player side's (NPCs keep
## theirs in NpcResources instead).
func lose_health(amount: float) -> void:
	if not is_alive:
		return
	health -= amount
	health_changed.emit(health, max_health)
	if health <= 0.0:
		health = 0.0
		is_alive = false
		died.emit()


## Heal, capped at max_health.
func gain_health(amount: float) -> void:
	health = minf(max_health, health + amount)
	health_changed.emit(health, max_health)


## Spend stamina, floored at 0.
func lose_stamina(amount: float) -> void:
	stamina = maxf(0.0, stamina - amount)
	stamina_changed.emit(stamina, max_stamina)


## Jump price: 25% of max stamina per jump.
## Returns false when the fighter cannot afford it — the caller then triggers
## the exhausted stun, so jump-SPAM self-stuns while tactical jumps stay
## usable for traversal (maps with objects). Symmetric: the player pays from
## this component's pool, the NPC from its NpcResources (which regenerates —
## see _process).
func spend_jump_stamina() -> bool:
	var cost: float = max_stamina * 0.25
	if is_npc:
		var res: Node = get_node_or_null("Resources")
		if res == null or not ("stamina" in res):
			return true  # no resource pool: don't block movement on a setup gap
		if res.stamina < cost:
			return false
		if res.has_method("lose_stamina"):
			res.lose_stamina(cost)
		return true
	if stamina < cost:
		return false
	lose_stamina(cost)
	return true


## Spend stamina for a move — the player side pays from this component's pool.
func pay_resource_cost(move: Move) -> void:
	lose_stamina(move.stamina_cost)


## Absorbing a blocked hit (turtle-friendly blocking): there is NO per-absorb
## stamina drain. Holding a stance is paid for by its entry price and punished
## by the GUARD CRUSH — the punch pierces any stance for the full stun, and
## every fighter carries that counter — so turtling is "more or less possible"
## exactly as designed: safe against swings, broken by fists.
## The return stays in the bool contract BlockMove expects (true = absorb
## happened; false = the coefficient degenerated, health took the hit).
func pay_block_cost(damage: float, block_coefficient: float) -> bool:
	if block_coefficient <= 0.0:
		lose_health(damage)
		return false
	return true





func can_be_paid(move: Move) -> bool:
	return stamina > 0.0 or move.stamina_cost == 0.0


## Health as a 0–1 fraction (used by the HUD and AI queries).
func hp_percentage() -> float:
	return health / max_health


## Called by NpcResources when an NPC's health reaches 0.
func emit_died() -> void:
	died.emit()


## NPC death flows through mark_dead() → `died` → Entity._on_combat_death().
