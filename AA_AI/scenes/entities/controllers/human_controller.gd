## [GAME] — Keyboard/mouse input → EntityAction.
class_name HumanController
extends EntityController

## Accumulated camera input from mouse/gamepad, consumed each physics frame.
var _camera_input: Vector2 = Vector2.ZERO
@export var mouse_sensitivity: float = 0.006
@export var gamepad_sensitivity: float = 2.0


func _process(delta: float) -> void:
	# Gamepad right-stick camera
	var joy_dir: Vector2 = Input.get_vector("pan_left", "pan_right", "pan_up", "pan_down")
	if joy_dir.length() > 0.0:
		_camera_input += joy_dir * delta * gamepad_sensitivity


func _input(event: InputEvent) -> void:
	if event is InputEventMouseMotion:
		_camera_input += event.relative * mouse_sensitivity


## Read keyboard/mouse into an action. Camera input is accumulated in _input and
## consumed (reset) here, so a fast mouse flick isn't lost between frames.
func get_action(_obs: EntityObservation) -> EntityAction:
	var action := EntityAction.new()

	# Movement — get_vector returns (right+, down+), so forward = negative Y
	action.movement = Input.get_vector("left", "right", "forward", "backward")
	action.run = Input.is_action_pressed("run")
	action.jump = Input.is_action_just_pressed("jump")
	action.attack = Input.is_action_just_pressed("ability") or Input.is_action_just_pressed("light_attack")
	action.kick = Input.is_action_just_pressed("kick")
	action.punch = Input.is_action_just_pressed("punch")
	action.block = Input.is_action_pressed("block")
	action.switch_weapon = Input.is_action_just_pressed("switch weapon")

	# Camera — consume accumulated input, reset for next frame
	action.camera_rotation = _camera_input
	_camera_input = Vector2.ZERO

	return action
