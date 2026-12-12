## [GAME] — NPC decision controller ("hardcoded brain").
##
## Drives one NPC fighter: pick a target, chase it, and attack when in range.
## This is the NPC's *decision* layer. Combat execution (attack timing, stagger,
## death) is the SAME shared system the Human/Agent use — see CombatComponent.
##
class_name HardcodedBrain
extends EntityController

## Chase speed (XZ).
@export var run_speed: float = 6.0

## -- Per-episode capability gates (the variant system) --
## Set per episode by GameManager._apply_npc_variant from the level's variant
## roll (dummy / guard / hunter — see DifficultyConfig). Defaults true so
## editor/test scenes without a curriculum config keep the full NPC behaviour.
## Animations, hurtboxes, knockback and death all keep running in every
## variant — only the DECISIONS are gated.
@export var can_move: bool = true
@export var can_rotate: bool = true
@export var can_attack: bool = true

## Guard activation: a guard STANDS at its spawn until an enemy comes
## within activation_range — then it wakes and chases like a hunter from then
## on. This closes the kite-around-the-statue exploit (an enemy can simply
## stand outside an immobile guard's swing band and stay untouchable):
## once triggered, the guard re-closes every gap itself. GameManager
## enables this gate for the guard variant only; dummies never activate,
## hunters don't need it. 7.0 m, global for every level: with hunters
## capped at 10% of spawns, guards are the
## approaching-player emulator, so they must wake at a distance a player
## would notice you from.
@export var activation_range: float = 7.0
@export var activates_on_proximity: bool = false

## Preferred attack distance, re-randomised in this band after every completed move
## (a smaller re-roll makes the NPC chase back in — the per-frame range check uses
## the CURRENT value, so closing gaps after a low re-roll happens automatically).
## The band's ceiling equals the training agent's 2.5 m stab radius, so no
## stand-off distance sits outside the NPC's engagement band (the
## sword still connects from ~2.78 m, comfortably covering the whole band).
@export var attack_range_min: float = 2.0
@export var attack_range_max: float = 2.5

## Attack cadence, in physics frames (60/s). MACHINE-GUN WITH JITTER:
## the NPC swings again the instant its previous move
## ends, with a 0-0.5 s re-roll offset. The jitter defeats any suppression rhythm
## (an opponent timing its stagger to cancel every 1.6 s windup by 0.2 s)
## while keeping the attack pressure on. Sustained machine-gunning drains 17.5/s
## vs 8/s regen, so the NPC slumps into the 2 s exhaustion stun after ~3 stabs —
## the free windows return automatically (the AGENT cannot machine-gun: same
## stamina math, its own slump punishes spam). First swing keeps NO grace.
@export var attack_cooldown_min: int = 0
@export var attack_cooldown_max: int = 30
@export var first_attack_cooldown: int = 0

## Attack aim offset: a small pre-rotation before/during stabs that matches the
## stab animation's sword angle (the agent LEARNS this on its own; the NPC gets
## it as a fixed value).
## Positive = left turn in Godot's yaw convention; tune the sign/magnitude by
## eye in playtests.
@export var attack_aim_offset_deg: float = 9.0

## --- COURSE: reactive block ---
## While an enemy STAB is winding up within reactive_block_radius, the NPC
## "reads" the attack and raises its stance with reactive_block_chance — ONE
## roll per incoming stab (deduplicated by the move instance). Only STABs are
## read, never punches/kicks: the punch is the stance-crusher and must not be
## pre-blocked (the counter-play would defeat itself). Block entry costs the
## same 10 stamina the agent pays (NpcResources), so a block-happy NPC slumps
## on its own — pressure the blocker and it tires. Set per level by
## GameManager from the difficulty config's npc_block_chance (0 early, up to
## 50% mid-ladder); dummies never block (gated on can_attack).
@export var reactive_block_chance: float = 0.0
@export var reactive_block_radius: float = 4.0
## Frames the stance is held after a successful read. 120 = 2 s: covers the
## stab's full 1.6 s windup-to-landing with margin, and keeps the perfect block window
## (first 0.32 s of block entry) far from the impact — reads early in the
## windup land as PLAIN blocks; only a late roll (NPC was busy, went idle just
## before impact) can catch within the window and read as a perfect block to the agent.
## The hold is frame-driven: action.block stays true until the counter runs
## out, then the blank action releases the stance (block has no self-duration).
@export var reactive_block_hold_frames: int = 120

