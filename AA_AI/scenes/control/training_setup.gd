## [TRAINING] — The run knobs: physics speed-up, decision rate, and the mode
## the Sync bridge starts in. Sole author — RLManager pulls from here at boot
## (one push, per tree) and ai_main forces HUMAN for editor (F5) sessions
## AFTER that pull, exactly like it overrides the player's brain.
class_name TrainingSetup
extends Node

## TRAINING-RELEVANT — simulation time-scale, mirrored to RLManager/Sync at
## boot (the [RL CONFIG] line names what actually landed). 1.0 = real time;
## higher values run the world faster between decisions.
@export_range(0, 10, 0.1, "or_greater") var speed_up: float = 1.0

## TRAINING-RELEVANT — how many physics ticks pass between two of the agent's decisions — its reaction time. The chosen
## action is held for this whole window, and each decision is one training sample.
##
## Keep this equal to `max_physics_steps_per_frame` (8, the Godot default). While physics is behind its
## target — which it always is in a heavy scene — Godot runs exactly that many steps per rendered frame,
## so this number is also the ticks-per-NEW-observation. A smaller value makes the agent decide more
## often than the world is re-rendered: consecutive decisions then receive the SAME image (duplicate
## frames in the stack, and the environment looks stochastic to the learner). GRLA's own default is 8,
## for the same reason. Full write-up: `ziva_mds/known_issues.md` issue M.
@export var action_repeat: int = 8

## TRAINING-RELEVANT — the mode Sync starts in. TRAINING is the run default; the handshake needs it,
## and a wrong-mode export is otherwise silent (the [RL CONFIG] boot line is the
## catcher). Editor (F5) never runs this value: ai_main forces HUMAN after the
## pull, because an F5 window must not try to handshake with a trainer.
## The mode Sync starts in. Only the two modes this project uses — inference
## runs through OnnxBrain, never through Sync's ONNX_INFERENCE, so it is not
## offered. The values alias Sync.ControlModes, so the hub's baked ints and
## every consumer keep working unchanged. TRAINING is the run default; the
## editor (F5) only boots the training tree when this is TRAINING — ai_main
## routes on it. Editor boots with HUMAN run the single-arena game.
enum Mode { HUMAN = Sync.ControlModes.HUMAN, TRAINING = Sync.ControlModes.TRAINING }

@export var control_mode: Mode = Mode.TRAINING


## The autoload instance, or null when the hub is missing.
static func instance() -> TrainingSetup:
	var tree: SceneTree = Engine.get_main_loop() as SceneTree
	if tree == null:
		return null
	return tree.root.get_node_or_null("ControlHub/TrainingSetup") as TrainingSetup
