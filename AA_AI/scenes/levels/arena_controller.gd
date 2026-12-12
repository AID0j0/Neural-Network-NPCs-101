## [GAME + TRAINING] — Arena lifecycle + curriculum hook.
##
## This scene (arena.tscn) serves DUAL purposes:
##   HUMAN MODE  (editor F5): player brain + skins come from the ControlHub
##                (MatchSetup); Sync sits idle.
##   TRAINING MODE (export):  Player uses RLTrainingController, Sync drives agents.
##
## Node inventory by layer:
##   [GAME]     GameManager, Entities (Player + Npcs), Environment, CombatUI, OverviewCamera
##   [TRAINING] RLManager, RGBCameraSensor3D (on Player)
##
## Key flow: _apply_difficulty() is called at startup AND on curriculum switch.
## It syncs environment, NPC count, GameManager settings, and player speed
## from a DifficultyConfig resource — the single source of truth.
class_name ArenaController
extends Node3D

const DEBUG := false

## -- Arena identity (set by MultiArena parent) --
@export var arena_index: int = 0

## -- Starting difficulty --
## Editor sessions: the ControlHub's EnvSetup owns this (single source; set it
## on scenes/control/control_hub.tscn). A value pre-set before the scene enters
## the tree wins over the hub: training mode injects difficulty_1 that way,
## because runs always boot at level 1 and climb via curriculum payloads (see
## ai_main._setup_training_mode).
var initial_difficulty: DifficultyConfig

## -- Faction rosters --
## The Good and Evil rig pools: the Nth fighter of a faction takes its Nth
## entry, cycling — so the ORDER here is the order fighters appear. These are
## the data behind MatchSetup's GoodSkin/EvilSkin ROSTER_POOL option.
@export var good_roster: Array[PackedScene] = []
@export var evil_roster: Array[PackedScene] = []

## -- Master-side brain scene (shared across all master seats) --
## Owned by the ControlHub's MatchSetup; filled in _ready().
var npc_brain: PackedScene

## -- Teams --
## How many teams exist. Every arena uses the SAME composition (no per-arena
## individualising). Team 0 is the player side (the scene's player); NPCs are
## distributed across teams 1 .. team_count-1. Set before export / game start.
@export var team_count: int = 2

## Whether fighters on the same team may damage each other (enemy vs enemy).
## Set before export / game start — it is not read reactively.
@export var friendly_fire: bool = true

## TEST ONLY (editor play) — extra NPCs per team so team play can be tried out.
## One count per team index: [1, 2] = 1 NPC on team 0, 2 on team 1. Empty = off.
## Ignored in an exported (training) build, where the difficulty config governs
## the NPC count — so this never affects a training run.
@export var test_npcs_per_team: Array[int] = [1, 2]

## -- Internal references --
var _game_manager: GameManager
var _player: Entity
var _npcs_container: Node3D
var _environment_container: Node3D
## Environments, by name. Only the CURRENT variant is resident: the pre-instanced
## variants are freed in _ready (all but the starting difficulty's) and a later
## variant is loaded on demand at the curriculum switch. Keeping all 8 instanced
## holds ~153 MB of VRAM per process while never rendering (measured with
## tests/vram_probe.gd) — across the training processes that starves the trainer's
## memory and quadruples its update time.
var _env_nodes: Dictionary = {}        # env name -> Node (the active one, in tree)
## env name -> .tscn path, recorded before the unused variants are freed, so the
## curriculum switch can lazy-load the variant it needs.
var _env_scene_paths: Dictionary = {}  # env name -> scene path string
var _active_env_name: String = ""       # currently active env name
var _current_difficulty: DifficultyConfig
var _pending_difficulty: DifficultyConfig
var _was_game_over: bool = false
var _initialized: bool = false


