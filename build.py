#!/usr/bin/env python3
"""Build script for typo.

    python build.py            debug build
    python build.py --release  optimized build (no console window on Windows;
                               also typo.com there, the console front cmd and
                               PowerShell run for `typo` and wait for)
    python build.py --run      build, then launch the editor
    python build.py --test     run the unit tests, then the performance suite
    python build.py --test PACKAGE...
                               only the style check and those packages' unit
                               tests: src/git or git; src or typo is the app's
    python build.py --perf     run only the performance suite
    python build.py --quick    the unit tests and a quick performance suite, at once
                               (also --test --quick, --perf --quick)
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
     On Windows it is linked in LINK_OUT, in the temp folder, and copied into
     build/, as linking into a synced folder (Google Drive) takes seconds.

All libraries are linked statically and the fonts are embedded, so the
executable is the only file typo needs. It still links the system C library
dynamically on Linux and macOS, and SDL loads X11/Wayland there at runtime.

--test runs the style check and `odin test` on each package, TEST_WORKERS at a
time (the test executables and their logs go to TEST_OUT, in the temp folder;
SPLIT_PACKAGES' tests run in several processes at once), a line each, while the
fake language server and the perf binary build; then the performance suite: an
optimized build (build/typo-perf) run as `typo-perf --perf`, which opens a
window, drives the editor and terminal through scripted scenarios and fails if
a check fails or any timing, CPU or GPU measurement is over its limit (see
src/perf.odin). It prints a line per phase and writes every line to
TEST_OUT/perf.log. A unit test that leaks memory or frees it badly fails.
--quick builds the perf binary with the least optimization (seconds instead of
a minute or more) and runs it beside the unit tests with TYPO_PERF_QUICK=1:
every check, results not held to their limits, the phases with only timing
results skipped.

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
import contextlib
import ctypes
import functools
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from concurrent.futures import TimeoutError as FutureTimeout
from pathlib import Path

# What only a download or a failure needs (urllib, tarfile, zipfile, traceback)
# is imported there, as importing them takes a tenth of a second

ROOT = Path(__file__).resolve().parent
OUT  = ROOT / "build"
OBJ  = OUT / "obj"
LOGS = OBJ / "logs"  # each dependency's build output

# This checkout's name in the temp folder
CHECKOUT = hashlib.sha1(str(ROOT).encode()).hexdigest()[:8]

# Unit test executables, outside the repository: a synced folder (Google Drive)
# can hold a freshly linked file's name and fail the next link
TEST_OUT = Path(tempfile.gettempdir()) / "typo_tests" / CHECKOUT

# Where Windows' executables are linked before they are copied into build/
# (link_locally): a linker writes a file in pieces, which takes seconds on a
# synced folder, and a copy a tenth of one
LINK_OUT = Path(tempfile.gettempdir()) / "typo_build" / CHECKOUT

# Unit test packages built and run at once
TEST_WORKERS = 6

IS_WINDOWS = platform.system() == "Windows"
EXE        = OUT / ("typo.exe" if IS_WINDOWS else "typo")
PERF_EXE   = OUT / ("typo-perf.exe" if IS_WINDOWS else "typo-perf")

# For what shouldn't inherit this script's priority (lower_priority)
NORMAL_PRIORITY = subprocess.NORMAL_PRIORITY_CLASS if IS_WINDOWS else 0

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
    "src/recovery",
    "src/listing",
    "src/longpath",
    "src/localpath",
    "src/safejson",
    "src/detached",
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

    import io
    import tarfile
    import urllib.request
    import zipfile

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
    import io
    import urllib.request
    import zipfile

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

    import io
    import urllib.request
    import zipfile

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
            import traceback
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
    """Builds typo, printing what Odin says; exits if the build fails. A
    release build on Windows also gets typo.com beside it (console_front)."""
    cmds = [odin_command(release, exe, console)]
    if release and IS_WINDOWS and not console:
        cmds.append(console_front_command(exe.with_suffix(".com")))

    for cmd in cmds:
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

    return ["odin", "build", "src", f"-out:{exe}", *flags, *version_flags(), *ghostty_flags()]


def console_front_command(com):
    """typo.com (src/console): a release typo.exe is a GUI program, which cmd and
    PowerShell don't wait for, so its output would follow their prompt. They run
    typo.com before typo.exe (PATHEXT): a console program that prints help, the
    version, `typo ctl` and forwarded opens itself and starts typo.exe for a
    window. It holds only the command line's packages, so it builds in seconds."""
    return [
        "odin", "build", "src/console", f"-out:{com}", "-o:speed",
        "-resource:assets/icon/typo.rc", *version_flags(),
    ]