## READ-PHASE DRIFT: when min >= 0, the read chance is not the
## fixed reactive_block_chance — it re-rolls uniform(min, max) every
## reactive_block_reroll_frames (5 s = readable phases: a sharp reader, then
## a loose one; no fixed percentage prices this NPC). Set per level by
## GameManager from the difficulty config; -1 = fixed mode.
@export var reactive_block_reroll_min: float = -1.0
@export var reactive_block_reroll_max: float = -1.0
@export var reactive_block_reroll_frames: int = 300

## Read-phase drift state: the current phase's chance (-1 = not yet drawn /
## fixed mode) and the frames elapsed toward the next re-roll.
var _read_chance_current: float = -1.0
var _read_reroll_timer: int = 0

## COURSE: share of swings thrown as PUNCHES instead of stabs — deliberately
## low, since punching stuns and is therefore dangerous. Re-rolled every swing, same
## cadence/cooldown/band as the stab. The punch only truly
## stuns a BLOCKING victim (the crush); anyone else just takes the flinch +
## shove — this share is the throttle on how often the agent's stance gets
## crushed.
@export var punch_share: float = 0.15

## ANTI-TURTLE READ (course): when the target is HOLDING a block
## stance inside the swing band, the NPC punches through it (the crush) with
## this chance instead of its normal swing roll — a per-swing coin flip while
## the stance stays up. Set per level by GameManager from the difficulty
## config's npc_punch_on_block_chance (L10 = 50% for easy testing); the lunge
## carries the punch forward onto the stance. This is what punishes
## turtle-blocking and pushes the agent toward well-timed catches.
@export var punch_on_block_chance: float = 0.0

## --- Combat shuffle ---
## At a swing opportunity (cooldown elapsed, target in band) the step is
## offered INSTEAD OF the swing: the threshold is a per-opportunity draw
## from [shuffle_chance_min, shuffle_chance_max] — share of opportunities
## that become a step. A started step is a COMMITMENT — it owns the NPC's
## movement until its full distance completes (a combat move — attack/
## stagger — interrupts it; a stagger pauses and the step resumes after
## recovery). The step always wins over the chase, so long steps are never
## truncated. No new step is offered while one runs.
## Direction is recomputed EVERY frame from the live line to the target:
## lateral steps are TANGENTIAL — the NPC circles the target at its current
## distance while always facing it (fighting footwork, not a straight
## glide); the back-step is RADIAL — the NPC backpedals away while facing
## the target, then the chase closes again once the step completes.
## Duration derives: seconds = shuffle_step_meters / shuffle_speed_mps.
## The pace is deliberately slower than the 6 m/s chase — a fight is
## footwork, not sprinting. Statues never step (dummies never reach the
## attack decision; dormant guards are excluded by can_move_now).
## The step THRESHOLD is a per-opportunity draw from [min, max]:
## the mean is ~30% but it is streaky — sometimes the NPC
## is nearly statue-still between swings, sometimes half its opportunities
## become footwork. No single counter-tempo prices this NPC.
@export var shuffle_chance_min: float = 0.1
@export var shuffle_chance_max: float = 0.5
## 4.5 m: lateral AND back-step distance —
## each step is a 3.75 s commitment at the 1.2 m/s footwork pace.
@export var shuffle_step_meters: float = 4.5
@export var shuffle_speed_mps: float = 1.2

## Shuffle state: the remaining frames of the active step, its kind, and
## measured travel for the playtest evidence prints (planned vs traveled — the
## number that settles cache/feel questions without an eyeball).
var _shuffle_frames_left: int = 0
var _shuffle_is_back: bool = false
var _shuffle_side: int = 1
var _shuffle_prev_pos: Vector3 = Vector3.ZERO
var _shuffle_traveled: float = 0.0

## --- Unstuck hops ---
## An NPC that presses forward but doesn't get anywhere (wedged on the concave
## props, a corner, a corpse pile) frees itself: it keeps the chase velocity
## normally and hops in bursts — jump two times in a row, a pause, then the two
## jumps again — for as long as it tries to move forward but can't.
@export var stuck_check_frames: int = 60  # ~1 s of chasing before judging (shorter windows fire on shallow-angle wall grazes)
@export var stuck_distance: float = 0.1  # less than this displacement = suspected stuck
@export var stuck_ray_length: float = 1.4  # how far ahead to look for blocking geometry
@export var hops_per_burst: int = 2
@export var hop_gap_frames: int = 8  # between the two hops (a hop is airborne)
@export var burst_pause_frames: int = 30  # the wait between bursts

