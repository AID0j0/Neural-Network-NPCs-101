## [GAME + TRAINING] — CharacterBody3D with pluggable controller.
##
## Supports three controller types via duck-typed interface:
##   HumanController       [GAME]     — keyboard/mouse input
##   HardcodedBrain        [GAME]     — AI-driven NPC (combat)
##   RLTrainingController  [TRAINING] — pixel-based RL agent (camera sensor)
##
## Combat is handled by CombatComponent — a child node hosting weapon, hurtbox,
## resources, and move/behaviour state.
#
class_name Entity
extends CharacterBody3D

const DEBUG := false

## -- Pluggable brain --
var controller: Node
@export var controller_scene: PackedScene

## -- Swappable character rig --
@export var character_rig: PackedScene

## -- Role: true = NPC (AI-driven), false = player-side --
## NOTE: `is_npc` conflates two axes (AI-driven vs enemy side) and is being
## replaced by `team` + "has a hardcoded_brain". Until then it remains authoritative.
@export var is_npc: bool = false

## The last DAMAGING hit's deep-rear (crit) flag — set in react_on_hit, read by
## GameManager.on_entity_killed's deadly_backstab telemetry gate: the
## one-shot-rear-kill counter (THE mission-progress metric; counter only,
## never a reward) ticks only when the KILLING blow came from behind. Updated
## by damaging hits only (damage > 0); punches can never set it (Hurtbox
## never flags a punch as a crit).
var last_hit_crit: bool = false

## Team/allegiance. NOT yet authoritative — `is_npc` still drives all logic.
## Basis for the teams refactor (see combat_unification_plan.md): allies share a
## value; targeting/lives/win-condition will key off this instead of `is_npc`.
@export var team: int = 0


## -- Team helpers: the single source of truth for allegiance --
## Is `other` on the same team?
func is_ally_of(other: Entity) -> bool:
	return other != null and other.team == team


## Is `other` on a different team?
func is_enemy_of(other: Entity) -> bool:
	return other != null and other.team != team

## -- Owning arena node. Set automatically by ArenaController.
var arena: Node

## -- References --
var skin: CharacterRig
@onready var camera_pivot: SpringArm3D = $CameraPivot
@onready var animation_tree: AnimationTree = $AnimationTree
@onready var camera_sensor: RGBCameraSensor3D = $RGBCameraSensor3D
var combat: CombatComponent

## -- Jump / gravity --
@export var jump_height: float = 2.25
@export var jump_time_to_peak: float = 0.4
@export var jump_time_to_descent: float = 0.3

@onready var jump_velocity: float = ((2.0 * jump_height) / jump_time_to_peak) * -1.0
@onready var jump_gravity: float = ((-2.0 * jump_height) / (jump_time_to_peak * jump_time_to_peak)) * -1.0
@onready var fall_gravity: float = ((-2.0 * jump_height) / (jump_time_to_descent * jump_time_to_descent)) * -1.0

## -- Movement --
## Movement speeds: lateral/back are FRACTIONS of forward, so circling and flanking
## are physical options while backing away stays slower than advancing (a pure
## backpedal can never outrun the fight — moving forward is the fast way to move).
@export var base_speed: float = 6.0
@export var run_speed: float = 40.0
@export var strafe_speed: float = 4.5  # 0.75 x base — lateral movement; the slowdown prevents free orbit-kiting while attacks stay usable
@export var back_speed: float = 3.9  # 0.65 x base — backpedaling is never the safest strategy
@export var acceleration: float = 20.0
@export var defend_speed: float = 4.8  # blocking: 0.8 x base — slow enough that blocking is never a movement trap
@export var diagonal_angle: float = 30.0
var speed_modifier: float = 1.0
@export var speed_multiplier: float = 1.0
var _stop_tween: Tween

## -- Animation blend --
@export var blend_smooth: float = 10.0

## -- Facing --
@export var max_turn_rate: float = 349.0

## -- Camera --
@export var camera_smooth: float = 30.0
@export var pitch_min: float = -1.5
@export var pitch_max: float = 0.5
@export var zoom_speed: float = 3.0
@export var zoom_min: float = 3.0
@export var zoom_max: float = 12.0
var _target_yaw: float = 0.0
var _target_pitch: float = 0.0
var _target_zoom: float = 6.5


## -- State --
var weapon_active: bool = false
var _defending: bool = false
## Punch knockback: while > 0, the controller's movement urge is disabled and the
## velocity written by start_knockback() decays freely. Delta-scaled, so any speed_up
## works.
var _knockback_timer: float = 0.0
## The authoritative knockback velocity. The NPC brain rewrites velocity.x/z EVERY
## tick (its movement lives in the brain, not in _move), so the decay cannot "damp
## whatever is there" — it must RE-IMPOSE this vector each tick while the window
## runs, or a staggered NPC's brain zeroes the impulse one frame after it lands.
var _knockback_vel: Vector2 = Vector2.ZERO
const KNOCKBACK_WINDOW: float = 1.0
const KNOCKBACK_DECEL: float = 4.0  # m/s² — at the 4 m/s punch speed: a ~2 m slide over the 1 s window, fast enough that the shove reads clearly in play
## Punch lunge: the punch leans the fighter forward into the swing, closing
## distance because the punch's raw reach alone is short. A decaying forward
## impulse applied at the swing's FIRST frame — the windup (hurt window starts
## at 0.38 s) is the "slightly before" — reusing the knockback machinery so
## BOTH fighter paths move despite the punch rooting them.
const PUNCH_LUNGE_SPEED: float = 3.0
## Punch backstep: the punch lunges ~1.1 m in, then when the punch move ends
## the fighter auto-BACKPEDALS ~1.1 m — net ZERO forward travel, via the REAL
## backpedal path (the backward walk animation + back_speed), not a raw
## velocity slide. Net-zero stops the lunge doubling as free locomotion
## (punching to get places instead of pressing forward) while keeping the
## closing-the-gap feel of the swing. Window 0.3 s at back_speed with normal
## accel/decel ≈ the 1.1 m the lunge covered; attacks and blocks stay
## available during the backstep (only movement is driven).
const PUNCH_RECOIL_WINDOW: float = 0.3

var _punch_recoil_pending: bool = false
var _punch_recoil_left: float = 0.0


## Called by Hurtbox on a landed knockback hit (the punch).
func start_knockback(direction: Vector3, speed: float, label: String = "punched away") -> void:
	_knockback_timer = KNOCKBACK_WINDOW
	_knockback_vel = Vector2(direction.x, direction.z).normalized() * speed
	velocity.x = _knockback_vel.x
	velocity.z = _knockback_vel.y
	if is_reward_logging():
		print("[KNOCKBACK] %s %s (%.1f m/s, %.1f s override window)" % [name, label, speed, KNOCKBACK_WINDOW])