def version_flags():
    """The flag for the commit built, none outside a git checkout."""
    commit = commit_built().result()
    return [commit_define(commit)] if commit else []


@functools.cache
def commit_built():
    """Asks git for the commit built, for `typo --version` (cli.COMMIT), on a
    thread, once: git takes a while, so main asks before it checks the
    dependencies."""
    pool = ThreadPoolExecutor(1)
    asked = pool.submit(describe_commit)
    pool.shutdown(wait=False)
    return asked


def describe_commit():
    """git describe's name for the commit, "-dirty" with uncommitted changes, ""
    outside a git checkout."""
    try:
        found = subprocess.run(
            ["git", "describe", "--always", "--dirty", "--abbrev=10"],
            cwd=ROOT, capture_output=True, text=True,
        )
    except OSError:
        return ""
    return found.stdout.strip() if found.returncode == 0 else ""


def commit_define(commit):
    """The flag for cli.COMMIT. In parentheses, as Odin reads a -define value that
    looks like a number as one: a commit's name of digits only, or 6e57d46449."""
    return f"-define:TYPO_COMMIT=({commit})"


def define_problems():
    """What Odin says of commits' names that look like numbers, or like true and
    false, as cli.COMMIT; "" if it reads each as text."""
    names = ["1234567890", "6e57d46449", "1e5", "0123456789", "0b10110100", "1.2", "t"]
    problems = ""
    for name in names:
        ok, output = run_captured(
            ["odin", "check", "src/cli", "-no-entry-point", commit_define(name)]
        )
        if not ok:
            problems += f"{commit_define(name)}:\n{output}"
    return problems


def odin_build(cmd, cancel=None):
    """Runs an Odin build; returns whether it succeeded and what it printed. A
    link or a copy that fails on a locked executable is retried. Setting `cancel`
    ends it."""
    cmd, linked, exe = link_locally(cmd)
    output, problem = "", ""
    built = False
    for attempt in range(1, 5):
        if not built:
            built, out = run_captured(cmd, cancel)
            output += out
            locked = any(e in out for e in LINK_LOCK_ERRORS)

        if built:
            problem, locked = copy_linked(linked, exe, "-debug" in cmd)
            if not problem:
                return True, output

        cancelled = cancel is not None and cancel.is_set()
        if attempt == 4 or not locked or cancelled:
            return False, output + problem

        output += f"(executable locked, retrying in 1s: attempt {attempt})\n"
        time.sleep(1)
    return False, output


def link_locally(cmd):
    """An Odin build of an executable in build/ as one that links it in LINK_OUT,
    then where that is and where it goes: the same place if it isn't moved
    (another folder's, or not Windows, where none of this is slow)."""
    i = next(i for i, arg in enumerate(cmd) if str(arg).startswith("-out:"))
    exe = Path(cmd[i].removeprefix("-out:"))
    if not IS_WINDOWS or not exe.is_relative_to(OUT):
        return cmd, exe, exe

    linked = LINK_OUT / exe.relative_to(OUT)
    linked.parent.mkdir(parents=True, exist_ok=True)
    return [*cmd[:i], f"-out:{linked}", *cmd[i + 1:]], linked, exe


