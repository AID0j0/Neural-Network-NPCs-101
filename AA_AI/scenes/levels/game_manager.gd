## [GAME + TRAINING] — Combat rules, team lives, episode lifecycle.
##
## Pure game rules live here: death tracking, timeout, scoring.
## One training-aware branch: _is_training() decides auto-reset vs HUD on game over.
class_name GameManager
extends Node

const DEBUG := false

## Reward prints are for human/debug play. During training they fire on every
## hit/death across every arena (36 agents), and flooding stdout costs real
## throughput — so they are suppressed when the RL manager is in TRAINING mode.
## Resolved once in _ready(), when the RLManager's mode is already final.
var _log_rewards: bool = true


## Is combat logging active? True outside training — `_log_rewards` is resolved in
## _ready() and suppresses these prints during runs (36 agents would flood stdout).
## Exposed so non-Node classes (the Move system) can gate their diagnostics on the
## same flag as the [REWARD] / [DEATH] / [EPISODE] / [BACKSTAB] prints.
func log_rewards_active() -> bool:
	return _log_rewards

## Delay in seconds after episode end before auto-reset (training mode).
@export var reset_delay: float = 2.0
## "Is the player actually moving?" check interval, in physics ticks (60 Hz). 1200 ticks = 20 s.
## If an entity covers less than `still_move_distance` in that window it pays the
## `standing_still` reward (retired shaping, value 0.0 — see rl_training_controller.gd).
## Set to 0 to disable the check entirely.
@export var still_check_frames: int = 1200

## Debug eyeball tool: the live player->NPC XZ distance ([DIST],
## every half-second) during F5 sessions + exact connect distance on landed hits.
## OFF by default (the per-frame spam drowns everything else in F5
## sessions) — re-enable here or in the inspector for a hit-distance session.
## Training/cloud runs are excluded by the gate at the print site either way.
@export var debug_distance_print: bool = false
## How far (metres, XZ plane) an entity must travel per window to count as moving.
@export var still_move_distance: float = 1.0
## Max physics frames before player wins.
## NOTE: DifficultyConfig is the authority — ArenaController._apply_difficulty()
## overwrites this at startup and on curriculum switch.
@export var timeout_frames: int = 4000
## Shared team lives — all players share this pool. Episode ends at 0.
## NOTE: DifficultyConfig is the authority — ArenaController._apply_difficulty()
## overwrites this at startup and on curriculum switch.
@export var starting_lives: int = 3

var _entities: Array[Entity] = []
var _game_over: bool = false
var _frame_count: int = 0
var _last_player_spawn: Vector3 = Vector3.ZERO
## Player-side entity -> its position at the previous standing-still check (see
## _check_standing_still()). Cleared on every episode reset, so each window is measured
## from the spawn.
var _still_last_position: Dictionary = {}
## Last [DIST] print's distance (the DMR eyeball readout's baseline).
var _dbg_last_dist: float = -1.0
var current_frame: int:
	get: return _frame_count
## Per-team life pools (team index -> lives), set in reset_all() on the first tick.
## The player side shares one pool and respawns; NPC-only teams start at 0 (they
## do not respawn). An episode ends when only one team still has anyone standing.
var team_lives: Dictionary = {}
var _first_tick: bool = true

## Own generator for the random initial facings. The RL addon
## (addons/godot_rl_agents/sync.gd, `_set_seed()`) seeds the *global* RNG with a fixed
## value at startup, so plain randf() would replay the same spawn sequence in every run
## — an own generator gives us true per-run randomness.
var _rng: RandomNumberGenerator = RandomNumberGenerator.new()
# The entity currently dying by falling — set by on_entity_fell (called from
# Entity._on_fell_out_of_map immediately before on_entity_killed) so the kill path
# prices the fall as fall_death instead of lost_life. An explicit flag, NOT a
# killer==self signature: a combat death with a null killer would be mispriced there.
var _falling_entity: Entity = null

## Cumulative in-game score for the player side this episode — telemetry only, NOT
## an RL reward. One point per 1% of a victim's max HP removed, multiplied by the
## lives still in hand (+1) at the moment of the hit. Reset every episode.
var game_score: float = 0.0

signal entity_died(entity: Entity, killer: Entity)
signal lives_changed(lives: int)
## Emitted whenever the player side's running score changes (and on reset, with 0),
## so the CombatUI can show it. Score is telemetry only — it is not part of the RL
## reward (see `on_damage_dealt`).
signal score_changed(score: int)


func _ready() -> void:
	# All other init is deferred to reset_all() on the first physics tick; only
	# the reward-log flag is resolved here, while the mode is already final.
	_rng.randomize()
	_log_rewards = not _is_training()


## Gather the Entities that belong to THIS arena (not every arena in the grid).
func _collect_entities() -> void:
	# Only collect entities belonging to THIS arena (not all arenas)
	var my_arena: Node = get_parent()
	_entities.clear()
	for node: Node in get_tree().get_nodes_in_group("entities"):
		if node is Entity and (node as Entity).arena == my_arena:
			_entities.append(node as Entity)


func _physics_process(_delta: float) -> void:
	if _game_over:
		return
	if _entities.is_empty():
		_collect_entities()
	if _entities.size() < 2:
		return

	# First tick: use team spawn system for initial placement
	if _first_tick:
		_first_tick = false
		reset_all()
		return

	_frame_count += 1

	if _frame_count % 60 == 0:
		var remaining: int = floori(float(timeout_frames - _frame_count) / 60.0)
		_update_timer_ui(remaining)

	# Debug eyeball tool: continuous player->NPC XZ distance in
	# the editor console, for judging DMR threshold granularity by eye (is 0.25 m
	# a meaningful "chunk" of approach?). Half-second cadence to stay readable.
	# Training sessions are excluded by the gate so cloud runs pay nothing.
	# The readout shows the closing since the last print and how many 0.15 m
	# milestones that interval crossed — the granularity judgment made numeric.
	if debug_distance_print and _frame_count % 30 == 0 and not _is_training():
		var dbg_player: Entity = _find_player()
		var dbg_npc: Entity = null
		for entity: Entity in _entities:
			if is_instance_valid(entity) and entity.is_npc and entity.combat and entity.combat.is_alive:
				dbg_npc = entity
				break
		if dbg_player and dbg_npc and is_instance_valid(dbg_player):
			var dbg_to: Vector3 = dbg_npc.global_position - dbg_player.global_position
			dbg_to.y = 0.0
			var dbg_dist: float = dbg_to.length()
			if _dbg_last_dist > 0.0 and absf(dbg_dist - _dbg_last_dist) > 5.0:
				# Episode reset teleported someone: new ratchet baseline, no pay.
				_dbg_last_dist = dbg_dist
			else:
				var dbg_dmr: int = 0
				if dbg_dist < _dbg_last_dist:
					dbg_dmr = int(floori(_dbg_last_dist / 0.15) - floori(dbg_dist / 0.15))
				print("[DIST] %.2f m  (closing %+.2f, DMR@0.15m: %d)" % [
					dbg_dist, dbg_dist - _dbg_last_dist, dbg_dmr])
				_dbg_last_dist = dbg_dist

	if still_check_frames > 0 and _frame_count % still_check_frames == 0:
		_check_standing_still()
		_check_npc_stuck()

	if _frame_count >= timeout_frames:
		_trigger_timeout()
		return


