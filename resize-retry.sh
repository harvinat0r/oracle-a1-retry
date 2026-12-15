#!/bin/bash
# Oracle Always Free A1 instance resize retry script (macOS)
# - Retries growing the existing instance to 4 OCPU / 24GB until capacity frees up
# - Oracle is expected to check capacity before rebooting: on "Out of host capacity" the instance keeps running
# - Keeps going through capacity errors, 429s and passing network / 5xx errors
# - Safety net, only for a resize this script started: if the instance then stays STOPPED, it is started
#   again, and if that does not work it is put back to the size it had before and started
# - An instance that is stopped for any other reason (for example by you) is left alone
# - Stops on success, on an error that retrying cannot fix, or when the instance is already 4 OCPU or more
# - Keeps the Mac awake while running (caffeinate)
# Usage: nohup ./resize-retry.sh [--name NAME] >/dev/null 2>&1 &   (log: ~/.oci/NAME/resize-retry.log)
# Needs: OCI CLI, jq (built into macOS 15+), ~/.oci/config
# Works with macOS's bash 3.2.

set -u

usage() {
    cat <<'EOF'
Usage: ./resize-retry.sh [options]

  -n, --name NAME   instance name, work folder ~/.oci/NAME (default a1-free)
  -h, --help        show this help

Environment (options win): A1_NAME, OCI_BIN, OCI_CLI_PROFILE, OCI_CLI_CONFIG_FILE
EOF
}

bad_usage() { echo "resize-retry.sh: $*" >&2; echo "Try --help." >&2; exit 2; }

NAME="${A1_NAME:-a1-free}"

while [ $# -gt 0 ]; do
    case "$1" in
        -n|--name)  [ $# -ge 2 ] || bad_usage "$1 needs a value"; NAME="$2"; shift 2 ;;
        --name=*)   NAME="${1#*=}"; shift ;;
        -h|--help)  usage; exit 0 ;;
        *)          bad_usage "unknown option: $1" ;;
    esac
done

case "$NAME" in ''|*[!A-Za-z0-9._-]*) bad_usage "name may only contain letters, digits, '.', '_' and '-': '$NAME'" ;; esac

CONFIG_FILE="${OCI_CLI_CONFIG_FILE:-$HOME/.oci/config}"
PROFILE="${OCI_CLI_PROFILE:-DEFAULT}"
WORK_DIR="$HOME/.oci/$NAME"
LOG_FILE="$WORK_DIR/resize-retry.log"
LOCK_DIR="$WORK_DIR/resize.lock"
PENDING_FILE="$WORK_DIR/RESIZE_PENDING"   # "<ocpus> <memGB>" before a resize this script started; gone once it settles
TARGET_OCPUS=4
CFG_TARGET='{"ocpus":4,"memoryInGBs":24}'
BASE_DELAY="${A1_BASE_DELAY:-120}"  # seconds between attempts
JITTER="${A1_JITTER:-30}"           # + random 0..30 seconds
MAX_BACKOFF=600                     # cap for 429 backoff
POLL="${A1_POLL:-20}"               # seconds between state checks while a resize settles
GRACE="${A1_GRACE:-120}"            # how long an accepted resize may show no sign of starting
STOPPED_CONFIRM=3                   # STOPPED on this many checks in a row = stuck (one STOPPED is normal mid-reboot)
SETTLE_MAX="${A1_SETTLE_MAX:-900}"  # warn if a resize has not settled after this long
TRANSIENT_NOTIFY=10                 # notify once after this many network / 5xx errors in a row

mkdir -p "$WORK_DIR" || { echo "cannot create $WORK_DIR" >&2; exit 1; }

log() {
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S')  $*"
    echo "$line"
    echo "$line" >> "$LOG_FILE"
}

notify() {
    command -v osascript >/dev/null 2>&1 || return 0
    osascript -e "display notification \"$1\" with title \"Oracle A1\" sound name \"Glass\"" >/dev/null 2>&1
}

die() {
    log "ERROR: $*"
    touch "$WORK_DIR/RESIZE_FAILED"
    notify "크기 변경 스크립트가 오류로 멈춤 (로그 확인)"
    exit 1
}

# ---------- find oci ----------
OCI="${OCI_BIN:-}"
if [ -z "$OCI" ]; then
    for c in "$(command -v oci 2>/dev/null)" "$HOME/bin/oci" "$HOME/lib/oracle-cli/bin/oci" \
             /opt/homebrew/bin/oci /usr/local/bin/oci; do
        if [ -n "$c" ] && [ -x "$c" ]; then OCI="$c"; break; fi
    done
