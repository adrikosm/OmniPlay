# Everything OmniPlay changes about how an embedded Ren'Py runs, in one place. main.py calls install() before
# Ren'Py starts; omniplay_host.rpy, copied into a host folder on the search path, calls periodic() from the
# game's own interaction loop. Python 2.7 and 3 alike: the same file ships in all three engine frameworks.
#
# The host names the game and its folders in a JSON session it leaves in the framework (op_renpy_session), because
# launcher_main owns argv and Python reads the process environment only once.
#
# One engine plays many games. Python cannot start twice in a process, so leaving a game does not end it: the game
# ends in Ren'Py's own restart loop (UtterRestartException, then renpy.reload_all), and the engine waits in
# get_alternate_base, which that loop calls before every game, until the host names the next one. The exception is
# a session with "keep" false: the host asks for that when this engine started while another one was parked
# beneath it on the main thread, which can only run again once this one has returned.

import gc
import io
import json
import os
import shutil
import stat
import sys
import threading
import time

COMMAND_RUN, COMMAND_PAUSE, COMMAND_STOP = 0, 1, 2
STATUS_BOOTING, STATUS_RUNNING, STATUS_PAUSED, STATUS_PARKED = 1, 2, 3, 5

# Script sources and the compiled file Ren'Py writes for each, longest suffix first so a .rpym is not read as a
# .rpy. Ren'Py compiles foo_ren.py to foo.rpyc, the same name a foo.rpy would take.
SCRIPT_SOURCES = (("_ren.py", ".rpyc"), (".rpym", ".rpymc"), (".rpy", ".rpyc"))

PY2 = sys.version_info[0] == 2
STRING_TYPES = (str, unicode) if PY2 else (str, bytes)  # noqa: F821

_library = None
_session = {}
_running = False
_parking = False
_main = None


def env(name, default=None):
    return os.environ.get("OMNIPLAY_RENPY_" + name, default)


def library():
    """The engine framework itself, for the host mailbox in op_renpy.c."""
    global _library
    if _library is None:
        import ctypes

        _library = ctypes.CDLL(env("LIBRARY"))
        _library.op_renpy_idle.argtypes = [ctypes.c_double]
        _library.op_renpy_session.restype = ctypes.c_char_p
        try:
            _library.op_renpy_state_take.restype = ctypes.c_char_p
            _library.op_renpy_state_reply.argtypes = [ctypes.c_char_p]
        except AttributeError:
            pass  # a framework built before the state mailbox
        for sym in ("op_renpy_park", "op_renpy_hide_window"):
            try:
                getattr(_library, sym).argtypes = []
            except AttributeError:
                pass
    return _library


def native(s):
    """os.environ takes byte strings on Python 2."""
    if PY2 and not isinstance(s, str):
        return s.encode("utf-8")
    return s


def install():
    # First, before anything imports Ren'Py: renpy.compat binds open when it is imported.
    install_write_layer()

    import launcher

    # On iOS, Ren'Py puts every game's saves in the app's Documents folder and ignores save_directory; its logs
    # and tracebacks go beside the game, which OmniPlay keeps read-only. Both follow the session instead.
    launcher.path_to_saves = path_to_saves
    launcher.path_to_logdir = path_to_logdir

    global _predefined_searchpath
    _predefined_searchpath = launcher.predefined_searchpath
    launcher.predefined_searchpath = predefined_searchpath

    start_session()

    # Ren'Py's restart loop asks for the game folder here before every game (on iOS, to find downloaded assets).
    import renpy.bootstrap

    renpy.bootstrap.get_alternate_base = alternate_base

    # renpy/common/00iap.rpy looks up the prototype app's IAPHelper class at init on iOS; OmniPlay has none.
    try:
        import pyobjus

        global _autoclass
        _autoclass = pyobjus.autoclass
        pyobjus.autoclass = autoclass
    except ImportError:
        pass

    # Save tokens sign every save with a per-device key and ask before loading one signed elsewhere, which is
    # every save imported from a PC.
    try:
        import renpy.savetoken

        renpy.savetoken.init = token_free_init
    except ImportError:
        pass

    patch_renpy_eval()


def start_session():
    """Points the engine at the game the host named."""
    global _session, _running
    raw = library().op_renpy_session()
    _session = json.loads(raw.decode("utf-8")) if raw else {}
    _running = False

    import iossupport

    iossupport.open_log(_session.get("log"))

    # Until the game's scripts have loaded and initialised, a failure is raised rather than shown on Ren'Py's
    # developer error screen, which would wait for a player who cannot fix it: the game ends at boot, errors.txt
    # keeps the details, and the host falls back to a sibling engine or says what went wrong. omniplay_host.rpy
    # clears this at init 999, so errors during play still get Ren'Py's own screen with Ignore and Rollback.
    os.environ["RENPY_SIMPLE_EXCEPTIONS"] = "1"

    state = sys.modules.get("omniplay_state")
    if state is not None:
        state.forget_frozen()

    basedir = _session.get("basedir")
    if basedir and os.path.isdir(basedir):
        try:
            os.chdir(basedir)
        except OSError:
            pass
    start_write_layer(basedir, _session.get("writedir"), _session.get("overlays"))
    try:
        bring_shipped_saves(basedir, _session.get("savedir"))
    except Exception:
        import traceback

        traceback.print_exc()

    # The host script lives in a writable folder, because Ren'Py writes the compiled .rpyc beside it.
    hostdir = _session.get("hostdir")
    if hostdir:
        if not os.path.isdir(hostdir):
            os.makedirs(hostdir)
        here = os.path.dirname(os.path.abspath(__file__))
        shutil.copyfile(os.path.join(here, "omniplay_host.rpy"), os.path.join(hostdir, "omniplay_host.rpy"))
        # The CJK font goes beside it before Ren'Py scans the search path; kept once copied.
        font = _session.get("cjkFont")
        if font and _session.get("translation") and not os.path.exists(os.path.join(hostdir, CJK_FONT_NAME)):
            try:
                shutil.copyfile(font, os.path.join(hostdir, CJK_FONT_NAME))
            except Exception:
                pass
        os.environ["RENPY_SEARCHPATH"] = native(hostdir)
    else:
        os.environ.pop("RENPY_SEARCHPATH", None)


def bring_shipped_saves(basedir, savedir):
    """
    On a PC Ren'Py also keeps saves in game/saves, so a folder copied from one holds the player's progress there. On
    phones it does not look: before the game's first run they are copied to where this one saves.
    """
    shipped = os.path.join(basedir or "", "game", "saves")
    if not savedir or not os.path.isdir(shipped) or os.path.exists(os.path.join(savedir, "persistent")):
        return
    for name in os.listdir(shipped):
        target = os.path.join(savedir, name)
        if (name.endswith("-LT1.save") or name == "persistent") and not os.path.exists(target):
            shutil.copyfile(os.path.join(shipped, name), target + ".new")
            made = os.stat(os.path.join(shipped, name))
            os.utime(target + ".new", (made.st_atime, made.st_mtime))
            os.rename(target + ".new", target)


# Everything below that Ren'Py calls is a top-level function: Ren'Py snapshots its modules by pickling their
# globals, and a function pickles only by reference to where it is defined.

_predefined_searchpath = None


def path_to_saves(gamedir, save_directory=None):
    return _session.get("savedir")


def path_to_logdir(basedir):
    return _session.get("logdir") or basedir


def predefined_searchpath(commondir):
    """
    The session's cache folder and the overlay tiers (mods, generated media) go in front of game/, so their files
    win: caches built on this device over any the game shipped, mods over the originals. Ren'Py calls this once
    per game, just before it indexes the search path, which is where the script mirror has to be in place.
    """
    rest = _predefined_searchpath(commondir)
    overlays = list(_session.get("overlays", []))
    cache = _session.get("cachedir")
    if not cache:
        return overlays + rest
    global _os_makedirs
    _os_makedirs = os.makedirs

    import renpy

    patch_renpy_eval()

    try:
        mirror_scripts(cache, overlays + [renpy.config.gamedir])
    except Exception:
        # A mirror that cannot be built only costs the compile it would have saved; it must not cost the game.
        import traceback

        traceback.print_exc()
    # Files the game wrote into its own game/ folder are found by Ren'Py's loader too.
    written = os.path.join(_write_root, "game") if _write_root else None
    if written and not os.path.isdir(written):
        _os_makedirs(written)
    return [cache] + overlays + ([written] if written else []) + rest


