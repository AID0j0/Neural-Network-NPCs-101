## [GAME] — Animation state machine wrapper. Drives AnimationTree blend spaces.
class_name CharacterRig
extends Node3D

## -- AnimationTree references --
var move_state_machine: AnimationNodeStateMachinePlayback
var extra_animation: AnimationNodeAnimation
var animation_tree: AnimationTree
var is_ready := false

## Returns the root node of the character mesh (the one with Skeleton3D).
## Override in subclass to return the correct child (e.g. $Knight, $Barbarian).
func get_skeleton_root() -> Node3D:
	return null


## -- Weapon mesh references (found from baked-in scene nodes) --
var weapon_mesh: Node3D
var wand_mesh: Node3D
var shield_mesh: Node3D

const BUSY_SHOTS := ["AttackOneShot", "ExtraOneShot"]
var attacking := false

## The animation held on the ExtraOneShot channel while a fighter is stunned:
## the dazed sway, retargeted from Mixamo onto the KayKit Rig_Medium skeleton.
## It loops, so a one-shot fire stays active until aborted — no mid-stun
## restarts even on 5 s perfect block stuns.
const STUN_POSE_ANIM := "Dizzy_Idle"


func _ready() -> void:
	# Find weapon props (baked into the scene)
	weapon_mesh = get_node_or_null("RightHand_Slot/SwordProp")
	wand_mesh = get_node_or_null("RightHand_Slot/WandProp")
	shield_mesh = get_node_or_null("LeftHand_Slot/ShieldProp")


## Called by Entity after setting AnimationPlayer/AnimationTree root_node.
func setup_animation(ap: AnimationPlayer, at: AnimationTree) -> void:
	animation_tree = at
	# The blend tree and its nodes are SubResources, so Godot shares ONE copy
	# between every instance of entity.tscn. A runtime write to any node property
	# (e.g. setting ExtraAnimation.animation for the stun pose) would then leak
	# into every other entity's in-flight ExtraOneShot — the player's punch would
	# swap to the NPC's stun pose. Deep-copy the tree so each entity owns its
	# own nodes.
	var shared_tree: AnimationRootNode = at.tree_root
	if shared_tree:
		var own_tree: AnimationRootNode = shared_tree.duplicate(true) as AnimationRootNode
		if own_tree:
			at.tree_root = own_tree
	move_state_machine = at.get("parameters/MoveStateMachine/playback")
	extra_animation = at.get_tree_root().get_node("ExtraAnimation")
	is_ready = true
	ap.play("Idle_A")


## -- Animation / combat API --


## Tell the locomotion state machine which state to play ("Idle_A", "Locomotion", …).
func set_move_state(state_name: String) -> void:
	if move_state_machine:
		move_state_machine.travel(state_name)


## Fire the melee attack one-shot. The move's timing (not this) opens the hurt window.
func attack() -> void:
	if not is_ready or attacking:
		return
	animation_tree.set(
		"parameters/AttackOneShot/request",
		AnimationNodeOneShot.ONE_SHOT_REQUEST_FIRE)


## Flag whether an attack animation is in progress (a re-entry guard — it does not
## play anything by itself).
func attack_toggle(value: bool) -> void:
	attacking = value


## Blend the block pose in (forward) or out over 0.25 s.
func defend(forward: bool) -> void:
	if not is_ready:
		return
	var tween: Tween = create_tween()
	tween.tween_method(
		_defend_change,
		1.0 - float(forward),
		float(forward),
		0.25)


## Tween step used by defend() to fade the shield blend.
func _defend_change(value: float) -> void:
	animation_tree.set("parameters/ShieldBlend/blend_amount", value)


## Swap the visible weapon prop. Cosmetic only — no hitbox or damage change.
func switch_weapon(weapon_active: bool) -> void:
	if weapon_mesh:
		weapon_mesh.visible = weapon_active
	if wand_mesh:
		wand_mesh.visible = not weapon_active


## Play a ranged cast on the extra one-shot channel (skeletons' ranged attack).
func cast_spell() -> void:
	if not is_ready or attacking:
		return
	extra_animation.animation = "Ranged_Magic_Shoot"
	animation_tree.set(
		"parameters/ExtraOneShot/request",
		AnimationNodeOneShot.ONE_SHOT_REQUEST_FIRE)


