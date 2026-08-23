#!/usr/bin/env bash
set -Eeuo pipefail

readonly ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly PROJECT_DIR="$ROOT_DIR/recomp"
readonly TARGET_NAME="cars_x360"
readonly REXGLUE_VERSION_PREFIX="0.10."
readonly REXGLUE_BOOTSTRAP_COMMIT="398e2ba7802d0c4ca1f68d7ad4fa2cd73e8123eb"
readonly REXGLUE_REPOSITORY="https://github.com/rexglue/rexglue-sdk.git"
readonly EXPECTED_XEX_SHA256="558372f9c68334cec6ed29a4416163eec896d5c7e6fe4cb93d2079a8f9cdd716"

BUILD_KIND="relwithdebinfo"
CLEAN=0
CHECK_ONLY=0
INSTALL_DEPS=0
BOOTSTRAP_SDK=0
SDK_PREFIX_OVERRIDE="${REXGLUE_PREFIX:-}"
SDK_SOURCE_OVERRIDE="${REXSDK_DIR:-}"
JOBS=""

usage() {
  cat <<'EOF'
Usage: ./build.sh [options]

Build configurations:
  --debug                 Build Debug
  --relwithdebinfo        Build RelWithDebInfo (default)
  --release               Build Release
  --clean                 Fresh CMake configure and clean-first build

Environment and SDK:
  --check                 Validate the environment without configuring/building
  --install-deps          Permit installation of missing distro packages
  --bootstrap-sdk         Permit cloning/building the pinned ReXGlue 0.10 SDK
  --sdk-prefix PATH       Use an installed ReXGlue package at PATH
  --sdk-source PATH       Build/install ReXGlue from this existing source tree
  --jobs N                Parallel build jobs (default: detected CPU count)
  -h, --help              Show this help

Environment equivalents: REXGLUE_PREFIX, REXSDK_DIR.

The script never installs packages or downloads ReXGlue non-interactively
unless --install-deps or --bootstrap-sdk was supplied explicitly.
EOF
}

info() {
  printf '[build] %s\n' "$*"
}

warn() {
  printf '[build] WARNING: %s\n' "$*" >&2
}

die() {
  printf '[build] ERROR: %s\n' "$*" >&2
  exit 1
}

print_command() {
  printf '[build] +'
  printf ' %q' "$@"
  printf '\n'
}

run() {
  print_command "$@"
  "$@"
}

require_value() {
  local option="$1"
  local value="${2:-}"
  [[ -n "$value" ]] || die "$option requires a value"
}

while (($#)); do
  case "$1" in
    --debug)
      BUILD_KIND="debug"
      ;;
    --relwithdebinfo)
      BUILD_KIND="relwithdebinfo"
      ;;
    --release)
      BUILD_KIND="release"
      ;;
    --clean)
      CLEAN=1
      ;;
    --check)
      CHECK_ONLY=1
      ;;
    --install-deps)
      INSTALL_DEPS=1
      ;;
    --bootstrap-sdk)
      BOOTSTRAP_SDK=1
      ;;
    --sdk-prefix)
      require_value "$1" "${2:-}"
      SDK_PREFIX_OVERRIDE="$2"
      shift
      ;;
    --sdk-source)
      require_value "$1" "${2:-}"
      SDK_SOURCE_OVERRIDE="$2"
      shift
      ;;
    --jobs)
      require_value "$1" "${2:-}"
      JOBS="$2"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      (($# == 0)) || die "unexpected positional arguments: $*"
      break
      ;;
    *)
      die "unknown option '$1' (try --help)"
      ;;
  esac
  shift
done

if [[ -n "$JOBS" && ! "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
  die "--jobs must be a positive integer"
fi
if [[ -z "$JOBS" ]]; then
  if command -v nproc >/dev/null 2>&1; then
    JOBS="$(nproc)"
  elif command -v getconf >/dev/null 2>&1; then
    JOBS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf '2')"
  else
    JOBS=2
  fi
fi

case "$(uname -m)" in
  x86_64|amd64)
    HOST_ARCH="amd64"
    ;;
  aarch64|arm64)
    HOST_ARCH="arm64"
    ;;
  *)
    die "unsupported host architecture: $(uname -m)"
    ;;