def mirror_scripts(mirror, dirs):
    """
    Ren'Py compiles every script beside its source, and OmniPlay seals the game's own folder read-only: a game
    that ships .rpy without .rpyc logs a PermissionError per file and parses its whole script set again on every
    launch. Each such source is linked into the session's cache folder, which comes first on the search path, so
    Ren'Py finds the script there, writes the .rpyc next to the link, and the next launch loads what this one
    compiled. A game that ships its .rpyc is left alone and still loads straight from its own folder.

    `dirs` are the search path folders that hold the game's scripts, in the order Ren'Py searches them; the first
    one to claim a name owns it, exactly as Ren'Py's own index does, so a mod still wins over the original.
    """
    wanted = {}
    claimed = set()
    compiled_to_sources = {}
    for source_ext, comp_ext in SCRIPT_SOURCES:
        compiled_to_sources.setdefault(comp_ext, []).append(source_ext)
    for dn in dirs:
        if not os.path.isdir(dn):
            continue
        for source, compiled in walk_scripts(dn):
            if source in claimed:
                continue
            claimed.add(source)
            if not os.path.exists(os.path.join(dn, compiled)):
                wanted[source] = (os.path.join(dn, source), compiled)
        # A compiled script in an earlier layer (a mod's .rpyc) must not be shadowed by a later layer's loose .rpy.
        for here, subdirs, files in os.walk(dn):
            subdirs[:] = [d for d in subdirs if not d.startswith(".")]
            at = os.path.relpath(here, dn)
            at = "" if at == "." else at + "/"
            for name in files:
                for comp_ext, source_exts in compiled_to_sources.items():
                    if name.endswith(comp_ext):
                        stem = at + name[: -len(comp_ext)]
                        for source_ext in source_exts:
                            claimed.add(stem + source_ext)
                        break

    keep = set()
    lib = library()
    for idx, source in enumerate(sorted(wanted)):
        if idx % 50 == 49:
            # Keep CrashGuard heartbeat alive during huge cold-boot script trees.
            lib.op_renpy_idle(0.0)
        target, compiled = wanted[source]
        link = os.path.join(mirror, source)
        try:
            relinked = not (os.path.islink(link) and os.readlink(link) == target)
            if relinked:
                folder = os.path.dirname(link)
                if not os.path.isdir(folder):
                    os.makedirs(folder)
                if os.path.lexists(link):
                    os.remove(link)
                os.symlink(target, link)
            # A mod's script without its compiled file leaves the game's own .rpyc of that name visible further down
            # the search path, and Ren'Py would load both ("given a default a second time"). An empty file claims the
            # name first; Ren'Py reads no digest from it, so it compiles the source and writes over it.
            placeholder = os.path.join(mirror, compiled)
            if relinked or not os.path.exists(placeholder):
                open(placeholder, "wb").close()
        except OSError:
            continue
        keep.add(source)
        keep.add(compiled)
    prune_scripts(mirror, keep)


def walk_scripts(folder):
    """Yields (source, compiled) names, relative to `folder`, for every script source under it."""
    for here, subdirs, files in os.walk(folder):
        subdirs[:] = [d for d in subdirs if not d.startswith(".")]
        at = os.path.relpath(here, folder)
        at = "" if at == "." else at + "/"
        for name in files:
            for suffix, compiled in SCRIPT_SOURCES:
                if name.endswith(suffix):
                    yield at + name, at + name[: -len(suffix)] + compiled
                    break


def prune_scripts(mirror, keep):
    """
    Drops the links, and the compiled files beside them, for scripts the game no longer has. A dangling link is
    worse than no link: Ren'Py would fall back to the stale .rpyc next to it and play a script that is gone.
    """
    suffixes = tuple(suffix for pair in SCRIPT_SOURCES for suffix in pair)
    lib = library()
    checked = 0
    for here, subdirs, files in os.walk(mirror):
        subdirs[:] = [d for d in subdirs if not d.startswith(".")]
        at = os.path.relpath(here, mirror)
        at = "" if at == "." else at + "/"
        for name in files:
            checked += 1
            if checked % 100 == 0:
                lib.op_renpy_idle(0.0)
            if name.endswith(suffixes) and at + name not in keep:
                try:
                    os.remove(os.path.join(here, name))
                except OSError:
                    pass


def cache_path(fn):
    """
    Replaces renpy.loader.get_path, the one place Ren'Py asks where to write its caches (compiled Python bytecode,
    script analysis, shaders). The game folder is read-only; the session's cache folder is writable and searched
    first, so the next launch reads what this one wrote instead of compiling again.
    """
    fn = os.path.join(_session["cachedir"], fn)
    try:
        os.makedirs(os.path.dirname(fn))
    except OSError:
        pass
    return fn


_elide_filename = None


def install_elide():
    global _elide_filename
    import renpy.lexer

    if renpy.lexer.elide_filename is not elide_filename:
        _elide_filename = renpy.lexer.elide_filename
        renpy.lexer.elide_filename = elide_filename
    patch(renpy.script.Script, "assign_names", steady_names)


def steady_names(assign_names):
    """
    Ren'Py names the statements it compiles after the time of day, and a save finds its place in the story by those
    names. Compiled files live in the cache folder here (mirror_scripts), which iOS may empty and a restored backup does
    not have: compiled again, the script would no longer fit any save. Named after the source instead, it always does.
    """

    def call(self, stmts, fn):
        import zlib

        import renpy

        try:
            source = renpy.loader.load(fn[len("game/"):] if fn.startswith("game/") else fn)
            version = zlib.crc32(source.read()) & 0x7FFFFFFF
            source.close()
        except Exception:
            return assign_names(self, stmts, fn)
        nodes = renpy.script.collapse_stmts(stmts)
        taken = set(node.name for node in nodes)
        serial = 0
        for node in nodes:
            if node.name is None:
                while (fn, version, serial) in taken:
                    serial += 1
                node.name = (fn, version, serial)
                serial += 1

    return call


def elide_filename(fn):
    """
    Replaces renpy.lexer.elide_filename. Ren'Py names a script's nodes, and the prefix that mangles its __names,
    after the file's path inside the game, and both go into save files. A script Ren'Py read through the mirror
    (mirror_scripts) sits outside the game, so it is named as if it were still in game/: the cache folder is a
    path with the app's container id in it, which a reinstall changes, and saves must outlive that.
    """
    import renpy

    cache = _session.get("cachedir")
    if cache:
        # The session's folders arrive with a trailing slash, so Ren'Py's own dir + "/" + fn leaves a double one.
        prefix = cache.replace("\\", "/").rstrip("/") + "/"
        inside = fn.replace("\\", "/")
        if inside.startswith(prefix):
            return _elide_filename(os.path.join(renpy.config.gamedir, inside[len(prefix):].lstrip("/")))
    return _elide_filename(fn)


# Writes into the game folder. OmniPlay keeps the imported game read-only, but some games write beside themselves:
# A game may require a first-run flag or add and remove files as the story progresses. Ren'Py 7 writes compiled
# translations (tl/*.rpymc) there. Python file calls aimed inside the game folder go
# to a per-game writable folder kept with the saves instead: reads look there first, writes always land there, and a
# deleted original is remembered in a list so it stays deleted. Paths outside the game folder are untouched.
_write_base = None
_write_root = None
_write_removed = set()
_overlays = []
_orig = {}
_os_makedirs = None


def start_write_layer(base, write, overlays=None):
    global _write_base, _write_root, _write_removed, _overlays
    _write_base = os.path.join(os.path.abspath(base), "") if base and write else None
    _write_root = write if _write_base else None
    _overlays = list(overlays) if (_write_base and overlays) else []
    _write_removed = set()
    if _write_root:
        if not os.path.isdir(_write_root):
            os.makedirs(_write_root)
        try:
            with _orig["open"](os.path.join(_write_root, ".omniplay-removed.json"), "r") as f:
                _write_removed = set(json.load(f))
        except Exception:
            pass


