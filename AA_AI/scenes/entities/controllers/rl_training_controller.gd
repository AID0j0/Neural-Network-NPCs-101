## [TRAINING] — RL agent controller (BTR). Drives one player entity.
##
## This is the bridge between the Godot game and the Python training loop:
##   get_obs()        → sends 84x84 grayscale image to Python via Sync
##   set_action()     ← receives discrete action (0-9) from Python via Sync
##   get_reward()     → accumulated per-step rewards sent to Python
##   give_reward()    ← called by GameManager when game events happen (catch, survive)
##
## Also handles curriculum forwarding: Python → update_curriculum() → ArenaController.
class_name RLTrainingController
extends AIController3D

## -- Pixel observation --
var camera_sensor: RGBCameraSensor3D

## -- Reward config — single source of truth for all reward values --
## The economy is CONSEQUENCE-PRICED: no designer bounties — the money follows
## what actually happens in the fight (damage, kills, stuns). Full design law:
## the dict's doc comment below; rationale/history: ziva_mds/reward_system.md.
## Current prices: terminals all 0.0 (events kept); kill 8.0,
## stunned_kill 10.0 (any REALLY-stunned kill — crit gate parked), death/fall
## -9.0, timeout -7; hits are FLAT money: +1.0 per landed
## hit, -1.0 per hit taken — no hp-fraction, no alignment, no stun multiplier
## (game_manager computes both); idleness costs 0.0 (the event
## stays wired for the CSV); approach once-pay +0.5; per-step total clamped to
## ±10 — any stunned killing step (flat hit 1 + kill 8 + stunned_kill 10)
## saturates the cap. The outcome-weighted economy: the flat kill (8.0) is
## the dominant single payoff; the how-gradient lives in
## the once-pays and the real-damage physics.
## The reward economy. PAID keys flow through give_reward / give_reward_value into
## _step_rewards (policy-visible); counter keys accumulate via give_counter into the
## telemetry ledger only. Godot reports the values to the trainer every step; per-step
## totals clamp to +/-10 (STEP_REWARD_LIMIT) - the biggest legitimate step (the kill
## step: dense 1.0 + kill 8.0 + stunned_kill 10.0, plus any once-pays landing in the
## same step) saturates the cap.
## DESIGN LAW - "pay for the how": flat repeatable money is kept small (dense 1.0
## mirrors hit-taken -1.0, so even exchanges pay nothing); the outcome money (kill 8,
## death -9, timeout -7) carries the engagement gradient; the bridge once-pays
## (first_hit/first_punch/block family) price DISCOVERY only, once per NPC per episode;
## the stun-game climax (stunned_kill) prices the setup->kill chains. Setup moves are
## never paid per-use (direct setup prices become farms): their value is mediated
## through the damage they enable. Rationale and full change history:
## ziva_mds/reward_system.md (CURRENT PRICES block).
@export var rewards: Dictionary = {
	# 0.0 - redundant with the kill in a 1v1 (1 life) and would eat climax clamp headroom.
	# The EVENTS still fire: episode flow, win-ratio telemetry, trainer resets.
	"episode_won": 0.0,
	# 0.0 - see episode_won: the terminal money lives in enemy_killed/lost paths.
	"episode_lost": 0.0,
	# -9.0 - the death penalty. Sized far ABOVE the whole once-pay stack
	# (first_regular_block 1.5 + first_perfect_block 3.5 + first_punch 0.0
	# = 5.0): any collect-then-die episode nets clearly negative and the
	# park-and-die exit (suicide-rearm) stays closed — you cannot take the
	# jackpot to the grave. Any future once-pay raise must carry this value
	# with it. With timeout_penalty (-7) every non-fighting exit stays priced
	# worse than fighting; death is the single deepest price in the economy.
	# Counted: the per-episode death-rate chart.
	"lost_life": -9.0,
	# -9.0 - dying by leaving the map: pays EXACTLY what a combat death pays, so no death path leaves
	# the arena with the jackpot.
	# The training envs are fully walled (no walk-off edge); the NaN-position
	# kill-plane route is the only realistic trigger — priced closed anyway.
	# Own key so map-falls keep their own count column and count_lost_life
	# stays a pure combat-death signal. Counted.
	"fall_death": -9.0,
	# 8.0 - THE kill bonus: the outcome-weighted
	# economy. The kill carries the fight's income outright — finishing by
	# any means is worth far more than everything else in the episode combined.
	# Flat-terminal caveat: every point here is a point without a how-gradient —
	# at 8.0 the flat kill OUTPAYS the best single skill payoff (rear one-shot
	# dense 6.5): engagement first, the how-gradient stays in the
	# dense and once-pays as the sub-clamp ratios. Anchors the exit prices
	# (lost_life -9, timeout -7 sit far below it). At the ±10 clamp the kill is
	# INVISIBLE at the top (the rear one-shot 6.5 + 8.0 saturates), so its
	# effect is on the sub-clamp ratios only.
	"enemy_killed": 8.0,
	# COMPUTED per hit in game_manager.on_enemy_hit_dense (never from this value):
	# FLAT: every landed STAB pays exactly
	# +1.0, computed in game_manager.on_enemy_hit_dense — no hp-fraction weight,
	# no alignment gradient, no stun multiplier (the stun game's pay lives in
	# stunned_kill alone). Mirrored with the -1.0 hit-taken: even stab trades
	# net zero, so defense/spacing become the way to win exchanges. Stab-only:
	# landed punches are routed around this (HitData.is_punch). Chart placeholder.
	"enemy_lost_hp": 1.0,
	# 10.0 - the stun-game climax: paid whenever a victim
	# dies REALLY stunned — ANY kill in a stun window (punch/perfect block stun or
	# exhaustion); the deep-rear crit leg is parked with the alignment
	# gradients. Farm-safe: stuns cost stamina to produce and each victim
	# dies once. Mostly clamp-hidden: the real killing step (dense 1 + kill 8
	# + this) saturates the ±10 cap either way, so the premium reads on the
	# chart and the sub-clamp weak-hit cases.
	"stunned_kill": 10.0,
	# telemetry-only - counts hits landed in stunned windows (the combo-usage rate
	# chart). With the flat dense there is no bonus pay for these; the key is the counter for
	# the stun-window discipline watch. Never touches _step_rewards.
	"stunned_victim_damage": 1.0,
	# 0.0 - setup moves are never paid directly: a price on the setup pays without a
	# terminal event and becomes a farm. The punch's value is MEDIATED - a really
	# stunned victim opens the stunned_kill climax and cannot fight back. Counted.
	"successful_stun": 0.0,
	# 0.0 - blocking is purely instrumental (stay alive to deal damage); the
	# gameplay prices are the 20-stamina entry, and the guard crush (the punch
	# through any stance) punishes turtling — absorbs are free (turtle-friendly
	# blocking). Counted: the block-rate chart.
	"successful_block": 0.0,
	# 0.0 - same mediated-value rule: the catch pays nothing, the counter-stun window
	# it opens is the value (6.0 s for the agent attacker; the course's
	# npc_counter_stun ladder for an NPC attacker). The mechanic is a
	# block entry catching a hit in its first 0.32 s, not a weapon deflection.
	# Counted: the perfect-block-rate chart.
	"perfect_block": 0.0,
	# 1.0 - THE standing penalty, computed per hit in game_manager.on_player_damaged:
	# FLAT -1.0 per STAB taken — no hp-fraction weight,
	# no behind premium. Mirrored with the +1.0 dense: even trades net zero.
	# This term is the contrast teacher: with no negative anywhere, the value
	# function flattens into an action-indifferent pancake. Punches received are
	# excluded here — they pay punch_taken below (their damage is a 1 HP chip).
	"player_lost_hp": 1.0,
	# -0.1 - the flat price of RECEIVING a punch. The punch's full
	# reward-side price: the 1 HP chip flows through the combat pass, but no
	# hit-taken ledger, no stun premium (an open-victim punch stuns nobody).
	# Pure cost — the agent can only reduce it by blocking/spacing, never farm
	# it (the NPC punches on its own decision mix). Counted: the received-
	# pressure rate in the CSV.
	"punch_taken": -0.1,
	# 0.0 - a missed swing costs stamina and, eventually, the exhaustion self-stun; no
	# reward price on top. Counted: the attack-spam watch.
	"whiff": 0.0,
	# 0.0 - no per-second block price: entry costs 20 stamina, absorbs are
	# stamina-FREE (turtle-friendly blocking), and the
	# guard crush (the punch through any stance) is the designed turtle
	# counter. Key stays wired (get_reward reads it; 0.0 = no-op).
	"block_hold": 0.0,
	# 1.0 - telemetry-only COUNT key: deep-rear HITS (facing_dot > 0.5), kill or not.
	# BTR divides the per-episode sum by this value for the backstab-hit chart.
	"successful_backstab": 1.0,
	# 1.0 - telemetry-only: hits the agent landed (the dense is computed, so its count
	# is not recoverable by division). The 'zero while games climb = NPC broken'
	# tripwire.
	"enemy_hits": 1.0,
	# 1.0 - telemetry-only: hits the agent absorbed (both angles). The survival watch.
	"player_hits_taken": 1.0,
	# 1.0 - telemetry-only: NPC fire that CONNECTED with this agent — swings absorbed
	# by a block (plain or perfect-blocked) plus swings that landed. The denominator for the
	# perfect-block-vs-fire readout: count_perfect_block / count_fire_taken detects
	# toggle-fishing (perfect blocks >> fire supply) and measures the pocket (fire supply
	# itself). CSV-only (deliberately no wandb panel).
	"fire_taken": 1.0,
	# 1.0 - telemetry-only (COURSE): the agent's swings absorbed by NPC block
	# stances — how much of the agent's fire the reads eat. Watch it FALL as
	# the counter-play forms. CSV-only.
	"stabs_blocked": 1.0,
	# 1.0 - telemetry-only (COURSE): the NPC read FIRED (a stance raised off
	# an incoming stab windup), whether or not an absorb follows. The paired
	# read with stabs_blocked disambiguates the two failure layers:
	# reads>0 + stabs_blocked==0 = the read fires but the absorb/count layer
	# breaks; reads==0 = the read never fires under training conditions
	# (eligibility gap — e.g. the brain's not-busy gate vs agent spam).
	# CSV-only.
	"reactive_reads": 1.0,
	# 1.0 - telemetry-only (COURSE): punches landed THROUGH a blocking NPC's
	# stance (the guard crush — "block does not stop the fist"). The paired
	# read with stabs_blocked: counter-play has formed when stabs_blocked
	# falls and this + the punch action-share rise. CSV-only.
	"guard_crush": 1.0,
	# 0.0 - telemetry-only: physics frames of pure
	# search before the FIRST window with any alive NPC in view/reach — the
	# per-episode search cost as a number, so "does finding eat too much of the
	# 4000-frame clock?" is a histogram instead of an anecdote. Accumulated
	# in get_reward() as raw frames (the dict value stays 0.0 — never a reward);
	# a spawn-in-sight episode scores ~0. Never-sighted episodes record nothing
	# (their story lives in the timeout column — the two reads pair up).
	# CSV-only.
	"search_frames": 0.0,
	# 0.0 - telemetry-only: the buffer-composition
	# counters. Per-episode physics frames spent in each context —
	# blind (no alive NPC in view or reach), sight (in view cone, out of
	# reach), contact (within the 3 m reach circle). The three sum to the
	# episode's frame budget, so the CSV's mean_ columns give the
	# transition-weighted data distribution directly (episode rates lie;
	# these are the buffer's actual composition).
	# Accumulated in get_reward(); dict values stay 0.0 (never rewards).
	# CSV-only.
	"context_blind_frames": 0.0,
	"context_sight_frames": 0.0,
	"context_contact_frames": 0.0,
	# 0.0 - telemetry-only: one tick per still-window spent by a
	# MOVER NPC (can_move brains — hunters) at ~zero net displacement — the
	# NPC-wedge timeout suspect, made measurable. High values + high timeouts =
	# wedged chasers are eating the search clock. CSV-only.
	"npc_stuck": 0.0,
	# 1.0 - telemetry-only: deaths by leaving the map (high early share = fresh agents
	# walking off the edge).
	"fall_deaths": 1.0,
	# 1.0 - telemetry-only VALUE counter: the REAL damage dealt per landed hit.
	# BTR's damage_per_hit = this / enemy_hits is an angle readout. The
	# base damage is course-scaled (player_attack_damage: 25 early, 20
	# from L10), so the readout is LEVEL-DEPENDENT: pinned at the level's base
	# = pure frontal, ~6x base = full-rear. Compare within a level.
	"enemy_damage": 1.0,
	# 1.0 - telemetry-only: crit KILLING blows only - real one-hit backstab kills.
	# THE mission-progress chart; zero until the agent genuinely backstabs.
	"deadly_backstab": 1.0,
	# 1.0 - telemetry-only: the NPC's self-exhaustion slumps (its stab costs stamina
	# like everyone). The slump-cadence chart - counted on the agent's controller
	# because the NPC has none.
	"npc_exhaustions": 1.0,
	# 1.0 - telemetry-only: which variant this episode's NPC spawned as. One tick
	# per NPC on exactly one of the three keys (GameManager._apply_npc_variant).
	# CSV-only watch of the spawn system — deliberately NOT mapped to any wandb
	# panel; the per-level rates are readable straight from the CSV columns.
	"spawned_dummy": 1.0,
	"spawned_guard": 1.0,
	"spawned_hunter": 1.0,
	# -7.0 - the timeout price. Two jobs in one:
	# it closes the park-and-outlast exit after a collected once-pay AND prices
	# the walk-stall corner negative. Margin check: the pure-park ceiling
	# at 1v1/dense spawns is ~+2.3 gross (block once-pays ~1.4 expected +
	# prox 0.5 + DMR ~0.4) vs -7 = still clearly negative; the full-map DMR
	# stack does not exist at 1v1, so the corner is closed by geometry.
	# Re-check if spawns/DMR ever scale up. Counted: the stall watch.
	"timeout_penalty": -7.0,
	# 0.0 - being stunned costs nothing beyond the hit that caused it (already priced by
	# player_lost_hp). Counted: the 'stunned for free' watch.
	"stunned_taken": 0.0,
	# 1.0 - telemetry-only: the agent's SELF-stuns (could not afford a costed move -
	# attack/block/jump spam). Makes stamina-mismanagement loops visible in the CSV.
	"exhaustions": 1.0,
	# -0.08 — the mario-kart-style wedge detector.
	# Being WEDGED (net movement < still_move_distance
	# over a ~20 s window — which includes running-against-wall, the net
	# displacement is ~0) costs more per window than the off_target drip
	# (0.02), so breaking line of sight to unstick is always the cheaper move.
	# NOT a constant sea: it
	# fires only while genuinely stuck and dies the moment the entity moves
	# again. Deactivated inside the 3 m NPC circle (the same
	# exemption family as off_target/DMR — a fight contains legit micro-
	# positioning), and respawns/teleports never count (movement by teleport).
	"standing_still": -0.08,
	# 0.0 — the idleness cost is ZEROED, mechanism kept wired:
	# get_reward() still runs the per-window subtraction below; it simply
	# subtracts 0.0. Why zero: a constant
	# per-window cost sea dominated the value function's fit — the net learned
	# "existing costs ~-0.006/window" and collapsed action-blind (q_spread ~0.015,
	# greedy worse than random). Emptying the sea makes the event/outcome spikes
	# the only nonzero signal left. Consequence: idleness itself no longer bleeds
	# value — stalls are priced only by timeout_penalty; re-audit the margins on
	# any further economy change. Staring at the NPC from afar is a safe ZERO
	# (in-view = no off_target drip); the fight's income is the only pull.
	"idle_window": 0.0,
	# 0.5 - the approach once-pay: the first entry into the 6 m radius
	# (PROXIMITY_RADIUS) around a
	# given NPC pays once per episode (per NPC; not re-payable on leave/re-enter;
	# re-arms only on a NEW NPC instance — NPC teams never respawn today, so the
	# episode reset in begin_episode() is the whole lifecycle. When waves/respawn
	# ever arrive, this is the re-arm point).
	# The faucet dies on collection and is bound to a new
	# opponent (goal-completion); capped at 0.5/ep with one NPC.
	"proximity_bonus": 0.5,
	# DMR — distance milestone reward: the approach corridor's own gradient.
	# Paid once per 0.15 m of NEW RECORD closeness to an NPC (ratchet: only new
	# minima pay; re-approach after retreat collects nothing). The ladder gives
	# the corridor the action-differentiating signal it lacked, so direction is
	# learnable. Sizing: 0.01/milestone = 0.067/m — fight payoffs
	# stay 2.5-7x above any walk; the accepted risk is a mildly positive
	# walk-then-timeout episode on far spawns at dummy-heavy levels (worst case
	# +0.76/ep), mitigated by the ratchet (no re-collection) and by guards/
	# hunters punishing walkers physically. KEEP IN SYNC: the 0.01 here and
	# DMR_STEP below are one design — re-tune them together, and keep the
	# ladder under the kill chain (ladder_total(D_max) + 0.5 arrival < 7.5
	# kill chain).
	"distance_milestone": 0.01,
	# Engagement once-pay: 1.0 — the FIRST hit this agent
	# lands on a given NPC, re-armed per episode (try_first_hit below).
	# At fresh skill a lone hit's +1.0
	# dense reward is real but easy to drown against the -7 timeout baseline,
	# and the once-pay roughly doubles the first-hit event so the attack's
	# value signal survives the opening phase. Once-pay stack is 6.0 (1.0 here
	# + 1.5 regular block +
	# 3.5 perfect block + 0.0 punch) — still under the -9 death penalty rule.
	# Counted: the CSV's engagement readout keeps its meaning.
	"first_hit_per_npc": 1.0,
	# Bridge once-pays (the punch -> walk behind -> kill combo needs both
	# halves discovered): first_punch pays the FIRST real stun this agent
	# lands on a given NPC (a landed punch); first_perfect_block pays the
	# first perfect block against a given NPC's attack. Separate gates, so
	# one NPC can pay both; once per NPC instance per episode (re-arms in
	# begin_episode).
	# RULE: these gates re-arm EVERY
	# EPISODE, so a once-pay is a RECURRING faucet, not a bounded one. What
	# holds them safe is not their size — it is
	# that every non-fighting exit is priced worse than fighting (lost_life
	# -9.0 pays MORE than the whole once-pay stack combined — the jackpot never
	# leaves the arena with the agent; timeout -7 dwarfs any stall), so a
	# once-pay can only be collected at full value by fighting through: a fast
	# kill re-arms the next one.
	# 0.0: no punch subsidy — block must be
	# mechanically real to form, not priced into existence. The punch is
	# discoverable only through
	# its mechanics (the crush window = free hits), never through price.
	# The event still
	# fires and the per-NPC dedupe gate still runs, so punch usage stays
	# counted in the telemetry; it just pays nothing. Design law: price is
	# a formation lever, and removing it entirely is the strongest form of
	# that test.
	"first_punch_per_npc": 0.0,
	# first_regular_block 1.5: the block
	# family's discoverability nudge — the first ABSORBED block per NPC (any
	# catch, not just the 0.32 s perfect block window). One blocked stab
	# outpays one landed stab (dense 1.0): blocking-at-contact is the better
	# opening exchange. Park check: the once-pay block stack (1.5 + 3.5
	# = 5.0) stays under the -7 timeout, so park-and-collect stays negative.
	"first_regular_block_per_npc": 1.5,
	# first_perfect_block 3.5: still the
	# headline once-pay. Stack law: full once-pay stack 6.0
	# (1.0 hit + 0.0 punch + 1.5 regular + 3.5 here) < the -9 death penalty;
	# the park-relevant block-only stack 5.0 < the -7 timeout — both hold.
	"first_perfect_block_per_npc": 3.5,
	# Off-target drip: a per-window COST while no alive NPC in
	# this arena is "engaged", where ENGAGED means: inside the forward
	# 40-degree view cone (the obs camera sees
	# far wider; diagonal approaches must not be taxed), OR within 3 m (the
	# near-zone circle — the fight is never taxed; COURSE: the 120-degree
	# rear-segment variant is parked for the backstab return). The drip only
	# bites where the search skill is the lesson: far spawns and later levels.
	# Gives "keep/bring the target into view" a continuous advantage (without
	# it turn shares collapse to nothing — searching is unlearnable).
	# SIGN TRAP: like idle_window, this is the MAGNITUDE of a cost — get_reward()
	# SUBTRACTS it. Deliberately independent of the idle cost (both can fire in
	# the same window): staring at the NPC from afar must not become a safe
	# zero. Windows with no alive NPC are never charged.
	# 0.02: at ~0.15/s a 2 s circle transit costs ~0.3 and the drip can
	# shape the circle.
	"off_target": 0.02,
	"action_repeat": 8,  # overwritten in _ready() from RLManager
}


