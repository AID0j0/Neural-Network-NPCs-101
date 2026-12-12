## Health / stamina / competence for an NPC fighter (the player side keeps its own
## pool on CombatComponent). Health here drives the NPC death path.
class_name NpcResources
extends Node

@export var health: float = 100.0
@export var max_health: float = 100.0

@export var stamina: float = 120.0
@export var max_stamina: float = 120.0  # parity with the player's CombatComponent pool
@export var stamina_regeneration_rate: float = 8.0  # matches the player's rate; jump costs run through this pool

var max_competence: float = 100.0
@export var competence: float = 100.0
@export var competence_regeneration_rate: float = 2.0

var character: Node
var _dead: bool = false


## Per-tick regeneration of stamina and competence.
func update(delta: float) -> void:
	gain_stamina(stamina_regeneration_rate * delta)
	gain_competence(competence_regeneration_rate * delta)


## NOTE: `update()` and the competence fields are currently unused — they are
## the budget for the parked behaviour system. Kept for reference (see AGENTS.md §4).


## Pay the stamina cost of a move about to start (called by Move._on_enter_state).
func pay_resource_cost(action: Move) -> void:
	lose_stamina(action.stamina_cost)


## Absorbing a blocked hit (turtle-friendly blocking): there is NO per-absorb
## stamina drain on the NPC side either, symmetric with
## CombatComponent.pay_block_cost — the guard crush (the punch through any
## stance) is the designed turtle counter. Same bool contract as
## CombatComponent's (BlockMove decides the block_reaction anim on it).
func pay_block_cost(damage: float, blocking_coefficient: float) -> bool:
	if blocking_coefficient <= 0.0:
		lose_health(damage)
		return false
	return true


## The can't-afford-a-block slump (the designed cost of turtle-blocking: "a
## block-happy NPC slumps on its own — pressure the blocker and it tires").
## Routed through the character's CombatComponent, which owns the move state.
func _stagger_into_exhaustion() -> void:
	if not character:
		return
	var combat: Node = character.get_node_or_null("CombatComponent")
	if not combat or not combat.has_method("switch_move"):
		return
	if combat.current_move and combat.current_move.move_name in ["exhausted", "death"]:
		return
	combat.switch_move("exhausted")


## Can this move be afforded right now?
func can_be_paid(action: Move) -> bool:
	if stamina > 0.0 or action.stamina_cost == 0.0:
		return true
	return false


## Take damage. At 0 HP the owner is marked dead, which runs the normal death path.
func lose_health(amount: float) -> void:
	if _dead:
		return
	# Floor at 0: an overkill (the backstab deals a flat 999) would otherwise leave
	# negative HP, which shows up as a negative health bar and would make any
	# HP-loss-based scoring credit far more than the victim actually had left.
	health = maxf(0.0, health - amount)
	_sync_to_combat()
	if health < 1.0:
		_dead = true
		if character and character.has_method("mark_dead"):
			character.mark_dead()  # → died → Entity._on_combat_death → die()


## Heal, capped at max_health.
func gain_health(amount: float) -> void:
	if health + amount <= max_health:
		health += amount
	else:
		health = max_health


## Spend stamina (synced to the CombatComponent so the HUD stays correct).
func lose_stamina(amount: float) -> void:
	stamina -= amount
	_sync_to_combat()


## Mirror health/stamina onto the CombatComponent — the HUD and the reward system
## read those values, so they must stay in step with this node.
func _sync_to_combat() -> void:
	if not character:
		return
	var combat: Node = character.get_node_or_null("CombatComponent")
	if not combat:
		return
	combat.health = health
	combat.stamina = stamina
	if combat.has_signal("health_changed"):
		combat.health_changed.emit(health, max_health)
	if combat.has_signal("stamina_changed"):
		combat.stamina_changed.emit(stamina, max_stamina)


## Regain stamina, capped at max_stamina.
func gain_stamina(amount: float) -> void:
	if stamina + amount < max_stamina:
		stamina += amount
	else:
		stamina = max_stamina
	_sync_to_combat()


## Regain competence ("nerve" — the choice budget for the parked behaviour system).
func gain_competence(amount: float) -> void:
	if competence + amount < max_competence:
		competence += amount
	else:
		competence = max_competence


## Spend competence, floored at 0.
func lose_competence(amount: float) -> void:
	competence = maxf(0.0, competence - amount)