## Knockback decay — ONE implementation, TWO call sites, because the two fighter
## paths move differently: the NPC branch never runs _move(), and the hardcoded brain
## rewrites XZ velocity EVERY tick — dampening "whatever is there" would decay the
## brain's own write to zero, so knockback would not happen at all on NPCs.
## Player path: _move() returns early while active. NPC path: called AFTER the
## brain's velocity write, RE-IMPOSING the decaying impulse over it.
func _tick_knockback(delta: float) -> bool:
	if _knockback_timer <= 0.0:
		return false
	_knockback_timer -= delta
	_knockback_vel = _knockback_vel.move_toward(Vector2.ZERO, KNOCKBACK_DECEL * delta)
	velocity.x = _knockback_vel.x
	velocity.z = _knockback_vel.y
	return true
var _dying: bool = false
var is_alive: bool:
	get: return combat.is_alive if combat else true
var spawn_position: Vector3 = Vector3.ZERO


func _ready() -> void:
	add_to_group("entities")
	spawn_position = global_position

	# -- Find or create CombatComponent --
	combat = get_node_or_null("CombatComponent") as CombatComponent
	if not combat:
		combat = CombatComponent.new()
		combat.name = "CombatComponent"
		add_child(combat)

	# -- Instantiate controller (swappable brain) --
	if controller_scene:
		var existing_ctrl := get_node_or_null("EntityController")
		if existing_ctrl and existing_ctrl.scene_file_path == controller_scene.resource_path:
			controller = existing_ctrl
		else:
			if existing_ctrl:
				existing_ctrl.name = "EntityController_old"
				existing_ctrl.queue_free()
			var ctrl: Node = controller_scene.instantiate()
			ctrl.name = "EntityController"
			# Which .onnx loads is owned by the hub's AgentOnnx — injected BEFORE
			# add_child, because OnnxBrain._ready() loads the model at that point.
			# The brain's other exports stay authored on onnx_brain.tscn.
			if ctrl is OnnxBrain:
				var agent: AgentOnnx = AgentOnnx.instance()
				if agent and agent.model_path != "":
					ctrl.model_path = agent.model_path
			add_child(ctrl)
			controller = ctrl

	# -- Instantiate character rig --
	if character_rig:
		var existing := get_node_or_null("CharacterRig")
		if existing and existing.scene_file_path == character_rig.resource_path:
			skin = existing as CharacterRig
		else:
			if existing:
				existing.name = "CharacterRig_old"
				existing.queue_free()
			var rig: Node = character_rig.instantiate()
			rig.name = "CharacterRig"
			add_child(rig)
			skin = rig as CharacterRig

		var mesh_node: Node = _find_mesh_node(skin)
		if mesh_node:
			var root_path := NodePath("../CharacterRig/" + mesh_node.name)
			$AnimationPlayer.root_node = root_path
			$AnimationTree.root_node = root_path
			$AnimationTree.active = false
			$AnimationTree.active = true
			skin.setup_animation($AnimationPlayer, $AnimationTree)

	# -- Camera setup [GAME] --
	if camera_pivot:
		_target_yaw = camera_pivot.rotation.y
		_target_pitch = camera_pivot.rotation.x
		_target_zoom = camera_pivot.spring_length
		if controller and not controller is HumanController:
			$CameraPivot/Camera3D.current = false
		if controller and controller is RLTrainingController:
			$CameraPivot/Camera3D.current = (arena and arena.get("arena_index") == 0)

	# -- Finalize combat setup (after rig is in place) --
	if combat:
		combat.setup_combat()

	# -- Camera sensor [TRAINING] --
	if camera_sensor:
		if controller and controller.has_method("get_obs"):
			camera_sensor.get_node("Control").visible = false
			camera_sensor.get_node("SubViewport").render_target_update_mode = SubViewport.UPDATE_ALWAYS
			controller.set("camera_sensor", camera_sensor)
			var gm := get_node_or_null("../../GameManager") as GameManager
			if gm:
				controller.set("game_manager", gm)
		else:
			camera_sensor.queue_free()
			camera_sensor = null

	# Wire combat death to GameManager
	if combat:
		combat.died.connect(_on_combat_death)

	if skin:
		skin.rotation.y = camera_pivot.rotation.y


func _input(event: InputEvent) -> void:
	if event is InputEventMouseButton and camera_pivot:
		if event.button_index == MOUSE_BUTTON_WHEEL_UP:
			_target_zoom = maxf(_target_zoom - zoom_speed * 0.5, zoom_min)
		elif event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			_target_zoom = minf(_target_zoom + zoom_speed * 0.5, zoom_max)


## Main loop: read the controller's action, then move / jump / fight. NPCs get
## their decision from hardcoded_brain (which also sets their velocity) but run
## the same combat path as everyone else.
func _physics_process(delta: float) -> void:
	# Kill plane — for the LIVING only. A corpse's collision is switched off in
	# die(), so it can sink out of the world; reviving it here would respawn a dead
	# fighter and burn another team life every time (lives went negative).
	# Falling out of the map is a DEATH, not a free teleport: the team pays a
	# life, opponents get the kill, and the normal respawn / episode-end path runs
	# (a free reset_to_spawn would make walking off the edge cost nothing).
	if is_alive and (global_position.y < -50.0 or not is_finite(global_position.y)):
		_on_fell_out_of_map()

	if not is_finite(velocity.x) or not is_finite(velocity.y) or not is_finite(velocity.z):
		velocity = Vector3.ZERO

	if not controller:
		return

	# Dead — NPCs still tick (death animation); everyone just slides
	if not is_alive:
		# Dead: fall under gravity, no control.
		if not is_on_floor():
			velocity.y -= ProjectSettings.get_setting("physics/3d/default_gravity") * delta
		move_and_slide()
		return

	# Punch backstep: once the punch move stops being current, a short window
	# of forced backpedal starts (net-zero punch, see PUNCH_RECOIL_WINDOW).
	# Dead fighters skip everything above, so the backstep never fires on a
	# fatal trade. The window is ticked in _move() (player path) and in the
	# NPC branch — with the real backpedal movement/animation each side.
	if _punch_recoil_pending and combat and (not combat.current_move
			or combat.current_move.move_name != "punch"):
		_punch_recoil_pending = false
		_punch_recoil_left = PUNCH_RECOIL_WINDOW

	# Sync camera sensor
	if camera_sensor and camera_pivot:
		camera_sensor.global_transform = $CameraPivot/Camera3D.global_transform

	var obs := _build_observation()
	var action: EntityAction
	if controller.has_method("get_entity_action"):
		action = controller.get_entity_action(obs)
	else:
		action = controller.get_action(obs)

	_update_camera(action, delta)

	# NPC combat path. Movement differs by controller contract: HardcodedBrain
	# writes the entity's velocity itself; any other NPC controller (OnnxBrain)
	# returns movement in the action and needs the same _move() application the
	# student fighter uses. The combat below is shared with every fighter.
	if is_npc and combat and combat.is_npc:
		var brain_drives_velocity: bool = controller is HardcodedBrain
		if not brain_drives_velocity:
			# Action-driven NPC controller (onnx): _move() also owns knockback
			# decay and the punch-backstep window for this entity.
			_move(action, delta)
		# Unstuck hops: _jump() is the SHARED path — it applies the brain's jump
		# request when grounded, with the same tuned jump/fall gravity the player
		# uses. A manual project-gravity line (9.8) would give the NPC's jump a
		# ~6.4 m apex — an unstuck hop could clear walls it was only meant to bump
		# against.
		_jump(action, delta)
		_abilities(action)
		if brain_drives_velocity:
			# Punch knockback (HardcodedBrain-driven NPCs): _move() never runs
			# and the brain has already rewritten XZ velocity this tick — decay
			# AFTER it, overriding the brain while the window is active
			# (symmetric with _move()'s guard). Action-driven NPC controllers
			# already tick both effects inside _move() and must not tick them
			# twice.
			_tick_knockback(delta)
			# Punch backstep (hardcoded-brain side): same window, same distance
			# as the player's backpedal — written after the brain so it owns the
			# tick. The blend update below reads the velocity, so the backward
			# anim plays too.
			if _punch_recoil_left > 0.0:
				_punch_recoil_left -= delta
				if skin:
					var back_dir: Vector3 = skin.global_transform.basis.z
					back_dir.y = 0.0
					if back_dir.length_squared() > 0.001:
						back_dir = back_dir.normalized() * back_speed
						velocity.x = back_dir.x
						velocity.z = back_dir.z
		if combat:
			combat.update_move(delta)
		_update_npc_blend(delta)
	else:
		_move(action, delta)
		_jump(action, delta)
		_abilities(action)
		# Tick the combat-move clock unconditionally. _abilities() early-returns
		# when there is no skin, which must not be able to stall the clock.
		if combat:
			combat.update_move(delta)

	move_and_slide()