def copy_linked(linked, exe, debug):
    """Puts a linked executable in its place, a debug build's .pdb too. Returns
    what went wrong ("" if nothing) and whether trying again may help, as with a
    file in use. The one there is replaced whole or stays as it was."""
    if linked == exe:
        return "", False

    files = [(linked, exe)]
    if debug:
        files.append((linked.with_suffix(".pdb"), exe.with_suffix(".pdb")))
    for src, dst in files:
        new = dst.with_name(dst.name + ".new")
        try:
            shutil.copy2(src, new)
            new.replace(dst)
        except OSError as e:
            with contextlib.suppress(OSError):
                new.unlink(missing_ok=True)
            in_use = isinstance(e, PermissionError)
            hint = "Is it running, or held by another program? " if in_use else ""
            return (
                f"NOT UPDATED: {dst} is still the old one ({e.strerror}). {hint}"
                f"The new one is {src}\n"
            ), in_use
    return "", False


def run_captured(cmd, cancel=None):
    """Runs cmd from ROOT; returns whether it succeeded and what it printed.
    Setting `cancel` kills it."""
    code, output = run_watched(cmd, cancel)
    return code == 0, output


def run_watched(cmd, cancel=None, limit=None, env=None):
    """Runs cmd from ROOT; returns its exit code (None if it was killed: `cancel`
    set, or still running after `limit` seconds) and what it printed. The output
    goes through a file, not a pipe: a grandchild holding a pipe open would keep
    the read waiting."""
    started = time.time()
    with tempfile.TemporaryFile() as out:
        proc = subprocess.Popen(cmd, cwd=ROOT, env=env, stdout=out, stderr=subprocess.STDOUT)
        killed = False
        while True:
            try:
                proc.wait(timeout=0.2)
                break
            except subprocess.TimeoutExpired:
                late = limit is not None and time.time() - started > limit
                if late or (cancel is not None and cancel.is_set()):
                    kill_tree(proc)
                    killed = True
                    break

        out.seek(0)
        output = out.read().decode("utf-8", errors="replace").replace("\r\n", "\n")
    return None if killed else proc.returncode, output


def kill_tree(proc):
    """Kills a process, and on Windows those it started."""
    if IS_WINDOWS:
        subprocess.run(["taskkill", "/T", "/F", "/PID", str(proc.pid)], capture_output=True)
    proc.kill()
    proc.wait()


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
    if IS_WINDOWS:
        install_file(exe.with_suffix(".com"), dest / "typo.com")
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

# The packages whose tests start the fake language server: they wait for its build
NEEDS_FAKE_LSP = ("src", "src/lsp")

# A quick run's perf binary: built in seconds, results not held to their limits
QUICK_PERF_EXE = OUT / ("typo-perf-quick.exe" if IS_WINDOWS else "typo-perf-quick")

# Plain output, and a test that leaks memory or frees it badly fails (Odin's
# runner tracks what each test allocates, but only warns unless told)
TEST_FLAGS = [
    "-define:ODIN_TEST_FANCY=false",
    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
]

# Packages whose tests run in several processes at once (Windows only), and in
# how many: within one they mostly take turns, the app's with its global state,
# the terminal's with a herdr-core session. Each has a test that lists them all
# (src/testlist). A process takes about SPLIT_BATCH tests, and the next one
# starts as one ends, so no one needs to know which are slow. The numbers were
# measured; a process keeps about a core busy (Odin's runner polls)
SPLIT_PACKAGES = {"src": 6, "src/term": 2}
SPLIT_BATCH    = 14
LISTING_TEST   = "test_every_test_listed"
TEST_LIST_ENV  = "TYPO_TEST_LIST"  # src/testlist's FILE_ENV

# How long one such process may take: many times what the slowest needs
SPLIT_LIMIT = 300.0

# One thread each, and a line as each test starts and ends: they tell which tests
# a process that crashed or hung had left
SPLIT_FLAGS = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_LOG_STATE_CHANGES=true"]
TEST_STATE  = re.compile(r"Test #\d+ \w+\.(\w+) changed state to (\w+)\.")
TEST_COUNT  = re.compile(r"^Finished (\d+) tests? in ", re.MULTILINE)

