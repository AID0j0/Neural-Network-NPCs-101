## [GAME] — Abstract base for game-side controllers (HumanController, HardcodedBrain).
class_name EntityController
extends Node

## Called every physics frame by the owning Entity.
## Returns the action the entity should execute this frame.
## Override in subclasses (HumanController, RLTrainingController, ONNXInferenceController).
func get_action(_obs: EntityObservation) -> EntityAction:
	return EntityAction.new()