def _overlay_path(rel):
    """First matching mod/overlay path for a game-relative path under game/, else None."""
    if not _overlays:
        return None
    if rel == "game":
        sub = ""
    elif rel.startswith("game/"):
        sub = rel[5:]
    else:
        return None
    for folder in _overlays:
        candidate = os.path.join(folder, sub) if sub else folder
        if _orig["exists"](candidate):
            return candidate
    return None


def _rel(path):
    """The game-relative path for a path inside the game folder, else None. abspath only: no filesystem calls."""
    if not _write_base or isinstance(path, int):
        return None
    try:
        if hasattr(os, "fspath"):
            path = os.fspath(path)
        if isinstance(path, bytes) and not isinstance(path, str):
            path = path.decode("utf-8")
        full = os.path.abspath(path)
    except Exception:
        return None
    if os.path.join(full, "") == _write_base:
        return ""
    return full[len(_write_base):] if full.startswith(_write_base) else None


def _save_removed():
    path = os.path.join(_write_root, ".omniplay-removed.json")
    with _orig["open"](path + ".new", "w") as f:
        f.write(u"" + json.dumps(sorted(_write_removed)))
    _orig["rename"](path + ".new", path)


def _real_exists(path):
    """os.path.exists and isdir ask os.stat, which is this layer's own by now."""
    try:
        _orig["stat"](path)
    except (OSError, ValueError):
        return False
    return True


def _real_isdir(path):
    try:
        return stat.S_ISDIR(_orig["stat"](path).st_mode)
    except (OSError, ValueError):
        return False


def _missing(path):
    import errno

    return OSError(errno.ENOENT, "No such file or directory", path)


def _written(rel):
    return os.path.join(_write_root, rel)


def _layer_bopen(path, mode="r", *args, **kwargs):
    """The builtin open: on Python 2 it returns byte-string files where io.open returns unicode ones."""
    return _layer_open(path, mode, *args, _opener=_orig["bopen"], **kwargs)


def _layer_open(path, mode="r", *args, **kwargs):
    opener = kwargs.pop("_opener", None) or _orig["open"]
    rel = _rel(path)
    if rel is None:
        return opener(path, mode, *args, **kwargs)
    # Python 3.9's pathlib opens the file itself, at the path it was given, whatever name arrives here.
    kwargs.pop("opener", None)
    target = _written(rel)
    if any(c in mode for c in "wax+"):
        folder = os.path.dirname(target)
        if not os.path.isdir(folder):
            _orig["makedirs"](folder)
        # Copy-on-Write for append / read-write modes so existing file contents are preserved.
        if any(c in mode for c in "a+") and not _orig["exists"](target) and rel not in _write_removed:
            src_existing = _overlay_path(rel)
            if src_existing is None and _orig["exists"](path):
                src_existing = path
            if src_existing is not None and os.path.isfile(src_existing):
                try:
                    shutil.copyfile(src_existing, target)
                except OSError:
                    pass
        if rel in _write_removed:
            _write_removed.discard(rel)
            _save_removed()
        return opener(target, mode, *args, **kwargs)
    if _orig["exists"](target):
        return opener(target, mode, *args, **kwargs)
    if rel in _write_removed:
        raise _missing(path)
    over = _overlay_path(rel)
    if over is not None:
        return opener(over, mode, *args, **kwargs)
    return opener(path, mode, *args, **kwargs)


def _layer_stat(path, *args, **kwargs):
    rel = _rel(path)
    if rel is not None:
        if _orig["exists"](_written(rel)):
            return _orig["stat"](_written(rel), *args, **kwargs)
        if rel in _write_removed:
            raise _missing(path)
        over = _overlay_path(rel)
        if over is not None:
            return _orig["stat"](over, *args, **kwargs)
    return _orig["stat"](path, *args, **kwargs)


def _layer_listdir(path="."):
    rel = _rel(path)
    if rel is None:
        return _orig["listdir"](path)
    names = set()
    found = False
    folders = [path, _written(rel)]
    if _overlays and (rel == "game" or rel.startswith("game/")):
        sub = "" if rel == "game" else rel[5:]
        for folder in _overlays:
            folders.append(os.path.join(folder, sub) if sub else folder)
    for folder in folders:
        if _real_isdir(folder):
            found = True
            names.update(_orig["listdir"](folder))
    if not found:
        raise _missing(path)
    prefix = os.path.join(rel, "") if rel else ""
    return sorted(n for n in names if prefix + n not in _write_removed and n != ".omniplay-removed.json")


def _layer_remove(path, *args, **kwargs):
    rel = _rel(path)
    if rel is None:
        return _orig["remove"](path, *args, **kwargs)
    had = False
    if _orig["exists"](_written(rel)):
        _orig["remove"](_written(rel))
        had = True
    if _orig["exists"](path) and rel not in _write_removed:
        _write_removed.add(rel)
        _save_removed()
        had = True
    if not had:
        raise _missing(path)


def _layer_lstat(path, *args, **kwargs):
    rel = _rel(path)
    if rel is not None:
        if _orig["exists"](_written(rel)):
            return _orig["lstat"](_written(rel), *args, **kwargs)
        if rel in _write_removed:
            raise _missing(path)
        over = _overlay_path(rel)
        if over is not None:
            return _orig["lstat"](over, *args, **kwargs)
    return _orig["lstat"](path, *args, **kwargs)


def _layer_makedirs(path, mode=0o777, exist_ok=False):
    rel = _rel(path)
    if rel is None:
        if PY2:
            return _orig["makedirs"](path, mode)
        return _orig["makedirs"](path, mode, exist_ok=exist_ok)
    target = _written(rel)
    if PY2:
        if os.path.isdir(target) and exist_ok:
            return
        return _orig["makedirs"](target, mode)
    return _orig["makedirs"](target, mode, exist_ok=exist_ok)


def _layer_mkdir(path, *args, **kwargs):
    rel = _rel(path)
    if rel is None:
        return _orig["mkdir"](path, *args, **kwargs)
    target = _written(rel)
    parent = os.path.dirname(target)
    if parent and not os.path.isdir(parent):
        _orig["makedirs"](parent)
    return _orig["mkdir"](target, *args, **kwargs)


def _layer_rename(src, dst, *args, **kwargs):
    rel_src, rel_dst = _rel(src), _rel(dst)
    if rel_src is None and rel_dst is None:
        return _orig["rename"](src, dst, *args, **kwargs)
    if os.path.isdir(src):
        for name in _layer_listdir(src):
            _layer_rename(os.path.join(src, name), os.path.join(dst, name))
        if rel_src is not None:
            _layer_rmdir(src)
        return
    target = dst if rel_dst is None else _written(rel_dst)
    folder = os.path.dirname(target)
    if folder and not _real_isdir(folder):
        _orig["makedirs"](folder)
    # Games write a save under another name and rename it into place; the last step is one rename here too, so an app
    # killed at any moment leaves the old file or the new one.
    ready = src if rel_src is None else _written(rel_src)
    if not _real_exists(ready):
        ready = target + ".new"
        with _layer_open(src, "rb") as f:
            data = f.read()
        with _orig["open"](ready, "wb") as f:
            f.write(data)
    _orig["rename"](ready, target)
    gone = rel_src is not None and _real_exists(src) and rel_src not in _write_removed
    if gone or rel_dst in _write_removed:
        if gone:
            _write_removed.add(rel_src)
        _write_removed.discard(rel_dst)
        _save_removed()


def _layer_rmdir(path, *args, **kwargs):
    rel = _rel(path)
    if rel is None:
        return _orig["rmdir"](path, *args, **kwargs)
    if _real_isdir(_written(rel)):
        _orig["rmdir"](_written(rel))
    elif not os.path.isdir(path):
        raise _missing(path)
    if _real_isdir(path) and rel not in _write_removed:
        _write_removed.add(rel)
        _save_removed()


