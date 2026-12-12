## [GAME] — Data container: what the entity reports to its controller each frame.
class_name EntityObservation
extends RefCounted

## The entity's own state, provided to the controller each frame so it can
## make informed decisions. For RL controllers this becomes the observation vector.

var position: Vector3 = Vector3.ZERO
var velocity: Vector3 = Vector3.ZERO
var is_on_floor: bool = false
var weapon_active: bool = false
var is_busy: bool = false
## Normalized direction the character faces in the XZ plane.
var facing_direction: Vector2 = Vector2.ZERO
var health: float = 1.0

## Relative positions of other entities in the arena (empty for single-player).
var other_entities: Array[Vector3] = []
