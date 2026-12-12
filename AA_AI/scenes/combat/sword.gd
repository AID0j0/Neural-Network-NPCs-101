## Sword weapon — delegates hit data formation to the holder's current move/action.
class_name Sword
extends Weapon


func _ready() -> void:
	base_damage = 10
	basic_attacks = {
		"light_attack_pressed": "longsword_1",
	}


## Sword hits delegate their damage payload to the holder's active move.
func get_hit_data() -> HitData:
	if holder and holder.has_method("form_hit_data"):
		return holder.form_hit_data(self)
	return HitData.blank()