## -- GameManager reference (set by Entity) --
var game_manager: GameManager

## -- Action cache (set by Sync, read by Entity). -1 = idle (no Sync command yet).
var _cached_action_id: int = -1

## -- Per-step reward accumulation --
var _step_rewards: Dictionary = {}

## Approach once-pay bookkeeping: NPC instance ids already paid this episode
## (proximity_bonus is once per NPC — leaving and re-entering the radius pays
## nothing; the list clears with the episode in begin_episode()).
var _proximity_paid: Array[int] = []

## First-hit once-pay bookkeeping: NPC instance ids already paid this episode
## (the list clears with the episode in begin_episode(), alongside the other
## episode-scope state — the repositioner owns the re-arm).
var _first_hit_paid: Array[int] = []
var _first_punch_paid: Array[int] = []

## search_frames telemetry state (see the dict entry): per-episode search
## length in windows, closed by the first in-view window.
var _search_windows_elapsed: int = 0
var _sight_found: bool = false
var _first_block_paid: Array[int] = []
var _first_regular_block_paid: Array[int] = []

## Approach once-pay radius (metres). 6.0: with spawn_nearby in near mode the
## NPC lands 2.2-12 m from the agent, so the bonus pays just before first contact
## (frame 1 for the closest spawn pairs) and teaches "you belong near the NPC"
## (free pay; the once-per-NPC rule keeps it unexploitable).
const PROXIMITY_RADIUS: float = 6.0