## Player skin comes from the hub BEFORE any child runs _ready: Entity._ready
## instantiates `character_rig`, so this must land earlier. _enter_tree order
## guarantees exactly that (parent enters the tree before its children).
func _enter_tree() -> void:
	var player: Entity = get_node_or_null("Entities/Player") as Entity
	var match: MatchSetup = MatchSetup.instance()
	if player and match:
		var rig: PackedScene = match.get_student_rig_scene()
		if rig == null:
			# A lone student cannot cycle a roster pool — ROSTER_POOL here resolves
			# to the faction's default skin instead of leaving the scene's inline
			# fallback rig in place.
			rig = match.get_faction_default_rig(match.student_faction)
		if rig:
			player.character_rig = rig


func _ready() -> void:
	# Resolve internal references
	_game_manager = $GameManager as GameManager
	_player = $Entities/Player as Entity
	_npcs_container = $Entities/Npcs as Node3D
	_environment_container = $Environment as Node3D

	# Master-side brain: owned by the hub's MatchSetup (masters are SCRIPTED today;
	# ONNX turns them into frozen-policy fighters in both F5 and training).
	# A missing hub must be LOUD, not silently brainless NPCs: the boot console
	# is the config check surface. The fallback keeps a dev session runnable.
	var match: MatchSetup = MatchSetup.instance()
	if match:
		npc_brain = match.get_master_brain_scene()
	else:
		push_error("ArenaController: ControlHub missing — NPCs fall back to the scripted brain. Check the ControlHub autoload in Project Settings.")
		npc_brain = load("res://scenes/entities/controllers/hardcoded_brain.tscn") as PackedScene

	# Resolve the starting difficulty first - the loop below keeps the variant it
	# points at and frees the rest.
	if not initial_difficulty:
		var env: EnvSetup = EnvSetup.instance()
		if env:
			initial_difficulty = env.difficulty
	if not initial_difficulty:
		initial_difficulty = load("res://scenes/levels/difficulty_1.tres") as DifficultyConfig

	# Pre-instanced environments: record each variant's scene path, then FREE every
	# variant the starting difficulty does not use. 7 idle variants per arena would
	# hold ~153 MB of VRAM per process (measured, tests/vram_probe.gd), so a switch
	# lazy-loads its variant from the recorded path in one go - the once-per-escalation
	# hitch replaces holding that memory on every step.
	for child: Node in _environment_container.get_children():
		_env_scene_paths[child.name] = child.scene_file_path
		_environment_container.remove_child(child)
		if child.name == initial_difficulty.environment_name:
			_env_nodes[child.name] = child
		else:
			child.queue_free()

	# Stamp arena reference on all child entities
	_stamp_arena_reference()

	# Overview camera: start disabled (entity camera is default)
	var cam: Camera3D = $OverviewCamera as Camera3D
	if cam:
		cam.current = false

	# CombatUI: only arena 0 shows the HUD (avoid 16 overlapping UIs)
	var combat_ui: CanvasLayer = $CombatUI as CanvasLayer
	if combat_ui and arena_index != 0:
		combat_ui.visible = false

	# Activate the starting difficulty (initial_difficulty was resolved above, before
	# the unused env variants were freed)
	_apply_difficulty(initial_difficulty)
	_current_difficulty = initial_difficulty

	_initialized = true

	# Force entity camera as default — deferred (after all _ready), then again 1s later
	_set_default_camera.call_deferred()
	get_tree().create_timer(1.0).timeout.connect(_set_default_camera)


## Make arena 0's entity camera the window's default. Exactly ONE camera may be
## current per viewport. Only this function may set it: every arena calling it at
## startup raced (whichever ran last won), and entity.tscn must NOT ship its
## Camera3D with current = true, or every entity fights for the view at startup and
## every NPC spawned by a level-up steals it mid-run. Only arena 0
## asserts; Tab still cycles manually for viewing.
func _set_default_camera() -> void:
	if arena_index != 0:
		return
	if not _player:
		return
	var entity_cam: Camera3D = _player.find_child("Camera3D", true, false) as Camera3D
	if entity_cam:
		entity_cam.current = true
	var overview: Camera3D = $OverviewCamera as Camera3D
	if overview:
		overview.current = false
	var multi_cam: Camera3D = _find_multi_arena_camera()
	if multi_cam:
		multi_cam.current = false
	# One confirmation line for the run log: which camera the window actually
	# shows now. Fires at startup, 1 s in, and after every difficulty apply.
	var showing: Camera3D = get_viewport().get_camera_3d()
	print("[CAMERA] arena 0 default asserted: entity_cam=%s, viewport shows: %s"
		% [str(entity_cam.name) if entity_cam else "<none>",
			str(showing.name) if showing else "<none>"])


