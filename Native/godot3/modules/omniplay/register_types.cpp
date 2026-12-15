// The module compiles the host shim (op_godot3.mm) with the engine's own flags, and speeds up scene loading.
#include "register_types.h"

#include "../../../godot/modules/omniplay/op_godot_textures.inc"

void register_omniplay_types() { op_textures::watch(); }
void unregister_omniplay_types() {}
