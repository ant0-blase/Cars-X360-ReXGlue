#!/usr/bin/env bash
set -Eeuo pipefail

readonly ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TIMEOUT_SECONDS=20
DRY_RUN=0
declare -a RUN_ARGS=()

usage() {
  cat <<'EOF'
Usage: ./test-boot.sh [options] [-- run.sh options]

  --timeout SECONDS   Maximum smoke-test duration (default: 20)
  --dry-run           Resolve the launch without starting Cars
  -h, --help          Show this help

Common run.sh options such as --debug, --game-root and --binary may follow --.
A timeout is considered a successful bounded smoke test; an early crash is not.
Runtime and console output are preserved under logs/.
EOF
}

info() {
  printf '[test-boot] %s\n' "$*"
}

die() {
  printf '[test-boot] ERROR: %s\n' "$*" >&2
  exit 1
}

while (($#)); do
  case "$1" in
    --timeout)
      [[ -n "${2:-}" ]] || die "--timeout requires a value"
      TIMEOUT_SECONDS="$2"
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
      RUN_ARGS=("$@")
      break
      ;;
    *)
      die "unknown option '$1' (put run.sh options after --)"
      ;;
  esac
  shift
done

[[ "$TIMEOUT_SECONDS" =~ ^[1-9][0-9]*([.][0-9]+)?$ ]] ||
  die "--timeout must be a positive number"
command -v timeout >/dev/null 2>&1 || die "GNU timeout is required"

if ((DRY_RUN)); then
  info "timeout: ${TIMEOUT_SECONDS}s"
  exec "$ROOT_DIR/run.sh" --dry-run "${RUN_ARGS[@]}"
fi

mkdir -p -- "$ROOT_DIR/logs"
RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"
RUNTIME_LOG="$ROOT_DIR/logs/test-boot-$RUN_ID.runtime.log"
CONSOLE_LOG="$ROOT_DIR/logs/test-boot-$RUN_ID.console.log"
CAPTURE_LOG="$ROOT_DIR/logs/test-boot-$RUN_ID.log"

info "running Cars for at most ${TIMEOUT_SECONDS}s"
set +e
timeout --foreground --signal=TERM --kill-after=5s "${TIMEOUT_SECONDS}s" \
  "$ROOT_DIR/run.sh" --log-file "$RUNTIME_LOG" "${RUN_ARGS[@]}" \
  >"$CONSOLE_LOG" 2>&1
STATUS=$?
set -e

{
  printf 'Cars bounded boot test\n'
  printf 'exit_status=%s\n' "$STATUS"
  printf 'timeout_seconds=%s\n\n' "$TIMEOUT_SECONDS"
  printf '%s\n' '--- console ---'
  sed -n '1,$p' "$CONSOLE_LOG"
  printf '\n%s\n' '--- ReXGlue runtime log ---'
  if [[ -f "$RUNTIME_LOG" ]]; then
    sed -n '1,$p' "$RUNTIME_LOG"
  else
    printf '(runtime log was not created)\n'
  fi
} >"$CAPTURE_LOG"
ln -sfn "$CAPTURE_LOG" "$ROOT_DIR/logs/test-boot-latest.log"

milestone() {
  local label="$1"
  local pattern="$2"
  if grep -Eiq "$pattern" "$CAPTURE_LOG"; then
    printf '[test-boot] %-24s yes\n' "$label"
    return 0
  else
    printf '[test-boot] %-24s no\n' "$label"
    return 1
  fi
}

MISSING_CORE=0
milestone 'XEX loaded' 'Loading XEX image' || MISSING_CORE=1
milestone 'GPU initialized' 'GPU system initialized' || MISSING_CORE=1
milestone 'guest draw/render target' 'render target|draw usage|graphics pipeline state' || true
milestone 'guest present' 'PRESENT:|FIRST (GUEST )?PRESENT' || MISSING_CORE=1
milestone 'SDL input initialized' 'SDL input driver initialized successfully' || true
milestone 'SDL controller event' 'OnControllerDeviceAdded|controller connected|gamepad (added|connected)|player[ =]+0' || true
milestone 'visible frame captured' 'FIRST VISIBLE (GUEST )?FRAME: non_black=[1-9][0-9]*/|visible frame.*(confirmed|yes)' || true

if grep -Eiq 'Call to invalid or unregistered function|\[FATAL\]|fatal error' "$CAPTURE_LOG"; then
  warn_line="$(grep -Ei 'Call to invalid or unregistered function|\[FATAL\]|fatal error' "$CAPTURE_LOG" | tail -n 1)"
  printf '[test-boot] blocker: %s\n' "$warn_line" >&2
  die "fatal runtime diagnostic detected"
fi

info "combined capture: $CAPTURE_LOG"
info "runtime log: $RUNTIME_LOG"
info "latest capture: $ROOT_DIR/logs/test-boot-latest.log"

if ((MISSING_CORE)); then
  die "core boot milestones were not observed"
fi

case "$STATUS" in
  0)
    info "process exited normally before the timeout"
    exit 0
    ;;
  124)
    info "timeout reached as planned; process was stopped cleanly"
    exit 0
    ;;
  *)
    die "Cars exited before the timeout with status $STATUS"
    ;;
esac
