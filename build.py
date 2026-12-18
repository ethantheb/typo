#!/usr/bin/env python3
"""Build script for typo.

    python build.py            debug build
    python build.py --release  optimized build (no console window on Windows)
    python build.py --run      build, then launch the editor
    python build.py --test     run the unit tests, then the performance suite
    python build.py --perf     run only the performance suite
    python build.py --install  release build, installed to INSTALL_DIR (see below)

Steps 1 to 4 (the dependencies) run at the same time, each writing its output
to build/obj/logs/<name>.log; a failure shows the end of its log.
  1. Compile the tree-sitter runtime + grammars (C) with `zig cc` (the pinned
     Zig of step 2) into a static library, only when the sources' contents or
     the flags change. Always optimized, so parsing speed doesn't depend on the
     build mode.
  2. Build libghostty-vt (terminal emulation) from a pinned release with
     patches/ghostty.patch applied (reflow trims trailing spaces when
     scrollback isn't pulled, as ConPTY does), with a pinned Zig, both
     downloaded into build/ on first use. With GHOSTTY_PATCH = False, use the
     release as it is: on Windows x64, its prebuilt static library, downloaded.
     Redone only when the release, the patch or GHOSTTY_PATCH changes.
  3. Build SDL3 and SDL3_ttf (with FreeType, HarfBuzz and plutosvg) with CMake
     from pinned releases, downloaded into build/ on first use, SDL3 with
     patches/sdl.patch applied (a blit-model swap chain for Direct3D 11 on
     request) and SDL3_ttf with patches/sdl_ttf.patch (glyphs at quarter-pixel
     positions, and a glyph coverage table for gamma and contrast). Rebuilt
     only when SDL_VERSION, SDL_TTF_VERSION or a patch changes; these must
     match the bindings in vendor/sdl3. libgit2 is built the same way, with
     patches/libgit2.patch (index times compared as JGit does, and a status
     that refreshes the index in memory), when LIBGIT2_VERSION or its patch
     changes. CMake runs in Visual Studio's environment on Windows
     (vcvars64.bat, found with vswhere), with Ninja when there is one.
  4. On Windows, fetch Microsoft's ConPTY package (conpty.dll + OpenConsole.exe,
     the pseudo console host Windows Terminal ships). It is newer and faster
     than the one built into Windows. The executable embeds both files and
     writes them out the first time the terminal starts.
  5. odin build src. A freshly linked executable is sometimes briefly locked
     (e.g. by antivirus scanning) and the next link fails; that is retried.

All libraries are linked statically and the fonts are embedded, so the
executable is the only file typo needs. It still links the system C library
dynamically on Linux and macOS, and SDL loads X11/Wayland there at runtime.

--test runs `odin test` on each package, TEST_WORKERS at a time (the test
executables go to TEST_OUT, in the temp folder), then the performance suite: an
optimized build (build/typo-perf) run as `typo-perf --perf`, which opens a
window, drives the editor and terminal through scripted scenarios and fails if
any timing, CPU or GPU measurement is over its limit (see src/perf.odin).

--install puts a release build in its own folder, so the
installed copy can stay open while you keep developing in build/:
  Windows:      %LOCALAPPDATA%\\Programs\\typo   (add it to PATH to run `typo`)
  Linux, macOS: ~/.local/share/typo, linked as ~/.local/bin/typo
--install-dir DIR installs somewhere else. Installing again updates it, even
while the installed typo is running.

Requires: odin, git, and Visual Studio with its C++ tools and CMake component
on Windows (nothing else on PATH) / cmake and a C/C++ compiler elsewhere. Zig
is downloaded. Building SDL on Linux also needs the X11 and Wayland
development packages.
"""

import argparse
import functools
import hashlib
import io
import json
import os
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import traceback
import urllib.request
import zipfile
from concurrent.futures import ThreadPoolExecutor
from concurrent.futures import TimeoutError as FutureTimeout
from pathlib import Path

ROOT = Path(__file__).resolve().parent
OUT  = ROOT / "build"
OBJ  = OUT / "obj"
LOGS = OBJ / "logs"  # each dependency's build output

# Unit test executables, outside the repository: a synced folder (Google Drive)
# can hold a freshly linked file's name and fail the next link
TEST_OUT = Path(tempfile.gettempdir()) / "typo_tests" / hashlib.sha1(
    str(ROOT).encode()
).hexdigest()[:8]

# Unit test packages built and run at once
TEST_WORKERS = 6

IS_WINDOWS = platform.system() == "Windows"
EXE        = OUT / ("typo.exe" if IS_WINDOWS else "typo")
PERF_EXE   = OUT / ("typo-perf.exe" if IS_WINDOWS else "typo-perf")

# A language server for the tests and the perf suite (src/lsp/fake_server)
FAKE_LSP_EXE = OUT / ("fake_lsp.exe" if IS_WINDOWS else "fake_lsp")

# The slowest first, as they run several at a time
TEST_PACKAGES = [
    "src/term",
    "src",
    "src/git",
    "src/syntax",
    "src/buffer",
    "src/markdown",
    "src/toml",
    "src/gfx",
    "src/textedit",
    "src/mdview",
    "src/lsp",
    "src/fuzzy",
    "src/words",
    "src/diff",
    "src/langs",
    "src/plugins",
    "src/ipc",
    "src/cli",
    "src/herdr",
    "src/process",
    "src/trash",
    "src/savefile",
    "src/listing",
    "src/longpath",
    "src/localpath",
]

# Tree-sitter: the runtime and grammars, compiled into one static library
TS_LIB = OBJ / ("tree_sitter.lib" if IS_WINDOWS else "libtree_sitter.a")
TS_SOURCES = [
    "vendor/tree-sitter/lib/src/lib.c",
    "vendor/tree-sitter-odin/src/parser.c",
    "vendor/tree-sitter-odin/src/scanner.c",
    "vendor/tree-sitter-toml/src/parser.c",
    "vendor/tree-sitter-toml/src/scanner.c",
]
TS_INPUT_DIRS = [
    "vendor/tree-sitter",
    "vendor/tree-sitter-odin/src",
    "vendor/tree-sitter-toml/src",
]