## DMR milestone size (metres). One half of a paired design — the other is
## the "distance_milestone" dict value (0.01): one milestone = 0.15 m of new
## record closeness to an NPC. KEEP IN SYNC with the dict value; see the design
## audit in the dict comment above.
const DMR_STEP: float = 0.15

## Best (minimum) XZ distance ever reached to each NPC this episode, by NPC
## instance id. The DMR ratchet: only beating the record pays; the baseline is
## set on first sight (no free pay); cleared with the episode in begin_episode().
var _dmr_best: Dictionary = {}

## Per-episode total paid by each reward key, sent to Python every step. The trainer takes the
## value on the step the episode ends (it can see that via busy_lost_won), and the accumulator is
## cleared when the episode resets - see set_done_false(). Godot reports raw numbers; the Python
## side does all the arithmetic (ziva_mds/metrics_plan.md).
var _reward_sums: Dictionary = {}

## -- Camera turn speed (matches HardcodedBrain default) --
var _turn_speed: float = 0.05

## -- Info sent to Python --
var _info_sent_counter: int = 0
@onready var _info_dict_for_python: Dictionary = {"experiment_rewards": rewards}

## -- Training flags (mirrors SpaceInvaders) --
var training_with_btr: bool = true
var restart_game_pending: bool = false
var won_lost_pending: bool = false
var busy_lost_won: String = "busy"