## Pays `standing_still` for every player-side entity that covered less than
## `still_move_distance` since the previous check — the wedge detector (net
## movement ~0 also covers running-against-wall). The stuck penalty must
## outweigh the off_target drip so unsticking (briefly losing sight of the
## NPC) is always the cheaper move. Deactivated inside the 3 m NPC circle
## (same exemption family as the off_target drip / the DMR rail — a fight
## contains legit micro-positioning). Silent on the first check of a window
## (a fresh episode starts a new measurement instead of paying for the frames
## before it existed).
##
## Known gap, left open on purpose: dying and respawning teleports the entity, so a respawn
## always counts as movement.
func _check_standing_still() -> void:
	for entity: Entity in _entities:
		if not is_instance_valid(entity) or entity.is_npc:
			continue
		var now: Vector3 = entity.global_position
		if not _still_last_position.has(entity):
			_still_last_position[entity] = now
			continue
		var last: Vector3 = _still_last_position[entity]
		var dx: float = now.x - last.x
		var dz: float = now.z - last.z
		if sqrt(dx * dx + dz * dz) < still_move_distance:
			if not _entity_has_npc_within(entity, 3.0):
				_reward_team(entity.team, "standing_still")
		_still_last_position[entity] = now


## NPC-side stuck telemetry (csv-only, counted on the player team's ledger like
## the spawned_* keys): one counter tick per still-window for every alive NPC
## whose brain is a MOVER (can_move true — hunters, and whatever other variant
## flips it). Dummies and non-moving guards stand still by design and are
## excluded; a wedged chaser behind asylum geometry is the timeout suspect this
## metric exists to confirm or clear. NOT a reward — the dict value is 0.0.
func _check_npc_stuck() -> void:
	for entity: Entity in _entities:
		if not is_instance_valid(entity) or not entity.is_npc:
			continue
		if not entity.combat or not entity.combat.is_alive:
			continue
		var brain: Node = entity.controller
		if brain == null or not ("can_move" in brain) or not bool(brain.get("can_move")):
			continue
		var now: Vector3 = entity.global_position
		if not _still_last_position.has(entity):
			_still_last_position[entity] = now
			continue
		var last: Vector3 = _still_last_position[entity]
		var dx: float = now.x - last.x
		var dz: float = now.z - last.z
		if sqrt(dx * dx + dz * dz) < still_move_distance:
			_give_counter_team(_player_team(), "npc_stuck")
		_still_last_position[entity] = now


## True when any alive NPC in this arena stands within `radius` (XZ) of the
## given entity — the shared "in the fight circle" gate for shaping that must
## not fire mid-combat (standing_still; the off_target drip and the DMR rail
## use the same 3 m threshold).
func _entity_has_npc_within(entity: Entity, radius: float) -> bool:
	for other: Entity in _entities:
		if not is_instance_valid(other) or not other.is_npc:
			continue
		if not other.combat or not other.combat.is_alive:
			continue
		var dx: float = other.global_position.x - entity.global_position.x
		var dz: float = other.global_position.z - entity.global_position.z
		if sqrt(dx * dx + dz * dz) <= radius:
			return true
	return false


## Called when an entity's health reaches 0.
## The dead fighter's team pays a life and takes the penalties; every other team
## is rewarded. Attribution is deliberately NOT tied to the killer — a fighter
## killed by friendly fire still counts as a kill for the opposing teams, since
## provoking that is a valid strategy.
func on_entity_killed(entity: Entity, killer: Entity) -> void:
	if _game_over:
		return

	entity_died.emit(entity, killer)

	var team: int = entity.team
	team_lives[team] = int(team_lives.get(team, 0)) - 1
# 	if _log_rewards:
# 		print("[DEATH] %s died (team %d) — team lives now %s" % [entity.name, team, str(team_lives)])
	lives_changed.emit(player_team_lives())

	# The fall path announces itself via _falling_entity (set by on_entity_fell right
	# before this call) — an unambiguous signal, unlike a killer==self check.
	if entity == _falling_entity:
		_falling_entity = null
		_reward_team(team, "fall_death")
		# Counted separately from combat deaths (both rate charts stay live).
		_give_counter_team(team, "fall_death")
	else:
		_reward_team(team, "lost_life")
		_give_counter_team(team, "lost_life")
	# DEADLY BACKSTAB telemetry — THE mission-progress metric: real one-hit backstab
	# kills. Counts only when the KILLING blow was a deep-rear crit (entity
	# .last_hit_crit, set by Entity at hit time — facing_dot > 0.5). A full-behind
	# hit deals >= 121 damage, always lethal at current HP levels (<= 100), so
	# crit-kills == genuine one-shot kills; the crit flag alone is unambiguous.
	# Counter only, never a reward.
	if entity.last_hit_crit and killer != null and is_instance_valid(killer):
		_give_counter_team(killer.team, "deadly_backstab")
	_reward_other_teams(team, "enemy_killed")
	# The FULL-COMBO climax: killing a REALLY-stunned victim pays stunned_kill on
	# top of the kill. COURSE GATE: the stun game stays and the backstab
	# gradients are parked with the rest of
	# the alignment pricing — the crit gate would make this channel unreachable
	# in a flat economy. Farm-safe: stuns are paid for (punch = 30 stamina, a
	# perfect block = a catch), and each victim can only die once. The 0.6 s hit-flinch
	# does NOT count (see _victim_really_stunned).
	if _victim_really_stunned(entity):
		_reward_other_teams(team, "stunned_kill")
		if _log_rewards:
			print("[STUNNED KILL] %s was killed while REALLY stunned — stunned_kill paid" % entity.name)

	# Only the player side respawns, and only while its pool lasts.
	if not entity.is_npc and int(team_lives.get(team, 0)) > 0:
		_respawn_player(entity)

	_check_episode_end()


## "Really stunned" = pose-holding staggered (punch/perfect block stun — the 0.6 s flinch
## never holds the pose) or exhausted (the self-stun). Both hold an exploitable
## window; the flinch does not. NOTE: use_stun_pose is a PLAIN script var —
## `"x" in obj` only sees property-list vars, so read it with get() (the `in`
## check silently returns false for it).
func _victim_really_stunned(victim: Entity) -> bool:
	if victim == null or victim.combat == null or victim.combat.current_move == null:
		return false
	var move: Node = victim.combat.current_move
	if move.move_name == "exhausted":
		return true
	return move.move_name == "staggered" and bool(move.get("use_stun_pose"))