# libghostty-vt, a pinned release. With GHOSTTY_PATCH it is built from source
# with a pinned Zig and GHOSTTY_PATCH_FILE applied; without, it is the release
# as it is: its prebuilt static library on Windows x64, else built from source.
# src/term/ghostty_vt.odin links GHOSTTY_LIB either way
GHOSTTY_PATCH      = True
GHOSTTY_VERSION    = "1.0.1"
GHOSTTY_REF        = f"refs/tags/vt-{GHOSTTY_VERSION}"
ZIG_VERSION        = "0.17.1"
GHOSTTY_REPO       = "https://github.com/ghostty-org/ghostty.git"
GHOSTTY_SRC        = OUT / "deps" / "ghostty"
GHOSTTY_OUT        = OBJ / "ghostty-vt"
GHOSTTY_PATCH_FILE = ROOT / "patches" / "ghostty.patch"
GHOSTTY_LIB        = GHOSTTY_OUT / "lib" / (
    "ghostty-vt-static.lib" if IS_WINDOWS else "libghostty-vt.a"
)

GHOSTTY_PREBUILT_NAME   = f"ghostty-vt-{GHOSTTY_VERSION}-x86_64-windows-gnu"
GHOSTTY_PREBUILT_URL    = (
    f"https://release.files.ghostty.org/libghostty-vt/{GHOSTTY_VERSION}/"
    f"{GHOSTTY_PREBUILT_NAME}.zip"
)
GHOSTTY_PREBUILT_SHA256 = "8e2eb9e1822e85d786b456c8beb86f49d09c318c91f0c2913f91e7ffa12cda29"

# SDL3 and SDL3_ttf, built with CMake
SDL_VERSION        = "3.4.2"
SDL_TTF_VERSION    = "3.2.2"
SDL_REPO           = "https://github.com/libsdl-org/SDL.git"
SDL_TTF_REPO       = "https://github.com/libsdl-org/SDL_ttf.git"
SDL_TTF_SUBMODULES = [
    "external/freetype",
    "external/harfbuzz",
    "external/plutosvg",
    "external/plutovg",
]
SDL_SRC       = OUT / "deps" / "SDL"
SDL_TTF_SRC   = OUT / "deps" / "SDL_ttf"
SDL_PATCH     = ROOT / "patches" / "sdl.patch"
SDL_TTF_PATCH = ROOT / "patches" / "sdl_ttf.patch"
SDL_OUT      = OBJ / "sdl"  # install prefix; vendor/sdl3 links the libraries in lib/

if IS_WINDOWS:
    SDL_LIBS = [SDL_OUT / "lib" / "SDL3-static.lib", SDL_OUT / "lib" / "SDL3_ttf-static.lib"]
else:
    SDL_LIBS = [SDL_OUT / "lib" / "libSDL3.a", SDL_OUT / "lib" / "libSDL3_ttf.a"]

# libgit2, built with CMake as a static library with nothing that reaches the
# network (the git CLI pushes, pulls and fetches): no HTTPS, no SSH, with the
# bundled zlib, regex and http parser. vendor/libgit2 links LIBGIT2_LIB.
# LIBGIT2_PATCH compares index entries' times with files' at the coarser of their
# resolutions (as JGit does) and adds a status option that refreshes the index in
# memory only: times a drive or a sync changed made it hash files at every status
LIBGIT2_VERSION = "1.9.7"
LIBGIT2_REPO    = "https://github.com/libgit2/libgit2.git"
LIBGIT2_SRC     = OUT / "deps" / "libgit2"
LIBGIT2_OUT     = OBJ / "libgit2"  # install prefix
LIBGIT2_LIB     = LIBGIT2_OUT / "lib" / ("git2.lib" if IS_WINDOWS else "libgit2.a")
LIBGIT2_PATCH   = ROOT / "patches" / "libgit2.patch"

# LuaJIT, for plugins (docs/plugins.md): a pinned commit of its v2.1 branch (rolling
# releases), built as a static library with its own scripts (msvcbuild.bat with MSVC
# on Windows, make elsewhere). vendor/luajit links LUAJIT_LIB
LUAJIT_COMMIT = "b82d612fe6d4d9901e63cb9fb9d7ddd201b03180"
LUAJIT_REPO   = "https://github.com/LuaJIT/LuaJIT.git"
LUAJIT_SRC    = OUT / "deps" / "luajit"
LUAJIT_OUT    = OBJ / "luajit"
LUAJIT_LIB    = LUAJIT_OUT / ("luajit.lib" if IS_WINDOWS else "libluajit.a")

# Microsoft's ConPTY package, embedded by src/term/pty_windows.odin
CONPTY_VERSION = "1.24.260710001"
CONPTY_SHA256  = "175640566a3b59c4b132070ee96c2c77e5ab7edd2e92732a5eb3610bbf63d90e"
CONPTY_OUT     = OBJ / "conpty"
CONPTY_FILES   = {  # file in the package -> name in CONPTY_OUT
    "runtimes/win-x64/native/conpty.dll": "conpty.dll",
    "build/native/runtimes/x64/OpenConsole.exe": "OpenConsole.exe",
}

# Linker errors for an executable that is briefly locked
LINK_LOCK_ERRORS = ("LNK1104", "LNK1201")


# --- Helpers ----------------------------------------------------------------------


# A dependency built on a worker thread sends its commands' output to its log
_thread = threading.local()

# Several threads write one log (tree-sitter's compiles), and a text file
# object isn't safe to write from two at once
_log_lock = threading.Lock()