## -- Zero observation fallback --
@onready var ZERO_OBS: Dictionary = {"obs": "".rpad(84 * 84 * 2, "0")}


func _ready() -> void:
	super._ready()
	# Read actual action_repeat from RLManager (not the hardcoded default)
	var rlm: RLManager = _find_rl_manager()
	if rlm:
		rewards["action_repeat"] = rlm.action_repeat



# -- Entity-compatible interface (called by Entity._physics_process) --
# Named get_entity_action to avoid conflict with AIController3D.get_action() -> Array
func get_entity_action(_obs: EntityObservation) -> EntityAction:
	return _discrete_to_entity_action(_cached_action_id)


# -- AIController3D overrides (called by Sync node) --

## [godot_rl] The agent's observation: one 84x84 grayscale camera frame, hex-encoded.
## Returns a zero image until the camera sensor is ready.
func get_obs() -> Dictionary:
	if not camera_sensor or not is_instance_valid(camera_sensor.sub_viewport):
		return ZERO_OBS
	var texture: ViewportTexture = camera_sensor.sub_viewport.get_texture()
	if texture == null:
		return ZERO_OBS
	var img: Image = texture.get_image()
	img.convert(Image.FORMAT_L8)

	var obs_string: String = img.get_data().hex_encode()
	return {"obs": obs_string}


## [godot_rl] Shape of the observation: 1 channel, 84x84 — the largest resolution
## at which the full-size replay buffer still fits the training machine's RAM.
func get_obs_space() -> Dictionary:
	return {
		"obs": {
			"size": [1, 84, 84],
			"space": "box"
		}
	}