# The perf suite's last line, once it has run every phase
PERF_SUMMARY = re.compile(r"\d+ phases in \d+m [\d.]+s\. ")

# Lines of a passed package's log worth showing
TEST_NOTE_MARKS = ("[WARN", "[ERROR")

GREEN  = "\x1b[32m"
RED    = "\x1b[1;31m"
DIM    = "\x1b[2m"
RESET  = "\x1b[0m"
_color = False


def package_name(package):
    """A test package's short name: its folder's, "typo" for the app's."""
    return Path(package).name if package != "src" else "typo"


def packages_named(names):
    """The test packages that `names` (paths or short names) stand for, in
    TEST_PACKAGES' order, and the names that are none."""
    by_name = {package_name(p): p for p in TEST_PACKAGES} | {p: p for p in TEST_PACKAGES}
    paths = {name: Path(name.replace("\\", "/")).as_posix() for name in names}

    unknown = [name for name, path in paths.items() if path not in by_name]
    wanted = {by_name.get(path) for path in paths.values()}
    return [p for p in TEST_PACKAGES if p in wanted], unknown


def run_tests(packages, perf, quick):
    """Builds and runs the unit tests of `packages` (with any, the style check
    too) and, with `perf`, the perf suite; returns True if all passed.

    The fake language server, the perf binary and the style check start at
    once, and the unit tests beside them (only those that start the fake
    server wait for it). The full perf suite runs alone once they are done, as
    it measures; a quick one (on a binary built in seconds, its results not
    held to their limits) runs beside the unit tests, its lines shown after
    theirs."""
    global _color
    _color = console_colors()
    started = time.time()
    times = {}
    cancel = threading.Event()

    exe = QUICK_PERF_EXE if quick else PERF_EXE
    perf_cmd = perf_command(quick)
    fake_cmd = ["odin", "build", "src/lsp/fake_server", f"-out:{FAKE_LSP_EXE}", "-o:speed"]
    TEST_OUT.mkdir(parents=True, exist_ok=True)

    pool = ThreadPoolExecutor(6)
    fake = None
    if perf or any(p in NEEDS_FAKE_LSP for p in packages):
        fake = pool.submit(timed, odin_build, fake_cmd, cancel)
    perf_build = pool.submit(timed, odin_build, perf_cmd, cancel) if perf else None
    style = pool.submit(timed, style_problems) if packages else None
    defines = pool.submit(timed, define_problems) if packages else None
    script = pool.submit(timed, script_problems) if packages else None
    perf_run = None
    if perf and quick:
        perf_run = start_perf_beside(pool, exe, fake, perf_build)

    try:
        ok = True
        if packages:
            ok &= report_problems("code style", *result_of(style))
            ok &= report_problems("commits' names as defines", *result_of(defines))
            ok &= report_problems("build.py's own tests", *result_of(script))
            ok &= run_unit_tests(packages, fake, cancel, times)

        # The builds
        if fake:
            ok &= report_build("fake language server", fake_cmd, *result_of(fake), times)
        built = False
        if perf:
            built = report_build("perf binary", perf_cmd, *result_of(perf_build), times)
            ok &= built

        # The perf suite
        if perf and not built:
            cancel.set()
        elif perf and quick:
            passed, secs = show_perf_beside(perf_run)
            ok &= passed
            times["perf suite (quick)"] = secs
        elif perf:
            print(flush=True)
            perf_started = time.time()
            ok &= run_perf(exe, perf_env(quick=False))
            times["perf suite"] = time.time() - perf_started
    except KeyboardInterrupt:
        cancel.set()
        pool.shutdown(wait=False, cancel_futures=True)
        raise
    pool.shutdown()

    # How long each part took
    print()
    parts = ", ".join(f"{name} {duration(secs)}" for name, secs in times.items())
    print(paint(f"{parts}; {duration(time.time() - started)} in all", DIM), flush=True)
    return ok