def run(cmd, **kwargs):
    """Runs cmd from ROOT (unless cwd is given). On a dependency's thread its
    output goes to that dependency's log, unless the caller captures it."""
    line = "+ " + " ".join(str(c) for c in cmd)
    log = getattr(_thread, "log", None)
    kwargs.setdefault("cwd", ROOT)

    if log is None:
        print(line, flush=True)
        return subprocess.run(cmd, **kwargs)

    log_line(log, line)
    if "stdout" not in kwargs and not kwargs.get("capture_output"):
        kwargs["stdout"] = log
        kwargs["stderr"] = subprocess.STDOUT
    return subprocess.run(cmd, **kwargs)


def check(cmd, **kwargs):
    if run(cmd, **kwargs).returncode != 0:
        sys.exit(1)


def say(text):
    """Prints a progress line, or writes it to the dependency's log on its thread."""
    log = getattr(_thread, "log", None)
    if log is None:
        print(text, flush=True)
    else:
        log_line(log, text)


def log_line(log, text):
    """Writes a line to a log, flushed before a command's output goes after it."""
    with _log_lock:
        log.write(text + "\n")
        log.flush()


def files_hash(paths):
    """A short hash of the files' contents, with line endings normalized."""
    h = hashlib.sha256()
    for path in paths:
        h.update(path.read_bytes().replace(b"\r\n", b"\n"))
    return h.hexdigest()[:12]


def parallel(calls):
    """Runs each (fn, *args) on its own thread, in this thread's log, and returns
    their results; a failure in any is raised here once all have ended."""
    log = getattr(_thread, "log", None)

    def call(fn, *args):
        _thread.log = log
        return fn(*args)

    with ThreadPoolExecutor(len(calls)) as pool:
        futures = [pool.submit(call, *c) for c in calls]
    return [f.result() for f in futures]


def up_to_date(stamp, wanted, *outputs):
    """Whether the stamp file says `wanted` was built and every output exists."""
    if not stamp.exists() or not all(p.exists() for p in outputs):
        return False
    return stamp.read_text().strip() == wanted


def git_checkout(src, repo, ref, submodules=()):
    """Shallow-fetches `ref` (a commit or refs/tags/...) of `repo` into `src`.
    The sources are byte for byte as released, whatever the user's autocrlf
    (Git for Windows defaults to true), so patches made here apply anywhere: a
    clone that had another setting has every file checked out again."""
    if not (src / ".git").exists():
        src.mkdir(parents=True, exist_ok=True)
        check(["git", "-C", src, "init", "-q"])
        check(["git", "-C", src, "remote", "add", "origin", repo])

    setting = run(["git", "-C", src, "config", "--get", "core.autocrlf"], capture_output=True)
    renormalize = setting.stdout.strip() != b"false"
    if renormalize:
        check(["git", "-C", src, "config", "core.autocrlf", "false"])

    check(["git", "-C", src, "fetch", "-q", "--depth", "1", "origin", ref])
    if renormalize:
        # An empty index, so the checkout writes every file again
        check(["git", "-C", src, "rm", "-q", "-r", "--cached", "--ignore-unmatch", "."])
    check(["git", "-C", src, "checkout", "-q", "--force", "FETCH_HEAD"])

    if submodules:
        update = [
            "git", "-c", "core.autocrlf=false", "-C", src,
            "submodule", "update", "-q", "--init", "--depth", "1",
        ]
        check([*update, *submodules])


def patch_bytes(patch):
    """The patch with LF line endings, whatever Git's autocrlf checked it out as."""
    return patch.read_bytes().replace(b"\r\n", b"\n")


def patch_hash(patch):
    return hashlib.sha256(patch_bytes(patch)).hexdigest()[:12]


def apply_patch(src, patch):
    check(["git", "-C", src, "apply", "-"], input=patch_bytes(patch))


# --- Dependencies -----------------------------------------------------------------


def build_tree_sitter():
    """Compiles tree-sitter with `zig cc` (the Zig libghostty-vt is built with),
    each source at once, when the sources, the flags or the target change."""
    flags = ts_flags()
    key = repr((flags, TS_SOURCES, ts_sources_hash()))
    wanted = f"zig {ZIG_VERSION} {hashlib.sha256(key.encode()).hexdigest()[:12]}"
    stamp = OBJ / "tree_sitter.txt"
    if up_to_date(stamp, wanted, TS_LIB):
        return

    say("Building tree-sitter...")
    OBJ.mkdir(parents=True, exist_ok=True)
    zig = zig_exe()

    # Each source to an object file
    objs = [
        OBJ / (src.replace("/", "_").removesuffix(".c") + (".obj" if IS_WINDOWS else ".o"))
        for src in TS_SOURCES
    ]
    parallel([(compile_c, zig, flags, s, o) for s, o in zip(TS_SOURCES, objs)])

    # Then into the library
    TS_LIB.unlink(missing_ok=True)
    if IS_WINDOWS:
        check([zig, "lib", "-nologo", f"-out:{TS_LIB}", *objs])
    else:
        check([zig, "ar", "rcs", TS_LIB, *objs])
    stamp.write_text(wanted)


def ts_flags():
    """zig cc's flags for tree-sitter. An explicit target makes the code for the
    baseline CPU (zig cc alone targets this machine's): MSVC's ABI on Windows,
    as Odin links with it, glibc on Linux"""
    arch, os_name = zig_arch_os()
    abi = {"windows": "-msvc", "linux": "-gnu", "macos": ""}[os_name]
    flags = ["-target", f"{arch}-{os_name}{abi}", "-O2", "-g0", "-std=c11", "-w"]
    flags += ["-D_CRT_SECURE_NO_WARNINGS"] if IS_WINDOWS else ["-fPIC"]
    flags += ["-I", "vendor/tree-sitter/lib/include", "-I", "vendor/tree-sitter/lib/src"]
    return flags


