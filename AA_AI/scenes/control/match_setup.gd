## [GAME + TRAINING] — The matchup picker: two FACTIONS (Good / Evil), who
## drives each seat, and what each faction wears. Skins are faction-locked by
## construction — GoodSkin can only name good-roster rigs, EvilSkin only
## evil-roster rigs — so illegal combinations are unrepresentable.
##
## Seats: the STUDENT seat is the fighter the camera follows and the one the
## RL controller drives in training (team 0, the Player entity). The MASTER
## seats are everyone else (count from the difficulty config) — the opposition.
## Which faction occupies the student seat is a per-session value —
## `student_faction`.
##
## Multiplicity rules, encoded structurally rather than validated:
##   — exactly one HUMAN: HUMAN exists only in StudentBrain (the camera follows
##     that seat; a human elsewhere would be unplayable)
##   — exactly one RL agent: never a config value — training machinery drives the
##     student seat, so it cannot be doubled or misplaced
##   — up to two ONNX: student + master may both be ONNX (agent-vs-agent
##     self-play; both load the same AgentOnnx.model_path). While both seats
##     run ONNX, combat_ui.gd shows an on-screen notice; the in-game menu
##     hides the second ONNX entry.
class_name MatchSetup
extends Node

enum Faction { GOOD, EVIL }
enum StudentBrain { HUMAN, ONNX, SCRIPTED }
enum MasterBrain { SCRIPTED, ONNX }
enum GoodSkin {
	KNIGHT, BARBARIAN, CAVEMAN, WITCH, MAGE, RANGER, ROGUE, ROGUE_HOODED,
	## Cycle the arena's `good_roster` pool (arena.tscn) instead of one uniform rig.
	ROSTER_POOL,
}
enum EvilSkin {
	SKELETON_WARRIOR, SKELETON_MINION, SKELETON_MAGE, SKELETON_ROGUE,
	NECROMANCER, VAMPIRE, TIEFLING,
	## Cycle the arena's `evil_roster` pool (arena.tscn) instead of one uniform rig.
	ROSTER_POOL,
}

const STUDENT_BRAIN_SCENES: Dictionary = {
	StudentBrain.HUMAN: "res://scenes/entities/controllers/human_controller.tscn",
	StudentBrain.ONNX: "res://scenes/entities/controllers/onnx_brain.tscn",
	StudentBrain.SCRIPTED: "res://scenes/entities/controllers/hardcoded_brain.tscn",
}

const MASTER_BRAIN_SCENES: Dictionary = {
	MasterBrain.SCRIPTED: "res://scenes/entities/controllers/hardcoded_brain.tscn",
	MasterBrain.ONNX: "res://scenes/entities/controllers/onnx_brain.tscn",
}

const GOOD_RIG_SCENES: Dictionary = {
	GoodSkin.KNIGHT: "res://scenes/entities/rigs/knight_rig.tscn",
	GoodSkin.BARBARIAN: "res://scenes/entities/rigs/barbarian_rig.tscn",
	GoodSkin.CAVEMAN: "res://scenes/entities/rigs/caveman_rig.tscn",
	GoodSkin.WITCH: "res://scenes/entities/rigs/witch_rig.tscn",
	GoodSkin.MAGE: "res://scenes/entities/rigs/mage_rig.tscn",
	GoodSkin.RANGER: "res://scenes/entities/rigs/ranger_rig.tscn",
	GoodSkin.ROGUE: "res://scenes/entities/rigs/rogue_rig.tscn",
	GoodSkin.ROGUE_HOODED: "res://scenes/entities/rigs/rogue_hooded_rig.tscn",
}

