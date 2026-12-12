## [GAME] — Team-based spawn point assignment for players and NPCs.
class_name SpawnManager
extends Node

## All spawn points discovered at ready.
var _spawn_points: Array[SpawnPoint] = []

## Spawn choices use a generator of their own instead of the global RNG. The RL addon
## (addons/godot_rl_agents/sync.gd, `_set_seed()`) calls `seed(DEFAULT_SEED)` at startup,
## so the global RNG replays an identical sequence in every run - every
## "random" spawn would come out the same in a real run (knight always the same spot, skeleton
## always SpawnPoint1, the arena middle) while headless probes look fine. Own generator,
## seeded from entropy here.
var _rng: RandomNumberGenerator = RandomNumberGenerator.new()


func _ready() -> void:
	_rng.randomize()
	_collect_spawn_points()


## Collect every SpawnPoint under this arena's environment.
func _collect_spawn_points() -> void:
	_spawn_points.clear()
	for child in get_children():
		if child is SpawnPoint:
			_spawn_points.append(child as SpawnPoint)


## Team-based spawn: players close together, NPCs near or capped-random per the
## level's spawn_nearby / spawn_max_distance knobs. Picks a random calibration
## point for the first player, then sorts all spawns by distance to that
## point. Players get nearest. The manor course ships those knobs NEUTRAL
## (spawn_nearby 0 / spawn_max_distance -1 / spawn_far_share 0), so every NPC
## simply takes a uniform RANDOM free spawn point — the asylum's find-gate
## distance curriculum is disconnected (the manor is compact; discovery is not
## the lesson). The near/capped/far branches below remain available for an
## asylum-era course that sets them; chance < 0 keeps the legacy random pick
## (editor/tests).
## Returns {"players": Array[Vector3], "npcs": Array[Vector3]}
func get_team_spawns(num_players: int, num_npcs: int, npc_nearby_chance: float = -1.0,
		npc_max_distance: float = -1.0, npc_far_chance: float = -1.0) -> Dictionary:
	var all_positions: Array[Vector3] = []
	for sp in _spawn_points:
		all_positions.append(sp.position)  # local — caller adds arena offset

	if all_positions.is_empty():
		return {"players": [], "npcs": []}

	# Pick random calibration point
	var calib_idx: int = _rng.randi_range(0, all_positions.size() - 1)
	var calib_pos: Vector3 = all_positions[calib_idx]

	# Sort all positions by distance to calibration point (XZ plane, ignore Y)
	var sorted: Array = []
	for i in range(all_positions.size()):
		var pos: Vector3 = all_positions[i]
		var dx: float = pos.x - calib_pos.x
		var dz: float = pos.z - calib_pos.z
		var dist: float = sqrt(dx * dx + dz * dz)
		sorted.append({"pos": pos, "dist": dist})
	sorted.sort_custom(func(a, b): return a["dist"] < b["dist"])

	# Players get the nearest spawns (cycle if more players than spawns)
	var player_spawns: Array[Vector3] = []
	for i in range(num_players):
		if sorted.is_empty():
			player_spawns.append(_jittered(Vector3.ZERO))
		else:
			player_spawns.append(sorted[i % sorted.size()]["pos"])

	# NPCs: per-episode roll of the level's spawn_nearby knob — near means the
	# free spawn closest to the (first) player's spawn; the else-branch is a
	# RANDOM free pick (random, not farthest — non-near episodes get a learnable
	# ~33 m corridor instead of hopeless 57 m ones; the farthest helper stays for
	# reversibility). MIN_SPAWN_SEPARATION applies to both branches: no NPC may
	# ever spawn on top of a player (the original layout has a 2.2 m coincident
	# pair this guard exists to keep apart).
	# The anchor is the PLAYER's (random) spawn, not a fixed point, so even 100%
	# far varies episode to episode.
	var npc_spawns: Array[Vector3] = []
	# Per-NPC flags: did this NPC take the NEAR branch? The caller uses the
	# first NPC's flag to gift the player a spawn facing toward it —
	# see game_manager.reset_all. Legacy/random fallbacks count as not-near.
	var npc_near_flags: Array[bool] = []
	var taken: Array[Vector3] = []
	for p: Vector3 in player_spawns:
		taken.append(p)
	var anchor: Vector3 = player_spawns[0] if not player_spawns.is_empty() else Vector3.ZERO
	for i in range(num_npcs):
		if sorted.is_empty():
			npc_spawns.append(_jittered(Vector3.ZERO))
			npc_near_flags.append(false)
		elif npc_nearby_chance >= 0.0 and not player_spawns.is_empty():
			# Far-spawn roll FIRST: a small share of episodes gets
			# a completely uncapped NPC — any free point on the map. Keeps real
			# search exposure alive under always-capped corridors; the not-far
			# episodes take the normal near/capped branches below.
			if npc_far_chance >= 0.0 and _rng.randf() < npc_far_chance:
				var far_pick: Vector3 = _random_free_from(anchor, taken)
				npc_spawns.append(far_pick)
				npc_near_flags.append(false)
				taken.append(far_pick)
				continue
			var near_pick: bool = _rng.randf() < npc_nearby_chance
			var pick: Vector3 = _nearest_free_to(anchor, taken) \
				if near_pick else _random_free_within(anchor, taken, npc_max_distance)
			npc_spawns.append(pick)
			npc_near_flags.append(near_pick)
			taken.append(pick)
		else:
			var pick_legacy: Vector3 = get_random_spawn_excluding("", taken)
			npc_spawns.append(pick_legacy)
			npc_near_flags.append(false)
			taken.append(pick_legacy)

	return {"players": player_spawns, "npcs": npc_spawns, "npcs_near": npc_near_flags}