def ts_sources_hash():
    """The tree-sitter sources' content hash. It is kept with the sources'
    (path, size, mtime) list and read again only when that changes, as hashing
    15 MB takes a while on a synced drive."""
    sources = sorted(
        path
        for d in TS_INPUT_DIRS
        for path in (ROOT / d).rglob("*")
        if path.suffix in (".c", ".h")
    )
    listing = []
    for path in sources:
        st = path.stat()
        listing.append((path.relative_to(ROOT).as_posix(), st.st_size, st.st_mtime_ns))
    listing_hash = hashlib.sha256(repr(listing).encode()).hexdigest()[:16]

    cache = OBJ / "tree_sitter_sources.txt"
    if cache.exists():
        cached = cache.read_text().split()
        if len(cached) == 2 and cached[0] == listing_hash:
            return cached[1]

    content = files_hash(sources)
    OBJ.mkdir(parents=True, exist_ok=True)
    cache.write_text(f"{listing_hash} {content}")
    return content


def compile_c(zig, flags, src, obj):
    check([zig, "cc", *flags, "-c", src, "-o", obj])


def zig_arch_os():
    """This machine's architecture and OS as Zig names them."""
    arch_names = {
        "amd64": "x86_64",
        "x86_64": "x86_64",
        "arm64": "aarch64",
        "aarch64": "aarch64",
    }
    os_names = {"Windows": "windows", "Darwin": "macos", "Linux": "linux"}
    return arch_names[platform.machine().lower()], os_names[platform.system()]


_zig_lock = threading.Lock()


def zig_exe():
    """A Zig matching ZIG_VERSION: from PATH if it matches, else downloaded into
    build/tools. Several dependencies may ask at once: one downloads."""
    with _zig_lock:
        return find_or_fetch_zig()


@functools.cache
def find_or_fetch_zig():
    on_path = shutil.which("zig")
    if on_path:
        result = subprocess.run([on_path, "version"], capture_output=True, text=True)
        if result.stdout.strip() == ZIG_VERSION:
            return on_path

    arch, os_name = zig_arch_os()
    name = f"zig-{arch}-{os_name}-{ZIG_VERSION}"
    exe = OUT / "tools" / name / ("zig.exe" if IS_WINDOWS else "zig")
    if exe.exists():
        return str(exe)

    # Download and check it
    say(f"Downloading Zig {ZIG_VERSION}...")
    with urllib.request.urlopen("https://ziglang.org/download/index.json") as r:
        entry = json.load(r)[ZIG_VERSION][f"{arch}-{os_name}"]
    with urllib.request.urlopen(entry["tarball"]) as r:
        data = r.read()
    if hashlib.sha256(data).hexdigest() != entry["shasum"]:
        sys.exit(f"Zig download checksum mismatch: {entry['tarball']}")

    (OUT / "tools").mkdir(parents=True, exist_ok=True)
    if entry["tarball"].endswith(".zip"):
        zipfile.ZipFile(io.BytesIO(data)).extractall(OUT / "tools")
    else:
        tarfile.open(fileobj=io.BytesIO(data)).extractall(OUT / "tools", filter="data")
    return str(exe)


def ghostty_prebuilt():
    """Whether libghostty-vt is the release's prebuilt library (unpatched, on
    the one platform it is published for)."""
    x64 = platform.machine().lower() in ("amd64", "x86_64")
    return not GHOSTTY_PATCH and IS_WINDOWS and x64


def ghostty_flags():
    """Odin flags for the libghostty-vt in use: whether it is patched (some
    terminal tests depend on it), and for the prebuilt library, which is built
    with MinGW, LLVM's linker (MSVC's link.exe rejects it)."""
    patched = "true" if GHOSTTY_PATCH else "false"
    flags = [f"-define:GHOSTTY_PATCHED={patched}"]
    if ghostty_prebuilt():
        flags.append("-linker:lld")
    return flags


def build_ghostty():
    """Builds or fetches libghostty-vt, unless what's there is already it."""
    if GHOSTTY_PATCH and not GHOSTTY_PATCH_FILE.exists():
        sys.exit(f"GHOSTTY_PATCH is on, but {GHOSTTY_PATCH_FILE} is missing")

    if ghostty_prebuilt():
        wanted = f"prebuilt {GHOSTTY_PREBUILT_SHA256}"
    else:
        patch = patch_hash(GHOSTTY_PATCH_FILE) if GHOSTTY_PATCH else "unpatched"
        wanted = f"{GHOSTTY_REF} {patch}"

    stamp = GHOSTTY_OUT / "commit.txt"
    if up_to_date(stamp, wanted, GHOSTTY_LIB):
        return

    shutil.rmtree(GHOSTTY_OUT, ignore_errors=True)
    if ghostty_prebuilt():
        fetch_ghostty_prebuilt()
    else:
        build_ghostty_source()
    stamp.write_text(wanted)


def build_ghostty_source():
    say("Building libghostty-vt...")
    git_checkout(GHOSTTY_SRC, GHOSTTY_REPO, GHOSTTY_REF)
    if GHOSTTY_PATCH:
        apply_patch(GHOSTTY_SRC, GHOSTTY_PATCH_FILE)

    # Zig builds from the ghostty checkout, not ROOT
    check([
        zig_exe(), "build", "-Demit-lib-vt", "-Doptimize=ReleaseFast",
        f"-Dlib-version-string={GHOSTTY_VERSION}", "--prefix", GHOSTTY_OUT,
    ], cwd=GHOSTTY_SRC)


