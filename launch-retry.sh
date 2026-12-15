#!/bin/bash
# Oracle Always Free A1 instance launch retry script (macOS)
# - Creates the network (VCN, internet gateway, public subnet) once if missing
# - Retries "oci compute instance launch" until capacity frees up, rotating over all availability domains
# - Keeps going through capacity errors, 429s and passing network / 5xx errors
# - Stops on success, on an existing instance, or on an error that retrying cannot fix (auth, limits, bad request)
# - After a launch is accepted, waits until the instance is RUNNING and prints its public IP
# - Keeps the Mac awake while running (caffeinate)
# Usage: ./launch-retry.sh [--boot-gb N] [--name NAME] [--ssh-key FILE]   (see --help; Ctrl+C to stop)
# Needs: OCI CLI, jq (built into macOS 15+), ~/.oci/config, an SSH public key
# Works with macOS's bash 3.2.

set -u

usage() {
    cat <<'EOF'
Usage: ./launch-retry.sh [options]

  -b, --boot-gb N     boot volume size in GB (default 50). Always Free covers 200 GB of
                      boot + block volumes in total. A volume can grow later, never shrink.
  -n, --name NAME     instance and network name, work folder ~/.oci/NAME (default a1-free)
  -k, --ssh-key FILE  SSH public key to install (default ~/.ssh/id_ed25519.pub)
      --allow-paid    allow going over 200 GB in total (billed on a pay-as-you-go account)
  -h, --help          show this help

Environment (options win): A1_NAME, BOOT_GB, SSH_PUB_KEY, OCI_BIN,
                           OCI_CLI_PROFILE, OCI_CLI_CONFIG_FILE
EOF
}

bad_usage() { echo "launch-retry.sh: $*" >&2; echo "Try --help." >&2; exit 2; }

NAME="${A1_NAME:-a1-free}"
BOOT_GB="${BOOT_GB:-50}"
SSH_PUB_KEY="${SSH_PUB_KEY:-$HOME/.ssh/id_ed25519.pub}"
ALLOW_PAID=0

while [ $# -gt 0 ]; do
    case "$1" in
        -b|--boot-gb)  [ $# -ge 2 ] || bad_usage "$1 needs a value"; BOOT_GB="$2"; shift 2 ;;
        --boot-gb=*)   BOOT_GB="${1#*=}"; shift ;;
        -n|--name)     [ $# -ge 2 ] || bad_usage "$1 needs a value"; NAME="$2"; shift 2 ;;
        --name=*)      NAME="${1#*=}"; shift ;;
        -k|--ssh-key)  [ $# -ge 2 ] || bad_usage "$1 needs a value"; SSH_PUB_KEY="$2"; shift 2 ;;
        --ssh-key=*)   SSH_PUB_KEY="${1#*=}"; shift ;;
        --allow-paid)  ALLOW_PAID=1; shift ;;
        -h|--help)     usage; exit 0 ;;
        *)             bad_usage "unknown option: $1" ;;
    esac
done

FREE_GB=200         # Always Free block storage allowance (boot + block volumes)
MIN_BOOT_GB=50