## Drive an NPC's locomotion blend from its velocity, so it animates while chasing.
func _update_npc_blend(delta: float) -> void:
	# Set locomotion blend position from velocity so NPCs animate correctly
	if not skin or not animation_tree:
		return
	if combat and combat.is_npc:
		if combat.current_move and combat.current_move.move_name == "idle":
			var vel_2d: Vector2 = Vector2(velocity.x, velocity.z)
			if vel_2d.length() > 0.1:
				skin.set_move_state("Locomotion")
				vel_2d = vel_2d.normalized()
				var facing_forward := Vector2(-sin(skin.rotation.y), -cos(skin.rotation.y))
				var facing_right := Vector2(cos(skin.rotation.y), -sin(skin.rotation.y))
				var local_blend := Vector2(vel_2d.dot(facing_right), vel_2d.dot(facing_forward))
				var current_blend: Vector2 = animation_tree.get("parameters/MoveStateMachine/Locomotion/blend_position")
				var smooth_blend: Vector2 = current_blend.lerp(local_blend, blend_smooth * delta)
				animation_tree.set("parameters/MoveStateMachine/Locomotion/blend_position", smooth_blend)
			else:
				# Stopped — switch to idle (Locomotion blend space has no idle point!)
				skin.set_move_state("Idle_A")
		else:
			# Not chasing — snap to idle
			animation_tree.set("parameters/MoveStateMachine/Locomotion/blend_position", Vector2.ZERO)
			skin.set_move_state("Idle_A")


## Everything the controller is allowed to "see" this frame.
func _build_observation() -> EntityObservation:
	var obs := EntityObservation.new()
	obs.position = global_position
	obs.velocity = velocity
	obs.is_on_floor = is_on_floor()
	obs.weapon_active = weapon_active
	obs.is_busy = skin.is_busy() if skin else false
	# Camera-relative forward direction in XZ plane.
	# WORLD yaw, not pivot-local: the entity's own rotation.y is randomized at spawn
	# and every respawn, and the pivot is a child of the entity — using only the
	# pivot's local yaw would point the movement compass a random direction relative
	# to the view. The view camera and the obs sensor both use the pivot's GLOBAL
	# frame, so the compass must too. Same reasoning in _move().
	var cam_yaw: float = (rotation.y + camera_pivot.rotation.y) if camera_pivot else rotation.y
	obs.facing_direction = Vector2(-sin(cam_yaw), -cos(cam_yaw))
	return obs


## Smoothly move the camera toward the rotation/zoom the controller asked for.
func _update_camera(action: EntityAction, delta: float) -> void:
	if not camera_pivot:
		return

	# Mouse / gamepad rotates the camera target
	_target_yaw -= action.camera_rotation.x
	_target_pitch -= action.camera_rotation.y
	_target_pitch = clampf(_target_pitch, pitch_min, pitch_max)

	# A HardcodedBrain-driven student seat has nobody steering the camera —
	# instead the pivot tracks the direction to the enemy (the same direction
	# the brain chases), so the opponent stays centered and the view never
	# swings with the fighter's footwork facing.
	if _camera_facing_disabled() and skin:
		_target_yaw = _spectator_fight_yaw()

	# Smooth all three axes consistently
	camera_pivot.rotation.y = lerp_angle(camera_pivot.rotation.y, _target_yaw, camera_smooth * delta)
	camera_pivot.rotation.x = lerpf(camera_pivot.rotation.x, _target_pitch, camera_smooth * delta)
	camera_pivot.spring_length = lerpf(camera_pivot.spring_length, _target_zoom, 6.0 * delta)


## Episode start: realign the view with the entity's facing. The view is a
## COMPOSITE — every consumer (obs sensor, movement compass) reads
## entity.rotation.y + camera_pivot.rotation.y — and the pivot half carries its
## orbit ACROSS episodes (nothing else resets it), so without this the pixels
## at spawn would look along (spawn_facing + stale_orbit_yaw): any
## spawn-facing design would be silently rotated by leftover camera
## state. Zeroing pivot + target makes the view track the entity's facing
## exactly at episode start; turn actions then orbit from there as usual.
func reset_view_to_facing() -> void:
	if camera_pivot:
		camera_pivot.rotation.y = 0.0
		_target_yaw = 0.0


## True while a move that roots the character (e.g. kick) is active.
func _movement_locked() -> bool:
	return combat and combat.current_move and combat.current_move.locks_movement


