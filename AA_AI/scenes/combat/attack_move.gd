## Attack move — enables weapon hitbox during the damage window.
class_name AttackMove
extends Move


## Damage dealt by this attack.
@export var hit_damage: float = 20.0

## Maximum attack reach (for AI distance checks).
@export var attack_radius: float = 2.5

## If > 0, this attack forces the target into a stagger for that many seconds
## (e.g. punch stun). 0 = normal hit, uses the target's default stagger.
@export var stagger_duration: float = 0.0

## This attack knocks the victim back (the punch). Hurtbox reads it and calls
## start_knockback on delivery.
@export var knocks_back: bool = false


## While inside the hurt window (hurt_window_start..end) the weapon may deal damage.
func update(_delta: float) -> void:
	if weapon and entity:
		weapon.is_attacking = right_weapon_hurts()


## The payload this attack delivers — damage, stagger length and perfect blockability.
func form_hit_data(wpn: Weapon) -> HitData:
	var hit: HitData = HitData.new()
	hit.damage = hit_damage
	# The punch is a separate hit class (see HitData.is_punch): minimal chip
	# damage, excluded from the stab's reward/telemetry channels.
	hit.is_punch = move_name == "punch"
	hit.hit_move_animation = animation
	hit.is_perfect_blockable = is_perfect_blockable
	hit.stagger_duration = stagger_duration
	hit.knocks_back = knocks_back
	hit.weapon = wpn
	return hit


func on_exit_state() -> void:
	if weapon:
		weapon.hitbox_ignore_list.clear()
		weapon.is_attacking = false
