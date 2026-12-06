#!/usr/bin/env bash
#
# build.sh — build Basalt's engine executables into bin/ (basalt, basalt-bench,
# basalt-probe, basalt-vision) with a self-contained toolchain search: no
# Developer Command Prompt needed.
#
# Windows (Git Bash / MSYS2): finds MSVC through vcvars64.bat (preferring the
# compiler an existing build/CMakeCache.txt already recorded, else vswhere, else
# the known install roots), CUDA through CUDA_PATH or the highest version under
# Program Files\NVIDIA GPU Computing Toolkit\CUDA, plus CMake and Ninja.
# Linux: uses the system toolchain from PATH, like CI does.
#
# Configure mirrors CI: Ninja generator, Release, BASALT_MODELS=all, sm_120.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD="$ROOT/build"
MODELS="all"
ARCH="${BASALT_CUDA_ARCH:-120}"
JOBS=""
CLEAN=0
KEEP_GOING=0
TESTING="OFF"

die()  { echo "build.sh: error: $*" >&2; exit 1; }
say()  { echo "== $*"; }
# a Windows tool on PATH is named cl.exe, not cl; MSYS's bare-name resolution is not to be trusted for command -v
have() { command -v "$1" >/dev/null 2>&1 || command -v "$1.exe" >/dev/null 2>&1; }

usage() {
  cat <<'EOF'
build.sh — build Basalt's engine executables into bin/ with a self-contained toolchain search.

Usage: build.sh [options]

Options:
  -j N          parallel jobs (default: every core)
  --models L    BASALT_MODELS: "all" (default) or a comma-separated list of model ids
  --arch N      CMAKE_CUDA_ARCHITECTURES (default 120, or $BASALT_CUDA_ARCH)
  --clean       remove the build directory first
  --keep-going  keep compiling past errors and report all of them (like CI)
  --tests       configure with BUILD_TESTING=ON
  -h, --help    this text

Windows (Git Bash): discovers MSVC (vcvars64), CUDA, CMake and Ninja by itself —
no Developer Command Prompt needed. Linux: uses the system toolchain from PATH.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -j)           [ $# -ge 2 ] || die "-j needs a number"; JOBS="$2"; shift 2 ;;
    -j*)          JOBS="${1#-j}"; shift ;;
    --models)     [ $# -ge 2 ] || die "--models needs a list"; MODELS="$2"; shift 2 ;;
    --arch)       [ $# -ge 2 ] || die "--arch needs a number"; ARCH="$2"; shift 2 ;;
    --clean)      CLEAN=1; shift ;;
    --keep-going) KEEP_GOING=1; shift ;;
    --tests)      TESTING="ON"; shift ;;
    -h|--help)    usage; exit 0 ;;
    *)            die "unknown option: $1 (see --help)" ;;
  esac
done
if [ -n "$JOBS" ] && ! [[ "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
  die "-j wants a positive number, got: $JOBS"
fi

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) OS="windows" ;;
  Linux)                OS="linux" ;;
  *) die "unsupported platform: $(uname -s); Basalt builds on Windows x64 and Linux" ;;
esac