## [godot_rl] The action space. Python reads the size from this handshake, so any change
## restarts training from scratch. The table (and its size) live in AgentActions so the
## ONNX brain (in-engine inference) cannot drift from what training used.
func get_action_space() -> Dictionary:
	return {
		"action": {
			"size": AgentActions.COUNT,  # 10 actions, JUMP included
			"action_type": "discrete"
		}
	}


## [godot_rl] Cache the action id Python chose; read back in get_entity_action().
func set_action(action_dict) -> void:
	_cached_action_id = int(action_dict["action"])


## Per-step reward clamp, at ±10. Two roles: a sanity guard against bug-scale
## spikes, and the deliberate climax ceiling — the biggest legitimate step (the
## kill step: dense 1.0 + kill 8.0 + stunned_kill 10.0, plus any once-pays
## landing in the same step) saturates it. Anything beyond is a bug, not a
## reward.
const STEP_REWARD_LIMIT: float = 10.0


## [godot_rl] Sum (and clear) the rewards accumulated since the last step.
func get_reward() -> float:
	# Approach once-pay: checked FIRST so a fresh approach payment lands in
	# this window (and exempts it from the idleness cost below). Per NPC, once
	# per episode — see _check_proximity().
	_check_proximity()
	# DMR: milestone crossings pay into this window (each crossing is a
	# reward event, so a closing window is exempt from the idle cost below).
	_check_distance_milestones()
	var total: float = 0.0
	for key in _step_rewards.keys():
		total += _step_rewards[key]
	# Idleness cost (idle_window, currently 0.0): a decision window in which NOTHING
	# happened is charged the time cost — the anti-turtle pressure that reaches where
	# discounted terminals cannot. Skipped whenever any event fired (a hit, a
	# hit-taken, a whiff, a stun, a block, an approach payment): anything the
	# agent did or suffered already teaches, and active-but-unrewarded windows
	# are priced by their own mechanics (whiffs cost stamina, blocks drain it).
	# SIGN: the dict value is the magnitude of a COST — it is SUBTRACTED here
	# (adding it would PAY the agent for idling). Applied here
	# rather than via give_reward, but ALSO accumulated into _reward_sums (as a
	# negative, so the CSV ledger reconciles with the episode totals).
	# get_reward() is called once per Sync exchange (sync.gd), i.e. exactly once
	# per action_repeat window.
	if _step_rewards.is_empty():
		var idle_cost: float = rewards["idle_window"]
		total -= idle_cost
		_reward_sums["idle_window"] = _reward_sums.get("idle_window", 0.0) - idle_cost
	# Off-target drip: charged while no alive NPC in this arena is in view or
	# in reach. Deliberately INDEPENDENT of the idle cost above — the drip does
	# not exempt the window from idle (staring at the target from afar bleeds
	# both) and reward events do not stop the drip (a whiff at a wall while
	# blind is still off-target). SIGN: cost magnitude, SUBTRACTED like
	# idle_window, accumulated into _reward_sums as a negative.
	# search_frames telemetry rides the same check: the first in-view window
	# closes the search phase at windows_elapsed * action_repeat frames
	# (limbo windows — no alive NPC anywhere — count as found: there is nothing
	# left to search for and the counter must not grow into the death pause).
	var in_view_or_reach: bool = _target_in_view_or_reach()
	# Buffer-composition counters: one frame-window lands in
	# exactly one context bucket; the three sum to the episode's frame budget.
	# The drip path above keeps its own limbo exemption — the counters
	# deliberately do not (post-kill frames are no-target data).
	var ctx: int = _context_state()
	var ctx_key: String = "context_blind_frames"
	if ctx == CONTEXT_SIGHT:
		ctx_key = "context_sight_frames"
	elif ctx == CONTEXT_CONTACT:
		ctx_key = "context_contact_frames"
	_reward_sums[ctx_key] = _reward_sums.get(ctx_key, 0.0) \
			+ float(int(rewards["action_repeat"]))
	if not _sight_found:
		if in_view_or_reach:
			_sight_found = true
			_reward_sums["search_frames"] = _reward_sums.get("search_frames", 0.0) \
					+ float(_search_windows_elapsed * int(rewards["action_repeat"]))
		else:
			_search_windows_elapsed += 1
	if not in_view_or_reach:
		var off_cost: float = rewards["off_target"]
		total -= off_cost
		_reward_sums["off_target"] = _reward_sums.get("off_target", 0.0) - off_cost
	# Block-hold (value 0.0 — a no-op today; blocking already self-stuns through the
	# stamina drain): charged per second while actively blocking (plain "block"
	# only — block_reaction is the impact anim, not a held shield). SIGN TRAP:
	# like idle_window, the dict value is the magnitude of a COST — get_reward()
	# must SUBTRACT it if this is ever re-enabled (a positive add would PAY for
	# blocking). Applied there like idle_window so it never pollutes the
	# per-event telemetry; scaled to real seconds by action_repeat.
	var controlled_entity: Entity = get_parent() as Entity
	if controlled_entity and controlled_entity.combat and controlled_entity.combat.current_move \
			and controlled_entity.combat.current_move.move_name == "block":
		total += rewards["block_hold"] * (float(rewards["action_repeat"]) / 60.0)
	_step_rewards.clear()
	return clamp(total, -STEP_REWARD_LIMIT, STEP_REWARD_LIMIT)


func zero_reward() -> void:
	_step_rewards.clear()


## Approach once-pay: the FIRST entry into the 6 m radius (PROXIMITY_RADIUS)
## around a given NPC
## pays proximity_bonus once (give_reward exempts the window from the idleness
## cost and feeds the per-episode sums ledger). Alive, same-arena NPCs only —
## corpses and other arenas must not pay or block. One NPC per episode today;
## the per-instance id list is the waves-ready shape (see the dict comment).
func _check_proximity() -> void:
	var self_entity: Entity = get_parent() as Entity
	if not self_entity or not self_entity.combat or not self_entity.combat.is_alive:
		return
	for node: Node in get_tree().get_nodes_in_group("entities"):
		var other: Entity = node as Entity
		if other == null or other == self_entity or not other.is_npc:
			continue
		if not other.combat or not other.combat.is_alive:
			continue
		if other.arena != self_entity.arena:
			continue
		var other_id: int = other.get_instance_id()
		if _proximity_paid.has(other_id):
			continue
		if self_entity.global_position.distance_to(other.global_position) <= PROXIMITY_RADIUS:
			_proximity_paid.append(other_id)
			give_reward("proximity_bonus")