## THE FLAT HIT REWARD: every landed hit
## pays exactly +1.0 — no hp-fraction weight, no alignment gradient, no x4
## stunned multiplier. The how-money (angle/stun shaping) is retired along with
## the backstab gradients: the stun game's pay now lives in the
## stunned_kill climax alone; efficiency still pays through the physics (a
## deep-rear hit ends fights in fewer hits — and fewer taken in return).
## NOTE: deliberately NO `_game_over` guard — the killing blow must still pay
## (the victim's death is processed synchronously in combat .react_on_hit()
## BEFORE the caller reaches here, so a guard would silently eat the killing
## blow's pay).
## Full rationale + history: ziva_mds/reward_system.md.
func on_enemy_hit_dense(enemy: Entity, hp_lost: float, victim_max_hp: float, alignment: float) -> void:
	if victim_max_hp <= 0.0 or hp_lost <= 0.0:
		return
	# FLAT: +1.0 per landed STAB, any angle, any
	# victim state — mirrored with the -1.0 hit-taken so even stab trades net
	# zero: the trade is not free income,
	# and defense/spacing gains value instead. The stab stays the only
	# repeatable hit income (punches are routed around this by HitData.is_punch).
	# At dense 1.0 the L1 kill step (1+8) no longer touches the ±10 clamp.
	# hp_lost and alignment still flow to telemetry (the enemy_damage angle
	# readout and the [M17] debug print) but never shape the pay.
	var t: float = clampf(alignment, 0.0, 1.0)
	var value: float = 1.0
	var stunned_hit: bool = _victim_really_stunned(enemy)
	if _log_rewards:
		print("[M17] dense hit on %s: hp_lost=%.0f/%.0f t=%.2f%s → +%.3f" % [
			enemy.name, hp_lost, victim_max_hp, t, " STUNNED" if stunned_hit else "", value])
	for e: Entity in _entities:
		if is_instance_valid(e) and e.team != enemy.team:
			# Debug eyeball tool: exact connect distance for the "hit distance"
			# session — where does the sword actually land?
			if debug_distance_print and not _is_training() and not e.is_npc:
				var dbg_hit_to: Vector3 = enemy.global_position - e.global_position
				dbg_hit_to.y = 0.0
				print("[HIT] landed at %.2f m (t=%.2f)" % [dbg_hit_to.length(), t])
			_give_reward_value(e, "enemy_lost_hp", value)
			# Count the hit (the dense value is COMPUTED, so the count is not
			# recoverable by division). Telemetry only — no policy impact.
			_give_counter(e, "enemy_hits")
			# First-hit once-pay: +1.0 the first time this agent connects with
			# a given NPC in the episode. The controller owns the once-per-episode
			# gate; routed like every other reward through the EntityController.
			var first_hit_ctrl: Node = e.get_node_or_null("EntityController")
			if first_hit_ctrl != null and first_hit_ctrl.has_method("try_first_hit"):
				first_hit_ctrl.try_first_hit(enemy.get_instance_id())
			# Accumulate the REAL damage dealt (value-counter, never a reward).
			# The agent's base damage is COURSE-SCALED
			# (DifficultyConfig.player_attack_damage: 25 early, 20 from L10),
			# so damage_per_hit = this / enemy_hits is LEVEL-DEPENDENT:
			# pinned at the level's base value = pure frontal, ~2x base = acting
			# on the gradient, ~6x base (150 at L10+) = full backstabs. Compare
			# within a level, not across the ladder.
			_give_counter_value(e, "enemy_damage", hp_lost)
			# Count window hits (the combo-usage rate chart: how many of my hits
			# landed in a stunned window?). The PAY is the x4 dense multiplier; this
			# never touches _step_rewards. The old flat premium is retired — the key
			# stays in the dict as the counter's divisor.
			if stunned_hit:
				_give_counter(e, "stunned_victim_damage")


## A swing that hit nothing (miss or trade-cancel). Reward 0.0: a whiff already costs
## stamina, and stamina mismanagement self-stuns through the exhaustion rule — the
## gameplay carries the price. The COUNTER keeps the attack-spam watch. Agent-only by
## routing (the NPC has no controller).
func on_attack_missed(attacker: Entity) -> void:
	if _game_over:
		return
	_give_reward(attacker, "whiff")
	_give_counter(attacker, "whiff")


## Retired wrapper: the flat per-hit reward now lives in on_enemy_hit_dense. Kept
## so any external caller still routes correctly (pays the dict's placeholder value).
func on_enemy_damaged(enemy: Entity) -> void:
	if _game_over:
		return
	_reward_other_teams(enemy.team, "enemy_lost_hp")


## The agent-side mirror of on_enemy_stunned: this entity entered a NEW REAL stun
## from a hit (force-stun with stagger_duration > 0 — punch, perfect block counter-stun; the
## 0.6 s hit-flinch carries stagger_duration 0 and never reaches this; exhaustion
## routes through on_entity_exhausted instead). Reward 0.0: the hit that caused the
## stun already paid the hit-taken price, and being stunned is its own tactical cost.
## The COUNTER keeps the "how often does the agent get stunned" watch.
func on_entity_stunned(entity: Entity) -> void:
	if _game_over:
		return
	_give_reward(entity, "stunned_taken")
	_give_counter(entity, "stunned_taken")


## The punch landed — the setup event. Direct pricing of the STUN itself stays
## at 0 (a stun-locked NPC misses almost all its swings, so a per-event stun
## price is a farm); the punch's value is MEDIATED: stunned victims make hits
## pay x4 dense and open the stunned_kill climax. The once-per-NPC first_punch
## (below) is the bounded exception: it pays only the FIRST real stun on a
## given NPC in an episode, so re-stunning the same victim banks nothing —
## the faucet dies unless the fight moves toward the kill. The COUNTER keeps
## the total punch-usage rate chart.
func on_enemy_stunned(enemy: Entity) -> void:
	if _game_over:
		return
	_reward_other_teams(enemy.team, "successful_stun")
	for entity: Entity in _entities:
		if is_instance_valid(entity) and entity.team != enemy.team:
			_give_counter(entity, "successful_stun")
			# Deduped secondary path for first_punch: the chip-land bridge
			# (on_punch_landed) fires first in the same contact, so this
			# only ever reaches an already-paid gate. Kept so a stun that
			# reaches this hook by any other route still credits the
			# once-per-NPC gate instead of silently missing.
			var punch_ctrl: Node = entity.get_node_or_null("EntityController")
			if punch_ctrl != null and punch_ctrl.has_method("try_first_punch"):
				punch_ctrl.try_first_punch(enemy.get_instance_id())