def fetch_ghostty_prebuilt():
    """Downloads the release's Windows zip and keeps its static library."""
    # The release server refuses urllib's default user agent
    say(f"Downloading libghostty-vt {GHOSTTY_VERSION}...")
    request = urllib.request.Request(GHOSTTY_PREBUILT_URL, headers={"User-Agent": "typo-build"})
    with urllib.request.urlopen(request) as r:
        data = r.read()
    if hashlib.sha256(data).hexdigest() != GHOSTTY_PREBUILT_SHA256:
        sys.exit(f"libghostty-vt download checksum mismatch: {GHOSTTY_PREBUILT_URL}")

    # The zip holds one folder named after it, with lib/ and include/ inside
    GHOSTTY_LIB.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        member = f"{GHOSTTY_PREBUILT_NAME}/lib/{GHOSTTY_LIB.name}"
        GHOSTTY_LIB.write_bytes(z.read(member))


_msvc_lock = threading.Lock()


def msvc_env():
    """On Windows, the environment Visual Studio's vcvars64.bat sets up (cl, link,
    lib, and the CMake and Ninja Visual Studio bundles), found with vswhere, so
    none of them need to be on PATH. Elsewhere, this process's environment."""
    with _msvc_lock:
        return find_msvc_env()


@functools.cache
def find_msvc_env():
    if not IS_WINDOWS:
        return dict(os.environ)

    installer = Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)"))
    vswhere = installer / "Microsoft Visual Studio" / "Installer" / "vswhere.exe"
    if not vswhere.exists():
        sys.exit("Building the C dependencies needs Visual Studio (vswhere.exe wasn't found)")

    # The newest install that has the x64 C++ tools
    vc_tools = "Microsoft.VisualStudio.Component.VC.Tools.x86.x64"
    found = subprocess.run(
        [
            vswhere, "-latest", "-products", "*", "-requires", vc_tools,
            "-property", "installationPath",
        ],
        capture_output=True,
        text=True,
    )
    install = found.stdout.strip().splitlines()
    if found.returncode != 0 or not install:
        sys.exit("No Visual Studio with the C++ tools (Desktop development with C++) found")
    vcvars = Path(install[0]) / "VC" / "Auxiliary" / "Build" / "vcvars64.bat"
    if not vcvars.exists():
        sys.exit(f"Visual Studio's C++ tools are missing ({vcvars} wasn't found)")

    # cmd /u writes `set` as UTF-16, so paths outside the ANSI code page survive
    dump = subprocess.run(f'cmd /d /u /s /c ""{vcvars}" >nul && set"', capture_output=True)
    text = dump.stdout.decode("utf-16-le", errors="replace")
    lines = [line for line in text.splitlines() if "=" in line and not line.startswith("=")]
    env = dict(line.split("=", 1) for line in lines)
    if dump.returncode != 0 or not env.get("INCLUDE"):
        sys.exit(f"{vcvars} failed (exit code {dump.returncode}): no C++ environment")
    return env


def tool(name, env):
    """The program `name` on env's PATH (Windows looks a program up on this
    process's PATH, not the child's)."""
    path = env.get("PATH") or env.get("Path")
    found = shutil.which(name, path=path)
    if not found:
        sys.exit(f"{name} wasn't found (on PATH, or in Visual Studio on Windows)")
    return found


def cmake_build(src, build_dir, options, prefix=SDL_OUT, config="Release"):
    """Configures, builds and installs a CMake project into `prefix` as static
    libraries of build type `config` (Release, unless the project's Release
    flags don't suit), with the static C runtime on Windows like Odin uses.
    Ninja when there is one: Visual Studio's generator checks the system
    several times slower and builds a project's files one at a time."""
    env = msvc_env()
    cmake = tool("cmake", env)
    path = env.get("PATH") or env.get("Path")
    generator = ["-G", "Ninja"] if shutil.which("ninja", path=path) else []

    prefix = prefix.as_posix()
    check([
        cmake, "-S", src, "-B", build_dir, *generator,
        f"-DCMAKE_INSTALL_PREFIX={prefix}",
        f"-DCMAKE_PREFIX_PATH={prefix}",
        f"-DCMAKE_BUILD_TYPE={config}",
        f"-DCMAKE_CONFIGURATION_TYPES={config}",
        "-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded",
        "-DCMAKE_POSITION_INDEPENDENT_CODE=ON",
        *options,
    ], env=env)
    check([cmake, "--build", build_dir, "--config", config, "--parallel"], env=env)
    check([cmake, "--install", build_dir, "--config", config], env=env)


def build_sdl():
    stamp = SDL_OUT / "versions.txt"
    patches = f"{patch_hash(SDL_PATCH)} {patch_hash(SDL_TTF_PATCH)}"
    versions = f"{SDL_VERSION} {SDL_TTF_VERSION} {patches}"
    if up_to_date(stamp, versions, *SDL_LIBS):
        return

    say("Building SDL3 and SDL3_ttf...")
    shutil.rmtree(SDL_OUT, ignore_errors=True)

    # Sources, patched; both fetched at once
    ttf_ref = f"refs/tags/release-{SDL_TTF_VERSION}"
    parallel([
        (git_checkout, SDL_SRC, SDL_REPO, f"refs/tags/release-{SDL_VERSION}"),
        (git_checkout, SDL_TTF_SRC, SDL_TTF_REPO, ttf_ref, SDL_TTF_SUBMODULES),
    ])
    apply_patch(SDL_SRC, SDL_PATCH)
    apply_patch(SDL_TTF_SRC, SDL_TTF_PATCH)

    # SDL first: SDL_ttf finds it in SDL_OUT
    build_dir = OBJ / "sdl-build"
    shutil.rmtree(build_dir, ignore_errors=True)
    cmake_build(SDL_SRC, build_dir / "SDL", [
        "-DSDL_SHARED=OFF",
        "-DSDL_STATIC=ON",
        "-DSDL_TEST_LIBRARY=OFF",
        "-DSDL_EXAMPLES=OFF",
        "-DSDL_TESTS=OFF",
    ])
    cmake_build(SDL_TTF_SRC, build_dir / "SDL_ttf", [
        "-DBUILD_SHARED_LIBS=OFF",
        "-DSDLTTF_VENDORED=ON",
        "-DSDLTTF_HARFBUZZ=ON",
        "-DSDLTTF_PLUTOSVG=ON",
        "-DSDLTTF_SAMPLES=OFF",
        "-DSDLTTF_STRICT=ON",
    ])

    stamp.write_text(versions)


