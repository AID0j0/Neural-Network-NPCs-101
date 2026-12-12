## [GAME + TRAINING] — Which .onnx the OnnxBrain loads. This is the only onnx
## setting that changes regularly; the brain's own rarely-touched exports
## (action_repeat, framestack, image dims, verbose) stay authored on
## onnx_brain.tscn. entity.gd injects this path onto every OnnxBrain instance
## at spawn, before the brain loads the model in its _ready().
class_name AgentOnnx
extends Node

## TRAINING: only with master_brain = ONNX — otherwise F5-only. The .onnx
## every OnnxBrain loads (entity.gd injects this path at spawn, before the
## brain's _ready() loads the model): the F5 watch model (student_brain =
## ONNX) and the frozen-opponent model (master_brain = ONNX) — one model
## serves both sides.
@export_file("*.onnx") var model_path: String = "res://models/m42_17M5_peak.onnx"


static func instance() -> AgentOnnx:
	var tree: SceneTree = Engine.get_main_loop() as SceneTree
	if tree == null:
		return null
	return tree.root.get_node_or_null("ControlHub/AgentOnnx") as AgentOnnx