func _physics_process(_delta: float) -> void:
	if not _initialized:
		return

	# Watch for episode end — apply pending difficulty before auto-reset
	var is_game_over: bool = _game_manager.is_game_over()
	if is_game_over and not _was_game_over:
		# Episode just ended
		if _pending_difficulty:
			_apply_difficulty(_pending_difficulty)
			_current_difficulty = _pending_difficulty
			_pending_difficulty = null
	_was_game_over = is_game_over


func _input(event: InputEvent) -> void:
	if event.is_action_pressed("ui_focus_next"):  # Tab key
		if arena_index != 0:
			return
		
		var overview: Camera3D = $OverviewCamera as Camera3D
		var entity_cam: Camera3D = _player.find_child("Camera3D", true, false) as Camera3D
		var multi_cam: Camera3D = _find_multi_arena_camera()
		
		if not overview or not entity_cam:
			return
		
		# Disable all first
		entity_cam.current = false
		overview.current = false
		if multi_cam:
			multi_cam.current = false
		
		# Cycle state
		_cam_state = (_cam_state + 1) % (3 if multi_cam else 2)
		
		match _cam_state:
			0:
				entity_cam.current = true
			1:
				overview.current = true
			2:
				if multi_cam:
					multi_cam.current = true
				else:
					_cam_state = 0
					entity_cam.current = true

var _cam_state: int = 0  # 0=entity, 1=overview, 2=multi


## Find the grid-overview camera in multi_arena.tscn (used by the Tab camera cycle).
func _find_multi_arena_camera() -> Camera3D:
	var root: Node = get_tree().root
	var multi: Node = root.get_node_or_null("AiMain/MultiArena")
	if multi:
		return multi.get_node_or_null("OverviewCamera") as Camera3D
	return null


## Returns the team_lives from the current difficulty config.
## GameManager reads this lazily so timing of _apply_difficulty() vs reset_all() doesn't matter.
func get_current_team_lives() -> int:
	if _current_difficulty:
		return _current_difficulty.team_lives
	return 3


## The current difficulty config. GameManager reads it lazily at every episode
## reset to roll the NPC variant (dummy/guard/hunter shares) and the RR spawn
## facing — same timing-robust pattern as get_current_team_lives().
func get_current_difficulty() -> DifficultyConfig:
	return _current_difficulty


## Called from RLTrainingController.update_curriculum() via Sync
func apply_curriculum(payload: Dictionary) -> void:
	var diff_id: int = payload.get("level", payload.get("difficulty", 1))
	var path: String = "res://scenes/levels/difficulty_%d.tres" % diff_id
	var config: DifficultyConfig = load(path) as DifficultyConfig
	if not config:
		push_error("ArenaController: failed to load difficulty config: ", path)
		return
	_pending_difficulty = config
	if arena_index == 0 and DEBUG:
		print("Curriculum queued — difficulty %d (%s)" % [diff_id, config.display_name])