## Apply the controller's movement (camera-relative) with smooth acceleration.
## Moves that set `locks_movement` (kick, punch, stagger) root the character here.
func _move(action: EntityAction, delta: float) -> void:
	# Knockback window: the controller urge is disabled — the punch velocity
	# decays here instead. Harmless if the window overlaps the punch stun's end:
	# the stun (1-5 s) always outlasts the window.
	if _tick_knockback(delta):
		return
	var movement_input: Vector2 = action.movement
	# Punch backstep window: the controller's movement input is replaced by a
	# synthetic BACKWARD input — the fighter backpedals through the ordinary
	# movement code, so the backward walk animation plays and back_speed
	# applies. Everything else (attacks, blocks, jumps) stays controller-owned.
	if _punch_recoil_left > 0.0:
		_punch_recoil_left -= delta
		movement_input = Vector2(0.0, 1.0)
	var vel_2d := Vector2(velocity.x, velocity.z)

	# Rooted moves (kick/punch) freeze translation but still allow a slow
	# turn (capped at 40 deg/s) so the character isn't stiff mid-animation.
	if _movement_locked():
		vel_2d = vel_2d.move_toward(Vector2.ZERO, base_speed * 4.0 * delta)
		velocity.x = vel_2d.x
		velocity.z = vel_2d.y
		if skin and camera_pivot and not _camera_facing_disabled():
			smooth_face_toward(camera_pivot.rotation.y, delta, 40.0)
		return

	if movement_input != Vector2.ZERO:
		# Camera-relative movement (Godot cameras look along -Z). WORLD yaw — entity
		# rotation + pivot local yaw — for the same reason as _build_observation():
		# the compass must match what the view/obs camera (a child of the pivot)
		# actually shows.
		var cam_yaw: float = (rotation.y + camera_pivot.rotation.y) if camera_pivot else rotation.y
		var forward := Vector2(-sin(cam_yaw), -cos(cam_yaw))
		var right := Vector2(cos(cam_yaw), -sin(cam_yaw))

		var move_dir: Vector2
		var move_type: String = "run"

		# Y-priority classification: any W/S input types the whole move as
		# run/back. Forward diagonals blend ±30° at FULL speed (never
		# strafe-priced); backward diagonals discard the lateral component;
		# only pure-lateral input pays strafe_speed. Human-play implication:
		# holding W while sidestepping reads as full speed. Training is
		# unaffected (discrete action space: pure axes only).
		if movement_input.y < 0.0:
			# Forward (W = negative Y in get_vector)
			var angle: float = 0.0
			if movement_input.x > 0.0:
				angle = deg_to_rad(diagonal_angle)
			elif movement_input.x < 0.0:
				angle = deg_to_rad(-diagonal_angle)
			move_dir = forward.rotated(angle)
			move_type = "run"
		elif movement_input.y > 0.0:
			# Backward (S = positive Y in get_vector)
			move_dir = -forward
			move_type = "back"
		else:
			# Strafe only — move sideways, keep facing
			move_dir = right * movement_input.x
			move_type = "strafe"

		# Speed by movement type: run > strafe (0.75 x) > back (0.65 x) — the
		# per-direction nerfs (see the @export values above).
		var speed: float
		match move_type:
			"run":
				speed = run_speed if action.run else base_speed
			"back":
				speed = back_speed
			"strafe":
				speed = strafe_speed
		if action.block:
			speed = minf(speed, defend_speed)
		var target_velocity: Vector2 = move_dir * speed * speed_modifier * speed_multiplier
		vel_2d = vel_2d.move_toward(target_velocity, acceleration * delta)
		velocity.x = vel_2d.x
		velocity.z = vel_2d.y

		# Drive BlendSpace2D with movement input (lerped for smooth crossfades)
		# Only update locomotion if not in a combat move
		if skin and animation_tree and (not combat or not combat.current_move or combat.current_move.move_name == "idle"):
			skin.set_move_state("Locomotion")
			var current_blend: Vector2 = animation_tree.get("parameters/MoveStateMachine/Locomotion/blend_position")
			var smooth_blend: Vector2 = current_blend.lerp(movement_input, blend_smooth * delta)
			animation_tree.set("parameters/MoveStateMachine/Locomotion/blend_position", smooth_blend)
	else:
		vel_2d = vel_2d.move_toward(Vector2.ZERO, base_speed * 4.0 * delta)
		velocity.x = vel_2d.x
		velocity.z = vel_2d.y
		# Only set idle animation if not in a combat move
		if skin and (not combat or not combat.current_move or combat.current_move.move_name == "idle"):
			skin.set_move_state("Idle_A")

	# Always face where the camera looks, but capped at max_turn_rate
	if skin and camera_pivot and not _camera_facing_disabled():
		smooth_face_toward(camera_pivot.rotation.y, delta)


## Jump on request (when grounded), then apply gravity. Locked moves can't jump.
func _jump(action: EntityAction, delta: float) -> void:
	if is_on_floor():
		if action.jump and not _movement_locked():
			# Jump price: 50% of max stamina per jump; a jump you can't afford costs
			# the exhausted stun instead. Keeps jumps usable for traversal while
			# closing free i-frame hopping through attacks. Symmetric for player and
			# NPC (the NPC's unstuck hops pay too and recover via NpcResources regen).
			if combat and not combat.spend_jump_stamina():
				if combat.current_move and combat.current_move.move_name not in ["exhausted", "death"]:
					combat.switch_move("exhausted")
				return
			velocity.y = -jump_velocity
	else:
		if skin:
			skin.set_move_state("Jump_Full_Short")

	var gravity: float = jump_gravity if velocity.y > 0.0 else fall_gravity
	velocity.y -= gravity * delta


## Turn the controller's action into combat moves and retire finished ones. This is
## the shared combat entry point for every fighter (human, agent and NPC).
func _abilities(action: EntityAction) -> void:
	if not skin:
		return

	# Combat move system — check relevance and transition
	if combat and combat.current_move:
		var relevance: String = combat.current_move.check_relevance()
		if relevance != "okay":
			combat.switch_move(relevance)

	# Attack — trigger longsword_1 move
	if action.attack:
		if combat and combat.current_move and combat.current_move.move_name == "idle":
			combat.switch_move("longsword_1")

	# Kick — trigger kick move (kept for later, currently ignored)
	if action.kick:
		if combat and combat.current_move and combat.current_move.move_name == "idle":
			combat.switch_move("kick")

	# Punch — trigger punch move (unarmed attack, long reach)
	if action.punch:
		if combat and combat.current_move and combat.current_move.move_name == "idle":
			combat.switch_move("punch")
			# Punch lunge: lean INTO the swing from its first frame (the windup is
			# the "slightly before"). Reuses the knockback override window so the
			# impulse survives both fighter paths (the brain's velocity rewrite /
			# the punch's movement lock). DIRECTION: the SKIN's facing, never the
			# entity node's — the transform-stack invariant: the entity node's yaw
			# stays 0 and the skin child carries the world facing, so the node's
			# -Z is a fixed world direction (lunging along it would shove the
			# fighter in a world-fixed direction regardless of where it faces).
			var lunge_fwd: Vector3
			if skin:
				lunge_fwd = -skin.global_transform.basis.z
			else:
				lunge_fwd = -global_transform.basis.z
			lunge_fwd.y = 0.0
			if lunge_fwd.length_squared() > 0.001:
				start_knockback(lunge_fwd.normalized(), PUNCH_LUNGE_SPEED)
				# Schedule the auto backstep: fires when the punch move stops
				# being current (its natural end OR a trade into stagger — the
				# stagger's own movement root absorbs the backstep there).
				_punch_recoil_pending = true

	# Block
	if action.block != _defending:
		_defending = action.block
		if _defending:
			if combat and combat.current_move and combat.current_move.move_name == "idle":
				combat.switch_move("block")
		else:
			if combat and combat.current_move and combat.current_move.move_name in ["block", "block_reaction"]:
				skin.defend(false)
				combat.switch_move("idle")
	# Re-engage block after block_reaction finishes
	if _defending and combat and combat.current_move and combat.current_move.move_name == "idle":
		combat.switch_move("block")