## A landed PUNCH (the 1.0 chip, damage > 0) connected on an NPC — the
## primary first_punch bridge (the once-pay fires on the first landed
## punch vs ANY NPC, dummies included). Routes to the player-team
## controllers' once-per-NPC gates, mirroring the stun bridge above.
func on_punch_landed(victim: Entity) -> void:
	if _game_over:
		return
	for entity: Entity in _entities:
		if is_instance_valid(entity) and entity.team != victim.team:
			var ctrl: Node = entity.get_node_or_null("EntityController")
			if ctrl != null and ctrl.has_method("try_first_punch"):
				ctrl.try_first_punch(victim.get_instance_id())


## A rear-damage CRIT hit landed (deep rear, facing_dot > 0.5, and the hit
## actually dealt damage — 0-damage rear punches do NOT count, they are gated
## in Move.react_on_hit). No reward: the outcome is consequence-priced (graded
## damage + the kill). The COUNT flows to the per-episode telemetry ledger
## only (never _step_rewards); the trainer divides by the dict value (1.0) to
## recover the per-episode count.
func on_enemy_backstabbed(enemy: Entity) -> void:
	if _game_over:
		return
	for e: Entity in _entities:
		if is_instance_valid(e) and e.team != enemy.team:
			_give_counter(e, "successful_backstab")
	if _log_rewards:
		print("[M8] CRIT hit on %s (deep rear) — counter +1, no bounty (economy carries it)" % enemy.name)


## COURSE telemetry: an NPC's reactive read FIRED (stance raised off an
## incoming stab windup) — counted on the ATTACKER's ledger, csv-only, like
## stabs_blocked. Paired with stabs_blocked it disambiguates where a broken
## counter-play chain breaks: reads > 0 with stabs_blocked == 0 = the read
## fires but the absorb/count layer breaks; reads == 0 = the read never
## fires under training conditions.
func count_npc_read(attacker: Entity) -> void:
	_give_counter(attacker, "reactive_reads")
	if log_rewards_active():
		print("[READ] stance raised on %s's stab windup" % attacker.name)


## A fighter actually lost health — its own team takes THE penalty (the economy's
## only negative term): computed −hp_frac x 1.25, x1.5 from behind. LINEAR by design:
## every partition of the health bar costs the same total, so no cheapest-death
## path exists (per-event pricing taught agents to seek the one-shot — showing your
## back to the sword was the cheap death). Behind costs more (facing discipline):
## getting hit from behind is the most expensive thing that can happen to you.
## Deliberately NOT mirrored to the damage-dealt dense (quadratic + floor) —
## mirrored pricing would re-open the exploit inverted (attrition would become
## the cheap path). This term is the contrast teacher: with no negative anywhere,
## the value function flattens into an action-indifferent pancake.
## NO `_game_over` guard, same as the dense: the killing blow pays its hit-taken
## too (dying costs its full hit-ledger total).
func on_player_damaged(victim: Entity, _from_behind: bool = false, _hp_frac_lost: float = 0.0) -> void:
	# Count the hit taken (any angle — the paid VALUE already carries the behind
	# premium). The survival-pressure watch. Unblocked fire also feeds the
	# fire_taken counter (fire that connected = this + everything absorbed by a
	# block).
	_give_counter_team(victim.team, "player_hits_taken")
	_give_counter_team(victim.team, "fire_taken")
	# FLAT: every hit taken pays exactly
	# -1.0 — no hp-fraction weight, no behind premium. Computed here (the dict
	# entry is the placeholder/scale reference; keep the two in sync).
	var value: float = -1.0
	for e: Entity in _entities:
		if is_instance_valid(e) and e.team == victim.team:
			_give_reward_value(e, "player_lost_hp", value)


## A landed PUNCH on a player-team fighter: the punch's minimal chip
## damage (1 HP) flows through the normal combat pass, but its REWARD price is
## this flat -0.1 event cost — deliberately NOT the stab's -1.0 hit-taken (a
## punch is pressure, not damage; its gameplay teeth are the crush stun and the
## knockback). Counted (punch_taken) so the received-pressure rate reads in the
## CSV; fire_taken ticks too (a connected punch IS connected fire). The stab-only
## player_hits_taken deliberately does NOT tick — that watch mirrors the
## stab-only enemy_hits.
func on_punch_taken(victim: Entity) -> void:
	# NO `_game_over` guard, same as on_player_damaged: the killing blow pays
	# its punch price too (a 1-HP agent dying to a punch costs -9.1, not -9.0 —
	# dying pays its full ledger).
	_give_counter_team(victim.team, "fire_taken")
	for e: Entity in _entities:
		if is_instance_valid(e) and e.team == victim.team:
			_give_reward(e, "punch_taken")
			_give_counter(e, "punch_taken")


## An incoming attack was absorbed by an active BLOCK (Entity checks the combat move
## state, so stamina/i-frame dodges do not count — they also lose no HP). Per-event pay
## stays 0 (blocking is instrumental — its price is the 20-stamina entry; absorbs are
## free and the guard crush punishes turtling); the bounded exception is the
## once-per-NPC first_regular_block.
## Also FIRE telemetry: every absorbed swing is fire that connected — the fire_taken
## counter is the perfect-block-vs-fire denominator (a perfect block fires this hook too, exactly one
## tick). Rewards the defender ALONE, not its team — blocking is an individual skill.
## `attacker` enables the once-pay (Entity passes the blocked attacker); null skips
## the once-pay, never the rest.
func on_block_success(defender: Entity, attacker: Entity = null) -> void:
	if _game_over:
		return
	# COURSE telemetry: an NPC absorbing the agent's swing = the stance ate the
	# agent's fire. Counted on the ATTACKER — watch stabs_blocked fall and
	# guard_crush rise as the counter-play forms.
	if defender.is_npc and attacker != null and not attacker.is_npc:
		_give_counter(attacker, "stabs_blocked")
	_give_reward(defender, "successful_block")
	_give_counter(defender, "successful_block")
	_give_counter(defender, "fire_taken")
	if attacker != null:
		# Bridge once-pay: first absorbed block this agent lands against THIS NPC's
		# attack in the episode (per-episode gate lives in the controller).
		var block_ctrl: Node = defender.get_node_or_null("EntityController")
		if block_ctrl != null and block_ctrl.has_method("try_first_regular_block"):
			block_ctrl.try_first_regular_block(attacker.get_instance_id())


## GUARD CRUSH (course): a punch landed THROUGH a blocking NPC's stance (the
## pierce rule — BlockMove routes punches past any block). Counter-only
## telemetry for the agent side; the paired read with stabs_blocked: the
## counter-play forms when stabs_blocked falls and guard_crush + the punch
## action-share rise. NPC controllers have no give_counter — the reverse
## direction (an NPC punching through the agent's block) pays nothing and
## counts nothing: the agent's own stun is its signal.
func on_guard_crush(victim: Entity, attacker: Entity) -> void:
	if _game_over:
		return
	if victim != null and victim.is_npc and attacker != null and not attacker.is_npc:
		_give_counter(attacker, "guard_crush")