def _layer_access(path, mode, *args, **kwargs):
    """Whatever the game can see in its own folder, it can write: the layer takes it."""
    if _rel(path) is None:
        return _orig["access"](path, mode, *args, **kwargs)
    return os.path.exists(path)


def _layer_utime(path, *args, **kwargs):
    return _orig["utime"](_changed(path), *args, **kwargs)


def _layer_chmod(path, mode, *args, **kwargs):
    # shutil.copy passes on the sealed original's read-only mode; the game still has to be able to write its copy.
    target = _changed(path)
    return _orig["chmod"](target, mode if target is path else mode | 0o200, *args, **kwargs)


def _layer_chflags(path, *args, **kwargs):
    return _orig["chflags"](_changed(path), *args, **kwargs)


def _changed(path):
    """The game's own copy of a file in the layer, where shutil.copy sets dates and permissions; else `path`."""
    rel = _rel(path)
    return path if rel is None or not _real_exists(_written(rel)) else _written(rel)


def _layer_scandir(path="."):
    rel = _rel(path)
    if rel is None:
        return _orig["scandir"](path)
    # Materialize merged entries across write layer, overlays, and original dir.
    seen = set()
    entries = []
    folders = [_written(rel)]
    if _overlays and (rel == "game" or rel.startswith("game/")):
        sub = "" if rel == "game" else rel[5:]
        for folder in _overlays:
            folders.append(os.path.join(folder, sub) if sub else folder)
    folders.append(path)
    prefix = os.path.join(rel, "") if rel else ""
    found = False
    for folder in folders:
        if _real_isdir(folder):
            found = True
            for e in _orig["scandir"](folder):
                if e.name == ".omniplay-removed.json" or e.name in seen or prefix + e.name in _write_removed:
                    continue
                seen.add(e.name)
                entries.append(e)
    if not found:
        raise _missing(path)

    return _Entries(entries)


class _Entries(object):
    """What os.scandir returns: an iterator (os.walk calls next on it) and a context manager."""

    def __init__(self, entries):
        self._next = iter(entries)

    def __iter__(self):
        return self

    def __next__(self):
        return next(self._next)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def close(self):
        pass


def install_write_layer():
    if _orig:
        return
    # Not by trying `builtins` first: the 7.8 engine ships python-future, whose module of that name nothing reads.
    if PY2:
        import __builtin__ as builtins
    else:
        import builtins

    _orig.update(open=io.open, bopen=builtins.open, stat=os.stat, lstat=os.lstat, listdir=os.listdir, remove=os.remove,
                 mkdir=os.mkdir, rename=os.rename, makedirs=os.makedirs, exists=_real_exists, rmdir=os.rmdir, access=os.access, utime=os.utime,
                 chmod=os.chmod)
    if hasattr(os, "scandir"):
        _orig["scandir"] = os.scandir
        os.scandir = _layer_scandir
    builtins.open = _layer_bopen
    io.open = _layer_open
    os.stat = _layer_stat
    os.lstat = _layer_lstat
    os.listdir = _layer_listdir
    os.remove = os.unlink = _layer_remove
    os.mkdir = _layer_mkdir
    os.makedirs = _layer_makedirs
    os.rename = _layer_rename
    if hasattr(os, "replace"):
        os.replace = _layer_rename
    os.rmdir = _layer_rmdir
    os.access = _layer_access
    os.utime = _layer_utime
    os.chmod = _layer_chmod
    if hasattr(os, "chflags"):
        _orig["chflags"] = os.chflags
        os.chflags = _layer_chflags
    # shutil.rmtree deletes by names relative to an open folder, which the layer would take for the game's own files.
    shutil._use_fd_functions = False
    try:
        import pathlib

        accessor = pathlib._NormalAccessor
    except (ImportError, AttributeError):
        return  # Python 2 has no pathlib, and 3.12's asks os itself
    # Python 3.9's keeps the functions as class attributes, where one written in Python would be called as a method.
    for name in ("stat", "lstat", "listdir", "scandir", "mkdir", "unlink", "rmdir", "rename", "replace", "chmod", "utime"):
        if hasattr(accessor, name):
            setattr(accessor, name, staticmethod(getattr(os, name)))


_index_files = None


def index_files():
    _index_files()
    for finder in sys.meta_path:
        if type(finder).__name__ == "RenpyImporter":
            finder.invalidate_caches()


def alternate_base(basedir, always=False):
    """
    Ren'Py's bootstrap loop calls this before every game. The first time, the game is the one on the command line.
    After a game ends, the engine waits here for the host's next one.
    """
    global _parking
    import renpy
    import renpy.main

    # Clear any renderer-skip flag left by run_game after an early boot error so the next game creates its display.
    renpy.session.pop("_keep_renderer", None)

    # The loop calls renpy.main.main through the module, so wrapping it here covers every game.
    global _main
    if renpy.main.main is not run_game:
        _main = renpy.main.main
        renpy.main.main = run_game

    # Ren'Py rebuilds its file index for each game but leaves its importer's module list as it was built: an import
    # resolved earlier (this script's own, or the previous game's) kept game/python-packages out of reach, and
    # KSRE's "import pypresence" failed. Rebuilding the index now clears that list too.
    import renpy.loader

    global _index_files
    if getattr(renpy.loader, "index_files", index_files) is not index_files:
        _index_files = renpy.loader.index_files
        renpy.loader.index_files = index_files

    if _parking:
        _parking = False
        # Nothing here may raise: Ren'Py's loop would swallow it and silently restart the last game unparked.
        try:
            forget_game(basedir)
        except Exception:
            import traceback

            traceback.print_exc()
        park()
        start_session()
        library().op_renpy_set_status(STATUS_BOOTING)

    import renpy.loader

    if _session.get("cachedir"):
        renpy.loader.get_path = cache_path
        install_elide()
    return _session.get("basedir") or basedir


def run_game():
    """
    Runs one game. However it ends (its own menu, the host asking, a script that fails to load), the engine is
    kept: the ending becomes Ren'Py's utter restart, which reloads Ren'Py and comes back to alternate_base for the
    next game. Left to Ren'Py, a load error would end Python and spend the engine for every other game.
    """
    global _parking
    import renpy

    keep = _session.get("keep", True)
    try:
        _main()
    except renpy.game.QuitException as e:
        # Hide SDL window immediately so the player never sees a frozen black screen during teardown/parking.
        hide = getattr(library(), "op_renpy_hide_window", None)
        if hide is not None and not e.relaunch:
            try:
                hide()
            except Exception:
                pass
        # A game that asks to relaunch itself starts over in place; subprocess cannot start a copy on iOS.
        if not keep and not e.relaunch:
            raise
        _parking = not e.relaunch
    except renpy.game.ParseErrorException:
        if not keep:
            raise
        _parking = True
    except renpy.game.UtterRestartException:
        # The game's own reload (the error screen's Reload, Shift+R): Ren'Py restarts it in place from its reload save.
        raise
    except Exception as e:
        if not keep:
            raise
        # Writes traceback.txt into the session's log folder (path_to_logdir), as Ren'Py's own loop would.
        try:
            renpy.error.report_exception(e, False)
        except Exception:
            import traceback

            traceback.print_exc()
        _parking = True
    # reload_all calls renpy.display.draw.quit() whenever _keep_renderer is false; a game that fails before creating
    # a renderer leaves draw as None and would crash reload_all and spend the engine.
    renpy.session["_keep_renderer"] = getattr(renpy.display, "draw", None) is None
    raise renpy.game.UtterRestartException()


def forget_game(basedir):
    """
    Clears what Ren'Py's reload keeps on purpose because it expects the same game back: the Python modules the game
    imported (the next game could pick up one of the same name) and the registered test cases (a second game's
    `global` suite is refused as a duplicate).
    """
    test = sys.modules.get("renpy.test.testexecution")
    if test is not None:
        test.testcases.clear()
        if hasattr(test, "global_test_suite"):
            test.global_test_suite = None

    prefix = os.path.join(_session.get("basedir") or basedir, "")
    for name, module in list(sys.modules.items()):
        # The module's own dict, not getattr: placeholders such as pygame_sdl2's for a submodule it lacks raise
        # on any attribute they do not have.
        try:
            attrs = vars(module)
        except TypeError:
            continue
        path = attrs.get("__file__") or ""
        if type(attrs.get("__loader__")).__name__ == "RenpyImporter" or path.startswith(prefix):
            del sys.modules[name]
    gc.collect()


