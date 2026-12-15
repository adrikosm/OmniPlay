// The PC a desktop game expects to find its files on, for all three Godot engines. Plain C++ and POSIX.
//
// On a PC a Godot game may save beside its .exe (res://, relative paths, OS.get_executable_path()), in Documents or
// in %APPDATA%. On the phone the imported folder is sealed and the app bundle is read-only, so those saves failed.
// Here such paths lead to "pc-files" inside user:// (the game's Saves/slots, so backups carry them), and files the
// game shipped beside its .pck show through from the imported folder. Names match in any case, as on Windows:
// iPhone storage tells "Saves" from "saves".
//
// Native/patches/godot*/*-pc-files.patch sends every path of drivers/unix/{file,dir}_access_unix.cpp through op_files_*.

#include <copyfile.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>

#include <map>
#include <mutex>
#include <string>
#include <vector>

namespace op_files {

static std::string user; // user://; empty until configured, and then every path passes through untouched
static std::string game; // the folder the game believes it was installed in; made on the first write
static std::string shipped; // the imported folder behind it, read-only
static std::string executable;

static bool exists(const std::string &path) {
	struct stat st;
	return lstat(path.c_str(), &st) == 0;
}

static bool is_folder(const std::string &path) {
	struct stat st;
	return stat(path.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

static bool inside(const std::string &path, const std::string &root) {
	return path.compare(0, root.size(), root) == 0 && (path.size() == root.size() || path[root.size()] == '/');
}

static std::vector<std::string> parts(const std::string &path) {
	std::vector<std::string> out;
	for (size_t from = 0; from <= path.size();) {
		size_t to = path.find('/', from);
		if (to == std::string::npos)
			to = path.size();
		const std::string part = path.substr(from, to - from);
		if (part == "..") {
			if (!out.empty())
				out.pop_back();
		} else if (!part.empty() && part != ".") {
			out.push_back(part);
		}
		from = to + 1;
	}
	return out;
}

// Absolute (a relative path starts in the game's folder), with forward slashes and no "." or "..".
static std::string normal(std::string path) {
	for (char &c : path)
		if (c == '\\')
			c = '/';
	std::string out;
	for (const std::string &part : parts(path.empty() || path[0] != '/' ? game + "/" + path : path))
		out += "/" + part;
	return out.empty() ? "/" : out;
}

static std::vector<std::string> names(const std::string &folder) {
	std::vector<std::string> out;
	if (DIR *dir = opendir(folder.c_str())) {
		while (dirent *entry = readdir(dir))
			out.push_back(entry->d_name);
		closedir(dir);
	}
	return out;
}

// The name in `folder` that is `name` in any case, or "".
// shortcut: only ASCII letters are compared without case; use CFStringCompare if a game mixes the case of others.
static std::string match(const std::string &folder, const std::string &name) {
	if (exists(folder + "/" + name))
		return name;
	if (!inside(folder, shipped)) {
		for (const std::string &other : names(folder))
			if (strcasecmp(other.c_str(), name.c_str()) == 0)
				return other;
		return "";
	}
	// The imported folder never changes, and games ask for many files that are not there.
	static std::mutex lock;
	static std::map<std::string, std::vector<std::string>> listed;
	std::lock_guard<std::mutex> guard(lock);
	auto found = listed.find(folder);
	if (found == listed.end())
		found = listed.emplace(folder, names(folder)).first;
	for (const std::string &other : found->second)
		if (strcasecmp(other.c_str(), name.c_str()) == 0)
			return other;
	return "";
}

// `relative` under `root` as it is spelled on disk, from the first part that does not exist on as it was given.
static bool find(const std::string &root, const std::string &relative, std::string &out) {
	out = root + relative;
	if (exists(out))
		return true;
	out = root;
	bool found = exists(root);
	for (const std::string &part : parts(relative)) {
		const std::string name = found ? match(out, part) : "";
		found = !name.empty();
		out += "/" + (found ? name : part);
	}
	return found;
}

static void make_folders(const std::string &path) {
	std::string at;
	for (const std::string &part : parts(path)) {
		at += "/" + part;
		mkdir(at.c_str(), 0755);
	}
}

enum Use { READ, CREATE, CHANGE };

// Where `given` really is.
static std::string path(const char *given, Use use = READ) {
	if (user.empty())
		return given;
	const std::string wanted = normal(given);
	std::string out;
	if (!inside(wanted, user))
		return wanted;
	if (!inside(wanted, game)) {
		find(user, wanted.substr(user.size()), out);
		return out;
	}
	const std::string relative = wanted.substr(game.size());
	if (find(game, relative, out))
		return out;
	std::string original;
	const bool is_shipped = find(shipped, relative, original);
	if (use == READ)
		return is_shipped ? original : out;
	// The folder it goes in exists on the PC when the game shipped it.
	std::string folder;
	if (find(shipped, relative.substr(0, relative.empty() ? 0 : relative.find_last_of('/')), folder)) {
		make_folders(game + folder.substr(shipped.size()));
		find(game, relative, out);
	}
	// shortcut: a shipped file over 32 MB cannot be changed in place, since the copy would count as a save; give the
	// game's folder a place outside Saves if one needs it.
	struct stat st;
	if (is_shipped && use == CHANGE && stat(original.c_str(), &st) == 0 && S_ISREG(st.st_mode) && st.st_size <= 32 << 20)
		copyfile(original.c_str(), out.c_str(), nullptr, COPYFILE_DATA);
	return out;
}

// Called once, before the engine starts. `pack` is the game's .pck, or the .exe that carries it.
static void configure(const std::string &user_dir, const std::string &pack) {
	const size_t slash = pack.find_last_of('/');
	if (user_dir.empty() || slash == std::string::npos)
		return;
	user = user_dir;
	while (user.size() > 1 && user.back() == '/')
		user.pop_back();
	game = user + "/pc-files/game";
	shipped = pack.substr(0, slash);
	const std::string name = pack.substr(slash + 1);
	executable = game + "/" + name.substr(0, name.find_last_of('.')) + ".exe";
}

// The same from the engine's command line, which names the pack.
static void configure_from(int argc, char **argv, const char *user_dir) {
	for (int i = 1; i + 1 < argc; i++)
		if (strcmp(argv[i], "--main-pack") == 0)
			configure(user_dir ? user_dir : "", argv[i + 1]);
}

// A folder of the PC user's home ("" for the home itself), made now: games expect it to exist.
static std::string home(const std::string &name) {
	const std::string folder = user + "/pc-files/home" + (name.empty() ? "" : "/" + name);
	make_folders(folder);
	return folder;
}

// Windows' variables for the folders above, "" for any other.
static std::string environment(const std::string &name) {
	if (user.empty())
		return "";
	if (strcasecmp(name.c_str(), "APPDATA") == 0)
		return home("AppData/Roaming");
	if (strcasecmp(name.c_str(), "LOCALAPPDATA") == 0)
		return home("AppData/Local");
	if (strcasecmp(name.c_str(), "USERPROFILE") == 0 || name == "HOME")
		return home("");
	if (strcasecmp(name.c_str(), "TEMP") == 0 || strcasecmp(name.c_str(), "TMP") == 0)
		return getenv("TMPDIR") ? getenv("TMPDIR") : "";
	return "";
}

// Games encrypt saves with the device id, which changes when the app is reinstalled or the saves move to another
// phone; the id of the first run stays with the saves.
static std::string unique_id(const std::string &current) {
	if (user.empty() || current.empty())
		return current;
	const std::string file = user + "/pc-files/unique-id";
	char kept[128] = {};
	if (FILE *f = fopen(file.c_str(), "r")) {
		const size_t length = fread(kept, 1, sizeof(kept) - 1, f);
		fclose(f);
		if (length > 0)
			return kept;
	}
	make_folders(user + "/pc-files");
	if (FILE *f = fopen(file.c_str(), "w")) {
		fputs(current.c_str(), f);
		fclose(f);
	}
	return current;
}

struct Listing {
	std::vector<dirent> entries;
	size_t next = 0;

	bool add(const std::string &folder) {
		DIR *dir = opendir(folder.c_str());
		if (!dir)
			return false;
		const size_t before = entries.size();
		while (dirent *entry = readdir(dir)) {
			bool known = folder == user && strcmp(entry->d_name, "pc-files") == 0; // not the game's own
			for (size_t i = 0; i < before && !known; i++)
				known = strcasecmp(entries[i].d_name, entry->d_name) == 0;
			if (known)
				continue;
			entries.emplace_back(); // an entry is only as long as its name: copying a whole one reads past the end
			memcpy(&entries.back(), entry, entry->d_reclen);
		}
		closedir(dir);
		return true;
	}
};

} // namespace op_files

extern "C" {
int op_files_stat(const char *p, struct stat *st) { return stat(op_files::path(p).c_str(), st); }
int op_files_lstat(const char *p, struct stat *st) { return lstat(op_files::path(p).c_str(), st); }
int op_files_statvfs(const char *p, struct statvfs *st) { return statvfs(op_files::path(p).c_str(), st); }
int op_files_access(const char *p, int mode) {
	const std::string path = op_files::path(p);
	// What the game shipped can be written: the change goes to its copy.
	return access(path.c_str(), !op_files::user.empty() && op_files::inside(path, op_files::shipped) ? mode & ~W_OK : mode);
}
FILE *op_files_fopen(const char *p, const char *mode) {
	const op_files::Use use = mode[0] != 'r' ? op_files::CREATE : strchr(mode, '+') ? op_files::CHANGE : op_files::READ;
	return fopen(op_files::path(p, use).c_str(), mode);
}
int op_files_mkdir(const char *p, mode_t mode) {
	if (op_files::exists(op_files::path(p))) {
		errno = EEXIST;
		return -1;
	}
	return mkdir(op_files::path(p, op_files::CREATE).c_str(), mode);
}
// Godot changes folder only to check that one exists, and the process has one working folder for every thread: it
// stays where it is, and relative paths start in the game's folder.
int op_files_chdir(const char *p) {
	if (op_files::user.empty())
		return chdir(p);
	if (op_files::is_folder(op_files::path(p)) || op_files::normal(p) == op_files::game)
		return 0;
	errno = ENOENT;
	return -1;
}
char *op_files_getcwd(char *buffer, size_t size) {
	if (op_files::user.empty())
		return getcwd(buffer, size);
	return strlcpy(buffer, op_files::game.c_str(), size) < size ? buffer : nullptr;
}
int op_files_rename(const char *from, const char *to) {
	return rename(op_files::path(from, op_files::CHANGE).c_str(), op_files::path(to, op_files::CREATE).c_str());
}
int op_files_unlink(const char *p) { return unlink(op_files::path(p).c_str()); }
int op_files_rmdir(const char *p) { return rmdir(op_files::path(p).c_str()); }
DIR *op_files_opendir(const char *p) {
	op_files::Listing *listing = new op_files::Listing();
	const std::string path = op_files::path(p);
	bool opened = listing->add(path);
	std::string original;
	if (!op_files::user.empty() && op_files::inside(op_files::normal(p), op_files::game) && !op_files::inside(path, op_files::shipped) &&
			op_files::find(op_files::shipped, op_files::normal(p).substr(op_files::game.size()), original))
		opened = listing->add(original) || opened;
	if (opened)
		return reinterpret_cast<DIR *>(listing);
	delete listing;
	return nullptr;
}
struct dirent *op_files_readdir(DIR *dir) {
	op_files::Listing *listing = reinterpret_cast<op_files::Listing *>(dir);
	return listing->next < listing->entries.size() ? &listing->entries[listing->next++] : nullptr;
}
int op_files_closedir(DIR *dir) {
	delete reinterpret_cast<op_files::Listing *>(dir);
	return 0;
}
}