## A PERFECT BLOCK (a block entry catching a hit in its first 0.32 s, no weapon
## deflection): a CLEAN negate (no stamina payment) and the attacker eats a 6 s
## real stun (Entity.react_on_hit's blocked-attacker hook). Per-EVENT pricing stays
## at 0 (a per-catch price is a risk-free farm — it pays with no follow-up needed);
## the catch's value is MEDIATED — the 6 s window it opens pays x4 dense and
## enables the stunned_kill climax. The once-per-NPC first_perfect_block (below) is
## the bounded exception: only the FIRST catch against a given NPC in an episode
## pays, so repeated catches bank nothing. The COUNTER keeps the total catch rate.
## NOTE: a perfect block ALSO fires on_block_success — deliberate, harmless
## overlap (one extra counter tick); recorded so nobody hunts it as a bug.
## `attacker` is the PARRIED attacker (Entity passes it so the once-pay can key
## per NPC); null skips the once-pay, never the rest.
func on_perfect_block_success(defender: Entity, attacker: Entity = null) -> void:
	if _game_over:
		return
	_give_reward(defender, "perfect_block")
	_give_counter(defender, "perfect_block")
	if attacker != null:
		# Bridge once-pay: first perfect block this agent lands against THIS
		# NPC's attack (per-episode gate lives in the controller).
		var block_ctrl: Node = defender.get_node_or_null("EntityController")
		if block_ctrl != null and block_ctrl.has_method("try_first_perfect_block"):
			block_ctrl.try_first_perfect_block(attacker.get_instance_id())


## A fighter just removed HP from another. Credit the player side's score when the
## attacker is on the player team and hit an enemy — friendly fire scores nothing.
## `hp_lost` must already be clamped to the HP the victim actually had left, so an
## overkill (backstab) credits only the remaining HP.
## NO `_game_over` guard: the victim's death — and `_game_over` — is processed
## SYNCHRONOUSLY inside combat.react_on_hit(), BEFORE the caller reaches this call,
## so a game-over guard would silently eat the KILLING blow's score credit.
func on_damage_dealt(attacker: Entity, victim: Entity, hp_lost: float, victim_max_hp: float) -> void:
	if hp_lost <= 0.0 or victim_max_hp <= 0.0:
		return
	var team: int = _player_team()
	if attacker.team != team or attacker.team == victim.team:
		return
	# 1 point per 1% of max HP removed, scaled by the lives still in hand (+1) so a
	# healthy run is worth more than one scraping through on its last life.
	game_score += (hp_lost / victim_max_hp) * 100.0 * float(int(team_lives.get(team, 0)) + 1)
	score_changed.emit(int(game_score))


## The player side's running score for this episode (see `game_score`).
func get_game_score() -> float:
	return game_score


## Episode over — the player side has nobody left standing.
func _trigger_lost() -> void:
	if _game_over:
		return
	_game_over = true
	_reward_team(_player_team(), "episode_lost")
	_notify_team(_player_team(), "on_lost")
	if _is_training():
		_auto_reset_after_delay()
	else:
		_show_game_over_ui_lost()


## Episode over — the enemy side is wiped out (player is the last team standing).
## This is the *win*: it fires "episode_won" (reward 0.0 — the kill carries the
## terminal money; the event still drives episode flow and win-ratio telemetry).
func _trigger_survive() -> void:
	if _game_over:
		return
	_game_over = true
	_reward_team(_player_team(), "episode_won")
	_notify_team(_player_team(), "on_survive")
	if _is_training():
		_auto_reset_after_delay()
	else:
		_show_game_over_ui_survive()


## Episode over — the round timer ran out with the player still alive.
##
## Treated as NOT-won: the outcome reaches the trainer as busy_lost_won =
## "timeout", so the timeout share stays visible as its own outcome. Stalling is
## punished by the forfeited kill income, not by a price (see the body).
func _trigger_timeout() -> void:
	if _game_over:
		return
	_game_over = true
	# Reward 0.0: a turtle earns nothing anyway (the missed kill income IS the
	# price), so the timeout needs no reward-side penalty. The COUNTER keeps the
	# stall watch (timeout share per episode).
	for e: Entity in _entities:
		if is_instance_valid(e) and e.team == _player_team():
			_give_reward(e, "timeout_penalty")
			_give_counter(e, "timeout_penalty")
	_notify_team(_player_team(), "on_timeout")
	if _is_training():
		_auto_reset_after_delay()
	else:
		_show_game_over_ui_timeout()


## Show the neutral "Time's up!" panel (human play only — training auto-resets instead).
func _show_game_over_ui_timeout() -> void:
	var ui := _get_ui()
	if ui and ui.has_method("show_timeout"):
		ui.show_timeout()


## Show the "Survived!" panel (human play only — training auto-resets instead).
func _show_game_over_ui_survive() -> void:
	var ui := _get_ui()
	if ui and ui.has_method("show_survive"):
		ui.show_survive()


## Show the "You Lost!" panel (human play only — training auto-resets instead).
func _show_game_over_ui_lost() -> void:
	var ui := _get_ui()
	if ui and ui.has_method("show_lost"):
		ui.show_lost()


## This arena's CombatUI CanvasLayer (for the timer + game-over panels).
func _get_ui() -> CanvasLayer:
	var parent: Node = get_parent()
	if parent:
		return parent.get_node_or_null("CombatUI") as CanvasLayer
	return null


## Training mode: wait `reset_delay`, then start the next episode automatically.
func _auto_reset_after_delay() -> void:
	await get_tree().create_timer(reset_delay).timeout
	reset_all()