## Tween movement to a stop then back to normal (used by the flinch reaction).
func _stop_movement(start_duration: float, end_duration: float) -> void:
	if _stop_tween and _stop_tween.is_valid():
		_stop_tween.kill()
	_stop_tween = create_tween()
	_stop_tween.tween_property(self, "speed_modifier", 0.0, start_duration)
	_stop_tween.tween_property(self, "speed_modifier", 1.0, end_duration)


## The camera-followed (student seat) fighter faces where its camera looks —
## the contract for Human / RL / ONNX, which all steer that camera themselves.
## A HardcodedBrain on that seat computes world-space facing toward its
## target instead (the same path every scripted NPC uses); the camera-yank in
## _move() would fight and override it every tick, so it is disabled here.
func _camera_facing_disabled() -> bool:
	return controller is HardcodedBrain


## Spectator aim for the HardcodedBrain-driven student seat: the pivot tracks
## the direction from this fighter to its nearest living opponent — the same
## direction the brain chases — so the enemy stays centered on screen. This
## axis does not swing with the fighter's footwork facing (shuffle steps face
## tangentially), which a skin-following camera would chase. Expressed in the
## pivot's entity-local yaw frame. Falls back to the skin's yaw while no
## opponent is alive.
func _spectator_fight_yaw() -> float:
	var npcs: Node = get_node_or_null("../../Entities/Npcs")
	if npcs:
		var best: Entity = null
		var best_d: float = INF
		for child in npcs.get_children():
			var e := child as Entity
			if e != null and e.is_alive:
				var d: float = global_position.distance_squared_to(e.global_position)
				if d < best_d:
					best = e
					best_d = d
		if best != null:
			var to_e: Vector3 = best.global_position - global_position
			to_e.y = 0.0
			if to_e.length() > 0.0001:
				return atan2(-to_e.x, -to_e.z) - rotation.y
	if skin:
		return skin.rotation.y
	return 0.0


## Smoothly rotate the character rig toward a target yaw angle.
## Used by both player (via camera) and enemies (via AI).
## Pass a positive turn_rate to override max_turn_rate for one call
## (e.g. root moves cap the turn to 40 deg/s).
func smooth_face_toward(target_yaw: float, delta: float, turn_rate: float = -1.0) -> void:
	if not skin:
		return
	if turn_rate < 0.0:
		turn_rate = max_turn_rate
	var diff: float = wrapf(target_yaw - skin.rotation.y, -PI, PI)
	var max_step: float = deg_to_rad(turn_rate) * delta
	skin.rotation.y += clampf(diff, -max_step, max_step)
	# DEBUG: don't remove, just comment out
#	print("[TURN] target=%.1f skin=%.1f diff=%.1f max_step=%.3f rate=%d" % [rad_to_deg(target_yaw), rad_to_deg(skin.rotation.y), rad_to_deg(diff), rad_to_deg(max_step), max_turn_rate])


## Find the .glb mesh node (the one with Skeleton3D) inside a rig.
func _find_mesh_node(rig: Node) -> Node:
	for child in rig.get_children():
		if child.get_node_or_null("Rig_Medium/Skeleton3D"):
			return child
	return null


## Flinch reaction: play the hit animation and briefly slow the character.
func hit() -> void:
	if skin:
		skin.hit()
	_stop_movement(0.3, 0.5)


## Death sequence: stop control, disable the hurtbox and play the death animation.
## Every fighter uses this one path.
func die() -> void:
	# Note: is_alive may already be false (set by lose_health before died signal)
	if _dying:
		return
	_dying = true
	velocity = Vector3.ZERO  # a corpse must not keep sliding/falling
	if combat:
		combat.is_alive = false
		# Disable hurtbox so dead player can't be hit again
		if combat.hurtbox:
			combat.hurtbox.set_deferred("monitoring", false)
			combat.hurtbox.set_deferred("monitorable", false)
	# Take the body out of the physics world right away. The mesh is hidden when the
	# death animation ends, but the body's collision stayed live — so every corpse
	# became an invisible wall in the arena for the rest of the episode.
	collision_layer = 0
	collision_mask = 0
	_enable_collision_shapes(self, false)
	# End the in-flight move NOW: a fighter killed mid-swing would otherwise leave
	# its weapon's is_attacking flag stuck ON — a corpse could land one posthumous
	# hit, and its move state would freeze mid-attack for the whole episode.
	# switch_move runs the exit chain, which cleanly closes the weapon window.
	if combat and combat.current_move and combat.current_move.move_name != "death":
		combat.switch_move("death")
	# A fighter that dies mid-block never sees the release edge that clears the
	# block state (the action handler below), so clear it here: the corpse drops
	# the shield pose, and the flag can't leak into the next episode's
	# auto-re-engage (see the block re-engage branch in apply_action).
	if _defending:
		_defending = false
		if skin and skin.has_method("defend"):
			skin.defend(false)
	# The death MOVE's enter (switch_move above) plays Death_A through
	# play_animation's death branch exactly once — skin.play_death plus the
	# one-shot _on_death_finished connect. A direct play here would request it a
	# second time (duplicate-signal error), so it is only the no-combat fallback.
	if not combat:
		play_animation("Death_A")


## Combat component reported a death — tell GameManager, then run the death path.
func _on_combat_death() -> void:
	# Notify GameManager
	var gm: GameManager = _find_game_manager()
	if gm:
		var killer: Entity = _find_last_attacker()
		gm.on_entity_killed(self, killer if killer else self)
	die()

