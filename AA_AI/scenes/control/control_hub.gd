## [GAME + TRAINING] — Single-source session config for matchups, agent model, and difficulty.
##
## This is an AUTOLOAD: it exists in every process (editor F5 and the exported
## training build alike) and holds pure data only. It contains no mode checks,
## no push logic, and no behavior — consumers pull from it at boot, so the same
## values drive both the F5 preview and the training run. The only context
## difference anywhere is machinery (who physically drives the Player slot),
## never which data wins.
##
## Ownership map (one author per value):
##   MatchSetup    — player/NPC brains + skins (the matchup picker)
##   AgentOnnx     — which .onnx the OnnxBrain loads
##   EnvSetup      — which DifficultyConfig boots (editor sessions)
##   TrainingSetup — speed_up / action_repeat / control_mode (the run knobs;
##                   the arena's RLManager pulls them and pushes to Sync —
##                   [RL CONFIG] stays the effective-value boot line)
extends Node


func _ready() -> void:
	_print_hub_config()


## One boot line, both contexts — the same verification role [RL CONFIG] plays
## for the training knobs: reading the console must always reveal which
## matchup/skins/model/difficulty a session actually ran with.
func _print_hub_config() -> void:
	var match_setup: MatchSetup = get_node_or_null("MatchSetup") as MatchSetup
	var agent_onnx: AgentOnnx = get_node_or_null("AgentOnnx") as AgentOnnx
	var env_setup: EnvSetup = get_node_or_null("EnvSetup") as EnvSetup
	if not match_setup:
		push_error("[HUB] ControlHub is missing its MatchSetup child — config unreadable")
		return
	var diff_name: String = "<none>"
	if env_setup and env_setup.difficulty:
		diff_name = "%s (%s)" % [env_setup.difficulty.display_name,
				env_setup.difficulty.environment_name]
	var model: String = agent_onnx.model_path if agent_onnx else "<no AgentOnnx>"
	var student_skin: String = _skin_name(match_setup, match_setup.student_faction)
	var master_skin: String = _skin_name(match_setup, match_setup.get_master_faction())
	print("[HUB] student=%s/%s/%s | masters=%s/%s/%s | model=%s | difficulty=%s" % [
		MatchSetup.Faction.keys()[match_setup.student_faction],
		MatchSetup.StudentBrain.keys()[match_setup.student_brain],
		student_skin,
		MatchSetup.Faction.keys()[match_setup.get_master_faction()],
		MatchSetup.MasterBrain.keys()[match_setup.master_brain],
		master_skin,
		model, diff_name])


## The short skin name of one faction's current pick (KNIGHT, ROSTER_POOL, ...).
func _skin_name(match_setup: MatchSetup, faction: MatchSetup.Faction) -> String:
	if faction == MatchSetup.Faction.GOOD:
		return MatchSetup.GoodSkin.keys()[match_setup.good_skin]
	return MatchSetup.EvilSkin.keys()[match_setup.evil_skin]