## Apply a difficulty config immediately (swap environment, NPC sync, GM settings)
func _apply_difficulty(config: DifficultyConfig) -> void:
	var target_name: String = config.environment_name

	# 1. Swap environment. The curriculum only ever climbs, so the old variant is
	# freed outright instead of cached - keeping it resident is exactly the VRAM
	# cost _ready() avoids (see the comment there). The target is lazy-loaded from
	# the scene path recorded at startup on first use.
	if _active_env_name != target_name:
		# Remove and free the current one
		if _active_env_name != "" and _env_nodes.has(_active_env_name):
			var old_env: Node = _env_nodes[_active_env_name]
			_environment_container.remove_child(old_env)
			old_env.visible = false
			old_env.queue_free()
			_env_nodes.erase(_active_env_name)
		# Attach the target, loading it first if this arena never used it
		if not _env_nodes.has(target_name):
			if not _env_scene_paths.has(target_name):
				push_error("ArenaController: no scene path recorded for environment '%s'" % target_name)
				return
			var scene: PackedScene = load(_env_scene_paths[target_name]) as PackedScene
			if scene == null:
				push_error("ArenaController: failed to load environment scene: " + _env_scene_paths[target_name])
				return
			var env_inst: Node = scene.instantiate()
			env_inst.name = target_name
			_env_nodes[target_name] = env_inst
		_env_nodes[target_name].visible = true
		_environment_container.add_child(_env_nodes[target_name])
		_active_env_name = target_name
		# Keep the window on arena 0's fighter through the swap - without this the
		# user needs a manual Tab after every level change.
		if arena_index == 0:
			_set_default_camera.call_deferred()

	# 2. Sync NPC count
	_sync_npcs(_npc_count(config.num_npcs))

	# 2b. Apply this level's NPC combat loadout (HP + damage/rear — see
	# difficulty_*.tres). HP: set BOTH max and current —
	# reset_to_spawn() restores to max_health each episode, so the max set here is
	# what carries the ladder across episodes; the current value covers the
	# freshly-spawned NPC before its first reset. Damage/rear: via the component
	# setters (the move's hit_damage + the attacker-side crit multiplier).
	# NPC speed: 0.9 x this level's player speed — the player keeps a
	# clear walking advantage at every level (base 6.0 x player_speed_multiplier).
	for child in _npcs_container.get_children():
		if child is Entity:
			var npc_entity: Entity = child as Entity
			var combat: CombatComponent = npc_entity.get_node_or_null("CombatComponent") as CombatComponent
			if combat:
				combat.apply_npc_loadout(config.npc_attack_damage, config.npc_rear_multiplier)
				var res: NpcResources = combat.get_node_or_null("Resources") as NpcResources
				if res:
					res.max_health = config.npc_health
					res.health = config.npc_health
			var brain: Node = npc_entity.controller
			if brain is HardcodedBrain:
				(brain as HardcodedBrain).run_speed = 0.9 * npc_entity.base_speed * config.player_speed_multiplier

	# 3. Point every NPC's target at the player
	_assign_all_targets()

	# 4. Update GameManager settings directly
	_game_manager.timeout_frames = config.timeout_frames
	_game_manager.starting_lives = config.team_lives
	# No catch_radius — combat mode uses hit detection instead

	# 5. Apply player speed from difficulty config
	_player.speed_multiplier = config.player_speed_multiplier

	# 5b. Apply the player's stab damage — the early
	# agent-vs-NPC damage edge; see DifficultyConfig.player_attack_damage.
	if _player and _player.combat:
		_player.combat.apply_player_loadout(config.player_attack_damage)

	if arena_index == 0 and DEBUG:
		print("All arenas: difficulty applied — %s (%d npcs, %d lives, %d frames)" % [
			config.display_name, config.num_npcs, config.team_lives, config.timeout_frames
		])


## TEST ONLY — is the editor NPC-per-team override in effect?
func _test_counts_active() -> bool:
	return OS.has_feature("editor") and not test_npcs_per_team.is_empty()


## NPC count to spawn (editor test override, else the difficulty's number).
func _npc_count(difficulty_count: int) -> int:
	if not _test_counts_active():
		return difficulty_count
	var n: int = 0
	for c: int in test_npcs_per_team:
		n += c
	return n


