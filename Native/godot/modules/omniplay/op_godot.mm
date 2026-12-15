// The host side of the Godot framework: what Godot's iOS export template (drivers/apple_embedded/app.swift and
// GDTAppDelegateService) does at launch, without owning the application.

#include "op_godot.h"

#include "core/config/engine.h"
#include "core/input/input.h"
#include "core/input/input_event.h"
#include "core/object/message_queue.h"
#include "core/os/keyboard.h"
#include "core/os/main_loop.h"
#include "core/version.h"
#include "main/main.h"
#include "scene/main/scene_tree.h"
#include "scene/main/window.h"
#include "servers/rendering/rendering_server.h"
#import "drivers/apple_embedded/app_delegate_service.h"
#import "drivers/apple_embedded/godot_view_apple_embedded.h"
#import "drivers/apple_embedded/godot_view_controller.h"
#import "platform/ios/os_ios.h"

#import <UIKit/UIKit.h>

#include <atomic>

#include "op_godot_pc.inc"
#include "op_godot_state.inc"

#define OP_EXPORT extern "C" __attribute__((visibility("default")))

// user:// and the cache go where OmniPlay keeps the game's saves and caches (stock iOS Godot uses Documents).
class OmniPlayOS : public OmniPlayPC<OS_IOS> {
public:
	String user_dir;
	String cache_dir;
	String get_user_data_dir(const String &p_user_dir) const override { return user_dir; }
	String get_cache_path() const override { return cache_dir.is_empty() ? OS_IOS::get_cache_path() : cache_dir; }
};

// The export template generates these for the project's native iOS plugins; imported games bring none that run.
void godot_apple_embedded_plugins_initialize() {}
void godot_apple_embedded_plugins_deinitialize() {}

static OmniPlayOS *os = nullptr;
static GDTViewController *controller = nil;
static std::atomic<int> status{OP_GODOT_STATUS_IDLE};
// Home while paused from the menu sent the game APPLICATION_PAUSED; its RESUMED is owed on the menu's resume.
static bool resume_owed = false;


OP_EXPORT const char *op_godot_version(void) { return GODOT_VERSION_FULL_CONFIG; }

OP_EXPORT int op_godot_setup(int argc, char **argv, const char *user_dir, const char *cache_dir) {
	if (os)
		return ERR_ALREADY_IN_USE;
	os = new OmniPlayOS();
	os->user_dir = String::utf8(user_dir ? user_dir : "");
	os->cache_dir = String::utf8(cache_dir ? cache_dir : "");
	op_files::configure_from(argc, argv, user_dir);
	Error err = Main::setup(argv[0], argc - 1, &argv[1], false);
	if (err != OK) {
		status = OP_GODOT_STATUS_FAILED;
		return err;
	}
	os->initialize_modules();
	// Desktop exports configured for Vulkan cannot start Vulkan on iOS without MoltenVK; map to Metal.
	for (const char *key : { "rendering/rendering_device/driver.ios", "rendering/rendering_device/driver" }) {
		if (String(ProjectSettings::get_singleton()->get_setting(key, "")).to_lower() == "vulkan") {
			ProjectSettings::get_singleton()->set_setting(key, "metal");
		}
	}
	// The Metal driver keeps no pipeline cache of Godot's kind; looking for one only leaves an empty user://vulkan.
	ProjectSettings::get_singleton()->set_setting("rendering/rendering_device/pipeline_cache/enable", false);
	// Compiled shaders are a cache, not the game's data: without this they land in user://, among the saves (and in
	// every save backup). The renderer reads the path when setup2 creates it.
	if (!os->cache_dir.is_empty())
		Engine::get_singleton()->set_shader_cache_path(os->cache_dir);
	status = OP_GODOT_STATUS_SET_UP;
	return OK;
}

OP_EXPORT void *op_godot_view_controller(void) {
	if (!controller && os) {
		controller = [[GDTViewController alloc] init];
		GDTAppDelegateService.viewController = controller;
		status = OP_GODOT_STATUS_RUNNING;
	}
	return (__bridge void *)controller;
}