## DMR — the approach ladder. For each alive NPC in this arena: the first
## sighting sets the ratchet baseline (no pay); every later window whose planar
## distance beats the record pays 0.01 per DMR_STEP of NEW threshold crossed.
## Windows that close without crossing a new threshold pay nothing now but keep
## their sliver banked in the un-updated record — the next crossing pays it, so
## no distance is ever lost. Closings that do NOT beat the record (re-approach
## after a retreat, circling at constant range) pay nothing by design: that is
## the farm-proofing (back-and-forth collects the ladder exactly once).
func _check_distance_milestones() -> void:
	var self_entity: Entity = get_parent() as Entity
	if not self_entity or not self_entity.combat or not self_entity.combat.is_alive:
		return
	for node: Node in get_tree().get_nodes_in_group("entities"):
		var other: Entity = node as Entity
		if other == null or other == self_entity or not other.is_npc:
			continue
		if not other.combat or not other.combat.is_alive:
			continue
		if other.arena != self_entity.arena:
			continue
		var to_other: Vector3 = other.global_position - self_entity.global_position
		to_other.y = 0.0
		var dist: float = to_other.length()
		var other_id: int = other.get_instance_id()
		if not _dmr_best.has(other_id):
			_dmr_best[other_id] = dist
			continue
		var best: float = _dmr_best[other_id]
		if dist < best:
			var crossed: int = int(floor(best / DMR_STEP) - floor(dist / DMR_STEP))
			if crossed > 0:
				for i in range(crossed):
					give_reward("distance_milestone")
				_dmr_best[other_id] = dist


## Off-target drip geometry: true when any alive NPC in this arena is inside
## the forward OFF_TARGET_CONE, or within OFF_TARGET_REACH (the stab-zone
## exemption — the backstab maneuver must never be taxed). Also true when no
## alive NPC exists at all (no target = nothing to search for; end-of-episode
## and limbo windows are never charged).
## 40°: the obs camera sees far wider than the sector, so a narrower cone would
## tax the agent for diagonal approaches/obstacle-avoidance while the NPC is
## still plainly visible in the pixels. 40° keeps the sector well inside the
## camera's actual FOV while preserving the search teacher (a target outside
## 40° is genuinely off-screen).
const OFF_TARGET_CONE: float = 40.0
const OFF_TARGET_REACH: float = 3.0
## Rear-segment variant of the near-zone exemption (currently PARKED with the
## backstab channels): inside 3 m the
## drip would stop only when this agent stands in the target's back arc (120° wide,
## centred on directly behind) — crossing
## the target's sides mid-circle would bleed the drip; reaching its back stops it.
## (The active near-zone exemption is the full circle, and the view-cone
## exemption above still exempts a target this
## agent is looking at — the segment only shapes the close-range blind spots.)
const OFF_TARGET_REAR_SEGMENT: float = 120.0

func _target_in_view_or_reach() -> bool:
	var self_entity: Entity = get_parent() as Entity
	if not self_entity or not self_entity.combat or not self_entity.combat.is_alive:
		return true
	# The view is a COMPOSITE (entity yaw + camera orbit yaw) — the same lesson as
	# Entity.reset_view_to_facing(): measuring the entity member alone desyncs from
	# the pixels after the first camera turn. The pivot camera's world transform
	# is the canonical view (the obs sensor copies it every physics tick), so it is
	# what the network actually sees.
	var view_fwd: Vector3
	var pivot_cam: Node3D = null
	if self_entity.camera_pivot:
		pivot_cam = self_entity.camera_pivot.get_node_or_null("Camera3D") as Node3D
	if pivot_cam:
		view_fwd = -pivot_cam.global_transform.basis.z
	else:
		view_fwd = -self_entity.global_transform.basis.z
	view_fwd.y = 0.0
	var any_alive: bool = false
	for node: Node in get_tree().get_nodes_in_group("entities"):
		var other: Entity = node as Entity
		if other == null or other == self_entity or not other.is_npc:
			continue
		if not other.combat or not other.combat.is_alive:
			continue
		if other.arena != self_entity.arena:
			continue
		any_alive = true
		var to_other: Vector3 = other.global_position - self_entity.global_position
		to_other.y = 0.0
		# COURSE: the near-zone exemption is the full CIRCLE — any alive NPC within 3 m exempts the
		# drip, regardless of angle (the near-zone fight is never taxed). The
		# rear-SEGMENT variant (_agent_in_rear_segment below) is PARKED with
		# the rest of the backstab channels for the return.
		if to_other.length() <= OFF_TARGET_REACH:
			return true
		if view_fwd.angle_to(to_other) <= deg_to_rad(OFF_TARGET_CONE):
			return true
	return not any_alive

## Buffer-composition context classifier: one of
## CONTEXT_BLIND (no alive NPC in view or reach — includes the post-kill
## limbo, which IS no-target data), CONTEXT_SIGHT (some alive NPC in the
## view cone but none within reach), CONTEXT_CONTACT (some alive NPC
## within the 3 m reach circle). TELEMETRY-ONLY: deliberately NOT shared
## with _target_in_view_or_reach above, whose limbo semantics differ (the
## drip exempts the post-kill limbo; the counters do not, because
## post-kill frames are real no-target data for the buffer's composition).
const CONTEXT_BLIND: int = 0
const CONTEXT_SIGHT: int = 1
const CONTEXT_CONTACT: int = 2

func _context_state() -> int:
	var self_entity: Entity = get_parent() as Entity
	if not self_entity or not self_entity.combat or not self_entity.combat.is_alive:
		return CONTEXT_BLIND
	# The view is a COMPOSITE (entity yaw + camera orbit yaw) — the same lesson as
	# Entity.reset_view_to_facing(): measuring the entity member alone desyncs from
	# the pixels after the first camera turn. The pivot camera's world transform
	# is the canonical view (the obs sensor copies it every physics tick), so it is
	# what the network actually sees.
	var view_fwd: Vector3
	var pivot_cam: Node3D = null
	if self_entity.camera_pivot:
		pivot_cam = self_entity.camera_pivot.get_node_or_null("Camera3D") as Node3D
	if pivot_cam:
		view_fwd = -pivot_cam.global_transform.basis.z
	else:
		view_fwd = -self_entity.global_transform.basis.z
	view_fwd.y = 0.0
	var in_sight: bool = false
	for node: Node in get_tree().get_nodes_in_group("entities"):
		var other: Entity = node as Entity
		if other == null or other == self_entity or not other.is_npc:
			continue
		if not other.combat or not other.combat.is_alive:
			continue
		if other.arena != self_entity.arena:
			continue
		var to_other: Vector3 = other.global_position - self_entity.global_position
		to_other.y = 0.0
		# COURSE: the near-zone check is the full CIRCLE — any alive NPC within 3 m is CONTACT,
		# regardless of angle (the near-zone fight is never taxed). The
		# rear-SEGMENT variant (_agent_in_rear_segment below) is PARKED with the
		# rest of the backstab channels for the return.
		if to_other.length() <= OFF_TARGET_REACH:
			return CONTEXT_CONTACT
		if view_fwd.angle_to(to_other) <= deg_to_rad(OFF_TARGET_CONE):
			in_sight = true
	return CONTEXT_SIGHT if in_sight else CONTEXT_BLIND

