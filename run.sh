#!/usr/bin/env bash
set -Eeuo pipefail

readonly ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly TARGET_NAME="cars_x360"

DEBUG_LOGGING=0
USE_GDB=0
DRY_RUN=0
BINARY_OVERRIDE="${CARS_BINARY:-}"
GAME_ROOT="${CARS_GAME_ROOT:-$ROOT_DIR/game}"
LOG_FILE="${CARS_LOG_FILE:-}"
declare -a GUEST_ARGS=()

usage() {
  cat <<'EOF'
Usage: ./run.sh [options] [-- ReXGlue options]

  --debug             Enable ReXGlue debug logging
  --gdb               Launch the selected executable under gdb
  --binary PATH       Use this Cars executable
  --game-root PATH    Use this legally extracted Cars game directory
  --log-file PATH     Write the runtime log here (default: timestamped in logs/)
  --dry-run           Resolve and print the launch without executing it
  -h, --help          Show this help

Environment equivalents: CARS_BINARY, CARS_GAME_ROOT, CARS_LOG_FILE.
Arguments after -- are passed verbatim to the ReXGlue runtime.
EOF
}

info() {
  printf '[run] %s\n' "$*"
}

warn() {
  printf '[run] WARNING: %s\n' "$*" >&2
}

die() {
  printf '[run] ERROR: %s\n' "$*" >&2
  exit 1
}

print_command() {
  printf '[run] +'
  printf ' %q' "$@"
  printf '\n'
}

require_value() {
  local option="$1"
  local value="${2:-}"
  [[ -n "$value" ]] || die "$option requires a value"
}

while (($#)); do
  case "$1" in
    --debug)
      DEBUG_LOGGING=1
      ;;
    --gdb)
      USE_GDB=1
      ;;
    --binary)
      require_value "$1" "${2:-}"
      BINARY_OVERRIDE="$2"
      shift
      ;;
    --game-root)
      require_value "$1" "${2:-}"
      GAME_ROOT="$2"
      shift
      ;;
    --log-file)
      require_value "$1" "${2:-}"
      LOG_FILE="$2"
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      GUEST_ARGS=("$@")
      break
      ;;
    *)
      die "unknown option '$1' (put ReXGlue options after --)"
      ;;
  esac
  shift
done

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

resolve_existing_file() {
  local path="$1"
  [[ -f "$path" ]] || return 1
  (cd -- "$(dirname -- "$path")" && printf '%s/%s\n' "$(pwd -P)" "$(basename -- "$path")")
}

find_binary() {
  local candidate=""
  local -a candidates=()

  if [[ -n "$BINARY_OVERRIDE" ]]; then
    candidate="$(resolve_existing_file "$BINARY_OVERRIDE" || true)"
    [[ -n "$candidate" && -x "$candidate" ]] || die "Cars executable is not runnable: $BINARY_OVERRIDE"
    printf '%s\n' "$candidate"
    return 0
  fi

  candidates=(
    "$ROOT_DIR/recomp/out/stage/current/$TARGET_NAME"
    "$ROOT_DIR/recomp/out/stage/linux-$HOST_ARCH-relwithdebinfo/$TARGET_NAME"
    "$ROOT_DIR/recomp/out/stage/linux-$HOST_ARCH-debug/$TARGET_NAME"
    "$ROOT_DIR/recomp/out/stage/linux-$HOST_ARCH-release/$TARGET_NAME"
    "$ROOT_DIR/recomp/out/build/linux-$HOST_ARCH-relwithdebinfo/$TARGET_NAME"
    "$ROOT_DIR/recomp/out/build/linux-$HOST_ARCH-debug/$TARGET_NAME"
    "$ROOT_DIR/recomp/out/build/linux-$HOST_ARCH-release/$TARGET_NAME"
  )
  for candidate in "${candidates[@]}"; do
    if [[ -x "$candidate" ]]; then
      resolve_existing_file "$candidate"
      return 0
    fi
  done
  die "no Cars executable found; run ./build.sh first or pass --binary"
}

