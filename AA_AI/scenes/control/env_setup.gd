## [GAME + TRAINING] — Which DifficultyConfig boots. arena_controller pulls
## this in every mode; the curriculum switch still works on top of it exactly
## as before (it swaps configs at runtime via apply_curriculum).
class_name EnvSetup
extends Node

## F5-ONLY (training IGNORES this) — starting level for editor sessions.
## Training runs never read it: ai_main pins difficulty_1 before tree-entry
## and the curriculum climbs from L1, so this value only shapes observation.
## Default = difficulty_1: the canonical launch state is level 1.
@export var difficulty: DifficultyConfig = preload("res://scenes/levels/difficulty_1.tres")


static func instance() -> EnvSetup:
	var tree: SceneTree = Engine.get_main_loop() as SceneTree
	if tree == null:
		return null
	return tree.root.get_node_or_null("ControlHub/EnvSetup") as EnvSetup
