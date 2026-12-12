## Block move — reduces incoming damage by a coefficient while held.
class_name BlockMove
extends Move


## Fraction of damage blocked (0.5 = 50% reduction).
@export var block_coefficient: float = 0.5

## Half-angle of the blocking sector in radians (PI = 180°, full front).
@export var block_sector: float = deg_to_rad(30)  # Half-angle, 30° = 60° full front arc

## Perfect block window in seconds, measured from block ENTRY (this move's
## `elapsed`): 0.32 s ≈ 2.4 decision periods at action_repeat=8 (0.133 s per
## decision). A hit absorbed inside the window
## is a CLEAN negate: no stamina payment, attacker eats a real stun instead of the
## flinch, defender earns the perfect block reward. NOTE the window resets on every block
## re-entry (incl. after block_reaction) — the entry stamina cost is what makes
## window-fishing expensive; the block animation itself gates NOTHING mechanically
## (protection starts on the first tick after switch_move).
@export var perfect_block_window: float = 0.32

## Stamina refunded on a successful perfect block — equal to the block's
## entry price (10). Net cost 0 per catch: a perfect block can never GENERATE
## stamina, so chains stay bounded by regen (8/s) like every other tool (see
## the perfect block branch below).
const PERFECT_BLOCK_STAMINA_REFUND: float = 10.0


## A hit while blocking: anything inside the front arc is ABSORBED — free of
## stamina (the guard crush is the turtle counter). Hits from behind take full
## damage. The punch pierces any stance (see the crush branch below).
func react_on_hit(hit: HitData) -> void:
	# GUARD-CRUSH (course design: "block should not stop the fist"):
	# the punch — the only stagger-carrying hit — pierces any stance: no
	# absorb, no perfect block, full stun through the block. Symmetric for agent and
	# NPC. A punch landing on a blocking NPC is a guard crush: counted for
	# the attacker's telemetry (the counter-play metric — watch it rise).
	if hit.stagger_duration > 0.0:
		var crush_attacker: Entity = hit.weapon.holder as Entity if hit.weapon else null
		if entity and entity.is_npc and crush_attacker and not crush_attacker.is_npc:
			var gm_crush: Node = entity._find_game_manager() if entity.has_method("_find_game_manager") else null
			if gm_crush and gm_crush.has_method("on_guard_crush"):
				gm_crush.on_guard_crush(entity, crush_attacker)
		super.react_on_hit(hit)
		return
	var weapon_position: Vector3 = hit.weapon.global_position
	var our_position: Vector3 = entity.global_position
	our_position.y = weapon_position.y
	var hit_direction: Vector3 = our_position.direction_to(weapon_position)
	# Use the skin's facing (entity root doesn't rotate, the skin child does)
	var skin: Node3D = entity.get_node_or_null("CharacterRig") as Node3D
	var face_direction: Vector3 = -skin.global_transform.basis.z if skin else -entity.global_transform.basis.z
	var angle: float = face_direction.angle_to(hit_direction)

	if angle < block_sector:
		# Perfect block: hit landed within the window of this block's START — clean
		# negate, no stamina paid, flag the hit so Entity's blocked-attacker hook
		# upgrades the flinch to a real stun + pays the reward. The catch REFUNDS
		# the 10 entry price in full (a gameplay-axis mechanic, deliberately NOT a
		# reward): perfect blocks can never GENERATE stamina, chains stay bounded by regen
		# like everything else, so mastered perfect-block-chains are a viable high-skill
		# playstyle without being farmable.
		# (Reward-side trigger: m11_economy_design.md §5.)
		if elapsed <= perfect_block_window:
			hit.was_perfect_blocked = true
			if resources and "stamina" in resources:
				resources.stamina = minf(float(resources.max_stamina),
					float(resources.stamina) + PERFECT_BLOCK_STAMINA_REFUND)
			try_force_move("block_reaction", _get_moves_dict())
			return
		# Hit came from the front — block it
		var blocked: bool = true
		if resources and resources.has_method("pay_block_cost"):
			blocked = resources.pay_block_cost(hit.damage, block_coefficient)
		# Play block impact animation then return to block — but only if the
		# block actually happened. On exhaustion pay_block_cost() has already
		# staggered us, and forcing block_reaction would override that stagger.
		if blocked:
			try_force_move("block_reaction", _get_moves_dict())
	else:
		# Hit came from behind — full damage
		super.react_on_hit(hit)


## Blocking is held indefinitely — only a forced move (block reaction or the
## exhaustion stagger) ends it.
func check_relevance() -> String:
	if has_forced_move:
		var f: String = forced_move
		has_forced_move = false
		return f
	return "okay"
