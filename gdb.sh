#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TARGET_NAME="cars_x360"
GAME_ROOT="${CARS_GAME_ROOT:-$ROOT_DIR/game}"

mkdir -p "$ROOT_DIR/logs"

case "$(uname -m)" in
    x86_64|amd64) HOST_ARCH="amd64" ;;
    aarch64|arm64) HOST_ARCH="arm64" ;;
    *)
        echo "[gdb] Unsupported architecture: $(uname -m)" >&2
        exit 1
        ;;
esac

# ------------------------------------------------------------
# Find exact same Cars binary as run.sh
# ------------------------------------------------------------

CANDIDATES=(
    "$ROOT_DIR/recomp/out/stage/current/$TARGET_NAME"
    "$ROOT_DIR/recomp/out/stage/linux-$HOST_ARCH-relwithdebinfo/$TARGET_NAME"
    "$ROOT_DIR/recomp/out/stage/linux-$HOST_ARCH-debug/$TARGET_NAME"
    "$ROOT_DIR/recomp/out/stage/linux-$HOST_ARCH-release/$TARGET_NAME"
    "$ROOT_DIR/recomp/out/build/linux-$HOST_ARCH-relwithdebinfo/$TARGET_NAME"
    "$ROOT_DIR/recomp/out/build/linux-$HOST_ARCH-debug/$TARGET_NAME"
    "$ROOT_DIR/recomp/out/build/linux-$HOST_ARCH-release/$TARGET_NAME"
)

BINARY=""

for candidate in "${CANDIDATES[@]}"; do
    if [[ -x "$candidate" ]]; then
        BINARY="$(realpath "$candidate")"
        break
    fi
done

if [[ -z "$BINARY" ]]; then
    echo "[gdb] ERROR: Cars executable not found."
    echo "[gdb] Run ./build.sh first."
    exit 1
fi

BINARY_DIR="$(dirname "$BINARY")"

# ------------------------------------------------------------
# Same runtime libraries as run.sh
# ------------------------------------------------------------

LIBRARY_DIRS=("$BINARY_DIR")

if [[ ! -f "$BINARY_DIR/librexruntime.so" ]]; then
    CACHE_FILE="$BINARY_DIR/CMakeCache.txt"

    if [[ -f "$CACHE_FILE" ]]; then
        REXGLUE_CONFIG_DIR="$(
            sed -n 's/^rexglue_DIR:[^=]*=//p' "$CACHE_FILE" |
            head -n1
        )"

        if [[ -n "$REXGLUE_CONFIG_DIR" ]] &&
           [[ -f "$REXGLUE_CONFIG_DIR/rexglueConfig.cmake" ]]; then

            REXGLUE_PREFIX="$(
                cd -- "$REXGLUE_CONFIG_DIR/../../.." &&
                pwd -P
            )"

            [[ -d "$REXGLUE_PREFIX/lib" ]] &&
                LIBRARY_DIRS+=("$REXGLUE_PREFIX/lib")

            [[ -d "$REXGLUE_PREFIX/lib64" ]] &&
                LIBRARY_DIRS+=("$REXGLUE_PREFIX/lib64")
        fi
    fi
fi

LD_PATH="$(IFS=:; printf '%s' "${LIBRARY_DIRS[*]}")"

if [[ -n "${LD_LIBRARY_PATH:-}" ]]; then
    LD_PATH="$LD_PATH:$LD_LIBRARY_PATH"
fi

export LD_LIBRARY_PATH="$LD_PATH"

export CARS_CAPTURE_FIRST_FRAME="${CARS_CAPTURE_FIRST_FRAME:-$ROOT_DIR/logs/gdb-first-guest-frame.ppm}"

# ------------------------------------------------------------
# GDB commands
# ------------------------------------------------------------

GDB_COMMANDS="$ROOT_DIR/gdb-invalid-func.gdb"
GDB_LOG="$ROOT_DIR/logs/gdb-invalid-function.log"
RUNTIME_LOG="$ROOT_DIR/logs/gdb-invalid-runtime.log"

rm -f "$GDB_LOG"

cat > "$GDB_COMMANDS" <<GDB
set pagination off
set confirm off
set breakpoint pending on

set logging file $GDB_LOG
set logging overwrite on
set logging enabled on