## Start a fresh episode: place everyone, refill the life pools and reset the timer.
func reset_all() -> void:
	_collect_entities()  # refresh — NPCs may have changed via curriculum
	var sm: SpawnManager = _find_spawn_manager()
	if not sm:
		return

	# Separate players and NPCs
	var players: Array[Entity] = []
	var npcs: Array[Entity] = []
	for entity: Entity in _entities:
		if not is_instance_valid(entity):
			continue
		if entity.is_npc:
			npcs.append(entity)
		else:
			players.append(entity)

	# Get team-based spawn positions. The level's spawn_nearby knob rides along:
	# >= 0 = near/far per-episode roll, < 0 = legacy random pick (no config).
	# The manor course ramps the near-gift down over L1-L4 (25/20/10/5) and
	# leaves the cap/far knobs neutral (cap -1 / far 0 = uncapped random), so
	# every non-gift episode is a uniform RANDOM free spawn.
	var nearby_chance: float = -1.0
	var spawn_cap: float = -1.0
	var far_chance: float = -1.0
	var arena_cfg: Node = get_parent()
	if arena_cfg and arena_cfg.has_method("get_current_difficulty"):
		var diff: DifficultyConfig = arena_cfg.get_current_difficulty()
		if diff:
			nearby_chance = diff.spawn_nearby * 0.01
			spawn_cap = diff.spawn_max_distance
			far_chance = diff.spawn_far_share * 0.01
	var spawns: Dictionary = sm.get_team_spawns(players.size(), npcs.size(), nearby_chance, spawn_cap, far_chance)
	var player_positions: Array = spawns.get("players", [])
	var npc_positions: Array = spawns.get("npcs", [])

	var arena_offset: Vector3 = _get_arena_offset()

	# Facing gift: on NEAR spawns the player starts looking at the NPC, inside a
	# ±45° cone (uniform) — deliberately wider than the inner view cone any targeting
	# reward would use, so the NPC is always inside the camera view at spawn. Reason:
	# with fully random facing the dummy starts outside the view in ~3/4 of near
	# episodes, and turning carries no reward gradient, so the win rate is
	# capped at the facing lottery. FAR spawns keep the random facing on
	# purpose — the search skill is still practiced on the else-branch episodes.
	var npc_near: bool = false
	if npcs.size() > 0 and spawns.has("npcs_near") and not spawns["npcs_near"].is_empty():
		npc_near = bool(spawns["npcs_near"][0])

	# Assign players to spawns
	for i in range(players.size()):
		players[i].reset_to_spawn(player_positions[i] + arena_offset)
		# Initial facing. reset_to_spawn() leaves rotation alone, so this must set it
		# every episode. The entity node's yaw is the facing member the camera rig and
		# locomotion read (the transform-stack invariant — see the skin-fix class 15).
		if npc_near and npcs.size() > 0:
			var to_npc: Vector3 = npc_positions[0] - player_positions[i]
			_apply_player_facing(players[i], atan2(-to_npc.x, -to_npc.z) + _rng.randf_range(-PI * 0.25, PI * 0.25))
		else:
			_apply_player_facing(players[i], _rng.randf() * TAU)
		# Zero the camera orbit so the view (and the obs frame) starts aligned with
		# the facing just set — see Entity.reset_view_to_facing(). Players only.
		players[i].reset_view_to_facing()

	# Assign NPCs to spawns
	for i in range(npcs.size()):
		npcs[i].reset_to_spawn(npc_positions[i] + arena_offset)
		# Capability curriculum: roll this NPC's variant from the current
		# level's shares, then set its spawn facing per the RR knob.
		_apply_npc_variant(npcs[i], player_positions, arena_offset)

	# Re-arm the RL agents' per-episode reward scope now that every entity sits
	# at its new spawn (see RLTrainingController.begin_episode). This is the
	# authoritative repositioning point: doing it here, not at the trainer's
	# done-read, keeps the DMR baseline from arming at the finished episode's
	# end-state distance during the reset_delay limbo.
	for e in _entities:
		if not is_instance_valid(e):
			continue
		for c in e.get_children():
			if c.has_method("begin_episode"):
				c.begin_episode()

	if DEBUG:
		# Prints the chosen spawns. Gated on DEBUG, so it never fires in a normal run.
		print("[RESET] arena=%d | players=%d | npcs=%d | spawn_points=%d | player_spawns=%s | npc_spawns=%s" % [
			get_parent().get("arena_index"), players.size(), npcs.size(),
			player_positions.size() + npc_positions.size(), str(player_positions), str(npc_positions)])

	# Per-team life pools: the player side respawns, NPC-only teams do not.
	team_lives.clear()
	for entity: Entity in _entities:
		if is_instance_valid(entity):
			team_lives[entity.team] = _starting_lives_for(entity.team)
	game_score = 0.0
	score_changed.emit(0)
	lives_changed.emit(player_team_lives())
	_game_over = false
	_frame_count = 0
	_still_last_position.clear()
	_first_tick = false