def perf_command(quick):
    """The perf binary's build: optimized for the full suite, with the least
    optimization (seconds, not a minute or more) for a quick run."""
    if not quick:
        return odin_command(True, PERF_EXE, console=True)
    cmd = odin_command(True, QUICK_PERF_EXE, console=True)
    return ["-o:minimal" if flag == "-o:speed" else flag for flag in cmd]


def timed(fn, *args):
    """fn(*args)'s result and the seconds it took."""
    started = time.time()
    return fn(*args), time.time() - started


def perf_env(quick):
    """The perf suite's environment: its log in TEST_OUT, quick or not."""
    env = dict(os.environ)
    env["TYPO_PERF_LOG"] = str(TEST_OUT / ("perf-quick.log" if quick else "perf.log"))
    env["TYPO_PERF_QUICK"] = "1" if quick else "0"
    return env


def run_perf(exe, env, **output):
    """Runs the perf suite, its output on this console or where `output` says;
    returns whether it passed. One that ended without its summary didn't,
    whatever its exit code: a program stopped from outside (an antivirus, the
    task manager) can end with 0."""
    log = Path(env["TYPO_PERF_LOG"])
    log.unlink(missing_ok=True)  # an earlier run's summary
    result = subprocess.run(
        [str(exe), "--perf"], cwd=ROOT, env=env, creationflags=NORMAL_PRIORITY, **output,
    )

    problem = perf_cut_short(log)
    if problem:
        message = f"\nThe perf suite FAILED: {problem} (exit code {result.returncode:#x})\n"
        out = output.get("stdout")
        if out:
            out.write(message.encode())
        else:
            print(message, flush=True)
    return result.returncode == 0 and not problem


def perf_cut_short(log):
    """What is wrong with a perf suite's log that doesn't end with its summary's
    last line (report_summary in src/perf_report.odin), "" if it does."""
    if not log.exists():
        return f"it left no log ({log})"
    lines = log.read_text(encoding="utf-8", errors="replace").split("\n")
    lines = [line for line in lines if line.strip()]
    if lines and PERF_SUMMARY.match(lines[-1]):
        return ""
    last = lines[-1].strip() if lines else "nothing"
    return f"it ended before its summary, its log's last line: {last}"


def start_perf_beside(pool, exe, fake, perf_build):
    """Has `pool` run perf_beside; returns its future. An earlier run's output
    goes first, or show_perf_beside would print it while the builds go on."""
    (TEST_OUT / "perf-quick.txt").unlink(missing_ok=True)
    return pool.submit(timed, perf_beside, exe, fake, perf_build)


def perf_beside(exe, fake, perf_build):
    """Runs a quick perf suite once its binary and the fake server are built,
    its output into TEST_OUT/perf-quick.txt; returns whether it passed (None
    if a build failed)."""
    (fake_ok, _), _ = result_of(fake)
    (perf_ok, _), _ = result_of(perf_build)
    if not fake_ok or not perf_ok:
        return None

    env = perf_env(quick=True)
    env["TYPO_PERF_COLOR"] = "1" if _color else "0"
    with open(TEST_OUT / "perf-quick.txt", "wb") as out:
        return run_perf(exe, env, stdout=out, stderr=subprocess.STDOUT)


def show_perf_beside(perf_run):
    """Prints a quick perf suite's output as it comes, once the unit tests are
    done; returns whether it passed and how long it took."""
    print(flush=True)
    console = TEST_OUT / "perf-quick.txt"
    shown = 0
    while True:
        done = perf_run.done()
        if console.exists():
            text = console.read_bytes()[shown:]
            shown += len(text)
            sys.stdout.write(text.decode("utf-8", errors="replace").replace("\r\n", "\n"))
            sys.stdout.flush()
        if done:
            passed, secs = perf_run.result()
            return passed is True, secs
        time.sleep(0.2)


def report_build(name, cmd, result, secs, times):
    """Prints a build's line, and what it printed when it failed; returns
    whether it built."""
    built, output = result
    times[f"{name} build"] = secs
    print(status_line(built, secs, f"{name} built"), flush=True)
    if not built:
        print("+", " ".join(str(c) for c in cmd))
        print(output, end="", flush=True)
    return built