OP_EXPORT void op_godot_request(int command) {
	if (!controller)
		return;
	switch (command) {
	case OP_GODOT_COMMAND_PAUSE:
		if (status == OP_GODOT_STATUS_RUNNING) {
			os->on_focus_out();
			op_close::flush();
			[controller.godotView stopRendering];
			status = OP_GODOT_STATUS_PAUSED;
		}
		break;
	case OP_GODOT_COMMAND_RUN:
		if (status == OP_GODOT_STATUS_PAUSED) {
			[controller.godotView startRendering];
			if (resume_owed)
				os->on_exit_background(); // focus in, then APPLICATION_RESUMED
			else
				os->on_focus_in();
			resume_owed = false;
			status = OP_GODOT_STATUS_RUNNING;
		}
		break;
	case OP_GODOT_COMMAND_ABANDON:
		// The engine crashed: only what backgrounding does, nothing that runs more of the game.
		if (status == OP_GODOT_STATUS_RUNNING || status == OP_GODOT_STATUS_PAUSED) {
			os->on_enter_background();
			[controller.godotView stopRendering];
			status = OP_GODOT_STATUS_STOPPED;
		}
		break;
	case OP_GODOT_COMMAND_CLOSE:
		if (status == OP_GODOT_STATUS_RUNNING || status == OP_GODOT_STATUS_PAUSED) {
			status = OP_GODOT_STATUS_RUNNING;
			[controller.godotView startRendering]; // the game may need frames to finish its save
			op_close::ask();
		}
		break;
	case OP_GODOT_COMMAND_STOP:
		if (status == OP_GODOT_STATUS_RUNNING || status == OP_GODOT_STATUS_PAUSED) {
			op_close::flush();
			os->on_enter_background();
			op_close::flush();
			[controller.godotView stopRendering];
			status = OP_GODOT_STATUS_STOPPED;
			op_close::leave_tree();
		}
		break;
	case OP_GODOT_COMMAND_TERMINATE:
		if (status == OP_GODOT_STATUS_RUNNING || status == OP_GODOT_STATUS_PAUSED) {
			op_close::run_out(os);
			op_godot_request(OP_GODOT_COMMAND_STOP);
		}
		break;
	default:
		break;
	}
}

OP_EXPORT int op_godot_status(void) { return status; }
// The engine's own count: it advances only when Godot actually draws.
OP_EXPORT unsigned long op_godot_frames(void) {
	return status >= OP_GODOT_STATUS_RUNNING && Engine::get_singleton() ? Engine::get_singleton()->get_frames_drawn() : 0;
}

OP_EXPORT void op_godot_key(const char *name, int pressed) {
	int now = status;
	if (!name || !Input::get_singleton() || (now != OP_GODOT_STATUS_SET_UP && now != OP_GODOT_STATUS_RUNNING && now != OP_GODOT_STATUS_PAUSED))
		return;
	Key key = find_keycode(String::utf8(name));
	if (key == Key::NONE)
		return;
	Ref<InputEventKey> event;
	event.instantiate();
	event->set_keycode(key);
	event->set_physical_keycode(key);
	event->set_pressed(pressed != 0);
	if (pressed != 0) {
		if (strcmp(name, "Space") == 0) {
			event->set_unicode(U' ');
		} else if (name[0] && !name[1] && (unsigned char)name[0] >= 32 && (unsigned char)name[0] < 127) {
			event->set_unicode((char32_t)(unsigned char)name[0]);
		}
	}
	Input::get_singleton()->parse_input_event(event);
}

OP_EXPORT void op_godot_app_event(int event) {
	if (!os || status == OP_GODOT_STATUS_STOPPED)
		return;
	switch (event) {
	case 0: os->on_focus_out(); break;
	case 1:
		os->on_enter_background();
		op_close::flush();
		resume_owed = status == OP_GODOT_STATUS_PAUSED;
		break;
	// Paused from the menu: leave the engine asleep; on_exit_background would restart rendering and audio.
	case 2: if (status == OP_GODOT_STATUS_RUNNING) os->on_exit_background(); break;
	case 3: if (status == OP_GODOT_STATUS_RUNNING) os->on_focus_in(); break;
	case 4:
		if (OS::get_singleton()->get_main_loop())
			OS::get_singleton()->get_main_loop()->notification(MainLoop::NOTIFICATION_OS_MEMORY_WARNING);
		break;
	default: break;
	}
}

OP_EXPORT char *op_godot_state(const char *request_json) {
	int now = status;
	return op_state::reply(request_json, now == OP_GODOT_STATUS_RUNNING || now == OP_GODOT_STATUS_PAUSED);
}

OP_EXPORT void op_godot_state_free(char *reply) { free(reply); }
