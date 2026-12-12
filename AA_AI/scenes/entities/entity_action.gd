## [GAME] — Data container: what the controller wants the entity to do this frame.
class_name EntityAction
extends RefCounted

## Camera-relative movement: X = strafe right, Y negative = forward, Y positive = back.
var movement: Vector2 = Vector2.ZERO

## Whether the jump action was triggered this frame.
var jump: bool = false

## Whether the attack/spell action was triggered this frame.
var attack: bool = false

## Whether the kick was triggered this frame.
var kick: bool = false

## Whether the punch was triggered this frame.
var punch: bool = false

## Whether block/defend is being held this frame.
var block: bool = false

## Whether to toggle weapon/spell mode this frame.
var switch_weapon: bool = false

## Whether the run/sprint modifier is active.
var run: bool = false

## Camera rotation delta (yaw_delta, pitch_delta). Used by AI controllers
## to set camera direction; ignored by HumanController which reads mouse directly.
var camera_rotation: Vector2 = Vector2.ZERO