esac
readonly HOST_ARCH
readonly SDK_PRESET="linux-$HOST_ARCH"
readonly PROJECT_PRESET="linux-$HOST_ARCH-$BUILD_KIND"
readonly BUILD_DIR="$PROJECT_DIR/out/build/$PROJECT_PRESET"
readonly STAGE_DIR="$PROJECT_DIR/out/stage/$PROJECT_PRESET"

DISTRO_ID="unknown"
DISTRO_LIKE=""
if [[ -r /etc/os-release ]]; then
  # shellcheck disable=SC1091
  source /etc/os-release
  DISTRO_ID="${ID:-unknown}"
  DISTRO_LIKE="${ID_LIKE:-}"
fi
info "host distribution: $DISTRO_ID${DISTRO_LIKE:+ (like $DISTRO_LIKE)}"
info "host architecture: $HOST_ARCH"
info "configuration: $BUILD_KIND"

version_major() {
  local executable="$1"
  "$executable" --version 2>/dev/null |
    sed -nE '1{s/.*version ([0-9]+).*/\1/p;q;}'
}

select_clang() {
  local candidate=""
  local candidate_major=""
  local best_major=0
  local best_cxx=""
  local best_c=""
  local c_command=""

  for candidate in clang++ clang++-22 clang++-21 clang++-20 clang++-19 clang++-18; do
    command -v "$candidate" >/dev/null 2>&1 || continue
    candidate_major="$(version_major "$candidate")"
    [[ "$candidate_major" =~ ^[0-9]+$ ]] || continue
    c_command="${candidate/clang++/clang}"
    command -v "$c_command" >/dev/null 2>&1 || continue
    if ((candidate_major > best_major)); then
      best_major="$candidate_major"
      best_cxx="$(command -v "$candidate")"
      best_c="$(command -v "$c_command")"
    fi
  done

  CLANG_MAJOR="$best_major"
  CLANG_CXX="$best_cxx"
  CLANG_C="$best_c"
}

library_available() {
  local soname="$1"
  if command -v ldconfig >/dev/null 2>&1 && ldconfig -p 2>/dev/null | grep -Fq "$soname"; then
    return 0
  fi
  find /usr/lib /usr/lib64 /lib /lib64 -maxdepth 2 -name "$soname" -print -quit \
    2>/dev/null | grep -q .
}

declare -a MISSING_REQUIREMENTS=()

check_host_requirements() {
  local command_name=""
  local cmake_major=""
  local cmake_minor=""
  local cmake_version=""

  MISSING_REQUIREMENTS=()
  for command_name in cmake ninja git python3 sha256sum; do
    command -v "$command_name" >/dev/null 2>&1 || MISSING_REQUIREMENTS+=("command:$command_name")
  done

  if command -v cmake >/dev/null 2>&1; then
    cmake_version="$(cmake --version | sed -nE '1{s/[^0-9]*([0-9]+)\.([0-9]+).*/\1.\2/p;q;}')"
    cmake_major="${cmake_version%%.*}"
    cmake_minor="${cmake_version#*.}"
    if [[ ! "$cmake_major" =~ ^[0-9]+$ ]] || ((cmake_major < 3 || (cmake_major == 3 && cmake_minor < 25))); then
      MISSING_REQUIREMENTS+=("CMake>=3.25")
    fi
  fi

  select_clang
  if [[ -z "$CLANG_CXX" ]] || ((CLANG_MAJOR < 18)); then
    MISSING_REQUIREMENTS+=("Clang>=18")
  fi

  command -v ld.lld >/dev/null 2>&1 || warn "ld.lld is not available; the system linker will be used"

  for command_name in libvulkan.so.1 libX11.so.6 libX11-xcb.so.1 libxcb.so.1 libwayland-client.so.0; do
    library_available "$command_name" || MISSING_REQUIREMENTS+=("runtime-library:$command_name")
  done

  if ((BOOTSTRAP_SDK)) || [[ -n "$SDK_SOURCE_OVERRIDE" ]]; then
    command -v pkg-config >/dev/null 2>&1 || MISSING_REQUIREMENTS+=("command:pkg-config")
    for command_name in x11-xcb wayland-client alsa libpulse libpipewire-0.3; do
      if command -v pkg-config >/dev/null 2>&1 && ! pkg-config --exists "$command_name"; then
        MISSING_REQUIREMENTS+=("development-package:$command_name")
      fi
    done
  fi
}