def park():
    """Holds the engine, with the host's UI alive, until the host names another game."""
    lib = library()
    lib.op_renpy_request(COMMAND_STOP)
    lib.op_renpy_set_status(STATUS_PARKED)
    sys.stdout.write("OmniPlay: game ended; engine parked\n")
    park_fn = getattr(lib, "op_renpy_park", None)
    if park_fn is not None:
        park_fn()
        return
    while lib.op_renpy_command() != COMMAND_RUN:
        # A stop that lands after the host named a game (status BOOTING) but before this loop saw RUN would leave the
        # engine looking busy for good; parked is what it is.
        lib.op_renpy_set_status(STATUS_PARKED)
        lib.op_renpy_idle(0.1)


_previous_open = None


def switches():
    """The player's developer switches for this game (Ren'Py Tools), applied by omniplay_host.rpy at init 999."""
    return _session.get("switches") or {}


_dictionary = None
DICTIONARY_LIMIT = 64 << 20
# Live translation (TRANS-006): lines the dictionary missed wait in _missed until the host collects them through the
# state mailbox, and its translations land in _live; a line is asked about once per game.
_live = {}
_asked = set()
_missed = []
ASK_LIMIT = 5000


def load_translation():
    """
    The session's MTool dictionary ({original: translation}), read once per game within 64 MiB. True when the text
    filter is needed: a dictionary, or live translation on.
    """
    global _dictionary
    _dictionary = None
    _live.clear()
    _asked.clear()
    del _missed[:]
    path = _session.get("translation")
    if path:
        try:
            if os.path.getsize(path) > DICTIONARY_LIMIT:
                sys.stdout.write("OmniPlay: translation dictionary too large\n")
            else:
                # Bytes, the BOM dropped by hand and plain UTF-8: Python 2's embedded codecs have no "utf-8-sig".
                with open(path, "rb") as f:
                    data = f.read()
                if data[:3] == b"\xef\xbb\xbf":
                    data = data[3:]
                loaded = json.loads(data.decode("utf-8"))
                if isinstance(loaded, dict):
                    _dictionary = loaded
                    sys.stdout.write("OmniPlay: translation dictionary, %d entries\n" % len(loaded))
        except Exception as e:
            sys.stdout.write("OmniPlay: translation dictionary unreadable: %r\n" % (e,))
    return bool(_dictionary) or bool(_session.get("liveTranslation"))


def translate_text(s):
    """config.say_menu_text_filters: whole text first, then line by line; a miss goes to live translation, if on."""
    d = _dictionary or {}
    t = d.get(s)
    if t is not None:
        return t
    if "\n" in s:
        lines = s.split("\n")
        out = [d.get(line, line) for line in lines]
        if out != lines:
            return "\n".join(out)
    if not _session.get("liveTranslation"):
        return s
    t = _live.get(s)
    if t is not None:
        return t
    if s.strip() and s not in _asked and len(_asked) < ASK_LIMIT:
        _asked.add(s)
        _missed.append(s)
    return s


def live_exchange(deliver):
    """The host's half-second visit: its translations in, the lines missed since the last visit out."""
    if deliver:
        _live.update(deliver)
        try:
            import renpy

            renpy.exports.restart_interaction()  # the line on screen is drawn again, translated
        except Exception:
            pass
    missed = _missed[:]
    del _missed[:]
    return {"missed": missed}


def chain_text_filter(previous):
    """Ren'Py 7's single say_menu_text_filter: the dictionary first, then whatever the game had."""
    if previous is None:
        return translate_text
    return lambda s: previous(translate_text(s))


CJK_FONT_NAME = "omniplay_cjk.ttf"
# Chinese, Japanese and Korean ranges: CJK punctuation and kana through the unified ideographs, Hangul syllables,
# compatibility ideographs and full-width forms.
CJK_RANGES = ((0x2E80, 0x9FFF), (0xAC00, 0xD7AF), (0xF900, 0xFAFF), (0xFF00, 0xFFEF))


def cjk_font():
    """The CJK font's name on the search path when the active dictionary's translations are CJK, else None."""
    hostdir = _session.get("hostdir")
    if not _dictionary or not hostdir or not os.path.exists(os.path.join(hostdir, CJK_FONT_NAME)):
        return None
    for count, text in enumerate(_dictionary.values()):
        if count >= 200:
            break
        for ch in text:
            code = ord(ch)
            if any(lo <= code <= hi for lo, hi in CJK_RANGES):
                return CJK_FONT_NAME
    return None


def apply_cjk_font(styles, font_group, cjk):
    """Every style's font becomes a FontGroup: CJK ranges from `cjk`, everything else from the font it had."""
    groups = {}
    for style in list(styles.values()):
        try:
            original = style.font
            key = id(original)
            if key not in groups:
                group = font_group()
                for lo, hi in CJK_RANGES:
                    group.add(cjk, lo, hi)
                group.add(original, None, None)
                groups[key] = group
            style.font = groups[key]
        except Exception:
            pass


def language():
    return _session.get("language") or None


def has_media_remap():
    return bool(_session.get("remap"))


def chain_open(previous):
    global _previous_open
    _previous_open = previous if previous is not open_media else _previous_open


def open_media(name):
    """
    config.file_open_callback: media converted before launch because this engine cannot decode it (H.264 video, AAC
    audio...) is opened under the name the game uses. The converted Theora or Vorbis file sits in the Generated layer.
    """
    target = _session.get("remap", {}).get(name.replace("\\", "/").lower())
    if target:
        # The engine's own file type (an SDL RWops): its audio and movie decoders read a plain Python file through a
        # wrapper that sees it closed before the first read.
        import renpy.loader

        return renpy.loader.open_file(target, "rb")
    if _previous_open is not None:
        return _previous_open(name)
    return None


def hint_converted_images(pgrender):
    """
    Ren'Py hands SDL_image the file name as a format hint, and SDL_image tries the formats that have no signature
    (TGA) by that hint alone. A converted image is PNG under its old name, so the hint has to follow the conversion.
    """
    load_image = pgrender.load_image

    def load_converted(f, filename, size=None):
        target = _session.get("remap", {}).get(filename.replace("\\", "/").lower()) if hasattr(filename, "lower") else None
        if target:
            filename = filename.rpartition(".")[0] + "." + target.rpartition(".")[2]
        return load_image(f, filename, size=size)

    pgrender.load_image = load_converted
    pgrender.load_image_unscaled = load_converted


_autoclass = None


def autoclass(name, *args, **kwargs):
    if name == "IAPHelper":
        return NoAppStore
    return _autoclass(name, *args, **kwargs)


class NoAppStore(object):
    """
    Stands in for the prototype app's StoreKit helper. OmniPlay sells nothing, so the store is never available:
    Ren'Py's iap module then reports no store, and a game's purchase screens stay closed.
    """

    productIdentifiers = None
    dialogTitle = None
    finished = 1

    @classmethod
    def alloc(cls):
        return cls()

    def init(self):
        return self

    def canMakePayments(self):
        return False

    def validateProductIdentifiers(self):
        pass

    def beginPurchase_(self, identifier):
        pass

    def restorePurchases(self):
        pass

    def hasPurchased_(self, identifier):
        return False

    def hasPurchasedConsumable_(self, identifier):
        return False

    def isDeferred_(self, identifier):
        return False

    def formatPrice_(self, identifier):
        return None

    def requestReview(self):
        pass