## Play the kick one-shot (kept for reuse; currently not used in combat).
func kick() -> void:
	if not is_ready or attacking:
		return
	extra_animation.animation = "Melee_Unarmed_Attack_Kick"
	animation_tree.set(
		"parameters/ExtraOneShot/request",
		AnimationNodeOneShot.ONE_SHOT_REQUEST_FIRE)
	attacking = true


## Play the punch one-shot — the unarmed stun attack.
func punch() -> void:
	if not is_ready or attacking:
		return
	extra_animation.animation = "Melee_Unarmed_Attack_Punch_A"
	animation_tree.set(
		"parameters/ExtraOneShot/request",
		AnimationNodeOneShot.ONE_SHOT_REQUEST_FIRE)
	attacking = true


## Play death animation — disable tree, use AnimationPlayer directly
func play_death(anim_name: String) -> void:
	if not is_ready:
		return
	# Disable the AnimationTree so AnimationPlayer takes over
	if animation_tree:
		animation_tree.active = false
	# Find the AnimationPlayer (it's on the Entity, sibling of CharacterRig)
	var ap: AnimationPlayer = get_parent().get_node_or_null("AnimationPlayer") as AnimationPlayer
	if ap and ap.has_animation(anim_name):
		ap.stop()
		ap.play(anim_name)


## Play the flinch and abort any attack in progress.
func hit() -> void:
	if not is_ready:
		return
	extra_animation.animation = "Hit_B"
	animation_tree.set(
		"parameters/ExtraOneShot/request",
		AnimationNodeOneShot.ONE_SHOT_REQUEST_FIRE)
	animation_tree.set(
		"parameters/AttackOneShot/request",
		AnimationNodeOneShot.ONE_SHOT_REQUEST_ABORT)


## Play/hold the stun animation (STUN_POSE_ANIM) on the ExtraOneShot channel,
## or stop it when the stun ends. Driven by CombatComponent: the "exhausted"
## move plays it and _set_stun_pose(false) releases it; the staggered move
## holds/releases it for its own stun. While STUN_POSE_ANIM loops, a one-shot
## fire stays active until aborted — no mid-stun restarts even on 5 s perfect block
## stuns; the non-looping fallback re-fires via StaggeredMove.update().
func stun_idle(active: bool = true) -> void:
	if not is_ready:
		return
	if active:
		# Already holding the animation — leave it running (don't restart mid-play).
		if extra_animation.animation == STUN_POSE_ANIM \
				and animation_tree["parameters/ExtraOneShot/active"]:
			return
		extra_animation.animation = STUN_POSE_ANIM
		animation_tree.set(
			"parameters/ExtraOneShot/request",
			AnimationNodeOneShot.ONE_SHOT_REQUEST_FIRE)
		# Don't let a half-finished attack blend under the stun pose.
		animation_tree.set(
			"parameters/AttackOneShot/request",
			AnimationNodeOneShot.ONE_SHOT_REQUEST_ABORT)
	else:
		# Only stop the animation if it's actually the one showing; if a hit
		# reaction (e.g. Hit_B) replaced it, let that finish on its own.
		if extra_animation.animation == STUN_POSE_ANIM:
			animation_tree.set(
				"parameters/ExtraOneShot/request",
				AnimationNodeOneShot.ONE_SHOT_REQUEST_ABORT)


## Play block impact animation on top of the block pose.
func block_hit() -> void:
	if not is_ready:
		return
	extra_animation.animation = "Melee_Block_Hit"
	animation_tree.set(
		"parameters/ExtraOneShot/request",
		AnimationNodeOneShot.ONE_SHOT_REQUEST_FIRE)
	attacking = false


## True while an attack or extra one-shot animation is playing. Used to tell when
## an attack has actually started/finished (see CombatComponent / StaggeredMove).
func is_busy() -> bool:
	if not is_ready:
		return false
	for shot: String in BUSY_SHOTS:
		if animation_tree["parameters/%s/active" % shot]:
			return true
	return false
