class_name SpawnCollisionProbe
extends Node

## One-shot headless probe: are env_manor_b3's spawn points standable?
## Per spawn: floor-below check (ray) + solid-intersection check (two spheres
## approximating the fighter capsule: r 0.5, h 2.0, center at ground + 1.0).
## Writes a verdict per spawn to user://spawn_check.txt and quits.

const ENV_SCENE := "res://scenes/levels/env_manor_b3.tscn"
const MAX_GROUND_DROP := 3.0

func _ready() -> void:
	var log := FileAccess.open("user://spawn_check.txt", FileAccess.WRITE)
	var env: Node = (load(ENV_SCENE) as PackedScene).instantiate()
	add_child(env)
	# let the physics space build (trimesh colliders register on tree entry)
	for i in range(4):
		await get_tree().physics_frame

	var sm: Node = env.get_node("SpawnManager")
	var space := (env as Node3D).get_world_3d().direct_space_state
	var shape := SphereShape3D.new()
	shape.radius = 0.55
	var params := PhysicsShapeQueryParameters3D.new()
	params.shape = shape
	params.collide_with_areas = false

	var problems: int = 0
	var checked: int = 0
	for sp in sm.get_children():
		if sp is not Node3D:
			continue
		checked += 1
		var p: Vector3 = (sp as Node3D).global_position
		var verdict := "OK"
		var notes: Array[String] = []

		# 1) floor right below the spawn point
		var down := PhysicsRayQueryParameters3D.create(
			Vector3(p.x, p.y + 0.5, p.z), Vector3(p.x, p.y - MAX_GROUND_DROP, p.z))
		var hit := space.intersect_ray(down)
		var ground: float = p.y - MAX_GROUND_DROP
		if hit.is_empty():
			verdict = "NO FLOOR"
			notes.append("nothing within %.1f m below" % MAX_GROUND_DROP)
		else:
			ground = (hit["position"] as Vector3).y
			notes.append("floor %.2f m below (drop %.2f m)" % [p.y - ground, p.y - ground])

		# 2) fighter body volume at the settled position — two spheres tangent to
		# the floor (bottom edge +0.05 m clear) approximating the r 0.5 / h 2.0
		# capsule from ground+0.05 up to ground+1.95.
		if verdict == "OK":
			for h in [ground + 0.6, ground + 1.4]:
				params.transform = Transform3D(Basis(), Vector3(p.x, h, p.z))
				var solids := space.intersect_shape(params, 16)
				if not solids.is_empty():
					verdict = "INSIDE GEOMETRY"
					var names: Array[String] = []
					for s in solids:
						var col: Object = s["collider"]
						names.append("%s < %s < %s" % [str(col.name),
							str(col.get_parent().name),
							str(col.get_parent().get_parent().name)])
					notes.append("sphere at y+%.1f hits: %s" % [h - ground, ", ".join(names)])

		if verdict != "OK":
			problems += 1
		log.store_line("%-14s (%6.1f, %6.1f, %6.1f)  %s  | %s" % [
			sp.name, p.x, p.y, p.z, verdict, " ".join(notes)])

	log.store_line("---")
	log.store_line("checked %d spawns | problems: %d" % [checked, problems])
	log.close()
	print("SPAWN CHECK: %d checked, %d problems (user://spawn_check.txt)" % [checked, problems])
	get_tree().quit(0 if problems == 0 else 1)