var entity: Entity
var _preferred_range: float = 2.3
var _cooldown: int = 30
var _since_attack: int = 999
var _was_busy: bool = false
var _activated: bool = false  # guard: flipped true the first time the target comes within activation_range
# Unstuck state
var _chase_frames: int = 0
var _stuck_anchor: Vector3 = Vector3.ZERO
var _is_stuck: bool = false
var _hops_left: int = 0
var _hop_timer: int = 0
var _burst_timer: int = 0
# Reactive-block state: the last enemy stab instance we already rolled against
# (one roll per incoming stab) and the remaining stance-hold frames.
var _last_read_attack_id: int = 0
var _block_hold_left: int = 0


func _ready() -> void:
	entity = get_parent() as Entity
	_cooldown = first_attack_cooldown  # 0: the first swing fires the moment the target is in range
	_since_attack = 0

## GameManager's per-episode repositioner calls this (same hook the reward
## controllers use): every episode a guard starts dormant again at its spawn,
## with ALL decision state cleared — a leaked block-hold or stuck-anchor from
## the previous episode would otherwise drive the first seconds "without
## reason" (invisible to telemetry, obvious in a live playtest).
func begin_episode() -> void:
	_activated = false
	_cooldown = first_attack_cooldown
	_since_attack = 0
	_was_busy = false
	_chase_frames = 0
	_stuck_anchor = Vector3.ZERO
	_is_stuck = false
	_hops_left = 0
	_hop_timer = 0
	_burst_timer = 0
	_last_read_attack_id = 0
	_block_hold_left = 0
	# Read-phase drift: force a fresh phase draw on the first decision frame
	# of the episode (the get_action cold-start handles the rest).
	_read_chance_current = -1.0
	_read_reroll_timer = 0
	_shuffle_frames_left = 0
	_shuffle_is_back = false
	_shuffle_side = 1
	_shuffle_traveled = 0.0


