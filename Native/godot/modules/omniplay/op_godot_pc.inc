// What a desktop game expects of the PC, shared by the three Godot shims: its folders (op_godot_files.inc) and being
// told before it closes. The shim includes Godot's headers first and defines OP_GODOT3 for Godot 3.

#include <unistd.h>

#include "op_godot_files.inc"

template <class IOS>
class OmniPlayPC : public IOS {
	static String text(const std::string &from) { return String::utf8(from.c_str()); }

public:
	using IOS::IOS;
	String get_executable_path() const override { return text(op_files::executable); }
	String get_data_path() const override { return text(op_files::home("AppData/Roaming")); }
	String get_config_path() const override { return get_data_path(); }
	String get_unique_id() const override {
		static const std::string id = op_files::unique_id(IOS::get_unique_id().utf8().get_data());
		return text(id);
	}
	bool has_environment(const String &name) const override { return !op_files::environment(name.utf8().get_data()).empty() || IOS::has_environment(name); }
	String get_environment(const String &name) const override {
		const std::string value = op_files::environment(name.utf8().get_data());
		return value.empty() ? IOS::get_environment(name) : text(value);
	}
	String get_system_dir(OS::SystemDir dir, bool) const override {
		switch (dir) {
		case OS::SYSTEM_DIR_DESKTOP: return text(op_files::home("Desktop"));
		case OS::SYSTEM_DIR_DOCUMENTS: return text(op_files::home("Documents"));
		case OS::SYSTEM_DIR_DOWNLOADS: return text(op_files::home("Downloads"));
		case OS::SYSTEM_DIR_MOVIES: return text(op_files::home("Videos"));
		case OS::SYSTEM_DIR_DCIM:
		case OS::SYSTEM_DIR_PICTURES: return text(op_files::home("Pictures"));
		default: return text(op_files::home("Music"));
		}
	}
};

// Closing. Many games save only when their window closes, and some of those saves wait for a timer, a thread or a
// drawn frame, so the host asks for the close, lets the game go on and ends it once it quits or takes too long.
namespace op_close {

#ifndef OP_GODOT3
// As a window passes it on (Window::_propagate_window_notification): not to the windows inside it, whose dialogs
// would take it for their own Cancel.
static void notify(Node *node, int notification) {
	node->notification(notification);
	for (int i = 0; i < node->get_child_count(); i++)
		if (!Object::cast_to<Window>(node->get_child(i)))
			notify(node->get_child(i), notification);
}
#endif

// What a click on the window's close button sends.
static void ask() {
	MainLoop *loop = OS::get_singleton() ? OS::get_singleton()->get_main_loop() : nullptr;
	if (!loop)
		return;
#ifdef OP_GODOT3
	loop->notification(MainLoop::NOTIFICATION_WM_QUIT_REQUEST);
#else
	SceneTree *tree = Object::cast_to<SceneTree>(loop);
	if (!tree || !tree->get_root())
		return;
	notify(tree->get_root(), Node::NOTIFICATION_WM_CLOSE_REQUEST);
	tree->get_root()->emit_signal(StringName("close_requested"));
#endif
}

// Runs what the game deferred to the end of the frame, and hands files it keeps open to the system.
static void flush() {
	if (MessageQueue::get_singleton())
		MessageQueue::get_singleton()->flush();
	fflush(nullptr);
}

// The scene leaves the tree as at a quit (_exit_tree, where games also save). Nothing is freed: Godot's own clean-up
// cannot run in an app that lives on.
static void leave_tree() {
	SceneTree *tree = OS::get_singleton() ? Object::cast_to<SceneTree>(OS::get_singleton()->get_main_loop()) : nullptr;
	if (!tree || !tree->get_root())
		return;
	Node *root = tree->get_root();
	for (int i = root->get_child_count() - 1; i >= 0; i--)
		if (i < root->get_child_count())
			root->remove_child(root->get_child(i));
	flush();
}

// The app is about to die, possibly in the background, where nothing may be drawn: the game gets its close and up to
// two seconds of frames that are not drawn.
template <class IOS>
static void run_out(IOS *os) {
	ask();
#ifdef OP_GODOT3
	VisualServer *server = VisualServer::get_singleton();
#else
	RenderingServer *server = RenderingServer::get_singleton();
#endif
	if (!server)
		return;
	server->set_render_loop_enabled(false);
	for (int i = 0; i < 200 && !os->iterate(); i++)
		usleep(10000);
}

} // namespace op_close
