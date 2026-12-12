## Base weapon — an Area3D that acts as the damage-dealing hitbox.
## Attached to a character's hand bone. Enabled/disabled by attack animations.
class_name Weapon
extends Area3D

## List of hurtboxes already hit this swing — prevents multi-hit per attack.
var hitbox_ignore_list: Array[Area3D] = []

## Set to true by the attack move during the weapon's damage window.
var is_attacking: bool = false

## Display name for debugging.
@export var weapon_name: String = ""

## The entity that holds this weapon (set at runtime).
@export var holder: Node

## Base damage — can be overridden by the attack move.
@export var base_damage: float = 10.0

## Maps input action names to move names (e.g. {"light_attack_pressed": "longsword_1"}).
var basic_attacks: Dictionary = {}


## Returns hit data for the current attack. Override in subclass.
func get_hit_data() -> HitData:
	return HitData.blank()

