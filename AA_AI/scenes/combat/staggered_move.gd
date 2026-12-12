## Staggered / stun reaction move.
##
## A hit may request a *held stun pose* (e.g. the punch's long stun) — see
## Move.react_on_hit() → request_stun_pose(). Without one, this is just the brief
## Hit_B flinch (the move's authored animation).
##
## Restores the stun-pose behaviour the old NPC FSM had (`_stun_pose_active` /
## `_update_stagger`) now that all fighters share the Move system.
class_name StaggeredMove
extends Move

## True while this stagger should hold the stun animation (the dazed sway the
## rig plays via stun_idle(); "Skeletons_Idle" below is the semantic request
## token that entity.play_animation routes there).
var use_stun_pose: bool = false


## Set per hit by Move.react_on_hit(). `active` = the hit asked for a real stun.
func request_stun_pose(active: bool) -> void:
	use_stun_pose = active


## Getting hit AGAIN while already staggering replays the flinch on top. The old
## NPC FSM did exactly this (`if _opponent_state == STAGGER: play Hit_B`),
## which is why every hit showed a reaction. `update()` re-fires the held stun
## pose afterwards if this was a real stun.
func react_on_hit(hit: HitData) -> void:
	super.react_on_hit(hit)  # damage (this move is not interruptible)
	if entity and entity.has_method("play_animation"):
		entity.play_animation("Hit_B")


func on_enter_state() -> void:
	if use_stun_pose:
		_play_stun_pose()


## While a real stun is running, re-fire the held pose if a flinch (Hit_B) replaced it.
func update(_delta: float) -> void:
	if not use_stun_pose:
		return
	# A hit reaction (Hit_B) can replace the held pose; re-fire it while stunned,
	# exactly as the old `_update_stagger` did.
	var skin: Node = entity.get_node_or_null("CharacterRig") if entity else null
	if skin and skin.has_method("is_busy") and not skin.is_busy():
		_play_stun_pose()


func on_exit_state() -> void:
	# Base class clears the weapon's ignore list / is_attacking — keep that.
	super.on_exit_state()
	if use_stun_pose:
		var skin: Node = entity.get_node_or_null("CharacterRig") if entity else null
		if skin and skin.has_method("stun_idle"):
			skin.stun_idle(false)
	use_stun_pose = false


## Show (or refresh) the held stun pose.
func _play_stun_pose() -> void:
	if entity and entity.has_method("play_animation"):
		entity.play_animation("Skeletons_Idle")  # held stun pose