def status_line(ok, secs, name):
    """"ok      12.3s  name", the status in color."""
    status = paint("ok    ", GREEN) if ok else paint("FAILED", RED)
    return f"{status} {secs:6.1f}s  {name}"


def paint(text, color):
    return f"{color}{text}{RESET}" if _color else text


def duration(secs):
    """"42.0s" or "3m 05s"."""
    if secs < 60:
        return f"{secs:.1f}s"
    return f"{int(secs // 60)}m {int(secs % 60):02d}s"


def console_colors():
    """Whether stdout is a console that shows colors (not with NO_COLOR)."""
    if os.environ.get("NO_COLOR") or not sys.stdout.isatty():
        return False
    if not IS_WINDOWS:
        return True

    # Escape codes need the console's virtual terminal mode
    import ctypes
    kernel = ctypes.windll.kernel32
    handle = kernel.GetStdHandle(-11)  # STD_OUTPUT_HANDLE
    mode = ctypes.c_uint32()
    if not kernel.GetConsoleMode(handle, ctypes.byref(mode)):
        return False
    return bool(kernel.SetConsoleMode(handle, mode.value | 0x0004))


def result_of(future):
    """future.result(), waiting in steps so Ctrl+C gets through on Windows."""
    while True:
        try:
            return future.result(timeout=0.25)
        except FutureTimeout:
            pass


def style_problems():
    """What the style checker says of every source file, "" if nothing: the
    mechanical rules of CLAUDE.md's style (the checker Claude Code's hook runs
    on each edit)."""
    files = sorted(str(p) for p in (ROOT / "src").rglob("*.odin"))
    checker = str(ROOT / ".claude/hooks/check_style.py")

    # In batches, keeping each command line well under Windows' limit
    problems = ""
    for i in range(0, len(files), 50):
        cmd = [sys.executable, checker, *files[i:i + 50]]
        result = subprocess.run(cmd, capture_output=True, text=True)
        if result.returncode != 0:
            problems += result.stdout + result.stderr
            problems += "" if problems.endswith("\n") else "\n"
    return problems


def script_problems():
    """What build_test.py, this script's tests, says; "" if they pass."""
    ok, output = run_captured([sys.executable, str(ROOT / "build_test.py")])
    return "" if ok else output


def report_problems(name, problems, secs):
    """Prints a check's line and its problems; returns whether it passed."""
    print(status_line(problems == "", secs, name), flush=True)
    print(problems, end="", flush=True)
    return problems == ""


def run_unit_tests(packages, fake, cancel, times):
    """Returns True if every package's tests pass. Packages are built and run
    TEST_WORKERS at a time, in the order given, each writing TEST_OUT/<name>.log,
    and reported as they finish: a failed package's log whole, a passed one's
    warnings."""
    started = time.time()
    pool = ThreadPoolExecutor(TEST_WORKERS)
    ok = True
    try:
        pending = [pool.submit(test_package, p, fake, cancel) for p in packages]
        while pending:
            for future in [f for f in pending if f.done()]:
                pending.remove(future)
                ok &= report_package(*future.result())
            time.sleep(0.1)
    except KeyboardInterrupt:
        pool.shutdown(wait=False, cancel_futures=True)
        raise
    pool.shutdown()

    times["unit tests"] = time.time() - started
    return ok