def install_texture_cleanup():
    """The 7.8.7 iOS build omits GLTexture.__del__ on Python 2. Eviction then drops the Python object but
    leaves its GPU texture allocated. Restore the finalizer on Ren'Py's Python subclass, once per engine."""
    if not PY2:
        return
    from renpy.gl2.gl2texture import Texture, TextureLoader

    if hasattr(Texture, "__del__"):
        return

    def release(texture):
        if not texture.loaded:
            return
        # A texture can outlive a renderer. Use its own loader, never the current game's GL context.
        loader = next((obj for obj in gc.get_referents(texture) if isinstance(obj, TextureLoader)), None)
        if loader is None:
            return
        # The pinned Cython loader exposes its private fields through the generated pickle state.
        # Match gl2texture.pyx: queue deletion for cleanup() on the rendering thread and debit the cache.
        state = loader.__reduce__()[2]
        if len(state) != 9 or not isinstance(state[0], set) or not isinstance(state[2], list):
            return
        allocated, pending, total = state[0], state[2], state[-1]
        if texture.number not in allocated:
            return
        pending.append(texture.number)
        size = int(texture.width * texture.height * 4 * (1.34 if texture.has_mipmaps() else 1))
        loader.__setstate__(state[:-1] + (total - size,))

    Texture.__del__ = release


def patch_renpy_eval():
    """
    Safeguards Ren'Py expression evaluation and AST 'with' statements against non-string arguments.
    In compiled scripts or cross-version AST unpickling, ast.With(loc, expr) can carry None or
    pre-evaluated Transition objects. Tom Rothamel's ast.With.__init__ explicitly specifies:
    '@param expr: An expression giving a transition or None', but ast.With.execute unconditionally
    calls renpy.python.py_eval(self.expr). Calling eval() on None or an object in Python raises
    TypeError: eval() arg 1 must be a string, bytes or code object.
    """
    try:
        import renpy.python
        import renpy.ast
        import types

        if getattr(renpy.python, "_omniplay_patched", False):
            return
        renpy.python._omniplay_patched = True

        orig_py_eval = renpy.python.py_eval

        def safe_py_eval(code, globals=None, locals=None):
            if code is None:
                return None
            if isinstance(code, STRING_TYPES):
                return orig_py_eval(code, globals, locals)
            if isinstance(code, (bytes, types.CodeType)) or (isinstance(code, tuple) and len(code) == 2):
                return orig_py_eval(code, globals, locals)
            return code

        renpy.python.py_eval = safe_py_eval

        orig_with_execute = renpy.ast.With.execute

        def safe_with_execute(self):
            renpy.ast.next_node(self.next)
            renpy.ast.statement_name("with")

            if self.expr is None:
                trans = None
            elif isinstance(self.expr, STRING_TYPES):
                trans = renpy.python.py_eval(self.expr)
            else:
                trans = self.expr

            if self.paired is not None:
                if isinstance(self.paired, STRING_TYPES):
                    paired = renpy.python.py_eval(self.paired)
                else:
                    paired = self.paired
            else:
                paired = None

            renpy.exports.with_statement(trans, paired=paired)

        renpy.ast.With.execute = safe_with_execute

        orig_with_predict = renpy.ast.With.predict

        def safe_with_predict(self):
            try:
                if self.expr is None:
                    trans = None
                elif isinstance(self.expr, STRING_TYPES):
                    trans = renpy.python.py_eval(self.expr)
                else:
                    trans = self.expr

                if trans and callable(trans):
                    renpy.display.predict.displayable(trans(old_widget=None, new_widget=None))
            except Exception:
                pass
            return [self.next]

        renpy.ast.With.predict = safe_with_predict
    except Exception as e:
        import sys

        sys.stderr.write("OmniPlay: patch_renpy_eval: %s\n" % e)


def tolerate_attribute_conflicts(layeredimage):
    """
    A show statement naming two attributes of one layered-image group ("show am closed closedhappy") stops the game
    with "attributes ... conflict" in every Ren'Py; the player's only way on is Ignore, which drops the whole line.
    The later attribute wins instead, as it would over two show statements, and the conflict goes to the log.
    """
    cls = getattr(layeredimage, "LayeredImage", None)
    original = getattr(cls, "_choose_attributes", None)
    if original is None or getattr(original, "_omniplay", False):
        return

    def choose(self, tag, required, optional):
        try:
            kept = []
            for attribute in required:
                banned = self.get_banned([attribute])
                kept = [a for a in kept if a not in banned]
                kept.append(attribute)
        except Exception:
            kept = list(required)
        if len(kept) != len(required):
            sys.stderr.write("OmniPlay: attributes for %s conflict (%s); showing %s\n" % (tag, " ".join(required), " ".join(kept)))
        return original(self, tag, kept, optional)

    choose._omniplay = True
    cls._choose_attributes = choose


def token_free_init():
    """
    Replaces renpy.savetoken.init. With no token directory Ren'Py accepts any save, and should_upgrade makes it
    accept unsigned persistent data: the state Ren'Py itself runs in for games that predate save tokens.
    """
    import renpy.savetoken as savetoken

    savetoken.token_dir = None
    savetoken.signing_keys = []
    savetoken.verifying_keys = []
    savetoken.should_upgrade = True


def periodic():
    """Called about twenty times a second from the game's interaction loop."""
    global _running
    import renpy

    lib = library()
    command = lib.op_renpy_command()

    if command == COMMAND_PAUSE:
        pause(lib)
        command = lib.op_renpy_command()

    if command == COMMAND_STOP:
        leave()

    if not _running:
        _running = True
        lib.op_renpy_set_status(STATUS_RUNNING)

    # A picture an autosave thread waits for; Ren'Py takes it when it next draws or rests, which can be too late.
    renpy.game.interface.check_background_screenshot()
    checkpoint()
    drain_state(lib)


_leaving = False
QUIT_LABEL_SECONDS = 2.0


def leave():
    """
    The host's stop, as Ren'Py's own Quit would do it: the progress is saved, the game's _quit_slot and its `quit` label
    get their turn, and nothing that goes wrong there keeps the player in.
    """
    global _leaving
    import renpy

    started = time.time()

    def hurry(frame, event, arg):
        # The host waits 8 seconds. shortcut: a label that waits inside one call (time.sleep) is not interrupted; the
        # host then gives up on the engine as on any hung game, with the progress already saved.
        if time.time() > started + QUIT_LABEL_SECONDS:
            raise GiveWay()
        return hurry

    try:
        # The quit label may show something, which brings this call back: the player has already left.
        if not _leaving:
            _leaving = True
            checkpoint("now")
            started = time.time()
            sys.settrace(hurry)
            renpy.exports.quit(save=not (renpy.store.main_menu or renpy.store._in_replay))
    except (renpy.game.QuitException, GiveWay):
        pass
    except Exception:
        import traceback

        traceback.print_exc()
    finally:
        sys.settrace(None)
    raise renpy.game.QuitException()


def drain_state(lib):
    """Answers the Game Tools' pending state request, if there is one (op_renpy_state_*, omniplay_state)."""
    take = getattr(lib, "op_renpy_state_take", None)
    raw = take() if take is not None else None
    if raw:
        import omniplay_state

        lib.op_renpy_state_reply(omniplay_state.handle(raw).encode("utf-8"))
        slot = omniplay_state.take_pending_load()
        if slot is not None:
            import renpy

            # Unwinds the interaction (and the pause loop, which pauses again on the next tick) into the loaded game.
            renpy.exports.load(slot)
    state = sys.modules.get("omniplay_state")
    if state is not None and state._frozen:
        state.reapply_frozen()


def pause(lib):
    """Holds the game until the host resumes or stops it, keeping the host's UI alive meanwhile."""
    import renpy

    snapshot = _session.get("snapshot")
    if snapshot:
        try:
            # Uncompressed: the host reads it once and deletes it, and compressing a full-size frame held the pause up
            # for most of a second on a phone.
            data = io.BytesIO()
            renpy.display.module.save_png(renpy.display.draw.screenshot(renpy.game.interface.surftree), data, 0)
            with open(snapshot, "wb") as f:
                f.write(data.getvalue())
        except Exception:
            pass

    renpy.audio.audio.pause_all()
    lib.op_renpy_set_status(STATUS_PAUSED)

    # The app can be ended while it is paused. Saved from a thread, which has Python to itself while the host's run loop
    # waits: the menu is already up and its animation never stops for this.
    checkpoint("pause")

    try:
        while lib.op_renpy_command() == COMMAND_PAUSE:
            lib.op_renpy_idle(0.05)
            # The Game Tools open from the pause menu, so their requests are answered while paused too.
            drain_state(lib)
    finally:
        renpy.audio.audio.unpause_all()
        lib.op_renpy_set_status(STATUS_RUNNING)


