## Hit data passed from weapon to hurtbox when an attack connects.
class_name HitData
extends Resource

var damage: float = 0.0
## True for PUNCH hits (set by AttackMove.form_hit_data). The punch is a
## separate hit class: minimal flat chip damage (1 HP), excluded from
## the stab's reward channels — no dense income, no hit-taken ledger (the
## victim pays the flat punch_taken instead), never crit, no rear multiplier.
var is_punch: bool = false
var is_perfect_blockable: bool = false
## Set by BlockMove.react_on_hit when the hit was absorbed within the block's
## perfect block window (perfect block) — read by Entity.react_on_hit's blocked-attacker
## hook to upgrade the flinch to a real stun and pay the perfect block reward.
var was_perfect_blocked: bool = false
## Graded hits — set by Hurtbox at delivery. `alignment` = t = facing-alignment
## × aim (the composite grade): facing-alignment = clamp(0.5·(facing_dot+1))
## between attacker and victim facings (0 = face-to-face, 1 = same direction);
## aim = max(0, attacker's facing · direction-to-victim) — the position-
## dependent leg, so a hit landed while not looking at the victim pays frontal
## however the fighters are oriented. Honest hits keep their exact value
## (honest rear = 1 × 1 = 1). `is_crit` = both dots > 0.5 (deep rear AND
## actually aiming) — the backstab event: full lethality, counts as the
## backstab metric. `aim`/`facing_dot` ride along for the F5 debug print.
var alignment: float = -1.0
var aim: float = -1.0
var facing_dot: float = -2.0
var is_crit: bool = false
## Punch knockback: the hit pushes the victim away.
var knocks_back: bool = false
var hit_move_animation: String = ""
var weapon: Weapon
var effects: Dictionary = {}

## If > 0, the target is forced into a stagger/stun for this many seconds.
## 0 = normal hit (uses the receiver's default stagger duration).
var stagger_duration: float = 0.0


static func blank() -> HitData:
	return HitData.new()
