## [GAME] — Difficulty settings resource. Single source of truth for arena parameters.
class_name DifficultyConfig
extends Resource

## Unique identifier for this difficulty level (1, 2, 3, ...)
@export var difficulty_id: int = 1

## Human-readable name shown in curriculum logs
@export var display_name: String = ""

## Name of the pre-cached environment node in arena.tscn (e.g. "Env_Diff1")
## Must match the child node name under the Environment container.
@export var environment_name: String = ""

## Number of NPC entities to spawn
@export var num_npcs: int = 4

## Max HP of every NPC this level spawns (the HP ladder knob).
## Applied by ArenaController._apply_difficulty to each NPC's NpcResources
## (max_health + current health); episode resets restore to max_health.
## Default 100 = full-strength NPC, so unset configs are unchanged.
@export var npc_health: float = 100.0

## Frontal sword damage of every NPC this level (the damage ladder knob).
## Applied to each NPC's "longsword_1" move via CombatComponent.set_npc_loadout().
## Default 20.0 = full-strength NPC.
@export var npc_attack_damage: float = 20.0

## Rear multiplier of every NPC this level: the attacker-side graded-crit
## multiplier applied to the NPC's hits (damage x (1 + (mult-1) x t)). The AGENT's
## own sword always keeps the full x6 (the backstab identity is never suspended on
## his side); only the NPC's rear LETHALITY is curriculum-scaled. Default 6.0 =
## full parity with the agent (rear 120 = one-shot at 100 HP).
@export var npc_rear_multiplier: float = 6.0

## Frontal stab damage of the PLAYER/agent this level.
## Early levels give the agent a damage edge (25 vs the NPC's
## 20) so the high-HP bag-of-actions targets stay winnable by a novice — he
## needs 8 landed stabs for a L1 kill while his own death budget is 5 hits.
## The ladder tapers it to 20 (full mirror-ness) by L10, so L15 is exactly
## the normal game. Rear identity is deliberately NOT scaled here: the agent's
## x6 backstab multiplier is a fixed code constant, only hit_damage moves.
## Applied by ArenaController._apply_difficulty via
## CombatComponent.apply_player_loadout(). Default 20.0 = mirrored normal.
@export var player_attack_damage: float = 20.0

## Max physics frames before player wins (episode timeout)
@export var timeout_frames: int = 4000

## Shared team lives for players
@export var team_lives: int = 3

## Player speed multiplier — the player-vs-NPC speed knob. Applied to all
## player movement (forward/strafe/back). 1.1 => player 6.6 m/s vs NPC 6.0 m/s.
@export_range(0.5, 2.0, 0.05) var player_speed_multiplier: float = 1.1

## -- The capability curriculum (variant shares + spawn facing) --
## Each episode rolls ONE variant for every NPC from these shares (percent,
## matching the design table in ziva_mds/m18_direction_proposal.md):
##   dummy  = no move, no rotation, no attack  (the safe rear/flank teacher)
##   guard  = rotates + attacks, never moves   (the punch->flank level)
##   hunter = moves + rotates + attacks        (the live fight)
## Shares are per-LEVEL constants; the roll happens at every episode reset
## (GameManager.reset_all -> _apply_npc_variant).
@export_range(0.0, 100.0, 1.0) var npc_dummy_share: float = 100.0
@export_range(0.0, 100.0, 1.0) var npc_guard_share: float = 0.0
@export_range(0.0, 100.0, 1.0) var npc_hunter_share: float = 0.0

## RR — random-rotation spawn chance (percent): the share of episodes where the
## NPC spawns with a fully random facing. The rest spawn FRONT-PRESENTED (facing
## the player's spawn — the fight opens face-to-face; the rear must be earned).
## Constant 50 for the manor course: not a per-level
## curriculum knob, but kept because random-facing openings give backstab
## exposure. Authored here as the script default; no tres overrides it.
@export_range(0.0, 100.0, 1.0) var spawn_random_rotation: float = 50.0

## Spawn-nearby knob (percent): the share of episodes where the NPC takes the
## spawn point NEAREST the player's spawn; the rest take a RANDOM free point
## within spawn_max_distance. The near roll is the easy-find gift (a far dummy
## is never reached by an exploratory random walk); the capped-random branch is the
## find-and-fight corridor. Ramps DOWN as search is learned.
@export_range(0.0, 100.0, 1.0) var spawn_nearby: float = 0.0

## Asylum course — the NPC's else-branch spawn cap (metres, XZ): the random
## spawn is limited to free points within this distance of the player's
## spawn. One knob per level scales the find-and-fight corridor naturally
## (30 m at L1 up to 150 m late); the distance DISTRIBUTION inside the cap
## is shaped by spawn-point placement. -1 = uncapped (legacy random pick).
## The sparse-layout fallback takes the nearest free point overall, so an
## episode never fails to spawn.
@export var spawn_max_distance: float = -1.0

## Asylum course — far-spawn share (percent): episodes
## where the NPC spawns COMPLETELY uncapped — any free spawn point on the map,
## near or far. A small floor of real-search exposure: always-capped spawns
## keep finding trivial and risk under-training
## the search skill into spin-stalls; a few honest far spawns per level keep
## the "walk the map" muscle alive without making search the lesson of every
## episode. Rolled FIRST (before spawn_nearby); the not-far episodes take the
## normal near/capped branches. 0 = off (current behavior).
@export_range(0.0, 100.0, 1.0) var spawn_far_share: float = 0.0