def test_package(package, fake, cancel):
    """Builds and runs one package's tests into its log, once the fake language
    server is built if they start it."""
    name = package_name(package)
    exe = TEST_OUT / f"{name}_test{'.exe' if IS_WINDOWS else ''}"
    log = TEST_OUT / f"{name}.log"
    cmd = [
        "odin", "test", package, f"-out:{exe}", *TEST_FLAGS, *ghostty_flags(),
    ]

    if package in NEEDS_FAKE_LSP:
        (built, _), _ = result_of(fake)
        if not built:
            log.write_text("The fake language server didn't build.\n")
            return package, False, log, 0.0

    started = time.time()
    if IS_WINDOWS and package in SPLIT_PACKAGES:
        passed, text = test_split(package, exe, cancel)
        log.write_text(text, encoding="utf-8")
        return package, passed, log, time.time() - started

    # Into a file: a grandchild that keeps a pipe open (a leaked server) would
    # keep reading it waiting forever
    with open(log, "wb") as out:
        result = subprocess.run(cmd, cwd=ROOT, stdout=out, stderr=subprocess.STDOUT)
    passed = result.returncode == 0
    if not passed and NO_TESTS in log.read_text(encoding="utf-8", errors="replace"):
        passed = check_testless(package, log)
    return package, passed, log, time.time() - started


# What Odin since 2026-12 fails a package with that has no tests: src/trash's
# are for Linux only
NO_TESTS = "no procedures with @(test) attribute found"


def check_testless(package, log):
    """Checks that a package without tests on this system compiles, as a test
    run did up to Odin 2026-11."""
    ok, output = run_captured(["odin", "check", package, "-no-entry-point"])
    log.write_text(f"{package} has no tests on this system\n{output}", encoding="utf-8")
    return ok


