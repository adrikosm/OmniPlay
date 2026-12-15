// The module compiles the host shim (op_godot44.mm) with the engine's own flags, and speeds up scene loading.
#include "register_types.h"

#include "../../../godot/modules/omniplay/op_godot_textures.inc"

void initialize_omniplay_module(ModuleInitializationLevel p_level) {
	if (p_level == MODULE_INITIALIZATION_LEVEL_SCENE)
		op_textures::watch();
}
void uninitialize_omniplay_module(ModuleInitializationLevel p_level) {}
