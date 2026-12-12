## Fixes the GLTF materials from unshaded to shaded so they respond to scene lighting.
extends Node

func _ready() -> void:
	_fix_materials_recursive(self)

func _enter_tree() -> void:
	# Re-fix on re-attach (arena controller detaches/re-attaches during difficulty swap)
	call_deferred("_fix_materials_recursive", self)

## Walk the tree and patch every material it finds.
func _fix_materials_recursive(node: Node) -> void:
	if node is MeshInstance3D:
		var mi := node as MeshInstance3D
		for i: int in mi.get_surface_override_material_count():
			var mat := mi.get_surface_override_material(i) as StandardMaterial3D
			if mat and mat.shading_mode == BaseMaterial3D.SHADING_MODE_UNSHADED:
				mat.shading_mode = BaseMaterial3D.SHADING_MODE_PER_PIXEL
				mat.roughness = 0.85
	for child in node.get_children():
		_fix_materials_recursive(child)
