#!/usr/bin/env bash
# Builds Basalt: configures with CMake and compiles the engine (and, optionally,
# the Python venv the server needs). See docs/building.md and README.md.
#
# Linux:  ./build.sh                       Release build, all models, into build/
#         ./build.sh qwen4exp              one model
#         ./build.sh "qwen4exp;deepseek41" a list of ids (quote it)
#         ./build.sh --mode=test           also run the cpu-labelled ctest tests
#         ./build.sh --clean --venv        wipe build/ and install requirements into .venv
# Windows: same flags; builds with the VS 2022 MSVC toolset + Windows SDK found in the
#          standard installs (docs/platforms.md). vcvarsall is not required: the script
#          sets the minimal native environment for CMake/nvcc itself.
# Environment: BASALT_MODELS, BUILD_DIR, BUILD_TYPE, JOBS, EXTRA_CMAKE_ARGS.
set -euo pipefail

# Windows: Git Bash's POSIX-style PATH is invisible to native MSVC/CUDA/Ninja binaries,
# so build with a native Windows-style PATH and the toolchain environment set only for the
# native processes. VS 2022 MSVC + the Windows SDK are discovered from the standard installs
# (docs/platforms.md); the engine needs no other things from the dev shell.
find_vc_dir() {
    local msvc_dir=""
    for base in "C:/Program Files (x86)/Microsoft Visual Studio/2022"                 "C:/Program Files/Microsoft Visual Studio/2022"                 "C:/Program Files (x86)/Microsoft Visual Studio/18"                 "C:/Program Files/Microsoft Visual Studio/18"; do
        if [ -d "$base" ]; then
            _ds=$(ls -d "$base"/*/VC/Tools/MSVC/*/bin/Hostx64/x64/cl.exe 2>/dev/null | sort -V)
            [ -n "$_ds" ] && msvc_dir=$(echo "$_ds" | tail -1)
            [ -n "$msvc_dir" ] && break
        fi
    done
    if [ -z "$msvc_dir" ]; then
        echo "build.sh: no MSVC toolset found (expected VS 2022 MSVC 14.44+ under the Visual Studio installs above; docs/platforms.md)" >&2
        return 1
    fi
    echo "${msvc_dir%/bin/Hostx64/x64/cl.exe}"
}

find_sdk_bin() {
    local sdk_bin=""
    for root in "C:/Program Files (x86)/Windows Kits/10/bin" "C:/Program Files/Windows Kits/10/bin"; do
        if [ -d "$root" ]; then
            _ds=$(ls -d "$root"/*/x64/rc.exe 2>/dev/null | sort -V)
            [ -n "$_ds" ] && sdk_bin=$(echo "$_ds" | tail -1)
            [ -n "$sdk_bin" ] && break
        fi
    done
    if [ -z "$sdk_bin" ]; then
        echo "build.sh: no Windows SDK found (expected C:/Program Files (x86)/Windows Kits/10; docs/platforms.md)" >&2
        return 1
    fi
    dirname "$sdk_bin"
}

# A native Windows-style PATH: cygpath-converted entries, semicolon-separated. Only the
# native child processes see it; bash keeps its own PATH.
native_path() {
    local -a converted=()
    local e cur
    IFS=':' read -ra entries <<< "$PATH"
    for e in "${entries[@]}"; do
        [ -z "$e" ] && continue
        if [ -d "$e" ]; then
            cur=$(cygpath -w "$e" 2>/dev/null) && converted+=("$cur") || converted+=("$e")
        else
            converted+=("$e")
        fi
    done
    echo "$(cygpath -w "$VC_BIN_DIR");$(cygpath -w "$SDK_BIN_DIR");$(IFS=';'; echo "${converted[*]}")"
}

cd "$(dirname "$0")"

mode=full
clean=0
venv=0
models_arg=""
for arg in "$@"; do
    case "$arg" in
        --clean) clean=1 ;;
        --venv) venv=1 ;;
        --help|-h)
            sed -n "2,12p" "$0"
            exit 0
            ;;
        --mode=*) mode="${arg#--mode=}" ;;
        -*) echo "unknown option: $arg" >&2; exit 2 ;;
        *)
            if [ -z "$models_arg" ]; then models_arg="$arg"; else
                echo "unexpected extra argument: $arg" >&2; exit 2
            fi
            ;;
    esac
done

BUILD_DIR="${BUILD_DIR:-build}"
BUILD_TYPE="${BUILD_TYPE:-Release}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"

# BASALT_MODELS is required by the configure; default to every model. A positional
# argument wins over the environment.
models="${models_arg:-${BASALT_MODELS:-all}}"

if [ "$clean" = 1 ]; then
    echo "removing $BUILD_DIR/"
    rm -rf -- "$BUILD_DIR"
fi

is_windows=0
case "$(uname -s 2>/dev/null || echo Linux)" in
    MINGW*|MSYS*|CYGWIN*) is_windows=1 ;;
esac

if [ "$is_windows" = 1 ]; then
    command -v cygpath >/dev/null 2>&1 || { echo "build.sh: cygpath needed for Windows PATH conversion (use Git Bash)" >&2; exit 2; }
    VC_DIR=$(find_vc_dir)
    VC_INCLUDE_DIR="$VC_DIR/include"
    VC_BIN_DIR="$VC_DIR/bin/Hostx64/x64"
    SDK_BIN_DIR=$(find_sdk_bin)
    SDK_DIR="${SDK_BIN_DIR%/bin/*/x64}"
    SDK_VER=$(basename "$(dirname "$SDK_BIN_DIR")")
    SDK_INCLUDE_DIR="$SDK_DIR/Include/$SDK_VER"
    SDK_LIB_DIR="$SDK_DIR/Lib/$SDK_VER"
    VC_VERSION=$(basename "$VC_DIR")
    NATIVE_PATH=$(native_path)
    export INCLUDE="$VC_DIR/include;$SDK_INCLUDE_DIR/ucrt;$SDK_INCLUDE_DIR/shared;$SDK_INCLUDE_DIR/um"
    export LIB="$VC_DIR/lib/x64;$SDK_LIB_DIR/ucrt/x64;$SDK_LIB_DIR/um/x64"
    export LIBPATH="$VC_DIR/lib/x64;$SDK_LIB_DIR/um/x64"
    export WindowsSdkDir="$SDK_DIR"
    export WindowsSDKVersion="$SDK_VER"
    export VCToolsVersion="$VC_VERSION"
    export VCToolsInstallDir="$VC_DIR/"
    export CUDAHOSTCXX="$VC_BIN_DIR/cl.exe"
    # VCINSTALLDIR: the VC directory (three levels up from the MSVC toolset), which
    # cmake/requirements.cmake checks for when using the Ninja generator on Windows.
    _vc_root="$(dirname "$(dirname "$(dirname "$VC_DIR")")")"
    export VCINSTALLDIR="$_vc_root"
    echo "vs: $(basename "$(dirname "$(dirname "$(dirname "$(dirname "$VC_DIR")")")")") (MSVC $VC_VERSION)"
    echo "sdk: $SDK_VER"
fi

configure_args=(
    -S . -B "$BUILD_DIR"
    -DCMAKE_BUILD_TYPE="$BUILD_TYPE"
    -DBASALT_MODELS="$models"
)
if [ "$is_windows" = 1 ]; then
    # MSVC: Ninja generator per docs/platforms.md; Werror stays off, as CI does.
    configure_args+=(-G Ninja -DWERROR=OFF)
else
    configure_args+=(-DWERROR=ON)
fi
case "$mode" in
    full) : ;;
    test|tests) configure_args+=(-DBUILD_TESTING=ON) ;;
    *) echo "unknown --mode: $mode (use full|test)" >&2; exit 2 ;;
