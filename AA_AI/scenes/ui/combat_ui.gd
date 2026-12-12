## [GAME] — Combat HUD: health bars, stamina bars, team lives, timer, game-over
## screens, and the pause/rematch menu (Esc). The CanvasLayer runs with
## process_mode ALWAYS (set on the node in the scene) so the menu still works
## while the tree is paused.
class_name CombatUI
extends CanvasLayer

@onready var _panel: Panel = $Panel
@onready var _label: Label = $Panel/VBoxContainer/Label
@onready var _restart_button: Button = $Panel/VBoxContainer/RestartButton
@onready var _options_box: VBoxContainer = $Panel/VBoxContainer/OptionsBox
@onready var _timer_label: Label = $TimerLabel
@onready var _lives_label: Label = $LivesLabel
@onready var _score_label: Label = $ScoreLabel
@onready var _player_health_bar: ProgressBar = $PlayerHUD/HealthBar
@onready var _player_stamina_bar: ProgressBar = $PlayerHUD/StaminaBar
@onready var _enemy_health_bar: ProgressBar = $EnemyHUD/HealthBar
@onready var _enemy_name_label: Label = $EnemyHUD/NameLabel

var _game_manager: GameManager


func _ready() -> void:
	_panel.visible = false
	_restart_button.pressed.connect(_on_restart_pressed)
	_lives_label.text = "Lives: 4"
	var parent: Node = get_parent()
	if parent:
		_game_manager = parent.get_node_or_null("GameManager") as GameManager
		if _game_manager:
			_game_manager.lives_changed.connect(_on_lives_changed)
			_game_manager.entity_died.connect(_on_entity_died)
			_game_manager.score_changed.connect(_on_score_changed)
			_on_score_changed(int(_game_manager.get_game_score()))
	
	# Connect to player's CombatComponent signals (deferred — entity may not be ready yet)
	_build_rematch_options()
	_connect_player_signals.call_deferred()


## Wire the HUD to the player's health / stamina / lives signals.
func _connect_player_signals() -> void:
	var player: Entity = _find_player()
	if not player:
		return
	var combat: CombatComponent = player.get_node_or_null("CombatComponent") as CombatComponent
	if combat:
		combat.health_changed.connect(update_player_health)
		combat.stamina_changed.connect(update_player_stamina)
		update_player_health(combat.health, combat.max_health)
		update_player_stamina(combat.stamina, combat.max_stamina)
	
	# Connect to first alive NPC's health
	_connect_enemy_signals()


var _enemy_combat: CombatComponent


## Wire the HUD to the first living enemy's health signal.
func _connect_enemy_signals() -> void:
	# Disconnect previous NPC if any
	if _enemy_combat and _enemy_combat.health_changed.is_connected(update_enemy_health):
		_enemy_combat.health_changed.disconnect(update_enemy_health)
		_enemy_combat = null
	
	var npc: Entity = _find_first_alive_npc()
	if not npc:
		_enemy_health_bar.visible = false
		_enemy_name_label.visible = false
		return
	_enemy_combat = npc.get_node_or_null("CombatComponent") as CombatComponent
	if _enemy_combat:
		_enemy_combat.health_changed.connect(update_enemy_health)
		update_enemy_health(_enemy_combat.health, _enemy_combat.max_health)
		set_enemy_name(npc.name)
		_enemy_health_bar.visible = true
		_enemy_name_label.visible = true


## The first living NPC in this arena — the one whose health bar the HUD shows.
func _find_first_alive_npc() -> Entity:
	var parent: Node = get_parent()
	if not parent:
		return null
	var entities: Node = parent.get_node_or_null("Entities")
	if not entities:
		return null
	var npcs: Node = entities.get_node_or_null("Npcs")
	if not npcs:
		return null
	for child: Node in npcs.get_children():
		if child is Entity and (child as Entity).is_alive:
			return child as Entity
	return null


## The player-side fighter this HUD belongs to.
func _find_player() -> Entity:
	var parent: Node = get_parent()
	if not parent:
		return null
	var entities: Node = parent.get_node_or_null("Entities")
	if not entities:
		return null
	return entities.get_node_or_null("Player") as Entity


## Show the remaining episode time, in seconds.
func update_timer(remaining_seconds: int) -> void:
	_timer_label.text = "Time: %ds" % remaining_seconds
	_timer_label.visible = true


## Set the player's health bar.
func update_player_health(current: float, max_val: float) -> void:
	_player_health_bar.max_value = max_val
	_player_health_bar.value = current


## Set the player's stamina bar.
func update_player_stamina(current: float, max_val: float) -> void:
	_player_stamina_bar.max_value = max_val
	_player_stamina_bar.value = current


## Set the enemy's health bar.
func update_enemy_health(current: float, max_val: float) -> void:
	_enemy_health_bar.max_value = max_val
	_enemy_health_bar.value = current


## Label the enemy bar with the enemy's name.
func set_enemy_name(enemy_name: String) -> void:
	_enemy_name_label.text = enemy_name


var _auto_restart_frames: int = 0
const AUTO_RESTART_DELAY: int = 120