def build_libgit2():
    stamp = LIBGIT2_OUT / "version.txt"
    version = f"{LIBGIT2_VERSION} {patch_hash(LIBGIT2_PATCH)}"
    if up_to_date(stamp, version, LIBGIT2_LIB):
        return

    say("Building libgit2...")
    shutil.rmtree(LIBGIT2_OUT, ignore_errors=True)
    git_checkout(LIBGIT2_SRC, LIBGIT2_REPO, f"refs/tags/v{LIBGIT2_VERSION}")
    apply_patch(LIBGIT2_SRC, LIBGIT2_PATCH)

    # A build type of our own: libgit2's Release flags on MSVC include /GL,
    # whose objects make every link of typo redo link-time code generation
    optimized = "/DNDEBUG /O2 /Gy" if IS_WINDOWS else "-DNDEBUG -O2"
    build_dir = OBJ / "libgit2-build"
    shutil.rmtree(build_dir, ignore_errors=True)
    cmake_build(LIBGIT2_SRC, build_dir, [
        f"-DCMAKE_C_FLAGS_OPTIMIZED={optimized}",
        "-DBUILD_SHARED_LIBS=OFF",
        "-DBUILD_TESTS=OFF",
        "-DBUILD_CLI=OFF",
        "-DBUILD_EXAMPLES=OFF",
        "-DUSE_SSH=OFF",
        "-DUSE_HTTPS=OFF",
        "-DUSE_GSSAPI=OFF",
        "-DUSE_NTLMCLIENT=OFF",
        "-DUSE_SHA1=CollisionDetection",
        "-DUSE_SHA256=Builtin",
        "-DUSE_BUNDLED_ZLIB=ON",
        "-DUSE_HTTP_PARSER=builtin",
        "-DREGEX_BACKEND=builtin",
        "-DSTATIC_CRT=ON",
    ], prefix=LIBGIT2_OUT, config="Optimized")

    stamp.write_text(version)


def build_luajit():
    """Builds LuaJIT's static library with its own build scripts (msvcbuild.bat
    in Visual Studio's environment, make elsewhere) when its commit changes."""
    stamp = LUAJIT_OUT / "commit.txt"
    if up_to_date(stamp, LUAJIT_COMMIT, LUAJIT_LIB):
        return

    say("Building LuaJIT...")
    shutil.rmtree(LUAJIT_OUT, ignore_errors=True)
    git_checkout(LUAJIT_SRC, LUAJIT_REPO, LUAJIT_COMMIT)
    src = LUAJIT_SRC / "src"

    # It builds in its source tree, and msvcbuild.bat exits 0 when it fails: the
    # library must be new
    built = src / ("lua51.lib" if IS_WINDOWS else "libluajit.a")
    built.unlink(missing_ok=True)
    if IS_WINDOWS:
        # msvcbuild.bat runs the tools it builds from the current folder, which
        # NoDefaultCurrentDirectoryInExePath turns off
        env = {
            k: v for k, v in msvc_env().items()
            if k.lower() != "nodefaultcurrentdirectoryinexepath"
        }
        check(["cmd", "/c", "msvcbuild.bat", "static"], cwd=src, env=env)
    else:
        jobs = f"-j{os.cpu_count() or 1}"
        check(["make", "-C", src, "clean"])
        check(["make", "-C", src, jobs, "BUILDMODE=static", "libluajit.a"])
    if not built.exists():
        sys.exit("LuaJIT's build failed (see its log)")

    LUAJIT_OUT.mkdir(parents=True, exist_ok=True)
    shutil.copy2(built, LUAJIT_LIB)
    stamp.write_text(LUAJIT_COMMIT)


def fetch_conpty():
    stamp = CONPTY_OUT / "version.txt"
    if not IS_WINDOWS:
        return
    outputs = [CONPTY_OUT / name for name in CONPTY_FILES.values()]
    if up_to_date(stamp, CONPTY_VERSION, *outputs):
        return

    # Download and check the package
    say(f"Downloading ConPTY {CONPTY_VERSION}...")
    url = (
        "https://api.nuget.org/v3-flatcontainer/microsoft.windows.console.conpty/"
        f"{CONPTY_VERSION}/microsoft.windows.console.conpty.{CONPTY_VERSION}.nupkg"
    )
    with urllib.request.urlopen(url) as r:
        data = r.read()
    if hashlib.sha256(data).hexdigest() != CONPTY_SHA256:
        sys.exit(f"ConPTY download checksum mismatch: {url}")

    # Then take the two files out of it
    CONPTY_OUT.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        for src, name in CONPTY_FILES.items():
            (CONPTY_OUT / name).write_bytes(z.read(src))

    stamp.write_text(CONPTY_VERSION)


DEPENDENCIES = {
    "tree-sitter":   build_tree_sitter,
    "libghostty-vt": build_ghostty,
    "SDL":           build_sdl,
    "libgit2":       build_libgit2,
    "LuaJIT":        build_luajit,
    "ConPTY":        fetch_conpty,
}


def build_dependencies():
    """Brings every dependency up to date, all at once, each writing what its
    commands print to build/obj/logs/<name>.log. Exits if any failed, showing
    the end of its log."""
    LOGS.mkdir(parents=True, exist_ok=True)
    with ThreadPoolExecutor(len(DEPENDENCIES)) as pool:
        futures = {
            name: pool.submit(build_logged, name, step)
            for name, step in DEPENDENCIES.items()
        }
    failed = [name for name, f in futures.items() if not f.result()]
    if not failed:
        return

    for name in failed:
        log = LOGS / f"{name}.log"
        lines = log.read_text(errors="replace").splitlines()
        print(f"\n--- {name} failed; the end of {log}:")
        print("\n".join(lines[-40:]))
    sys.exit(1)