## Capability curriculum: roll ONE variant (dummy / guard / hunter) from the
## current level's shares and gate the NPC's brain flags, then set the spawn
## facing per the RR knob. Called from reset_all for every NPC, every episode —
## the variant is fixed for the episode (no mid-episode changes).
## Shares and RR come from the arena's current DifficultyConfig (the lazy
## get_current_difficulty() pattern — no ordering assumptions vs curriculum
## swaps). Without a config (or without a brain), the NPC keeps full hunter
## behaviour: editor/test scenes must never spawn a frozen opponent silently.
func _apply_npc_variant(npc: Entity, player_positions: Array, arena_offset: Vector3) -> void:
	var brain: Node = npc.controller
	if brain == null or not brain.has_method("get_action"):
		return
	var arena: Node = get_parent()
	var config: DifficultyConfig = arena.get_current_difficulty() if arena and arena.has_method("get_current_difficulty") else null
	if config == null:
		return
	var shares: Dictionary = config.variant_probabilities()
	# Roll the variant from the (validated, renormalized) shares.
	var roll: float = _rng.randf()
	var variant: String = "hunter"
	if roll < shares["dummy"]:
		variant = "dummy"
	elif roll < shares["dummy"] + shares["guard"]:
		variant = "guard"
	brain.set("can_move", variant == "hunter")
	brain.set("can_rotate", variant != "dummy")
	brain.set("can_attack", variant != "dummy")
	# Guards: dormant until the player comes within activation_range (the brain's
	# export), then chasers. Hunters move from step 0; dummies never.
	brain.set("activates_on_proximity", variant == "guard")
	# COURSE reactive block: the chance this NPC reads
	# an incoming STAB inside its radius and raises its stance — one roll per
	# incoming swing. Ladder knob: 0 early, up to 50% mid-ladder (the .tres).
	# Dummies never block (the gate is can_attack in the brain).
	brain.set("reactive_block_chance", config.npc_block_chance * 0.01)
	# ANTI-TURTLE read: per-swing chance to punch through a
	# HELD stance (the crush) instead of the normal swing roll. Ladder knob —
	# ascends with level (L10 = 50 for easy testing).
	brain.set("punch_on_block_chance", config.npc_punch_on_block_chance * 0.01)
	# COURSE action-mix knobs: the NPC's punch share
	# of swings and its combat-shuffle share of swing opportunities — per-level
	# (gentle L1, full strength from L3). Fractions 0..1, matching the brain's
	# export semantics directly.
	brain.set("punch_share", config.npc_punch_share)
	# COMBAT SHUFFLE threshold: a per-opportunity draw of
	# base ± 20 percentage points — streaky footwork tempo no fixed policy
	# prices. The base itself stays the per-level ladder knob (gentle L1,
	# full strength by L10), so the whole ladder inherits the variance.
	brain.set("shuffle_chance_min", maxf(0.0, config.npc_shuffle_chance - 0.2))
	brain.set("shuffle_chance_max", config.npc_shuffle_chance + 0.2)
	# READ-PHASE DRIFT: when the config defines a range, the
	# reactive-block chance re-rolls uniform(min..max) every 5 s in the brain
	# (phases) instead of using the fixed chance. -1 = fixed mode.
	if config.npc_block_chance_min >= 0.0:
		brain.set("reactive_block_reroll_min", config.npc_block_chance_min * 0.01)
		brain.set("reactive_block_reroll_max", config.npc_block_chance_max * 0.01)
	# COURSE cadence ladder: the NPC's swing cooldown
	# max, in physics frames. Slow tempo at L1 (90), normal combat tempo (30)
	# from L5 on — the .tres carry the ramp; unset = the brain default 30.
	brain.set("attack_cooldown_max", config.npc_attack_cooldown_max)
	# CSV-only telemetry of the spawn system (no wandb panel by
	# design — the spawned_* keys stay unmapped in the trainer): one counter tick
	# on the player side per NPC spawned, so the per-level variant rates are
	# readable straight from the CSV columns.
	_give_counter_team(_player_team(), StringName("spawned_" + variant))
	# Spawn facing: RR chance of a fully random rotation; otherwise FRONT-PRESENTED
	# — the NPC FACES the player's spawn. RR is in practice a dummy-facing knob
	# (guards/hunters self-correct within seconds; a dummy never turns), so RR falls
	# toward 0 as dummies get rare late in the ladder.
	#
	# NPCs are FRONT-PRESENTED, not back-presented: a guaranteed back-shot
	# from spawn concentrates the whole fight payoff into ONE decision window per win
	# (~0.15% of all windows carried positive reward — the value net fits the constant
	# cost sea instead, q_spread collapses to ~0.015, greedy performs worse than
	# random). Front-presenting makes the guaranteed fallback a multi-hit frontal grind
	# (~5 dense-paying windows per kill) while the rear one-shot stays the optimal,
	# EARNED skill — the agent must circle behind, which is the mission skill.
	#
	# The yaw is written to the SKIN, never to npc.rotation.y: the whole facing
	# stack (smooth_face_toward, the locomotion blend, the hurtbox's
	# _facing_of) treats skin.rotation.y as the WORLD yaw and assumes the entity
	# node's yaw is 0. Setting the entity node instead offsets everything the
	# NPC later does — attacks land at the spawn angle, the run animation plays
	# sideways — because the brain turns the skin toward world-yaw targets
	# without compensating the entity yaw.
	var yaw: float = 0.0
	var yaw_decided: bool = false
	if _rng.randf() < config.spawn_random_rotation * 0.01:
		yaw = _rng.randf() * TAU
		yaw_decided = true
	elif not player_positions.is_empty():
		var to_player: Vector3 = (player_positions[0] + arena_offset) - npc.global_position
		to_player.y = 0.0
		if to_player.length() > 0.0001:
			# Face TOWARD the player spawn: with -Z forward, atan2(-to_player.x,
			# -to_player.z) points the NPC's forward (-Z side) at the agent's spawn.
			yaw = atan2(-to_player.x, -to_player.z)
			yaw_decided = true
	if yaw_decided and npc.skin:
		npc.skin.rotation.y = yaw


## True when the RL manager is in TRAINING mode — decides auto-reset vs the HUD.
func _is_training() -> bool:
	var rlm: RLManager = _find_rl_manager()
	if rlm:
		return rlm.control_mode == Sync.ControlModes.TRAINING
	return false


## This arena's RLManager (used for the training-mode check).
func _find_rl_manager() -> RLManager:
	var parent: Node = get_parent()
	if parent:
		return parent.get_node_or_null("RLManager") as RLManager
	return null


## The scene's player (the player-side character) — used for the HUD and rewards.
func _find_player() -> Entity:
	for entity: Entity in _entities:
		if is_instance_valid(entity) and not entity.is_npc:
			return entity
	return null


## -- Teams --------------------------------------------------------------------

## The player side is the team of the scene's player (the non-NPC entity).
## With the usual layout that is team 0.
func _player_team() -> int:
	var r: Entity = _find_player()
	return r.team if r else 0


## Lives left for the player side — what the HUD shows.
func player_team_lives() -> int:
	return int(team_lives.get(_player_team(), 0))


## Starting lives for a team: the player side shares the difficulty's pool and
## respawns; NPC-only teams start at 0 (no respawn).
func _starting_lives_for(team: int) -> int:
	return _get_effective_starting_lives() if team == _player_team() else 0


## Reward every fighter on `team` (only agent controllers consume it).
func _reward_team(team: int, source: String) -> void:
	for entity: Entity in _entities:
		if is_instance_valid(entity) and entity.team == team:
			_give_reward(entity, source)


## Reward every fighter NOT on `team`.
func _reward_other_teams(team: int, source: String) -> void:
	for entity: Entity in _entities:
		if is_instance_valid(entity) and entity.team != team:
			_give_reward(entity, source)


## Notify every fighter on `team` (only agent controllers act on it).
func _notify_team(team: int, method: String) -> void:
	for entity: Entity in _entities:
		if is_instance_valid(entity) and entity.team == team:
			_notify_controller(entity, method)


## End the episode once at most one team still has anyone standing. A team with
## lives left still counts (one of its players will respawn), so the player losing
## their last life ends it even though the character is momentarily dead.
func _check_episode_end() -> void:
	if _game_over:
		return
	var standing: Array[int] = []
	for entity: Entity in _entities:
		if is_instance_valid(entity) and entity.is_alive and not standing.has(entity.team):
			standing.append(entity.team)
	for team in team_lives.keys():
		if int(team_lives[team]) > 0 and not standing.has(int(team)):
			standing.append(int(team))
	if standing.size() > 1:
		return
# 	if _log_rewards:
# 		print("[EPISODE] teams still standing: %s — player side (team %d) %s" % [
# 			str(standing), _player_team(),
# 			"WINS" if standing.has(_player_team()) else "is out"])
	if standing.has(_player_team()):
		_trigger_survive()
	else:
		_trigger_lost()


## Give a named reward to one fighter's controller (no-op for Human/NPC controllers).
func _give_reward(entity: Entity, source: String) -> void:
	if not is_instance_valid(entity):
		return
	# Only agent controllers accept rewards; Human/NPC controllers are ignored.
	# (The commented-out print below logged the ROUTING — the only reward visibility
	# in human play, where the player has no accumulator.)
	var ctrl: Node = entity.get_node_or_null("EntityController")
	var accepts: bool = ctrl != null and ctrl.has_method("give_reward")
# 	if _log_rewards:
# 		print("[REWARD] %-16s -> %-10s (team %d)%s" % [
# 			source, entity.name, entity.team,
# 			"" if accepts else "   [no accumulator — routed only, not paid]"])
	# Only agent controllers accept rewards; Human/NPC controllers are ignored.
	if accepts:
		ctrl.give_reward(source)