## Fell below the kill plane: a fall is a lost life, not a free teleport. Routed
## through the standard death pipeline so it costs exactly what a combat death
## costs: team life -1, opponents get the kill, respawn if the team still has
## lives, episode end if not.
func _on_fell_out_of_map() -> void:
	var gm: GameManager = _find_game_manager()
	if gm:
		# Count the fall BEFORE the standard pipeline — no reward consequences, the
		# counter is controllers-only.
		gm.on_entity_fell(self)
		# Environmental death: killer = self. Kill attribution is deliberately
		# killer-independent (see GameManager.on_entity_killed), so this only
		# decides what the entity_died signal carries.
		gm.on_entity_killed(self, self)
	die()## Walk up the tree to find this arena's GameManager (rewards + death reporting).
func _find_game_manager() -> GameManager:
	var parent: Node = get_parent()
	while parent:
		var gm: GameManager = parent.get_node_or_null("GameManager") as GameManager
		if gm:
			return gm
		parent = parent.get_parent()
	return null


## Nearest other fighter — a best guess at "who killed me" for the kill reward.
func _find_last_attacker() -> Entity:
	# Find the nearest enemy entity as the presumed killer
	var nearest: Entity
	var nearest_dist: float = INF
	for node in get_tree().get_nodes_in_group("entities"):
		if node == self or not node is Entity:
			continue
		var other: Entity = node as Entity
		var dist: float = global_position.distance_to(other.global_position)
		if dist < nearest_dist:
			nearest_dist = dist
			nearest = other
	return nearest


## -- Combat proxy methods (used by AI queries) --

## True while this fighter's weapon can deal damage.
func is_attacking() -> bool:
	if combat:
		return combat.is_attacking()
	return false


## Reach of the active attack in metres.
func current_attack_radius() -> float:
	if combat:
		return combat.current_attack_radius()
	return 0.0


## Health as a 0–1 fraction.
func hp_percentage() -> float:
	if combat:
		return combat.hp_percentage()
	return 1.0


## Take a weapon hit: pass it to the combat component, then route the RL rewards
## (damage dealt/taken, new stun). Reward attribution ignores who the killer was —
## see GameManager.
func react_on_hit(hit_data: HitData) -> void:
	# Snapshot health before the combat pass so the player's damage reward only
	# fires on real HP loss (blocks via stamina, i-frames, etc. deal none).
	var health_before: float = _get_combat_health()
	# Snapshot stun state so a force-stun only rewards on a NEW stagger
	# (re-hitting an already-stunned enemy applies damage but no new stun).
	var was_stunned: bool = combat.is_stunned() if combat else false
	if combat:
		combat.react_on_hit(hit_data)
	# Playtest print (gated to human play, like every reward log): the graded-hit
	# story in one line — the WOULD-BE damage, the negation flags, and the ACTUAL HP
	# delta. Showing the would-be damage for perfect perfect blocks/blocks (where NO HP is
	# lost) is deliberate: the combat itself never loses HP there.
	# The two raw angles behind t — facings apart (orientation) and aim
	# off-target (position-dependent leg) — expose the grade's inputs
	# directly: behind + looking away shows ~90° aim-off with a collapsed t;
	# an honest backstab shows 0°/0° with t = 1.
	# DAMAGE-ONLY: negated hits (blocks/perfect blocks, no HP lost) stay
	# silent — playtesting wants to see only hits that actually did damage.
	var actual_lost: float = maxf(0.0, health_before - _get_combat_health())
	if is_reward_logging() and hit_data.alignment >= 0.0 and actual_lost > 0.0:
		var attacker_name: String = hit_data.weapon.holder.name if hit_data.weapon and hit_data.weapon.holder else "?"
		var crit_tag: String = " CRIT deep-rear x6" if hit_data.is_crit else ""
		var facing_deg: int = int(round(rad_to_deg(acos(clampf(hit_data.facing_dot, -1.0, 1.0)))))
		var aim_deg: int = int(round(rad_to_deg(acos(clampf(hit_data.aim, -1.0, 1.0)))))
		print("[HIT] %s: %.0f dmg from %s (t=%.2f | facings %d° apart, aim %d° off-target)%s | HP lost: %.1f" % [
			name, hit_data.damage, attacker_name, hit_data.alignment, facing_deg, aim_deg, crit_tag, actual_lost])
	## Score [TELEMETRY — not a reward]: credit the attacker's team for the HP that
	## was actually removed. Using the clamped HP delta rather than `hit_data.damage`
	## is what makes an overkill — the backstab's flat 999 — credit only the HP the
	## victim had left, so it can never out-score a normal kill.
	var victim_max_hp: float = _get_combat_max_health()
	if combat and hit_data.weapon and victim_max_hp > 0.0:
		var hp_before_clamped: float = clampf(health_before, 0.0, victim_max_hp)
		var hp_after_clamped: float = clampf(_get_combat_health(), 0.0, victim_max_hp)
		var hp_lost: float = maxf(0.0, hp_before_clamped - hp_after_clamped)
		var attacker: Entity = hit_data.weapon.holder as Entity
		if hp_lost > 0.0 and attacker:
			var gm_score: GameManager = _find_game_manager()
			if gm_score:
				gm_score.on_damage_dealt(attacker, self, hp_lost, victim_max_hp)
		## RL event: a real attack (damage > 0) that removed zero HP while the combat
		## move is a block state = ABSORBED BY AN ACTIVE BLOCK. Stamina/i-frames also
		## lose no HP, but their move is not a block state — the move-name test is what
		## separates the two. Routed for EVERY defender: the agent's catches pay the
		## block once-pays and count fire_taken; an NPC's absorb counts the ATTACKER's
		## stabs_blocked (course telemetry). The reward/once-pay side is sorted by
		## GameManager — NPC controllers have no reward methods and no-op.
		if hit_data.damage > 0.0 and hp_lost == 0.0:
			if combat.current_move and combat.current_move.move_name in ["block", "block_reaction"]:
				var gm_block: GameManager = _find_game_manager()
				if gm_block:
					gm_block.on_block_success(self, hit_data.weapon.holder as Entity)
		## Blocked-attacker penalty: whoever swings into an active block eats a flinch
		## — the standard "staggered" hit reaction (0.6 s, locks movement, NO HP loss)
		## — instead of dropping straight back to idle and re-attacking immediately.
		## Symmetric by design: agent and NPC both pay it. The perfect block reuses
		## this exact hook with a longer duration (below).
		if hit_data.damage > 0.0 and hp_lost == 0.0:
			if combat.current_move and combat.current_move.move_name in ["block", "block_reaction"]:
				var blocked_attacker: Entity = hit_data.weapon.holder as Entity
				if blocked_attacker and blocked_attacker.combat \
						and blocked_attacker.combat.current_move \
						and blocked_attacker.combat.current_move.move_name != "exhausted":
					var stag: Move = blocked_attacker.combat.player_moves.get("staggered")
					if stag and not stag.has_meta("base_duration"):
						stag.set_meta("base_duration", stag.duration)
					if hit_data.was_perfect_blocked:
						## Perfect block: the caught attacker eats a REAL stun, not
						## the 0.6 s flinch. NPC attacker: the course's counter-stun
						## ramp (DifficultyConfig.npc_counter_stun — 10 s at L1
						## tapering to 2.5 s at L15). Agent/human attacker: flat
						## 2.5 s at every level — the learner's own
						## stun is decoupled from the ramp so no early level can
						## stun-lock it. The catch's edge over the crush is the
						## clean negate + the stamina refund, not a longer stun.
						## Stun-pose like the punch. The duration is
						## set EXPLICITLY in both branches (never left sticky — the
						## shared-move discipline from Move.react_on_hit, see the
						## meta comment there).
						var counter_stun: float = 2.5
						if blocked_attacker.is_npc:
							var gm_cfg: Node = _find_game_manager()
							var arena_cfg: Node = gm_cfg.get_parent() if gm_cfg != null else null
							if arena_cfg != null and arena_cfg.has_method("get_current_difficulty"):
								var diff_cfg: DifficultyConfig = arena_cfg.call("get_current_difficulty") as DifficultyConfig
								if diff_cfg != null:
									counter_stun = diff_cfg.npc_counter_stun
						if stag:
							stag.duration = counter_stun
							if stag.has_method("request_stun_pose"):
								stag.request_stun_pose(true)
						var gm_pblock: GameManager = _find_game_manager()
						if gm_pblock:
							gm_pblock.on_perfect_block_success(self, blocked_attacker)
							# The perfect-blocked attacker's stun is reason-independent: it
							# takes the stunned_taken path too (routes to its
							# controller; NPC → no-op).
							gm_pblock.on_entity_stunned(blocked_attacker)
					elif stag:
						## Ordinary block: restore the base flinch so a perfect block's 5 s
						## can never leak into a later plain flinch.
						stag.duration = float(stag.get_meta("base_duration"))
						if stag.has_method("request_stun_pose"):
							stag.request_stun_pose(false)
					blocked_attacker.combat.current_move.try_force_move(
						"staggered", blocked_attacker.combat.player_moves)
	## RL rewards: damage events → routed through GameManager to the player
	if hit_data.damage > 0.0:
		last_hit_crit = hit_data.is_crit  # feeds the deadly_backstab gate (see the var's comment)
		var gm: GameManager = _find_game_manager()
		if gm:
			if is_npc:
				# The DENSE hit reward is STAB income: a landed punch pays
				# nothing dense — routing it here would turn the punch's 1 chip damage
				# into a full +dense faucet at 1/20th of the stab's price (punch
				# spam would out-earn stabbing). Instead a landed punch routes the
				# first_punch once-pay bridge (first landed punch vs ANY NPC,
				# dummies included). Stabs pass the would-be-lost HP (clamped to what
				# the victim actually had) and the hit's ALIGNMENT t to GameManager
				# (see on_enemy_hit_dense).
				if not hit_data.is_punch:
					var hp_lost_dense: float = clampf(health_before - _get_combat_health(), 0.0, victim_max_hp)
					gm.on_enemy_hit_dense(self, hp_lost_dense, victim_max_hp, hit_data.alignment)
				else:
					gm.on_punch_landed(self)
			elif hit_data.is_punch:
				# Receiving a punch pays the flat punch_taken price ONLY:
				# the stab's hit-taken ledger does not apply to the punch's
				# minimal chip — the event cost IS the punch's full reward price
				# (plus the 1 HP the combat pass already removed above).
				gm.on_punch_taken(self)
			else:
				var health_after: float = _get_combat_health()
				if health_after >= 0.0 and health_after < health_before:
					# Hit-taken is damage-proportional — pass the HP fraction lost so
					# GameManager prices it linearly (see its comment).
					var hp_frac_lost: float = clampf(health_before - health_after, 0.0, victim_max_hp) / victim_max_hp
					gm.on_player_damaged(self, hit_data.is_crit, hp_frac_lost)
	## RL rewards: a force-stun (punch) that newly staggered this NPC
	## rewards the player — teaches crowd control, not just damage.
	if is_npc and combat and hit_data.stagger_duration > 0.0 \
			and not was_stunned and combat.is_stunned():
		var gm_stun: GameManager = _find_game_manager()
		if gm_stun:
			gm_stun.on_enemy_stunned(self)  # the setup event — value is mediated (see the dict)
	## The agent-side MIRROR: the agent itself was newly force-stunned by a
	## landed punch (stagger_duration > 0 — the 1.0 s opener on a non-blocking
	## victim, the 5.0 crush through a held stance). Routes stunned_taken,
	## reason-independent (exhaustion routes via on_entity_exhausted, the perfect block
	## counter-stun via the blocked-attacker hook above). NPC victims: no
	## controller → no-op by routing.
	if not is_npc and combat and hit_data.stagger_duration > 0.0 \
			and not was_stunned and combat.is_stunned():
		var gm_stuntaken: GameManager = _find_game_manager()
		if gm_stuntaken:
			gm_stuntaken.on_entity_stunned(self)