## The rig for the Nth opposing NPC. A uniform skin choice on the hub's
## MatchSetup wins outright; ROSTER_POOL cycles the opposing faction's own
## roster. An empty roster is loud, not silent: the boot console is the config
## check surface, and the fallback keeps a dev session runnable. A missing hub
## falls back to the evil roster.
func _rig_for(_team: int, team_index: int) -> PackedScene:
	var match: MatchSetup = MatchSetup.instance()
	var faction: MatchSetup.Faction = MatchSetup.Faction.EVIL
	if match:
		faction = match.get_master_faction()
		var uniform: PackedScene = match.get_master_rig_scene()
		if uniform:
			return uniform
	var pool: Array[PackedScene] = good_roster if faction == MatchSetup.Faction.GOOD else evil_roster
	if pool.is_empty():
		push_error("ArenaController: the masters' faction roster is empty — check good_roster/evil_roster on arena.tscn. Falling back to the faction's default skin.")
		if match:
			return match.get_faction_default_rig(faction)
		return null
	return pool[team_index % pool.size()]


## Team index for the Nth NPC.
func _team_for_npc(index: int) -> int:
	if _test_counts_active():
		var i: int = index
		for t: int in range(test_npcs_per_team.size()):
			if i < test_npcs_per_team[t]:
				return t
			i -= test_npcs_per_team[t]
		return test_npcs_per_team.size() - 1
	# Default: NPCs go on teams 1..team_count-1 (team 0 = the player side), so with
	# team_count = 2 every NPC lands on team 1 — today's layout.
	return 1 + (index % maxi(team_count - 1, 1))


## Ensure exactly N NPCs exist. Spawns or despawns as needed.
func _sync_npcs(target_count: int) -> void:
	# Collect existing NPCs
	var existing: Array[Entity] = []
	for child in _npcs_container.get_children():
		if child is Entity:
			existing.append(child as Entity)

	var current_count: int = existing.size()

	# Despawn extras
	while current_count > target_count:
		var to_remove: Entity = existing.pop_back()
		to_remove.name = "Npc_old"
		to_remove.queue_free()
		current_count -= 1

	# Spawn new ones
	while current_count < target_count:
		_spawn_npc(current_count)
		current_count += 1


## Create one NPC: pick its team (see _team_for_npc), give it a brain and a random
## rig, then wire its target.
func _spawn_npc(index: int) -> void:
	var npc: Entity = _create_entity()
	npc.name = "Npc%d" % (index + 1)
	npc.controller_scene = npc_brain
	npc.is_npc = true
	npc.team = _team_for_npc(index)
	npc.arena = self  # stamp immediately — no need to wait for tree walk
	# Rig from THIS team's pool, indexed by how many of that team already exist,
	# so a team's pool order is the order its fighters appear.
	var team_so_far: int = 0
	for child: Node in _npcs_container.get_children():
		if child is Entity and (child as Entity).team == npc.team:
			team_so_far += 1
	npc.character_rig = _rig_for(npc.team, team_so_far)
	_npcs_container.add_child(npc)
	# Wire the target immediately so NPC AI works from frame 1
	_assign_npc_target(npc)
	if DEBUG:
		print("[CREATE] %s | arena=%d | npc=true" % [npc.name, arena_index])


## Point one NPC's brain at the fighter it should hunt (its assigned target).
func _assign_npc_target(entity: Entity) -> void:
	var c: CombatComponent = entity.get_node_or_null("CombatComponent") as CombatComponent
	if c and _player:
		c.assign_target(_player)


## Instantiate a fresh Entity from the shared entity scene.
func _create_entity() -> Entity:
	var entity_scene: PackedScene = load("res://scenes/entities/entity.tscn") as PackedScene
	return entity_scene.instantiate() as Entity


## Stamp this arena as the owner on every child Entity (synchronous tree walk).
func _stamp_arena_reference() -> void:
	_stamp_recursive(self)


## Recursively set the `arena` back-reference on every Entity below `node`, so any
## entity can find its own arena (targeting, rewards, spawns).
func _stamp_recursive(node: Node) -> void:
	if node is Entity:
		(node as Entity).arena = self
	for child: Node in node.get_children():
		_stamp_recursive(child)


## Point every NPC's target at the player.
func _assign_all_targets() -> void:
	for child in _npcs_container.get_children():
		if child is Entity:
			var c: CombatComponent = (child as Entity).get_node_or_null("CombatComponent") as CombatComponent
			if c:
				c.assign_target(_player)