## COURSE — reactive block chance (percent): the chance an NPC "reads" an
## incoming STAB inside its read radius (4 m) and raises its block stance —
## one roll per incoming swing. Ladder knob: 0 early (pure aggression), up to
## 50% mid-ladder (the counter-play era: watch the agent's stabs_blocked fall
## and guard_crush + punch share rise). Dummies never block (brain-side gate).
@export_range(0.0, 100.0, 1.0) var npc_block_chance: float = 0.0
## READ-PHASE DRIFT: when min >= 0, the NPC's reactive-block
## chance is not the fixed npc_block_chance — it re-rolls uniform(min..max)
## every 5 s, so the defensive skill drifts in readable phases and no fixed
## percentage prices the NPC. Percent units like npc_block_chance; -1 = fixed.
@export var npc_block_chance_min: float = -1.0
@export var npc_block_chance_max: float = -1.0

## COURSE — anti-turtle read chance (percent): while the target HOLDS a block
## stance inside the swing band, each NPC swing is a punch (the crush) with
## this probability instead of the normal stab/punch roll. Ascends with the
## ladder (L10 = 50 for easy testing) — turtle-blocking gets punished harder
## the higher you climb, pushing the agent toward well-timed catches.
@export_range(0.0, 100.0, 1.0) var npc_punch_on_block_chance: float = 0.0

## COURSE — the NPC's punch share of its swings (fraction 0..1): how often a
## swing opportunity is a PUNCH (the stun, 0 damage) instead of a stab. Gentle
## at L1 (a human's first duel opponent does everything, just rarely), full
## strength from L3. Default = the value the brain shipped with, so a .tres
## missing the property keeps today's behavior.
@export_range(0.0, 1.0, 0.01) var npc_punch_share: float = 0.15

## COURSE — the NPC's combat-shuffle share of swing opportunities (fraction
## 0..1): how often an opportunity becomes a tangential sidestep / radial
## back-step instead of a swing. Same gentle-L1 ramp as npc_punch_share.
@export_range(0.0, 1.0, 0.01) var npc_shuffle_chance: float = 0.30

## COURSE — the NPC's max swing-cooldown (physics frames): after every move the
## brain re-rolls its next-swing cooldown in randi(0 .. this value). 30 = the
## brain's shipped default (normal combat tempo). The L1-L5 ramp runs the
## ladder's slow-motion opener: fewer, slower-arriving attacks at L1 (90) gives
## the novice more decision windows per incoming threat, reaching normal tempo
## at L5. Levels that leave this unset keep the default 30.
@export var npc_attack_cooldown_max: int = 30

## COURSE — the NPC-side stun durations (seconds). The NPC VICTIM takes these
## values; the agent's own durations are fixed code constants (Hurtbox: 5.0 s
## crush; Entity: 6.0 s counter), so a boosted NPC stun can never stun-lock the
## learner. The punch opener family is GONE: a punch
## pays only through a held stance, so the remaining stun families are the
## guard crush (the anti-turtle tool) and the perfect-block counter. At L1 a
## crushed NPC kneels long enough that any crush/counter the agent lands
## converts into a free walk-behind kill, making the stun chains loudly
## discoverable; the smooth taper back to normal re-hardens the follow-up
## while the skills themselves survive. Defaults = the normal end-state, so
## editor/test scenes without a course keep classic stuns.
## COURSE — the guard crush a BLOCKING NPC takes from a punch
## (L1 10.0 s -> 5.0 s at L15; the agent's crush stays 5.0 everywhere).
@export var npc_guard_crush_stun: float = 5.0
## COURSE — the counter stun a caught NPC ATTACKER takes after the agent's
## perfect block (L1 15.0 s -> 6.0 s at L15; the agent's counter stays the
## fixed 6.0 everywhere).
@export var npc_counter_stun: float = 6.0

## Validated variant probabilities (0..1 each, summing to 1). A broken table row
## must never crash or silently skew an experiment: warn LOUDLY once per config
## instance, then renormalize so the run continues on the closest legal mix.
var _shares_validated: bool = false

func variant_probabilities() -> Dictionary:
    var d: float = npc_dummy_share
    var g: float = npc_guard_share
    var h: float = npc_hunter_share
    var total: float = d + g + h
    if not _shares_validated:
        if absf(total - 100.0) > 0.05:
            push_warning("[CURRICULUM ERROR] %s (id %d): variant shares %.1f/%.1f/%.1f sum to %.1f, not 100 — RENORMALIZING" % [
                display_name, difficulty_id, d, g, h, total])
            print("[CURRICULUM ERROR] %s (id %d): variant shares sum to %.1f — renormalized to 100" % [
                display_name, difficulty_id, total])
        _shares_validated = true
    if total <= 0.0:
        # Degenerate row: all zeros would freeze the variant roll — fall back to
        # pure dummy so the episode still spawns something fightable.
        push_warning("[CURRICULUM ERROR] %s (id %d): all variant shares are 0 — falling back to 100%% dummy" % [
            display_name, difficulty_id])
        return {"dummy": 1.0, "guard": 0.0, "hunter": 0.0}
    return {"dummy": d / total, "guard": g / total, "hunter": h / total}