## Decide this NPC's movement (and whether to attack) once per physics frame.
## Movement is written straight to the entity's velocity; attacking is requested via
## the action's `attack` flag and executed by the shared move system.
func get_action(_obs: EntityObservation) -> EntityAction:
	var action := EntityAction.new()
	if not entity:
		entity = get_parent() as Entity
	if not entity or not entity.combat:
		return action
	var combat: CombatComponent = entity.combat
	if not combat.is_alive:
		return action
	var target: Entity = _find_target(combat)
	if not target:
		return action

	# READ-PHASE DRIFT: tick even while busy, so phases run in real time.
	# Cold-starts on the first frame after the exports are set (ordering-
	# proof against begin_episode running before GameManager's variant set).
	if reactive_block_reroll_min >= 0.0:
		if _read_chance_current < 0.0 or _read_reroll_timer >= reactive_block_reroll_frames:
			_read_reroll_timer = 0
			_read_chance_current = randf_range(reactive_block_reroll_min, reactive_block_reroll_max)
		else:
			_read_reroll_timer += 1

	var cm: Move = combat.current_move
	var busy: bool = cm != null and cm.move_name != "idle"
	if busy:
		# Attack / stagger / death: stand still (the shared system drives it).
		entity.velocity.x = 0.0
		entity.velocity.z = 0.0
		# Reactive-block HOLD: while the stance is up, keep pressing block each
		# frame; when the hold counter runs out, the blank action releases it
		# (block has no self-duration — the entity's edge-triggered action.block
		# does the exit). block_reaction (the impact anim) keeps the hold alive.
		if cm.move_name in ["block", "block_reaction"]:
			if _block_hold_left > 0:
				_block_hold_left -= 1
				action.block = true
		# Attacks keep tracking the target through the wind-up (aim correction
		# keeps the swing on target);
		# stagger / death do not. Gated on can_rotate: a dummy (no rotation)
		# swings at whatever facing it spawned with. The aim offset pre-rotates
		# the NPC by attack_aim_offset_deg — positive = left in Godot's yaw
		# convention, tune by eye in playtests.
		if cm is AttackMove and can_rotate:
			var to_t: Vector3 = target.global_position - entity.global_position
			to_t.y = 0.0
			var d: Vector3 = to_t.normalized() if to_t.length() > 0.0001 else Vector3.ZERO
			if entity.has_method("smooth_face_toward"):
				entity.smooth_face_toward(atan2(-d.x, -d.z) + deg_to_rad(attack_aim_offset_deg), entity.get_physics_process_delta_time())
		# A held stance tracks too: a stance-holding NPC
		# otherwise FREEZES its facing for the whole hold (~2 s) and gives the
		# target a free walk to its rear — shield up means defending, not statue.
		# The helpless states (stagger/exhausted/death) stay frozen by design.
		elif cm.move_name in ["block", "block_reaction"] and can_rotate:
			var to_b: Vector3 = target.global_position - entity.global_position
			to_b.y = 0.0
			if to_b.length() > 0.0001 and entity.has_method("smooth_face_toward"):
				entity.smooth_face_toward(atan2(-to_b.x, -to_b.z), entity.get_physics_process_delta_time())
		_was_busy = true
		return action

	if _was_busy:
		# A move just ended → start the cooldown + re-roll the range.
		# The stuck anchor is stale after the move → re-judge the chase from zero.
		_since_attack = 0
		_cooldown = randi_range(attack_cooldown_min, attack_cooldown_max)
		_preferred_range = randf_range(attack_range_min, attack_range_max)
		_was_busy = false
		_chase_frames = 0
		_is_stuck = false

	_since_attack += 1

	# XZ distance only — the target's jump height must not inflate the range check.
	var to_target: Vector3 = target.global_position - entity.global_position
	to_target.y = 0.0
	var dist: float = to_target.length()
	var dir: Vector3 = to_target / dist if dist > 0.0001 else Vector3.ZERO

	# Gated on can_move: a dummy or guard never chases — it holds its spawn
	# position and lets the fight come to it (the chase path is also the only
	# route into the unstuck-hop logic, so it stays unreachable for them).
	# Guard activation: dormant until the target crosses activation_range once,
	# then chases like a hunter for the rest of the episode. can_move_now is the
	# movement permission AFTER the activation gate — a dormant guard stands at
	# spawn (only swings if the agent walks into its range band).
	var can_move_now := can_move
	# Guard leash: dormant at spawn until the target crosses activation_range
	# once — the activation CONVERTS the guard into a chaser. The flip must lift
	# BOTH gates: the variant set can_move = false for guards, so clearing the
	# leash alone would leave activated guards as swinging statues.
	if activates_on_proximity:
		if _activated or dist <= activation_range:
			_activated = true
			can_move_now = true
		else:
			can_move_now = false
	if can_move_now and _shuffle_frames_left > 0:
		# An ACTIVE step owns the movement (it wins over the chase, so
		# long steps complete). The
		# direction is recomputed every frame from the live line to the
		# target: lateral = TANGENTIAL (circle the target while facing it),
		# back = RADIAL (backpedal while facing it). A combat move (attack/
		# stagger) interrupts via the busy branch, which pauses the counter;
		# the step resumes after recovery.
		_shuffle_frames_left -= 1
		var step_dir: Vector3
		if _shuffle_is_back:
			step_dir = -dir
		else:
			step_dir = Vector3(dir.z, 0.0, -dir.x) * float(_shuffle_side)
		entity.velocity.x = step_dir.x * shuffle_speed_mps
		entity.velocity.z = step_dir.z * shuffle_speed_mps
		# Measured travel (planar) — the playtest number that must match the plan.
		var moved: Vector3 = entity.global_position - _shuffle_prev_pos
		moved.y = 0.0
		_shuffle_traveled += moved.length()
		_shuffle_prev_pos = entity.global_position
		if _shuffle_frames_left == 0:
			# Step completed: the evidence line — planned vs TRAVELED, and
			# the chase reference for the forward-vs-sideways comparison.
			if entity.has_method("is_reward_logging") and entity.call("is_reward_logging"):
				var active_s: float = shuffle_step_meters / maxf(shuffle_speed_mps, 0.01)
				print("[SHUFFLE-DONE] %s traveled %.1f m in %.1f s (%.2f m/s avg | planned %.1f m @ %.1f m/s | chase = %.1f m/s)" % [
					entity.name, _shuffle_traveled, active_s,
					_shuffle_traveled / maxf(active_s, 0.01),
					shuffle_step_meters, shuffle_speed_mps, run_speed])
	elif dist > _preferred_range and can_move_now:
		entity.velocity.x = dir.x * run_speed
		entity.velocity.z = dir.z * run_speed
		# --- Unstuck bookkeeping: only while chasing ---
		_chase_frames += 1
		if _chase_frames == 1:
			_stuck_anchor = entity.global_position
		elif _chase_frames >= stuck_check_frames:
			# Planar (XZ) displacement only: a hop's height must not count as
			# progress — otherwise the first hop "unsticks" the NPC and the
			# burst never completes.
			var planar: Vector3 = entity.global_position - _stuck_anchor
			planar.y = 0.0
			# AND real geometry ahead: zero displacement alone is not proof of a
			# wedge — a crowd of teammates pressing from behind, or anything else
			# soft, also pins an NPC in place. The ray keeps hops for actual
			# geometry (concave props, corners) only.
			if planar.length() < stuck_distance and _blocked_by_geometry(dir):
				# Pressing forward but going nowhere, wedged on something solid.
				_is_stuck = true
			else:
				# Moving fine — start a FRESH window, measured over a FULL window
				# (not frame-to-frame): a running NPC covers exactly 0.1 m per physics
				# frame at 6 m/s, the exact stuck_distance threshold, so any one-frame
				# hiccup would read as "stuck" and the NPC would bounce-run across
				# open ground. A full window moves ~6 m, far past the threshold.
				# This also means the ray above only ever fires for genuinely
				# pinned NPCs.
				_is_stuck = false
				_stuck_anchor = entity.global_position
				_chase_frames = 1
	else:
		# In the band (or a statue: dummy / dormant guard), no active step:
		# hold position between swings (the step lives in its own branch
		# above; movement here is just the idle stance).
		entity.velocity.x = 0.0
		entity.velocity.z = 0.0
		_chase_frames = 0
		if _is_stuck:
			_is_stuck = false
			_hops_left = 0
			_hop_timer = 0
			_burst_timer = 0

		# --- Unstuck hops: two hops in a row, a pause, then two hops again — for as
	# long as the NPC is wedged. The chase velocity above keeps pressing forward
	# normally. Timers only run while GROUNDED: a hop is ~42 physics ticks in the
	# air, and if the burst pause counted airtime it hid inside the second hop's
	# arc — the NPC just bounced continuously (hop-hop-hop-hop...) instead of
	# the intended hop-hop, wait, hop-hop.
	if _is_stuck and entity.is_on_floor():
		if _hops_left <= 0:
			if _burst_timer >= burst_pause_frames:
				_hops_left = hops_per_burst
				_burst_timer = 0
			else:
				_burst_timer += 1
		if _hops_left > 0:
			_hop_timer += 1
			if _hop_timer >= hop_gap_frames:
				action.jump = true
				_hops_left -= 1
				_hop_timer = 0

	# Facing gate: a dummy never turns — its spawn facing (set by the RR knob in
	# GameManager._apply_npc_variant) is permanent, which is exactly what makes
	# RR a dummy-facing curriculum knob.
	if can_rotate:
		var target_yaw: float = atan2(-dir.x, -dir.z)
		if entity.has_method("smooth_face_toward"):
			entity.smooth_face_toward(target_yaw, entity.get_physics_process_delta_time())

	# Attack gate: a dummy never swings. Cadence lives in the
	# cooldown exports above. The swing itself is a re-rolled PUNCH/STAB choice
	# (punch_share) — same band, same cadence, same jitter — with the
	# ANTI-TURTLE override first: a target holding a stance gets punched
	# through it (the crush) at punch_on_block_chance instead of the normal
	# roll. The stance check uses the target's LIVE move state, so the read
	# applies for as long as the stance is held (a per-swing coin flip).
	if can_attack and dist <= _preferred_range and _since_attack >= _cooldown:
		# COMBAT SHUFFLE: each swing opportunity is first offered to the
		# step (threshold drawn from the shuffle range). NOT offered while a step runs — a
		# started step completes before the next opportunity is considered.
		# Statues never reach it (can_move_now excludes dummies — which never
		# get here — and dormant guards).
		var shuffle_threshold: float = randf_range(shuffle_chance_min, shuffle_chance_max)
		if can_move_now and _shuffle_frames_left <= 0 and randf() < shuffle_threshold:
			_shuffle_frames_left = int(round(shuffle_step_meters / shuffle_speed_mps * 60.0))
			var choice: int = randi() % 3
			_shuffle_is_back = choice == 2
			_shuffle_side = 1 if choice == 0 else -1
			_shuffle_traveled = 0.0
			_shuffle_prev_pos = entity.global_position
			# Playtest line (same gate family as [PUNCH]): the plan, with
			# the chase reference for the forward-vs-sideways comparison.
			if entity.has_method("is_reward_logging") and entity.call("is_reward_logging"):
				print("[SHUFFLE] %s starts %s instead of swinging (planned %.1f m @ %.1f m/s = %.1f s | chase = %.1f m/s | chance %.2f)" % [
					entity.name, ["left", "right", "back"][choice],
					shuffle_step_meters, shuffle_speed_mps,
					shuffle_step_meters / shuffle_speed_mps, run_speed, shuffle_threshold])
			_since_attack = 0
			_cooldown = randi_range(attack_cooldown_min, attack_cooldown_max)
		else:
			var t_blocking: Move = target.combat.current_move if target.combat else null
			var target_stance: bool = t_blocking != null and t_blocking.move_name in ["block", "block_reaction"]
			if target_stance and randf() < punch_on_block_chance:
				action.punch = true
			elif randf() < punch_share:
				action.punch = true
			else:
				action.attack = true
			_since_attack = 0

	# Reactive-block READ (course): an enemy STAB
	# winding up inside the read radius. ONE roll per incoming stab — the
	# swing-serial dedupe (see below) means a failed roll never re-rolls
	# against the same swing, and a new swing starts fresh. On success the
	# NPC raises its stance (block entry = 10 stamina, same as the agent) and
	# holds it for reactive_block_hold_frames. Only checked when NOT busy
	# (the stance needs a free frame to enter — a mid-swing NPC cannot read,
	# it trades).
	if can_attack and reactive_block_chance > 0.0 and dist <= reactive_block_radius:
		var t_move: Move = target.combat.current_move if target.combat else null
		if t_move is AttackMove and t_move.move_name == "longsword_1":
			# ONE roll per incoming SWING. The dedupe key is the move's
			# swing_serial — NOT its instance id: move instances are shared
			# and reused for every swing, so an instance-id key is constant
			# for the attacker's whole lifetime (with it, every NPC would
			# roll exactly once EVER and then dedupe its own future swings
			# away — 0.0 reads forever, silent in playtests too).
			var t_id: int = t_move.get_instance_id() + t_move.swing_serial
			if t_id != _last_read_attack_id:
				_last_read_attack_id = t_id
				var read_chance: float = _read_chance_current if _read_chance_current >= 0.0 else reactive_block_chance
				if randf() < read_chance:
					# Clear any swing the attack gate just set this frame:
					# entity._abilities processes attack BEFORE block, and
					# the stance needs the idle frame — a queued swing would
					# win and the read would be lost.
					action.attack = false
					action.punch = false
					_block_hold_left = reactive_block_hold_frames
					action.block = true
					_since_attack = 0
					# COURSE telemetry: count the read on the attacker's
					# ledger (csv-only; paired with stabs_blocked — see the
					# dict entry) so a silent counter chain is diagnosable.
					var self_ent: Entity = get_parent() as Entity
					if self_ent and target is Entity:
						var gm_read: GameManager = self_ent._find_game_manager()
						if gm_read:
							gm_read.count_npc_read(target)
					return action
	return action