fi

# ---------- preflight ----------
[ -n "$OCI" ] && [ -x "$OCI" ] || die "oci CLI not found (install it, or set OCI_BIN=/path/to/oci)"
command -v jq >/dev/null        || die "jq not found"
[ -f "$CONFIG_FILE" ]           || die "OCI config not found: $CONFIG_FILE"

# tenancy= of the profile the CLI will use (not just the first one in the file)
TENANCY="$(awk -v want="[$PROFILE]" '
    /^[[:space:]]*\[/ { line = $0; gsub(/[[:space:]]/, "", line); insec = (line == want); next }
    insec && /^[[:space:]]*tenancy[[:space:]]*=/ { sub(/^[^=]*=/, ""); gsub(/[[:space:]]/, ""); print; exit }
' "$CONFIG_FILE")"
[ -n "$TENANCY" ] || die "tenancy= not found in profile [$PROFILE] of $CONFIG_FILE"
C="$TENANCY"

# ---------- one copy at a time ----------
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    OLD_PID="$(cat "$LOCK_DIR/pid" 2>/dev/null)"
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        echo "resize-retry.sh is already running for '$NAME' (pid $OLD_PID). Not starting a second copy." >&2
        exit 1
    fi
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" || die "cannot create lock $LOCK_DIR"
fi
echo $$ > "$LOCK_DIR/pid"
ERR_FILE="$WORK_DIR/.oci-stderr-resize"
trap '[ -n "${SLEEP_PID:-}" ] && kill "$SLEEP_PID" 2>/dev/null; rm -rf "$LOCK_DIR" "$ERR_FILE"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Run oci once (--no-retry: this loop owns retries and pacing).
# Sets JSON (stdout only), OUT (stdout+stderr, for messages and error matching) and CODE.
oci_run() {
    JSON="$("$OCI" --no-retry "$@" 2>"$ERR_FILE")"
    CODE=$?
    OUT="$JSON
$(cat "$ERR_FILE")"
}

# Sort a failed call (reads OUT) into KIND: capacity | throttle | transient | fatal
# A service answer carries "status": N; anything without one is a client-side (network) failure.
classify() {
    if printf '%s' "$OUT" | grep -qi 'capacity'; then
        KIND=capacity
    elif printf '%s' "$OUT" | grep -qE '"status":[[:space:]]*[0-9]'; then
        if   printf '%s' "$OUT" | grep -qE '"status":[[:space:]]*429'; then KIND=throttle
        elif printf '%s' "$OUT" | grep -qE '"status":[[:space:]]*5[0-9][0-9]'; then KIND=transient
        else KIND=fatal; fi
    elif printf '%s' "$OUT" | grep -q 'TooManyRequests'; then
        KIND=throttle
    elif printf '%s' "$OUT" | grep -qiE 'timed out|timeout|connection|RequestException|Max retries exceeded|name resolution|nodename nor servname|EOF occurred|SSLError'; then
        KIND=transient
    else
        KIND=fatal
    fi
}

brief() { printf '%s' "$OUT" | tr '\n' ' ' | tr -s ' ' | cut -c1-300; }

# Sleep that a signal can cut short (a plain sleep would make "kill" wait until it ends)
SLEEP_PID=''
pause() { sleep "$1" & SLEEP_PID=$!; wait "$SLEEP_PID"; SLEEP_PID=''; }
nap() { pause $(( $1 + RANDOM % (JITTER + 1) )); }

BACKOFF=$BASE_DELAY
TRANSIENT_RUN=0

# Handle a failed call inside the retry loop: log it and set BACKOFF, or die when retrying cannot help.
on_error() {
    local what="$1"
    classify
    case "$KIND" in
        capacity)
            BACKOFF=$BASE_DELAY; TRANSIENT_RUN=0
            log "$what out of capacity" ;;
        throttle)
            BACKOFF=$((BACKOFF * 2)); [ "$BACKOFF" -gt "$MAX_BACKOFF" ] && BACKOFF=$MAX_BACKOFF
            log "$what 429 TooManyRequests, backoff ${BACKOFF}s" ;;
        transient)
            BACKOFF=$BASE_DELAY; TRANSIENT_RUN=$((TRANSIENT_RUN + 1))
            log "$what network / server error, will retry: $(brief)"
            if [ "$TRANSIENT_RUN" -eq "$TRANSIENT_NOTIFY" ]; then
                notify "네트워크 오류가 ${TRANSIENT_RUN}번 연속 (계속 재시도 중)"
            fi ;;
        *)
            die "$what UNEXPECTED ERROR, stopping:
$OUT" ;;
    esac
}

# Read the instance into STATE / OCPUS / MEM. Returns 1 if the call failed (OUT holds the error).
read_instance() {
    oci_run compute instance get --instance-id "$INST_ID" --output json
    [ "$CODE" -eq 0 ] || return 1
    STATE="$(printf '%s' "$JSON" | jq -r '.data."lifecycle-state" // empty')"
    OCPUS="$(printf '%s' "$JSON" | jq -r '.data."shape-config".ocpus // 0 | floor')"
    MEM="$(printf '%s' "$JSON" | jq -r '.data."shape-config"."memory-in-gbs" // 0 | floor')"
    case "$OCPUS" in ''|*[!0-9]*) STATE='' ;; esac
    case "$MEM"   in ''|*[!0-9]*) STATE='' ;; esac
    if [ -z "$STATE" ]; then
        OUT="unreadable instance data: $(brief)"
        return 1
    fi
}

# A resize this script started is now in flight: remember the size to go back to.
mark_pending() {
    ORIG_OCPUS="$1"; ORIG_MEM="$2"
    echo "$ORIG_OCPUS $ORIG_MEM" > "$PENDING_FILE"
    PENDING=1; ACCEPT_TIME=$(date +%s)
    SAW_REBOOT=0; STOPPED_POLLS=0; RESCUE_STAGE=0; WARNED_SETTLE=0
}

clear_pending() {
    rm -f "$PENDING_FILE"
    PENDING=0
}

# The instance has stayed STOPPED after our resize. First just start it; if it is still stopped
# after that, put the old size back and start it.
rescue_stopped() {
    if [ "$RESCUE_STAGE" -eq 0 ]; then
        log "instance is stuck STOPPED at ${OCPUS}/${MEM} after the resize. starting it."
        notify "크기 변경 뒤 서버가 꺼져 있어서 다시 켜는 중"
    else
        log "instance is still STOPPED (${OCPUS}/${MEM}). restoring ${ORIG_OCPUS}/${ORIG_MEM} and starting it."
        if [ "$OCPUS" -ne "$ORIG_OCPUS" ] || [ "$MEM" -ne "$ORIG_MEM" ]; then
            oci_run compute instance update --instance-id "$INST_ID" \
                --shape-config "{\"ocpus\":$ORIG_OCPUS,\"memoryInGBs\":$ORIG_MEM}" --force --output json
            [ "$CODE" -eq 0 ] || log "restoring ${ORIG_OCPUS}/${ORIG_MEM} failed: $(brief)"
        fi
    fi
    oci_run compute instance action --instance-id "$INST_ID" --action START --output json
    [ "$CODE" -eq 0 ] || log "start failed, will retry: $(brief)"
    RESCUE_STAGE=$((RESCUE_STAGE + 1))
    STOPPED_POLLS=0
}

finish_success() {
    log "instance is RUNNING at ${OCPUS} OCPU / ${MEM}GB. done."
    clear_pending
    touch "$WORK_DIR/RESIZE_SUCCESS"
    notify "서버가 ${OCPUS} OCPU / ${MEM}GB로 커졌어요"
}

# Keep the Mac from sleeping while this script runs
command -v caffeinate >/dev/null 2>&1 && nohup caffeinate -i -w $$ >/dev/null 2>&1 &

log "=== start (pid $$, name $NAME) ==="

while true; do
    oci_run compute instance list --compartment-id "$C" --display-name "$NAME" --all --output json
    [ "$CODE" -eq 0 ] && break
    on_error "instance list:"
    nap "$BACKOFF"
done
TRANSIENT_RUN=0
INST_ID="$(printf '%s' "$JSON" | jq -r '[.data[]? | select(."lifecycle-state" != "TERMINATED" and ."lifecycle-state" != "TERMINATING")][0].id // empty')"
[ -n "$INST_ID" ] || die "no live instance named '$NAME'"
log "instance: $INST_ID"

rm -f "$WORK_DIR/RESIZE_SUCCESS" "$WORK_DIR/RESIZE_FAILED"

