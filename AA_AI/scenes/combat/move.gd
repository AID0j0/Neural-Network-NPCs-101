## Base Move class — time-based animation state for player combat.
## Each move has a duration and time windows for vulnerability, interruptibility,
## and weapon damage. These are @export floats (seconds into the animation).
class_name Move
extends Node

## The entity that owns this move.
var entity: CharacterBody3D

## Reference to the entity's weapon for toggling is_attacking.
var weapon: Weapon

## Reference to the entity's resources for health/stamina.
var resources: Node

## Reference to the AnimationPlayer for playing animations.
var animator: AnimationPlayer

## The name used to look up this move (e.g. "longsword_1", "idle", "death").
@export var move_name: String = ""

## Priority for forced transitions — higher priority moves override lower ones.
@export var priority: int = 2

## Name of the animation to play when entering this move.
@export var animation: String = ""

## Stamina cost to enter this move.
@export var stamina_cost: float = 0.0

## Total duration of this move in seconds.
@export var duration: float = 1.0

## -- Time windows (seconds into the animation) --

## Window during which the weapon deals damage (weapon.is_attacking = true).
@export var hurt_window_start: float = 0.3
@export var hurt_window_end: float = 0.6

## If true, the entity can take damage during this move.
@export var is_vulnerable: bool = true

## If true, this move can be interrupted by a hit (forces stagger).
@export var is_interruptible: bool = true

## If true, the entity cannot move or rotate while this move is active
## (e.g. kick roots the character in place).
@export var locks_movement: bool = false

## If true, this attack can be perfect-blocked.
@export var is_perfect_blockable: bool = false

## Time after which this move releases priority (can be interrupted by input).
@export var releases_priority: float = 0.0

## -- Runtime state --
## Game-time seconds elapsed since this move was entered. Accumulated from delta
## (not the wall clock) so it stays correct at any Engine.time_scale and stops
## ticking while the tree is paused. Advanced by CombatComponent.update_move().
var elapsed: float = 0.0
var initial_position: Vector3 = Vector3.ZERO

var has_forced_move: bool = false
var forced_move: String = ""

## Counts every activation of this move. Move instances are SHARED (one
## "longsword_1" per fighter, reused for every swing), so get_instance_id()
## is constant across swings — anything that must key on "a fresh swing"
## (the NPC's reactive-read one-roll-per-swing dedupe) uses this instead.
var swing_serial: int = 0


## Entry sequence for a move: remember where we started, pay the stamina cost,
## reset the clock, play the animation, then run the subclass hook.
func _on_enter_state() -> void:
	swing_serial += 1
	initial_position = entity.global_position
	if resources and resources.has_method("pay_resource_cost"):
		resources.pay_resource_cost(self)
	elapsed = 0.0
	# Fresh weapon state for this move — one hit per swing, no stale ignore list.
	if weapon:
		weapon.hitbox_ignore_list.clear()
		weapon.is_attacking = false
	
	# Play animation through the character rig's AnimationTree (preferred)
	# or fall back to direct AnimationPlayer
	if entity and entity.has_method("play_animation"):
		entity.play_animation(animation)
	elif animator and not animation.is_empty():
		animator.play(animation)
	
	on_enter_state()


## Subclass hook: runs after the base entry sequence (e.g. StaggeredMove shows the
## held stun pose here).
func on_enter_state() -> void:
	pass


## Base exit sequence — delegates to the subclass hook.
func _on_exit_state() -> void:
	on_exit_state()


## Leaving a move: clear the weapon's per-swing state so the next swing starts
## fresh (hit list + is_attacking). Subclasses call super() to keep this.
func on_exit_state() -> void:
	if weapon:
		weapon.hitbox_ignore_list.clear()
		weapon.is_attacking = false


## Per-tick behaviour while this move is active. AttackMove overrides it to open
## the weapon's hurt window; the base move does nothing.
func update(_delta: float) -> void:
	pass


## Returns the move name to transition to, or "okay" to stay.
func check_relevance() -> String:
	if has_forced_move:
		var f: String = forced_move
		has_forced_move = false
		return f
	if works_longer_than(duration):
		return "idle"
	if releases_priority > 0.0 and works_longer_than(releases_priority):
		return "idle"
	return "okay"