if [ "$OS" = windows ]; then
  # cmd's PATH lists are Windows-form ("C:\a;C:\b"); bash only follows POSIX form ("/c/a:/c/b").  Convert entry by
  # entry in bash itself — spawning cygpath per entry would cost seconds over a ~60-entry list.
  posix_path_list() {
    local rest="$1" entry out="" drive
    while [ -n "$rest" ]; do
      entry="${rest%%;*}"
      if [ "$rest" = "$entry" ]; then rest=""; else rest="${rest#*;}"; fi
      entry="${entry//\\//}"
      case "$entry" in
        [A-Za-z]:/*) drive="${entry%%:*}"; entry="/${drive,}${entry#*:}" ;;
      esac
      if [ -n "$entry" ]; then out="${out:+$out:}$entry"; fi
    done
    printf '%s' "$out"
  }

  # ---- MSVC: import a vcvars64 environment unless we are already inside one ----
  import_vcvars() {
    local bat="$1" winbat wrap out line name val
    [ -f "$bat" ] || die "vcvars64.bat not found: $bat"
    winbat="$(cygpath -w "$bat")"
    wrap="$(mktemp --suffix=.bat)"
    printf '@echo off\r\ncall "%s" >nul 2>&1\r\nset\r\n' "$winbat" > "$wrap"
    out="$(MSYS_NO_PATHCONV=1 cmd /c "$(cygpath -w "$wrap")" | tr -d '\r')" || out=""
    rm -f "$wrap"
    [ -n "$out" ] || die "vcvars64.bat produced no environment: $bat"
    while IFS= read -r line; do
      case "$line" in *=*) ;; *) continue ;; esac
      name="${line%%=*}"; val="${line#*=}"
      [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
      if [ "${name^^}" = PATH ]; then
        # exporting the Windows-form list verbatim would leave bash unable to find any external command
        val="$(posix_path_list "$val")"
        name=PATH
      fi
      export "$name=$val"
    done <<< "$out"
    have cl || die "cl.exe is still missing after importing $bat"
  }

  if have cl; then
    say "MSVC: using the environment already on PATH"
  else
    vcvars=""
    # 1) the compiler an existing configure recorded, so the environment matches it
    if [ -f "$BUILD/CMakeCache.txt" ]; then
      cached_cl="$(sed -n 's|^CMAKE_CXX_COMPILER:[^=]*=||p' "$BUILD/CMakeCache.txt" | tr '\\' '/')"
      case "$cached_cl" in
        */VC/Tools/MSVC/*/bin/*)
          cand="${cached_cl%/VC/Tools/MSVC/*}/VC/Auxiliary/Build/vcvars64.bat"
          if [ -f "$cand" ]; then vcvars="$cand"; fi ;;
      esac
    fi
    # 2) vswhere: the newest install carrying the x64 C++ toolset
    if [ -z "$vcvars" ]; then
      vsw="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
      if [ -x "$vsw" ]; then
        p="$("$vsw" -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>/dev/null | tr -d '\r' | head -1)" || p=""
        if [ -n "$p" ]; then
          cand="$(cygpath -u "$p")/VC/Auxiliary/Build/vcvars64.bat"
          if [ -f "$cand" ]; then vcvars="$cand"; fi
        fi
      fi
    fi
    # 3) the known install roots
    if [ -z "$vcvars" ]; then
      for base in "/c/Program Files/Microsoft Visual Studio" "/c/Program Files (x86)/Microsoft Visual Studio"; do
        for cand in "$base"/*/*/VC/Auxiliary/Build/vcvars64.bat; do
          if [ -f "$cand" ]; then vcvars="$cand"; break; fi
        done
        if [ -n "$vcvars" ]; then break; fi
      done
    fi
    if [ -z "$vcvars" ]; then
      die "no Visual Studio with the C++ toolset found; install VS 2022 BuildTools, or run this from a Developer Command Prompt"
    fi
    say "MSVC: importing $(cygpath -w "$vcvars")"
    import_vcvars "$vcvars"
  fi
  say "MSVC: $(cl 2>/dev/null | head -1)"   # bare cl prints its version banner; cl.exe has no --version

  # ---- CUDA: CUDA_PATH when it has nvcc, else the highest version installed ----
  cuda_root=""
  if [ -n "${CUDA_PATH:-}" ] && [ -x "$(cygpath -u "$CUDA_PATH")/bin/nvcc.exe" ]; then
    cuda_root="$(cygpath -u "$CUDA_PATH")"
  else
    cands=()
    for d in "/c/Program Files/NVIDIA GPU Computing Toolkit/CUDA/"*/; do
      if [ -x "${d}bin/nvcc.exe" ]; then cands+=("$(basename "${d%/}")"); fi
    done
    if [ "${#cands[@]}" -gt 0 ]; then
      best="$(printf '%s\n' "${cands[@]}" | sort -V | tail -1)"
      cuda_root="/c/Program Files/NVIDIA GPU Computing Toolkit/CUDA/$best"
    fi
  fi
  if [ -z "$cuda_root" ]; then
    die 'no CUDA toolkit found; set CUDA_PATH or install under C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA'
  fi
  cuda_bin="$cuda_root/bin"
  say "CUDA: $cuda_root ($("$cuda_bin/nvcc.exe" --version 2>/dev/null | grep -o 'release [0-9.]*' | head -1))"
  PATH="$cuda_bin:$PATH"

  # ---- CMake and Ninja ----
  if have cmake; then
    CMAKE=cmake
  elif [ -x "/c/Program Files/CMake/bin/cmake.exe" ]; then
    CMAKE="/c/Program Files/CMake/bin/cmake.exe"
  else
    die "cmake not found; install CMake (3.24 or newer) or put it on PATH"
  fi
  if have ninja; then
    NINJA="$(command -v ninja || command -v ninja.exe)"
  elif [ -x "$HOME/.cmake-deps/ninja/win/x64/ninja.exe" ]; then
    NINJA="$HOME/.cmake-deps/ninja/win/x64/ninja.exe"
  else
    die "ninja not found; install it (e.g. winget install NinjaBuild) or put ninja.exe on PATH"
  fi

  # ---- Python (CI passes it explicitly; used by the test tooling) ----
  py=""
  for c in python3 python; do
    if have "$c"; then py="$(command -v "$c" || command -v "$c.exe")"; break; fi
  done
  if [ -z "$py" ]; then
    for p in /c/Python*/python.exe; do
      if [ -x "$p" ]; then py="$p"; fi
    done
  fi
else
  # ---- Linux: the system toolchain, as CI lays it out ----
  for t in nvcc cmake ninja; do
    have "$t" || die "$t is not on PATH (Linux builds use the system toolchain; see .github/workflows/ci.yml)"
  done
  if ! have c++ && ! have g++ && ! have clang++; then
    die "no C++ compiler on PATH (need c++, g++ or clang++)"
  fi
  CMAKE=cmake
  NINJA="$(command -v ninja)"
  py=""
  for c in python3 python; do
    if have "$c"; then py="$(command -v "$c")"; break; fi
  done
fi

if [ -z "$JOBS" ]; then
  if [ "$OS" = windows ]; then JOBS="${NUMBER_OF_PROCESSORS:-8}"; else JOBS="$(nproc 2>/dev/null || echo 8)"; fi
fi

if [ "$CLEAN" = 1 ] && [ -d "$BUILD" ]; then
  say "clean: removing $BUILD"
  rm -rf "$BUILD"
fi

WERROR="OFF"
if [ "$OS" = linux ]; then WERROR="ON"; fi   # CI turns warnings into errors on Linux only

say "configure: $("$CMAKE" --version | head -1), Ninja, Release, models=$MODELS, arch=$ARCH, testing=$TESTING, WERROR=$WERROR, jobs=$JOBS"
# CMake is a native Windows process here and the script's POSIX paths are not reliably converted in its
# arguments, so hand it Windows-form paths for everything that names a directory or a program
if [ "$OS" = windows ]; then
  root_w="$(cygpath -w "$ROOT")"; build_w="$(cygpath -w "$BUILD")"; make_prog="$(cygpath -w "$NINJA")"
else
  root_w="$ROOT"; build_w="$BUILD"; make_prog="$NINJA"
fi
cfg=(-S "$root_w" -B "$build_w" -G Ninja
     -DCMAKE_BUILD_TYPE=Release
     -DBASALT_MODELS="$MODELS"
     -DBUILD_TESTING="$TESTING"
     -DCMAKE_CUDA_ARCHITECTURES="$ARCH"
     -DWERROR="$WERROR"
     -DCMAKE_MAKE_PROGRAM="$make_prog")
if [ -n "$py" ]; then
  if [ "$OS" = windows ]; then pyw="$(cygpath -m "$py")"; else pyw="$py"; fi
  cfg+=("-DPython3_EXECUTABLE=$pyw")
fi
"$CMAKE" "${cfg[@]}"

say "build"
bcmd=("$CMAKE" --build "$build_w" -j "$JOBS")
if [ "$KEEP_GOING" = 1 ]; then bcmd+=(-- -k 0); fi
"${bcmd[@]}"

say "artifacts"
if [ "$OS" = windows ]; then
  ls -lh "$ROOT"/bin/*.exe 2>/dev/null || echo "  (no .exe files in bin/)"
  if [ -x "$ROOT/bin/basalt.exe" ]; then
    echo "-- bin/basalt.exe --version:"
    PATH="$cuda_bin:$PATH" "$ROOT/bin/basalt.exe" --version 2>&1 | head -5 || echo "  (--version failed; the CUDA runtime DLLs must be reachable on PATH)"
  fi
else
  ls -lh "$ROOT"/bin/basalt* 2>/dev/null || echo "  (no binaries in bin/)"
  if [ -x "$ROOT/bin/basalt" ]; then
    echo "-- bin/basalt --version:"
    "$ROOT/bin/basalt" --version 2>&1 | head -5 || echo "  (--version failed)"
  fi
fi
say "done"