dependency_command() {
  local -n result_ref="$1"
  local privilege=()
  if ((EUID != 0)); then
    command -v sudo >/dev/null 2>&1 || return 1
    privilege=(sudo)
  fi

  case " $DISTRO_ID $DISTRO_LIKE " in
    *" arch "*)
      result_ref=("${privilege[@]}" pacman -S --needed --
        base-devel cmake ninja clang lld git python pkgconf curl unzip autoconf
        gtk3 libx11 libxss vulkan-headers vulkan-icd-loader wayland
        wayland-protocols libxkbcommon libdecor alsa-lib libpulse pipewire)
      ;;
    *" debian "*|*" ubuntu "*)
      result_ref=("${privilege[@]}" apt-get install -y
        cmake ninja-build clang lld git python3 python3-venv pkg-config
        build-essential curl unzip autoconf libgtk-3-dev libx11-xcb-dev
        libxss-dev libvulkan-dev libwayland-dev libwayland-bin
        wayland-protocols libxkbcommon-dev libdecor-0-dev libasound2-dev
        libpulse-dev libpipewire-0.3-dev)
      ;;
    *" fedora "*|*" rhel "*)
      result_ref=("${privilege[@]}" dnf install -y
        cmake ninja-build clang lld git python3 pkgconf-pkg-config gcc-c++
        curl unzip autoconf gtk3-devel libX11-devel libXScrnSaver-devel
        vulkan-headers vulkan-loader-devel wayland-devel wayland-protocols-devel
        libxkbcommon-devel libdecor-devel alsa-lib-devel
        pulseaudio-libs-devel pipewire-devel)
      ;;
    *)
      return 1
      ;;
  esac
}