ATTEMPT=0
PENDING=0
ORIG_OCPUS=0; ORIG_MEM=0; ACCEPT_TIME=0
SAW_REBOOT=0; STOPPED_POLLS=0; RESCUE_STAGE=0; WARNED_SETTLE=0
WAITING_STATE=''

# A previous run stopped in the middle of a resize: pick it up, with the size it recorded.
if [ -f "$PENDING_FILE" ]; then
    read -r P_OCPUS P_MEM < "$PENDING_FILE" || true
    case "${P_OCPUS:-}:${P_MEM:-}" in
        *[!0-9:]*|:*|*:) log "ignoring unreadable $PENDING_FILE"; rm -f "$PENDING_FILE" ;;
        *) mark_pending "$P_OCPUS" "$P_MEM"
           log "picking up an unfinished resize from an earlier run (size before it: ${ORIG_OCPUS}/${ORIG_MEM})" ;;
    esac
fi

while true; do
    if ! read_instance; then
        on_error "instance get:"
        nap "$BACKOFF"
        continue
    fi
    TRANSIENT_RUN=0

    # ---------- a resize we started is settling ----------
    if [ "$PENDING" -eq 1 ]; then
        SINCE=$(( $(date +%s) - ACCEPT_TIME ))
        case "$STATE" in
            RUNNING)
                STOPPED_POLLS=0
                if [ "$OCPUS" -ge "$TARGET_OCPUS" ]; then
                    # The new size can show up before the reboot starts: wait until the reboot was seen (or GRACE passed).
                    if [ "$SAW_REBOOT" -eq 1 ] || [ "$SINCE" -ge "$GRACE" ]; then
                        finish_success
                        break
                    fi
                elif [ "$SAW_REBOOT" -eq 1 ] || [ "$SINCE" -ge "$GRACE" ]; then
                    if [ "$SAW_REBOOT" -eq 1 ]; then
                        log "instance is back RUNNING at ${OCPUS}/${MEM} without having grown. trying again later."
                    else
                        log "resize request left no trace after ${SINCE}s (still RUNNING at ${OCPUS}/${MEM}). trying again."
                    fi
                    clear_pending
                    nap "$BACKOFF"
                    continue
                fi ;;
            STOPPED)
                SAW_REBOOT=1
                STOPPED_POLLS=$((STOPPED_POLLS + 1))
                [ "$STOPPED_POLLS" -ge "$STOPPED_CONFIRM" ] && rescue_stopped ;;
            *)
                SAW_REBOOT=1
                STOPPED_POLLS=0 ;;
        esac
        if [ "$SINCE" -ge "$SETTLE_MAX" ] && [ "$WARNED_SETTLE" -eq 0 ]; then
            log "WARNING: resize has not settled after ${SINCE}s (now $STATE ${OCPUS}/${MEM}). still watching."
            notify "크기 변경이 ${SINCE}초째 끝나지 않음 (로그 확인)"
            WARNED_SETTLE=1
        fi
        pause "$POLL"
        continue
    fi

    # ---------- no resize in flight ----------
    if [ "$STATE" = RUNNING ] && [ "$OCPUS" -ge "$TARGET_OCPUS" ]; then
        finish_success
        break
    fi

    if [ "$STATE" != RUNNING ]; then
        # Not our doing (for example you stopped it): do not touch it, just wait.
        if [ "$WAITING_STATE" != "$STATE" ]; then
            log "instance is $STATE (${OCPUS}/${MEM}), not because of this script. leaving it alone until it is RUNNING."
            WAITING_STATE="$STATE"
        fi
        pause "$POLL"
        continue
    fi
    WAITING_STATE=''

    ATTEMPT=$((ATTEMPT + 1))
    oci_run --read-timeout 300 compute instance update --instance-id "$INST_ID" \
        --shape-config "$CFG_TARGET" --force --output json

    if [ "$CODE" -eq 0 ]; then
        mark_pending "$OCPUS" "$MEM"
        log "#$ATTEMPT resize ${OCPUS}/${MEM} -> 4/24 accepted, waiting for the instance to come back"
        pause "$POLL"
        continue
    fi

    on_error "#$ATTEMPT (still at ${OCPUS}/${MEM})"
    if [ "$KIND" = transient ]; then
        # The request may have reached Oracle even though the answer did not reach us: watch it as if accepted.
        mark_pending "$OCPUS" "$MEM"
        pause "$POLL"
        continue
    fi
    nap "$BACKOFF"
done

log "=== done ==="