case "$NAME" in ''|*[!A-Za-z0-9._-]*) bad_usage "name may only contain letters, digits, '.', '_' and '-': '$NAME'" ;; esac
case "$BOOT_GB" in ''|*[!0-9]*) bad_usage "--boot-gb must be a whole number of GB: '$BOOT_GB'" ;; esac
BOOT_GB=$((10#$BOOT_GB))
[ "$BOOT_GB" -ge "$MIN_BOOT_GB" ] || bad_usage "--boot-gb must be at least $MIN_BOOT_GB"
if [ "$BOOT_GB" -gt "$FREE_GB" ] && [ "$ALLOW_PAID" -ne 1 ]; then
    bad_usage "--boot-gb $BOOT_GB is over the $FREE_GB GB Always Free allowance (add --allow-paid if you accept the charges)"
fi

CONFIG_FILE="${OCI_CLI_CONFIG_FILE:-$HOME/.oci/config}"
PROFILE="${OCI_CLI_PROFILE:-DEFAULT}"
WORK_DIR="$HOME/.oci/$NAME"
LOG_FILE="$WORK_DIR/launch-retry.log"
LOCK_DIR="$WORK_DIR/launch.lock"
SHAPE='VM.Standard.A1.Flex'
BASE_DELAY="${A1_BASE_DELAY:-90}"       # seconds between attempts
JITTER="${A1_JITTER:-30}"               # + random 0..30 seconds
MAX_BACKOFF=600                         # cap for 429 backoff
BIG_ONLY_HOURS=2                        # first N hours: only 4/24, after that alternate 4/24 and 2/12
POLL="${A1_POLL:-15}"                   # seconds between state checks after a launch is accepted
PROVISION_MAX="${A1_PROVISION_MAX:-600}" # how long to wait for RUNNING
TRANSIENT_NOTIFY=10                     # notify once after this many network / 5xx errors in a row
CFG_BIG='{"ocpus":4,"memoryInGBs":24}'
CFG_SMALL='{"ocpus":2,"memoryInGBs":12}'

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
    touch "$WORK_DIR/FAILED"
    notify "서버 만들기 스크립트가 오류로 멈춤 (로그 확인)"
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
[ -f "$SSH_PUB_KEY" ]           || die "SSH public key not found: $SSH_PUB_KEY"

# tenancy= of the profile the CLI will use (not just the first one in the file)
TENANCY="$(awk -v want="[$PROFILE]" '
    /^[[:space:]]*\[/ { line = $0; gsub(/[[:space:]]/, "", line); insec = (line == want); next }
    insec && /^[[:space:]]*tenancy[[:space:]]*=/ { sub(/^[^=]*=/, ""); gsub(/[[:space:]]/, ""); print; exit }
' "$CONFIG_FILE")"
[ -n "$TENANCY" ] || die "tenancy= not found in profile [$PROFILE] of $CONFIG_FILE"
C="$TENANCY"   # root compartment

# ---------- one copy at a time ----------
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    OLD_PID="$(cat "$LOCK_DIR/pid" 2>/dev/null)"
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        echo "launch-retry.sh is already running for '$NAME' (pid $OLD_PID). Not starting a second copy." >&2
        exit 1
    fi
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" || die "cannot create lock $LOCK_DIR"
fi
echo $$ > "$LOCK_DIR/pid"
ERR_FILE="$WORK_DIR/.oci-stderr"
trap '[ -n "${SLEEP_PID:-}" ] && kill "$SLEEP_PID" 2>/dev/null; rm -rf "$LOCK_DIR" "$ERR_FILE"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Run oci once (--no-retry: the loop below owns retries and pacing).
# Sets JSON (stdout only), OUT (stdout+stderr, for messages and error matching) and CODE.
# stdout is kept apart because --wait-for-state prints progress text that would break the JSON.
oci_run() {
    JSON="$("$OCI" --no-retry "$@" 2>"$ERR_FILE")"
    CODE=$?
    OUT="$JSON
$(cat "$ERR_FILE")"
}

# Run oci with JSON output into J; dies on failure (call directly, not inside $(...))
oci_json() {
    oci_run "$@" --output json
    [ "$CODE" -eq 0 ] || die "oci $* failed:
$OUT"
    J="$JSON"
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

# Keep the Mac from sleeping while this script runs
command -v caffeinate >/dev/null 2>&1 && caffeinate -i -w $$ >/dev/null 2>&1 &

log "=== start (pid $$, name $NAME, boot volume ${BOOT_GB}GB) ==="

oci_json iam availability-domain list --compartment-id "$C"
ADS=()
while IFS= read -r line; do
    [ -n "$line" ] && ADS+=("$line")
done < <(printf '%s' "$J" | jq -r '.data[]?.name // empty')
N_AD=${#ADS[@]}
[ "$N_AD" -gt 0 ] || die "no availability domain"
log "availability domains ($N_AD): ${ADS[*]}"

# First AVAILABLE item's .id from a list result (empty if none)
first_available_id() {
    jq -r '[.data[]? | select(."lifecycle-state" == "AVAILABLE")][0].id // empty' 2>/dev/null
}

# ---------- network (idempotent) ----------
oci_json network vcn list --compartment-id "$C" --display-name "$NAME-vcn"
VCN_ID="$(printf '%s' "$J" | first_available_id)"
if [ -z "$VCN_ID" ]; then
    log "creating VCN $NAME-vcn"
    oci_json network vcn create --compartment-id "$C" --cidr-block 10.0.0.0/16 --display-name "$NAME-vcn" --dns-label a1vcn --wait-for-state AVAILABLE
    VCN_ID="$(printf '%s' "$J" | jq -r '.data.id // empty')"
fi
[ -n "$VCN_ID" ] || die "could not read VCN id"
log "VCN: $VCN_ID"

oci_json network internet-gateway list --compartment-id "$C" --vcn-id "$VCN_ID"
IGW_ID="$(printf '%s' "$J" | first_available_id)"
if [ -z "$IGW_ID" ]; then
    log "creating internet gateway"
    oci_json network internet-gateway create --compartment-id "$C" --vcn-id "$VCN_ID" --is-enabled true --display-name "$NAME-igw" --wait-for-state AVAILABLE
    IGW_ID="$(printf '%s' "$J" | jq -r '.data.id // empty')"
fi
[ -n "$IGW_ID" ] || die "could not read internet gateway id"
log "IGW: $IGW_ID"

oci_json network vcn get --vcn-id "$VCN_ID"
RT_ID="$(printf '%s' "$J" | jq -r '.data."default-route-table-id" // empty')"
[ -n "$RT_ID" ] || die "could not read default route table id"
oci_json network route-table get --rt-id "$RT_ID"
HAS_DEFAULT="$(printf '%s' "$J" | jq -r '[.data."route-rules"[]? | select(.destination == "0.0.0.0/0")] | length')"
if [ "$HAS_DEFAULT" = "0" ]; then
    log "adding 0.0.0.0/0 -> IGW to default route table"
    # update replaces the whole rule list, so send the existing rules back along with the new one
    RULES="$(printf '%s' "$J" | jq -c --arg igw "$IGW_ID" '
        [ .data."route-rules"[]?
          | { destination, destinationType: ."destination-type", networkEntityId: ."network-entity-id", description }
          | with_entries(select(.value != null)) ]
        + [ { destination: "0.0.0.0/0", destinationType: "CIDR_BLOCK", networkEntityId: $igw } ]')"
    [ -n "$RULES" ] || die "could not build route rules"
    oci_json network route-table update --rt-id "$RT_ID" --route-rules "$RULES" --force --wait-for-state AVAILABLE
fi

# The VCN default security list already allows inbound TCP 22 from 0.0.0.0/0.
oci_json network subnet list --compartment-id "$C" --vcn-id "$VCN_ID" --display-name "$NAME-public-subnet"
SUBNET_ID="$(printf '%s' "$J" | first_available_id)"
if [ -z "$SUBNET_ID" ]; then
    log "creating public subnet"
    oci_json network subnet create --compartment-id "$C" --vcn-id "$VCN_ID" --cidr-block 10.0.0.0/24 --display-name "$NAME-public-subnet" --dns-label pub --prohibit-public-ip-on-vnic false --wait-for-state AVAILABLE
    SUBNET_ID="$(printf '%s' "$J" | jq -r '.data.id // empty')"
fi
[ -n "$SUBNET_ID" ] || die "could not read subnet id"
log "subnet: $SUBNET_ID"

# ---------- image: latest Ubuntu 24.04 aarch64 (non-minimal) ----------
oci_json compute image list --compartment-id "$C" --operating-system 'Canonical Ubuntu' --operating-system-version 24.04 --shape "$SHAPE" --sort-by TIMECREATED --sort-order DESC --all
IMAGE_JSON="$(printf '%s' "$J" | jq -c '[.data[]? | select(."display-name" | test("Minimal") | not)][0] // empty')"
[ -n "$IMAGE_JSON" ] || die "no Ubuntu 24.04 image for $SHAPE"
IMAGE_ID="$(printf '%s' "$IMAGE_JSON" | jq -r '.id')"
log "image: $(printf '%s' "$IMAGE_JSON" | jq -r '."display-name"')"

rm -f "$WORK_DIR/SUCCESS" "$WORK_DIR/FAILED"

# GB already used by live boot and block volumes in the root compartment -> USED_GB. Returns 1 if it cannot tell.
SUM_GB='[.data[]? | select(."lifecycle-state" != "TERMINATED" and ."lifecycle-state" != "TERMINATING") | ."size-in-gbs" // 0] | add // 0'
storage_used() {
    local total=0 n ad
    for ad in "${ADS[@]}"; do
        oci_run bv boot-volume list --compartment-id "$C" --availability-domain "$ad" --all --output json
        [ "$CODE" -eq 0 ] || return 1
        n="$(printf '%s' "$JSON" | jq -r "$SUM_GB" 2>/dev/null)"
        total=$((total + ${n:-0}))
    done
    oci_run bv volume list --compartment-id "$C" --all --output json
    [ "$CODE" -eq 0 ] || return 1
    n="$(printf '%s' "$JSON" | jq -r "$SUM_GB" 2>/dev/null)"
    USED_GB=$((total + ${n:-0}))
}

# Refuse to go over the free allowance by accident (old volumes count too).
check_storage() {
    if ! storage_used; then
        log "WARNING: could not read existing volume sizes, skipping the ${FREE_GB}GB check: $(brief)"
        return 0
    fi
    log "block storage in use: ${USED_GB}GB, this instance adds ${BOOT_GB}GB (Always Free covers ${FREE_GB}GB)"
    if [ $((USED_GB + BOOT_GB)) -gt "$FREE_GB" ]; then
        if [ "$ALLOW_PAID" -eq 1 ]; then
            log "WARNING: total goes over ${FREE_GB}GB; continuing because of --allow-paid"
        else
            die "existing volumes (${USED_GB}GB) + --boot-gb ${BOOT_GB} is over the ${FREE_GB}GB Always Free allowance. Lower --boot-gb, delete unused volumes, or add --allow-paid."
        fi
    fi
}

# After an accepted launch: 0 = RUNNING, 1 = terminated while provisioning, 2 = still not RUNNING after PROVISION_MAX
wait_running() {
    local waited=0
    INST_STATE=PROVISIONING
    while [ "$waited" -lt "$PROVISION_MAX" ]; do
        pause "$POLL"; waited=$((waited + POLL))
        oci_run compute instance get --instance-id "$INST_ID" --output json
        [ "$CODE" -eq 0 ] || continue
        INST_STATE="$(printf '%s' "$JSON" | jq -r '.data."lifecycle-state" // empty')"
        case "$INST_STATE" in
            RUNNING) return 0 ;;
            TERMINATING|TERMINATED) return 1 ;;
        esac
    done
    return 2
}

read_public_ip() {
    local try
    PUBLIC_IP=''
    for try in 1 2 3; do
        oci_run compute instance list-vnics --instance-id "$INST_ID" --output json
        if [ "$CODE" -eq 0 ]; then
            PUBLIC_IP="$(printf '%s' "$JSON" | jq -r '[.data[]?."public-ip" | select(. != null)][0] // empty' 2>/dev/null)"
            [ -n "$PUBLIC_IP" ] && return 0
        fi
        pause "$POLL"
    done
    return 1
}

# ---------- retry loop ----------
START=$(date +%s)
ATTEMPT=0
STORAGE_CHECKED=0

while true; do
    # Stop if an instance with this name already exists (not terminated)
    oci_run compute instance list --compartment-id "$C" --display-name "$NAME" --all --output json
    if [ "$CODE" -ne 0 ]; then
        on_error "instance list:"
        nap "$BACKOFF"
        continue
    fi
    TRANSIENT_RUN=0
    EXISTING="$(printf '%s' "$JSON" | jq -r '[.data[]? | select(."lifecycle-state" != "TERMINATED" and ."lifecycle-state" != "TERMINATING")][0] // empty | "\(."lifecycle-state") \(.id)"')"
    if [ -n "$EXISTING" ]; then
        log "instance '$NAME' already exists ($EXISTING). stopping."
        break
    fi

    if [ "$STORAGE_CHECKED" -eq 0 ]; then
        check_storage
        STORAGE_CHECKED=1
    fi

    # One round tries every availability domain once; sizes alternate per round, so each AD sees both sizes.
    ATTEMPT=$((ATTEMPT + 1))
    AD="${ADS[$(( (ATTEMPT - 1) % N_AD ))]}"
    ROUND=$(( (ATTEMPT - 1) / N_AD ))
    ELAPSED=$(( $(date +%s) - START ))
    if [ "$ELAPSED" -ge $((BIG_ONLY_HOURS * 3600)) ] && [ $((ROUND % 2)) -eq 1 ]; then
        CFG="$CFG_SMALL"; SIZE='2/12'
    else
        CFG="$CFG_BIG";   SIZE='4/24'
    fi
    TAG="#$ATTEMPT $SIZE ${AD##*:}"

    oci_run compute instance launch \
        --availability-domain "$AD" --compartment-id "$C" \
        --shape "$SHAPE" --shape-config "$CFG" \
        --image-id "$IMAGE_ID" --subnet-id "$SUBNET_ID" \
        --assign-public-ip true --display-name "$NAME" \
        --boot-volume-size-in-gbs "$BOOT_GB" \
        --ssh-authorized-keys-file "$SSH_PUB_KEY" \
        --output json

    if [ "$CODE" -eq 0 ]; then
        INST_ID="$(printf '%s' "$JSON" | jq -r '.data.id // empty' 2>/dev/null)"
        [ -n "$INST_ID" ] || die "$TAG launch returned no instance id:
$OUT"
        log "$TAG launch accepted: $INST_ID (waiting for RUNNING)"
        wait_running
        case $? in
            0)
                if read_public_ip; then
                    log "$TAG SUCCESS: RUNNING, public IP $PUBLIC_IP  ->  ssh ubuntu@$PUBLIC_IP"
                else
                    log "$TAG SUCCESS: RUNNING (could not read the public IP, check the console)"
                fi ;;
            1)
                log "$TAG instance was terminated while provisioning ($INST_STATE), trying again"
                nap "$BASE_DELAY"
                continue ;;
            *)
                log "$TAG instance exists but is still $INST_STATE after ${PROVISION_MAX}s, check the console"
                PUBLIC_IP='' ;;
        esac
        printf '%s\n' "instance=$INST_ID" "size=$SIZE" "boot_gb=$BOOT_GB" "public_ip=$PUBLIC_IP" > "$WORK_DIR/SUCCESS"
        notify "인스턴스 생성 성공 ($SIZE, ${BOOT_GB}GB)"
        break
    fi

    on_error "$TAG"
    nap "$BACKOFF"
done

log "=== done ==="