## Show the win panel.
func show_survive() -> void:
	_label.text = "You survived! Victory!"
	_timer_label.visible = false
	_show_panel_after_delay()


## Show the neutral panel for a round that simply ran out of time.
func show_timeout() -> void:
	_label.text = "Time's up!"
	_timer_label.visible = false
	_show_panel_after_delay()


## Show the loss panel.
func show_lost() -> void:
	_label.text = "Out of lives! Defeat!"
	_timer_label.visible = false
	_show_panel_after_delay()


func _on_lives_changed(lives: int) -> void:
	_lives_label.text = "Lives: %d" % lives


## Show the player side's running score for this episode.
func _on_score_changed(score: int) -> void:
	_score_label.text = "Score: %d" % score


func _on_entity_died(entity: Entity, _killer: Entity) -> void:
	# If a NPC died, reconnect enemy health bar to next alive NPC
	if entity.is_npc:
		_connect_enemy_signals()


func _on_restart_pressed() -> void:
	_panel.visible = false
	_timer_label.visible = true
	if _match != null:
		# Rigs and brains are picked when the arena is built, so new rematch
		# options need a full rebuild — reset_all() alone would revive the same
		# fighters. reload_current_scene() re-runs ai_main, which rebuilds the
		# match from the hub.
		if get_tree().paused:
			get_tree().paused = false
		get_tree().reload_current_scene()
		return
	if _game_manager:
		_game_manager.reset_all()


## ---- Rematch options (human play only — training never shows this panel) ----
## The game-over dropdowns are live views of the ControlHub autoload: picking
## an item writes straight onto MatchSetup / AgentOnnx. Those values are
## session state — nothing is ever written back to the scene files — so every
## fresh launch (editor F5 or the exported exe) starts from the settings baked
## into control_hub.tscn, and the running game can never alter the editor's
## config.
var _match: MatchSetup
var _model_paths: Array[String] = []
var _menu_opened_by_key: bool = false
var _student_brain_button: OptionButton
var _master_brain_button: OptionButton
var _onnx_vs_onnx_label: Label


func _build_rematch_options() -> void:
	_match = MatchSetup.instance()
	if _match == null:
		return
	_add_enum_row("Student faction", "student_faction", MatchSetup.Faction.keys())
	_student_brain_button = _add_enum_row("Student brain", "student_brain", MatchSetup.StudentBrain.keys(), _refresh_onnx_exclusivity)
	_master_brain_button = _add_enum_row("Masters brain", "master_brain", MatchSetup.MasterBrain.keys(), _refresh_onnx_exclusivity)
	_add_enum_row("Good skin", "good_skin", MatchSetup.GoodSkin.keys())
	_add_enum_row("Evil skin", "evil_skin", MatchSetup.EvilSkin.keys())
	_add_model_row()
	_build_onnx_vs_onnx_notice()
	_refresh_onnx_exclusivity()


func _add_enum_row(caption: String, property: String, enum_names: Array, on_change: Callable = Callable()) -> OptionButton:
	var row: HBoxContainer = HBoxContainer.new()
	var label: Label = Label.new()
	label.text = caption
	label.custom_minimum_size = Vector2(120, 0)
	row.add_child(label)
	var button: OptionButton = OptionButton.new()
	button.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var current: int = int(_match.get(property))
	for i: int in enum_names.size():
		button.add_item(_pretty(enum_names[i]))
		if i == current:
			button.select(i)
	button.item_selected.connect(func(index: int) -> void:
		_match.set(property, index)
		if on_change.is_valid():
			on_change.call())
	row.add_child(button)
	_options_box.add_child(row)
	return button


func _add_model_row() -> void:
	var agent: AgentOnnx = AgentOnnx.instance()
	if agent == null:
		return
	_model_paths = _list_model_paths()
	var configured: String = agent.model_path.get_file()
	if configured != "" and not _model_paths.any(func(p: String) -> bool:
			return p.get_file() == configured):
		_model_paths.append(agent.model_path)
	_model_paths.sort()
	var row: HBoxContainer = HBoxContainer.new()
	var label: Label = Label.new()
	label.text = "Model"
	label.custom_minimum_size = Vector2(120, 0)
	row.add_child(label)
	var button: OptionButton = OptionButton.new()
	button.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var selected: int = 0
	for i: int in _model_paths.size():
		button.add_item(_model_paths[i].get_file())
		if _model_paths[i].get_file() == configured:
			selected = i
	button.select(selected)
	button.item_selected.connect(func(index: int) -> void:
		agent.model_path = _model_paths[index])
	row.add_child(button)
	_options_box.add_child(row)


