// Unpacks a scene's pictures on every core. Godot loads the pictures a scene names one after another, and for a 2D
// game most of that time is one core unpacking lossless WebP or PNG. When a scene or resource file is about to load,
// the pictures it names are unpacked in the background; Godot's own loader then runs as always and is handed each
// finished picture at the point where it would have unpacked it.
//
// Shared by the Godot 3.6, 4.4 and 4.7 modules (register_types.cpp).

#include "core/io/resource_importer.h"
#include "core/io/resource_loader.h"
#include "core/os/os.h"
#include "core/version.h"
#if VERSION_MAJOR == 3
#include "core/image.h"
#include "core/os/file_access.h"
#else
#include "core/io/file_access.h"
#include "core/io/image.h"
#endif

#include <dispatch/dispatch.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <vector>

namespace op_textures {

#if VERSION_MAJOR == 3
typedef PoolVector<uint8_t> Bytes;
static const char *const EXTENSION = "stex";
#else
typedef Vector<uint8_t> Bytes;
static const char *const EXTENSION = "ctex";
#endif
typedef Ref<Image> (*Unpacker)(const Bytes &);

static Unpacker unpack_webp = nullptr;
static Unpacker unpack_png = nullptr;

// Bytes of unpacked pictures nobody has come for yet. Past the limit Godot unpacks the rest itself.
static const size_t WAITING_MAX = 128u << 20;
static std::atomic<size_t> waiting{ 0 };

struct Level {
	Bytes packed;
	Ref<Image> image;
};

struct Task {
	enum { QUEUED,
		WORKING,
		DONE } state = QUEUED;
	std::deque<Level> levels;
	size_t size = 0;
	uint64_t since = OS::get_singleton()->get_ticks_msec();
	~Task() { waiting -= size; }
};
typedef std::shared_ptr<Task> TaskRef;

static std::mutex lock;
static std::condition_variable changed;
// Never destroyed: the engine is gone when static objects are.
static std::map<String, TaskRef> &tasks = *new std::map<String, TaskRef>; // by the imported file's path
static std::deque<String> &queue = *new std::deque<String>;
static int active = 0;
static thread_local TaskRef current; // the picture this thread is loading

static bool same(const Bytes &p_a, const Bytes &p_b) {
#if VERSION_MAJOR == 3
	return p_a.size() == p_b.size() && memcmp(p_a.read().ptr(), p_b.read().ptr(), p_a.size()) == 0;
#else
	return p_a.size() == p_b.size() && memcmp(p_a.ptr(), p_b.ptr(), p_a.size()) == 0;
#endif
}

// The lossless pictures (one per mipmap) of a .stex or .ctex file; none for the other formats, which need no unpacking.
static std::deque<Level> unpack_file(const String &p_path) {
	std::deque<Level> levels;
#if VERSION_MAJOR == 3
	FileAccessRef f = FileAccess::open(p_path, FileAccess::READ);
	if (!f || f->get_32() != 0x54534447) // GDST
		return levels;
	f->seek(16);
	uint32_t format = f->get_32();
	bool webp = format & (1 << 21);
	if (!webp && !(format & (1 << 20)))
		return levels;
	uint32_t count = f->get_32();
	uint64_t end = f->get_len();
#else
	Ref<FileAccess> f = FileAccess::open(p_path, FileAccess::READ);
	if (f.is_null() || f->get_32() != 0x32545347) // GST2
		return levels;
	f->seek(36);
	uint32_t format = f->get_32();
	bool webp = format == 2;
	if (!webp && format != 1)
		return levels;
	f->get_32(); // width, height
	uint32_t count = f->get_32() + 1;
	f->get_32(); // pixel format
	uint64_t end = f->get_length();
#endif
	Unpacker unpack = webp ? unpack_webp : unpack_png;
	for (uint32_t i = 0; unpack && i < count; i++) {
		uint32_t size = f->get_32();
		if (size == 0 || size > end - f->get_position())
			break;
		Level level;
		level.packed.resize(size);
#if VERSION_MAJOR == 3
		f->get_buffer(level.packed.write().ptr(), size);
#else
		f->get_buffer(level.packed.ptrw(), size);
#endif
		level.image = unpack(level.packed);
		if (level.image.is_null())
			break;
		levels.push_back(level);
	}
	return levels;
}

// With `lock` held.
static void pump() {
	static const int workers = std::max(1, (int)sysconf(_SC_NPROCESSORS_ONLN) - 1); // one core is the loading thread's
	while (active < workers && waiting < WAITING_MAX && !queue.empty()) {
		String path = queue.front();
		queue.pop_front();
		auto found = tasks.find(path);
		if (found == tasks.end() || found->second->state != Task::QUEUED)
			continue;
		TaskRef task = found->second;
		task->state = Task::WORKING;
		active++;
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
			std::deque<Level> levels = unpack_file(path);
			size_t size = 0;
			for (const Level &level : levels)
				size += level.packed.size() + level.image->get_data().size();
			std::lock_guard<std::mutex> guard(lock);
			task->levels.swap(levels);
			task->size = size;
			waiting += size;
			task->state = Task::DONE;
			active--;
			pump();
			changed.notify_all();
		});
	}
}