## Is combat logging active? Used by the playtest prints (knockback, graded
## hits) so they show exactly when the GameManager's prints do (i.e. outside training).
func is_reward_logging() -> bool:
	var gm: GameManager = _find_game_manager()
	return gm != null and gm.log_rewards_active()


## Called by this entity's move when a hit came from behind (an instant kill). The
## move is what knows — the backstab cone is measured against THIS entity's facing.
## Must run before the 999 lands, because the kill can end the episode, and the
## GameManager hooks ignore events once `_game_over` is set.
func notify_backstab() -> void:
	var gm: GameManager = _find_game_manager()
	if gm:
		gm.on_enemy_backstabbed(self)


## A swing that ended with no hit (missed OR cancelled by a trade). Called from
## CombatComponent.switch_move's miss branch; the reward is agent-only (NPC has no
## controller), stats stay symmetric.
func notify_whiff() -> void:
	var gm: GameManager = _find_game_manager()
	if gm:
		gm.on_attack_missed(self)


## Current HP of this entity's combat resources. NPCs keep theirs in a
## "Resources" child node; the player's lives on the combat component itself.
func _get_combat_health() -> float:
	if not combat:
		return -1.0
	var res: Node = combat.get_node_or_null("Resources")
	if res and "health" in res:
		return res.health
	if "health" in combat:
		return combat.health
	return -1.0


## Max HP of the same pool — the denominator for damage-as-a-fraction scoring.
func _get_combat_max_health() -> float:
	if not combat:
		return 0.0
	var res: Node = combat.get_node_or_null("Resources")
	if res and "max_health" in res:
		return res.max_health
	if "max_health" in combat:
		return combat.max_health
	return 0.0


## HP as a fraction of max (0..1) — used by terminal and telemetry paths that need
## a position-independent health readout.
func hp_fraction() -> float:
	var max_hp: float = _get_combat_max_health()
	if max_hp <= 0.0:
		return 0.0
	return clampf(_get_combat_health() / max_hp, 0.0, 1.0)