find_xex() {
  local game_root="$1"
  local candidate=""
  local -a matches=()
  for candidate in "$game_root/Default.xex" "$game_root/default.xex" "$game_root/DEFAULT.XEX"; do
    [[ -f "$candidate" ]] && matches+=("$candidate")
  done
  if ((${#matches[@]} == 0)); then
    while IFS= read -r -d '' candidate; do
      [[ "${candidate##*/}" == [Dd][Ee][Ff][Aa][Uu][Ll][Tt].[Xx][Ee][Xx] ]] && matches+=("$candidate")
    done < <(find "$game_root" -maxdepth 1 -type f -print0)
  fi
  ((${#matches[@]} > 0)) || die "no Default.xex found in $game_root"
  ((${#matches[@]} == 1)) || die "multiple Default.xex case variants exist in $game_root"
  printf '%s\n' "${matches[0]}"
}

if [[ ! -d "$GAME_ROOT" ]]; then
  die "game data root does not exist: $GAME_ROOT"
fi
GAME_ROOT="$(cd -- "$GAME_ROOT" && pwd -P)"
readonly GAME_ROOT
XEX_PATH="$(find_xex "$GAME_ROOT")"
readonly XEX_PATH
[[ "$XEX_PATH" == "$GAME_ROOT/Default.xex" ]] ||
  die "the compiled Cars hook requires the exact Linux filename Default.xex"
command -v sha256sum >/dev/null 2>&1 ||
  die "missing host dependency: sha256sum"
XEX_SHA256="$(sha256sum "$XEX_PATH" | awk '{print $1}')"
[[ "$XEX_SHA256" == "558372f9c68334cec6ed29a4416163eec896d5c7e6fe4cb93d2079a8f9cdd716" ]] ||
  die "XEX differs from the statically generated Cars image ($XEX_SHA256)"

for asset_dir in AppStart Audio Res Shaders; do
  [[ -d "$GAME_ROOT/$asset_dir" ]] || die "incomplete game root: missing '$asset_dir/'"
done
if [[ ! -f "$GAME_ROOT/CARS.XBR" ]]; then
  warn "CARS.XBR is absent; current boot traces show the guest requesting D:\\CARS.XBR"
fi
if [[ ! -f "$GAME_ROOT/Res/AppStart/GameInit_1.x360.res" ]]; then
  warn "Res/AppStart/GameInit_1.x360.res is absent and is requested during boot"
fi

BINARY_PATH="$(find_binary)"
readonly BINARY_PATH
BINARY_DIR="$(dirname -- "$BINARY_PATH")"
readonly BINARY_DIR
case "$BINARY_DIR" in
  *linux-*-debug)
    GPU_PLUGIN_NAME="librexgpu-xenosd.so"
    ;;
  *linux-*-relwithdebinfo)
    GPU_PLUGIN_NAME="librexgpu-xenosrd.so"
    ;;
  *)
    GPU_PLUGIN_NAME="librexgpu-xenos.so"
    ;;
esac
PLUGIN_PATH="$BINARY_DIR/$GPU_PLUGIN_NAME"
[[ -f "$PLUGIN_PATH" ]] ||
  die "Xenos GPU plugin is not colocated with the executable: $PLUGIN_PATH"

declare -a LIBRARY_DIRS=("$BINARY_DIR")
if [[ ! -f "$BINARY_DIR/librexruntime.so" ]]; then
  CACHE_FILE="$BINARY_DIR/CMakeCache.txt"
  [[ -f "$CACHE_FILE" ]] ||
    die "librexruntime.so is not colocated and the binary has no CMakeCache.txt"
  REXGLUE_CONFIG_DIR="$(sed -n 's/^rexglue_DIR:[^=]*=//p' "$CACHE_FILE" | head -n 1)"
  [[ -f "$REXGLUE_CONFIG_DIR/rexglueConfig.cmake" ]] ||
    die "build cache has no usable rexglue_DIR: $CACHE_FILE"
  REXGLUE_VERSION="$(sed -nE 's/^[[:space:]]*set\(REXGLUE_VERSION_STRING[[:space:]]+"([^"]+)"\).*/\1/p' \
    "$REXGLUE_CONFIG_DIR/rexglueConfig.cmake" | head -n 1)"
  [[ "$REXGLUE_VERSION" == "0.10.0-dev.g398e2ba" ]] ||
    die "build/runtime SDK mismatch: cache uses '$REXGLUE_VERSION'"
  REXGLUE_PREFIX="$(cd -- "$REXGLUE_CONFIG_DIR/../../.." && pwd -P)"
  [[ -d "$REXGLUE_PREFIX/lib" ]] && LIBRARY_DIRS+=("$REXGLUE_PREFIX/lib")
  [[ -d "$REXGLUE_PREFIX/lib64" ]] && LIBRARY_DIRS+=("$REXGLUE_PREFIX/lib64")
fi

RUNTIME_LIBRARY_PATH="$(IFS=:; printf '%s' "${LIBRARY_DIRS[*]}")"
if [[ -n "${LD_LIBRARY_PATH:-}" ]]; then
  RUNTIME_LIBRARY_PATH="$RUNTIME_LIBRARY_PATH:$LD_LIBRARY_PATH"
fi
export LD_LIBRARY_PATH="$RUNTIME_LIBRARY_PATH"
if [[ ! -v CARS_CAPTURE_FIRST_FRAME ]]; then
  export CARS_CAPTURE_FIRST_FRAME="$ROOT_DIR/logs/first-guest-frame.ppm"
else
  export CARS_CAPTURE_FIRST_FRAME
fi

if command -v ldd >/dev/null 2>&1 && ldd "$BINARY_PATH" | grep -q 'not found'; then
  ldd "$BINARY_PATH" >&2 || true
  die "the Cars executable has unresolved shared libraries"
fi

if [[ -z "$LOG_FILE" ]]; then
  LOG_FILE="$ROOT_DIR/logs/cars-$(date +%Y%m%d-%H%M%S)-$$.log"
elif [[ "$LOG_FILE" != /* ]]; then
  LOG_FILE="$ROOT_DIR/$LOG_FILE"
fi
LOG_DIR="$(dirname -- "$LOG_FILE")"
LATEST_LOG="$ROOT_DIR/logs/latest.log"

declare -a RUNTIME_ARGS=(
  "--game_data_root=$GAME_ROOT"
  "--gpu_plugin=xenos"
  "--render_target_path_vulkan=fbo" 
  "--readback_resolve=none"
  "--readback_memexport=false"
  "--occlusion_query_enable=false"
  "--execute_unclipped_draw_vs_on_cpu=true"
  "--input_backend=sdl"
  "--log_file=$LOG_FILE"
)
if ((DEBUG_LOGGING)); then
  RUNTIME_ARGS+=("--log_level=debug")
fi
RUNTIME_ARGS+=("${GUEST_ARGS[@]}")

declare -a LAUNCH_COMMAND=("$BINARY_PATH" "${RUNTIME_ARGS[@]}")
if ((USE_GDB)); then
  command -v gdb >/dev/null 2>&1 || die "--gdb requested but gdb is not installed"
  LAUNCH_COMMAND=(gdb --args "${LAUNCH_COMMAND[@]}")
fi

info "executable: $BINARY_PATH"
info "game root: $GAME_ROOT"
info "XEX: ${XEX_PATH#$GAME_ROOT/}"
info "GPU plugin: $PLUGIN_PATH"
info "log: $LOG_FILE"
info "first guest frame capture: ${CARS_CAPTURE_FIRST_FRAME:-disabled by caller}"
info "LD_LIBRARY_PATH: $LD_LIBRARY_PATH"
print_command "${LAUNCH_COMMAND[@]}"

if ((DRY_RUN)); then
  info "dry run complete; nothing was launched"
  exit 0
fi

mkdir -p -- "$LOG_DIR" "$ROOT_DIR/logs"
: >"$LOG_FILE"
if [[ "$LOG_FILE" != "$LATEST_LOG" ]]; then
  ln -sfn "$LOG_FILE" "$LATEST_LOG"
fi

cd -- "$BINARY_DIR"
exec "${LAUNCH_COMMAND[@]}"
