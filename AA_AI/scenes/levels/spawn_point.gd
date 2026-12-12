@tool
## [GAME] — Marker for spawn location, tagged with team affiliation.
class_name SpawnPoint
extends Marker3D

## Unique identifier for this spawn point (used for ordered spawning if needed).
@export var spawn_number: int = 1

## Optional team filter. Leave empty for any team.
@export var team: String = ""

## Editor-only marker cylinder: the mesh child is saved INVISIBLE and this
## @tool script flips it on only while the editor runs - so the cylinder is
## a mapping aid in the viewport but can never render in the game or in a
## training build (the obs camera can never see it, frame one included,
## because the saved scene state itself is invisible).
func _process(_delta: float) -> void:
	var cyl: Node3D = get_node_or_null("EditorCylinder")
	if cyl:
		cyl.visible = Engine.is_editor_hint()