## True when actual GEOMETRY blocks the path along `dir` (at capsule height,
## within `stuck_ray_length`). Other fighters do NOT count — being pinned by a
## crowd is the mosh-pit normal, not a wedge the NPC could hop out of.
func _blocked_by_geometry(dir: Vector3) -> bool:
	if dir.length_squared() < 0.0001:
		return false
	var from: Vector3 = entity.global_position + Vector3.UP * 0.6
	var to: Vector3 = from + dir.normalized() * stuck_ray_length
	var q := PhysicsRayQueryParameters3D.create(from, to)
	q.exclude = [entity.get_rid()]
	var hit: Dictionary = entity.get_world_3d().direct_space_state.intersect_ray(q)
	if hit.is_empty():
		return false
	return not (hit["collider"] is Entity)

## Nearest living non-teammate in the same arena — teams are the source of truth.
## Falls back to the target ArenaController assigned (assign_target) when no enemy
## is found, which keeps team-less setups (isolated tests) behaving as before.
func _find_target(combat: CombatComponent) -> Entity:
	var best: Entity = null
	var best_dist: float = INF
	for node: Node in get_tree().get_nodes_in_group("entities"):
		var other: Entity = node as Entity
		if other == null or other == entity:
			continue
		if other.combat == null or not other.combat.is_alive:
			continue
		if other.arena != entity.arena:
			continue
		if other.is_ally_of(entity):
			continue
		var d: float = entity.global_position.distance_squared_to(other.global_position)
		if d < best_dist:
			best_dist = d
			best = other
	if best:
		return best
	return combat.get_target()