## Free spawn point nearest to `anchor` (XZ). "Free" = not in `taken` (within
## 0.1 m, same tolerance as the exclusion in get_random_spawn_excluding).
## Falls back to the legacy random pick when everything is taken.
func _nearest_free_to(anchor: Vector3, taken: Array) -> Vector3:
	return _pick_free_by_distance(anchor, taken, true)


## Free spawn farthest from `anchor` (XZ). Same fallback. Currently uncalled
## (the knob's else-branch is random) — kept for reversibility.
func _farthest_free_from(anchor: Vector3, taken: Array) -> Vector3:
	return _pick_free_by_distance(anchor, taken, false)


## Free spawn chosen at random (the pre-asylum else-branch; kept for the
## uncapped/legacy path). Same freedom rules as the distance picks.
func _random_free_from(anchor: Vector3, taken: Array) -> Vector3:
	var candidates: Array[Vector3] = []
	for sp in _spawn_points:
		if _is_free_from(sp.position, anchor, taken):
			candidates.append(sp.position)
	if candidates.is_empty():
		return get_random_spawn_excluding("", taken)
	return candidates[_rng.randi_range(0, candidates.size() - 1)]


## Free spawn chosen at random WITHIN `max_dist` (XZ) of the anchor player —
## the asylum course's per-level cap. Fallback chain: no free point inside the
## cap (sparse layout / tiny cap) -> the NEAREST free point overall, so an
## episode never fails to spawn; none at all -> legacy random. A cap < 0 is
## the uncapped legacy behavior (_random_free_from).
func _random_free_within(anchor: Vector3, taken: Array, max_dist: float) -> Vector3:
	if max_dist < 0.0:
		return _random_free_from(anchor, taken)
	var candidates: Array[Vector3] = []
	for sp in _spawn_points:
		if not _is_free_from(sp.position, anchor, taken):
			continue
		var dx: float = sp.position.x - anchor.x
		var dz: float = sp.position.z - anchor.z
		if sqrt(dx * dx + dz * dz) <= max_dist:
			candidates.append(sp.position)
	if candidates.is_empty():
		return _nearest_free_to(anchor, taken)
	return candidates[_rng.randi_range(0, candidates.size() - 1)]


## Minimum XZ distance a player and an NPC spawn may end up apart. Guards
## against nearly-coincident layout pairs landing the NPC "on top of" the player.
const MIN_SPAWN_SEPARATION: float = 2.5


## A spawn is free when not (nearly) taken AND at least MIN_SPAWN_SEPARATION from
## the anchor player.
func _is_free_from(pos: Vector3, anchor: Vector3, taken: Array) -> bool:
	for ex in taken:
		if pos.distance_to(ex) < 0.1:
			return false
	var dx: float = pos.x - anchor.x
	var dz: float = pos.z - anchor.z
	if sqrt(dx * dx + dz * dz) < MIN_SPAWN_SEPARATION:
		return false
	return true


func _pick_free_by_distance(anchor: Vector3, taken: Array, want_nearest: bool) -> Vector3:
	var best: Vector3 = Vector3.INF
	var best_dist: float = -1.0
	var found: bool = false
	for sp in _spawn_points:
		if not _is_free_from(sp.position, anchor, taken):
			continue
		var dx: float = sp.position.x - anchor.x
		var dz: float = sp.position.z - anchor.z
		var dist: float = sqrt(dx * dx + dz * dz)
		if not found or (want_nearest and dist < best_dist) or (not want_nearest and dist > best_dist):
			found = true
			best_dist = dist
			best = sp.position
	if not found:
		return get_random_spawn_excluding("", taken)
	return best


## Nudge a spawn position slightly, so repeated spawns don't land exactly on top.
func _jittered(pos: Vector3) -> Vector3:
	return pos + Vector3(_rng.randf_range(-2.0, 2.0), 0.0, _rng.randf_range(-2.0, 2.0))


## Single random spawn (for NPC respawns mid-episode)
func get_random_spawn_excluding(for_team: String, exclude_positions: Array[Vector3]) -> Vector3:
	var candidates: Array[SpawnPoint] = _filter_by_team(for_team)
	var available: Array[SpawnPoint] = []
	for sp in candidates:
		var is_excluded := false
		for ex in exclude_positions:
			if sp.position.distance_to(ex) < 0.1:
				is_excluded = true
				break
		if not is_excluded:
			available.append(sp)
	if available.is_empty():
		if not candidates.is_empty():
			return candidates[_rng.randi_range(0, candidates.size() - 1)].position
		return Vector3.ZERO
	return available[_rng.randi_range(0, available.size() - 1)].position


## Spawn points whose `team` tag matches (e.g. "player" / "NPC").
func _filter_by_team(for_team: String) -> Array[SpawnPoint]:
	if for_team.is_empty():
		return _spawn_points
	var filtered: Array[SpawnPoint] = []
	for sp in _spawn_points:
		if sp.team == for_team:
			filtered.append(sp)
	return filtered