static Ref<Image> take_or_unpack(const Bytes &p_packed, Unpacker p_unpack) {
	if (!current)
		return p_unpack(p_packed);
	Ref<Image> image;
	{
		std::unique_lock<std::mutex> guard(lock);
		Task *task = current.get();
		changed.wait(guard, [task] { return task->state == Task::DONE; });
		if (!task->levels.empty() && same(task->levels.front().packed, p_packed)) {
			image = task->levels.front().image;
			task->levels.pop_front();
		}
		if (image.is_null() || task->levels.empty()) {
			current.reset();
			pump();
		}
	}
	return image.is_valid() ? image : p_unpack(p_packed);
}

static Ref<Image> take_webp(const Bytes &p_packed) { return take_or_unpack(p_packed, unpack_webp); }
static Ref<Image> take_png(const Bytes &p_packed) { return take_or_unpack(p_packed, unpack_png); }

static void about_to_load_picture(const String &p_path) {
	current.reset();
	std::lock_guard<std::mutex> guard(lock);
	auto found = tasks.find(p_path);
	if (found == tasks.end())
		return;
	if (found->second->state != Task::QUEUED) // not begun: this thread unpacks it itself
		current = found->second;
	tasks.erase(found);
	pump();
}

static void about_to_load_scene(const String &p_path) {
	List<String> dependencies;
	ResourceLoader::get_dependencies(p_path, &dependencies);
	std::vector<String> paths;
	for (const List<String>::Element *e = dependencies.front(); e; e = e->next()) {
		// "res://a.png", or "uid://…::::res://a.png"
		String path = e->get().get_slice("::", e->get().get_slice_count("::") - 1);
		String extension = path.get_extension().to_lower();
		if (extension != "png" && extension != "webp" && extension != "jpg" && extension != "jpeg" && extension != "svg" &&
				extension != "bmp" && extension != "tga")
			continue;
		if (ResourceCache::has(path))
			continue;
		path = ResourceFormatImporter::get_singleton()->get_internal_resource_path(path);
		if (path.get_extension() == EXTENSION)
			paths.push_back(path);
	}
	if (paths.size() < 2)
		return;
	std::lock_guard<std::mutex> guard(lock);
	if (!unpack_webp && Image::webp_unpacker) {
		unpack_webp = Image::webp_unpacker;
		Image::webp_unpacker = take_webp;
	}
	if (!unpack_png && Image::png_unpacker) {
		unpack_png = Image::png_unpacker;
		Image::png_unpacker = take_png;
	}
	// Pictures nobody came for: their scene failed to load.
	uint64_t now = OS::get_singleton()->get_ticks_msec();
	for (auto i = tasks.begin(); i != tasks.end();) {
		if (i->second->state == Task::DONE && now - i->second->since > 10000)
			i = tasks.erase(i);
		else
			++i;
	}
	for (const String &path : paths) {
		TaskRef &task = tasks[path];
		if (!task) {
			task = std::make_shared<Task>();
			queue.push_back(path);
		}
	}
	pump();
}

// First in the list of loaders, it loads nothing: it sees each file just before the file's real loader does.
class Watcher : public ResourceFormatLoader {
public:
#if VERSION_MAJOR == 3
	RES load(const String &p_path, const String &, Error *, bool) override {
#else
	Ref<Resource> load(const String &p_path, const String &, Error *, bool, float *, CacheMode) override {
#endif
		if (p_path.get_extension() == EXTENSION)
			about_to_load_picture(p_path);
		else
			about_to_load_scene(p_path);
		return Ref<Resource>();
	}
	bool recognize_path(const String &p_path, const String &) const override {
		String extension = p_path.get_extension();
		return extension == EXTENSION || extension == "scn" || extension == "tscn" || extension == "res" || extension == "tres";
	}
#if VERSION_MAJOR != 3
	ResourceUID::ID get_resource_uid(const String &) const override { return ResourceUID::INVALID_ID; }
#endif
};

static void watch() {
	ResourceLoader::add_resource_format_loader(Ref<ResourceFormatLoader>(memnew(Watcher)), true);
}

} // namespace op_textures