## Pure-telemetry counter: routes to give_counter — per-episode chart accumulation
## ONLY, never a paid reward (no policy impact).
func _give_counter(entity: Entity, source: String) -> void:
	if not is_instance_valid(entity):
		return
	var ctrl: Node = entity.get_node_or_null("EntityController")
	if ctrl != null and ctrl.has_method("give_counter"):
		ctrl.give_counter(source)


## The VALUE counter: like _give_counter but accumulates an amount (e.g. the real
## damage dealt) into the telemetry ledger only. NEVER touches _step_rewards (no
## policy impact). Enables ratio charts like damage_per_hit = enemy_damage /
## enemy_hits that read the alignment gradient level-independently.
func _give_counter_value(entity: Entity, source: String, amount: float) -> void:
	if not is_instance_valid(entity):
		return
	var ctrl: Node = entity.get_node_or_null("EntityController")
	if ctrl != null and ctrl.has_method("give_counter_value"):
		ctrl.give_counter_value(source, amount)


## Counter for every fighter on `team` — the give_counter analogue of _reward_team.
## NPCs have no controller, so NPC-side calls are no-ops.
func _give_counter_team(team: int, source: String) -> void:
	for entity: Entity in _entities:
		if is_instance_valid(entity) and entity.team == team:
			_give_counter(entity, source)


## A fighter left the map — count the fall so the telemetry can separate "died
## fighting" from "walked off the edge". Called from Entity._on_fell_out_of_map
## immediately before the standard death pipeline, which prices it as fall_death
## (not lost_life) via the _falling_entity flag set here.
func on_entity_fell(entity: Entity) -> void:
	_falling_entity = entity
	_give_counter(entity, "fall_deaths")


## A fighter self-stunned via the exhaustion rule (could not afford a costed move —
## attack/block/jump spam). Counted so stamina-mismanagement loops stay visible in
## the telemetry.
func on_entity_exhausted(entity: Entity) -> void:
	_give_counter(entity, "exhaustions")
	# NPC-side: the NPC's self-exhaustion slumps are a designed mechanic (its stab
	# costs stamina like everyone's). The NPC has no controller, so its slumps are
	# counted on the AGENT's controller (telemetry-only; the agent earns nothing
	# for the NPC being tired).
	if entity.is_npc:
		for e: Entity in _entities:
			if is_instance_valid(e) and e.team != entity.team:
				_give_counter(e, "npc_exhaustions")
	# The exhaustion self-stun IS a real stun (it holds an exploitable window like
	# any other), so it takes the stunned_taken path too. Reward 0.0; the counters
	# keep the rate charts.
	_give_reward(entity, "stunned_taken")
	_give_counter(entity, "stunned_taken")


## Computed-value reward: for terms whose value is calculated per event (the dense
## hit, the hit-taken penalty) rather than looked up in the dict. Same routing
## policy as _give_reward — only agent controllers accept.
func _give_reward_value(entity: Entity, source: String, value: float) -> void:
	if not is_instance_valid(entity):
		return
	var ctrl: Node = entity.get_node_or_null("EntityController")
	var accepts: bool = ctrl != null and ctrl.has_method("give_reward_value")
	if accepts:
		ctrl.give_reward_value(source, value)


## Call a method on a fighter's controller if it exists (e.g. on_lost / on_survive).
func _notify_controller(entity: Entity, method: String, args: Array = []) -> void:
	var ctrl: Node = entity.get_node_or_null("EntityController")
	if ctrl and ctrl.has_method(method):
		ctrl.callv(method, args)


## Has the current episode finished?
func is_game_over() -> bool:
	return _game_over


## World position of this arena — spawn points are local, so they need this offset.
func _get_arena_offset() -> Vector3:
	var parent: Node = get_parent()
	if parent:
		return parent.global_position
	return Vector3.ZERO


## Read team_lives lazily from ArenaController so timing of _apply_difficulty()
## relative to reset_all() is irrelevant. Falls back to @export starting_lives.
func _get_effective_starting_lives() -> int:
	var arena: Node = get_parent()
	if arena and arena.has_method("get_current_team_lives"):
		return arena.get_current_team_lives()
	return starting_lives


## Bring a player back after the death animation, at a spawn they didn't just use.
## Player-seat spawn heading. The entity node's yaw is the facing member the
## human camera rig and locomotion read — EXCEPT when a HardcodedBrain drives
## the seat: the facing stack (smooth_face_toward, the locomotion blend, the
## hurtbox's _facing_of) treats skin.rotation.y as the WORLD yaw and assumes
## the entity node's yaw is 0 — the same convention every NPC spawn follows
## (the NPC yaw below is written to the skin for exactly this reason). A
## scripted student keeps its heading on the skin instead, so the brain's
## world-yaw facing writes, the animations, and the spectator camera all stay
## aligned. The heading value is the same either way; only its home differs.
func _apply_player_facing(entity: Entity, yaw: float) -> void:
	if entity.controller is HardcodedBrain:
		if entity.skin:
			entity.skin.rotation.y = yaw
		entity.rotation.y = 0.0
	else:
		entity.rotation.y = yaw


func _respawn_player(player: Entity) -> void:
	await get_tree().create_timer(2.0).timeout  # match death animation duration
	if not is_instance_valid(player) or _game_over:
		return
	var sm: SpawnManager = _find_spawn_manager()
	var pos: Vector3 = Vector3.ZERO
	if sm:
		# Random spawn, excluding the one used last time. The team argument MUST be "":
		# no spawn point carries a team tag, so filtering by "player" matches nothing
		# and the call falls through to Vector3.ZERO (every respawn at the arena
		# centre).
		var local_pos: Vector3 = sm.get_random_spawn_excluding("", [_last_player_spawn])
		_last_player_spawn = local_pos
		pos = local_pos + _get_arena_offset()
	player.reset_to_spawn(pos)
	# Random facing on respawn too, matching reset_all().
	_apply_player_facing(player, _rng.randf() * TAU)
	if DEBUG:
		print("[RESPAWN] %s at %s | lives=%d" % [player.name, pos, player_team_lives()])


## Find the SpawnManager inside whatever environment is currently active.
func _find_spawn_manager() -> SpawnManager:
	var parent: Node = get_parent()
	if not parent:
		return null
	var env: Node = parent.get_node_or_null("Environment") as Node
	if env:
		for child: Node in env.get_children():
			var sm: SpawnManager = child.get_node_or_null("SpawnManager") as SpawnManager
			if sm:
				return sm
	return null


## Push the remaining episode time (seconds) to the HUD.
func _update_timer_ui(remaining: int) -> void:
	var ui := _get_ui()
	if ui and ui.has_method("update_timer"):
		ui.update_timer(remaining)