# Same behaviour as Saw 2:
# ReXGlue handles these internally.
handle SIGSEGV nostop noprint pass
handle SIGPIPE nostop noprint pass
handle SIGUSR1 nostop noprint pass
handle SIGUSR2 nostop noprint pass

break rex::runtime::InvalidFunctionTrap

commands
silent

echo \n
echo ========================================\n
echo INVALID GUEST FUNCTION\n
echo ========================================\n

echo \nGuest target:\n
p/x ((PPCContext*)\$rdi)->last_indirect_target

echo \nGuest LR:\n
p/x ((PPCContext*)\$rdi)->lr

echo \nGuest CTR:\n
p/x ((PPCContext*)\$rdi)->ctr

echo \nHost backtrace:\n
bt

echo \n========================================\n
echo CAPTURE COMPLETE\n
echo ========================================\n

set logging enabled off
quit
end

run
GDB

# ------------------------------------------------------------
# Launch Cars under GDB
# ------------------------------------------------------------

echo "[gdb] executable: $BINARY"
echo "[gdb] game root:  $GAME_ROOT"
echo "[gdb] log:        $GDB_LOG"
echo

cd "$BINARY_DIR"

gdb -q \
    -x "$GDB_COMMANDS" \
    --args \
    "$BINARY" \
    "--game_data_root=$GAME_ROOT" \
    "--gpu_plugin=xenos" \
    "--input_backend=sdl" \
    "--log_file=$RUNTIME_LOG"

# ------------------------------------------------------------
# Extract missing target
# ------------------------------------------------------------

if [[ ! -f "$GDB_LOG" ]]; then
    echo "[gdb] ERROR: GDB log not created."
    exit 1
fi

TARGET="$(
    grep -A2 "Guest target:" "$GDB_LOG" |
    grep -oEi '0x[0-9a-f]+' |
    head -n1 || true
)"

if [[ -z "$TARGET" ]]; then
    echo "[gdb] No invalid guest function captured."
    exit 1
fi

# ------------------------------------------------------------
# Find the function size
# ------------------------------------------------------------

#
# Important:
# first try manifests / generated metadata for function boundaries.
#

SEARCH_ROOT="$ROOT_DIR/recomp"

RESULT="$(
python3 - "$TARGET" "$SEARCH_ROOT" <<'PY'
import os
import re
import sys

target = int(sys.argv[1], 16)
root = sys.argv[2]

addresses = set()

# Search generated C++ and metadata files for known guest addresses.
extensions = {
    ".cpp", ".cc", ".c", ".h", ".hpp",
    ".toml", ".txt", ".map", ".csv", ".json"
}

hex_re = re.compile(r'0x([0-9A-Fa-f]{8})')
sub_re = re.compile(r'(?:sub_|__imp__sub_)([0-9A-Fa-f]{8})')

for dirpath, _, filenames in os.walk(root):
    # Avoid scanning huge build dependency trees.
    parts = set(dirpath.split(os.sep))
    if ".git" in parts:
        continue

    for filename in filenames:
        ext = os.path.splitext(filename)[1].lower()
        if ext not in extensions:
            continue

        path = os.path.join(dirpath, filename)

        try:
            with open(path, "r", encoding="utf-8", errors="ignore") as f:
                text = f.read()
        except OSError:
            continue

        for value in hex_re.findall(text):
            addr = int(value, 16)

            # Cars executable address range only.
            if 0x82000000 <= addr < 0x83000000:
                addresses.add(addr)

        for value in sub_re.findall(text):
            addr = int(value, 16)

            if 0x82000000 <= addr < 0x83000000:
                addresses.add(addr)

higher = sorted(a for a in addresses if a > target)

print(f"ADDRESS=0x{target:08X}")

if not higher:
    print("NEXT=UNKNOWN")
    print("SIZE_HEX=UNKNOWN")
    print("SIZE_DEC=UNKNOWN")
    sys.exit(0)

next_addr = higher[0]
size = next_addr - target

print(f"NEXT=0x{next_addr:08X}")
print(f"SIZE_HEX=0x{size:X}")
print(f"SIZE_DEC={size}")
print(f"TOML=0x{target:08X} = {{ size = {size} }}")
PY
)"

echo
echo "========================================"
echo "       MISSING FUNCTION RESULT"
echo "========================================"
echo "$RESULT"
echo "========================================"