const EVIL_RIG_SCENES: Dictionary = {
	EvilSkin.SKELETON_WARRIOR: "res://scenes/entities/rigs/skeleton_warrior_rig.tscn",
	EvilSkin.SKELETON_MINION: "res://scenes/entities/rigs/skeleton_minion_rig.tscn",
	EvilSkin.SKELETON_MAGE: "res://scenes/entities/rigs/skeleton_mage_rig.tscn",
	EvilSkin.SKELETON_ROGUE: "res://scenes/entities/rigs/skeleton_rogue_rig.tscn",
	EvilSkin.NECROMANCER: "res://scenes/entities/rigs/necromancer_rig.tscn",
	EvilSkin.VAMPIRE: "res://scenes/entities/rigs/vampire_rig.tscn",
	EvilSkin.TIEFLING: "res://scenes/entities/rigs/tiefling_rig.tscn",
}

## TRAINING-RELEVANT — which faction occupies the student seat (the
## fighter the RL controller drives; its rig is what the agent sees in every
## obs). The value baked into control_hub.tscn decides what a session runs.
@export var student_faction: Faction = Faction.EVIL
## F5-ONLY (training IGNORES this) — who drives the student seat in editor
## runs. ONNX = watch the policy; HUMAN = play yourself. Training never
## consults it: the RL controller owning that seat is machinery, not data.
@export var student_brain: StudentBrain = StudentBrain.ONNX
## TRAINING-RELEVANT (both modes) — who drives the master seats. SCRIPTED =
## the hardcoded behaviour brains. ONNX = frozen-policy fighters from
## AgentOnnx.model_path (watch two trained fighters duel, or train against an
## older checkpoint).
@export var master_brain: MasterBrain = MasterBrain.SCRIPTED
## TRAINING-RELEVANT — the GOOD faction's skin, whichever seat that faction
## occupies. A uniform skin wins outright; ROSTER_POOL cycles the faction's
## roster (good_roster on arena.tscn) — with a single master it always shows
## the first entry.
@export var good_skin: GoodSkin = GoodSkin.KNIGHT
## TRAINING-RELEVANT — the EVIL faction's skin, same rules as good_skin.
@export var evil_skin: EvilSkin = EvilSkin.SKELETON_WARRIOR


## The autoload instance, or null when the hub is missing (misconfiguration —
## consumers fall back to legacy defaults rather than crash).
static func instance() -> MatchSetup:
	var tree: SceneTree = Engine.get_main_loop() as SceneTree
	if tree == null:
		return null
	return tree.root.get_node_or_null("ControlHub/MatchSetup") as MatchSetup


func get_student_brain_scene() -> PackedScene:
	return _load_scene(STUDENT_BRAIN_SCENES.get(student_brain))


func get_master_brain_scene() -> PackedScene:
	return _load_scene(MASTER_BRAIN_SCENES.get(master_brain))


## The rig the student seat wears — its faction's skin.
func get_student_rig_scene() -> PackedScene:
	return get_rig_for(student_faction)


## The masters are always the other faction.
func get_master_faction() -> Faction:
	return Faction.GOOD if student_faction == Faction.EVIL else Faction.EVIL


## The masters' uniform rig, or null for ROSTER_POOL — the caller then
## cycles the master faction's own roster.
func get_master_rig_scene() -> PackedScene:
	return get_rig_for(get_master_faction())


func get_rig_for(faction: Faction) -> PackedScene:
	if faction == Faction.GOOD:
		return _load_scene(GOOD_RIG_SCENES.get(good_skin))
	return _load_scene(EVIL_RIG_SCENES.get(evil_skin))


## The faction's signature rig (GOOD -> knight, EVIL -> skeleton warrior):
## the last-resort fallback when a ROSTER_POOL pick finds its roster empty.
func get_faction_default_rig(faction: Faction) -> PackedScene:
	if faction == Faction.GOOD:
		return _load_scene(GOOD_RIG_SCENES.get(GoodSkin.KNIGHT))
	return _load_scene(EVIL_RIG_SCENES.get(EvilSkin.SKELETON_WARRIOR))


func _load_scene(path: Variant) -> PackedScene:
	if path == null:
		return null
	return load(path) as PackedScene