def test_split(package, exe, cancel):
    """Builds a package's tests and runs them in SPLIT_PACKAGES' number of
    processes at once; returns whether every test ran once and passed, and the
    log: each process's part, then what went wrong with the split itself."""
    cmd = [
        "odin", "build", package, "-build-mode:test", f"-out:{exe}",
        *TEST_FLAGS, *SPLIT_FLAGS, *ghostty_flags(),
    ]
    built, output = odin_build(cmd, cancel)
    if not built:
        return False, output
    tests, problem = list_tests(exe, cancel)
    if problem:
        return False, f"{output}{problem}\n"

    # Every nth test: slow ones often are neighbors
    count = -(-len(tests) // SPLIT_BATCH)
    batches = [tests[i::count] for i in range(count)]
    with ThreadPoolExecutor(SPLIT_PACKAGES[package]) as pool:
        results = list(pool.map(lambda batch: run_batch(exe, batch, cancel), batches))

    # The processes' logs, each under its label
    parts = [output]
    for i, (_, _, _, text) in enumerate(results):
        parts.append(f"--- {package}, process {i + 1} of {count} ---\n{text.strip()}\n\n")

    # Each process ended well, having run its tests; together, all there are
    ok = all(passed for passed, _, _, _ in results)
    for i, (_, _, problem, _) in enumerate(results):
        if problem:
            ok = False
            parts.append(f"Process {i + 1} of {count} {problem}\n")
    ran = sum(finished for _, finished, _, _ in results)
    if ran != len(tests):
        ok = False
        parts.append(f"{package} has {len(tests)} tests, but its processes ran {ran}\n")
    return ok, "".join(parts)


def list_tests(exe, cancel):
    """The names of all tests in a test executable, from the list its runner was
    given (src/testlist), and what is wrong with it ("" if nothing)."""
    listing = exe.with_suffix(".tests.txt")
    listing.unlink(missing_ok=True)
    env = dict(os.environ) | {TEST_LIST_ENV: str(listing)}
    code, output = run_watched([str(exe), f"-tests:{LISTING_TEST}"], cancel, SPLIT_LIMIT, env)
    if code != 0 or not listing.exists():
        return [], f"{output}\n{LISTING_TEST} didn't list the package's tests"
    return listing.read_text(encoding="utf-8").split(), ""


def run_batch(exe, tests, cancel):
    """Runs some of a test executable's tests in a process of their own. Returns
    whether they passed, how many ran, what went wrong other than a failed test
    ("" if nothing) and its log, without the lines about tests' states."""
    if cancel.is_set():
        return False, 0, "wasn't started", ""
    code, output = run_watched([str(exe), f"-tests:{','.join(tests)}"], cancel, SPLIT_LIMIT)
    text = "".join(x for x in output.splitlines(keepends=True) if not TEST_STATE.search(x))

    # Its summary says how many ran
    summary = TEST_COUNT.search(output)
    ran = int(summary[1]) if summary and code is not None else 0
    if ran == len(tests):
        crashed = "" if code in (0, 1) else f"crashed after its tests (exit code {code:#x})"
        return code == 0, ran, crashed, text

    if cancel.is_set():
        problem = "was stopped"
    elif code is None:
        problem = f"was stopped, still running after {SPLIT_LIMIT:.0f}s"
    elif summary:
        problem = f"ran {ran} of its {len(tests)} tests"
    else:
        problem = f"ended without a summary (exit code {code:#x})"

    # The tests it didn't end; they run in this order, so it was at the first
    states = dict(TEST_STATE.findall(output))
    left = [name for name in tests if states.get(name, "Running") == "Running"]
    return False, ran, f"{problem}. Tests not finished: {', '.join(left) or 'none'}", text


def report_package(package, passed, log, secs):
    """Prints a package's line, and its log if it failed or its warnings if it
    passed; returns whether it passed."""
    print(status_line(passed, secs, package), flush=True)
    text = log.read_text(encoding="utf-8", errors="replace")

    if not passed:
        print(text, end="")
        print(f"(log: {log})", flush=True)
        return False

    notes = [line for line in text.splitlines() if any(m in line for m in TEST_NOTE_MARKS)]
    if notes:
        print("\n".join(f"    {line}" for line in notes[:20]))
        print(f"    (log: {log})", flush=True)
    return True


# --- Main -------------------------------------------------------------------------


def lower_priority():
    """Runs this script and what it starts below normal priority on Windows
    (children inherit it): compilers and tests take every core, and what is
    typed in a terminal meanwhile would wait for one. The perf suite, which
    measures, and an editor launched get NORMAL_PRIORITY."""
    if not IS_WINDOWS:
        return
    kernel32 = ctypes.WinDLL("kernel32")
    kernel32.GetCurrentProcess.restype = ctypes.c_void_p
    kernel32.SetPriorityClass.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
    kernel32.SetPriorityClass(
        kernel32.GetCurrentProcess(), subprocess.BELOW_NORMAL_PRIORITY_CLASS
    )


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    flags = [
        ("--release", "optimized build"),
        ("--run",     "launch the editor after building"),
        ("--perf",    "run only the performance suite"),
        ("--quick",   "with --test or --perf: a quick perf run, beside the unit tests"),
        ("--install", "install a release build"),
    ]
    for flag, help in flags:
        parser.add_argument(flag, action="store_true", help=help)
    parser.add_argument(
        "--test", nargs="*", metavar="PACKAGE",
        help="run unit tests and the performance suite, or only these packages' unit tests",
    )
    parser.add_argument("--install-dir", type=Path, help="where --install puts it")
    args = parser.parse_args()

    # The packages to test, checked before anything is built
    packages, unknown = packages_named(args.test or [])
    if unknown:
        names = " ".join(package_name(p) for p in TEST_PACKAGES)
        parser.exit(2, f"No test package named {', '.join(unknown)}. There are: {names}\n")
    if packages and (args.perf or args.quick):
        parser.error("--test with packages runs no performance suite: leave out --perf and --quick")

    lower_priority()
    commit_built()

    # Dependencies, each only when missing or out of date
    OUT.mkdir(exist_ok=True)
    build_dependencies()

    testing = args.test is not None
    if testing or args.perf or args.quick:
        perf = not packages
        if testing or not args.perf:
            packages = packages or TEST_PACKAGES
        ok = run_tests(packages, perf, args.quick)
        print("\nAll tests passed." if ok else "\nTests FAILED.")
        sys.exit(0 if ok else 1)

    if args.install or args.install_dir:
        install(args.install_dir or default_install_dir())
        return

    build_odin(args.release)
    if args.run:
        subprocess.run([EXE], cwd=ROOT, creationflags=NORMAL_PRIORITY)


if __name__ == "__main__":
    main()
