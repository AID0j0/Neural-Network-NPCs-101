## [GAME + ONNX] — The agent's discrete action set (ids 0-9), in exactly one place.
##
## Shared deliberately: the RL controller (training) and the ONNX brain (in-engine inference) must
## turn an action id into the *same* EntityAction, or a policy that behaved one way while training
## behaves differently after export. See `ziva_mds/onnx_plan.md` phase 3.1.
class_name AgentActions
extends RefCounted

## How many discrete actions the agent has. Python reads this from the handshake, so changing it
## restarts training from scratch.
const COUNT: int = 10

## Camera turn step used by CAMERA_LEFT / CAMERA_RIGHT.
const TURN_SPEED: float = 0.05


## id -> EntityAction. This IS the agent's action set; the match below is the complete list.
static func to_entity_action(action_id: int, turn_speed: float = TURN_SPEED) -> EntityAction:
	var action := EntityAction.new()
	if action_id < 0:
		return action  # No-op: idle (e.g. before Sync has sent an action)
	match action_id:
		0:  # MOVE_FORWARD (W)
			action.movement = Vector2(0, -1)
		1:  # MOVE_LEFT (A)
			action.movement = Vector2(-1, 0)
		2:  # MOVE_BACKWARD (S)
			action.movement = Vector2(0, 1)
		3:  # MOVE_RIGHT (D)
			action.movement = Vector2(1, 0)
		4:  # ATTACK
			action.attack = true
		5:  # BLOCK
			action.block = true
		6:  # CAMERA_LEFT
			action.camera_rotation.x = -turn_speed
		7:  # CAMERA_RIGHT
			action.camera_rotation.x = turn_speed
		8:  # PUNCH (unarmed stun attack: 0 damage, force-staggers — sets up a backstab)
			action.punch = true
		9:  # JUMP — the arena has props and gaps the policy needs to navigate
			# across. Jump costs 50% of max stamina (entity handles the
			# affordability/exhaustion).
			action.jump = true
	# Action ids are part of the policy contract: ids 0-8 are frozen so already
	# exported models keep working; JUMP is id 9. Any id change restarts training
	# from scratch (the handshake carries COUNT to Python automatically).
	return action