offer_dependency_install() {
  local answer=""
  local install_now="$INSTALL_DEPS"
  local -a install_command=()

  ((${#MISSING_REQUIREMENTS[@]})) || return 0
  warn "missing host requirements: ${MISSING_REQUIREMENTS[*]}"
  if ! dependency_command install_command; then
    die "unsupported package manager; install the missing requirements above manually"
  fi
  printf '[build] Suggested ReXGlue 0.10 dependency command:\n'
  print_command "${install_command[@]}"

  if ((!install_now)) && [[ -t 0 && -t 1 ]]; then
    read -r -p '[build] Install these packages now? [y/N] ' answer
    [[ "$answer" =~ ^[Yy]$ ]] && install_now=1
  fi
  if ((!install_now)); then
    die "dependencies were not installed (rerun with --install-deps to authorize it)"
  fi

  run "${install_command[@]}"
  check_host_requirements
  ((${#MISSING_REQUIREMENTS[@]} == 0)) ||
    die "requirements still missing after package installation: ${MISSING_REQUIREMENTS[*]}"
}

check_host_requirements
offer_dependency_install
info "compiler: $CLANG_CXX (Clang $CLANG_MAJOR)"
info "CMake: $(cmake --version | sed -n '1p')"

find_xex() {
  local candidate=""
  local -a matches=()
  for candidate in "$ROOT_DIR/game/Default.xex" "$ROOT_DIR/game/default.xex" "$ROOT_DIR/game/DEFAULT.XEX"; do
    [[ -f "$candidate" ]] && matches+=("$candidate")
  done
  if ((${#matches[@]} == 0)) && [[ -d "$ROOT_DIR/game" ]]; then
    while IFS= read -r -d '' candidate; do
      [[ "${candidate##*/}" == [Dd][Ee][Ff][Aa][Uu][Ll][Tt].[Xx][Ee][Xx] ]] && matches+=("$candidate")
    done < <(find "$ROOT_DIR/game" -maxdepth 1 -type f -print0)
  fi
  ((${#matches[@]} > 0)) || die "missing game/Default.xex (case-insensitive check)"
  ((${#matches[@]} == 1)) || die "multiple Default.xex case variants exist; keep only one"
  printf '%s\n' "${matches[0]}"
}

XEX_PATH="$(find_xex)"
readonly XEX_PATH
[[ "$XEX_PATH" == "$ROOT_DIR/game/Default.xex" ]] ||
  die "the Cars manifest requires the exact Linux path game/Default.xex"
info "XEX: ${XEX_PATH#$ROOT_DIR/}"
XEX_SHA256="$(sha256sum "$XEX_PATH" | awk '{print $1}')"
[[ "$XEX_SHA256" == "$EXPECTED_XEX_SHA256" ]] ||
  die "XEX differs from the statically generated Cars image ($XEX_SHA256)"

[[ -f "$PROJECT_DIR/CMakeLists.txt" ]] ||
  die "recomp/CMakeLists.txt is missing; restore/initialize the Cars scaffold first"
[[ -f "$PROJECT_DIR/CMakePresets.json" ]] || die "recomp/CMakePresets.json is missing"
[[ -f "$PROJECT_DIR/cars_x360_manifest.toml" ]] || die "Cars ReXGlue manifest is missing"

if [[ -e "$ROOT_DIR/.git" && -f "$ROOT_DIR/.gitmodules" ]]; then
  if ((CHECK_ONLY)); then
    info "project submodules: declared (initialization skipped by --check)"
  else
    info "initializing project submodules"
    run git -C "$ROOT_DIR" submodule update --init --recursive
  fi
else
  info "project submodules: none (this directory has no Git metadata/submodules)"
fi

package_version() {
  local config_file="$1"
  sed -nE 's/^[[:space:]]*set\(REXGLUE_VERSION_STRING[[:space:]]+"([^"]+)"\).*/\1/p' \
    "$config_file" | head -n 1
}

prefix_from_config() {
  local config_dir="$1"
  (cd -- "$config_dir/../../.." && pwd -P)
}

config_from_prefix() {
  local prefix="$1"
  local candidate=""
  for candidate in \
    "$prefix/lib/cmake/rexglue" \
    "$prefix/lib64/cmake/rexglue" \
    "$prefix/share/rexglue/cmake"; do
    if [[ -f "$candidate/rexglueConfig.cmake" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

SDK_CONFIG_DIR=""
SDK_PREFIX=""
SDK_VERSION=""

accept_config() {
  local config_dir="$1"
  local version=""
  [[ -f "$config_dir/rexglueConfig.cmake" ]] || return 1
  version="$(package_version "$config_dir/rexglueConfig.cmake")"
  [[ "$version" == "$REXGLUE_VERSION_PREFIX"* ]] || return 1
  SDK_CONFIG_DIR="$(cd -- "$config_dir" && pwd -P)"
  SDK_PREFIX="$(prefix_from_config "$SDK_CONFIG_DIR")"
  SDK_VERSION="$version"
}

discover_installed_sdk() {
  local cache_config=""
  local candidate=""
  local cli_path=""
  local cli_prefix=""
  local registry_file=""
  local registry_prefix=""

  if [[ -n "$SDK_PREFIX_OVERRIDE" ]]; then
    SDK_PREFIX_OVERRIDE="$(cd -- "$SDK_PREFIX_OVERRIDE" 2>/dev/null && pwd -P)" ||
      die "SDK prefix does not exist: $SDK_PREFIX_OVERRIDE"
    candidate="$(config_from_prefix "$SDK_PREFIX_OVERRIDE" || true)"
    [[ -n "$candidate" ]] || die "no rexglueConfig.cmake under $SDK_PREFIX_OVERRIDE"
    accept_config "$candidate" ||
      die "ReXGlue package at $SDK_PREFIX_OVERRIDE is not version $REXGLUE_VERSION_PREFIX*"
    return 0
  fi

  if [[ -f "$BUILD_DIR/CMakeCache.txt" ]]; then
    cache_config="$(sed -n 's/^rexglue_DIR:[^=]*=//p' "$BUILD_DIR/CMakeCache.txt" | head -n 1)"
    if [[ -n "$cache_config" ]] && accept_config "$cache_config"; then
      return 0
    fi
  fi

  candidate="$(config_from_prefix "$ROOT_DIR/.deps/rexglue-sdk/out/install/$SDK_PRESET" || true)"
  if [[ -n "$candidate" ]] && accept_config "$candidate"; then
    return 0
  fi

  if [[ -n "${HOME:-}" && -d "$HOME/.cmake/packages/rexglue" ]]; then
    while IFS= read -r -d '' registry_file; do
      registry_prefix="$(sed -n '1p' "$registry_file")"
      candidate="$(config_from_prefix "$registry_prefix" || true)"
      if [[ -n "$candidate" ]] && accept_config "$candidate"; then
        return 0
      fi
    done < <(find "$HOME/.cmake/packages/rexglue" -maxdepth 1 -type f -print0 | sort -z)
  fi

  cli_path="$(command -v rexglue 2>/dev/null || true)"
  if [[ -n "$cli_path" ]]; then
    cli_path="$(readlink -f "$cli_path" 2>/dev/null || printf '%s' "$cli_path")"
    cli_prefix="$(cd -- "$(dirname -- "$cli_path")/.." && pwd -P)"
    candidate="$(config_from_prefix "$cli_prefix" || true)"
    if [[ -n "$candidate" ]] && accept_config "$candidate"; then
      return 0
    fi
  fi

  for candidate in /usr/local /usr; do
    candidate="$(config_from_prefix "$candidate" || true)"
    if [[ -n "$candidate" ]] && accept_config "$candidate"; then
      return 0
    fi
  done
  return 1
}

build_sdk_from_source() {
  local source_dir="$1"
  local install_prefix="$source_dir/out/install/$SDK_PRESET"

  [[ -f "$source_dir/CMakeLists.txt" && -f "$source_dir/CMakePresets.json" ]] ||
    die "not a ReXGlue SDK source tree: $source_dir"
  if [[ -e "$source_dir/.git" ]]; then
    info "initializing ReXGlue SDK submodules"
    run git -C "$source_dir" submodule update --init --recursive
  fi
  info "configuring ReXGlue SDK source: $source_dir"
  run cmake --preset "$SDK_PRESET" \
    -DCMAKE_C_COMPILER="$CLANG_C" \
    -DCMAKE_CXX_COMPILER="$CLANG_CXX" \
    -S "$source_dir"
  info "building and installing ReXGlue SDK"
  run cmake --build "$source_dir/out/build/$SDK_PRESET" --target install --parallel "$JOBS"
  SDK_PREFIX_OVERRIDE="$install_prefix"
}

if [[ -n "$SDK_SOURCE_OVERRIDE" ]]; then
  SDK_SOURCE_OVERRIDE="$(cd -- "$SDK_SOURCE_OVERRIDE" 2>/dev/null && pwd -P)" ||
    die "SDK source path does not exist: $SDK_SOURCE_OVERRIDE"
  build_sdk_from_source "$SDK_SOURCE_OVERRIDE"
elif ! discover_installed_sdk; then
  SDK_SOURCE_OVERRIDE="$ROOT_DIR/.deps/rexglue-sdk"
  if [[ ! -d "$SDK_SOURCE_OVERRIDE" ]]; then
    if ((!BOOTSTRAP_SDK)) && [[ -t 0 && -t 1 ]]; then
      read -r -p '[build] No ReXGlue 0.10 package found. Clone/build the pinned SDK now? [y/N] ' answer
      [[ "$answer" =~ ^[Yy]$ ]] && BOOTSTRAP_SDK=1
    fi
    if ((!BOOTSTRAP_SDK)); then
      die "ReXGlue 0.10 SDK not found; use --sdk-prefix, --sdk-source, or --bootstrap-sdk"
    fi
    info "cloning pinned ReXGlue SDK commit $REXGLUE_BOOTSTRAP_COMMIT"
    run git clone --recursive "$REXGLUE_REPOSITORY" "$SDK_SOURCE_OVERRIDE"
    run git -C "$SDK_SOURCE_OVERRIDE" checkout --detach "$REXGLUE_BOOTSTRAP_COMMIT"
  elif ((!BOOTSTRAP_SDK)); then
    die "local SDK source exists but is not installed; rerun with --bootstrap-sdk or --sdk-source"
  elif [[ -e "$SDK_SOURCE_OVERRIDE/.git" ]]; then
    SDK_SOURCE_HEAD="$(git -C "$SDK_SOURCE_OVERRIDE" rev-parse HEAD)"
    [[ "$SDK_SOURCE_HEAD" == "$REXGLUE_BOOTSTRAP_COMMIT" ]] ||
      die "project-local SDK is at $SDK_SOURCE_HEAD; expected pinned commit $REXGLUE_BOOTSTRAP_COMMIT"
  fi
  build_sdk_from_source "$SDK_SOURCE_OVERRIDE"
fi

discover_installed_sdk || die "unable to locate the installed ReXGlue package after SDK setup"
readonly SDK_CONFIG_DIR SDK_PREFIX SDK_VERSION
info "ReXGlue package: $SDK_VERSION"
info "ReXGlue prefix: $SDK_PREFIX"
info "CMake package: $SDK_CONFIG_DIR"

REXGLUE_CLI="$SDK_PREFIX/bin/rexglue"
[[ -x "$REXGLUE_CLI" ]] ||
  die "ReXGlue CLI is absent from the selected package prefix: $SDK_PREFIX"
CLI_VERSION="$($REXGLUE_CLI --version 2>/dev/null | sed -n '1p')"
[[ "$CLI_VERSION" == "$SDK_VERSION" ]] ||
  die "ReXGlue CLI/package mismatch: CLI reports '$CLI_VERSION', package is '$SDK_VERSION'"
info "ReXGlue CLI: $REXGLUE_CLI ($CLI_VERSION)"

if ((CHECK_ONLY)); then
  info "environment check passed; no configure/build was performed"
  exit 0
fi

# Run stamp-aware codegen before configure. On a clean tree CMake must see the
# generated translation units during its first configure pass.
run "$REXGLUE_CLI" codegen "$PROJECT_DIR/cars_x360_manifest.toml"

mapfile -t AVAILABLE_PRESETS < <(
  cmake --list-presets -S "$PROJECT_DIR" 2>/dev/null |
    sed -nE 's/^[[:space:]]*"([^"]+)".*/\1/p'
)
if ! printf '%s\n' "${AVAILABLE_PRESETS[@]}" | grep -Fxq "$PROJECT_PRESET"; then
  die "CMake preset '$PROJECT_PRESET' is not defined in recomp/CMakePresets.json"
fi

declare -a configure_command=(
  cmake --preset "$PROJECT_PRESET"
  -Drexglue_DIR:PATH="$SDK_CONFIG_DIR"
  -DCMAKE_PREFIX_PATH:PATH="$SDK_PREFIX"
  -DCMAKE_C_COMPILER:FILEPATH="$CLANG_C"
  -DCMAKE_CXX_COMPILER:FILEPATH="$CLANG_CXX"
  -S "$PROJECT_DIR"
)
if ((CLEAN)); then
  configure_command+=(--fresh)
fi
run "${configure_command[@]}"

declare -a build_command=(cmake --build "$BUILD_DIR" --parallel "$JOBS")
if ((CLEAN)); then
  build_command+=(--clean-first)
fi
run "${build_command[@]}"

BINARY_PATH="$BUILD_DIR/$TARGET_NAME"

# ReXGlue 0.10 ships the runtime and Xenos backend as SDK libraries.
# The Cars target only builds the native executable, so resolve the shared
# runtime/plugin from the selected SDK and stage them beside the executable.
find_sdk_library() {
  local library_name="$1"
  local candidate=""
  for candidate in \
    "$SDK_PREFIX/lib/$library_name" \
    "$SDK_PREFIX/lib64/$library_name"; do
    if [[ -f "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  find "$SDK_PREFIX" -type f -name "$library_name" -print -quit 2>/dev/null
}

case "$BUILD_KIND" in
  debug)
    GPU_PLUGIN_NAME="librexgpu-xenosd.so"
    ;;
  relwithdebinfo)
    GPU_PLUGIN_NAME="librexgpu-xenosrd.so"
    ;;
  release)
    GPU_PLUGIN_NAME="librexgpu-xenos.so"
    ;;
  *)
    die "unsupported build kind while selecting Xenos plugin: $BUILD_KIND"
    ;;
esac

RUNTIME_PATH="$(find_sdk_library librexruntime.so || true)"
PLUGIN_PATH="$(find_sdk_library "$GPU_PLUGIN_NAME" || true)"
[[ -x "$BINARY_PATH" ]] || die "build completed without executable: $BINARY_PATH"
[[ -n "$RUNTIME_PATH" && -f "$RUNTIME_PATH" ]] ||
  die "selected SDK has no librexruntime.so: $SDK_PREFIX"
[[ -n "$PLUGIN_PATH" && -f "$PLUGIN_PATH" ]] ||
  die "selected SDK has no $GPU_PLUGIN_NAME for $BUILD_KIND: $SDK_PREFIX"
info "ReXGlue runtime: $RUNTIME_PATH"
info "Xenos plugin ($BUILD_KIND): $PLUGIN_PATH"

mkdir -p -- "$STAGE_DIR"
run install -m 0755 "$BINARY_PATH" "$STAGE_DIR/$TARGET_NAME"
run install -m 0755 "$PLUGIN_PATH" "$STAGE_DIR/$GPU_PLUGIN_NAME"
run install -m 0755 "$RUNTIME_PATH" "$STAGE_DIR/librexruntime.so"
if [[ -L "$PROJECT_DIR/out/stage/current" || ! -e "$PROJECT_DIR/out/stage/current" ]]; then
  run ln -sfn "$PROJECT_PRESET" "$PROJECT_DIR/out/stage/current"
else
  warn "recomp/out/stage/current exists and is not a symlink; leaving it unchanged"
fi

if command -v ldd >/dev/null 2>&1; then
  if LD_LIBRARY_PATH="$STAGE_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    ldd "$STAGE_DIR/$TARGET_NAME" | grep -q 'not found'; then
    die "staged executable still has unresolved shared libraries"
  fi
fi

printf '\n'
info "build successful"
info "build executable: $BINARY_PATH"
info "self-contained ReXGlue stage: $STAGE_DIR/$TARGET_NAME"
info "launch from the repository root with: ./run.sh"