# ---- Progress ----
#
# Ren'Py autosaves at choices and every 200 interactions, and when the player quits from the game's menu. Here the
# player leaves through the host's menu and iOS ends the app without notice, so the host keeps a checkpoint of its own:
# an ordinary autosave, in the game's own Load screen, refreshed a few seconds behind the player and whenever the game is
# paused, sent to the background or left. Where the game has autosaves off (config.has_autosave, _autosave) it goes to
# "_reload-1" instead, the slot Ren'Py itself uses on phones, which no Load screen lists and the host's Saves page does.

HIDDEN_SLOT = "_reload-1"
CHECKPOINT_SECONDS = 5.0
# The game's own autosaves closer together than this share one slot: skipping from choice to choice would otherwise
# replace all ten within a minute and leave nothing older to go back to.
AUTOSAVE_SPREAD = 120.0
REWIND_SECONDS = 20.0
PICTURE_SECONDS = 30.0  # reading the picture back costs the game a frame, so not at every checkpoint

_log = None  # the rollback log (one per playthrough, and per load) everything below is about
_saved = None  # the statement the newest autosave holds
_marks = {}  # "host" -> (time of its newest file, play time in it); "game" -> (the same, when its slot was opened)
_last = 0.0  # when the last checkpoint was tried, and how long it took
_cost = 0.0
_aborted = 0
_thumbnail = None
_pictured = 0.0
_complaints = set()
_seen = None  # the statement the last tick saw
_log_lock = threading.RLock()
_breathing = None  # the thread that saves behind the game, when it last let the game have Python, and whether to stop
_breath = 0.0
_give_way = False


def install_saves():
    """Called at init 999 of every game (omniplay_host.rpy)."""
    global _log, _saved, _last, _cost, _aborted, _thumbnail, _leaving
    import renpy

    _log = _saved = _thumbnail = None
    _last = _cost = 0.0
    _aborted = 0
    _leaving = False
    _marks.clear()
    _complaints.clear()

    renpy.loadsave.safe_rename = renpy.savelocation.safe_rename = safe_rename
    renpy.savelocation.FileLocation.rename = rename_slot
    renpy.loadsave.autosave_thread_function = game_autosave
    renpy.display.core.Interface.mobile_save = mobile_save
    renpy.display.core.Interface.mobile_unlink = mobile_unlink
    renpy.loadsave.dump = gentle_dump
    patch(renpy.loadsave, "init", recovered_first)
    patch(renpy.persistent, "dumps", gentle_dumps)
    for name in ("begin", "rollback", "rollback_core"):
        patch(renpy.rollback.RollbackLog, name, one_at_a_time)
    patch(renpy.rollback.RollbackLog, "freeze", gentle_freeze)
    for name in ("quit", "full_restart"):
        patch(renpy.exports, name, saved_first)


def patch(owner, name, wrapper):
    """Once: Ren'Py's reload puts module functions back as they were, but not methods."""
    original = getattr(owner, name, None)
    if original is not None and not getattr(original, "_omniplay", False):
        wrapped = wrapper(original)
        wrapped._omniplay = True
        setattr(owner, name, wrapped)


def one_at_a_time(method):
    """
    A save prepares the rollback log in its thread, and the game must not move to another statement meanwhile: the save
    gives way and is tried again.
    """

    def call(*args, **kwargs):
        stop_saving(True)
        with _log_lock:
            stop_saving(False)
            return method(*args, **kwargs)

    return call


def stop_saving(stop):
    global _give_way
    _give_way = stop


# Saving a large state takes a second or more, and holds Python for all of it: in a thread or not, the picture would
# stand still. So a save in a thread stops for a moment after every millisecond of work, and that is as long as the game
# ever waits for it.


class GiveWay(BaseException):
    """Not an Exception: the code it passes through ignores those."""


def breathe(_=None):
    import renpy

    if not _breath <= time.time() < _breath + 0.001:
        if _give_way or renpy.revertable.mutate_flag:
            raise GiveWay()
        rest()


def rest(_=None):
    global _breath

    if not _breath <= time.time() < _breath + 0.001:
        time.sleep(0.001)
        _breath = time.time()


def gentle_freeze(freeze):
    """Walks every object the game holds; Ren'Py calls `wait` at each."""

    def call(self, wait=None):
        import renpy

        if _breathing != threading.current_thread():
            return one_at_a_time(freeze)(self, wait)
        with _log_lock:
            unpurged = [rollback for rollback in self.log if not rollback.purged]
            try:
                return freeze(self, breathe)
            except GiveWay:
                for rollback in unpurged:
                    rollback.purged = False
                raise renpy.loadsave.SaveAbort()

    return call


def gentle_dump(o, f, *args, **kwargs):
    """Replaces renpy.loadsave.dump. The pickler asks for a persistent id at every object; none has one."""
    import renpy

    if _breathing != threading.current_thread() or (PY2 and not renpy.config.use_cpickle):
        return renpy.compat.pickle.dump(o, f, *args, **kwargs)
    try:
        dump_resting(o, f, breathe)
    except GiveWay:
        raise renpy.loadsave.SaveAbort()


def dump_resting(o, f, at_each):
    import renpy

    if PY2:
        import cPickle

        pickler = cPickle.Pickler(f, renpy.compat.pickle.PROTOCOL)
        pickler.persistent_id = at_each
    else:
        import pickle

        class Pickler(pickle.Pickler):
            def persistent_id(self, o):
                return at_each()

        pickler = Pickler(f, renpy.compat.pickle.PROTOCOL)
    pickler.dump(o)


def gentle_dumps(dumps):
    """For the persistent data, which holds an entry for every line ever read."""

    def call(o, *args, **kwargs):
        if _breathing == threading.current_thread():
            try:
                f = io.BytesIO()
                dump_resting(o, f, rest)
                return f.getvalue()
            except RuntimeError:
                pass  # the game changed it meanwhile
        return dumps(o, *args, **kwargs)

    return call


def saved_first(function):
    """Quitting or going back to the main menu, from the game's own menus or its script."""

    def call(*args, **kwargs):
        checkpoint("now")
        return function(*args, **kwargs)

    return call


def safe_rename(old, new):
    """
    Replaces renpy.loadsave.safe_rename, which deletes `new` before it renames and, if that fails, `old` too: an app
    killed in between lost the save. A rename replaces `new` in one step, and the data is on disk before its name is.
    """
    with open(old, "rb") as f:
        os.fsync(f.fileno())
    os.rename(old, new)


def rename_slot(self, old, new):
    """Replaces savelocation.FileLocation.rename, which goes through a third name that a killed app leaves behind."""
    import renpy

    with renpy.savelocation.disk_lock:
        if os.path.exists(self.filename(old)):
            os.rename(self.filename(old), self.filename(new))
            self.scan()


def mobile_save(self):
    """Replaces Interface.mobile_save: Ren'Py's own goes to a slot that nothing loads after the app has been ended."""
    import renpy

    checkpoint("now")
    renpy.persistent.update(True)
    renpy.persistent.save_on_quit_MP()


def mobile_unlink(self):
    """Replaces Interface.mobile_unlink: a checkpoint stays until a newer one replaces it."""


def checkpoint_slot():
    """"auto", the hidden slot where the game has autosaves off, or None where there is no progress to save."""
    import renpy

    store, log = renpy.store, renpy.game.log
    if not renpy.config.save or log is None or log.current is None or store.main_menu or store._in_replay:
        return None
    if renpy.config.has_autosave and store._autosave:
        return "auto"
    if "_call_splashscreen_1" in renpy.game.contexts[0].get_return_stack():
        return None
    return HIDDEN_SLOT


def in_menu():
    import renpy

    return bool(getattr(renpy.game.context().info, "_menu", False))