## True when the agent sits in the target's back arc: the angle at the NPC
## between its forward and its direction TO the agent must be at least
## 180° − segment/2 (i.e. within 60° of directly behind for a 120° segment).
## Because guards and hunters rotate to face the agent, holding this position
## against a live one effectively requires it to be stunned — the same
## discipline the backstab chain wants.
func _agent_in_rear_segment(self_entity: Entity, other: Entity) -> bool:
	var npc_fwd: Vector3 = -other.global_transform.basis.z
	npc_fwd.y = 0.0
	var to_self: Vector3 = self_entity.global_position - other.global_position
	to_self.y = 0.0
	if npc_fwd.length() < 0.0001 or to_self.length() < 0.0001:
		return false
	return npc_fwd.angle_to(to_self) >= deg_to_rad(180.0 - OFF_TARGET_REAR_SEGMENT * 0.5)


## First-hit once-pay: pays first_hit_per_npc the first time this agent
## lands a hit on a given NPC in the episode. Called from GameManager's
## on_enemy_hit_dense for every fighter on the hitting team; the per-episode
## scope re-arms in begin_episode() (the authoritative repositioner).
func try_first_hit(npc_id: int) -> void:
	if _first_hit_paid.has(npc_id):
		return
	_first_hit_paid.append(npc_id)
	give_reward("first_hit_per_npc")


## Bridge once-pay: the FIRST landed punch this agent connects on a given NPC
## in the episode (any NPC, dummies included — called from
## GameManager.on_punch_landed at chip-land; the stun bridge in
## GameManager.on_enemy_stunned is a deduped secondary path). Re-arms in
## begin_episode().
func try_first_punch(npc_id: int) -> void:
	if _first_punch_paid.has(npc_id):
		return
	_first_punch_paid.append(npc_id)
	give_reward("first_punch_per_npc")


## Bridge once-pay: the FIRST perfect block this agent lands against a given
## NPC's attack in the episode. Called from GameManager.on_perfect_block_success with
## the PARRIED ATTACKER's instance id (the defender's own controller pays —
## blocking is an individual skill). Re-arms in begin_episode().
func try_first_perfect_block(npc_id: int) -> void:
	if _first_block_paid.has(npc_id):
		return
	_first_block_paid.append(npc_id)
	give_reward("first_perfect_block_per_npc")


## Bridge once-pay: the first ABSORBED block (plain or perfect-blocked) this agent lands
## against a given NPC's attack in the episode. The block family's discoverability
## nudge — any catch pays once, not just the 0.32 s perfect block window. Called from
## GameManager.on_block_success with the BLOCKED ATTACKER's instance id.
## Re-arms in begin_episode().
func try_first_regular_block(npc_id: int) -> void:
	if _first_regular_block_paid.has(npc_id):
		return
	_first_regular_block_paid.append(npc_id)
	give_reward("first_regular_block_per_npc")


## [godot_rl] True exactly once, on the step the episode ended.
func get_done() -> bool:
	if restart_game_pending:
		restart_game_pending = false
		return true
	return false


func set_done_false() -> void:
	done = false
	restart_game_pending = false
	# A new episode: the finished episode's per-reward totals have been reported (the trainer read
	# them on the ending step), so the accumulator starts empty again.
	_reward_sums.clear()
	# The approach payments' episode scope (proximity once-pay list, DMR ratchet) is
	# NOT cleared here. Sync calls this the moment done is read, while the world is
	# still in the finished episode's positions — reset_all() repositions everyone
	# reset_delay seconds later. Clearing here would let the limbo windows arm the
	# DMR baseline (and re-pay proximity) at stale end-of-episode geometry, which
	# pays the next episode for how far away this one ended (the "kite farm").
	# reset_all() calls begin_episode() instead, right after new spawns are assigned.


## Re-arm the approach payments for a new episode. Called by GameManager.reset_all(),
## the authoritative repositioner, AFTER all entities sit at their new spawns — so
## the DMR baseline arms at the new episode's true spawn distance, and proximity
## can pay again for this episode's approach. Between the trainer reading done and
## this call, the stale episode's ratchet keeps guarding the limbo windows (it can
## only pay real closening, and the NPC's instance id blocks a second proximity).
func begin_episode() -> void:
	_proximity_paid.clear()
	_dmr_best.clear()
	_first_hit_paid.clear()
	_first_punch_paid.clear()
	_first_block_paid.clear()
	_first_regular_block_paid.clear()
	_search_windows_elapsed = 0
	_sight_found = false


func get_info() -> Dictionary:
	# Per-reward totals for the episode so far. Sent every step; the trainer keeps the value from
	# the step the episode ended on, and set_done_false() clears the accumulator for the next one.
	# duplicate() is NOT cosmetic: Sync collects info BEFORE
	# _get_done_from_agents() runs, but set_done_false() clears _reward_sums IN
	# PLACE — handing Python the live dict means the clear empties it before the
	# reply is serialized, so every ending step would arrive with {}. The snapshot
	# makes the collected value immune to that ordering.
	_info_dict_for_python["reward_sums"] = _reward_sums.duplicate()

	if won_lost_pending:
		won_lost_pending = false
	else:
		busy_lost_won = "busy"

	_info_dict_for_python["busy_lost_won"] = busy_lost_won

	if training_with_btr:
		_info_dict_for_python["Ignore"] = restart_game_pending
		_info_dict_for_python["First"] = restart_game_pending

	# Godot-only FPS: physics ticks/sec (excludes Python wait). Measured by Sync.
	var sync: Sync = _find_sync()
	if sync:
		_info_dict_for_python["godot_fps"] = sync.godot_fps

	# Rendered frames/sec. Physics ticks and rendered frames are INDEPENDENT loops: Godot runs
	# up to Engine.max_physics_steps_per_frame (default 8) physics ticks per rendered frame.
	# Reported alongside godot_fps so the ratio tells us whether a low tick rate is the
	# renderer's fault or the sim's.
	_info_dict_for_python["frames_per_second"] = Engine.get_frames_per_second()

	# in_game_score: the player side's cumulative score for this episode — 1 point
	# per 1% of an enemy's max HP removed, × (lives still in hand + 1). Python
	# samples it when the episode ends, so the running total is the final score.
	if game_manager:
		_info_dict_for_python["in_game_score"] = int(game_manager.get_game_score())

	# Combat stats -> CSV: process-level LIFETIME counters from the
	# CombatComponent statics — every controller in this process reports the
	# same dict; the trainer sums the streams and derives per-row deltas
	# (attacks, miss %, mean miss distance per CSV window).
	_info_dict_for_python["combat_stats"] = CombatComponent.stats_snapshot()

	if _info_sent_counter >= 11:
		pass
	elif _info_sent_counter == 10:
		_info_dict_for_python.erase("experiment_rewards")
		_info_sent_counter = 11
	else:
		_info_sent_counter += 1

	return _info_dict_for_python