## Try to force a transition to another move (respects priority).
func try_force_move(new_forced_move: String, moves_dict: Dictionary) -> void:
	if not has_forced_move:
		has_forced_move = true
		forced_move = new_forced_move
	elif moves_dict.has(new_forced_move):
		var new_move: Move = moves_dict[new_forced_move]
		if new_move.priority >= priority:
			forced_move = new_forced_move


## Advance the move clock by one physics step (game time). Called from
## CombatComponent.update_move(), NOT from Move.update() — AttackMove overrides
## update() without calling super(), so a clock living there would silently
## freeze and the player's attack would never reach its hurt window.
func advance(delta: float) -> void:
	elapsed += delta


## Game-time seconds since this move started — drives every window/expiry check.
func get_progress() -> float:
	return elapsed


## Has the move been running for at least `time` seconds?
func works_longer_than(time: float) -> bool:
	return get_progress() >= time


## Has the move been running for less than `time` seconds?
func works_less_than(time: float) -> bool:
	return get_progress() < time


## Is the move inside the window [start, finish]? This is what opens the hurt
## window (see right_weapon_hurts) and what "hurt_window_start/end" feed.
func works_between(start: float, finish: float) -> bool:
	var p: float = get_progress()
	return p >= start and p <= finish


## Called when this entity is hit by a weapon.
func react_on_hit(hit: HitData) -> void:
	# The backstab is NOT a special case: Hurtbox's continuous grading makes
	# full-behind damage 120 >= 100 HP, so the always-lethal backstab identity
	# survives via ordinary damage. `hit.is_crit` (facing_dot > 0.5) is the
	# deep-rear event — it fires the backstab metric, but pays no dedicated
	# bounty (the economy is consequence-priced).
	# Stab-only by construction: the chart counts rear DAMAGE events; a rear
	# PUNCH can never tick it because Hurtbox never flags a punch as a crit —
	# ungated rear punches would inflate the metric above enemy_hits, which is
	# impossible for real damage.
	# The notify still runs BEFORE the kill: a lethal hit can end the episode,
	# and GameManager ignores events once `_game_over` is set.
	if hit.is_crit and hit.damage > 0.0 and entity and entity.has_method("notify_backstab"):
		entity.notify_backstab()
	if is_vulnerable:
		if resources and resources.has_method("lose_health"):
			resources.lose_health(hit.damage)
	# Real stuns (punch, stagger_duration > 0) also re-stagger a victim that is
	# already stunned or exhausted (those moves are uninterruptible) — the punch
	# stays the one tool that can extend/disable through any state. Ordinary hits
	# cancel in-flight attacks: attack/kick/punch are interruptible for everyone.
	if is_interruptible or hit.stagger_duration > 0.0:
		var d: Dictionary = _get_moves_dict()
		# A hit may carry an explicit stun length (e.g. the punch's crush stun),
		# otherwise fall back to the move's authored duration. The "staggered"
		# move instance is SHARED, so this must be set per hit (and restored),
		# never left sticky — a punch would otherwise make every later stab stun.
		var stag: Move = d.get("staggered")
		if stag:
			if not stag.has_meta("base_duration"):
				stag.set_meta("base_duration", stag.duration)
			stag.duration = hit.stagger_duration if hit.stagger_duration > 0.0 \
					else float(stag.get_meta("base_duration"))
			# Duck-typed (avoids a Move <-> StaggeredMove class cycle): a real stun
			# holds the stun pose, a normal hit just flinches.
			if stag.has_method("request_stun_pose"):
				stag.request_stun_pose(hit.stagger_duration > 0.0)
		try_force_move("staggered", d)


## The move set that owns this move. Works whichever resource holder is in use —
## the player's CombatComponent, or an NPC's NpcResources.
func _get_moves_dict() -> Dictionary:
	if resources and "player_moves" in resources:
		return resources.player_moves
	# NPC resources don't hold the move set — ask the CombatComponent.
	var c: Node = entity.get_node_or_null("CombatComponent") if entity else null
	if c and "player_moves" in c:
		return c.player_moves
	return {}


## Forms hit data for the current attack (called by weapon.get_hit_data()).
func form_hit_data(_weapon: Weapon) -> HitData:
	return HitData.blank()


## Returns true during the weapon's damage window.
func right_weapon_hurts() -> bool:
	return works_between(hurt_window_start, hurt_window_end)