def checkpoint(when="tick"):
    """
    Saves the player's progress if it moved since the last autosave. "tick" (from the interaction loop) does so every
    few seconds in a thread, "pause" at once in a thread, "now" before returning. Never raises.
    """
    global _last, _log, _saved, _seen, _thumbnail
    import renpy

    try:
        log = renpy.game.log
        if log is not _log:
            # A new game or a load, seen at its first tick: there is nothing to save until the player moves on, and what
            # the slots hold is other progress.
            _log, _saved = log, log.current
            _thumbnail = None
            _marks.clear()
        advanced, _seen = log.current is not _seen, log.current
        now = time.time()
        # On the main thread the game stands still for a save, so only where a thread cannot do it: when skipping, or
        # when the game changes its state all the time and the state is small. It is done as the player moves on.
        skipping = bool(renpy.config.skipping)
        main = when == "now" or (when == "tick" and (skipping or (_aborted > 2 and _cost < 0.25)))
        # Saving takes a tenth of the time at most (half of it resting), however large the state is, or a hundredth on
        # the main thread. A save that gave way to the game is tried again at once, twice.
        if main:
            wait = max(3 * CHECKPOINT_SECONDS, 100 * _cost)
        else:
            wait = 0 if 0 < _aborted <= 2 else max(CHECKPOINT_SECONDS, 10 * _cost)
        if when == "tick" and (_last <= now < _last + wait or in_menu() or (main and not advanced)):
            return
        running = renpy.loadsave.autosave_not_running
        if not running.is_set():
            if when == "tick":
                return
            stop_saving(True)
            # It may be waiting for this thread to take its picture.
            while not running.wait(0.02) and time.time() < now + 3:
                renpy.game.interface.check_background_screenshot()
            stop_saving(False)
            if not running.is_set():
                return
        _last = now

        slot = checkpoint_slot()
        if slot is not None:
            slot = due(slot, when)
        if slot is None and when != "tick":
            return
        if main and slot is not None:
            save_checkpoint(slot, False)
            return
        if when == "pause":
            take_thumbnail(False)
        running.clear()
        thread = threading.Thread(target=checkpoint_thread, args=(slot, when == "tick"))
        thread.daemon = True
        renpy.loadsave.autosave_thread = thread
        thread.start()
    except Exception:
        complain()


def due(slot, when):
    """`slot` if the progress there is now still has to be saved, else None."""
    import renpy

    log = renpy.game.log
    if log.current is _saved:
        return None
    if log.forward and when == "tick":
        return None  # looking back; the newest checkpoint is further on
    if renpy.exports.get_game_runtime() < _marks.get("host", (None, 0))[1] - REWIND_SECONDS:
        # Rolled back a good way and on from there, or left there: the place it came from keeps its slot.
        _marks.pop("host")
    return slot


def checkpoint_thread(slot, picture):
    global _breathing
    import renpy

    try:
        _breathing = threading.current_thread()
        if slot is not None:
            save_checkpoint(slot, True, picture)
        else:
            renpy.persistent.update()
    except Exception:
        complain()
    finally:
        _breathing = None
        renpy.loadsave.autosave_not_running.set()


def save_checkpoint(slot, background, picture=True):
    global _cost
    import renpy

    interface = renpy.game.interface
    before = interface.screenshot
    if picture:
        take_thumbnail(background)
    started = time.time()
    try:
        write_autosave("host", slot, background)
        _cost = time.time() - started
    finally:
        _cost = max(_cost, time.time() - started)
        # Left there, the picture would end up in a save the game makes from its script.
        if interface.screenshot is _thumbnail and not in_menu():
            interface.screenshot = before if before is not _thumbnail else None
    if background:
        renpy.persistent.update()


def take_thumbnail(background):
    """
    The picture the next save takes: the game as it stands, or in the game's own menu the one from the way in (from the
    last checkpoint if there is none).
    """
    global _thumbnail, _pictured
    import renpy

    interface = renpy.game.interface
    if in_menu():
        interface.screenshot = interface.screenshot or _thumbnail
    elif background and _thumbnail and _pictured <= time.time() < _pictured + PICTURE_SECONDS:
        interface.screenshot = _thumbnail
    else:
        renpy.exports.take_screenshot(background=background)
        _thumbnail = interface.screenshot
        _pictured = time.time()


def game_autosave(take_screenshot):
    """
    Replaces loadsave.autosave_thread_function, the body of every autosave the game or Ren'Py starts. The same save, but
    spread over the slots by time, never leaving a gap when it fails, and saying why.
    """
    global _breathing
    import renpy

    try:
        _breathing = threading.current_thread()
        if take_screenshot:
            renpy.exports.take_screenshot(background=True)
        write_autosave("game", "auto", True)
        renpy.loadsave.autosave_counter = 0
        renpy.loadsave.did_autosave = True
    except Exception:
        complain()
    finally:
        _breathing = None
        renpy.loadsave.autosave_not_running.set()


def write_autosave(kind, slot, background):
    """
    Writes one autosave and only then makes room for it, so a failure costs nothing. Each kind refreshes the slot it
    opened (the game's for AUTOSAVE_SPREAD seconds, the host's for the whole playthrough) instead of pushing an older
    one out.
    """
    global _saved, _aborted
    import renpy

    config, loadsave = renpy.config, renpy.loadsave
    current, runtime = renpy.game.log.current, renpy.exports.get_game_runtime()
    extra_info = config.auto_save_extra_info() if config.auto_save_extra_info else ""
    try:
        loadsave.save("_auto" if slot == "auto" else slot, extra_info=extra_info, mutate_flag=background)
    except loadsave.SaveAbort:
        _aborted += 1
        raise
    except Exception:
        _saved = current  # it would fail the same way until the player moves on
        raise
    if slot == "auto":
        written, since = _marks.get(kind, (None, 0))
        if kind == "host":
            since = runtime
        elif not since <= time.time() < since + AUTOSAVE_SPREAD:
            written, since = None, time.time()
        _marks[kind] = (place_autosave(written), since)
    _saved = current
    _aborted = 0


def autosave_prefix():
    import renpy

    callback = renpy.config.autosave_prefix_callback
    return callback() if callback else "auto-"


def place_autosave(written, source="_auto"):
    """Moves `source` into the first autosave slot, over the one written at `written`, else an empty or the last one."""
    import renpy

    loadsave, prefix = renpy.loadsave, autosave_prefix()
    count = 1
    while count < renpy.config.autosave_slots:
        time_there = loadsave.location.mtime(prefix + str(count))
        if time_there is None or time_there == written:
            break
        count += 1
    loadsave.cycle_saves(prefix, count)
    loadsave.rename_save(source, prefix + "1")
    return loadsave.location.mtime(prefix + "1")


def recovered_first(init):
    """Ren'Py opens the saves here, before any of the game's labels or menus can look for the newest."""

    def call():
        init()
        recover_autosave()

    return call


def recover_autosave():
    """
    A save that was finished but not put in place when the app was ended: an autosave, or the one Ren'Py made on the way
    to the background before OmniPlay kept checkpoints. If it is the newest, it becomes the first autosave.
    """
    import renpy

    try:
        if not renpy.config.has_autosave:
            return
        mtime, prefix = renpy.loadsave.location.mtime, autosave_prefix()
        for source in ("_auto", HIDDEN_SLOT):
            slots = range(1, renpy.config.autosave_slots + 1)
            if (mtime(source) or 0) > max([mtime(prefix + str(i)) or 0 for i in slots] or [0]):
                place_autosave(None, source)
    except Exception:
        complain()


def complain():
    """Ren'Py swallows what goes wrong in an autosave; the log says it, once per reason."""
    import renpy
    import traceback

    kind, error = sys.exc_info()[:2]
    if kind is not renpy.loadsave.SaveAbort and repr(error) not in _complaints:
        _complaints.add(repr(error))
        sys.stdout.write("OmniPlay: an autosave failed\n" + traceback.format_exc())


def exited(code):
    sys.stdout.write("OmniPlay: Ren'Py exited with status %r\n" % (code,))