## The exhaustion rule just substituted the exhausted move — a self-inflicted stun.
## Count it (controllers only, never a reward).
func notify_exhausted() -> void:
	var gm: GameManager = _find_game_manager()
	if gm:
		gm.on_entity_exhausted(self)


## Flag as dead and emit `died` (no animation) — called by NpcResources when
## an NPC's health hits 0; the normal death path runs from the `died` signal.
func mark_dead() -> void:
	if combat:
		combat.is_alive = false
		combat.died.emit()


## Death animation finished — hide the corpse. (Its collision was already switched
## off in die(); see there.) Guarded on _dying: an episode reset mid-death-anim
## re-shows the skin and re-arms the entity, and this callback can then arrive
## STALE (after the reset) — without the guard it hides a live, freshly reset
## entity for the whole next episode (the "invisible NPC" bug).
func _on_death_finished(_anim_name: StringName) -> void:
	if _dying and skin:
		skin.visible = false


## Route animation playback through the CharacterRig's AnimationTree.
## Maps animation names to the appropriate rig method.
func play_animation(anim_name: String) -> void:
	if not skin:
		return
	
	match anim_name:
		"Melee_1H_Attack_Slice_Horizontal":
			skin.attack()
			skin.attack_toggle(true)
		"Melee_1H_Attack_Chop":
			skin.attack()
			skin.attack_toggle(true)
		"Melee_1H_Attack_Stab":
			skin.attack()
			skin.attack_toggle(true)
		"Melee_1H_Attack_Slice_Diagonal":
			skin.attack()
			skin.attack_toggle(true)
		"Melee_2H_Attack_Slice":
			skin.attack()
			skin.attack_toggle(true)
		"Melee_2H_Attack_Chop":
			skin.attack()
			skin.attack_toggle(true)
		"Melee_Unarmed_Attack_Kick":
			skin.kick()
		"Melee_Unarmed_Attack_Punch_A":
			skin.punch()
		"Melee_Block":
			skin.defend(true)
		"Melee_Block_Hit":
			skin.defend(true)
			skin.block_hit()
		"Hit_B", "Hit_A":
			skin.hit()
		"Skeletons_Idle":
			skin.stun_idle()  # hold the stun animation (exhaustion self-stun)
		"Death_A", "Death_B":
			# Play death via AnimationTree's ExtraOneShot
			if skin and skin.has_method("play_death"):
				skin.play_death(anim_name)
				$AnimationPlayer.animation_finished.connect(_on_death_finished, CONNECT_ONE_SHOT)
		"Idle_A":
			skin.attack_toggle(false)
			skin.set_move_state(anim_name)
		"Running_A":
			skin.set_move_state("Locomotion")
		_:
			skin.set_move_state(anim_name)


## Guard used by the hurtbox: is this fighter currently allowed to deal damage?
func can_deal_damage() -> bool:
	if combat and combat.is_npc:
		return combat.is_attacking()
	return true


## Damage payload for one of our weapon hits (delegated to the active move).
func form_hit_data(weapon: Weapon) -> HitData:
	if combat:
		return combat.form_hit_data(weapon)
	return HitData.blank()


## Respawn at a position and restore full state — used by GameManager between
## episodes and when a player respawns.
func reset_to_spawn(pos: Vector3) -> void:
	global_position = pos
	spawn_position = pos
	velocity = Vector3.ZERO
	_dying = false
	
	# Re-enable AnimationTree (disabled during death animation)
	if animation_tree:
		animation_tree.active = true
	# Re-show skin (hidden after death animation)
	if skin:
		skin.visible = true
	
	# Reset combat state
	if combat:
		combat.health = combat.max_health
		combat.stamina = combat.max_stamina
		combat.is_alive = true
		combat.health_changed.emit(combat.health, combat.max_health)
		combat.stamina_changed.emit(combat.stamina, combat.max_stamina)
		if combat.current_move:
			combat.switch_move("idle")
		# Reset NPC state
		if combat.is_npc:
			var res: Node = combat.get_node_or_null("Resources")
			if res and "health" in res:
				res.health = res.max_health
			# Stamina too — switch_move's affordability check reads this pool,
			# so a fighter that ended the last episode exhausted would start
			# this one instant-exhausting on its first swing.
			if res and "stamina" in res:
				res.stamina = res.max_stamina
			if res and "_dead" in res:
				res._dead = false
		# Re-enable hurtbox
		var hurtbox: Node = combat.get_node_or_null("Hurtbox")
		if hurtbox:
			hurtbox.set_deferred("monitoring", true)
			hurtbox.set_deferred("monitorable", true)
	
	# Re-enable collision
	collision_layer = 1
	collision_mask = 1
	_enable_collision_shapes(self)
	

	# Reset animation to idle
	if skin:
		skin.set_move_state("Idle_A")

	# Clear any held block from the previous episode. A death or timeout while
	# blocking never produces the release edge (the action handler only flips
	# the flag on an input edge), and a leaked _defending makes the block
	# re-engage branch slam the fighter straight back into block at every idle.
	_defending = false
	if skin and skin.has_method("defend"):
		skin.defend(false)

	# Clear the remaining cross-episode state (death and timeout both funnel
	# through here, so this is the one place per-fighter episode state resets):
	# - a forced-move flag set by a hit in the episode's last frames (blocked
	#   attack, crush) would fire its stagger/block_reaction "without reason"
	#   the next time that move is entered;
	# - the rig's attacking flag plus any in-flight one-shot (flinch, stun
	#   pose, block impact) would bleed the old episode's animation into the
	#   spawn;
	# - a punch backstep that was scheduled but never consumed would drift the
	#   fighter off its spawn point.
	if combat:
		for move: Move in combat.player_moves.values():
			move.has_forced_move = false
			move.forced_move = ""
	if skin:
		if skin.has_method("attack_toggle"):
			skin.attack_toggle(false)
		if animation_tree:
			animation_tree.set(
				"parameters/AttackOneShot/request",
				AnimationNodeOneShot.ONE_SHOT_REQUEST_ABORT)
			animation_tree.set(
				"parameters/ExtraOneShot/request",
				AnimationNodeOneShot.ONE_SHOT_REQUEST_ABORT)
	_punch_recoil_pending = false
	_punch_recoil_left = 0.0


## Re-enable every collision shape under `node` (used on respawn).
## Toggle every CollisionShape3D under `node`. Used to remove a corpse from the
## physics world on death, and to put it back on respawn (reset_to_spawn).
func _enable_collision_shapes(node: Node, enabled: bool = true) -> void:
	for child: Node in node.get_children():
		if child is CollisionShape3D:
			child.disabled = not enabled
		_enable_collision_shapes(child, enabled)