## Where .onnx files can actually be read in this launch: res://models under
## the editor; in an export the PCK is unreadable to plain file I/O, so the
## real models are the files beside the executable (plus any user:// copies —
## the same ladder the OnnxBrain itself loads from).
func _list_model_paths() -> Array[String]:
	var paths: Array[String] = []
	var dirs: Array[String] = []
	if OS.has_feature("editor"):
		dirs.append("res://models")
	else:
		dirs.append(OS.get_executable_path().get_base_dir())
		dirs.append("user://models")
	for dir: String in dirs:
		var da: DirAccess = DirAccess.open(dir)
		if da == null:
			continue
		da.list_dir_begin()
		var file_name: String = da.get_next()
		while file_name != "":
			if file_name.ends_with(".onnx"):
				paths.append(dir + "/" + file_name)
			file_name = da.get_next()
		da.list_dir_end()
	var seen: Dictionary = {}
	var unique: Array[String] = []
	for p: String in paths:
		if not seen.has(p.get_file()):
			seen[p.get_file()] = true
			unique.append(p)
	return unique


func _pretty(enum_name: String) -> String:
	return enum_name.to_lower().capitalize()


## Esc mid-episode opens the same panel the game-over screen uses — paused, so
## the player can bail out of a round early instead of waiting out the timer.
## Only the key-opened state closes with Esc; closing the game-over panel would
## strand an ended round with no restart left.
func _unhandled_input(event: InputEvent) -> void:
	if not (event is InputEventKey) or not event.is_pressed() or event.is_echo():
		return
	if not event.is_action("ui_cancel"):
		return
	# Training must never pause or reload on a keypress — its episode flow is
	# owned by the trainer. While the RL manager is in TRAINING mode the key is
	# a strict no-op.
	if _game_manager and _game_manager._is_training():
		return
	if _panel.visible:
		if _menu_opened_by_key:
			_close_menu()
	elif not _game_manager or not _game_manager.is_game_over():
		_open_menu()


func _open_menu() -> void:
	_menu_opened_by_key = true
	_label.text = "Paused"
	get_tree().paused = true
	_panel.visible = true


func _close_menu() -> void:
	_menu_opened_by_key = false
	_panel.visible = false
	_timer_label.visible = true
	get_tree().paused = false


## Only one OnnxBrain may run at a time today (one model drives one seat — a
## second brain comes in a later update). The dropdowns enforce it by disabling
## the Onnx entry on the opposite seat whenever one seat already picked it. A
## pre-baked both-ONNX state (F5 self-play preview) stays editable so it can
## still be configured away.
func _refresh_onnx_exclusivity() -> void:
	_update_onnx_vs_onnx_notice()
	if _student_brain_button == null or _master_brain_button == null:
		return
	var student_onnx: bool = _match.student_brain == MatchSetup.StudentBrain.ONNX
	var master_onnx: bool = _match.master_brain == MatchSetup.MasterBrain.ONNX
	_student_brain_button.set_item_disabled(MatchSetup.StudentBrain.ONNX, master_onnx and not student_onnx)
	_master_brain_button.set_item_disabled(MatchSetup.MasterBrain.ONNX, student_onnx and not master_onnx)


## The big on-screen notice for an ONNX-vs-ONNX matchup: one model CAN drive
## both seats (each brain makes its own loader), but it was trained against
## the scripted NPCs, not against itself — so the fight runs, but the behaviour
## is not designed for it. Purely informational. Tied to the hub's live values:
## switching one seat away from the in-game menu hides it immediately, and the
## restarted match runs the single-ONNX configuration properly. Hidden in
## training, where the RL controller owns the student seat regardless of
## student_brain.
func _build_onnx_vs_onnx_notice() -> void:
	_onnx_vs_onnx_label = Label.new()
	_onnx_vs_onnx_label.text = "The current models don't support ONNX vs ONNX"
	_onnx_vs_onnx_label.add_theme_font_size_override("font_size", 48)
	_onnx_vs_onnx_label.add_theme_color_override("font_color", Color(1, 1, 1))
	_onnx_vs_onnx_label.set_anchors_and_offsets_preset(Control.PRESET_CENTER_TOP)
	_onnx_vs_onnx_label.grow_horizontal = Control.GROW_DIRECTION_BOTH
	_onnx_vs_onnx_label.offset_top = 240.0
	_onnx_vs_onnx_label.visible = false
	add_child(_onnx_vs_onnx_label)


func _update_onnx_vs_onnx_notice() -> void:
	if _onnx_vs_onnx_label == null:
		return
	var both_onnx: bool = _match != null \
			and _match.student_brain == MatchSetup.StudentBrain.ONNX \
			and _match.master_brain == MatchSetup.MasterBrain.ONNX
	var in_training: bool = _game_manager != null and _game_manager._is_training()
	_onnx_vs_onnx_label.visible = both_onnx and not in_training


## The result panel waits ~2 s so the round's final moment (death animation,
## the killing blow) can play out on screen before the options take over.
## Connected via method (not a capturing lambda, not await) so that if the
## scene reloads inside the window, Godot drops the callback automatically
## when this node is freed. The Esc pause menu is immediate and does not pass
## through here.
const GAME_OVER_PANEL_DELAY: float = 2.0


func _show_panel_after_delay() -> void:
	_menu_opened_by_key = false
	get_tree().create_timer(GAME_OVER_PANEL_DELAY).timeout.connect(_on_game_over_panel_due, CONNECT_ONE_SHOT)


func _on_game_over_panel_due() -> void:
	_panel.visible = true