esac
# Give CMake the same python the CI uses; the engine reads what it is pointed at.
if command -v python3 >/dev/null 2>&1; then
    configure_args+=(-DPython3_EXECUTABLE="$(python3 -c 'import sys; print(sys.executable.replace(chr(92),"/"))')")
fi
if [ -n "${EXTRA_CMAKE_ARGS:-}" ]; then
    # shellcheck disable=SC2206
    configure_args+=($EXTRA_CMAKE_ARGS)
fi

if [ "$is_windows" = 1 ]; then
    _rc="$SDK_BIN_DIR/rc.exe"
    _mt="$SDK_BIN_DIR/mt.exe"
    _cl="$VC_BIN_DIR/cl.exe"
    if command -v ninja >/dev/null 2>&1; then
        _ninja="$(command -v ninja)"
        case "$_ninja" in *.exe) : ;; *) _ninja="$_ninja.exe" ;; esac
        _ninja="$(cygpath -w "$_ninja" 2>/dev/null || echo "$_ninja")"
    else
        echo "build.sh: ninja not found in PATH (needed on Windows)" >&2; exit 2
    fi
    configure_args+=(-DCMAKE_MAKE_PROGRAM="$_ninja")
    configure_args+=(-DCMAKE_C_COMPILER="$_cl" -DCMAKE_CXX_COMPILER="$_cl")
    configure_args+=(-DCMAKE_CUDA_HOST_COMPILER="$_cl")
    configure_args+=(-DCMAKE_RC_COMPILER="$_rc" -DCMAKE_MT="$_mt")
    _cmake="$(command -v cmake)"
    echo "configure: env PATH=<native> $_cmake ${configure_args[*]}"
    env PATH="$NATIVE_PATH" "$_cmake" "${configure_args[@]}"
else
    echo "configure: cmake ${configure_args[*]}"
    cmake "${configure_args[@]}"
fi

if [ "$is_windows" = 1 ]; then
    _cmake="$(command -v cmake)"
    echo "build: env PATH=<native> $_cmake --build $BUILD_DIR -j $JOBS"
    env PATH="$NATIVE_PATH" "$_cmake" --build "$BUILD_DIR" -j "$JOBS"
else
    echo "build: cmake --build $BUILD_DIR -j $JOBS"
    cmake --build "$BUILD_DIR" -j "$JOBS"
fi

if [ "$mode" = "test" ]; then
    echo "test: ctest --test-dir $BUILD_DIR -L cpu"
    # CPU-only: no GPU test assumed. The tmp dir keeps fixture temp files inside
    # the build tree, like CI does.
    mkdir -p "$BUILD_DIR/tmp"
    export TEMP="$PWD/$BUILD_DIR/tmp" TMP="$TEMP" TMPDIR="$TEMP"
    ctest --test-dir "$BUILD_DIR" -L cpu -LE avx512 -j "$JOBS" --output-on-failure
fi

if [ "$venv" = 1 ]; then
    if [ ! -d .venv ]; then python3 -m venv .venv; fi
    if [ "$is_windows" = 1 ]; then
        .venv/Scripts/pip install --no-cache-dir -r requirements.txt
    else
        .venv/bin/pip install --no-cache-dir -r requirements.txt
    fi
fi

echo "done: bin/basalt and siblings are in bin/ (see README)"