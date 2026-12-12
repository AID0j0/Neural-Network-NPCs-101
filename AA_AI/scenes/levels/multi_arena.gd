## [TRAINING] — Counts arena children and logs them. Training-only (export builds).
class_name MultiArena
extends Node3D


func _ready() -> void:
	var container: Node3D = $Arenas as Node3D
	var found: int = 0
	for child: Node in container.get_children():
		if child is Node3D:
			found += 1
	print("MultiArena: %d arenas ready" % found)