def build_logged(name, step):
    """Runs one dependency's step in its log; returns whether it succeeded. The
    log is replaced only when the step wrote something, so a dependency that
    was up to date keeps the log of its last build."""
    started = time.time()
    log_path = LOGS / f"{name}.log"
    new_path = LOGS / f"{name}.log.new"

    ok = True
    with open(new_path, "w", encoding="utf-8", errors="replace") as log:
        _thread.log = log
        try:
            step()
        except SystemExit as e:
            ok = e.code in (None, 0)
            if not ok:
                log_line(log, str(e.code))
        except Exception:
            ok = False
            log_line(log, traceback.format_exc().rstrip("\n"))
        finally:
            _thread.log = None

    if new_path.stat().st_size == 0:
        new_path.unlink()
        return ok

    new_path.replace(log_path)
    if ok:
        print(f"{name}: built in {time.time() - started:.0f}s", flush=True)
    return ok


# --- typo -------------------------------------------------------------------------


def build_odin(release, exe=EXE, console=False):
    """Builds typo, printing what Odin says; exits if the build fails."""
    cmd = odin_command(release, exe, console)
    print("+", " ".join(str(c) for c in cmd), flush=True)

    ok, output = odin_build(cmd)
    print(output, end="", flush=True)
    if not ok:
        sys.exit(1)


def odin_command(release, exe, console=False):
    flags = ["-o:speed"] if release else ["-debug"]
    if release and IS_WINDOWS and not console:
        flags.append("-subsystem:windows")
    if IS_WINDOWS:
        flags.append("-resource:assets/icon/typo.rc")  # the icon and the manifest

    return ["odin", "build", "src", f"-out:{exe}", *flags, *ghostty_flags()]


def odin_build(cmd, cancel=None):
    """Runs an Odin build; returns whether it succeeded and what it printed. A
    link that fails on a locked executable is retried. Setting `cancel` ends it."""
    output = ""
    for attempt in range(1, 5):
        ok, out = run_captured(cmd, cancel)
        output += out
        if ok:
            return True, output

        locked = any(e in out for e in LINK_LOCK_ERRORS)
        cancelled = cancel is not None and cancel.is_set()
        if attempt == 4 or not locked or cancelled:
            return False, output

        output += f"(executable locked, retrying in 1s: attempt {attempt})\n"
        time.sleep(1)
    return False, output


def run_captured(cmd, cancel=None):
    """Runs cmd from ROOT; returns whether it succeeded and what it printed. The
    output goes through a file, not a pipe: a grandchild holding a pipe open
    would keep the read waiting. Setting `cancel` kills it."""
    with tempfile.TemporaryFile() as out:
        proc = subprocess.Popen(cmd, cwd=ROOT, stdout=out, stderr=subprocess.STDOUT)
        while True:
            try:
                proc.wait(timeout=0.2)
                break
            except subprocess.TimeoutExpired:
                if cancel is not None and cancel.is_set():
                    proc.kill()
                    proc.wait()
                    break

        out.seek(0)
        return proc.returncode == 0, out.read().decode("utf-8", errors="replace")


# --- Installing -------------------------------------------------------------------


def copy_if_changed(src, dst):
    # Skipping an unchanged file also avoids failing while a running typo holds it open
    if dst.exists():
        a, b = src.stat(), dst.stat()
        if a.st_size == b.st_size and int(a.st_mtime) == int(b.st_mtime):
            return
    shutil.copy2(src, dst)


def default_install_dir():
    if IS_WINDOWS:
        local = Path(os.environ.get("LOCALAPPDATA", Path.home() / "AppData" / "Local"))
        return local / "Programs" / "typo"
    return Path.home() / ".local" / "share" / "typo"


def install_file(src, dst):
    """Copies src over dst. Windows won't overwrite a file that a running typo has
    loaded, but it will rename it, so a locked file is moved aside first."""
    try:
        copy_if_changed(src, dst)
    except PermissionError:
        aside = dst.with_name(dst.name + ".old")
        n = 1
        while aside.exists():
            try:
                aside.unlink()
            except OSError:
                aside = dst.with_name(f"{dst.name}.{n}.old")
                n += 1

        dst.rename(aside)
        shutil.copy2(src, dst)


def install(dest):
    dest = dest.resolve()

    # A release build of its own, so build/ stays free
    exe = OUT / "release" / EXE.name
    exe.parent.mkdir(exist_ok=True)
    build_odin(True, exe)

    dest.mkdir(parents=True, exist_ok=True)

    # Files moved aside by an earlier install; still locked if that typo is open
    for old in dest.rglob("*.old"):
        try:
            old.unlink()
        except OSError:
            pass

    install_file(exe, dest / EXE.name)
    print(f"Installed to {dest}")

    if IS_WINDOWS:
        tell_how_to_add_to_path(dest)
    else:
        link = Path.home() / ".local" / "bin" / "typo"
        link.parent.mkdir(parents=True, exist_ok=True)
        if link.is_symlink() or link.exists():
            link.unlink()
        link.symlink_to(dest / EXE.name)
        print(f"Linked {link}")


def tell_how_to_add_to_path(dest):
    """On Windows, prints how to add `dest` to the user's PATH, unless it is there."""
    import winreg

    with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment") as key:
        try:
            user_path = winreg.QueryValueEx(key, "Path")[0]
        except FileNotFoundError:
            user_path = ""

    entries = [Path(os.path.expandvars(e)).resolve() for e in user_path.split(";") if e]
    if dest.resolve() in entries:
        return

    print(
        "To run it as `typo` from any terminal, add the folder to your PATH "
        "(then open a new terminal):"
    )
    print(
        '  [Environment]::SetEnvironmentVariable("Path", '
        '[Environment]::GetEnvironmentVariable("Path", "User") + '
        f'";{dest}", "User")'
    )