# -- Reward API (called by GameManager) --
## Add a named reward to this step. Called by GameManager on game events. A
## misspelled key crashes on purpose (silent zeros would quietly corrupt training).
func give_reward(source: StringName) -> void:
	# Hard-index like SpaceInvaders: a misspelled/undefined reward key raises a loud
	# "Invalid access to property or key" error instead of passing unnoticed. Godot
	# then evaluates the expression to 0.0 and the game keeps running — a typo
	# costs a console error plus a silently missing reward. Rename keys with a
	# project-wide grep, never by hand.
	_step_rewards[source] = _step_rewards.get(source, 0.0) + rewards[source]
	# Same value, accumulated over the whole episode, so the trainer can chart
	# what the policy is actually being paid for. Counts are recoverable later by
	# dividing by the dict value.
	_reward_sums[source] = _reward_sums.get(source, 0.0) + rewards[source]


## Computed-value reward: for terms whose value is calculated per event (the
## dense hit, the hit-taken penalty) rather than read from the dict. `source`
## must be a real chart key — no silent arbitrary sources.
func give_reward_value(source: StringName, value: float) -> void:
	if not rewards.has(source):
		push_error("give_reward_value: unknown reward source %s" % source)
		return
	_step_rewards[source] = _step_rewards.get(source, 0.0) + value
	# Telemetry mirror: the COMPUTED value, not the dict value (accumulating the
	# dict value would chart counts instead of sums for computed keys).
	_reward_sums[source] = _reward_sums.get(source, 0.0) + value


## Pure-telemetry counter: accumulates ONLY into the per-episode _reward_sums
## (what the trainer charts via reward_sums) — NEVER into _step_rewards, so it can
## never pay the policy. The trainer divides the episode sum by the dict value to
## recover event COUNTS (computed-value keys cannot be divided back into counts,
## hence the explicit counters).
func give_counter(source: StringName, value: float = 1.0) -> void:
	if not rewards.has(source):
		push_error("give_counter: unknown reward source %s" % source)
		return
	# Only `value` accumulates — never also rewards[source] (that would
	# double-add), and the dict value stays untouched so it remains the
	# trainer's divisor.
	_reward_sums[source] = _reward_sums.get(source, 0.0) + value


## VALUE counter: same telemetry-only ledger as give_counter, but accumulates a
## real amount (e.g. damage dealt per landed hit) instead of +1. Never touches
## _step_rewards. The trainer divides this series by enemy_hits for the
## level-independent damage-per-hit angle readout.
func give_counter_value(source: StringName, amount: float) -> void:
	if not rewards.has(source):
		push_error("give_counter_value: unknown reward source %s" % source)
		return
	_reward_sums[source] = _reward_sums.get(source, 0.0) + amount


# -- Called by GameManager when player is out of lives --
## Episode lost (out of lives) — reward it, flag the episode end, defer a restart.
func on_lost() -> void:
	# No give_reward() here: the GameManager routes "episode_lost" through
	# _reward_team(), exactly as every other reward is granted. Paying it here as well
	# would double-count it.
	busy_lost_won = "lost"
	won_lost_pending = true
	_defer_restart()


# -- Called by GameManager when the enemy side is wiped out --
## Episode won (last team standing) — flag the episode end, defer a restart.
func on_survive() -> void:
	# No give_reward() here: the GameManager routes episode_won through
	# _reward_team() exactly like every other reward — paying it here as well would
	# double-count the terminal into the step's clamp budget.
	busy_lost_won = "won"
	won_lost_pending = true
	_defer_restart()


# -- Called by GameManager when the round timer expires with the player still alive --
## Episode over with no outcome: NO reward at all, but the
## episode still ends and restarts exactly like a win or a loss. `won_lost_pending` makes
## the outcome visible to Python for one step so the episode boundary stays unambiguous,
## and "timeout" is skipped by the win/loss counters — they only count "lost"/"won" — so
## timeouts can never inflate the win rate.
func on_timeout() -> void:
	busy_lost_won = "timeout"
	won_lost_pending = true
	_defer_restart()


func _defer_restart() -> void:
	await Engine.get_main_loop().process_frame
	restart_game_pending = true


## Called by Sync when Python sends a curriculum update.
## Forwards to the ArenaController which queues env/NPC swap on next reset.
func update_curriculum(payload: Dictionary) -> void:
	var entity: Entity = get_parent() as Entity
	if entity and entity.arena:
		var ac: ArenaController = entity.arena as ArenaController
		if ac:
			ac.apply_curriculum(payload)


# -- Internal --
## Map action id 0–9 onto an EntityAction. The table lives in AgentActions so the ONNX brain
## (in-engine inference) cannot drift from what training used — see onnx_plan.md phase 3.1.
func _discrete_to_entity_action(action_id: int) -> EntityAction:
	return AgentActions.to_entity_action(action_id, _turn_speed)


func _find_rl_manager() -> RLManager:
	# Controller → Entity → Entities → Level → RLManager
	var level: Node = get_parent().get_parent().get_parent()
	if level:
		return level.get_node_or_null("RLManager") as RLManager
	return null


func _find_sync() -> Sync:
	var root: Node = get_tree().root
	var aimain: Node = root.get_node_or_null("AiMain")
	if aimain:
		return aimain.get_node_or_null("Sync") as Sync
	return null