# --- Tests ------------------------------------------------------------------------


def build_fake_lsp():
    """Builds the tests' language server; returns whether it built."""
    cmd = ["odin", "build", "src/lsp/fake_server", f"-out:{FAKE_LSP_EXE}", "-o:speed"]
    return run(cmd).returncode == 0


def run_tests(unit):
    """Builds the perf binary while the fake server builds and (with `unit`) the
    unit tests run, then runs the performance suite. Returns True if all passed.
    The perf build is one module, mostly one thread, so the tests fit beside it."""
    cancel = threading.Event()
    perf_cmd = odin_command(True, PERF_EXE, console=True)
    pool = ThreadPoolExecutor(1)
    perf_build = pool.submit(odin_build, perf_cmd, cancel)

    try:
        ok = build_fake_lsp()
        if not ok:
            # The perf suite needs the fake server too
            cancel.set()
            print("The fake language server didn't build.")
            return False

        if unit:
            ok = run_unit_tests()
        built, output = result_of(perf_build)
    except KeyboardInterrupt:
        cancel.set()
        pool.shutdown(wait=False, cancel_futures=True)
        raise
    pool.shutdown()

    # The perf build's output, after the tests'
    print("+", " ".join(str(c) for c in perf_cmd), flush=True)
    print(output, end="", flush=True)
    if not built:
        print("The perf binary didn't build.")
        return False
    return run_perf() and ok


def result_of(future):
    """future.result(), waiting in steps so Ctrl+C gets through on Windows."""
    while True:
        try:
            return future.result(timeout=0.25)
        except FutureTimeout:
            pass


def check_style():
    """Returns True if every source file keeps CLAUDE.md's mechanical style rules
    (the same checker Claude Code's hook runs on each edit)."""
    print("Checking code style...", flush=True)
    files = sorted(str(p) for p in (ROOT / "src").rglob("*.odin"))
    checker = str(ROOT / ".claude/hooks/check_style.py")

    # In batches, keeping each command line well under Windows' limit
    ok = True
    for i in range(0, len(files), 50):
        ok &= subprocess.run([sys.executable, checker, *files[i:i + 50]]).returncode == 0
    return ok


def run_unit_tests():
    """Returns True if every package's tests pass. Packages are built and run
    TEST_WORKERS at a time, the slowest first, each writing TEST_OUT/<name>.log.
    A failed package's log is shown whole, a passed one's warnings (leaks, bad
    frees: Odin's runner passes a test anyway)."""
    ok = check_style()
    TEST_OUT.mkdir(parents=True, exist_ok=True)

    pool = ThreadPoolExecutor(TEST_WORKERS)
    try:
        futures = [pool.submit(test_package, p) for p in TEST_PACKAGES]
        for future in futures:
            ok &= report_package(*result_of(future))
    except KeyboardInterrupt:
        pool.shutdown(wait=False, cancel_futures=True)
        raise
    pool.shutdown()
    return ok


def test_package(package):
    """Builds and runs one package's tests into its log."""
    name = Path(package).name if package != "src" else "typo"
    exe = TEST_OUT / f"{name}_test{'.exe' if IS_WINDOWS else ''}"
    log = TEST_OUT / f"{name}.log"
    cmd = [
        "odin", "test", package, f"-out:{exe}", "-define:ODIN_TEST_FANCY=false",
        *ghostty_flags(),
    ]

    # Into a file: a grandchild that keeps a pipe open (a leaked server) would
    # keep reading it waiting forever
    started = time.time()
    with open(log, "wb") as out:
        result = subprocess.run(cmd, cwd=ROOT, stdout=out, stderr=subprocess.STDOUT)
    return package, result.returncode == 0, log, time.time() - started


# Lines of a passed package's log worth showing
TEST_NOTE_MARKS = ("[WARN", "[ERROR", "+++ ")


def report_package(package, passed, log, secs):
    """Prints a package's result; returns whether it passed."""
    status = "ok" if passed else "FAILED"
    print(f"--- {package}: {status} ({secs:.1f}s)", flush=True)
    text = log.read_text(encoding="utf-8", errors="replace")

    if not passed:
        print(text, end="")
        print(f"(log: {log})", flush=True)
        return False

    notes = [line for line in text.splitlines() if any(m in line for m in TEST_NOTE_MARKS)]
    if notes:
        print("\n".join(notes[:20]))
        print(f"(log: {log})", flush=True)
    return True


def run_perf():
    return run([PERF_EXE, "--perf"]).returncode == 0


# --- Main -------------------------------------------------------------------------


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    flags = [
        ("--release", "optimized build"),
        ("--run",     "launch the editor after building"),
        ("--test",    "run unit tests and the performance suite"),
        ("--perf",    "run only the performance suite"),
        ("--install", "install a release build"),
    ]
    for flag, help in flags:
        parser.add_argument(flag, action="store_true", help=help)
    parser.add_argument("--install-dir", type=Path, help="where --install puts it")
    args = parser.parse_args()

    # Dependencies, each only when missing or out of date
    OUT.mkdir(exist_ok=True)
    build_dependencies()

    if args.test or args.perf:
        ok = run_tests(unit=args.test)
        print("\nAll tests passed." if ok else "\nTests FAILED.")
        sys.exit(0 if ok else 1)

    if args.install or args.install_dir:
        install(args.install_dir or default_install_dir())
        return

    build_odin(args.release)
    if args.run:
        subprocess.run([EXE], cwd=ROOT)


if __name__ == "__main__":
    main()
