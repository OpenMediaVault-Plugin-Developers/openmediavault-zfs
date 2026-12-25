#!/usr/bin/env bash
# test-rpc.sh — Integration tests for openmediavault-zfs RPC methods.
#
# Usage: sudo ./tests/test-rpc.sh /dev/sdX [/dev/sdY ...]
#
# Creates a temporary ZFS pool on the given device(s), exercises the plugin
# RPC methods, then destroys everything on exit.
#
# WARNING: All supplied devices will be wiped.

set -uo pipefail

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
if [ $# -lt 1 ]; then
    echo "Usage: $(basename "$0") /dev/sdX [/dev/sdY ...]" >&2
    exit 1
fi
if [ "$(id -u)" -ne 0 ]; then
    echo "Must be run as root." >&2
    exit 1
fi

DEVICES=("$@")
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
POOL="omvzfstest$$"
STRIPE_POOL=""   # set later if a temporary vdev-removal test pool is created
CASE_POOL=""     # set later if a temporary casesensitivity=insensitive pool is created
CASE_LOOP_DEV=""  # set later if a loop device is attached for CASE_POOL
CASE_LOOP_FILE="" # set later if a loop-backed image file is created for CASE_POOL
LVM_POOL=""      # set later if a temporary LVM-backed vdev leak test pool is created
LVM_VG=""        # set later if a temporary LVM volume group is created
LVM_LOOP_DEV=""  # set later if a temporary loop device is attached
LVM_LOOP_FILE="" # set later if a temporary loop-backed image file is created
TANG_PID=""      # set later if tests/fake-tang.py is started
TANG_DIR=""      # set later to the fake Tang server key directory

# ---------------------------------------------------------------------------
# Colours / counters
# ---------------------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

PASS=0
FAIL=0
declare -a FAILED_TESTS=()

section() { echo -e "\n${CYAN}${BOLD}=== $* ===${NC}"; }
info()    { echo -e "  ${YELLOW}»${NC} $*"; }

_pass() {
    echo -e "  ${GREEN}PASS${NC}  $1"
    ((PASS++)) || true
}
_fail() {
    echo -e "  ${RED}FAIL${NC}  $1"
    [ -n "${2:-}" ] && echo -e "         ${RED}→${NC} $2"
    ((FAIL++)) || true
    FAILED_TESTS+=("$1")
}

# ---------------------------------------------------------------------------
# RPC helpers
# ---------------------------------------------------------------------------

# Call an RPC; return output on stdout, exit non-zero on error.
rpc() {
    local svc=$1 method=$2 params=${3:-'{}'}
    omv-rpc -u admin "$svc" "$method" "$params"
}

# Assert an RPC call succeeds.  Optional 4th arg: grep pattern that must appear
# in the output.  Prints output on success (useful for capturing).
assert_rpc() {
    local desc=$1 svc=$2 method=$3 params=${4:-'{}'} pattern=${5:-}
    local out ec=0
    out=$(omv-rpc -u admin "$svc" "$method" "$params" 2>&1) || ec=$?
    if [ $ec -ne 0 ]; then
        _fail "$desc" "$(echo "$out" | tail -3)"
        return 1
    fi
    if [ -n "$pattern" ] && ! echo "$out" | grep -q "$pattern"; then
        _fail "$desc" "Pattern '$pattern' not found in output: ${out:0:200}"
        return 1
    fi
    _pass "$desc"
    echo "$out"
    return 0
}

# Assert an RPC call fails (non-zero exit or output contains Exception).
assert_rpc_fails() {
    local desc=$1 svc=$2 method=$3 params=${4:-'{}'}
    local out ec=0
    out=$(omv-rpc -u admin "$svc" "$method" "$params" 2>&1) || ec=$?
    if [ $ec -eq 0 ] && ! echo "$out" | grep -qi "exception"; then
        _fail "$desc" "Expected failure but RPC succeeded"
        return 1
    fi
    _pass "$desc"
    return 0
}

# Call a *Bg method, wait for the background task, report result.
# When the bg task throws an exception, OMV stores the error in the status
# file and Exec.isRunning re-raises it as a TraceException (omv-rpc exits
# non-zero with a JSON error body).  We detect this to avoid false PASSes.
assert_rpc_bg() {
    local desc=$1 svc=$2 method=$3 params=${4:-'{}'}
    local filename ec=0
    filename=$(omv-rpc -u admin "$svc" "$method" "$params" 2>&1) || ec=$?
    if [ $ec -ne 0 ]; then
        _fail "$desc" "Failed to start bg task: ${filename:0:200}"
        return 1
    fi
    filename=$(echo "$filename" | tr -d '"')

    # Poll until the task is no longer running.
    local timeout=120 elapsed=0 poll_ec poll_out
    while [ $elapsed -lt $timeout ]; do
        poll_out=$(omv-rpc -u admin "Exec" "isRunning" \
            "{\"filename\":\"$filename\"}" 2>&1)
        poll_ec=$?
        # Non-zero exit: either the bg task threw (TraceException) or the
        # status file was already cleaned up — either way the task is done.
        [ $poll_ec -ne 0 ] && break
        echo "$poll_out" | grep -q '"running":true\|"running": true' || break
        sleep 2; ((elapsed += 2)) || true
    done
    if [ $elapsed -ge $timeout ]; then
        _fail "$desc" "Bg task timed out after ${timeout}s"
        return 1
    fi

    # If isRunning threw a TraceException the bg task failed — extract the
    # error message from the JSON error response.
    if [ $poll_ec -ne 0 ]; then
        local err
        err=$(echo "$poll_out" | python3 -c \
            "import sys,json
d=json.load(sys.stdin)
e=d.get('error') or {}
print(e.get('message', str(d))[:300])" 2>/dev/null \
            || echo "${poll_out:0:200}")
        _fail "$desc" "$err"
        return 1
    fi

    # Task completed without error.  getOutput may also fail if the status
    # file was already cleaned up; that is fine — it means there is no
    # extra output to inspect.
    local content
    content=$(omv-rpc -u admin "Exec" "getOutput" \
        "{\"filename\":\"$filename\",\"pos\":0}" 2>/dev/null \
        | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('output',''))" \
        2>/dev/null || echo "")
    if echo "$content" | grep -q "Exception"; then
        _fail "$desc" "$(echo "$content" | grep "Exception" | head -2)"
        return 1
    fi

    _pass "$desc"
    return 0
}

# Check whether the OMV FsTab database contains an entry with the given fsname.
mntent_exists() {
    omv-rpc -u admin "FsTab" "enumerateEntries" '{}' 2>/dev/null \
        | python3 -c "
import sys, json
entries = json.load(sys.stdin)
print(any(e.get('fsname') == '$1' for e in entries))
" 2>/dev/null || echo "False"
}

# Return the dir field of the OMV FsTab entry for the given fsname, or empty string.
mntent_dir() {
    omv-rpc -u admin "FsTab" "enumerateEntries" '{}' 2>/dev/null \
        | python3 -c "
import sys, json
entries = json.load(sys.stdin)
match = next((e for e in entries if e.get('fsname') == '$1'), None)
print(match['dir'] if match else '')
" 2>/dev/null || echo ""
}

# Return the uuid field of the OMV FsTab entry for the given fsname, or empty string.
mntent_uuid() {
    omv-rpc -u admin "FsTab" "enumerateEntries" '{}' 2>/dev/null \
        | python3 -c "
import sys, json
entries = json.load(sys.stdin)
match = next((e for e in entries if e.get('fsname') == '$1'), None)
print(match['uuid'] if match else '')
" 2>/dev/null || echo ""
}

# ---------------------------------------------------------------------------
# zfs-load-key@ unit helpers (issue #120)
#
# keylocation=prompt encryption roots must NOT have their zfs-load-key@ unit
# masked: systemd rejects every start job for a masked unit, so any unit that
# depends on the dataset (nfs-server via RequiresMountsFor=, ...) fails to
# (re)start.  Instead the plugin writes a drop-in that replaces the passphrase
# prompt with a keystatus check.
# ---------------------------------------------------------------------------
NOPROMPT_DROPIN_NAME="omv-zfs-no-prompt.conf"

loadkey_unit() {
    echo "zfs-load-key@$(systemd-escape -p "$1" 2>/dev/null).service"
}
noprompt_dropin() {
    echo "/etc/systemd/system/$(loadkey_unit "$1").d/$NOPROMPT_DROPIN_NAME"
}
loadkey_masked() {
    local f
    f="/etc/systemd/system/$(loadkey_unit "$1")"
    [ -L "$f" ] && [ "$(readlink "$f")" = "/dev/null" ]
}

# assert_noprompt_unit DESC DATASET
# Prompt encryption root: drop-in present and naming the dataset, loaded by
# systemd, effective ExecStart has no passphrase prompt, unit not masked.
assert_noprompt_unit() {
    local desc=$1 ds=$2 unit dropin execstart
    unit=$(loadkey_unit "$ds")
    dropin=$(noprompt_dropin "$ds")
    if [ -f "$dropin" ] && grep -qxF "# dataset=$ds" "$dropin"; then
        _pass "$desc — no-prompt drop-in present for $ds"
    else
        _fail "$desc — no-prompt drop-in missing for $ds" \
              "expected $dropin with '# dataset=$ds'; got: $(cat "$dropin" 2>/dev/null || echo 'file not found')"
    fi
    if loadkey_masked "$ds"; then
        _fail "$desc — $unit is masked (#120: breaks dependent units)" \
              "/etc/systemd/system/$unit -> /dev/null"
    else
        _pass "$desc — $unit not masked"
    fi
    # DropInPaths is unit-specific; match on the file name because systemctl
    # C-escapes the path (the '\x2d' of a hyphen is shown as '\\x2d').
    if systemctl show -p DropInPaths --value "$unit" 2>/dev/null | grep -qF "/$NOPROMPT_DROPIN_NAME"; then
        _pass "$desc — systemd loaded the drop-in for $unit"
    else
        _fail "$desc — systemd has not loaded the drop-in for $unit" \
              "DropInPaths: $(systemctl show -p DropInPaths --value "$unit" 2>/dev/null)"
    fi
    execstart=$(systemctl show -p ExecStart --value "$unit" 2>/dev/null)
    if echo "$execstart" | grep -q "keystatus" && ! echo "$execstart" | grep -q "systemd-ask-password"; then
        _pass "$desc — effective ExecStart of $unit does not prompt"
    else
        _fail "$desc — effective ExecStart of $unit still prompts or is unexpected" "${execstart:0:300}"
    fi
}

# assert_no_noprompt_unit DESC DATASET
# Non-prompt / non-root / destroyed dataset: no drop-in and no mask.
assert_no_noprompt_unit() {
    local desc=$1 ds=$2 dropin
    dropin=$(noprompt_dropin "$ds")
    if [ -e "$dropin" ]; then
        _fail "$desc — stale no-prompt drop-in for $ds" "$dropin"
    else
        _pass "$desc — no no-prompt drop-in for $ds"
    fi
    if loadkey_masked "$ds"; then
        _fail "$desc — $(loadkey_unit "$ds") is masked" ""
    else
        _pass "$desc — $(loadkey_unit "$ds") not masked"
    fi
}

# dependent_unit_starts MOUNTPOINT
# Reproduces #120: start a transient unit with RequiresMountsFor= on the
# dataset, exactly the dependency nfs-server has on its exports.  The
# transaction pulls in the .mount unit and, via BindsTo=, the zfs-load-key@
# unit.  Prints systemd-run output; returns its exit status.
dependent_unit_starts() {
    local mp=$1 unit
    unit="omvzfstest-dep-$$-${RANDOM}"
    timeout 90 systemd-run --quiet --wait --collect --unit="$unit" \
        -p RequiresMountsFor="$mp" /bin/true 2>&1
}

# assert_dependent_unit_starts DESC MOUNTPOINT
assert_dependent_unit_starts() {
    local desc=$1 mp=$2 out ec=0
    out=$(dependent_unit_starts "$mp") || ec=$?
    if [ $ec -eq 0 ]; then
        _pass "$desc — unit with RequiresMountsFor=$mp starts (#120)"
    else
        _fail "$desc — unit with RequiresMountsFor=$mp failed to start (#120)" \
              "rc=$ec: ${out:0:300}"
    fi
}

# assert_loadkey_fails_fast DESC DATASET
# Locked prompt root, as at boot: starting its load-key unit must fail at once
# instead of waiting on a passphrase prompt (rc 124 = timed out = prompting).
# unloadEncryptionKey only unloads the key, so the unit may still be 'active'
# (RemainAfterExit=yes) and a start would be a no-op; stop it first so it is
# inactive as at boot (ExecStop is a no-op with the key unloaded).
# Clears the failed state afterwards.
assert_loadkey_fails_fast() {
    local desc=$1 ds=$2 unit ec=0
    unit=$(loadkey_unit "$ds")
    systemctl stop "$unit" >/dev/null 2>&1 || true
    # While any remote/Tang auto-unlock is configured, the
    # wait-for-remote-unlock.conf drop-in makes the start pull in
    # zfs-remote-unlock.service, which retries other datasets' remote keys for
    # up to their network timeout — not a prompt.  Start the unit alone.
    local jobmode=()
    [ -f /etc/systemd/system/zfs-load-key@.service.d/wait-for-remote-unlock.conf ] \
        && jobmode=(--job-mode=ignore-dependencies)
    timeout 20 systemctl start "${jobmode[@]}" "$unit" >/dev/null 2>&1 || ec=$?
    if [ $ec -eq 124 ]; then
        _fail "$desc — starting $unit hung (passphrase prompt at boot)" ""
        systemctl stop "$unit" >/dev/null 2>&1 || true
    elif [ $ec -eq 0 ]; then
        _fail "$desc — $unit started although the key is not loaded" ""
    else
        _pass "$desc — $unit fails immediately while locked (no boot prompt)"
    fi
    systemctl reset-failed "$unit" >/dev/null 2>&1 || true
}

# remove_loadkey_artifacts POOL_REGEX
# Remove no-prompt drop-ins and legacy masks for datasets of matching pools.
remove_loadkey_artifacts() {
    local re=$1 f
    for f in /etc/systemd/system/zfs-load-key@*.service.d/"$NOPROMPT_DROPIN_NAME"; do
        [ -f "$f" ] || continue
        if grep -qE "^# dataset=(${re})(/|$)" "$f"; then
            rm -f "$f"
            rmdir --ignore-fail-on-non-empty "${f%/*}" 2>/dev/null || true
        fi
    done
    for f in /etc/systemd/system/zfs-load-key@*.service; do
        [ -L "$f" ] && [ "$(readlink "$f")" = "/dev/null" ] || continue
        echo "${f##*/zfs-load-key@}" | grep -qE "^(${re})(-|\.service$)" && rm -f "$f"
    done
    systemctl daemon-reload 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Cleanup — always runs on exit
# ---------------------------------------------------------------------------
cleanup() {
    section "Cleanup"
    info "Destroying pool $POOL (if it exists)"
    zpool destroy -f "$POOL" 2>/dev/null || true
    info "Destroying temporary stripe pool ${STRIPE_POOL:-} (if it exists)"
    [ -n "${STRIPE_POOL:-}" ] && zpool destroy -f "$STRIPE_POOL" 2>/dev/null || true
    info "Destroying temporary case-sensitivity pool ${CASE_POOL:-} (if it exists)"
    [ -n "${CASE_POOL:-}" ] && zpool destroy -f "$CASE_POOL" 2>/dev/null || true
    if [ -n "${CASE_LOOP_DEV:-}" ]; then
        info "Detaching temporary loop device $CASE_LOOP_DEV"
        losetup -d "$CASE_LOOP_DEV" 2>/dev/null || true
    fi
    [ -n "${CASE_LOOP_FILE:-}" ] && rm -f "$CASE_LOOP_FILE" 2>/dev/null || true
    info "Destroying temporary LVM-backed vdev leak test pool ${LVM_POOL:-} (if it exists)"
    [ -n "${LVM_POOL:-}" ] && zpool destroy -f "$LVM_POOL" 2>/dev/null || true
    if [ -n "${LVM_VG:-}" ]; then
        info "Removing temporary LVM volume group $LVM_VG"
        lvremove -f "/dev/$LVM_VG/zfsvdev" 2>/dev/null || true
        vgremove -f "$LVM_VG" 2>/dev/null || true
    fi
    if [ -n "${LVM_LOOP_DEV:-}" ]; then
        info "Detaching temporary loop device $LVM_LOOP_DEV"
        pvremove -f "$LVM_LOOP_DEV" 2>/dev/null || true
        losetup -d "$LVM_LOOP_DEV" 2>/dev/null || true
    fi
    [ -n "${LVM_LOOP_FILE:-}" ] && rm -f "$LVM_LOOP_FILE" 2>/dev/null || true
    info "Clearing device labels"
    for dev in "${DEVICES[@]}"; do
        zpool labelclear -f "$dev" 2>/dev/null || true
    done
    if [ -n "${TANG_PID:-}" ]; then
        info "Stopping fake Tang server (pid $TANG_PID)"
        kill "$TANG_PID" 2>/dev/null || true
    fi
    [ -n "${TANG_DIR:-}" ] && rm -rf "$TANG_DIR"
    [ -n "${TG_RUN_DIR:-}" ] && rm -rf "$TG_RUN_DIR"
    info "Removing auto-unlock keyfiles/remote-key metadata/JWEs left for $POOL"
    rm -f /etc/zfs/keys/"${POOL}"_*.key /etc/zfs/keys/"${POOL}".key \
          /etc/zfs/remote-keys/"${POOL}"_*.json /etc/zfs/remote-keys/"${POOL}".json \
          /etc/zfs/remote-keys/"${POOL}"_*.jwe /etc/zfs/remote-keys/"${POOL}".jwe 2>/dev/null || true
    info "Removing zfs-load-key@ drop-ins/masks left for $POOL"
    remove_loadkey_artifacts "$POOL"
    info "Removing any remaining mntent entries for this pool"
    omv-rpc -u admin "Zfs" "doDiscover" \
        '{"addMissing":false,"deleteStale":true}' >/dev/null 2>&1 || true
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Determine pool type from device count.
# With exactly 4 devices, reserve the last one for the RAIDZ expansion test
# and create a 3-device raidz1 as the main pool.
# ---------------------------------------------------------------------------
DEVCOUNT=${#DEVICES[@]}
EXPAND_DEV=""      # device reserved for RAIDZ expansion test
LOG_DEV_1=""       # first log device     (log mirror test)
LOG_DEV_2=""       # second log device    (log mirror test)
SPECIAL_DEV_1=""   # first special device  (special mirror test)
SPECIAL_DEV_2=""   # second special device (special mirror test)

# Device allocation strategy:
#   1 dev  → basic pool
#   2 devs → mirror pool
#   3 devs → raidz1 pool
#   4 devs → raidz1 (3) + RAIDZ expansion device (1)
#   5 devs → raidz1 (3) + log mirror (2)                         [no expansion]
#   6 devs → raidz1 (3) + RAIDZ expansion (1) + log mirror (2)
#   7 devs → raidz1 (3) + log mirror (2) + special mirror (2)    [no expansion]
#   8 devs → raidz1 (3) + RAIDZ expansion (1) + log mirror (2) + special mirror (2)
#   9+     → raidz2 pool (all devices, no extra tests)
if [ "$DEVCOUNT" -eq 4 ]; then
    POOL_DEVICES=("${DEVICES[@]:0:3}")
    EXPAND_DEV="${DEVICES[3]}"
    POOLTYPE="raidz1"
elif [ "$DEVCOUNT" -eq 5 ]; then
    POOL_DEVICES=("${DEVICES[@]:0:3}")
    LOG_DEV_1="${DEVICES[3]}"
    LOG_DEV_2="${DEVICES[4]}"
    POOLTYPE="raidz1"
elif [ "$DEVCOUNT" -eq 6 ]; then
    POOL_DEVICES=("${DEVICES[@]:0:3}")
    EXPAND_DEV="${DEVICES[3]}"
    LOG_DEV_1="${DEVICES[4]}"
    LOG_DEV_2="${DEVICES[5]}"
    POOLTYPE="raidz1"
elif [ "$DEVCOUNT" -eq 7 ]; then
    POOL_DEVICES=("${DEVICES[@]:0:3}")
    LOG_DEV_1="${DEVICES[3]}"
    LOG_DEV_2="${DEVICES[4]}"
    SPECIAL_DEV_1="${DEVICES[5]}"
    SPECIAL_DEV_2="${DEVICES[6]}"
    POOLTYPE="raidz1"
elif [ "$DEVCOUNT" -eq 8 ]; then
    POOL_DEVICES=("${DEVICES[@]:0:3}")
    EXPAND_DEV="${DEVICES[3]}"
    LOG_DEV_1="${DEVICES[4]}"
    LOG_DEV_2="${DEVICES[5]}"
    SPECIAL_DEV_1="${DEVICES[6]}"
    SPECIAL_DEV_2="${DEVICES[7]}"
    POOLTYPE="raidz1"
else
    POOL_DEVICES=("${DEVICES[@]}")
    if   [ "$DEVCOUNT" -ge 9 ]; then POOLTYPE="raidz2"
    elif [ "$DEVCOUNT" -ge 3 ]; then POOLTYPE="raidz1"
    elif [ "$DEVCOUNT" -ge 2 ]; then POOLTYPE="mirror"
    else                              POOLTYPE="basic"
    fi
fi

# Build JSON device array from the pool devices (may be a subset of DEVICES).
DEVICE_JSON="["
for i in "${!POOL_DEVICES[@]}"; do
    [ "$i" -gt 0 ] && DEVICE_JSON+=","
    DEVICE_JSON+="\"${POOL_DEVICES[$i]}\""
done
DEVICE_JSON+="]"

section "Configuration"
info "Devices  : ${DEVICES[*]}"
info "Pool type: $POOLTYPE"
info "Pool name: $POOL"
[ -n "$EXPAND_DEV"   ] && info "Expansion  : $EXPAND_DEV (reserved for RAIDZ expansion test)"
[ -n "$LOG_DEV_1"    ] && info "Log devs   : $LOG_DEV_1  $LOG_DEV_2 (reserved for log mirror test)"
[ -n "$SPECIAL_DEV_1" ] && info "Special devs: $SPECIAL_DEV_1  $SPECIAL_DEV_2 (reserved for special mirror test)"

# OMV sentinel UUID used to signal "create new object" to $db->set().
OMV_NEW_UUID=$(. /etc/default/openmediavault 2>/dev/null; echo "${OMV_CONFIGOBJECT_NEW_UUID:-fa4b1c66-ef79-11e5-87a0-0002b3a176b4}")

# ===========================================================================
section "Informational RPCs (no pool required)"
# ===========================================================================

assert_rpc "getStats"             "Zfs" "getStats"
assert_rpc "listCompressionTypes" "Zfs" "listCompressionTypes"

# Bug fix: gzip-0, zstd-0, zstd-fast-0 are not valid ZFS compression values.
# The loops in listCompressionTypes used to start at 0; they now start at 1.
COMP_LIST=$(rpc "Zfs" "listCompressionTypes" '{}' 2>/dev/null || echo "[]")
for _bad in gzip-0 zstd-0 zstd-fast-0; do
    if echo "$COMP_LIST" | python3 -c \
            "import sys,json; d=json.load(sys.stdin); assert '$_bad' not in d" 2>/dev/null; then
        _pass "listCompressionTypes — $_bad absent (invalid off-by-one value)"
    else
        _fail "listCompressionTypes — $_bad present (off-by-one bug, levels must start at 1)" ""
    fi
done
_COMP_ALL=true
for _gi in 1 2 3 4 5 6 7 8 9; do
    if ! echo "$COMP_LIST" | python3 -c \
            "import sys,json; d=json.load(sys.stdin); assert 'gzip-$_gi' in d" 2>/dev/null; then
        _COMP_ALL=false
        _fail "listCompressionTypes — gzip-$_gi missing from list" ""
    fi
done
$_COMP_ALL && _pass "listCompressionTypes — gzip-1 through gzip-9 all present"
_COMP_ALL=true
for _zi in $(seq 1 19); do
    if ! echo "$COMP_LIST" | python3 -c \
            "import sys,json; d=json.load(sys.stdin); assert 'zstd-$_zi' in d" 2>/dev/null; then
        _COMP_ALL=false
        _fail "listCompressionTypes — zstd-$_zi missing from list" ""
    fi
done
$_COMP_ALL && _pass "listCompressionTypes — zstd-1 through zstd-19 all present"
unset _bad _gi _zi _COMP_ALL COMP_LIST

assert_rpc "getEmptyCandidates"   "Zfs" "getEmptyCandidates"
assert_rpc "getArcStats"          "Zfs" "getArcStats"  # returns plain text, no JSON pattern

# ===========================================================================
section "Pool — create"
# ===========================================================================

ADDPOOL_PARAMS=$(python3 -c "
import json, sys
print(json.dumps({
    'pooltype':        '$POOLTYPE',
    'force':           True,
    'mountpoint':      '',
    'name':            '$POOL',
    'devices':         $DEVICE_JSON,
    'devalias':        'dev',
    'ashift':          False,
    'ashiftval':       0,
    'compress':        False,
    'compresstype':    'lz4',
    'casesensitivity': 'sensitive',
}))
")
assert_rpc "addPool ($POOLTYPE)" "Zfs" "addPool" "$ADDPOOL_PARAMS"
# addPool returns null on success; verify independently.
if zpool list "$POOL" &>/dev/null; then
    _pass "addPool — pool $POOL exists"
else
    _fail "addPool — pool $POOL not found after create" ""
fi

# Verify casesensitivity was applied to the pool's root dataset.
POOL_CASE=$(zfs get -H -o value casesensitivity "$POOL" 2>/dev/null || echo "")
if [ "$POOL_CASE" = "sensitive" ]; then
    _pass "addPool — casesensitivity=sensitive on root dataset"
else
    _fail "addPool — expected casesensitivity=sensitive, got '$POOL_CASE'"
fi

# Issue #119: zfs-mount-generator only builds .mount units for pools that have
# /etc/zfs/zfs-list.cache/<pool>, and ZED only updates files that already
# exist.  addPool must create it or the pool gets no boot mount ordering.
if [ -s "/etc/zfs/zfs-list.cache/$POOL" ] && grep -q "^${POOL}	" "/etc/zfs/zfs-list.cache/$POOL"; then
    _pass "addPool — zfs-list.cache/$POOL created with root dataset"
else
    _fail "addPool — zfs-list.cache/$POOL missing or lacks root dataset" \
        "$(ls -la /etc/zfs/zfs-list.cache/ 2>&1 | head -5)"
fi
_POOL_MP=$(zfs get -H -o value mountpoint "$POOL" 2>/dev/null)
_POOL_MNT_UNIT=$(systemd-escape -p --suffix=mount "$_POOL_MP" 2>/dev/null || echo "")
if [ -n "$_POOL_MNT_UNIT" ] && [ -f "/run/systemd/generator/$_POOL_MNT_UNIT" ]; then
    _pass "addPool — generated $_POOL_MNT_UNIT"
else
    _fail "addPool — no generated mount unit for $POOL ($_POOL_MNT_UNIT)" ""
fi
if [ "$(zfs get -H -o value mounted "$POOL" 2>/dev/null)" = "yes" ]; then
    _pass "addPool — $POOL still mounted after unit generation"
else
    _fail "addPool — $POOL unmounted after daemon-reload" ""
fi
unset _POOL_MP _POOL_MNT_UNIT

# Regression: pool member devices must not appear in FileSystemMgmt.getCandidates.
# If they do, users can accidentally overwrite ZFS pool disks with a new filesystem.
# Only check devices actually IN the pool — reserved devices (expansion, log, special)
# are intentionally not yet pool members and correctly remain in candidates.
# Sleep briefly so zfs list reflects the new pool before getCandidates queries it.
sleep 2
_RESERVED=( ${EXPAND_DEV:-} ${LOG_DEV_1:-} ${LOG_DEV_2:-} ${SPECIAL_DEV_1:-} ${SPECIAL_DEV_2:-} )
_CAND_DEVS=$(omv-rpc -u admin "FileSystemMgmt" "getCandidates" '{}' 2>/dev/null \
    | python3 -c "import sys,json; [print(d['devicefile']) for d in json.load(sys.stdin)]" \
    2>/dev/null) || _CAND_DEVS=""
_POOL_LEAKED=false
_LEAKED_DEV=""
for _dev in "${DEVICES[@]}"; do
    _base=$(realpath "$_dev" 2>/dev/null || echo "$_dev")
    # Skip devices reserved for later vdev tests.
    _is_reserved=false
    for _r in "${_RESERVED[@]}"; do
        [ "$(realpath "$_r" 2>/dev/null || echo "$_r")" = "$_base" ] && _is_reserved=true && break
    done
    $_is_reserved && continue
    if echo "$_CAND_DEVS" | grep -qxF "$_base"; then
        _POOL_LEAKED=true
        _LEAKED_DEV="$_base"
        break
    fi
done
if $_POOL_LEAKED; then
    _fail "getCandidates — pool member disk must not appear as filesystem candidate" \
          "$_LEAKED_DEV found in FileSystemMgmt.getCandidates"
else
    _pass "getCandidates — pool member disks absent from filesystem candidates"
fi
unset _CAND_DEVS _POOL_LEAKED _LEAKED_DEV _dev _base _is_reserved _r

# Same regression, but for the ZFS-specific "Create Pool" device picker
# (Zfs.getEmptyCandidates). It has its own code path (StorageDevice::
# enumerateUnused + Filesystem::hasFileSystem) and can regress independently
# of FileSystemMgmt.getCandidates.
_EMPTY_DEVS=$(omv-rpc -u admin "Zfs" "getEmptyCandidates" '{}' 2>/dev/null \
    | python3 -c "import sys,json; [print(d['devicefile']) for d in json.load(sys.stdin)]" \
    2>/dev/null) || _EMPTY_DEVS=""
_POOL_LEAKED=false
_LEAKED_DEV=""
for _dev in "${DEVICES[@]}"; do
    _base=$(realpath "$_dev" 2>/dev/null || echo "$_dev")
    _is_reserved=false
    for _r in "${_RESERVED[@]}"; do
        [ "$(realpath "$_r" 2>/dev/null || echo "$_r")" = "$_base" ] && _is_reserved=true && break
    done
    $_is_reserved && continue
    if echo "$_EMPTY_DEVS" | grep -qxF "$_base"; then
        _POOL_LEAKED=true
        _LEAKED_DEV="$_base"
        break
    fi
done
if $_POOL_LEAKED; then
    _fail "getEmptyCandidates — pool member disk must not appear as ZFS pool candidate" \
          "$_LEAKED_DEV found in Zfs.getEmptyCandidates"
else
    _pass "getEmptyCandidates — pool member disks absent from ZFS pool candidates"
fi
unset _EMPTY_DEVS _POOL_LEAKED _LEAKED_DEV _dev _base _is_reserved _r _RESERVED

# ===========================================================================
section "Regression: LVM-backed vdev must not leak into candidate lists"
# ===========================================================================
# A ZFS vdev built on an LVM logical volume must be excluded from both
# FileSystemMgmt.getCandidates and Zfs.getEmptyCandidates the same way a raw
# disk pool member is (see the checks above). This uses a self-contained
# loop-device/PV/VG/LV stack so it does not consume any caller-supplied device.

if command -v pvcreate >/dev/null 2>&1 && command -v vgcreate >/dev/null 2>&1 \
        && command -v lvcreate >/dev/null 2>&1 && command -v losetup >/dev/null 2>&1; then
    LVM_LOOP_FILE=$(mktemp /tmp/omvzfstest-lvm-XXXXXX.img)
    truncate -s 512M "$LVM_LOOP_FILE"
    LVM_LOOP_DEV=$(losetup -f --show "$LVM_LOOP_FILE" 2>/dev/null || echo "")
    LVM_VG="omvzfstestvg$$"
    LVM_POOL="omvzfslvmtest$$"

    if [ -n "$LVM_LOOP_DEV" ] \
            && pvcreate -f "$LVM_LOOP_DEV" >/dev/null 2>&1 \
            && vgcreate "$LVM_VG" "$LVM_LOOP_DEV" >/dev/null 2>&1 \
            && lvcreate -n zfsvdev -L 400M "$LVM_VG" >/dev/null 2>&1; then
        LVM_LV_PATH="/dev/$LVM_VG/zfsvdev"
        udevadm settle 2>/dev/null || sleep 1

        ADDPOOL_LVM_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'pooltype':        'basic',
    'force':           True,
    'mountpoint':      '',
    'name':            '$LVM_POOL',
    'devices':         ['$LVM_LV_PATH'],
    'devalias':        'dev',
    'ashift':          False,
    'ashiftval':       0,
    'compress':        False,
    'compresstype':    'lz4',
    'casesensitivity': 'sensitive',
}))
")
        assert_rpc "addPool (LVM-backed vdev)" "Zfs" "addPool" "$ADDPOOL_LVM_PARAMS"

        if zpool list "$LVM_POOL" &>/dev/null; then
            sleep 2
            LVM_BASE=$(realpath "$LVM_LV_PATH" 2>/dev/null || echo "$LVM_LV_PATH")

            LVM_CAND_OUT=$(omv-rpc -u admin "FileSystemMgmt" "getCandidates" '{}' 2>/dev/null \
                | python3 -c "import sys,json; [print(d['devicefile']) for d in json.load(sys.stdin)]" \
                2>/dev/null) || LVM_CAND_OUT=""
            if echo "$LVM_CAND_OUT" | grep -qxF "$LVM_BASE"; then
                _fail "getCandidates — LVM-backed pool member must not appear as filesystem candidate" \
                      "$LVM_BASE found in FileSystemMgmt.getCandidates"
            else
                _pass "getCandidates — LVM-backed pool member absent from filesystem candidates"
            fi

            LVM_EMPTY_OUT=$(omv-rpc -u admin "Zfs" "getEmptyCandidates" '{}' 2>/dev/null \
                | python3 -c "import sys,json; [print(d['devicefile']) for d in json.load(sys.stdin)]" \
                2>/dev/null) || LVM_EMPTY_OUT=""
            if echo "$LVM_EMPTY_OUT" | grep -qxF "$LVM_BASE"; then
                _fail "getEmptyCandidates — LVM-backed pool member must not appear as ZFS pool candidate" \
                      "$LVM_BASE found in Zfs.getEmptyCandidates"
            else
                _pass "getEmptyCandidates — LVM-backed pool member absent from ZFS pool candidates"
            fi

            zpool destroy -f "$LVM_POOL" 2>/dev/null || true
            LVM_POOL=""
        else
            _fail "addPool (LVM-backed vdev) — pool $LVM_POOL not found after create" ""
        fi
        unset LVM_CAND_OUT LVM_EMPTY_OUT LVM_BASE LVM_LV_PATH ADDPOOL_LVM_PARAMS
    else
        _fail "LVM-backed vdev leak test — failed to set up loop/PV/VG/LV stack" \
              "pvcreate/vgcreate/lvcreate on $LVM_LOOP_DEV failed"
    fi

    # Tear down immediately; the trap-based cleanup() is a safety net only.
    [ -n "$LVM_VG" ] && lvremove -f "/dev/$LVM_VG/zfsvdev" 2>/dev/null || true
    [ -n "$LVM_VG" ] && vgremove -f "$LVM_VG" 2>/dev/null || true
    LVM_VG=""
    if [ -n "$LVM_LOOP_DEV" ]; then
        pvremove -f "$LVM_LOOP_DEV" 2>/dev/null || true
        losetup -d "$LVM_LOOP_DEV" 2>/dev/null || true
        LVM_LOOP_DEV=""
    fi
    rm -f "$LVM_LOOP_FILE" 2>/dev/null || true
    LVM_LOOP_FILE=""
else
    info "Skipping LVM-backed vdev leak test (pvcreate/vgcreate/lvcreate/losetup not available)"
fi

# Enable raidz_expansion if we reserved a device for the expansion test.
if [ -n "$EXPAND_DEV" ]; then
    if zpool set feature@raidz_expansion=enabled "$POOL" 2>/dev/null; then
        _pass "addPool — feature@raidz_expansion enabled for expansion test"
    else
        _fail "addPool — could not enable feature@raidz_expansion" \
              "RAIDZ expansion test will be skipped"
    fi
fi

# ===========================================================================
section "Pool — list, details, properties"
# ===========================================================================

LIST_PARAMS='{"start":0,"limit":null,"sortfield":null,"sortdir":null}'
assert_rpc    "listPools"             "Zfs" "listPools"    "$LIST_PARAMS" "$POOL"
assert_rpc_bg "listPoolsBg"          "Zfs" "listPoolsBg"  "$LIST_PARAMS"

# --- Space breakdown: usedbydataset/snapshots/children/refreservation ---
# Write data, snapshot it, delete it: the data then lives only in the
# snapshot, so usedbysnapshots must hold it and the four fields must add
# up to "used".
SPACE_DS="$POOL/spacetest"
zfs create "$SPACE_DS" 2>/dev/null || true
SPACE_MP=$(zfs get -H -o value mountpoint "$SPACE_DS" 2>/dev/null || echo "")
if [ -n "$SPACE_MP" ] && [ -d "$SPACE_MP" ]; then
    dd if=/dev/urandom of="$SPACE_MP/data.bin" bs=1M count=4 status=none 2>/dev/null
    zfs snapshot "$SPACE_DS@spacetest" 2>/dev/null
    rm -f "$SPACE_MP/data.bin"
    zpool sync "$POOL" 2>/dev/null || sync
    SPACE_OUT=$(omv-rpc -u admin "Zfs" "listPools" "$LIST_PARAMS" 2>/dev/null || echo "[]")
    SPACE_CHECK=$(echo "$SPACE_OUT" | python3 -c "
import sys, json
raw = json.load(sys.stdin)
items = raw['data'] if isinstance(raw, dict) and 'data' in raw else raw
keys = ('usedbydataset', 'usedbysnapshots', 'usedbychildren', 'usedbyrefreservation')
rows = [o for o in items if o.get('type') in ('Filesystem', 'Volume')]
missing = [o['path'] for o in rows if not all(isinstance(o.get(k), int) for k in keys)]
if missing:
    print('missing:' + ','.join(missing)); sys.exit()
bad = [o['path'] for o in rows if o['type'] == 'Filesystem' and sum(o[k] for k in keys) != o['used']]
if bad:
    print('sum:' + ','.join(bad)); sys.exit()
obj = next((o for o in rows if o['path'] == '$SPACE_DS'), None)
print('snap:' + str(obj['usedbysnapshots']) if obj else 'not_found')
" 2>/dev/null || echo "error")
    case "$SPACE_CHECK" in
        snap:*)
            _pass "listPools — every dataset row has the four usedby* fields, filesystem rows add up to used"
            if [ "${SPACE_CHECK#snap:}" -ge 3145728 ]; then
                _pass "listPools — usedbysnapshots holds the data kept only by a snapshot"
            else
                _fail "listPools — usedbysnapshots too small for 4 MiB held by a snapshot" "$SPACE_CHECK"
            fi
            ;;
        *)
            _fail "listPools — usedby* fields missing or wrong" "$SPACE_CHECK"
            ;;
    esac
else
    _fail "space breakdown — could not create $SPACE_DS" ""
fi
zfs destroy -r "$SPACE_DS" 2>/dev/null || true

assert_rpc "getObjectDetails (Pool)" "Zfs" "getObjectDetails" \
    "{\"name\":\"$POOL\",\"type\":\"Pool\"}" "Pool status"

assert_rpc "getProperties (Pool)" "Zfs" "getProperties" \
    "{\"name\":\"$POOL\",\"type\":\"Pool\",\"start\":0,\"limit\":null}" \
    "autoexpand"

assert_rpc "setProperties (Pool) — comment" "Zfs" "setProperties" \
    "{\"name\":\"$POOL\",\"type\":\"Pool\",\"properties\":[{\"property\":\"comment\",\"value\":\"omvzfstest\",\"modified\":true}]}"

assert_rpc "scrubPool" "Zfs" "scrubPool" "{\"name\":\"$POOL\"}"

assert_rpc "getPoolHealth" "Zfs" "getPoolHealth" "{}" "$POOL"
assert_rpc "getPoolNames"  "Zfs" "getPoolNames"  "{}" "$POOL"

# ===========================================================================
section "Regression: degraded pool must still appear in listPoolsOnly"
# ===========================================================================
# Regression: older versions threw "Error 500: A mirror must contain at least
# 2 disks" when listing pools if any mirror had only one active device.
# The listing path must never validate pool topology — it should reflect reality.

if [ "$POOLTYPE" = "mirror" ] && [ "${#POOL_DEVICES[@]}" -ge 2 ]; then
    OFFLINE_DEV="${POOL_DEVICES[0]}"
    info "Offlining $OFFLINE_DEV to simulate a degraded mirror"
    zpool offline "$POOL" "$OFFLINE_DEV" 2>/dev/null || true
    sleep 1

    DEGRADE_OUT=$(omv-rpc -u admin "Zfs" "listPoolsOnly" \
        '{"start":0,"limit":null,"sortfield":null,"sortdir":null}' 2>&1)
    DEGRADE_EC=$?
    if [ $DEGRADE_EC -ne 0 ] || echo "$DEGRADE_OUT" | grep -qi "exception\|error"; then
        _fail "listPoolsOnly — degraded mirror threw an error (regression)" \
              "${DEGRADE_OUT:0:300}"
    else
        _pass "listPoolsOnly — degraded mirror listed without error"
    fi

    # Pool must still appear in the response with DEGRADED state.
    DEGRADE_STATE=$(echo "$DEGRADE_OUT" | python3 -c "
import sys, json
d = json.load(sys.stdin)
rows = d.get('data', d) if isinstance(d, dict) else d
match = next((r for r in rows if r.get('name') == '$POOL'), None)
print(match['state'] if match else 'NOT_FOUND')
" 2>/dev/null || echo "")
    if [ "$DEGRADE_STATE" = "DEGRADED" ]; then
        _pass "listPoolsOnly — degraded pool shows state=DEGRADED"
    elif [ "$DEGRADE_STATE" = "NOT_FOUND" ]; then
        _fail "listPoolsOnly — degraded pool missing from response entirely"
    else
        _pass "listPoolsOnly — degraded pool present with state='$DEGRADE_STATE'"
    fi

    zpool online "$POOL" "$OFFLINE_DEV" 2>/dev/null || true
    info "Device $OFFLINE_DEV brought back online"
else
    info "Skipping degraded-mirror test (need mirror pool with >=2 devices; type is $POOLTYPE)"
fi

# ===========================================================================
section "Degraded pool — RPC behaviour with an offline device"
# ===========================================================================
# Verifies that core read/write RPCs continue to function correctly when one
# pool member is offline.  Uses 'zpool offline' / 'zpool online' — portable,
# reversible, and requires no VM-specific setup.
#
# Requires a mirror or raidz pool (single-disk pools cannot tolerate a missing
# device, so this section is skipped for those).

DG_DEV=""
case "$POOLTYPE" in
    mirror|raidz1|raidz2|raidz3)
        DG_DEV="${POOL_DEVICES[0]}"
        ;;
    *)
        info "Skipping degraded-pool tests (pool type is $POOLTYPE; need mirror or raidz)"
        ;;
esac

if [ -n "$DG_DEV" ]; then
    info "Offlining $DG_DEV to put $POOL into DEGRADED state"
    zpool offline "$POOL" "$DG_DEV" 2>/dev/null
    sleep 1

    DG_POOL_STATE=$(zpool list -H -o health "$POOL" 2>/dev/null || echo "")
    if [ "$DG_POOL_STATE" = "DEGRADED" ]; then
        _pass "degraded — pool is DEGRADED after offlining $DG_DEV"
    else
        _fail "degraded — expected DEGRADED, got '$DG_POOL_STATE'" ""
    fi

    # ---- listPools must return the pool and report its degraded state ----
    DG_LIST_OUT=$(omv-rpc -u admin "Zfs" "listPools" "$LIST_PARAMS" 2>&1)
    DG_LIST_EC=$?
    if [ $DG_LIST_EC -eq 0 ] && echo "$DG_LIST_OUT" | grep -q "\"$POOL\""; then
        _pass "degraded — listPools returns pool without error"
    else
        _fail "degraded — listPools failed or pool missing from response" \
              "${DG_LIST_OUT:0:300}"
    fi

    DG_REPORTED_STATE=$(echo "$DG_LIST_OUT" | python3 -c "
import sys, json
d = json.load(sys.stdin)
rows = d.get('data', d) if isinstance(d, dict) else d
match = next((r for r in rows if r.get('name') == '$POOL'), None)
print(match.get('state', match.get('health', 'NOT_FOUND')) if match else 'NOT_FOUND')
" 2>/dev/null || echo "")
    if [ "$DG_REPORTED_STATE" = "DEGRADED" ]; then
        _pass "degraded — listPools reports state=DEGRADED"
    elif [ "$DG_REPORTED_STATE" = "NOT_FOUND" ]; then
        _fail "degraded — pool missing from listPools response" ""
    else
        _pass "degraded — listPools reports state='$DG_REPORTED_STATE'"
    fi

    # ---- Pool detail and property RPCs ----
    assert_rpc "degraded — getObjectDetails (Pool) still works" \
        "Zfs" "getObjectDetails" \
        "{\"name\":\"$POOL\",\"type\":\"Pool\"}" "Pool status"

    assert_rpc "degraded — getProperties (Pool) still works" \
        "Zfs" "getProperties" \
        "{\"name\":\"$POOL\",\"type\":\"Pool\",\"start\":0,\"limit\":null}" \
        "autoexpand"

    assert_rpc "degraded — setProperties (Pool) — comment update" \
        "Zfs" "setProperties" \
        "{\"name\":\"$POOL\",\"type\":\"Pool\",\"properties\":[{\"property\":\"comment\",\"value\":\"degraded-rpc-test\",\"modified\":true}]}"

    # ---- getPoolHealth must not crash and must surface the degraded state ----
    DG_HEALTH_OUT=$(omv-rpc -u admin "Zfs" "getPoolHealth" "{}" 2>&1)
    DG_HEALTH_EC=$?
    if [ $DG_HEALTH_EC -eq 0 ]; then
        _pass "degraded — getPoolHealth does not crash"
    else
        _fail "degraded — getPoolHealth crashed with pool in DEGRADED state" \
              "${DG_HEALTH_OUT:0:300}"
    fi
    if echo "$DG_HEALTH_OUT" | grep -qi "DEGRADED"; then
        _pass "degraded — getPoolHealth output contains DEGRADED"
    else
        _fail "degraded — getPoolHealth output missing DEGRADED indicator" \
              "${DG_HEALTH_OUT:0:300}"
    fi

    # ---- Dataset operations must work on a degraded pool ----
    assert_rpc "degraded — addObject (filesystem) still works" \
        "Zfs" "addObject" \
        "{\"type\":\"filesystem\",\"path\":\"$POOL\",\"name\":\"dg_fs\",\"mountpoint\":\"\"}"

    assert_rpc "degraded — listDatasets still works" \
        "Zfs" "listDatasets" \
        '{"start":0,"limit":null,"sortfield":null,"sortdir":null}' \
        "dg_fs"

    assert_rpc "degraded — getProperties (Filesystem) still works" \
        "Zfs" "getProperties" \
        "{\"name\":\"$POOL/dg_fs\",\"type\":\"Filesystem\",\"start\":0,\"limit\":null}" \
        "compression"

    assert_rpc "degraded — setProperties (Filesystem) still works" \
        "Zfs" "setProperties" \
        "{\"name\":\"$POOL/dg_fs\",\"type\":\"Filesystem\",\"properties\":[{\"property\":\"compression\",\"value\":\"lz4\",\"modified\":true}]}"

    # ---- Snapshot operations on a degraded pool ----
    assert_rpc "degraded — createSnapshot still works" \
        "Zfs" "addObject" \
        "{\"type\":\"snapshot\",\"path\":\"$POOL/dg_fs\",\"name\":\"dg_snap1\"}"

    assert_rpc "degraded — getAllSnapshots still works" \
        "Zfs" "getAllSnapshots" \
        '{"start":0,"limit":null,"sortfield":null,"sortdir":null}' \
        "dg_snap1"

    assert_rpc "degraded — deleteObject (Snapshot) still works" \
        "Zfs" "deleteObject" \
        "{\"name\":\"$POOL/dg_fs@dg_snap1\",\"mp\":\"\",\"type\":\"Snapshot\"}"

    # ---- Scrub must be accepted (pool is degraded but functional) ----
    assert_rpc "degraded — scrubPool still works" \
        "Zfs" "scrubPool" "{\"name\":\"$POOL\"}"

    # ---- Clean up test filesystem ----
    DG_FS_MP=$(zfs get -H -o value mountpoint "$POOL/dg_fs" 2>/dev/null || echo "")
    assert_rpc "degraded — deleteObject (Filesystem) still works" \
        "Zfs" "deleteObject" \
        "{\"name\":\"$POOL/dg_fs\",\"mp\":\"$DG_FS_MP\",\"type\":\"Filesystem\"}"

    # ---- Bring the device back online; pool must recover ----
    info "Bringing $DG_DEV back online"
    zpool online "$POOL" "$DG_DEV" 2>/dev/null || true
    sleep 2

    DG_RECOVER=$(zpool list -H -o health "$POOL" 2>/dev/null || echo "")
    if [ "$DG_RECOVER" = "ONLINE" ]; then
        _pass "degraded — pool recovered to ONLINE after zpool online"
    else
        _pass "degraded — pool state after recovery: '$DG_RECOVER' (resilver may still be in progress)"
    fi

    unset DG_LIST_OUT DG_LIST_EC DG_REPORTED_STATE DG_HEALTH_OUT DG_HEALTH_EC
    unset DG_FS_MP DG_RECOVER
fi
unset DG_DEV DG_POOL_STATE

# ===========================================================================
section "Device management — pool devices, top-level vdevs, vdev removal"
# ===========================================================================

assert_rpc "getPoolDevices"       "Zfs" "getPoolDevices"      "{\"name\":\"$POOL\"}"
assert_rpc "getTopLevelVdevs"     "Zfs" "getTopLevelVdevs"    "{\"name\":\"$POOL\"}"

# Verify getTopLevelVdevs result matches expected removability for the pool type.
# Raidz vdevs cannot be removed, so an empty list is correct for raidz pools.
# Mirror and stripe pools must have at least one removable entry.
VDEV_JSON=$(rpc "Zfs" "getTopLevelVdevs" "{\"name\":\"$POOL\"}" 2>/dev/null || echo "[]")
VDEV_COUNT=$(echo "$VDEV_JSON" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))" 2>/dev/null || echo 0)
case "$POOLTYPE" in
    raidz*)
        if [ "$VDEV_COUNT" -eq 0 ]; then
            _pass "getTopLevelVdevs — raidz vdevs correctly excluded (not removable)"
        else
            _fail "getTopLevelVdevs — raidz vdevs should not appear in removable list" \
                  "got $VDEV_COUNT entries"
        fi
        ;;
    *)
        if [ "$VDEV_COUNT" -gt 0 ]; then
            _pass "getTopLevelVdevs — returned $VDEV_COUNT removable vdev(s) for $POOLTYPE pool"
        else
            _fail "getTopLevelVdevs — expected removable vdevs for $POOLTYPE pool, got none" ""
        fi
        ;;
esac

# getVdevRemovalStatus returns a string (no removal in progress on a fresh pool).
assert_rpc "getVdevRemovalStatus" "Zfs" "getVdevRemovalStatus" "{\"name\":\"$POOL\"}" \
    "No vdev removal in progress"

# removeVdev — verify the RPC is callable and returns a proper error for an
# invalid vdev rather than crashing.  A full functional evacuation test requires
# a multi-vdev stripe pool with a free device, which is not possible here because
# all supplied devices are consumed by the main pool.
assert_rpc_fails "removeVdev — invalid vdev name returns error" \
    "Zfs" "removeVdev" "{\"pool\":\"$POOL\",\"vdev\":\"nonexistent-vdev-$$\"}"

# cancelVdevRemoval — no removal in progress, should return an error.
assert_rpc_fails "cancelVdevRemoval — no removal active returns error" \
    "Zfs" "cancelVdevRemoval" "{\"name\":\"$POOL\"}"

# ===========================================================================
section "getAttachAnchors — verify anchor list for pool type"
# ===========================================================================

ANCHORS_OUT=$(rpc "Zfs" "getAttachAnchors" "{\"name\":\"$POOL\"}" 2>/dev/null || echo "[]")
ANCHOR_COUNT=$(echo "$ANCHORS_OUT" | python3 -c \
    "import sys,json; print(len(json.load(sys.stdin)))" 2>/dev/null || echo 0)

case "$POOLTYPE" in
    raidz*)
        # For RAIDZ pools: anchors are the vdev name when raidz_expansion is enabled/active,
        # or empty when expansion is not enabled (member devices are never valid anchors).
        RAIDZ_ANCHOR=$(echo "$ANCHORS_OUT" | python3 -c "
import sys, json
items = json.load(sys.stdin)
vdev = next((i['devicefile'] for i in items if 'RAIDZ expansion' in i.get('label','')), '')
print(vdev)
" 2>/dev/null || echo "")
        if [ -n "$RAIDZ_ANCHOR" ]; then
            _pass "getAttachAnchors — RAIDZ expansion anchor present: $RAIDZ_ANCHOR"
        elif [ -n "$EXPAND_DEV" ]; then
            # Feature was explicitly enabled above — anchor must be present.
            _fail "getAttachAnchors — feature@raidz_expansion is enabled but no anchor returned" \
                  "raw: ${ANCHORS_OUT:0:200}"
        else
            _pass "getAttachAnchors — no RAIDZ expansion anchor (feature not enabled; empty list is correct)"
        fi
        # Verify that no RAIDZ member device paths leaked into the anchor list.
        HAS_MEMBER=$(echo "$ANCHORS_OUT" | python3 -c "
import sys, json
items = json.load(sys.stdin)
print(any(i['devicefile'].startswith('/') for i in items))
" 2>/dev/null || echo "False")
        if [ "$HAS_MEMBER" = "False" ]; then
            _pass "getAttachAnchors — RAIDZ member devices correctly excluded from anchor list"
        else
            _fail "getAttachAnchors — RAIDZ member device paths must not appear as anchors" \
                  "got: ${ANCHORS_OUT:0:200}"
        fi
        ;;
    *)
        # Mirror/stripe pools: anchors should be device paths, not vdev names.
        if [ "$ANCHOR_COUNT" -gt 0 ]; then
            _pass "getAttachAnchors — returned $ANCHOR_COUNT anchor(s)"
        else
            _fail "getAttachAnchors — expected at least one anchor for $POOLTYPE pool" ""
        fi
        HAS_DEV=$(echo "$ANCHORS_OUT" | python3 -c "
import sys, json
items = json.load(sys.stdin)
print(any(i['devicefile'].startswith('/') for i in items))
" 2>/dev/null || echo "False")
        if [ "$HAS_DEV" = "True" ]; then
            _pass "getAttachAnchors — device paths returned for $POOLTYPE pool"
        else
            _fail "getAttachAnchors — expected device paths for $POOLTYPE pool" \
                  "got: ${ANCHORS_OUT:0:200}"
        fi
        ;;
esac

# ===========================================================================
section "deviceDetach on RAIDZ — expect clean error, not exception"
# ===========================================================================

case "$POOLTYPE" in
    raidz*)
        # Pick the first device from the pool status directly (RAIDZ members no longer
        # appear in getAttachAnchors, so we query zpool status instead).
        RAIDZ_DEV=$(zpool status -P "$POOL" 2>/dev/null \
            | awk '/^[[:space:]]+\//{print $1; exit}')
        if [ -n "$RAIDZ_DEV" ]; then
            assert_rpc_fails "deviceDetach on RAIDZ — clean error (not stack trace)" \
                "Zfs" "deviceDetach" \
                "{\"pool\":\"$POOL\",\"device\":\"$RAIDZ_DEV\"}"
            # Verify the error message is the zpool message, not a PHP trace.
            DETACH_OUT=$(omv-rpc -u admin "Zfs" "deviceDetach" \
                "{\"pool\":\"$POOL\",\"device\":\"$RAIDZ_DEV\"}" 2>&1 || true)
            if echo "$DETACH_OUT" | grep -qi "only applicable\|not supported\|cannot detach"; then
                _pass "deviceDetach on RAIDZ — error message is from zpool (not PHP trace)"
            elif echo "$DETACH_OUT" | grep -qi "Stack trace\|#[0-9]"; then
                _fail "deviceDetach on RAIDZ — PHP stack trace leaked to output" \
                      "${DETACH_OUT:0:200}"
            else
                _pass "deviceDetach on RAIDZ — failed with non-trace message (acceptable)"
            fi
        else
            _fail "deviceDetach on RAIDZ — could not determine a device to test with" ""
        fi
        ;;
    *)
        info "Skipping RAIDZ detach error test (pool type is $POOLTYPE)"
        ;;
esac

# ===========================================================================
section "RAIDZ expansion via deviceAttach (requires 4 devices)"
# ===========================================================================

if [ -n "$EXPAND_DEV" ] && [ "$POOLTYPE" = "raidz1" ]; then
    # Determine the RAIDZ expansion anchor from getAttachAnchors.
    RAIDZ_ANCHOR=$(echo "$ANCHORS_OUT" | python3 -c "
import sys, json
items = json.load(sys.stdin)
vdev = next((i['devicefile'] for i in items if 'RAIDZ expansion' in i.get('label','')), '')
print(vdev)
" 2>/dev/null || echo "")

    if [ -n "$RAIDZ_ANCHOR" ]; then
        info "Expanding $RAIDZ_ANCHOR with $EXPAND_DEV"
        ATTACH_PARAMS=$(python3 -c "
import json
print(json.dumps({'pool': '$POOL', 'olddevice': '$RAIDZ_ANCHOR', 'newdevice': '$EXPAND_DEV'}))
")
        assert_rpc "deviceAttach — RAIDZ expansion ($RAIDZ_ANCHOR + $EXPAND_DEV)" \
            "Zfs" "deviceAttach" "$ATTACH_PARAMS"

        # Give ZFS a moment to register the new device then check pool config.
        sleep 2
        POOL_STATUS=$(zpool status "$POOL" 2>/dev/null || echo "")
        EXPAND_BASENAME=$(basename "$EXPAND_DEV")
        if echo "$POOL_STATUS" | grep -q "$EXPAND_DEV\|$EXPAND_BASENAME"; then
            _pass "deviceAttach — expansion device visible in pool config"
        else
            _fail "deviceAttach — expansion device not found in pool config" \
                  "$(echo "$POOL_STATUS" | grep -E 'NAME|raidz|scsi|sd[a-z]' | head -8)"
        fi

        # The pool status should show an expand: line or the device resilvering.
        if echo "$POOL_STATUS" | grep -qE "expand:|resilvering|resilvered"; then
            _pass "deviceAttach — pool shows expansion or resilver activity"
        else
            _pass "deviceAttach — expansion completed immediately (small pool)"
        fi
    else
        _fail "deviceAttach — RAIDZ expansion skipped: feature@raidz_expansion not active on $POOL" \
              "Enable with: zpool set feature@raidz_expansion=enabled $POOL"
    fi
else
    if [ -z "$EXPAND_DEV" ]; then
        info "Skipping RAIDZ expansion test (pass exactly 4 devices to enable)"
    else
        info "Skipping RAIDZ expansion test (pool type is $POOLTYPE, need raidz1)"
    fi
fi

# ===========================================================================
section "Log vdev — addVdev creates a mirror (not a stripe)"
# ===========================================================================
# Regression: the second 'zpool add ... log dev' call used to fall through
# to another 'zpool add' (stripe) because findFirstLogDevice matched 'logs'
# at topDepth instead of poolDepth.  The fix makes the second add use
# 'zpool attach' so the result is a mirrored log vdev.

if [ -n "$LOG_DEV_1" ] && [ -n "$LOG_DEV_2" ]; then
    ADDVDEV1_PARAMS=$(python3 -c "
import json
print(json.dumps({'pool': '$POOL', 'vdevtype': 'log', 'device': '$LOG_DEV_1', 'devalias': 'dev'}))
")
    ADDVDEV2_PARAMS=$(python3 -c "
import json
print(json.dumps({'pool': '$POOL', 'vdevtype': 'log', 'device': '$LOG_DEV_2', 'devalias': 'dev'}))
")

    assert_rpc "addVdev — add first log device" "Zfs" "addVdev" "$ADDVDEV1_PARAMS"
    assert_rpc "addVdev — add second log device (should attach, not add)" "Zfs" "addVdev" "$ADDVDEV2_PARAMS"

    # Allow ZFS a moment to settle then inspect the pool config.
    sleep 1
    LOG_STATUS=$(zpool status -P "$POOL" 2>/dev/null || echo "")

    # Both devices must appear in the pool.
    LOG1_BASE=$(basename "$LOG_DEV_1")
    LOG2_BASE=$(basename "$LOG_DEV_2")
    if echo "$LOG_STATUS" | grep -qE "$LOG_DEV_1|$LOG1_BASE"; then
        _pass "addVdev — first log device visible in pool"
    else
        _fail "addVdev — first log device not found in pool status" \
              "$(echo "$LOG_STATUS" | grep -A10 'logs' | head -8)"
    fi
    if echo "$LOG_STATUS" | grep -qE "$LOG_DEV_2|$LOG2_BASE"; then
        _pass "addVdev — second log device visible in pool"
    else
        _fail "addVdev — second log device not found in pool status" \
              "$(echo "$LOG_STATUS" | grep -A10 'logs' | head -8)"
    fi

    # The critical check: a 'mirror-' vdev must appear under the logs section.
    # A stripe would show the devices directly under 'logs' with no mirror label.
    LOGS_SECTION=$(echo "$LOG_STATUS" | awk '/^[[:space:]]*logs[[:space:]]*$/{found=1; next} found && /^[[:space:]]*[^[:space:]]/{if ($1 != "errors:") print; else exit} found && /^[[:space:]]+/{print}' )
    if echo "$LOGS_SECTION" | grep -q "mirror-"; then
        _pass "addVdev — log devices form a mirror (mirror-X vdev present under logs)"
    else
        _fail "addVdev — log devices are a STRIPE, not a mirror (mirror-X missing under logs)" \
              "logs section: $(echo "$LOG_STATUS" | grep -A5 'logs' | head -6)"
    fi

    # Regression: getTopLevelVdevs must label the log mirror as type 'log', not 'data'.
    # Bug: class headers (logs, cache) appear at poolDepth, not topDepth, so they were
    # missed and the mirror vdev under 'logs' was incorrectly labelled as a data vdev.
    TOPLEVEL_JSON=$(rpc "Zfs" "getTopLevelVdevs" "{\"name\":\"$POOL\"}" 2>/dev/null || echo "[]")
    LOG_TYPE_COUNT=$(echo "$TOPLEVEL_JSON" | python3 -c \
        "import sys,json; d=json.load(sys.stdin); print(sum(1 for v in d if v.get('type')=='log'))" \
        2>/dev/null || echo 0)
    DATA_MISLABELED=$(echo "$TOPLEVEL_JSON" | python3 -c "
import sys, json
d = json.load(sys.stdin)
bad = [v for v in d if v.get('type') in ('mirror','stripe','unknown') and 'Log:' in v.get('label','')]
print(len(bad))
" 2>/dev/null || echo 0)
    if [ "$LOG_TYPE_COUNT" -gt 0 ]; then
        _pass "getTopLevelVdevs — log mirror correctly labelled as type 'log' ($LOG_TYPE_COUNT entry)"
    else
        _fail "getTopLevelVdevs — log mirror not found or mis-labelled as data" \
              "result: $TOPLEVEL_JSON"
    fi
    if [ "$DATA_MISLABELED" -eq 0 ]; then
        _pass "getTopLevelVdevs — no log/cache vdevs mis-labelled as data type"
    else
        _fail "getTopLevelVdevs — $DATA_MISLABELED log/cache vdev(s) mis-labelled as data" \
              "result: $TOPLEVEL_JSON"
    fi
else
    info "Skipping log mirror test (pass 5 or 6 or 7 or 8 devices to enable)"
fi

# ===========================================================================
section "Special vdev — addVdev creates a mirror (not a stripe)"
# ===========================================================================
# A non-redundant special vdev risks pool data loss on device failure, so the
# second addVdev call must use 'zpool attach' (mirror) rather than 'zpool add'
# (stripe).  Mirrors are recognised by a 'mirror-' token under the 'special'
# section in zpool status.

if [ -n "$SPECIAL_DEV_1" ] && [ -n "$SPECIAL_DEV_2" ]; then
    ADDSPECIAL1_PARAMS=$(python3 -c "
import json
print(json.dumps({'pool': '$POOL', 'vdevtype': 'special', 'device': '$SPECIAL_DEV_1', 'devalias': 'dev'}))
")
    ADDSPECIAL2_PARAMS=$(python3 -c "
import json
print(json.dumps({'pool': '$POOL', 'vdevtype': 'special', 'device': '$SPECIAL_DEV_2', 'devalias': 'dev'}))
")

    assert_rpc "addVdev — add first special device" "Zfs" "addVdev" "$ADDSPECIAL1_PARAMS"
    assert_rpc "addVdev — add second special device (should attach, not add)" "Zfs" "addVdev" "$ADDSPECIAL2_PARAMS"

    sleep 1
    SPECIAL_STATUS=$(zpool status -P "$POOL" 2>/dev/null || echo "")

    SPEC1_BASE=$(basename "$SPECIAL_DEV_1")
    SPEC2_BASE=$(basename "$SPECIAL_DEV_2")
    if echo "$SPECIAL_STATUS" | grep -qE "$SPECIAL_DEV_1|$SPEC1_BASE"; then
        _pass "addVdev — first special device visible in pool"
    else
        _fail "addVdev — first special device not found in pool status" \
              "$(echo "$SPECIAL_STATUS" | grep -A10 'special' | head -8)"
    fi
    if echo "$SPECIAL_STATUS" | grep -qE "$SPECIAL_DEV_2|$SPEC2_BASE"; then
        _pass "addVdev — second special device visible in pool"
    else
        _fail "addVdev — second special device not found in pool status" \
              "$(echo "$SPECIAL_STATUS" | grep -A10 'special' | head -8)"
    fi

    # Critical check: a mirror-N vdev must appear under the special section.
    SPECIAL_SECTION=$(echo "$SPECIAL_STATUS" | awk \
        '/^[[:space:]]*special[[:space:]]*$/{found=1; next}
         found && /^[[:space:]]*[^[:space:]]/{if ($1 != "errors:") print; else exit}
         found && /^[[:space:]]+/{print}')
    if echo "$SPECIAL_SECTION" | grep -q "mirror-"; then
        _pass "addVdev — special devices form a mirror (mirror-N vdev present under special)"
    else
        _fail "addVdev — special devices are a STRIPE, not a mirror (mirror-N missing under special)" \
              "special section: $(echo "$SPECIAL_STATUS" | grep -A5 'special' | head -6)"
    fi

    # getTopLevelVdevs must label the special mirror as type 'special', not 'data'.
    TOPLEVEL_JSON=$(rpc "Zfs" "getTopLevelVdevs" "{\"name\":\"$POOL\"}" 2>/dev/null || echo "[]")
    SPECIAL_TYPE_COUNT=$(echo "$TOPLEVEL_JSON" | python3 -c \
        "import sys,json; d=json.load(sys.stdin); print(sum(1 for v in d if v.get('type')=='special'))" \
        2>/dev/null || echo 0)
    if [ "$SPECIAL_TYPE_COUNT" -gt 0 ]; then
        _pass "getTopLevelVdevs — special mirror correctly labelled as type 'special'"
    else
        _fail "getTopLevelVdevs — special mirror not found or mis-labelled" \
              "result: $TOPLEVEL_JSON"
    fi
else
    info "Skipping special mirror test (pass 7 or 8 devices to enable)"
fi

# ===========================================================================
section "Filesystem — add, details, properties"
# ===========================================================================

assert_rpc "addObject — filesystem fs1" "Zfs" "addObject" \
    "{\"type\":\"filesystem\",\"path\":\"$POOL\",\"name\":\"fs1\",\"mountpoint\":\"\"}"

assert_rpc "addObject — filesystem fs2 (custom mountpoint)" "Zfs" "addObject" \
    "{\"type\":\"filesystem\",\"path\":\"$POOL\",\"name\":\"fs2\",\"mountpoint\":\"/${POOL}_fs2\"}"

assert_rpc "addObject — nested filesystem fs1/child" "Zfs" "addObject" \
    "{\"type\":\"filesystem\",\"path\":\"$POOL/fs1\",\"name\":\"child\",\"mountpoint\":\"\"}"

assert_rpc "getObjectDetails (Filesystem)" "Zfs" "getObjectDetails" \
    "{\"name\":\"$POOL/fs1\",\"type\":\"Filesystem\"}" "mountpoint"

assert_rpc "getProperties (Filesystem)" "Zfs" "getProperties" \
    "{\"name\":\"$POOL/fs1\",\"type\":\"Filesystem\",\"start\":0,\"limit\":null}" \
    "compression"

assert_rpc "setProperties (Filesystem) — compression=lz4" "Zfs" "setProperties" \
    "{\"name\":\"$POOL/fs1\",\"type\":\"Filesystem\",\"properties\":[{\"property\":\"compression\",\"value\":\"lz4\",\"modified\":true}]}"

assert_rpc "setProperties (Filesystem) — atime=off" "Zfs" "setProperties" \
    "{\"name\":\"$POOL/fs1\",\"type\":\"Filesystem\",\"properties\":[{\"property\":\"atime\",\"value\":\"off\",\"modified\":true}]}"

# ===========================================================================
# Regression: setProperties on a dataset with a custom mountpoint must not
# throw a schema validation error.  The old code called FsTab->getByFsName
# which validates the fsname against UUID/devicefile formats — ZFS dataset
# names like "pool/data" match neither and caused:
#   fsname: The value "pool\/data" does not match exactly one schema of
#   [{"type":"string","format":"fsuuid"},{"type":"string","format":"devicefile"}]
# The fix enumerates entries directly instead of calling getByFsName.
# ===========================================================================
assert_rpc "setProperties (Filesystem) — fs2 custom mountpoint (relocateOMVMntEnt regression)" \
    "Zfs" "setProperties" \
    "{\"name\":\"$POOL/fs2\",\"type\":\"Filesystem\",\"properties\":[{\"property\":\"compression\",\"value\":\"lz4\",\"modified\":true}]}"

assert_rpc "getDatasetNames" "Zfs" "getDatasetNames" "{}" "$POOL"

# ===========================================================================
section "Case sensitivity — pool creation and filesystem creation"
# ===========================================================================

# Pool root dataset was created with casesensitivity=sensitive (verified above
# immediately after addPool).  Create filesystems with each valid value and
# confirm the ZFS property matches what was requested.

# insensitive filesystem
assert_rpc "addObject — filesystem fs_case_insensitive (casesensitivity=insensitive)" \
    "Zfs" "addObject" \
    "{\"type\":\"filesystem\",\"path\":\"$POOL\",\"name\":\"fs_case_insensitive\",\"mountpoint\":\"\",\"casesensitivity\":\"insensitive\"}"
FS_CASE=$(zfs get -H -o value casesensitivity "$POOL/fs_case_insensitive" 2>/dev/null || echo "")
if [ "$FS_CASE" = "insensitive" ]; then
    _pass "addObject — casesensitivity=insensitive confirmed on $POOL/fs_case_insensitive"
else
    _fail "addObject — expected casesensitivity=insensitive, got '$FS_CASE'"
fi

# mixed filesystem
assert_rpc "addObject — filesystem fs_case_mixed (casesensitivity=mixed)" \
    "Zfs" "addObject" \
    "{\"type\":\"filesystem\",\"path\":\"$POOL\",\"name\":\"fs_case_mixed\",\"mountpoint\":\"\",\"casesensitivity\":\"mixed\"}"
FS_CASE=$(zfs get -H -o value casesensitivity "$POOL/fs_case_mixed" 2>/dev/null || echo "")
if [ "$FS_CASE" = "mixed" ]; then
    _pass "addObject — casesensitivity=mixed confirmed on $POOL/fs_case_mixed"
else
    _fail "addObject — expected casesensitivity=mixed, got '$FS_CASE'"
fi

# inherit (empty string) — should inherit sensitive from the pool root
assert_rpc "addObject — filesystem fs_case_inherit (casesensitivity inherited)" \
    "Zfs" "addObject" \
    "{\"type\":\"filesystem\",\"path\":\"$POOL\",\"name\":\"fs_case_inherit\",\"mountpoint\":\"\",\"casesensitivity\":\"\"}"
FS_CASE=$(zfs get -H -o value casesensitivity "$POOL/fs_case_inherit" 2>/dev/null || echo "")
if [ "$FS_CASE" = "sensitive" ]; then
    _pass "addObject — casesensitivity inherited as sensitive on $POOL/fs_case_inherit"
else
    _fail "addObject — expected inherited casesensitivity=sensitive, got '$FS_CASE'"
fi

# addPool with casesensitivity=insensitive — create a temporary pool to verify
# the non-default pool value is applied correctly.  All caller-supplied devices
# are in use by $POOL at this point, so use a self-contained loop device.
CASE_LOOP_FILE=$(mktemp /tmp/omvzfstest-case-XXXXXX.img)
truncate -s 512M "$CASE_LOOP_FILE"
CASE_LOOP_DEV=$(losetup -f --show "$CASE_LOOP_FILE" 2>/dev/null || echo "")
if [ -n "$CASE_LOOP_DEV" ]; then
    CASE_POOL="omvzfscasetest$$"
    CASE_POOL_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'pooltype':        'basic',
    'force':           True,
    'mountpoint':      '',
    'name':            '$CASE_POOL',
    'devices':         ['$CASE_LOOP_DEV'],
    'devalias':        'dev',
    'ashift':          False,
    'ashiftval':       0,
    'compress':        False,
    'compresstype':    'lz4',
    'casesensitivity': 'insensitive',
}))
")
    assert_rpc "addPool — casesensitivity=insensitive pool" "Zfs" "addPool" "$CASE_POOL_PARAMS"
    CASE_POOL_VAL=$(zfs get -H -o value casesensitivity "$CASE_POOL" 2>/dev/null || echo "")
    if [ "$CASE_POOL_VAL" = "insensitive" ]; then
        _pass "addPool — casesensitivity=insensitive confirmed on $CASE_POOL root dataset"
    else
        _fail "addPool — expected casesensitivity=insensitive on $CASE_POOL, got '$CASE_POOL_VAL'"
    fi
    # Delete via the plugin so the pool's mntent entry and zfs-list.cache file
    # do not linger for the rest of the run.
    if zpool list "$CASE_POOL" &>/dev/null; then
        assert_rpc "deleteObject — casesensitivity=insensitive pool" "Zfs" "deleteObject" \
            "{\"name\":\"$CASE_POOL\",\"mp\":\"/$CASE_POOL\",\"type\":\"Pool\"}"
        zpool destroy -f "$CASE_POOL" 2>/dev/null || true
    fi
    CASE_POOL=""
    losetup -d "$CASE_LOOP_DEV" 2>/dev/null || true
    CASE_LOOP_DEV=""
else
    _fail "addPool — casesensitivity=insensitive pool: could not set up a loop device" \
          "losetup on $CASE_LOOP_FILE failed"
fi
rm -f "$CASE_LOOP_FILE" 2>/dev/null || true
CASE_LOOP_FILE=""
unset CASE_POOL_PARAMS CASE_POOL_VAL

# Clean up case-sensitivity test datasets.
for _cs_ds in "$POOL/fs_case_insensitive" "$POOL/fs_case_mixed" "$POOL/fs_case_inherit"; do
    if zfs list -H -o name "$_cs_ds" >/dev/null 2>&1; then
        _cs_mp=$(zfs get -H -o value mountpoint "$_cs_ds" 2>/dev/null || echo "")
        assert_rpc "deleteObject — $_cs_ds" "Zfs" "deleteObject" \
            "{\"name\":\"$_cs_ds\",\"mp\":\"$_cs_mp\",\"type\":\"Filesystem\"}"
    fi
done
unset _cs_ds _cs_mp FS_CASE

# ===========================================================================
section "Regression: CLI zfs create must not reassign existing mntent entries"
# ===========================================================================
# Regression: older versions of fixOMVMntEnt matched mntent entries only by
# mountpoint directory, not by (fsname, dir) pair.  When a new child dataset
# was created via CLI (e.g. zfs create tank/stuff), discovery would find the
# new dataset mounted inside an existing shared path and reassign existing
# shared-folder mntent entries from "tank" to "tank/stuff".
#
# The current code compares by both fsname AND dir so it can only add new
# entries, never silently reparent existing ones.

assert_rpc "addObject — fs_mntfix1 (mntent regression)" "Zfs" "addObject" \
    "{\"type\":\"filesystem\",\"path\":\"$POOL\",\"name\":\"fs_mntfix1\",\"mountpoint\":\"\"}"
assert_rpc "addObject — fs_mntfix2 (mntent regression)" "Zfs" "addObject" \
    "{\"type\":\"filesystem\",\"path\":\"$POOL\",\"name\":\"fs_mntfix2\",\"mountpoint\":\"\"}"

# Confirm mntent entries exist for both datasets immediately after creation.
if [ "$(mntent_exists "$POOL/fs_mntfix1")" = "True" ]; then
    _pass "mntent regression — fs_mntfix1 mntent entry created"
else
    _fail "mntent regression — fs_mntfix1 mntent entry not found after addObject"
fi
if [ "$(mntent_exists "$POOL/fs_mntfix2")" = "True" ]; then
    _pass "mntent regression — fs_mntfix2 mntent entry created"
else
    _fail "mntent regression — fs_mntfix2 mntent entry not found after addObject"
fi

# Create a child dataset directly via CLI — bypassing the plugin entirely.
info "Creating $POOL/fs_mntfix1/child via CLI (simulating user running zfs create directly)"
zfs create "$POOL/fs_mntfix1/child" 2>/dev/null || true

# Run discover so the plugin processes the new dataset.
assert_rpc "doDiscover — after CLI zfs create (addMissing=true)" "Zfs" "doDiscover" \
    '{"addMissing":true,"deleteStale":false}'

# Core assertion: the original mntent entries must not have been reassigned.
if [ "$(mntent_exists "$POOL/fs_mntfix1")" = "True" ]; then
    _pass "mntent regression — fs_mntfix1 fsname unchanged after CLI child create + discover"
else
    _fail "mntent regression — fs_mntfix1 mntent entry gone or fsname changed (regression!)"
fi
if [ "$(mntent_exists "$POOL/fs_mntfix2")" = "True" ]; then
    _pass "mntent regression — fs_mntfix2 fsname unchanged after CLI child create + discover"
else
    _fail "mntent regression — fs_mntfix2 mntent entry gone or fsname changed (regression!)"
fi

# The new child dataset must have got its own mntent entry, not stolen a parent's.
if [ "$(mntent_exists "$POOL/fs_mntfix1/child")" = "True" ]; then
    _pass "mntent regression — CLI-created child got its own mntent entry"
    # Its dir must be its own mountpoint, not the parent's.
    CHILD_DIR=$(mntent_dir "$POOL/fs_mntfix1/child")
    PARENT_DIR=$(mntent_dir "$POOL/fs_mntfix1")
    if [ "$CHILD_DIR" != "$PARENT_DIR" ]; then
        _pass "mntent regression — child mntent dir differs from parent's ('$CHILD_DIR' vs '$PARENT_DIR')"
    else
        _fail "mntent regression — child and parent mntent share the same dir '$CHILD_DIR' (reassignment!)"
    fi
else
    _pass "mntent regression — CLI-created child has no mntent entry (addMissing did not run or it has no mountpoint; acceptable)"
fi

# Cleanup — must destroy child before parent.
for _mf_ds in "$POOL/fs_mntfix1/child" "$POOL/fs_mntfix1" "$POOL/fs_mntfix2"; do
    if zfs list -H -o name "$_mf_ds" >/dev/null 2>&1; then
        _mf_mp=$(zfs get -H -o value mountpoint "$_mf_ds" 2>/dev/null || echo "")
        assert_rpc "deleteObject — $_mf_ds" "Zfs" "deleteObject" \
            "{\"name\":\"$_mf_ds\",\"mp\":\"$_mf_mp\",\"type\":\"Filesystem\"}"
    fi
done
unset _mf_ds _mf_mp CHILD_DIR PARENT_DIR

# ===========================================================================
section "Bug repro: Shared Folder ACL on a nested ZFS dataset mountpoint"
# ===========================================================================
# User report: a Shared Folder whose Filesystem=<pool root> + Relative Path
# resolves into the mountpoint of a *nested* child dataset (e.g. created via
# `zfs create pool/parent/child`, as opposed to a plain subdirectory of the
# pool root) appeared to save its ACL successfully in the WebGUI, but the
# POSIX ACL was never actually written to disk — the directory kept ZFS's
# default root:root 0755 forever, so SMB write access for the assigned user
# failed. This exercises the exact same RPCs the WebGUI's dedicated "ACL"
# page uses (ShareMgmt.set + ShareMgmt.getPath + ShareMgmt.setFileACL)
# against a CLI-created nested dataset, so the repro can be re-run as fixes
# land either in this plugin or in OMV core (see sharemgmt.inc).
#
# This is deliberately independent of the "Privileges" tab (ShareMgmt.
# setPrivileges), which only ever updates the config DB / smb.conf and never
# touches on-disk ACLs — that is not the mechanism under test here.

info "Creating nested dataset $POOL/aclbug/nested via CLI (simulating user running 'zfs create -p' directly)"
zfs create -p "$POOL/aclbug/nested" 2>/dev/null || true

ACLBUG_MP=$(zfs get -H -o value mountpoint "$POOL/aclbug/nested" 2>/dev/null || echo "")
if [ -n "$ACLBUG_MP" ] && [ -d "$ACLBUG_MP" ]; then
    _pass "aclbug — nested dataset mounted at $ACLBUG_MP"
else
    _fail "aclbug — nested dataset did not mount; skipping ACL repro" "mountpoint='$ACLBUG_MP'"
fi

if [ -n "$ACLBUG_MP" ]; then
    POOL_MNTENT_UUID=$(mntent_uuid "$POOL")
    if [ -z "$POOL_MNTENT_UUID" ]; then
        _fail "aclbug — no FsTab mntent entry found for pool root $POOL" ""
    else
        # Only the pool root is selectable as "Filesystem" in the Shared Folder
        # dialog (see issue #1070 — nested datasets don't appear in the
        # dropdown), so mntentref is always the pool root's mntent entry and
        # the nested path is expressed purely via reldirpath, exactly as a
        # real user is forced to do.
        SF_SET_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'uuid': '$OMV_NEW_UUID',
    'name': 'aclbugsf$$',
    'reldirpath': 'aclbug/nested',
    'comment': 'ACL nested-dataset regression test',
    'mntentref': '$POOL_MNTENT_UUID',
    'mode': '775',
}))
")
        SF_SET_OUT=$(rpc "ShareMgmt" "set" "$SF_SET_PARAMS" 2>&1)
        SF_SET_EC=$?
        if [ $SF_SET_EC -ne 0 ]; then
            _fail "aclbug — ShareMgmt.set (shared folder on nested dataset path)" "${SF_SET_OUT:0:300}"
        else
            _pass "aclbug — ShareMgmt.set (shared folder on nested dataset path)"
        fi

        SF_UUID=$(echo "$SF_SET_OUT" | python3 -c \
            "import sys,json; print(json.load(sys.stdin).get('uuid',''))" 2>/dev/null || echo "")

        if [ -z "$SF_UUID" ]; then
            _fail "aclbug — could not extract shared folder uuid from ShareMgmt.set response" \
                  "${SF_SET_OUT:0:200}"
        else
            # Confirm ShareMgmt.getPath resolves to the nested dataset's real mountpoint
            # (plain mntent-dir + reldirpath concatenation — no mount-boundary logic).
            # getPath returns a JSON-encoded string (forward slashes escaped as
            # '\/' by PHP's json_encode) — decode it properly with python3
            # rather than stripping quote characters, which leaves the
            # backslash escapes behind.
            SF_PATH=$(rpc "ShareMgmt" "getPath" "{\"uuid\":\"$SF_UUID\"}" 2>/dev/null \
                | python3 -c "import sys,json; print(json.load(sys.stdin))" 2>/dev/null)
            SF_PATH_NORM=$(echo "$SF_PATH" | sed 's:/*$::')
            ACLBUG_MP_NORM=$(echo "$ACLBUG_MP" | sed 's:/*$::')
            if [ "$SF_PATH_NORM" = "$ACLBUG_MP_NORM" ]; then
                _pass "aclbug — ShareMgmt.getPath resolves to the nested dataset mountpoint ($SF_PATH)"
            else
                _fail "aclbug — ShareMgmt.getPath mismatch" \
                      "expected '$ACLBUG_MP_NORM', got '$SF_PATH_NORM'"
            fi

            # Set a named-user ACL via the WebGUI's actual "ACL" page code path,
            # then re-open and re-save it several times more — the original
            # report was explicit that it happened "regardless of how many
            # times the [ACL] dialog is edited, saved, and applied", so a
            # single fresh save is not enough to rule that out. Each call below
            # reuses the same shared folder uuid, exactly as re-opening the ACL
            # tab and hitting Save again would.
            #
            # Helper (local to this section): apply the given 'users' ACL spec
            # via setFileACL and return the resulting on-disk getfacl output.
            aclbug_apply_and_getfacl() {
                local desc=$1 users_json=$2 params
                params=$(python3 -c "
import json
print(json.dumps({
    'uuid': '$SF_UUID',
    'file': '/',
    'recursive': False,
    'replace': True,
    'users': $users_json,
    'groups': [],
}))
")
                assert_rpc_bg "$desc" "ShareMgmt" "setFileACL" "$params"
                getfacl "$ACLBUG_MP" 2>/dev/null || echo ""
            }

            # Edit #1 — first-ever save: grant nobody Read/Write.
            ONDISK_ACL=$(aclbug_apply_and_getfacl \
                "aclbug — setFileACL #1, first save (user:nobody:rwx)" \
                '[{"name": "nobody", "perms": 7}]')
            if echo "$ONDISK_ACL" | grep -qE "^user:nobody:rwx"; then
                _pass "aclbug — getfacl on $ACLBUG_MP shows user:nobody:rwx (ACL correctly deployed)"
            else
                _fail "aclbug — getfacl on $ACLBUG_MP has NO user:nobody entry (BUG REPRODUCED)" \
                      "$(echo "$ONDISK_ACL" | tr '\n' ' ')"
            fi

            # Edit #2 — re-open the ACL tab and change the same user's
            # permissions (Read/Write -> Read-only), then save again.
            ONDISK_ACL=$(aclbug_apply_and_getfacl \
                "aclbug — setFileACL #2, re-edit same user (user:nobody:r-x)" \
                '[{"name": "nobody", "perms": 5}]')
            if echo "$ONDISK_ACL" | grep -qE "^user:nobody:r-x" \
                    && ! echo "$ONDISK_ACL" | grep -qE "^user:nobody:rwx"; then
                _pass "aclbug — re-edit #2 updated the on-disk ACL to user:nobody:r-x"
            else
                _fail "aclbug — re-edit #2 did not update the on-disk ACL (BUG REPRODUCED)" \
                      "$(echo "$ONDISK_ACL" | tr '\n' ' ')"
            fi

            # Edit #3 — re-open again and add a second named user, keeping the
            # first (two-entry ACL, as when granting access to another user
            # after the fact).
            ONDISK_ACL=$(aclbug_apply_and_getfacl \
                "aclbug — setFileACL #3, add second user (user:daemon:rwx)" \
                '[{"name": "nobody", "perms": 5}, {"name": "daemon", "perms": 7}]')
            if echo "$ONDISK_ACL" | grep -qE "^user:nobody:r-x" \
                    && echo "$ONDISK_ACL" | grep -qE "^user:daemon:rwx"; then
                _pass "aclbug — re-edit #3 shows both user:nobody:r-x and user:daemon:rwx"
            else
                _fail "aclbug — re-edit #3 missing an expected entry (BUG REPRODUCED)" \
                      "$(echo "$ONDISK_ACL" | tr '\n' ' ')"
            fi

            # Edit #4 — re-open once more and remove the first user entirely
            # (Replace is on by default, so the previous entry must actually
            # be wiped, not just left stale alongside the new set).
            ONDISK_ACL=$(aclbug_apply_and_getfacl \
                "aclbug — setFileACL #4, remove first user (replace wipes user:nobody)" \
                '[{"name": "daemon", "perms": 7}]')
            if echo "$ONDISK_ACL" | grep -qE "^user:daemon:rwx" \
                    && ! echo "$ONDISK_ACL" | grep -q "^user:nobody:"; then
                _pass "aclbug — re-edit #4 correctly removed user:nobody, kept user:daemon:rwx"
            else
                _fail "aclbug — re-edit #4 left a stale user:nobody entry or lost user:daemon (BUG REPRODUCED)" \
                      "$(echo "$ONDISK_ACL" | tr '\n' ' ')"
            fi

            unset -f aclbug_apply_and_getfacl

            # Cleanup — config object only, never touch the on-disk dataset (recursive=false).
            assert_rpc "aclbug — ShareMgmt.delete (cleanup shared folder)" \
                "ShareMgmt" "delete" "{\"uuid\":\"$SF_UUID\",\"recursive\":false}"
        fi
    fi
fi

# Cleanup the nested dataset itself (deepest first); safe no-op if never created.
zfs destroy "$POOL/aclbug/nested" 2>/dev/null || true
zfs destroy "$POOL/aclbug" 2>/dev/null || true
unset ACLBUG_MP POOL_MNTENT_UUID SF_SET_PARAMS SF_SET_OUT SF_SET_EC SF_UUID
unset SF_PATH SF_PATH_NORM ACLBUG_MP_NORM ONDISK_ACL

# ===========================================================================
section "Snapshot — add, list, rollback, delete"
# ===========================================================================

assert_rpc "addObject — snapshot fs1@snap1" "Zfs" "addObject" \
    "{\"type\":\"snapshot\",\"path\":\"$POOL/fs1\",\"name\":\"snap1\"}"

SNAP_LIST_PARAMS='{"start":0,"limit":null,"sortfield":null,"sortdir":null}'
assert_rpc    "getAllSnapshots"   "Zfs" "getAllSnapshots"   "$SNAP_LIST_PARAMS" "snap1"
assert_rpc_bg "getAllSnapshotsBg" "Zfs" "getAllSnapshotsBg" "$SNAP_LIST_PARAMS"

assert_rpc "getObjectDetails (Snapshot)" "Zfs" "getObjectDetails" \
    "{\"name\":\"$POOL/fs1@snap1\",\"type\":\"Snapshot\"}" "creation"

# Write a file, roll back, verify it is gone.
TESTFILE="/$POOL/fs1/rollback_marker_$$"
touch "$TESTFILE" 2>/dev/null || true
assert_rpc "rollbackSnapshot — fs1@snap1" "Zfs" "rollbackSnapshot" \
    "{\"name\":\"$POOL/fs1@snap1\"}"
if [ ! -e "$TESTFILE" ]; then
    _pass "rollbackSnapshot — marker file removed as expected"
else
    _fail "rollbackSnapshot — marker file still present" "rollback may not have worked"
fi

assert_rpc "deleteObject — snapshot fs1@snap1" "Zfs" "deleteObject" \
    "{\"name\":\"$POOL/fs1@snap1\",\"mp\":\"\",\"type\":\"Snapshot\"}"

# ===========================================================================
section "Snapshot — bulk delete (deleteSnapshotRange)"
# ===========================================================================

# Create snapshots snap-a, snap-b, snap-c for range deletion tests.
assert_rpc "addObject — snapshot fs1@snap-a" "Zfs" "addObject" \
    "{\"type\":\"snapshot\",\"path\":\"$POOL/fs1\",\"name\":\"snap-a\"}"
assert_rpc "addObject — snapshot fs1@snap-b" "Zfs" "addObject" \
    "{\"type\":\"snapshot\",\"path\":\"$POOL/fs1\",\"name\":\"snap-b\"}"
assert_rpc "addObject — snapshot fs1@snap-c" "Zfs" "addObject" \
    "{\"type\":\"snapshot\",\"path\":\"$POOL/fs1\",\"name\":\"snap-c\"}"

# "earlier" mode: delete snap-b and all earlier (snap-a, snap-b); snap-c survives.
assert_rpc "deleteSnapshotRange — earlier (snap-b and all earlier)" "Zfs" "deleteSnapshotRange" \
    "{\"name\":\"$POOL/fs1@snap-b\",\"mode\":\"earlier\"}"
if ! zfs list -H -t snapshot -o name "$POOL/fs1@snap-c" >/dev/null 2>&1; then
    _fail "deleteSnapshotRange earlier — snap-c should still exist" ""
else
    _pass "deleteSnapshotRange earlier — snap-c survived as expected"
fi
if zfs list -H -t snapshot -o name "$POOL/fs1@snap-a" >/dev/null 2>&1; then
    _fail "deleteSnapshotRange earlier — snap-a should have been deleted" ""
else
    _pass "deleteSnapshotRange earlier — snap-a was deleted as expected"
fi

# Create new snapshots for "later" and "all" tests.
assert_rpc "addObject — snapshot fs1@snap-d" "Zfs" "addObject" \
    "{\"type\":\"snapshot\",\"path\":\"$POOL/fs1\",\"name\":\"snap-d\"}"
assert_rpc "addObject — snapshot fs1@snap-e" "Zfs" "addObject" \
    "{\"type\":\"snapshot\",\"path\":\"$POOL/fs1\",\"name\":\"snap-e\"}"

# "later" mode: delete snap-d and all later (snap-d, snap-e); snap-c survives.
assert_rpc "deleteSnapshotRange — later (snap-d and all later)" "Zfs" "deleteSnapshotRange" \
    "{\"name\":\"$POOL/fs1@snap-d\",\"mode\":\"later\"}"
if ! zfs list -H -t snapshot -o name "$POOL/fs1@snap-c" >/dev/null 2>&1; then
    _fail "deleteSnapshotRange later — snap-c should still exist" ""
else
    _pass "deleteSnapshotRange later — snap-c survived as expected"
fi
if zfs list -H -t snapshot -o name "$POOL/fs1@snap-e" >/dev/null 2>&1; then
    _fail "deleteSnapshotRange later — snap-e should have been deleted" ""
else
    _pass "deleteSnapshotRange later — snap-e was deleted as expected"
fi

# "all" mode: delete all remaining snapshots on fs1.
assert_rpc "deleteSnapshotRange — all snapshots on fs1" "Zfs" "deleteSnapshotRange" \
    "{\"name\":\"$POOL/fs1@snap-c\",\"mode\":\"all\"}"
REMAINING=$(zfs list -H -t snapshot -o name 2>/dev/null | grep "^$POOL/fs1@" || true)
if [ -n "$REMAINING" ]; then
    _fail "deleteSnapshotRange all — snapshots still exist: $REMAINING" ""
else
    _pass "deleteSnapshotRange all — all snapshots removed as expected"
fi

# ===========================================================================
section "Clone — create and delete"
# ===========================================================================

assert_rpc "addObject — snapshot fs1@snap2 (for clone)" "Zfs" "addObject" \
    "{\"type\":\"snapshot\",\"path\":\"$POOL/fs1\",\"name\":\"snap2\"}"

assert_rpc "addObject — clone of fs1@snap2" "Zfs" "addObject" \
    "{\"type\":\"clone\",\"path\":\"$POOL/fs1@snap2\",\"pool\":\"$POOL\",\"name\":\"\",\"clonename\":\"clone1\"}"

assert_rpc "deleteObject — clone1" "Zfs" "deleteObject" \
    "{\"name\":\"$POOL/clone1\",\"mp\":\"/$POOL/clone1\",\"type\":\"Filesystem\"}"

assert_rpc "deleteObject — snapshot fs1@snap2" "Zfs" "deleteObject" \
    "{\"name\":\"$POOL/fs1@snap2\",\"mp\":\"\",\"type\":\"Snapshot\"}"

# ===========================================================================
section "Rename dataset — success and busy-error diagnostics"
# ===========================================================================

assert_rpc "addObject — filesystem for rename tests" "Zfs" "addObject" \
    "{\"type\":\"filesystem\",\"path\":\"$POOL\",\"name\":\"fs_rename_test\",\"mountpoint\":\"\"}"

# --- Success: rename and verify the ZFS name changed ---
assert_rpc "renameObject — rename fs_rename_test to fs_rename_ok" "Zfs" "renameObject" \
    "{\"oldpath\":\"$POOL/fs_rename_test\",\"oldname\":\"fs_rename_test\",\"type\":\"Filesystem\",\"newname\":\"fs_rename_ok\"}"

if zfs list -H -o name "$POOL/fs_rename_ok" >/dev/null 2>&1; then
    _pass "renameObject — new name fs_rename_ok is visible in ZFS"
else
    _fail "renameObject — new name not visible in ZFS after rename" ""
fi
if ! zfs list -H -o name "$POOL/fs_rename_test" >/dev/null 2>&1; then
    _pass "renameObject — old name fs_rename_test is gone"
else
    _fail "renameObject — old name still present in ZFS after rename" ""
fi

# --- Busy: hold the mountpoint open and verify the error identifies the cause ---
# A background sleep process with its CWD inside the mountpoint keeps ZFS from
# unmounting the dataset, causing 'zfs rename' to fail with "dataset is busy".
# The improved renameObject should surface the process name in the error message.
RENAME_OK_MP=$(zfs get -H -o value mountpoint "$POOL/fs_rename_ok" 2>/dev/null || echo "")
if [ -n "$RENAME_OK_MP" ] && [ "$RENAME_OK_MP" != "-" ] && [ "$RENAME_OK_MP" != "none" ]; then
    (cd "$RENAME_OK_MP" && exec sleep 30) &
    BUSY_PID=$!
    sleep 1   # Give the process time to establish its CWD in the mountpoint.

    BUSY_OUT=$(omv-rpc -u admin "Zfs" "renameObject" \
        "{\"oldpath\":\"$POOL/fs_rename_ok\",\"oldname\":\"fs_rename_ok\",\"type\":\"Filesystem\",\"newname\":\"fs_rename_busy_target\"}" \
        2>&1) || true

    kill "$BUSY_PID" 2>/dev/null || true
    wait "$BUSY_PID" 2>/dev/null || true

    if echo "$BUSY_OUT" | grep -qi "busy"; then
        _pass "renameObject busy — error message mentions 'busy'"
    else
        _fail "renameObject busy — 'busy' not found in error message" "${BUSY_OUT:0:300}"
    fi
    if echo "$BUSY_OUT" | grep -qi "sleep"; then
        _pass "renameObject busy — error identifies the holding process (sleep)"
    else
        _fail "renameObject busy — holding process not named in error message" "${BUSY_OUT:0:300}"
    fi
else
    info "Skipping busy-rename test (mountpoint not available: '$RENAME_OK_MP')"
fi

# Clean up — delete whichever name the dataset ended up with after the tests.
for _rn_ds in "$POOL/fs_rename_ok" "$POOL/fs_rename_busy_target" "$POOL/fs_rename_test"; do
    if zfs list -H -o name "$_rn_ds" >/dev/null 2>&1; then
        _rn_mp=$(zfs get -H -o value mountpoint "$_rn_ds" 2>/dev/null || echo "")
        assert_rpc "deleteObject — rename test cleanup" "Zfs" "deleteObject" \
            "{\"name\":\"$_rn_ds\",\"mp\":\"$_rn_mp\",\"type\":\"Filesystem\"}"
        break
    fi
done
unset _rn_ds _rn_mp

# ===========================================================================
section "Scheduled Snapshot Jobs — CRUD and run"
# ===========================================================================

SNAP_JOB_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'uuid':              '$OMV_NEW_UUID',
    'enable':            True,
    'dataset':           '$POOL/fs1',
    'prefix':            'test-snap-',
    'retention':         5,
    'retentionunit':     'count',
    'execution':         'daily',
    'minute':            ['0'],
    'hour':              ['2'],
    'dayofmonth':        ['*'],
    'month':             ['*'],
    'dayofweek':         ['*'],
    'everynminute':      False,
    'everynhour':        False,
    'everyndayofmonth':  False,
    'sendemail':         False,
    'emailonerror':      False,
    'comment':           'test snapshot job',
}))
")
SNAP_JOB_RAW=$(rpc "Zfs" "setSnapshotJob" "$SNAP_JOB_PARAMS" 2>&1) && {
    SNAP_JOB_UUID=$(echo "$SNAP_JOB_RAW" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('uuid',''))" 2>/dev/null || echo "")
    if [ -n "$SNAP_JOB_UUID" ]; then
        _pass "setSnapshotJob — create"
    else
        _fail "setSnapshotJob — create" "UUID not found in response: ${SNAP_JOB_RAW:0:200}"
    fi
} || {
    _fail "setSnapshotJob — create" "${SNAP_JOB_RAW:0:200}"
    SNAP_JOB_UUID=""
}

JOB_LIST_PARAMS='{"start":0,"limit":null,"sortfield":null,"sortdir":null}'
assert_rpc "getSnapshotJobList" "Zfs" "getSnapshotJobList" "$JOB_LIST_PARAMS" "$POOL"

if [ -n "$SNAP_JOB_UUID" ]; then
    assert_rpc    "getSnapshotJob"      "Zfs" "getSnapshotJob"      "{\"uuid\":\"$SNAP_JOB_UUID\"}" "test-snap-"
    assert_rpc_bg "runSnapshotJobBg"    "Zfs" "runSnapshotJobBg"    "{\"uuid\":\"$SNAP_JOB_UUID\"}"
    assert_rpc    "deleteSnapshotJob"   "Zfs" "deleteSnapshotJob"   "{\"uuid\":\"$SNAP_JOB_UUID\"}"
else
    _fail "skipping getSnapshotJob/runSnapshotJobBg/deleteSnapshotJob — no UUID" ""
fi

# ---------------------------------------------------------------------------
# Regression test: recursive snapshot job must snapshot child datasets too.
# Bug: the cron template hardcoded the recursive argument as 0, so even when
# recursive=true was saved, omv-zfs-snapshot was always called non-recursively.
# ---------------------------------------------------------------------------
info "Creating child dataset $POOL/fs1/child for recursive snapshot test"
zfs create "$POOL/fs1/child" 2>/dev/null || true

SNAP_JOB_REC_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'uuid':              '$OMV_NEW_UUID',
    'enable':            True,
    'dataset':           '$POOL/fs1',
    'prefix':            'rec-snap',
    'retention':         5,
    'retentionunit':     'count',
    'recursive':         True,
    'execution':         'daily',
    'minute':            ['0'],
    'hour':              ['3'],
    'dayofmonth':        ['*'],
    'month':             ['*'],
    'dayofweek':         ['*'],
    'everynminute':      False,
    'everynhour':        False,
    'everyndayofmonth':  False,
    'sendemail':         False,
    'emailonerror':      False,
    'comment':           'recursive regression test',
}))
")
SNAP_JOB_REC_RAW=$(rpc "Zfs" "setSnapshotJob" "$SNAP_JOB_REC_PARAMS" 2>&1) && {
    SNAP_JOB_REC_UUID=$(echo "$SNAP_JOB_REC_RAW" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('uuid',''))" 2>/dev/null || echo "")
    if [ -n "$SNAP_JOB_REC_UUID" ]; then
        _pass "setSnapshotJob — create recursive"
    else
        _fail "setSnapshotJob — create recursive" "UUID not found in response: ${SNAP_JOB_REC_RAW:0:200}"
    fi
} || {
    _fail "setSnapshotJob — create recursive" "${SNAP_JOB_REC_RAW:0:200}"
    SNAP_JOB_REC_UUID=""
}

if [ -n "$SNAP_JOB_REC_UUID" ]; then
    assert_rpc_bg "runSnapshotJobBg — recursive" "Zfs" "runSnapshotJobBg" "{\"uuid\":\"$SNAP_JOB_REC_UUID\"}"

    # Verify the snapshot was created on the child dataset (proves -r was passed).
    if zfs list -H -t snapshot -o name -r "$POOL/fs1" 2>/dev/null \
            | grep -q "^$POOL/fs1/child@rec-snap"; then
        _pass "runSnapshotJobBg — recursive: child dataset $POOL/fs1/child received snapshot"
    else
        _fail "runSnapshotJobBg — recursive: child dataset $POOL/fs1/child missing snapshot (recursive flag not passed)" ""
    fi

    assert_rpc "deleteSnapshotJob — recursive" "Zfs" "deleteSnapshotJob" "{\"uuid\":\"$SNAP_JOB_REC_UUID\"}"
else
    _fail "skipping runSnapshotJobBg recursive / deleteSnapshotJob recursive — no UUID" ""
fi

info "Removing child dataset $POOL/fs1/child"
zfs destroy -r "$POOL/fs1/child" 2>/dev/null || true

# ===========================================================================
section "Scheduled Scrub Jobs — CRUD and run"
# ===========================================================================

SCRUB_JOB_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'uuid':              '$OMV_NEW_UUID',
    'enable':            True,
    'pool':              '$POOL',
    'execution':         'weekly',
    'minute':            ['0'],
    'hour':              ['0'],
    'dayofmonth':        ['*'],
    'month':             ['*'],
    'dayofweek':         ['0'],
    'everynminute':      False,
    'everynhour':        False,
    'everyndayofmonth':  False,
    'sendemail':         False,
    'comment':           'test scrub job',
}))
")
SCRUB_JOB_RAW=$(rpc "Zfs" "setScrubJob" "$SCRUB_JOB_PARAMS" 2>&1) && {
    SCRUB_JOB_UUID=$(echo "$SCRUB_JOB_RAW" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('uuid',''))" 2>/dev/null || echo "")
    if [ -n "$SCRUB_JOB_UUID" ]; then
        _pass "setScrubJob — create"
    else
        _fail "setScrubJob — create" "UUID not found in response: ${SCRUB_JOB_RAW:0:200}"
    fi
} || {
    _fail "setScrubJob — create" "${SCRUB_JOB_RAW:0:200}"
    SCRUB_JOB_UUID=""
}

assert_rpc "getScrubJobList" "Zfs" "getScrubJobList" "$JOB_LIST_PARAMS" "$POOL"

if [ -n "$SCRUB_JOB_UUID" ]; then
    assert_rpc    "getScrubJob"      "Zfs" "getScrubJob"      "{\"uuid\":\"$SCRUB_JOB_UUID\"}" "$POOL"
    assert_rpc_bg "runScrubJobBg"    "Zfs" "runScrubJobBg"    "{\"uuid\":\"$SCRUB_JOB_UUID\"}"
    assert_rpc    "deleteScrubJob"   "Zfs" "deleteScrubJob"   "{\"uuid\":\"$SCRUB_JOB_UUID\"}"
else
    _fail "skipping getScrubJob/runScrubJobBg/deleteScrubJob — no UUID" ""
fi

# Bug 2 regression: runScrubJob with pool='*' must succeed (delegates to
# omv-zfs-scrub-job which handles the wildcard; old code called zpool scrub '*'
# directly and would pass a literal '*' string to zpool, which is invalid).
SCRUB_ALL_RAW=$(rpc "Zfs" "setScrubJob" "$(python3 -c "
import json
print(json.dumps({
    'uuid':             '$OMV_NEW_UUID',
    'enable':           True,
    'pool':             '*',
    'execution':        'monthly',
    'minute':           ['0'],
    'hour':             ['0'],
    'dayofmonth':       ['1'],
    'month':            ['*'],
    'dayofweek':        ['*'],
    'everynminute':     False,
    'everynhour':       False,
    'everyndayofmonth': False,
    'sendemail':        False,
    'comment':          'all-pools regression test',
}))")" 2>/dev/null || echo "{}")
SCRUB_ALL_UUID=$(echo "$SCRUB_ALL_RAW" | python3 -c \
    "import sys,json; d=json.load(sys.stdin); print(d.get('uuid',''))" 2>/dev/null || echo "")
if [ -n "$SCRUB_ALL_UUID" ]; then
    _pass "setScrubJob — pool='*' (all pools)"
    if assert_rpc_bg "runScrubJobBg pool='*'" "Zfs" "runScrubJobBg" "{\"uuid\":\"$SCRUB_ALL_UUID\"}"; then
        _pass "runScrubJobBg — pool='*' succeeded (fix: delegates to omv-zfs-scrub-job)"
    else
        _fail "runScrubJobBg — pool='*' failed (regression: old code called zpool scrub '*' directly)" ""
    fi
    rpc "Zfs" "deleteScrubJob" "{\"uuid\":\"$SCRUB_ALL_UUID\"}" >/dev/null 2>&1 || true
else
    _fail "setScrubJob — pool='*': could not create job (skipping runScrubJobBg all-pools test)" ""
fi
unset SCRUB_ALL_RAW SCRUB_ALL_UUID

# ===========================================================================
section "Replication Jobs — CRUD and local run"
# ===========================================================================
# Create a dedicated source dataset.  The destination is NOT pre-created;
# zfs receive creates it on first send.
assert_rpc "addObject — replication source dataset" "Zfs" "addObject" \
    "{\"type\":\"filesystem\",\"path\":\"$POOL\",\"name\":\"replsrc\"}"

assert_rpc "getSshCertificates" "Zfs" "getSshCertificates"

REPL_JOB_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'uuid':              '$OMV_NEW_UUID',
    'enable':            True,
    'dataset':           '$POOL/replsrc',
    'prefix':            'test-repl',
    'recursive':         False,
    'raw':               False,
    'retention':         0,
    'usebookmarks':      False,
    'type':              'local',
    'dest':              '$POOL/repldst',
    'remotehost':        '',
    'sshcertificateref': '',
    'sshuser':           'root',
    'sshport':           22,
    'execution':         'daily',
    'minute':            ['0'],
    'hour':              ['2'],
    'dayofmonth':        ['*'],
    'month':             ['*'],
    'dayofweek':         ['*'],
    'everynminute':      False,
    'everynhour':        False,
    'everyndayofmonth':  False,
    'sendemail':         False,
    'emailonerror':      False,
    'comment':           'test replication job',
}))
")
REPL_JOB_RAW=$(rpc "Zfs" "setReplicationJob" "$REPL_JOB_PARAMS" 2>&1) && {
    REPL_JOB_UUID=$(echo "$REPL_JOB_RAW" | python3 -c \
        "import sys,json; d=json.load(sys.stdin); print(d.get('uuid',''))" 2>/dev/null || echo "")
    if [ -n "$REPL_JOB_UUID" ]; then
        _pass "setReplicationJob — create"
    else
        _fail "setReplicationJob — create" "UUID not found in response: ${REPL_JOB_RAW:0:200}"
    fi
} || {
    _fail "setReplicationJob — create" "${REPL_JOB_RAW:0:200}"
    REPL_JOB_UUID=""
}

assert_rpc "getReplicationJobList" "Zfs" "getReplicationJobList" \
    "$JOB_LIST_PARAMS" "replsrc"

if [ -n "$REPL_JOB_UUID" ]; then
    assert_rpc "getReplicationJob" "Zfs" "getReplicationJob" \
        "{\"uuid\":\"$REPL_JOB_UUID\"}" "test-repl"

    # First run — full send (destination does not yet exist).
    assert_rpc_bg "runReplicationJobBg (full send)" "Zfs" "runReplicationJobBg" \
        "{\"uuid\":\"$REPL_JOB_UUID\"}"

    if zfs list -H -t snapshot -o name -r "$POOL/replsrc" \
            2>/dev/null | grep -q "@test-repl-"; then
        _pass "runReplicationJobBg — snapshot created on source"
    else
        _fail "runReplicationJobBg — no snapshot found on source" ""
    fi

    if zfs list "$POOL/repldst" &>/dev/null; then
        _pass "runReplicationJobBg — destination dataset created"
    else
        _fail "runReplicationJobBg — destination dataset missing after full send" ""
    fi

    # Second run — incremental send.
    assert_rpc_bg "runReplicationJobBg (incremental)" "Zfs" "runReplicationJobBg" \
        "{\"uuid\":\"$REPL_JOB_UUID\"}"

    REPL_SNAP_COUNT=$(zfs list -H -t snapshot -o name -r "$POOL/replsrc" \
        2>/dev/null | grep -c "@test-repl-" || true)
    if [ "$REPL_SNAP_COUNT" -ge 2 ]; then
        _pass "runReplicationJobBg (incremental) — ≥2 snapshots on source"
    else
        _fail "runReplicationJobBg (incremental) — expected ≥2 snapshots, found $REPL_SNAP_COUNT" ""
    fi

    assert_rpc "deleteReplicationJob" "Zfs" "deleteReplicationJob" \
        "{\"uuid\":\"$REPL_JOB_UUID\"}"
else
    _fail "skipping getReplicationJob/runReplicationJobBg/deleteReplicationJob — no UUID" ""
fi

# ---------------------------------------------------------------------------
# Regression test: replication job with nosnapshot=true must pass --no-snapshot
# to omv-zfs-replicate.  Bug: nosnapshot was missing from the RPC schema so it
# was stripped before being saved, and runReplicationJob never appended the flag.
# ---------------------------------------------------------------------------
info "Creating source dataset $POOL/nssrc for nosnapshot replication test"
zfs create "$POOL/nssrc" 2>/dev/null || true

# Seed a snapshot as a standalone snapshot job would.
NS_SNAP="auto-$(date +%Y%m%d-%H%M%S)"
zfs snapshot "$POOL/nssrc@${NS_SNAP}"

NS_REPL_JOB_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'uuid':              '$OMV_NEW_UUID',
    'enable':            True,
    'dataset':           '$POOL/nssrc',
    'prefix':            'auto',
    'recursive':         False,
    'raw':               False,
    'retention':         0,
    'nosnapshot':        True,
    'usebookmarks':      False,
    'type':              'local',
    'dest':              '$POOL/nsdst',
    'remotehost':        '',
    'sshcertificateref': '',
    'sshuser':           'root',
    'sshport':           22,
    'execution':         'daily',
    'minute':            ['0'],
    'hour':              ['3'],
    'dayofmonth':        ['*'],
    'month':             ['*'],
    'dayofweek':         ['*'],
    'everynminute':      False,
    'everynhour':        False,
    'everyndayofmonth':  False,
    'sendemail':         False,
    'emailonerror':      False,
    'comment':           'nosnapshot regression test',
}))
")
NS_REPL_JOB_RAW=$(rpc "Zfs" "setReplicationJob" "$NS_REPL_JOB_PARAMS" 2>&1) && {
    NS_REPL_JOB_UUID=$(echo "$NS_REPL_JOB_RAW" | python3 -c \
        "import sys,json; d=json.load(sys.stdin); print(d.get('uuid',''))" 2>/dev/null || echo "")
    if [ -n "$NS_REPL_JOB_UUID" ]; then
        _pass "setReplicationJob — create nosnapshot"
    else
        _fail "setReplicationJob — create nosnapshot" "UUID not found in response: ${NS_REPL_JOB_RAW:0:200}"
    fi
} || {
    _fail "setReplicationJob — create nosnapshot" "${NS_REPL_JOB_RAW:0:200}"
    NS_REPL_JOB_UUID=""
}

# Verify nosnapshot was persisted (was stripped before the schema fix).
if [ -n "$NS_REPL_JOB_UUID" ]; then
    NS_SAVED=$(rpc "Zfs" "getReplicationJob" "{\"uuid\":\"$NS_REPL_JOB_UUID\"}" 2>/dev/null \
        | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('nosnapshot','MISSING'))" 2>/dev/null || echo "MISSING")
    if [ "$NS_SAVED" = "True" ] || [ "$NS_SAVED" = "true" ]; then
        _pass "setReplicationJob — nosnapshot persisted in config"
    else
        _fail "setReplicationJob — nosnapshot not persisted (got: $NS_SAVED); field was likely stripped by RPC schema" ""
    fi

    NS_SNAP_COUNT_BEFORE=$(zfs list -H -t snapshot -o name -r "$POOL/nssrc" 2>/dev/null | wc -l || echo 0)

    assert_rpc_bg "runReplicationJobBg — nosnapshot" "Zfs" "runReplicationJobBg" \
        "{\"uuid\":\"$NS_REPL_JOB_UUID\"}"

    # No new snapshot should have been created on the source.
    NS_SNAP_COUNT_AFTER=$(zfs list -H -t snapshot -o name -r "$POOL/nssrc" 2>/dev/null | wc -l || echo 0)
    if [ "$NS_SNAP_COUNT_AFTER" -le "$NS_SNAP_COUNT_BEFORE" ]; then
        _pass "runReplicationJobBg — nosnapshot: no new snapshot created on source"
    else
        _fail "runReplicationJobBg — nosnapshot: new snapshot was created (before=$NS_SNAP_COUNT_BEFORE after=$NS_SNAP_COUNT_AFTER); --no-snapshot flag was not passed" ""
    fi

    # Destination must have received the data.
    if zfs list "$POOL/nsdst" &>/dev/null; then
        _pass "runReplicationJobBg — nosnapshot: destination dataset created"
    else
        _fail "runReplicationJobBg — nosnapshot: destination dataset missing after send" ""
    fi

    assert_rpc "deleteReplicationJob — nosnapshot" "Zfs" "deleteReplicationJob" \
        "{\"uuid\":\"$NS_REPL_JOB_UUID\"}"
else
    _fail "skipping nosnapshot replication job run — no UUID" ""
fi

info "Removing nosnapshot test datasets"
zfs destroy -r "$POOL/nssrc" 2>/dev/null || true
zfs destroy -r "$POOL/nsdst" 2>/dev/null || true

# ===========================================================================
section "omv-zfs-replicate script — local send"
# ===========================================================================
# Direct script invocations; keeps the RPC replication datasets untouched.

zfs create "$POOL/scripsrc" 2>/dev/null || true

# Full send: destination does not exist — zfs receive must create it.
if /usr/sbin/omv-zfs-replicate \
        "$POOL/scripsrc" "stest" "$POOL/scripdst" \
        "local" "" "" "root" 22 0 0 >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — full send succeeded"
    if zfs list "$POOL/scripdst" &>/dev/null; then
        _pass "omv-zfs-replicate — destination dataset created by full send"
    else
        _fail "omv-zfs-replicate — destination dataset missing after full send" ""
    fi
    if zfs list -H -t snapshot -o name -r "$POOL/scripsrc" \
            2>/dev/null | grep -q "@stest-"; then
        _pass "omv-zfs-replicate — snapshot created on source"
    else
        _fail "omv-zfs-replicate — no snapshot found on source after full send" ""
    fi
else
    _fail "omv-zfs-replicate — full send failed" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi

# Incremental send: source already has one snapshot; destination must receive
# the next one without a full resend.  Sleep ensures a different timestamp so
# the new snapshot name doesn't collide with the one just created above.
sleep 1
if /usr/sbin/omv-zfs-replicate \
        "$POOL/scripsrc" "stest" "$POOL/scripdst" \
        "local" "" "" "root" 22 0 0 >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — incremental send succeeded"
    SCRI_SNAP_COUNT=$(zfs list -H -t snapshot -o name -r "$POOL/scripsrc" \
        2>/dev/null | grep -c "@stest-" || true)
    if [ "$SCRI_SNAP_COUNT" -ge 2 ]; then
        _pass "omv-zfs-replicate — incremental: ≥2 snapshots on source"
    else
        _fail "omv-zfs-replicate — incremental: expected ≥2 snapshots, found $SCRI_SNAP_COUNT" ""
    fi
else
    _fail "omv-zfs-replicate — incremental send failed" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi

# -e onerror: on a successful run no email should be attempted and the script
# must exit 0.  Sleep ensures a new timestamp; same prefix/dest so the script
# does an incremental send (no conflict with existing destination snapshots).
sleep 1
TMP_BEFORE=$(find /tmp -maxdepth 1 -name "tmp.*" 2>/dev/null | wc -l || echo 0)
if /usr/sbin/omv-zfs-replicate \
        "$POOL/scripsrc" "stest" "$POOL/scripdst" \
        "local" "" "" "root" 22 0 0 \
        -e onerror -c "unit test" >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — -e onerror: exits 0 on success"
else
    _fail "omv-zfs-replicate — -e onerror: unexpected failure on success path" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi
TMP_AFTER=$(find /tmp -maxdepth 1 -name "tmp.*" 2>/dev/null | wc -l || echo 0)
if [ "$TMP_AFTER" -le "$TMP_BEFORE" ]; then
    _pass "omv-zfs-replicate — -e onerror: no tmp file leaked after success"
else
    _fail "omv-zfs-replicate — -e onerror: tmp file leaked after successful run" ""
fi

# -e always: should also exit 0 on success.
sleep 1
if /usr/sbin/omv-zfs-replicate \
        "$POOL/scripsrc" "stest" "$POOL/scripdst" \
        "local" "" "" "root" 22 0 0 \
        -e always -c "unit test" >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — -e always: exits 0 on success"
else
    _fail "omv-zfs-replicate — -e always: unexpected failure" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi

# Invalid source dataset must cause a non-zero exit.
if ! /usr/sbin/omv-zfs-replicate \
        "$POOL/does-not-exist" "stest" "$POOL/scripdst" \
        "local" "" "" "root" 22 0 0 >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — exits non-zero on invalid source dataset"
else
    _fail "omv-zfs-replicate — should have failed on nonexistent source" ""
fi

# ---------------------------------------------------------------------------
# Regression: snapshot already exists (race with auto-snapshot job).
# Simulate the case where a separate auto-snapshot job created a snapshot with
# the same prefix-YYYYMMDD-HHMMSS name at the same second.  The replication
# job must not fail — it should detect "dataset already exists", use the
# pre-existing snapshot, and complete replication successfully.
#
# To make the test deterministic we inject a fake 'date' binary via PATH that
# always returns the pre-created snapshot's timestamp for +%Y%m%d-%H%M%S
# calls (the format used for snapshot naming).  Log-timestamp calls
# (date -Iseconds) are forwarded to the real binary so the log stays valid.
# ---------------------------------------------------------------------------
sleep 1
zfs create "$POOL/racesrc" 2>/dev/null || true
RACE_STAMP="$(date +%Y%m%d-%H%M%S)"
RACE_SNAP="stest-${RACE_STAMP}"
zfs snapshot "$POOL/racesrc@${RACE_SNAP}" 2>/dev/null || true

_FAKE_DATE_DIR=$(mktemp -d)
cat > "${_FAKE_DATE_DIR}/date" <<FAKE_DATE_EOF
#!/bin/sh
case "\$*" in
    "+%Y%m%d-%H%M%S") echo "${RACE_STAMP}" ;;
    *)                 /bin/date "\$@" ;;
esac
FAKE_DATE_EOF
chmod +x "${_FAKE_DATE_DIR}/date"

if PATH="${_FAKE_DATE_DIR}:${PATH}" /usr/sbin/omv-zfs-replicate \
        "$POOL/racesrc" "stest" "$POOL/racedst" \
        "local" "" "" "root" 22 0 0 >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — snapshot-already-exists race: exits 0"
    if zfs list "$POOL/racedst" &>/dev/null; then
        _pass "omv-zfs-replicate — snapshot-already-exists race: destination dataset created"
    else
        _fail "omv-zfs-replicate — snapshot-already-exists race: destination dataset missing after send" ""
    fi
    if zfs list -H -t snapshot -o name -r "$POOL/racedst" \
            2>/dev/null | grep -q "@${RACE_SNAP}"; then
        _pass "omv-zfs-replicate — snapshot-already-exists race: pre-existing snapshot replicated to destination"
    else
        _fail "omv-zfs-replicate — snapshot-already-exists race: pre-existing snapshot not found on destination" ""
    fi
    # Source should still have exactly the pre-existing snapshot (no duplicate created).
    RACE_SRC_COUNT=$(zfs list -H -t snapshot -o name -r "$POOL/racesrc" \
        2>/dev/null | grep -c "@stest-" || true)
    if [ "$RACE_SRC_COUNT" -eq 1 ]; then
        _pass "omv-zfs-replicate — snapshot-already-exists race: exactly 1 source snapshot (no duplicate)"
    else
        _fail "omv-zfs-replicate — snapshot-already-exists race: expected 1 source snapshot, found $RACE_SRC_COUNT" ""
    fi
else
    _fail "omv-zfs-replicate — snapshot-already-exists race: job failed instead of using pre-existing snapshot" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi
rm -rf "${_FAKE_DATE_DIR}"

# ---------------------------------------------------------------------------
# Regression: interleaved snapshots from a separate job break incremental chain.
# Simulates the case where an auto-snapshot job creates snapshots with the same
# prefix between replication runs, so the source has snapshots the destination
# has never seen.  The replication job must find the most recent common snapshot
# (not just the newest source snapshot) and send incrementally from there.
#
# Timeline:
#   rep-run-1:  replication creates stest-T1, full send to dest → dest has T1
#   auto-snap:  auto-snapshot job creates stest-T2 (dest never gets it)
#   rep-run-2:  replication creates stest-T3, must send T1→T3 (not full send)
# ---------------------------------------------------------------------------
sleep 1
zfs create "$POOL/intlvsrc" 2>/dev/null || true

# Run 1: full send — dest gets stest-T1.
if /usr/sbin/omv-zfs-replicate \
        "$POOL/intlvsrc" "stest" "$POOL/intlvdst" \
        "local" "" "" "root" 22 0 0 >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — interleaved: first (full) send succeeded"
else
    _fail "omv-zfs-replicate — interleaved: first send failed" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi

# Simulate auto-snapshot job creating stest-T2 on source only (dest never gets it).
sleep 1
zfs snapshot "$POOL/intlvsrc@stest-$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true

# Run 2: replication creates stest-T3; must send T1→T3 (skip T2 as base).
sleep 1
if /usr/sbin/omv-zfs-replicate \
        "$POOL/intlvsrc" "stest" "$POOL/intlvdst" \
        "local" "" "" "root" 22 0 0 >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — interleaved: second send succeeded (found common base, not full send)"
    INTLV_DST_COUNT=$(zfs list -H -t snapshot -o name -r "$POOL/intlvdst" \
        2>/dev/null | grep -c "@stest-" || true)
    if [ "$INTLV_DST_COUNT" -ge 2 ]; then
        _pass "omv-zfs-replicate — interleaved: destination has ≥2 snapshots (incremental confirmed)"
    else
        _fail "omv-zfs-replicate — interleaved: expected ≥2 dst snapshots, found $INTLV_DST_COUNT (full send would give 1)" ""
    fi
else
    _fail "omv-zfs-replicate — interleaved: second send failed (spurious full send or no common base found)" \
          "$(tail -10 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi

# ---------------------------------------------------------------------------
# Retention pruning (-r N): source snapshots should be capped after each send.
# Use a fresh source/dest pair so the snapshot count is predictable.
# ---------------------------------------------------------------------------
zfs create "$POOL/prunesrc" 2>/dev/null || true

for _i in 1 2 3; do
    [ "$_i" -gt 1 ] && sleep 1
    /usr/sbin/omv-zfs-replicate \
        "$POOL/prunesrc" "prune" "$POOL/prunedst" \
        "local" "" "" "root" 22 0 0 -r 2 >/dev/null 2>&1 \
        || true
done

PRUNE_COUNT=$(zfs list -H -t snapshot -o name -r "$POOL/prunesrc" \
    2>/dev/null | grep -c "@prune-" || true)
if [ "$PRUNE_COUNT" -le 2 ]; then
    _pass "omv-zfs-replicate — -r 2: source has ≤2 snapshots after 3 sends"
else
    _fail "omv-zfs-replicate — -r 2: expected ≤2 source snapshots, found $PRUNE_COUNT" ""
fi

# ---------------------------------------------------------------------------
# Bookmark-based replication (--bookmarks): verify bookmark is created and
# used as the incremental base for subsequent sends.
# ---------------------------------------------------------------------------
zfs create "$POOL/bksrc" 2>/dev/null || true

if /usr/sbin/omv-zfs-replicate \
        "$POOL/bksrc" "bktest" "$POOL/bkdst" \
        "local" "" "" "root" 22 0 0 --bookmarks >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — --bookmarks: first send succeeded"
else
    _fail "omv-zfs-replicate — --bookmarks: first send failed" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi

if zfs list -H -t bookmark -o name -r "$POOL/bksrc" \
        2>/dev/null | grep -q "#bktest-"; then
    _pass "omv-zfs-replicate — --bookmarks: bookmark created after first send"
else
    _fail "omv-zfs-replicate — --bookmarks: no bookmark found after first send" ""
fi

sleep 1
if /usr/sbin/omv-zfs-replicate \
        "$POOL/bksrc" "bktest" "$POOL/bkdst" \
        "local" "" "" "root" 22 0 0 --bookmarks >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — --bookmarks: second send (bookmark-based incremental) succeeded"
else
    _fail "omv-zfs-replicate — --bookmarks: second send failed" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi

BK_COUNT=$(zfs list -H -t bookmark -o name -r "$POOL/bksrc" \
    2>/dev/null | grep -c "#bktest-" || true)
if [ "$BK_COUNT" -eq 1 ]; then
    _pass "omv-zfs-replicate — --bookmarks: old bookmark replaced (1 bookmark after 2 sends)"
else
    _fail "omv-zfs-replicate — --bookmarks: expected 1 bookmark, found $BK_COUNT" ""
fi

# With retention=1 and bookmarks the source keeps exactly 1 snapshot but can
# still send incrementally (the bookmark provides the base).
sleep 1
if /usr/sbin/omv-zfs-replicate \
        "$POOL/bksrc" "bktest" "$POOL/bkdst" \
        "local" "" "" "root" 22 0 0 -r 1 --bookmarks >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — -r 1 --bookmarks: third send succeeded"
    BK_SNAP_COUNT=$(zfs list -H -t snapshot -o name -r "$POOL/bksrc" \
        2>/dev/null | grep -c "@bktest-" || true)
    if [ "$BK_SNAP_COUNT" -le 1 ]; then
        _pass "omv-zfs-replicate — -r 1 --bookmarks: source keeps ≤1 snapshot"
    else
        _fail "omv-zfs-replicate — -r 1 --bookmarks: expected ≤1 source snapshot, found $BK_SNAP_COUNT" ""
    fi
else
    _fail "omv-zfs-replicate — -r 1 --bookmarks: third send failed" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi

# Regression test: --bookmarks with -r (recursive) must NOT attempt a
# bookmark-based incremental send — ZFS rejects "zfs send -R -i bookmark snap"
# with "multiple snapshots cannot be sent from a bookmark".  The fix silently
# skips the bookmark path when RECURSIVE=1 and falls back to snapshot-based
# incremental.  Verify two consecutive recursive+bookmark sends both succeed.
zfs create "$POOL/bkrsrc" 2>/dev/null || true
zfs create "$POOL/bkrsrc/child" 2>/dev/null || true
if /usr/sbin/omv-zfs-replicate \
        "$POOL/bkrsrc" "bkrtest" "$POOL/bkrdst" \
        "local" "" "" "root" 22 1 0 --bookmarks >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — --bookmarks + recursive: first send succeeded"
else
    _fail "omv-zfs-replicate — --bookmarks + recursive: first send failed" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi
sleep 1
if /usr/sbin/omv-zfs-replicate \
        "$POOL/bkrsrc" "bkrtest" "$POOL/bkrdst" \
        "local" "" "" "root" 22 1 0 --bookmarks >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — --bookmarks + recursive: second send (snapshot-based incremental) succeeded"
else
    _fail "omv-zfs-replicate — --bookmarks + recursive: second send failed" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi
# No bookmarks should be created when recursive is enabled.
BKR_BK_COUNT=$(zfs list -H -t bookmark -o name -r "$POOL/bkrsrc" \
    2>/dev/null | grep -c "#bkrtest-" || true)
if [ "$BKR_BK_COUNT" -eq 0 ]; then
    _pass "omv-zfs-replicate — --bookmarks + recursive: no bookmarks created (correctly suppressed)"
else
    _fail "omv-zfs-replicate — --bookmarks + recursive: expected 0 bookmarks, found $BKR_BK_COUNT" ""
fi

# Script datasets are children of $POOL and will be destroyed with the pool.

# ===========================================================================
section "omv-zfs-replicate — --no-snapshot mode"
# ===========================================================================
# Tests for the "use existing snapshots" mode: replication should pick up the
# most recent snapshot matching the prefix instead of creating a new one.
# ---------------------------------------------------------------------------
zfs create "$POOL/nssrc" 2>/dev/null || true

# 1. No matching snapshot yet — must exit non-zero with a clear error.
if ! /usr/sbin/omv-zfs-replicate \
        "$POOL/nssrc" "nstest" "$POOL/nsdst" \
        "local" "" "" "root" 22 0 0 --no-snapshot >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — --no-snapshot: exits non-zero when no snapshot exists"
else
    _fail "omv-zfs-replicate — --no-snapshot: expected failure with no source snapshot, got success" ""
fi

# 2. Create a snapshot as a standalone snapshot job would (no replication involvement).
zfs snapshot "$POOL/nssrc@nstest-$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true
NS_SNAP_BEFORE=$(zfs list -H -t snapshot -o name -r "$POOL/nssrc" \
    2>/dev/null | grep -c "@nstest-" || true)

# First --no-snapshot run: full send to a new destination.
if /usr/sbin/omv-zfs-replicate \
        "$POOL/nssrc" "nstest" "$POOL/nsdst" \
        "local" "" "" "root" 22 0 0 --no-snapshot >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — --no-snapshot: first send (full) succeeded"
else
    _fail "omv-zfs-replicate — --no-snapshot: first send failed" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi

if zfs list "$POOL/nsdst" &>/dev/null; then
    _pass "omv-zfs-replicate — --no-snapshot: destination dataset created"
else
    _fail "omv-zfs-replicate — --no-snapshot: destination dataset missing after full send" ""
fi

# 3. Source snapshot count must NOT have increased (replication created nothing).
NS_SNAP_AFTER=$(zfs list -H -t snapshot -o name -r "$POOL/nssrc" \
    2>/dev/null | grep -c "@nstest-" || true)
if [ "$NS_SNAP_AFTER" -eq "$NS_SNAP_BEFORE" ]; then
    _pass "omv-zfs-replicate — --no-snapshot: no new snapshot created on source"
else
    _fail "omv-zfs-replicate — --no-snapshot: source snapshot count changed (before=$NS_SNAP_BEFORE after=$NS_SNAP_AFTER)" ""
fi

# 4. Running again immediately: destination already has the snapshot → exit 0, nothing sent.
if /usr/sbin/omv-zfs-replicate \
        "$POOL/nssrc" "nstest" "$POOL/nsdst" \
        "local" "" "" "root" 22 0 0 --no-snapshot >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — --no-snapshot: exits 0 when destination is already up to date"
else
    _fail "omv-zfs-replicate — --no-snapshot: expected success when destination is up to date" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi

NS_SNAP_REPEAT=$(zfs list -H -t snapshot -o name -r "$POOL/nssrc" \
    2>/dev/null | grep -c "@nstest-" || true)
if [ "$NS_SNAP_REPEAT" -eq "$NS_SNAP_BEFORE" ]; then
    _pass "omv-zfs-replicate — --no-snapshot: no snapshot created on repeat run"
else
    _fail "omv-zfs-replicate — --no-snapshot: source snapshot count changed on repeat run (expected=$NS_SNAP_BEFORE found=$NS_SNAP_REPEAT)" ""
fi

# 5. Incremental send: add a new snapshot (as a snapshot job would), then replicate.
sleep 1
zfs snapshot "$POOL/nssrc@nstest-$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true

if /usr/sbin/omv-zfs-replicate \
        "$POOL/nssrc" "nstest" "$POOL/nsdst" \
        "local" "" "" "root" 22 0 0 --no-snapshot >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — --no-snapshot: incremental send succeeded"
else
    _fail "omv-zfs-replicate — --no-snapshot: incremental send failed" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi

NS_DST_SNAP_COUNT=$(zfs list -H -t snapshot -o name -r "$POOL/nsdst" \
    2>/dev/null | grep -c "@nstest-" || true)
if [ "$NS_DST_SNAP_COUNT" -ge 2 ]; then
    _pass "omv-zfs-replicate — --no-snapshot: ≥2 snapshots replicated to destination"
else
    _fail "omv-zfs-replicate — --no-snapshot: expected ≥2 dst snapshots after incremental, found $NS_DST_SNAP_COUNT" ""
fi

# 6. -r (retention) flag is ignored in --no-snapshot mode: source snapshots must not be pruned.
NS_SNAP_PRE_PRUNE=$(zfs list -H -t snapshot -o name -r "$POOL/nssrc" \
    2>/dev/null | grep -c "@nstest-" || true)
sleep 1
zfs snapshot "$POOL/nssrc@nstest-$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true

if /usr/sbin/omv-zfs-replicate \
        "$POOL/nssrc" "nstest" "$POOL/nsdst" \
        "local" "" "" "root" 22 0 0 -r 1 --no-snapshot >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — --no-snapshot -r 1: send succeeded"
    NS_SNAP_POST_PRUNE=$(zfs list -H -t snapshot -o name -r "$POOL/nssrc" \
        2>/dev/null | grep -c "@nstest-" || true)
    # -r 1 should be ignored; source should still have its original count + 1 new
    if [ "$NS_SNAP_POST_PRUNE" -gt "$NS_SNAP_PRE_PRUNE" ]; then
        _pass "omv-zfs-replicate — --no-snapshot -r 1: source snapshots NOT pruned (retention ignored)"
    else
        _fail "omv-zfs-replicate — --no-snapshot -r 1: source snapshots were pruned despite --no-snapshot" ""
    fi
else
    _fail "omv-zfs-replicate — --no-snapshot -r 1: send failed" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi

# 7. Two replication jobs sharing the same source prefix and --no-snapshot do not
#    conflict: both replicate independently to separate destinations.
zfs create "$POOL/nssrc2" 2>/dev/null || true
zfs snapshot "$POOL/nssrc2@nstest2-$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true

if /usr/sbin/omv-zfs-replicate \
        "$POOL/nssrc2" "nstest2" "$POOL/nsdst2a" \
        "local" "" "" "root" 22 0 0 --no-snapshot >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — --no-snapshot multi-dest: first destination send succeeded"
else
    _fail "omv-zfs-replicate — --no-snapshot multi-dest: first destination send failed" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi

if /usr/sbin/omv-zfs-replicate \
        "$POOL/nssrc2" "nstest2" "$POOL/nsdst2b" \
        "local" "" "" "root" 22 0 0 --no-snapshot >/dev/null 2>&1; then
    _pass "omv-zfs-replicate — --no-snapshot multi-dest: second destination send succeeded"
else
    _fail "omv-zfs-replicate — --no-snapshot multi-dest: second destination send failed" \
          "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
fi

NS2_SRC_COUNT=$(zfs list -H -t snapshot -o name -r "$POOL/nssrc2" \
    2>/dev/null | grep -c "@nstest2-" || true)
if [ "$NS2_SRC_COUNT" -eq 1 ]; then
    _pass "omv-zfs-replicate — --no-snapshot multi-dest: exactly 1 source snapshot (no extras created)"
else
    _fail "omv-zfs-replicate — --no-snapshot multi-dest: expected 1 source snapshot, found $NS2_SRC_COUNT" ""
fi

if zfs list "$POOL/nsdst2a" &>/dev/null && zfs list "$POOL/nsdst2b" &>/dev/null; then
    _pass "omv-zfs-replicate — --no-snapshot multi-dest: both destination datasets exist"
else
    _fail "omv-zfs-replicate — --no-snapshot multi-dest: one or both destination datasets missing" ""
fi

# ===========================================================================
section "omv-zfs-replicate — pull mode"
# ===========================================================================
# A stub ssh runs the remote command line locally through sh, as sshd would, so
# source and destination are both on the test pool and no second host is needed.

PULL_SSH_DIR=$(mktemp -d)
cat > "${PULL_SSH_DIR}/ssh" <<'EOS'
#!/bin/bash
printf '%s\n' "$*" >> "$(dirname "$0")/calls"
[ "$1" = "-n" ] && exec < /dev/null
exec sh -c "${@: -1}"
EOS
chmod +x "${PULL_SSH_DIR}/ssh"

# Usage: pull_repl <src> <dst> <recursive> [flags...]
pull_repl() {
    local src=$1 dst=$2 rec=$3
    shift 3
    PATH="${PULL_SSH_DIR}:${PATH}" /usr/sbin/omv-zfs-replicate \
        "$src" "pull" "$dst" "pull" "stubhost" "" "root" 22 "$rec" 0 "$@" >/dev/null 2>&1
}
pull_check() {
    local desc=$1
    shift
    if "$@"; then
        _pass "omv-zfs-replicate — pull: $desc"
    else
        _fail "omv-zfs-replicate — pull: $desc" "$(tail -5 /var/log/omv-zfs-replicate.log 2>/dev/null)"
    fi
}
pull_check_fails() {
    local desc=$1
    shift
    if "$@"; then
        _fail "omv-zfs-replicate — pull: $desc" "expected failure but command succeeded"
    else
        _pass "omv-zfs-replicate — pull: $desc"
    fi
}
pull_exists() { zfs list "$1" >/dev/null 2>&1; }
pull_snap_count() { zfs list -H -t snapshot -o name -d 1 "$1" 2>/dev/null | grep -c "@pull-" || true; }

zfs create "$POOL/pullsrc" 2>/dev/null || true
zfs create "$POOL/pullsrc/child" 2>/dev/null || true
zfs create -V 16M "$POOL/pullsrc/vol" 2>/dev/null || true
zfs set mountpoint=/omvzfstest-pull-child "$POOL/pullsrc/child" 2>/dev/null || true

pull_check "recursive full receive succeeded" pull_repl "$POOL/pullsrc" "$POOL/pulldst" 1
pull_check "child dataset received" pull_exists "$POOL/pulldst/child"
pull_check "child volume received" pull_exists "$POOL/pulldst/vol"
pull_check "zfs send ran through ssh" grep -q "zfs send" "${PULL_SSH_DIR}/calls"
pull_check_fails "zfs receive did not run through ssh" grep -q "zfs receive" "${PULL_SSH_DIR}/calls"
pull_check "destination is read-only" \
    [ "$(zfs get -H -o value readonly "$POOL/pulldst/child" 2>/dev/null)" = "on" ]
pull_check "source mountpoint not applied to destination" \
    [ "$(zfs get -H -o value mountpoint "$POOL/pulldst/child" 2>/dev/null)" != "/omvzfstest-pull-child" ]

# Deletions on the source must not propagate to the destination.
sleep 1
pull_check "recursive incremental receive succeeded" pull_repl "$POOL/pullsrc" "$POOL/pulldst" 1
PULL_OLDEST=$(zfs list -H -t snapshot -o name -s creation -d 1 "$POOL/pullsrc" 2>/dev/null | head -1)
zfs destroy -r "$PULL_OLDEST" 2>/dev/null || true
zfs destroy -r "$POOL/pullsrc/child" 2>/dev/null || true
sleep 1
pull_check "incremental after source deletions succeeded" pull_repl "$POOL/pullsrc" "$POOL/pulldst" 1
pull_check "snapshot deleted on source is kept on destination" \
    pull_exists "$POOL/pulldst@${PULL_OLDEST##*@}"
pull_check "dataset deleted on source is kept on destination" \
    pull_exists "$POOL/pulldst/child"

# Retention prunes the source only.  Several snapshots are pruned in one run to
# catch ssh consuming the loop's stdin.
zfs create "$POOL/pullsrc2" 2>/dev/null || true
for _ in 1 2 3 4; do
    pull_repl "$POOL/pullsrc2" "$POOL/pulldst2" 0
    sleep 1
done
pull_check "-r 1 run succeeded" pull_repl "$POOL/pullsrc2" "$POOL/pulldst2" 0 -r 1
pull_check "-r 1 pruned source to 1 snapshot" [ "$(pull_snap_count "$POOL/pullsrc2")" -eq 1 ]
pull_check "-r 1 kept all 5 destination snapshots" [ "$(pull_snap_count "$POOL/pulldst2")" -eq 5 ]

# --no-snapshot leaves the source untouched.
pull_check "--no-snapshot is up to date" pull_repl "$POOL/pullsrc2" "$POOL/pulldst2" 0 --no-snapshot
pull_check "--no-snapshot created no source snapshot" [ "$(pull_snap_count "$POOL/pullsrc2")" -eq 1 ]

# Destination retention, applied even when there is nothing new to receive.
zfs snapshot "$POOL/pulldst2@other-keep" 2>/dev/null || true
pull_check "--dest-retention 3 run succeeded" \
    pull_repl "$POOL/pullsrc2" "$POOL/pulldst2" 0 --no-snapshot --dest-retention 3
pull_check "--dest-retention 3 kept 3 destination snapshots" [ "$(pull_snap_count "$POOL/pulldst2")" -eq 3 ]
pull_check "--dest-retention kept snapshot with another prefix" pull_exists "$POOL/pulldst2@other-keep"
zfs destroy "$POOL/pulldst2@other-keep" 2>/dev/null || true
sleep 1
pull_check "--dest-retention 1 run succeeded" pull_repl "$POOL/pullsrc2" "$POOL/pulldst2" 0 --dest-retention 1
pull_check "--dest-retention 1 kept 1 destination snapshot" [ "$(pull_snap_count "$POOL/pulldst2")" -eq 1 ]
sleep 1
pull_check "incremental still works after destination pruning" \
    pull_repl "$POOL/pullsrc2" "$POOL/pulldst2" 0 --dest-retention 1

sleep 1
pull_check "recursive --dest-retention 1 run succeeded" \
    pull_repl "$POOL/pullsrc" "$POOL/pulldst" 1 --dest-retention 1
pull_check "recursive --dest-retention 1 pruned child volume" [ "$(pull_snap_count "$POOL/pulldst/vol")" -eq 1 ]
pull_check "recursive --dest-retention kept dataset deleted on source" pull_exists "$POOL/pulldst/child"

# Existing destinations without a common snapshot must never be overwritten.
zfs create "$POOL/pullexist" 2>/dev/null || true
pull_check_fails "refuses existing unrelated destination" pull_repl "$POOL/pullsrc2" "$POOL/pullexist" 0
pull_check_fails "fails on nonexistent source" pull_repl "$POOL/pullnosuch" "$POOL/pulldst3" 0

# The RPC must accept the pull type and keep the remote connection fields.
PULL_JOB_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'uuid':              '$OMV_NEW_UUID',
    'enable': False, 'dataset': 'tank/remote', 'recursive': False, 'raw': False,
    'retention': 0, 'destretention': 7, 'nosnapshot': True, 'usebookmarks': False, 'prefix': 'pull',
    'type': 'pull', 'dest': '$POOL/pulldst', 'remotehost': 'stubhost',
    'sshcertificateref': '', 'sshuser': 'backup', 'sshport': 2222,
    'execution': 'daily', 'minute': ['0'], 'hour': ['0'], 'dayofmonth': ['*'],
    'month': ['*'], 'dayofweek': ['*'], 'everynminute': False, 'everynhour': False,
    'everyndayofmonth': False, 'sendemail': False, 'emailonerror': False,
    'comment': 'pull test',
}))
")
PULL_JOB_RAW=$(rpc "Zfs" "setReplicationJob" "$PULL_JOB_PARAMS" 2>&1) || true
PULL_JOB_SAVED=$(echo "$PULL_JOB_RAW" | python3 -c \
    "import sys,json; d=json.load(sys.stdin); print(d['type'],d['remotehost'],d['sshuser'],d['sshport'],d['destretention'],d['uuid'])" 2>/dev/null || echo "")
if [[ "$PULL_JOB_SAVED" == "pull stubhost backup 2222 7 "* ]]; then
    _pass "setReplicationJob — pull type and remote fields saved"
    assert_rpc "deleteReplicationJob — pull" "Zfs" "deleteReplicationJob" \
        "{\"uuid\":\"${PULL_JOB_SAVED##* }\"}" >/dev/null || true
else
    _fail "setReplicationJob — pull type and remote fields saved" "${PULL_JOB_RAW:0:200}"
fi

rm -rf "$PULL_SSH_DIR"
for ds in pullsrc pulldst pullsrc2 pulldst2 pullexist; do
    zfs destroy -r "$POOL/$ds" 2>/dev/null || true
done
rmdir /omvzfstest-pull-child 2>/dev/null || true

# ===========================================================================
section "omv-zfs-snapshot script — time-based retention"
# ===========================================================================
# Verify that -u days pruning works by manufacturing a snapshot whose name
# contains a 30-days-old timestamp (the script compares names lexicographically
# so this is enough to trigger the pruning path without waiting).

zfs create "$POOL/snaptsrc" 2>/dev/null || true

OLD_TS=$(date -d "30 days ago" +%Y%m%d-%H%M%S)
zfs snapshot "$POOL/snaptsrc@tstest-${OLD_TS}" 2>/dev/null || true

# Run with 7-day retention — the 30-day-old snapshot should be pruned.
if /usr/sbin/omv-zfs-snapshot \
        "$POOL/snaptsrc" "tstest" 7 0 -u days >/dev/null 2>&1; then
    _pass "omv-zfs-snapshot — -u days: script exits 0"
else
    _fail "omv-zfs-snapshot — -u days: script exited non-zero" \
          "$(tail -5 /var/log/omv-zfs-snapshot.log 2>/dev/null)"
fi

# The artificially old snapshot should have been pruned.
if ! zfs list -H -t snapshot "$POOL/snaptsrc@tstest-${OLD_TS}" &>/dev/null; then
    _pass "omv-zfs-snapshot — -u days: old snapshot pruned correctly"
else
    _fail "omv-zfs-snapshot — -u days: 30-day-old snapshot was not pruned" ""
fi

# A snapshot created by this run (today) must NOT be pruned.
TSTEST_COUNT=$(zfs list -H -t snapshot -o name -r "$POOL/snaptsrc" \
    2>/dev/null | grep -c "@tstest-" || true)
if [ "$TSTEST_COUNT" -ge 1 ]; then
    _pass "omv-zfs-snapshot — -u days: recent snapshot retained"
else
    _fail "omv-zfs-snapshot — -u days: all snapshots were pruned (recent one should survive)" ""
fi

# Verify count-based retention still works correctly on the same dataset.
sleep 1
/usr/sbin/omv-zfs-snapshot "$POOL/snaptsrc" "tstest" 7 0 >/dev/null 2>&1 || true
sleep 1
/usr/sbin/omv-zfs-snapshot "$POOL/snaptsrc" "tstest" 1 0 >/dev/null 2>&1 || true

TSTEST_FINAL=$(zfs list -H -t snapshot -o name -r "$POOL/snaptsrc" \
    2>/dev/null | grep -c "@tstest-" || true)
if [ "$TSTEST_FINAL" -le 1 ]; then
    _pass "omv-zfs-snapshot — count mode: retention=1 caps to ≤1 snapshot"
else
    _fail "omv-zfs-snapshot — count mode: expected ≤1 snapshot, found $TSTEST_FINAL" ""
fi

# Bug 3 regression: the "Done" message must report the post-prune count, not
# the pre-prune count captured in $SNAPS.  Create 3 snapshots, then run with
# retention=1 and confirm the reported count matches the actual ZFS count.
DONEMSG_DS="$POOL/snapdone"
zfs create "$DONEMSG_DS" 2>/dev/null || true
for _i in 1 2 3; do
    sleep 1
    zfs snapshot "${DONEMSG_DS}@done-$(date +%Y%m%d-%H%M%S)"
done
# Sleep 2 s so the script's own snapshot gets a timestamp distinct from the
# last pre-created one (same-second collision would make zfs snapshot fail).
sleep 2
# The script tees all output to /var/log/omv-zfs-snapshot.log internally.
# Capture via command substitution is unreliable (background tee process can
# exit after the subshell closes), so read the log line directly instead.
/usr/sbin/omv-zfs-snapshot "$DONEMSG_DS" "done" 1 0 >/dev/null 2>&1 || true
# Extract the count from the most recent "Done." line for this dataset.
DONEMSG_REPORTED=$(grep "Done\. ${DONEMSG_DS} has" /var/log/omv-zfs-snapshot.log \
    | tail -1 | grep -oP '(?<=has )\d+(?= snapshot)' || echo "")
DONEMSG_ACTUAL=$(zfs list -H -t snapshot -o name -r "$DONEMSG_DS" 2>/dev/null \
    | grep -c "^${DONEMSG_DS}@done-" || true)
if [ -n "$DONEMSG_REPORTED" ] && [ "$DONEMSG_REPORTED" = "$DONEMSG_ACTUAL" ]; then
    _pass "omv-zfs-snapshot — Done message count ($DONEMSG_REPORTED) matches actual ZFS count (fix: re-queries after prune)"
else
    _fail "omv-zfs-snapshot — Done message count mismatch: reported=$DONEMSG_REPORTED actual=$DONEMSG_ACTUAL (regression: stale pre-prune count)" \
          "$(grep "Done\. ${DONEMSG_DS} has\|${DONEMSG_DS}@done-" /var/log/omv-zfs-snapshot.log | tail -5)"
fi
zfs destroy -r "$DONEMSG_DS" 2>/dev/null || true
unset DONEMSG_DS DONEMSG_REPORTED DONEMSG_ACTUAL _i

# ===========================================================================
section "Cron files — omv-salt deploy generates valid entries"
# ===========================================================================
# Regression: Jinja2 whitespace bug split the >/dev/null redirect onto its
# own line, causing cron to log "Error: bad minute" on every reload.
# This section creates one snapshot job and one scrub job, deploys the cron
# state, then validates the generated files.

CRON_SNAP_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'uuid':             '$OMV_NEW_UUID',
    'enable':           True,
    'dataset':          '$POOL',
    'prefix':           'crontest-',
    'retention':        3,
    'retentionunit':    'count',
    'execution':        'daily',
    'minute':           ['0'],
    'hour':             ['3'],
    'dayofmonth':       ['*'],
    'month':            ['*'],
    'dayofweek':        ['*'],
    'everynminute':     False,
    'everynhour':       False,
    'everyndayofmonth': False,
    'sendemail':        False,
    'emailonerror':     False,
    'comment':          'cron regression test',
}))
")
CRON_SCRUB_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'uuid':             '$OMV_NEW_UUID',
    'enable':           True,
    'pool':             '$POOL',
    'execution':        'weekly',
    'minute':           ['0'],
    'hour':             ['0'],
    'dayofmonth':       ['*'],
    'month':            ['*'],
    'dayofweek':        ['0'],
    'everynminute':     False,
    'everynhour':       False,
    'everyndayofmonth': False,
    'sendemail':        False,
    'comment':          'cron scrub regression test',
}))
")

CRON_REPL_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'uuid':             '$OMV_NEW_UUID',
    'enable':           True,
    'dataset':          '$POOL',
    'prefix':           'cronrepl',
    'recursive':        False,
    'raw':              False,
    'retention':        0,
    'usebookmarks':     False,
    'type':             'local',
    'dest':             '${POOL}/cronrepldst',
    'remotehost':       '',
    'sshcertificateref': '',
    'sshuser':          'root',
    'sshport':          22,
    'execution':        'daily',
    'minute':           ['0'],
    'hour':             ['4'],
    'dayofmonth':       ['*'],
    'month':            ['*'],
    'dayofweek':        ['*'],
    'everynminute':     False,
    'everynhour':       False,
    'everyndayofmonth': False,
    'sendemail':        False,
    'emailonerror':     False,
    'comment':          'cron replication regression test',
}))
")

CRON_SNAP_UUID=""
CRON_SCRUB_UUID=""
CRON_REPL_UUID=""

CRON_SNAP_RAW=$(rpc "Zfs" "setSnapshotJob" "$CRON_SNAP_PARAMS" 2>&1) && {
    CRON_SNAP_UUID=$(echo "$CRON_SNAP_RAW" | python3 -c \
        "import sys,json; d=json.load(sys.stdin); print(d.get('uuid',''))" 2>/dev/null || echo "")
    [ -n "$CRON_SNAP_UUID" ] \
        && _pass "cron — snapshot job created" \
        || _fail "cron — snapshot job: UUID missing" "${CRON_SNAP_RAW:0:200}"
} || _fail "cron — setSnapshotJob failed" "${CRON_SNAP_RAW:0:200}"

CRON_SCRUB_RAW=$(rpc "Zfs" "setScrubJob" "$CRON_SCRUB_PARAMS" 2>&1) && {
    CRON_SCRUB_UUID=$(echo "$CRON_SCRUB_RAW" | python3 -c \
        "import sys,json; d=json.load(sys.stdin); print(d.get('uuid',''))" 2>/dev/null || echo "")
    [ -n "$CRON_SCRUB_UUID" ] \
        && _pass "cron — scrub job created" \
        || _fail "cron — scrub job: UUID missing" "${CRON_SCRUB_RAW:0:200}"
} || _fail "cron — setScrubJob failed" "${CRON_SCRUB_RAW:0:200}"

CRON_REPL_RAW=$(rpc "Zfs" "setReplicationJob" "$CRON_REPL_PARAMS" 2>&1) && {
    CRON_REPL_UUID=$(echo "$CRON_REPL_RAW" | python3 -c \
        "import sys,json; d=json.load(sys.stdin); print(d.get('uuid',''))" 2>/dev/null || echo "")
    [ -n "$CRON_REPL_UUID" ] \
        && _pass "cron — replication job created" \
        || _fail "cron — replication job: UUID missing" "${CRON_REPL_RAW:0:200}"
} || _fail "cron — setReplicationJob failed" "${CRON_REPL_RAW:0:200}"

# Deploy the cron state to write the files.
if omv-salt deploy run zfscron 2>/dev/null; then
    _pass "cron — omv-salt deploy run zfscron succeeded"
else
    _fail "cron — omv-salt deploy run zfscron failed" ""
fi

# Validate each generated cron file.
# check_cron_file <label> <file> <expected-string>
check_cron_file() {
    local label=$1 file=$2 needle=$3

    if [ ! -f "$file" ]; then
        _fail "$label — file not found: $file" ""
        return
    fi

    # Orphaned redirect: a line whose first non-whitespace token is '>' or '2>&1'.
    # This is the classic Jinja2 missing -%} whitespace bug.
    local orphan
    orphan=$(grep -nE '^\s*(>|2>&1)' "$file" || true)
    if [ -z "$orphan" ]; then
        _pass "$label — no orphaned redirect lines"
    else
        _fail "$label — redirect split onto its own line" "$orphan"
    fi

    # Every active line (not comment / blank / variable assignment) must carry
    # at least the schedule + user + command on a single line.
    # @keyword lines need ≥ 3 tokens; 5-field lines need ≥ 7 tokens.
    local bad
    bad=$(grep -vE '^\s*(#|$|[A-Z_]+=)' "$file" | while IFS= read -r line; do
        tokens=$(echo "$line" | awk '{print NF}')
        if echo "$line" | grep -qE '^\s*@'; then
            [ "$tokens" -lt 3 ] && echo "  too few tokens: $line"
        else
            [ "$tokens" -lt 7 ] && echo "  too few tokens: $line"
        fi
    done || true)
    if [ -z "$bad" ]; then
        _pass "$label — all active lines have schedule + user + command"
    else
        _fail "$label — malformed cron line(s)" "$bad"
    fi

    # The pool/dataset name must appear in the file.
    if grep -qF "$needle" "$file"; then
        _pass "$label — pool/dataset '$needle' present in file"
    else
        _fail "$label — pool/dataset '$needle' not found" "$(cat "$file")"
    fi
}

SNAP_CRON_FILE=/etc/cron.d/openmediavault-zfs-snapshots
SCRUB_CRON_FILE=/etc/cron.d/openmediavault-zfs-scrub
REPL_CRON_FILE=/etc/cron.d/openmediavault-zfs-replication

check_cron_file "snapshot cron"    "$SNAP_CRON_FILE"  "$POOL"
check_cron_file "scrub cron"       "$SCRUB_CRON_FILE" "$POOL"
check_cron_file "replication cron" "$REPL_CRON_FILE"  "$POOL"

# Clean up: delete jobs and redeploy to leave cron files empty.
[ -n "$CRON_SNAP_UUID"  ] && omv-rpc -u admin "Zfs" "deleteSnapshotJob" \
    "{\"uuid\":\"$CRON_SNAP_UUID\"}"  >/dev/null 2>&1 || true
[ -n "$CRON_SCRUB_UUID" ] && omv-rpc -u admin "Zfs" "deleteScrubJob" \
    "{\"uuid\":\"$CRON_SCRUB_UUID\"}" >/dev/null 2>&1 || true
[ -n "$CRON_REPL_UUID"  ] && omv-rpc -u admin "Zfs" "deleteReplicationJob" \
    "{\"uuid\":\"$CRON_REPL_UUID\"}"  >/dev/null 2>&1 || true
omv-salt deploy run zfscron >/dev/null 2>&1 || true

# ===========================================================================
section "Volume — thick and thin"
# ===========================================================================

assert_rpc "addObject — volume vol1 (thick, 100 MiB)" "Zfs" "addObject" \
    "{\"type\":\"volume\",\"path\":\"$POOL\",\"name\":\"vol1\",\"size\":\"104857600\",\"thinvol\":false}"

assert_rpc "addObject — volume vol2 (thin, 100 MiB)" "Zfs" "addObject" \
    "{\"type\":\"volume\",\"path\":\"$POOL\",\"name\":\"vol2\",\"size\":\"104857600\",\"thinvol\":true}"

assert_rpc "getObjectDetails (Volume)" "Zfs" "getObjectDetails" \
    "{\"name\":\"$POOL/vol1\",\"type\":\"Volume\"}" "volsize"

assert_rpc "getProperties (Volume)" "Zfs" "getProperties" \
    "{\"name\":\"$POOL/vol1\",\"type\":\"Volume\",\"start\":0,\"limit\":null}" \
    "volsize"

assert_rpc "deleteObject — vol1 (thick)" "Zfs" "deleteObject" \
    "{\"name\":\"$POOL/vol1\",\"mp\":\"\",\"type\":\"Volume\"}"

assert_rpc "deleteObject — vol2 (thin)" "Zfs" "deleteObject" \
    "{\"name\":\"$POOL/vol2\",\"mp\":\"\",\"type\":\"Volume\"}"

# ===========================================================================
section "Discover — add new (CLI-created dataset)"
# ===========================================================================

info "Creating $POOL/cli_fs directly via ZFS CLI (bypassing plugin)"
zfs create "$POOL/cli_fs"

assert_rpc_bg "doDiscoverBg — addMissing=true: picks up CLI-created dataset" \
    "Zfs" "doDiscoverBg" '{"addMissing":true,"deleteStale":false}'

if [ "$(mntent_exists "$POOL/cli_fs")" = "True" ]; then
    _pass "mntent entry created for $POOL/cli_fs"
else
    _fail "mntent entry for $POOL/cli_fs not found" "FsTab check returned False"
fi

# ===========================================================================
section "Discover — delete stale (CLI-destroyed dataset)"
# ===========================================================================

info "Destroying $POOL/cli_fs via ZFS CLI (leaving stale mntent entry)"
zfs destroy "$POOL/cli_fs"

assert_rpc_bg "doDiscoverBg — deleteStale=true: removes stale entry" \
    "Zfs" "doDiscoverBg" '{"addMissing":false,"deleteStale":true}'

if [ "$(mntent_exists "$POOL/cli_fs")" = "False" ]; then
    _pass "stale mntent entry for $POOL/cli_fs removed"
else
    _fail "stale mntent entry for $POOL/cli_fs still present" ""
fi

# ===========================================================================
section "Discover — addMissing=true does not error on stale entries"
# ===========================================================================

info "Creating $POOL/stale_fs, registering it, then destroying it via CLI"
zfs create "$POOL/stale_fs"
omv-rpc -u admin "Zfs" "doDiscover" \
    '{"addMissing":true,"deleteStale":false}' >/dev/null 2>&1 || true
zfs destroy "$POOL/stale_fs"

assert_rpc_bg "doDiscoverBg — addMissing=true with stale entry present: no error" \
    "Zfs" "doDiscoverBg" '{"addMissing":true,"deleteStale":false}'

# Clean up the stale entry.
omv-rpc -u admin "Zfs" "doDiscover" \
    '{"addMissing":false,"deleteStale":true}' >/dev/null 2>&1 || true

# ===========================================================================
section "Encryption — unloadEncryptionKey with child dataset mounted"
# ===========================================================================
# Regression: unload-key used to fail with "busy" when child datasets sharing
# the same encryption root were still mounted.  The fix adds -r to both the
# zfs unmount and zfs unload-key calls.

ENC_DS="$POOL/secure"
ENC_CHILD="$POOL/secure/child"
ENC_PASS="OmvZfsTestPass123!"

info "Creating encrypted dataset $ENC_DS"
# canmount=noauto prevents ZED/systemd from auto-remounting between the
# force-unmount and unload-key steps, which would cause a spurious "busy" error.
if printf '%s' "$ENC_PASS" | zfs create \
        -o encryption=aes-256-gcm \
        -o keyformat=passphrase \
        -o keylocation=prompt \
        -o canmount=noauto \
        "$ENC_DS" 2>/dev/null; then
    _pass "encrypted dataset $ENC_DS created"
else
    _fail "encrypted dataset $ENC_DS creation failed" ""
fi

info "Creating child dataset $ENC_CHILD"
if zfs create -o canmount=noauto "$ENC_CHILD" 2>/dev/null; then
    _pass "child dataset $ENC_CHILD created"
else
    _fail "child dataset $ENC_CHILD creation failed" ""
fi

# Explicitly mount both so the RPC has something to unmount.
zfs mount "$ENC_DS"   2>/dev/null || true
zfs mount "$ENC_CHILD" 2>/dev/null || true

# Confirm both are mounted before the test.
if mountpoint -q "/$ENC_DS" 2>/dev/null && mountpoint -q "/$ENC_CHILD" 2>/dev/null; then
    _pass "both datasets mounted before unload"
else
    _fail "datasets not mounted as expected before unload" "pre-condition check failed"
fi

# This is the regression case: previously failed with
# "Key unload error: '...' is busy" because the child was still mounted.
assert_rpc "unloadEncryptionKey — parent with child mounted (busy regression)" \
    "Zfs" "unloadEncryptionKey" "{\"name\":\"$ENC_DS\"}" "unloaded"

KEYSTATUS=$(zfs get -H -o value keystatus "$ENC_DS" 2>/dev/null || echo "unknown")
if [ "$KEYSTATUS" = "unavailable" ]; then
    _pass "keystatus=unavailable after unload"
else
    _fail "keystatus should be unavailable, got: $KEYSTATUS" ""
fi

if ! mountpoint -q "/$ENC_CHILD" 2>/dev/null; then
    _pass "child dataset unmounted after recursive unload"
else
    _fail "child dataset still mounted after unload" ""
fi

if ! mountpoint -q "/$ENC_DS" 2>/dev/null; then
    _pass "parent dataset unmounted after unload"
else
    _fail "parent dataset still mounted after unload" ""
fi

# Reload key for cleanup (no need to remount — destroy works with key loaded).
info "Reloading key for cleanup"
printf '%s' "$ENC_PASS" | zfs load-key "$ENC_DS" 2>/dev/null || true
zfs destroy -r "$ENC_DS" 2>/dev/null || true

# ===========================================================================
section "Clone & Promote — encrypted dataset edge cases"
# ===========================================================================
# Exercises:
#   - isencryptionroot field correctly reflects encryptionroot in listDatasets
#   - unloadEncryptionKey/loadEncryptionKey rejected for non-encryptionroot clones
#   - deleteObject on promoted clone reports the dependent dataset by name
#   - deleteObject with zfs destroy -r cleans up orphaned snapshots

ENC_SRC="$POOL/enc_src"
ENC_CLONE="$POOL/enc_clone"
ENC_CP="OmvZfsCloneTestPass456!"

info "Creating encrypted dataset $ENC_SRC"
if printf '%s' "$ENC_CP" | zfs create \
        -o encryption=aes-256-gcm \
        -o keyformat=passphrase \
        -o keylocation=prompt \
        -o canmount=noauto \
        "$ENC_SRC" 2>/dev/null; then
    _pass "enc_src — encrypted dataset created"
    zfs mount "$ENC_SRC" 2>/dev/null || true
    omv-rpc -u admin "Zfs" "doDiscover" \
        '{"addMissing":true,"deleteStale":false}' >/dev/null 2>&1 || true
else
    _fail "enc_src — encrypted dataset creation failed" ""
fi

# --- Clone enc_src via the RPC (auto-creates a snapshot) ---
CLONE_PARAMS=$(python3 -c "import json; print(json.dumps({'name':'$ENC_SRC','clonename':'enc_clone'}))")
assert_rpc "cloneDataset — clone encrypted dataset" "Zfs" "cloneDataset" "$CLONE_PARAMS"
zfs mount "$ENC_CLONE" 2>/dev/null || true

# --- isencryptionroot before promote ---
ENC_CLONE_MP=$(zfs get -H -o value mountpoint "$ENC_CLONE" 2>/dev/null || echo "")
ENC_SRC_MP=$(zfs get -H -o value mountpoint   "$ENC_SRC"   2>/dev/null || echo "")

DS_LIST=$(omv-rpc -u admin "Zfs" "listDatasets" \
    '{"start":0,"limit":null,"sortfield":null,"sortdir":null}' 2>/dev/null || echo "[]")

_enc_is_root() {
    # $1 = path; echos true/false/missing/not_found
    # listDatasets returns {"data":[...],"total":N} via applyFilter
    echo "$DS_LIST" | python3 -c "
import sys, json
raw = json.load(sys.stdin)
items = raw['data'] if isinstance(raw, dict) and 'data' in raw else raw
obj = next((o for o in items if o.get('path') == '$1'), None)
print(str(obj.get('isencryptionroot', 'missing')).lower() if obj else 'not_found')
" 2>/dev/null || echo "error"
}

SRC_IS_ROOT=$(_enc_is_root "$ENC_SRC")
CLONE_IS_ROOT=$(_enc_is_root "$ENC_CLONE")

if [ "$SRC_IS_ROOT" = "true" ]; then
    _pass "isencryptionroot — enc_src is true (is the encryption root)"
else
    _fail "isencryptionroot — enc_src should be true, got: $SRC_IS_ROOT" ""
fi
if [ "$CLONE_IS_ROOT" = "false" ]; then
    _pass "isencryptionroot — enc_clone is false (inherits enc_src as root)"
else
    _fail "isencryptionroot — enc_clone should be false, got: $CLONE_IS_ROOT" ""
fi

# --- unloadEncryptionKey on non-root clone must be rejected with clear error ---
UNLOAD_OUT=$(omv-rpc -u admin "Zfs" "unloadEncryptionKey" \
    "{\"name\":\"$ENC_CLONE\"}" 2>&1) || true
if echo "$UNLOAD_OUT" | grep -qi "encryption root\|encryptionroot\|independently"; then
    _pass "unloadEncryptionKey — non-root clone rejected with encryptionroot error"
else
    _fail "unloadEncryptionKey — expected encryptionroot rejection for non-root clone" \
          "${UNLOAD_OUT:0:300}"
fi
# Verify enc_src key was NOT unloaded (the guard must fire before any side effects).
KEYSTATUS_SRC=$(zfs get -H -o value keystatus "$ENC_SRC" 2>/dev/null || echo "unknown")
if [ "$KEYSTATUS_SRC" = "available" ]; then
    _pass "unloadEncryptionKey — rejection did not affect enc_src key"
else
    _fail "unloadEncryptionKey — enc_src key should still be available, got: $KEYSTATUS_SRC" ""
fi

# --- loadEncryptionKey on non-root clone must be rejected ---
# First lock the real encryptionroot, then try to unlock via the clone.
# The unloadEncryptionKey RPC unmounts all datasets sharing this encryptionroot
# (including sibling clones) before calling zfs unload-key, so no manual
# unmount is required here.
assert_rpc "unloadEncryptionKey — lock the real root (enc_src) before clone-unlock test" \
    "Zfs" "unloadEncryptionKey" "{\"name\":\"$ENC_SRC\"}" "unloaded"

LOAD_PARAMS=$(python3 -c "import json; print(json.dumps({'name':'$ENC_CLONE','key':'$ENC_CP'}))")
LOAD_OUT=$(omv-rpc -u admin "Zfs" "loadEncryptionKey" "$LOAD_PARAMS" 2>&1) || true
if echo "$LOAD_OUT" | grep -qi "encryption root\|encryptionroot\|independently"; then
    _pass "loadEncryptionKey — non-root clone rejected with encryptionroot error"
else
    _fail "loadEncryptionKey — expected encryptionroot rejection for non-root clone" \
          "${LOAD_OUT:0:300}"
fi

# Re-unlock enc_src (the real root) to continue.
RELOAD_PARAMS=$(python3 -c "import json; print(json.dumps({'name':'$ENC_SRC','key':'$ENC_CP'}))")
assert_rpc "loadEncryptionKey — re-unlock the real root (enc_src)" \
    "Zfs" "loadEncryptionKey" "$RELOAD_PARAMS" "loaded"

# --- Promote enc_clone; enc_clone becomes the new encryptionroot ---
assert_rpc "promoteDataset — promote enc_clone" \
    "Zfs" "promoteDataset" "{\"name\":\"$ENC_CLONE\"}"

sleep 1
omv-rpc -u admin "Zfs" "doDiscover" \
    '{"addMissing":true,"deleteStale":false}' >/dev/null 2>&1 || true

DS_LIST=$(omv-rpc -u admin "Zfs" "listDatasets" \
    '{"start":0,"limit":null,"sortfield":null,"sortdir":null}' 2>/dev/null || echo "[]")
POST_SRC_IS_ROOT=$(_enc_is_root "$ENC_SRC")
POST_CLONE_IS_ROOT=$(_enc_is_root "$ENC_CLONE")

if [ "$POST_CLONE_IS_ROOT" = "true" ]; then
    _pass "isencryptionroot after promote — enc_clone is now the encryption root"
else
    _fail "isencryptionroot after promote — enc_clone should be true, got: $POST_CLONE_IS_ROOT" ""
fi
if [ "$POST_SRC_IS_ROOT" = "false" ]; then
    _pass "isencryptionroot after promote — enc_src is no longer the encryption root"
else
    _fail "isencryptionroot after promote — enc_src should be false, got: $POST_SRC_IS_ROOT" ""
fi

# --- deleteObject on promoted enc_clone must fail: its snapshot is enc_src's origin ---
DEL_CLONE_OUT=$(omv-rpc -u admin "Zfs" "deleteObject" \
    "{\"name\":\"$ENC_CLONE\",\"mp\":\"$ENC_CLONE_MP\",\"type\":\"Filesystem\"}" 2>&1) || true
if echo "$DEL_CLONE_OUT" | grep -qi "origin\|dependent\|clone\|delete.*first"; then
    _pass "deleteObject — promoted clone deletion rejected: snapshot has dependents"
else
    _fail "deleteObject — expected dependent-clone error when deleting promoted clone" \
          "${DEL_CLONE_OUT:0:300}"
fi
if echo "$DEL_CLONE_OUT" | sed 's|\\/|/|g' | grep -qF "$ENC_SRC"; then
    _pass "deleteObject — error names the dependent dataset ($ENC_SRC)"
else
    _fail "deleteObject — error should name the dependent ($ENC_SRC)" \
          "${DEL_CLONE_OUT:0:300}"
fi

# Verify enc_clone still exists (deletion must have been fully aborted).
if zfs list -H -o name "$ENC_CLONE" >/dev/null 2>&1; then
    _pass "deleteObject — enc_clone still exists (delete was aborted)"
else
    _fail "deleteObject — enc_clone was destroyed despite having dependents" ""
fi

# --- Delete enc_src first (now the clone, no snapshot dependents) ---
assert_rpc "deleteObject — enc_src (now the dependent clone, delete first)" \
    "Zfs" "deleteObject" \
    "{\"name\":\"$ENC_SRC\",\"mp\":\"$ENC_SRC_MP\",\"type\":\"Filesystem\"}"
if ! zfs list -H -o name "$ENC_SRC" >/dev/null 2>&1; then
    _pass "deleteObject — enc_src destroyed successfully"
else
    _fail "deleteObject — enc_src still exists after delete" ""
fi

# --- Now enc_clone has an orphaned snapshot with no dependents.
#     deleteObject must succeed, using zfs destroy -r to remove the snapshot too. ---
assert_rpc "deleteObject — enc_clone (promoted, orphaned snapshot cleaned by -r)" \
    "Zfs" "deleteObject" \
    "{\"name\":\"$ENC_CLONE\",\"mp\":\"$ENC_CLONE_MP\",\"type\":\"Filesystem\"}"
if ! zfs list -H -o name "$ENC_CLONE" >/dev/null 2>&1; then
    _pass "deleteObject — enc_clone and its orphaned snapshot destroyed"
else
    _fail "deleteObject — enc_clone still exists after delete" ""
fi

unset ENC_SRC ENC_CLONE ENC_CLONE_MP ENC_SRC_MP ENC_CP
unset CLONE_PARAMS DS_LIST SRC_IS_ROOT CLONE_IS_ROOT
unset UNLOAD_OUT LOAD_PARAMS LOAD_OUT RELOAD_PARAMS
unset POST_SRC_IS_ROOT POST_CLONE_IS_ROOT DEL_CLONE_OUT

# ===========================================================================
section "Encryption — auto-unlock lifecycle"
# ===========================================================================
# Simulates the user workflow: enable encryption with auto-unlock, disable
# auto-unlock (removeAutoUnlock), then simulate a reboot by manually locking
# the dataset (unload-key) and re-unlocking via loadEncryptionKey.
#
# Also tests that doDiscover (deleteStale=true) does NOT remove the mntent
# entry for a locked (unmounted) encrypted dataset — the real-world risk when
# auto-unlock is off and the dataset isn't mounted at boot.

AU_DS="$POOL/au_test"
AU_PASS="AutoUnlockTestPass789!"

info "Creating encrypted dataset $AU_DS via enableEncryption RPC (autounlock=true)"
AU_ENC_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'path':           '$POOL',
    'name':           'au_test',
    'encryptiontype': 'aes-256-gcm',
    'key':            '$AU_PASS',
    'autounlock':     True,
}))
")
if omv-rpc -u admin "Zfs" "enableEncryption" "$AU_ENC_PARAMS" >/dev/null 2>&1; then
    _pass "enableEncryption — $AU_DS created with autounlock=true"
else
    _fail "enableEncryption — $AU_DS creation failed" ""
fi

# Verify the dataset exists and is mounted.
if zfs list -H -o name "$AU_DS" >/dev/null 2>&1; then
    _pass "enableEncryption — $AU_DS exists in ZFS"
else
    _fail "enableEncryption — $AU_DS not found in ZFS" ""
fi

AU_MP=$(zfs get -H -o value mountpoint "$AU_DS" 2>/dev/null || echo "")
if [ -n "$AU_MP" ] && [ "$AU_MP" != "none" ] && [ "$AU_MP" != "-" ] && mountpoint -q "$AU_MP" 2>/dev/null; then
    _pass "enableEncryption — $AU_DS is mounted at $AU_MP (CASE 2 regression)"
else
    _fail "enableEncryption — $AU_DS not mounted after RPC (CASE 2 regression)" \
          "enableEncryption must mount the new dataset; got mounted=$(zfs get -H -o value mounted "$AU_DS" 2>/dev/null)"
fi

# --- CASE 2 regression: addObject child filesystem on encrypted parent -------
# Creating a filesystem whose parent is an encrypted dataset must also result
# in the new dataset being mounted immediately, not just created.
AU_CHILD="$POOL/au_test/subfs"
assert_rpc "addObject — filesystem child of encrypted dataset (CASE 2)" \
    "Zfs" "addObject" \
    "{\"type\":\"filesystem\",\"path\":\"$POOL/au_test\",\"name\":\"subfs\",\"mountpoint\":\"\",\"compression\":\"\",\"recordsize\":\"\"}"
AU_CHILD_MOUNTED=$(zfs get -H -o value mounted "$AU_CHILD" 2>/dev/null || echo "no")
if [ "$AU_CHILD_MOUNTED" = "yes" ]; then
    _pass "addObject — child of encrypted dataset mounted (CASE 2 regression)"
else
    _fail "addObject — child of encrypted dataset not mounted (CASE 2 regression)" \
          "Expected mounted=yes after addObject, got: $AU_CHILD_MOUNTED"
fi

# Verify getEncryptionStatus reports autounlock=true and keystatus=available.
AU_STATUS=$(omv-rpc -u admin "Zfs" "getEncryptionStatus" \
    "{\"name\":\"$AU_DS\"}" 2>/dev/null || echo "{}")
AU_AUTOUNLOCK=$(echo "$AU_STATUS" | python3 -c \
    "import sys,json; d=json.load(sys.stdin); print(str(d.get('autounlock','')).lower())" \
    2>/dev/null || echo "")
AU_KEYSTATUS=$(echo "$AU_STATUS" | python3 -c \
    "import sys,json; d=json.load(sys.stdin); print(d.get('keystatus',''))" \
    2>/dev/null || echo "")
if [ "$AU_AUTOUNLOCK" = "true" ]; then
    _pass "getEncryptionStatus — autounlock=true after enableEncryption"
else
    _fail "getEncryptionStatus — autounlock should be true, got: $AU_AUTOUNLOCK" ""
fi
if [ "$AU_KEYSTATUS" = "available" ]; then
    _pass "getEncryptionStatus — keystatus=available (key loaded)"
else
    _fail "getEncryptionStatus — keystatus should be available, got: $AU_KEYSTATUS" ""
fi

# ---- Disable auto-unlock (removeAutoUnlock) --------------------------------
assert_rpc "removeAutoUnlock — disable auto-unlock on $AU_DS" \
    "Zfs" "removeAutoUnlock" "{\"name\":\"$AU_DS\"}"

# Keyfile must be gone.
# getKeyfilePath uses str_replace('/', '_', $name), so e.g. pool/au_test → pool_au_test.key
AU_KEYFILE="/etc/zfs/keys/$(echo "$AU_DS" | tr '/' '_').key"
if [ -f "$AU_KEYFILE" ]; then
    _fail "removeAutoUnlock — keyfile still present: $AU_KEYFILE" ""
else
    _pass "removeAutoUnlock — keyfile removed from /etc/zfs/keys/"
fi

# getEncryptionStatus must now report autounlock=false, keylocation=prompt.
AU_STATUS2=$(omv-rpc -u admin "Zfs" "getEncryptionStatus" \
    "{\"name\":\"$AU_DS\"}" 2>/dev/null || echo "{}")
AU_AUTOUNLOCK2=$(echo "$AU_STATUS2" | python3 -c \
    "import sys,json; d=json.load(sys.stdin); print(str(d.get('autounlock','')).lower())" \
    2>/dev/null || echo "")
AU_KEYLOC2=$(echo "$AU_STATUS2" | python3 -c \
    "import sys,json; d=json.load(sys.stdin); print(d.get('keylocation',''))" \
    2>/dev/null || echo "")
if [ "$AU_AUTOUNLOCK2" = "false" ]; then
    _pass "getEncryptionStatus — autounlock=false after removeAutoUnlock"
else
    _fail "getEncryptionStatus — autounlock should be false, got: $AU_AUTOUNLOCK2" ""
fi
if [ "$AU_KEYLOC2" = "prompt" ]; then
    _pass "getEncryptionStatus — keylocation=prompt after removeAutoUnlock"
else
    _fail "getEncryptionStatus — keylocation should be prompt, got: $AU_KEYLOC2" ""
fi

# ---- removeAutoUnlock must make the zfs-load-key@ unit non-interactive -----
# The no-prompt drop-in keeps boot from waiting for a passphrase now that
# auto-unlock is disabled.  The unit must not be masked (#120).
assert_noprompt_unit "removeAutoUnlock" "$AU_DS"

# The dataset is still unlocked: units depending on it — e.g. nfs-server after
# an export change — must still (re)start.  This is the #120 reproduction.
AU_MP=$(zfs get -H -o value mountpoint "$AU_DS" 2>/dev/null || echo "")
assert_dependent_unit_starts "removeAutoUnlock (dataset unlocked)" "$AU_MP"
if [ "$(zfs get -H -o value mounted "$AU_DS" 2>/dev/null)" = "yes" ]; then
    _pass "removeAutoUnlock — $AU_DS still mounted after dependent unit start"
else
    _fail "removeAutoUnlock — $AU_DS unmounted after dependent unit start" ""
fi

# ---- wait-for-remote-unlock.conf drop-in state must match active remote keys ---
# The drop-in is managed dynamically: present when any dataset has remote unlock
# configured, absent when none do.  Other datasets on the system may legitimately
# have remote unlock active, so we check the actual json count rather than assuming
# the test environment is clean.
AU_DROPIN="/etc/systemd/system/zfs-load-key@.service.d/wait-for-remote-unlock.conf"
AU_REMOTE_KEY_COUNT=$(ls /etc/zfs/remote-keys/*.json 2>/dev/null | wc -l)
if [ "$AU_REMOTE_KEY_COUNT" -eq 0 ]; then
    if [ ! -f "$AU_DROPIN" ]; then
        _pass "manageRemoteUnlockService — drop-in absent (no remote keys configured)"
    else
        _fail "manageRemoteUnlockService — drop-in present but no remote keys exist" \
              "drop-in should only exist when at least one dataset has remote unlock active"
    fi
else
    if [ -f "$AU_DROPIN" ]; then
        _pass "manageRemoteUnlockService — drop-in present ($AU_REMOTE_KEY_COUNT other remote key(s) configured)"
    else
        _fail "manageRemoteUnlockService — drop-in absent despite $AU_REMOTE_KEY_COUNT remote key(s) existing" \
              "drop-in should be present when any dataset has remote unlock active"
    fi
fi

# ---- Simulate reboot: lock the dataset (unload-key) ------------------------
# After disabling auto-unlock and rebooting, ZFS cannot load the key
# automatically (keylocation=prompt).  We simulate this by locking the
# dataset now via unloadEncryptionKey.
assert_rpc "unloadEncryptionKey — simulate post-reboot locked state" \
    "Zfs" "unloadEncryptionKey" "{\"name\":\"$AU_DS\"}" "unloaded"

AU_KEYSTATUS2=$(zfs get -H -o value keystatus "$AU_DS" 2>/dev/null || echo "unknown")
if [ "$AU_KEYSTATUS2" = "unavailable" ]; then
    _pass "simulate reboot — keystatus=unavailable (dataset locked, as after boot without auto-unlock)"
else
    _fail "simulate reboot — keystatus should be unavailable, got: $AU_KEYSTATUS2" ""
fi
# unloadEncryptionKey must stop the load-key unit; otherwise it stays
# 'active' (RemainAfterExit=yes) with the key unloaded.
AU_UNIT_LOCKED=$(systemctl is-active "$(loadkey_unit "$AU_DS")" 2>/dev/null || true)
if [ "$AU_UNIT_LOCKED" != "active" ]; then
    _pass "unloadEncryptionKey — $(loadkey_unit "$AU_DS") stopped ($AU_UNIT_LOCKED)"
else
    _fail "unloadEncryptionKey — $(loadkey_unit "$AU_DS") still active after locking" ""
fi
unset AU_UNIT_LOCKED
# What boot does with a locked prompt root: the load-key unit must fail
# straight away rather than wait on a passphrase prompt.
assert_loadkey_fails_fast "simulate reboot" "$AU_DS"

# ---- setAutoUnlock must reject a wrong passphrase before saving anything ----
# A wrong passphrase would otherwise be written to the keyfile and only fail at
# the next boot ("Incorrect key provided"), leaving the dataset locked.  The
# RPC must validate the key (dry-run zfs load-key) and refuse, leaving no keyfile.
AU_BAD_PARAMS=$(python3 -c "
import json
print(json.dumps({'name': '$AU_DS', 'keyloctype': 'local', 'key': 'WrongPassphrase000!'}))
")
assert_rpc_fails "setAutoUnlock — wrong passphrase rejected on $AU_DS" \
    "Zfs" "setAutoUnlock" "$AU_BAD_PARAMS"
if [ -f "$AU_KEYFILE" ]; then
    _fail "setAutoUnlock — keyfile must NOT be created for a wrong passphrase: $AU_KEYFILE" ""
else
    _pass "setAutoUnlock — no keyfile created after wrong-passphrase rejection"
fi
AU_KEYLOC_BAD=$(zfs get -H -o value keylocation "$AU_DS" 2>/dev/null || echo "unknown")
if [ "$AU_KEYLOC_BAD" = "prompt" ]; then
    _pass "setAutoUnlock — keylocation unchanged (prompt) after wrong-passphrase rejection"
else
    _fail "setAutoUnlock — keylocation must stay 'prompt' after rejection, got: $AU_KEYLOC_BAD" ""
fi

# ---- setAutoUnlock must drop the no-prompt drop-in (dataset locked) --------
# The round-trip is done here — after unloadEncryptionKey while datasets are
# unmounted — so that the daemon-reload inside setAutoUnlock/removeAutoUnlock
# does not interfere with the mount tracking of live filesystems.
AU_SET_PARAMS=$(python3 -c "
import json
print(json.dumps({'name': '$AU_DS', 'keyloctype': 'local', 'key': '$AU_PASS'}))
")
assert_rpc "setAutoUnlock — re-enable local auto-unlock on $AU_DS (dataset locked)" \
    "Zfs" "setAutoUnlock" "$AU_SET_PARAMS"

# keylocation=file:// — the generated unit must load the key itself at boot,
# so the no-prompt override has to be gone.
assert_no_noprompt_unit "setAutoUnlock (local)" "$AU_DS"
AU_EXECSTART=$(systemctl show -p ExecStart --value "$(loadkey_unit "$AU_DS")" 2>/dev/null)
if echo "$AU_EXECSTART" | grep -q "load-key"; then
    _pass "setAutoUnlock — effective ExecStart loads the key at boot"
else
    _fail "setAutoUnlock — effective ExecStart does not run zfs load-key" "${AU_EXECSTART:0:300}"
fi
if [ -f "$AU_KEYFILE" ]; then
    _pass "setAutoUnlock — keyfile re-created at $AU_KEYFILE"
else
    _fail "setAutoUnlock — keyfile not found at $AU_KEYFILE after re-enable" ""
fi

# Disable auto-unlock again (restores the drop-in) before the manual-unlock test.
assert_rpc "removeAutoUnlock — disable again before manual-unlock test" \
    "Zfs" "removeAutoUnlock" "{\"name\":\"$AU_DS\"}"
assert_noprompt_unit "removeAutoUnlock (2nd)" "$AU_DS"
assert_loadkey_fails_fast "removeAutoUnlock (2nd, locked)" "$AU_DS"


# ---- doDiscover(deleteStale=true) must NOT remove the mntent entry ---------
# This is the subtle bug: a locked dataset is unmounted, so its mountpoint
# looks "stale" to a naive discover pass.  The plugin must recognise encrypted
# locked datasets and keep their mntent entries intact.
if [ "$(mntent_exists "$AU_DS")" = "True" ]; then
    info "mntent entry present before discover (expected)"
    assert_rpc_bg "doDiscoverBg — deleteStale=true with locked encrypted dataset" \
        "Zfs" "doDiscoverBg" '{"addMissing":false,"deleteStale":true}'
    if [ "$(mntent_exists "$AU_DS")" = "True" ]; then
        _pass "doDiscover(deleteStale) — mntent entry preserved for locked encrypted dataset"
    else
        _fail "doDiscover(deleteStale) — mntent entry incorrectly removed for locked dataset" \
              "Files still exist in ZFS but OMV no longer tracks the filesystem"
    fi
else
    info "Skipping doDiscover(deleteStale) check — no mntent entry found (enableEncryption may not have registered one)"
fi

# ---- Manually unlock (simulating user action after reboot) -----------------
AU_LOAD_PARAMS=$(python3 -c "
import json
print(json.dumps({'name': '$AU_DS', 'key': '$AU_PASS'}))
")
assert_rpc "loadEncryptionKey — manually unlock after simulated reboot" \
    "Zfs" "loadEncryptionKey" "$AU_LOAD_PARAMS" "loaded"

AU_KEYSTATUS3=$(zfs get -H -o value keystatus "$AU_DS" 2>/dev/null || echo "unknown")
if [ "$AU_KEYSTATUS3" = "available" ]; then
    _pass "loadEncryptionKey — keystatus=available after manual unlock"
else
    _fail "loadEncryptionKey — keystatus should be available, got: $AU_KEYSTATUS3" ""
fi
# The dataset must also be mounted, not just unlocked (CASE 1 regression).
AU_MOUNTED3=$(zfs get -H -o value mounted "$AU_DS" 2>/dev/null || echo "no")
if [ "$AU_MOUNTED3" = "yes" ]; then
    _pass "loadEncryptionKey — $AU_DS is mounted after unlock (CASE 1 regression)"
else
    _fail "loadEncryptionKey — $AU_DS not mounted after unlock (CASE 1 regression)" \
          "keystatus=$AU_KEYSTATUS3 but mounted=$AU_MOUNTED3"
fi
# Child datasets sharing the encryptionroot must also remount.
# Regression: old code only called addOMVMntEntForDataset on the root dataset,
# and the mount loop swallowed errors, so children could stay unmounted while
# loadEncryptionKey still returned success.
AU_CHILD_MOUNTED3=$(zfs get -H -o value mounted "$AU_CHILD" 2>/dev/null || echo "no")
if [ "$AU_CHILD_MOUNTED3" = "yes" ]; then
    _pass "loadEncryptionKey — $AU_CHILD (child) is mounted after unlock"
else
    _fail "loadEncryptionKey — $AU_CHILD (child) not mounted after unlock" \
          "loadEncryptionKey must remount all datasets sharing the encryptionroot; got mounted=$AU_CHILD_MOUNTED3"
fi

# ---- #120: after a manual unlock, dependent units must (re)start -----------
# Issue scenario: unlock a prompt dataset via the plugin, then change an NFS
# export — nfs-server restart pulled in the masked load-key unit and failed.
AU_UNIT=$(loadkey_unit "$AU_DS")
AU_UNIT_STATE=$(systemctl is-active "$AU_UNIT" 2>/dev/null || true)
if [ "$AU_UNIT_STATE" = "active" ]; then
    _pass "loadEncryptionKey — $AU_UNIT active after unlock"
else
    _fail "loadEncryptionKey — $AU_UNIT not active after unlock" "is-active: $AU_UNIT_STATE"
fi
assert_noprompt_unit "loadEncryptionKey (after unlock)" "$AU_DS"
assert_dependent_unit_starts "loadEncryptionKey (after unlock)" "$AU_MP"
AU_CHILD_MP=$(zfs get -H -o value mountpoint "$AU_CHILD" 2>/dev/null || echo "")
assert_dependent_unit_starts "loadEncryptionKey (child of unlocked root)" "$AU_CHILD_MP"
# An explicit start of the load-key unit (what systemd does for every
# dependent start job) must also succeed, and must not unmount anything.
if systemctl start "$AU_UNIT" 2>/dev/null; then
    _pass "systemctl start $AU_UNIT succeeds while unlocked"
else
    _fail "systemctl start $AU_UNIT fails while unlocked" \
          "$(systemctl status "$AU_UNIT" 2>&1 | tail -3)"
fi
if [ "$(zfs get -H -o value mounted "$AU_DS" 2>/dev/null)" = "yes" ] && \
   [ "$(zfs get -H -o value mounted "$AU_CHILD" 2>/dev/null)" = "yes" ]; then
    _pass "loadEncryptionKey — $AU_DS and child still mounted after dependent starts"
else
    _fail "loadEncryptionKey — dataset unmounted after dependent unit starts" ""
fi

# ---- Cleanup ---------------------------------------------------------------
info "Cleaning up $AU_DS"
# Use -f (force) to unmount before destroying — the dataset may still be
# mounted if the test exercised the direct-mount fallback path.
zfs destroy -rf "$AU_DS" 2>/dev/null || true
omv-rpc -u admin "Zfs" "doDiscover" \
    '{"addMissing":false,"deleteStale":true}' >/dev/null 2>&1 || true
# Destroyed outside the plugin: the cache refresh in doDiscover must drop the
# orphaned no-prompt drop-in.
assert_no_noprompt_unit "zfs destroy + doDiscover" "$AU_DS"

unset AU_DS AU_PASS AU_ENC_PARAMS AU_MP AU_UNIT AU_UNIT_STATE AU_CHILD_MP AU_EXECSTART
unset AU_CHILD AU_CHILD_MOUNTED AU_CHILD_MOUNTED3
unset AU_STATUS AU_STATUS2 AU_AUTOUNLOCK AU_AUTOUNLOCK2
unset AU_KEYSTATUS AU_KEYSTATUS2 AU_KEYSTATUS3 AU_KEYLOC2
unset AU_MOUNTED3 AU_LOAD_PARAMS AU_KEYFILE

# ===========================================================================
section "Encryption — Tang auto-unlock (setAutoUnlock keyloctype=tang)"
# ===========================================================================
# The passphrase is encrypted with Clevis against a Tang server; only the JWE
# (/etc/zfs/remote-keys/<ds>.jwe) and its metadata (<ds>.json, method=tang)
# are stored.  At boot zfs-remote-unlock runs 'clevis decrypt' and loads the
# key.  Input validation is tested always; the rest needs clevis and jose and
# runs against tests/fake-tang.py on 127.0.0.1 (no real Tang server needed).

TG_DS="$POOL/tang_test"
TG_PASS="TangTestPass456!"
TG_SAFE="${TG_DS//\//_}"
TG_JSON="/etc/zfs/remote-keys/$TG_SAFE.json"
TG_JWE="/etc/zfs/remote-keys/$TG_SAFE.jwe"
TG_KEYFILE="/etc/zfs/keys/$TG_SAFE.key"
TG_RUN_DIR=""
if ! cmp -s "$TESTS_DIR/../usr/sbin/zfs-remote-unlock" /usr/sbin/zfs-remote-unlock; then
    info "WARNING: /usr/sbin/zfs-remote-unlock differs from the source tree — the Tang boot tests run the installed copy"
fi

# tg_unlock — run the installed /usr/sbin/zfs-remote-unlock (what the boot
# service runs) on this dataset's config only: META_DIR is pointed at a copy,
# so remote keys of other datasets on this host are never touched.
tg_unlock() {
    [ -n "$TG_RUN_DIR" ] || TG_RUN_DIR=$(mktemp -d /tmp/omvzfstest-rk.XXXXXX)
    rm -f "$TG_RUN_DIR"/*.json
    cp "$TG_JSON" "$TG_RUN_DIR/" || return 2
    python3 -c "
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader('zru', sys.argv[1])
spec = importlib.util.spec_from_loader('zru', loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
mod.META_DIR = sys.argv[2]
mod.main()
" /usr/sbin/zfs-remote-unlock "$TG_RUN_DIR"
}

# tang_params KEY URL THP [TIMEOUT] — setAutoUnlock params for Tang.
tang_params() {
    python3 -c "
import json, sys
print(json.dumps({'name': sys.argv[1], 'keyloctype': 'tang', 'key': sys.argv[2],
                  'tangurl': sys.argv[3], 'tangthp': sys.argv[4],
                  'network_timeout': int(sys.argv[5])}))
" "$TG_DS" "$1" "$2" "$3" "${4:-10}"
}
tg_keyloc()    { zfs get -H -o value keylocation "$TG_DS" 2>/dev/null; }
tg_keystatus() { zfs get -H -o value keystatus "$TG_DS" 2>/dev/null; }
tg_mounted()   { zfs get -H -o value mounted "$TG_DS" 2>/dev/null; }
tg_mode()      { stat -c %a "$1" 2>/dev/null; }

# assert_tang_nothing_saved DESC — a rejected request must leave no JWE or
# metadata and must not change keylocation.
assert_tang_nothing_saved() {
    local desc=$1 kl
    if [ -e "$TG_JWE" ] || [ -e "$TG_JSON" ]; then
        _fail "$desc — JWE/metadata written despite rejection" \
              "$(ls -l "$TG_JWE" "$TG_JSON" 2>&1 | tr '\n' ' ')"
    else
        _pass "$desc — no JWE or metadata written"
    fi
    kl=$(tg_keyloc)
    if [ "$kl" = "prompt" ]; then
        _pass "$desc — keylocation unchanged (prompt)"
    else
        _fail "$desc — keylocation changed to $kl" ""
    fi
}

# tg_meta FIELD — print a field of the Tang metadata file.
tg_meta() {
    python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ''))" \
        "$TG_JSON" "$1" 2>/dev/null
}

# tg_lock — unload the key, as after a reboot.
tg_lock() {
    omv-rpc -u admin "Zfs" "unloadEncryptionKey" "{\"name\":\"$TG_DS\"}" >/dev/null 2>&1 \
        || zfs unload-key -r "$TG_DS" >/dev/null 2>&1 || true
}

TG_ENC_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'path':           '$POOL',
    'name':           'tang_test',
    'encryptiontype': 'aes-256-gcm',
    'key':            '$TG_PASS',
    'autounlock':     False,
}))
")
if omv-rpc -u admin "Zfs" "enableEncryption" "$TG_ENC_PARAMS" >/dev/null 2>&1; then
    _pass "enableEncryption — $TG_DS created (keylocation=prompt)"
else
    _fail "enableEncryption — $TG_DS creation failed" ""
fi
TG_MP=$(zfs get -H -o value mountpoint "$TG_DS" 2>/dev/null || echo "")

# ---- Input validation (before Clevis is installed or Tang is contacted) ----
assert_rpc_fails "setAutoUnlock (tang) — empty passphrase rejected" \
    "Zfs" "setAutoUnlock" "$(tang_params "" "http://127.0.0.1:9" "")"
assert_tang_nothing_saved "empty passphrase"
assert_rpc_fails "setAutoUnlock (tang) — non-http URL rejected" \
    "Zfs" "setAutoUnlock" "$(tang_params "$TG_PASS" "ftp://127.0.0.1:9" "")"
assert_rpc_fails "setAutoUnlock (tang) — empty URL rejected" \
    "Zfs" "setAutoUnlock" "$(tang_params "$TG_PASS" "" "")"
assert_rpc_fails "setAutoUnlock (tang) — URL with whitespace rejected" \
    "Zfs" "setAutoUnlock" "$(tang_params "$TG_PASS" "http://a b" "")"
assert_tang_nothing_saved "bad URL"
assert_rpc_fails "setAutoUnlock (tang) — thumbprint with shell characters rejected" \
    "Zfs" "setAutoUnlock" "$(tang_params "$TG_PASS" "http://127.0.0.1:9" 'abc;touch /tmp/x')"
assert_tang_nothing_saved "bad thumbprint"
assert_rpc_fails "setAutoUnlock (tang) — invalid keyloctype rejected by the datamodel" \
    "Zfs" "setAutoUnlock" "{\"name\":\"$TG_DS\",\"keyloctype\":\"clevis\"}"
# Wrong passphrase: checked before Clevis is installed, so this does not
# need clevis either.
assert_rpc_fails "setAutoUnlock (tang) — wrong passphrase rejected" \
    "Zfs" "setAutoUnlock" "$(tang_params "WrongPass000!" "http://127.0.0.1:9" "")"
assert_tang_nothing_saved "wrong passphrase"

# ---- Clevis + fake Tang server ---------------------------------------------
TANG_PID=""
TANG_DIR=""
TANG_URL=""
TANG_THP=""
# tang_start — start tests/fake-tang.py; reuses TANG_DIR so its keys (and
# so existing JWEs) survive a restart.
tang_start() {
    local port=${TANG_PORT:-}
    if [ -z "$port" ]; then
        port=$(python3 -c "import socket; s=socket.socket(); s.bind(('127.0.0.1',0)); print(s.getsockname()[1])")
        TANG_PORT=$port
    fi
    coproc TANG_PROC { exec python3 "$TESTS_DIR/fake-tang.py" "$TANG_DIR" "$port"; }
    TANG_PID=$TANG_PROC_PID
    read -r -t 15 TANG_THP <&"${TANG_PROC[0]}" || TANG_THP=""
    TANG_URL="http://127.0.0.1:$port"
    [ -n "$TANG_THP" ]
}
tang_stop() {
    [ -n "${TANG_PID:-}" ] || return 0
    kill "$TANG_PID" 2>/dev/null || true
    wait "$TANG_PID" 2>/dev/null || true
    TANG_PID=""
}

if [ ! -x /usr/bin/clevis ] || ! command -v jose >/dev/null 2>&1; then
    info "Skipping Tang round-trip tests — clevis/jose not installed (apt install clevis)"
else
    TANG_DIR=$(mktemp -d /tmp/omvzfstest-tang.XXXXXX)
    if tang_start; then
        _pass "fake Tang server listening on $TANG_URL (thp $TANG_THP)"
    else
        _fail "fake Tang server did not start" ""
    fi

    # ---- Unreachable server / wrong thumbprint: rejected, nothing saved ----
    assert_rpc_fails "setAutoUnlock (tang) — unreachable Tang server rejected" \
        "Zfs" "setAutoUnlock" "$(tang_params "$TG_PASS" "http://127.0.0.1:9" "")"
    assert_tang_nothing_saved "unreachable Tang server"
    assert_rpc_fails "setAutoUnlock (tang) — thumbprint not matching the server rejected" \
        "Zfs" "setAutoUnlock" "$(tang_params "$TG_PASS" "$TANG_URL" "NotTheServerThumbprint123")"
    assert_tang_nothing_saved "wrong thumbprint"

    # ---- Switch local -> Tang ----------------------------------------------
    assert_rpc "setAutoUnlock — local on $TG_DS (before switching to Tang)" \
        "Zfs" "setAutoUnlock" \
        "$(python3 -c "import json; print(json.dumps({'name':'$TG_DS','keyloctype':'local','key':'$TG_PASS'}))")" \
        >/dev/null
    [ -f "$TG_KEYFILE" ] && _pass "setAutoUnlock (local) — keyfile present" \
                        || _fail "setAutoUnlock (local) — keyfile missing: $TG_KEYFILE" ""

    # network_timeout 5 must be clamped to 10.
    assert_rpc "setAutoUnlock — Tang with thumbprint on $TG_DS" \
        "Zfs" "setAutoUnlock" "$(tang_params "$TG_PASS" "$TANG_URL" "$TANG_THP" 5)" >/dev/null
    if [ -e "$TG_KEYFILE" ]; then
        _fail "setAutoUnlock (tang) — local keyfile left behind: $TG_KEYFILE" ""
    else
        _pass "setAutoUnlock (tang) — local keyfile removed"
    fi
    if [ -s "$TG_JWE" ] && [ "$(tg_mode "$TG_JWE")" = "600" ]; then
        _pass "setAutoUnlock (tang) — JWE stored with mode 600"
    else
        _fail "setAutoUnlock (tang) — JWE missing or wrong mode" "$(ls -l "$TG_JWE" 2>&1)"
    fi
    if grep -qF "$TG_PASS" "$TG_JWE" "$TG_JSON" 2>/dev/null; then
        _fail "setAutoUnlock (tang) — passphrase stored in plain text" ""
    else
        _pass "setAutoUnlock (tang) — passphrase not stored in plain text"
    fi
    if [ "$(tg_mode "$TG_JSON")" = "600" ] && [ "$(tg_meta method)" = "tang" ] \
       && [ "$(tg_meta dataset)" = "$TG_DS" ] && [ "$(tg_meta url)" = "$TANG_URL" ] \
       && [ "$(tg_meta jwe)" = "$TG_JWE" ] && [ "$(tg_meta network_timeout)" = "10" ]; then
        _pass "setAutoUnlock (tang) — metadata correct (method, url, jwe, timeout clamped to 10)"
    else
        _fail "setAutoUnlock (tang) — metadata wrong" "$(cat "$TG_JSON" 2>&1 | tr -d '\n')"
    fi
    if [ "$(tg_keyloc)" = "prompt" ]; then
        _pass "setAutoUnlock (tang) — keylocation=prompt"
    else
        _fail "setAutoUnlock (tang) — keylocation is $(tg_keyloc), expected prompt" ""
    fi
    # The stored JWE (with its trailing newline) must decrypt to the passphrase.
    if [ "$(clevis decrypt < "$TG_JWE" 2>/dev/null)" = "$TG_PASS" ]; then
        _pass "setAutoUnlock (tang) — stored JWE decrypts to the passphrase"
    else
        _fail "setAutoUnlock (tang) — stored JWE does not decrypt to the passphrase" ""
    fi
    TG_STATUS=$(omv-rpc -u admin "Zfs" "getEncryptionStatus" "{\"name\":\"$TG_DS\"}" 2>/dev/null || echo "{}")
    if echo "$TG_STATUS" | python3 -c "import sys,json; sys.exit(0 if json.load(sys.stdin).get('autounlock') is True else 1)" 2>/dev/null; then
        _pass "getEncryptionStatus — autounlock=true with Tang"
    else
        _fail "getEncryptionStatus — autounlock not true with Tang" "${TG_STATUS:0:200}"
    fi

    # ---- Boot wiring: same as remote HTTPS ---------------------------------
    assert_noprompt_unit "setAutoUnlock (tang)" "$TG_DS"
    if systemctl show -p After --value "$(loadkey_unit "$TG_DS")" 2>/dev/null \
            | grep -q "zfs-remote-unlock.service"; then
        _pass "setAutoUnlock (tang) — load-key unit ordered after zfs-remote-unlock.service"
    else
        _fail "setAutoUnlock (tang) — load-key unit not ordered after zfs-remote-unlock.service" ""
    fi
    if systemctl is-enabled zfs-remote-unlock.service >/dev/null 2>&1; then
        _pass "setAutoUnlock (tang) — zfs-remote-unlock.service enabled"
    else
        _fail "setAutoUnlock (tang) — zfs-remote-unlock.service not enabled" ""
    fi
    assert_dependent_unit_starts "setAutoUnlock (tang)" "$TG_MP"

    # ---- Simulated boot: zfs-remote-unlock decrypts with Tang and mounts ----
    tg_lock
    if [ "$(tg_keystatus)" = "unavailable" ]; then
        TG_OUT=$(tg_unlock 2>&1); TG_RC=$?
        # unloadEncryptionKey stopped the load-key unit.  The generated .mount
        # unit is BindsTo= it, so unless zfs-remote-unlock starts the unit,
        # systemd unmounts the dataset just after 'zfs mount'.  Give systemd
        # time to act before checking.
        sleep 2
        if [ $TG_RC -eq 0 ] && [ "$(tg_keystatus)" = "available" ] && [ "$(tg_mounted)" = "yes" ]; then
            _pass "zfs-remote-unlock — Tang key loaded and $TG_DS mounted"
        else
            _fail "zfs-remote-unlock — Tang unlock failed (rc=$TG_RC, keystatus=$(tg_keystatus), mounted=$(tg_mounted))" \
                  "$(echo "$TG_OUT" | grep -i 'error\|fail\|warn' | tail -3)"
        fi
        TG_UNIT_STATE=$(systemctl is-active "$(loadkey_unit "$TG_DS")" 2>/dev/null || true)
        if [ "$TG_UNIT_STATE" = "active" ]; then
            _pass "zfs-remote-unlock — $(loadkey_unit "$TG_DS") active (mount stays bound)"
        else
            _fail "zfs-remote-unlock — $(loadkey_unit "$TG_DS") not active after unlock" \
                  "is-active: $TG_UNIT_STATE"
        fi
        assert_dependent_unit_starts "zfs-remote-unlock (tang)" "$TG_MP"
        if echo "$TG_OUT" | grep -q "with Tang server $TANG_URL"; then
            _pass "zfs-remote-unlock — log names the Tang server"
        else
            _fail "zfs-remote-unlock — log does not name the Tang server" "$(echo "$TG_OUT" | tail -3)"
        fi
    else
        _fail "tg_lock — could not unload the key of $TG_DS" "keystatus=$(tg_keystatus)"
    fi

    # ---- Tang server down at boot: stays locked, error reported ------------
    tang_stop
    tg_lock
    TG_OUT=$(tg_unlock 2>&1); TG_RC=$?
    if [ $TG_RC -eq 1 ] && [ "$(tg_keystatus)" = "unavailable" ]; then
        _pass "zfs-remote-unlock — Tang server down: exit 1, $TG_DS stays locked"
    else
        _fail "zfs-remote-unlock — Tang server down: rc=$TG_RC keystatus=$(tg_keystatus)" \
              "$(echo "$TG_OUT" | tail -3)"
    fi
    if echo "$TG_OUT" | grep -q "Failed to decrypt Tang key for $TG_DS"; then
        _pass "zfs-remote-unlock — Tang failure logged for $TG_DS"
    else
        _fail "zfs-remote-unlock — Tang failure not logged" "$(echo "$TG_OUT" | tail -3)"
    fi
    # Server comes back (same keys): the same JWE unlocks again.
    if tang_start; then
        TG_OUT=$(tg_unlock 2>&1); TG_RC=$?
        if [ $TG_RC -eq 0 ] && [ "$(tg_keystatus)" = "available" ]; then
            _pass "zfs-remote-unlock — unlocks again once the Tang server is back"
        else
            _fail "zfs-remote-unlock — still locked after Tang server restart (rc=$TG_RC)" \
                  "$(echo "$TG_OUT" | tail -3)"
        fi
    else
        _fail "fake Tang server did not restart" ""
    fi
    [ "$(tg_keystatus)" = "available" ] || \
        omv-rpc -u admin "Zfs" "loadEncryptionKey" \
            "$(python3 -c "import json; print(json.dumps({'name':'$TG_DS','key':'$TG_PASS'}))")" >/dev/null 2>&1

    # ---- Switch Tang -> remote HTTPS: JWE removed --------------------------
    assert_rpc "setAutoUnlock — switch Tang to remote on $TG_DS" "Zfs" "setAutoUnlock" \
        "{\"name\":\"$TG_DS\",\"keyloctype\":\"remote\",\"remoteurl\":\"https://127.0.0.1:9/k\",\"insecure\":true,\"network_timeout\":10}" \
        >/dev/null
    if [ ! -e "$TG_JWE" ] && [ -f "$TG_JSON" ] && [ "$(tg_meta method)" = "" ]; then
        _pass "setAutoUnlock (tang -> remote) — JWE removed, HTTPS metadata written"
    else
        _fail "setAutoUnlock (tang -> remote) — JWE left behind or metadata wrong" \
              "$(ls "$TG_JWE" 2>&1); $(cat "$TG_JSON" 2>&1 | tr -d '\n')"
    fi

    # ---- Switch remote -> Tang without thumbprint (advertised keys trusted) -
    assert_rpc "setAutoUnlock — Tang without thumbprint on $TG_DS" \
        "Zfs" "setAutoUnlock" "$(tang_params "$TG_PASS" "$TANG_URL" "" 60)" >/dev/null
    if [ -s "$TG_JWE" ] && [ "$(tg_meta method)" = "tang" ] && [ "$(tg_meta network_timeout)" = "60" ]; then
        _pass "setAutoUnlock (remote -> tang) — JWE and Tang metadata written"
    else
        _fail "setAutoUnlock (remote -> tang) — JWE or metadata missing" "$(cat "$TG_JSON" 2>&1 | tr -d '\n')"
    fi

    # ---- Re-enable Tang while Tang is enabled: replaces the JWE -----------
    TG_OLD_JWE=$(cat "$TG_JWE" 2>/dev/null)
    assert_rpc "setAutoUnlock — Tang again on $TG_DS (re-encrypt)" \
        "Zfs" "setAutoUnlock" "$(tang_params "$TG_PASS" "$TANG_URL" "$TANG_THP")" >/dev/null
    if [ -s "$TG_JWE" ] && [ "$(cat "$TG_JWE")" != "$TG_OLD_JWE" ]; then
        _pass "setAutoUnlock (tang -> tang) — JWE replaced"
    else
        _fail "setAutoUnlock (tang -> tang) — JWE not replaced" ""
    fi
    # A failed re-enable must keep the working configuration.
    tang_stop
    assert_rpc_fails "setAutoUnlock (tang) — re-enable while Tang is down rejected" \
        "Zfs" "setAutoUnlock" "$(tang_params "$TG_PASS" "$TANG_URL" "$TANG_THP")"
    if [ -s "$TG_JWE" ] && [ "$(tg_meta method)" = "tang" ]; then
        _pass "setAutoUnlock (tang) — failed re-enable keeps the existing JWE and metadata"
    else
        _fail "setAutoUnlock (tang) — failed re-enable removed the working configuration" ""
    fi
    tang_start >/dev/null || _fail "fake Tang server did not restart" ""

    # ---- Switch Tang -> local: JWE and metadata removed ---------------------
    assert_rpc "setAutoUnlock — switch Tang to local on $TG_DS" "Zfs" "setAutoUnlock" \
        "$(python3 -c "import json; print(json.dumps({'name':'$TG_DS','keyloctype':'local','key':'$TG_PASS'}))")" \
        >/dev/null
    if [ ! -e "$TG_JWE" ] && [ ! -e "$TG_JSON" ] && [ -f "$TG_KEYFILE" ]; then
        _pass "setAutoUnlock (tang -> local) — JWE and metadata removed, keyfile written"
    else
        _fail "setAutoUnlock (tang -> local) — leftover files" \
              "$(ls -l "$TG_JWE" "$TG_JSON" "$TG_KEYFILE" 2>&1 | tr '\n' ' ')"
    fi

    # ---- removeAutoUnlock removes the Tang files ----------------------------
    assert_rpc "setAutoUnlock — Tang before removeAutoUnlock" \
        "Zfs" "setAutoUnlock" "$(tang_params "$TG_PASS" "$TANG_URL" "$TANG_THP")" >/dev/null
    assert_rpc "removeAutoUnlock — Tang on $TG_DS" "Zfs" "removeAutoUnlock" \
        "{\"name\":\"$TG_DS\"}" >/dev/null
    if [ ! -e "$TG_JWE" ] && [ ! -e "$TG_JSON" ] && [ ! -e "$TG_KEYFILE" ] \
       && [ "$(tg_keyloc)" = "prompt" ]; then
        _pass "removeAutoUnlock (tang) — JWE and metadata removed, keylocation=prompt"
    else
        _fail "removeAutoUnlock (tang) — leftover files or keylocation=$(tg_keyloc)" \
              "$(ls -l "$TG_JWE" "$TG_JSON" 2>&1 | tr '\n' ' ')"
    fi
    assert_noprompt_unit "removeAutoUnlock (tang)" "$TG_DS"

    # ---- deleteObject removes the Tang files --------------------------------
    assert_rpc "setAutoUnlock — Tang before deleteObject" \
        "Zfs" "setAutoUnlock" "$(tang_params "$TG_PASS" "$TANG_URL" "$TANG_THP")" >/dev/null
    TG_MP=$(zfs get -H -o value mountpoint "$TG_DS" 2>/dev/null || echo "")
    assert_rpc "deleteObject — $TG_DS with Tang auto-unlock" "Zfs" "deleteObject" \
        "{\"name\":\"$TG_DS\",\"mp\":\"$TG_MP\",\"type\":\"Filesystem\"}" >/dev/null
    if [ ! -e "$TG_JWE" ] && [ ! -e "$TG_JSON" ]; then
        _pass "deleteObject (tang) — JWE and metadata removed"
    else
        _fail "deleteObject (tang) — JWE or metadata left behind" \
              "$(ls -l "$TG_JWE" "$TG_JSON" 2>&1 | tr '\n' ' ')"
    fi
    TG_JSON_COUNT=$(ls /etc/zfs/remote-keys/*.json 2>/dev/null | wc -l)
    if [ "$TG_JSON_COUNT" -eq 0 ]; then
        if systemctl is-enabled zfs-remote-unlock.service >/dev/null 2>&1; then
            _fail "deleteObject (tang) — zfs-remote-unlock.service still enabled with no remote keys" ""
        else
            _pass "deleteObject (tang) — zfs-remote-unlock.service disabled (no remote keys left)"
        fi
    else
        info "$TG_JSON_COUNT other remote key(s) configured — not checking service state"
    fi

    tang_stop
    rm -rf "$TANG_DIR"
    TANG_DIR=""
fi

zfs destroy -rf "$TG_DS" 2>/dev/null || true
rm -f "$TG_JSON" "$TG_JWE" "$TG_KEYFILE"
[ -n "$TG_RUN_DIR" ] && rm -rf "$TG_RUN_DIR"
TG_RUN_DIR=""
unset TG_DS TG_PASS TG_SAFE TG_JSON TG_JWE TG_KEYFILE TG_ENC_PARAMS TG_MP
unset TG_STATUS TG_OUT TG_RC TG_OLD_JWE TG_JSON_COUNT TG_UNIT_STATE

# ===========================================================================
section "Encryption — loadEncryptionKey with sub-encryption-root in hierarchy (CASE 1)"
# ===========================================================================
# Regression test for the bug where zfs mount -R failed when the hierarchy
# contained a child dataset that is its own encryption root (unavailable key).
# The failure caused ALL datasets — including those that could be mounted — to
# remain unmounted, because zfsTryExec swallowed the error and the sibling loop
# skipped all children assuming -R had handled them.
#
# Layout:
#   $POOL/enc_hier          — encroot=self (PASS1)
#   $POOL/enc_hier/inherit  — inherits enc_hier key (should mount with enc_hier)
#   $POOL/enc_hier/sub_enc  — own encroot (PASS2, different key, stays locked)

EH_DS="$POOL/enc_hier"
EH_CHILD="$POOL/enc_hier/inherit"
EH_SUB="$POOL/enc_hier/sub_enc"
EH_PASS1="HierPass111!"
EH_PASS2="SubEncPass222!"

info "Creating $EH_DS (own encroot, pass1)"
if zfs create \
        -o encryption=aes-256-gcm \
        -o keyformat=passphrase \
        -o keylocation=prompt \
        -o canmount=noauto \
        "$EH_DS" <<< "$EH_PASS1" 2>/dev/null; then
    _pass "enc_hier — $EH_DS created"
    zfs mount "$EH_DS" 2>/dev/null || true
else
    _fail "enc_hier — $EH_DS creation failed (skipping section)" ""
    EH_DS=""
fi

if [ -n "$EH_DS" ]; then
    info "Creating $EH_CHILD (inherits enc_hier key)"
    if zfs create -o canmount=noauto "$EH_CHILD" 2>/dev/null; then
        _pass "enc_hier — $EH_CHILD created"
        zfs mount "$EH_CHILD" 2>/dev/null || true
    else
        _fail "enc_hier — $EH_CHILD creation failed" ""
    fi

    info "Creating $EH_SUB (own encroot, pass2 — different key)"
    if zfs create \
            -o encryption=aes-256-gcm \
            -o keyformat=passphrase \
            -o keylocation=prompt \
            -o canmount=noauto \
            "$EH_SUB" <<< "$EH_PASS2" 2>/dev/null; then
        _pass "enc_hier — $EH_SUB created (separate encroot)"
    else
        _fail "enc_hier — $EH_SUB creation failed" ""
    fi

    # Lock enc_hier (and its inherit child).  sub_enc has its own key — also
    # unload that so both enc roots start unavailable.
    zfs unmount "$EH_CHILD" 2>/dev/null || true
    zfs unmount "$EH_DS"    2>/dev/null || true
    zfs unmount "$EH_SUB"   2>/dev/null || true
    zfs unload-key "$EH_SUB" 2>/dev/null || true
    zfs unload-key "$EH_DS"  2>/dev/null || true

    EH_KS=$(zfs get -H -o value keystatus "$EH_DS" 2>/dev/null || echo "unknown")
    if [ "$EH_KS" = "unavailable" ]; then
        _pass "enc_hier — $EH_DS locked (pre-condition)"
    else
        _fail "enc_hier — expected $EH_DS locked, got keystatus=$EH_KS" ""
    fi

    # Call loadEncryptionKey for enc_hier only (not sub_enc).
    EH_LOAD_PARAMS=$(python3 -c "import json; print(json.dumps({'name': '$EH_DS', 'key': '$EH_PASS1'}))")
    assert_rpc "loadEncryptionKey — enc_hier (hierarchy with sub-encroot, CASE 1)" \
        "Zfs" "loadEncryptionKey" "$EH_LOAD_PARAMS" "loaded"

    # enc_hier and its inherit child must be mounted.
    EH_MOUNTED=$(zfs get -H -o value mounted "$EH_DS" 2>/dev/null || echo "no")
    if [ "$EH_MOUNTED" = "yes" ]; then
        _pass "loadEncryptionKey — enc_hier root mounted after unlock (CASE 1 regression)"
    else
        _fail "loadEncryptionKey — enc_hier root NOT mounted (CASE 1 regression)" \
              "zfs mount -R failed silently on sub-encroot; expected mounted=yes"
    fi

    EH_CHILD_MOUNTED=$(zfs get -H -o value mounted "$EH_CHILD" 2>/dev/null || echo "no")
    if [ "$EH_CHILD_MOUNTED" = "yes" ]; then
        _pass "loadEncryptionKey — enc_hier/inherit mounted after unlock (CASE 1 regression)"
    else
        _fail "loadEncryptionKey — enc_hier/inherit NOT mounted (CASE 1 regression)" \
              "child inheriting key should be mounted; got mounted=$EH_CHILD_MOUNTED"
    fi

    # sub_enc must remain unmounted — its key was not loaded.
    EH_SUB_MOUNTED=$(zfs get -H -o value mounted "$EH_SUB" 2>/dev/null || echo "no")
    if [ "$EH_SUB_MOUNTED" = "no" ]; then
        _pass "loadEncryptionKey — enc_hier/sub_enc correctly NOT mounted (own key not loaded)"
    else
        _fail "loadEncryptionKey — enc_hier/sub_enc should not be mounted (own key not loaded)" \
              "got mounted=$EH_SUB_MOUNTED"
    fi

    # Cleanup
    zfs unload-key -r "$EH_DS" 2>/dev/null || true
    zfs unload-key    "$EH_SUB" 2>/dev/null || true
    zfs destroy -rf "$EH_DS" 2>/dev/null || true
fi
unset EH_DS EH_CHILD EH_SUB EH_PASS1 EH_PASS2 EH_LOAD_PARAMS
unset EH_KS EH_MOUNTED EH_CHILD_MOUNTED EH_SUB_MOUNTED

# ===========================================================================
section "Encryption — loadEncryptionKey with non-mountable datasets"
# ===========================================================================
# Regression: before the fix, loadEncryptionKey scanned ALL filesystems sharing
# the encryptionroot and required every one to reach mounted=yes.  Datasets with
# canmount=off or mountpoint=none legitimately share an encryptionroot but
# cannot be mounted, so the RPC falsely threw "failed to mount" even though the
# key loaded and the mountable datasets came up fine.
#
# Layout:
#   $POOL/enc_nonmount         — encroot=self
#   $POOL/enc_nonmount/normal  — inherits key, standard mountpoint (must mount)
#   $POOL/enc_nonmount/canoff  — inherits key, canmount=off (must NOT cause failure)
#   $POOL/enc_nonmount/nomp    — inherits key, mountpoint=none (must NOT cause failure)

NM_DS="$POOL/enc_nonmount"
NM_PASS="NonMountPass111!"
NM_NORMAL="$NM_DS/normal"
NM_CANOFF="$NM_DS/canoff"
NM_NOMP="$NM_DS/nomp"

info "Creating root encrypted dataset $NM_DS"
if printf '%s' "$NM_PASS" | zfs create \
        -o encryption=aes-256-gcm \
        -o keyformat=passphrase \
        -o keylocation=prompt \
        "$NM_DS" 2>/dev/null; then
    _pass "enc_nonmount — root dataset created"
    zfs create              "$NM_NORMAL" 2>/dev/null \
        && _pass "enc_nonmount — normal child created" \
        || _fail "enc_nonmount — normal child creation failed" ""
    zfs create -o canmount=off   "$NM_CANOFF" 2>/dev/null \
        && _pass "enc_nonmount — canmount=off child created" \
        || _fail "enc_nonmount — canmount=off child creation failed" ""
    zfs create -o mountpoint=none "$NM_NOMP"  2>/dev/null \
        && _pass "enc_nonmount — mountpoint=none child created" \
        || _fail "enc_nonmount — mountpoint=none child creation failed" ""

    # Lock all datasets sharing this encryptionroot.
    zfs unmount -f "$NM_NORMAL" 2>/dev/null || true
    zfs unmount -f "$NM_DS"     2>/dev/null || true
    zfs unload-key -r "$NM_DS"  2>/dev/null || true

    NM_KS=$(zfs get -H -o value keystatus "$NM_DS" 2>/dev/null || echo "unknown")
    if [ "$NM_KS" = "unavailable" ]; then
        _pass "enc_nonmount — dataset locked (keystatus=unavailable)"
    else
        _fail "enc_nonmount — expected locked dataset, got keystatus=$NM_KS" ""
    fi

    # Unlock via RPC.  Must succeed despite canmount=off and mountpoint=none children.
    NM_LOAD_PARAMS=$(python3 -c "import json; print(json.dumps({'name': '$NM_DS', 'key': '$NM_PASS'}))")
    assert_rpc "loadEncryptionKey — non-mountable datasets must not cause false failure" \
        "Zfs" "loadEncryptionKey" "$NM_LOAD_PARAMS" "loaded"

    # Normal child must be mounted.
    NM_NORMAL_MOUNTED=$(zfs get -H -o value mounted "$NM_NORMAL" 2>/dev/null || echo "no")
    if [ "$NM_NORMAL_MOUNTED" = "yes" ]; then
        _pass "loadEncryptionKey — normal child mounted after unlock"
    else
        _fail "loadEncryptionKey — normal child not mounted after unlock" \
              "got mounted=$NM_NORMAL_MOUNTED"
    fi

    # canmount=off child must remain unmounted (by design, not a failure).
    NM_CANOFF_MOUNTED=$(zfs get -H -o value mounted "$NM_CANOFF" 2>/dev/null || echo "no")
    if [ "$NM_CANOFF_MOUNTED" = "no" ]; then
        _pass "loadEncryptionKey — canmount=off child correctly not mounted"
    else
        _fail "loadEncryptionKey — canmount=off child should not be mounted" \
              "got mounted=$NM_CANOFF_MOUNTED"
    fi

    # mountpoint=none child must remain unmounted (by design, not a failure).
    NM_NOMP_MOUNTED=$(zfs get -H -o value mounted "$NM_NOMP" 2>/dev/null || echo "no")
    if [ "$NM_NOMP_MOUNTED" = "no" ]; then
        _pass "loadEncryptionKey — mountpoint=none child correctly not mounted"
    else
        _fail "loadEncryptionKey — mountpoint=none child should not be mounted" \
              "got mounted=$NM_NOMP_MOUNTED"
    fi
else
    _fail "enc_nonmount — root dataset creation failed" ""
fi

zfs destroy -rf "$NM_DS" 2>/dev/null || true
omv-rpc -u admin "Zfs" "doDiscover" \
    '{"addMissing":false,"deleteStale":true}' >/dev/null 2>&1 || true
unset NM_DS NM_PASS NM_NORMAL NM_CANOFF NM_NOMP NM_LOAD_PARAMS
unset NM_KS NM_NORMAL_MOUNTED NM_CANOFF_MOUNTED NM_NOMP_MOUNTED

# ===========================================================================
section "Encryption — addOMVMntEntForDataset repairs stale dir"
# ===========================================================================
# Regression: before the fix, if an OMV mntent entry already existed for a
# dataset, addOMVMntEntForDataset returned immediately without checking whether
# the stored dir matched the current ZFS mountpoint.  After a CLI mountpoint
# change the entry would remain stale indefinitely.
#
# This test changes the mountpoint via CLI (bypassing OMV), then triggers
# addOMVMntEntForDataset via loadEncryptionKey and verifies the dir is repaired.

SD_DS="$POOL/stale_dir_test"
SD_PASS="StaleDirPass222!"
SD_NEW_MP="/${POOL}_sd_new"

SD_ENC_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'path':           '$POOL',
    'name':           'stale_dir_test',
    'encryptiontype': 'aes-256-gcm',
    'key':            '$SD_PASS',
    'autounlock':     False,
}))
")
if omv-rpc -u admin "Zfs" "enableEncryption" "$SD_ENC_PARAMS" >/dev/null 2>&1; then
    _pass "stale_dir — $SD_DS created via enableEncryption"
else
    _fail "stale_dir — $SD_DS creation failed" ""
fi

if zfs list -H -o name "$SD_DS" >/dev/null 2>&1; then
    SD_ORIG_MP=$(zfs get -H -o value mountpoint "$SD_DS" 2>/dev/null || echo "")

    # Verify the mntent entry was registered with the correct original mountpoint.
    SD_OMV_DIR=$(mntent_dir "$SD_DS")
    if [ "$SD_OMV_DIR" = "$SD_ORIG_MP" ]; then
        _pass "stale_dir — initial OMV dir matches ZFS mountpoint ($SD_ORIG_MP)"
    else
        _fail "stale_dir — initial OMV dir mismatch: OMV='$SD_OMV_DIR' ZFS='$SD_ORIG_MP'" ""
    fi

    # Change the mountpoint via CLI, bypassing OMV — this creates a stale entry.
    zfs unmount "$SD_DS"                        2>/dev/null || true
    zfs set "mountpoint=$SD_NEW_MP" "$SD_DS"    2>/dev/null || true
    zfs mount "$SD_DS"                          2>/dev/null || true

    # Lock the dataset so loadEncryptionKey has something to do.
    zfs unmount -f "$SD_DS"    2>/dev/null || true
    zfs unload-key  "$SD_DS"   2>/dev/null || true

    # Unlock via RPC — calls addOMVMntEntForDataset, which must repair the dir.
    SD_LOAD_PARAMS=$(python3 -c "import json; print(json.dumps({'name': '$SD_DS', 'key': '$SD_PASS'}))")
    assert_rpc "stale_dir — loadEncryptionKey triggers addOMVMntEntForDataset" \
        "Zfs" "loadEncryptionKey" "$SD_LOAD_PARAMS" "loaded"

    SD_OMV_DIR2=$(mntent_dir "$SD_DS")
    if [ "$SD_OMV_DIR2" = "$SD_NEW_MP" ]; then
        _pass "stale_dir — OMV dir updated to new mountpoint ($SD_NEW_MP)"
    else
        _fail "stale_dir — OMV dir not updated: expected '$SD_NEW_MP', got '$SD_OMV_DIR2'" ""
    fi
fi

zfs destroy -rf "$SD_DS" 2>/dev/null || true
rmdir "$SD_NEW_MP" 2>/dev/null || true
omv-rpc -u admin "Zfs" "doDiscover" \
    '{"addMissing":false,"deleteStale":true}' >/dev/null 2>&1 || true
unset SD_DS SD_PASS SD_NEW_MP SD_ENC_PARAMS SD_ORIG_MP
unset SD_OMV_DIR SD_OMV_DIR2 SD_LOAD_PARAMS

# ===========================================================================
section "Filesystem deletion — zfs-list.cache and systemd unit cleanup"
# ===========================================================================
# Verifies that deleteObject:
#   1. Removes the deleted dataset from /etc/zfs/zfs-list.cache/<pool>
#   2. Stops and clears the zfs-load-key@ service for the dataset
#
# Uses an encrypted auto-unlock dataset so the cache has a keylocation=file://
# entry and zfs-mount-generator generates the corresponding service unit.

ZLC_CACHE="/etc/zfs/zfs-list.cache/$POOL"
ZLC_DS="$POOL/zlc_test"
ZLC_PASS="ZlcTestPass321!"

info "Creating encrypted dataset $ZLC_DS with auto-unlock"
ZLC_ENC_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'path':           '$POOL',
    'name':           'zlc_test',
    'encryptiontype': 'aes-256-gcm',
    'key':            '$ZLC_PASS',
    'autounlock':     True,
}))
")
if omv-rpc -u admin "Zfs" "enableEncryption" "$ZLC_ENC_PARAMS" >/dev/null 2>&1; then
    _pass "zlc_test — encrypted dataset created with auto-unlock"
else
    _fail "zlc_test — encrypted dataset creation failed" ""
fi

if [ -f "$ZLC_CACHE" ] && grep -q "^${ZLC_DS}	" "$ZLC_CACHE"; then
    _pass "zfs-list.cache — $ZLC_DS present in cache after creation"
else
    _fail "zfs-list.cache — $ZLC_DS not found in cache after creation" \
        "$(head -5 "$ZLC_CACHE" 2>/dev/null)"
fi

# Reload so zfs-mount-generator picks up the new cache entry and generates
# the zfs-load-key@ unit, giving deleteObject something concrete to stop.
systemctl daemon-reload 2>/dev/null || true
# On slow physical servers systemd may still be activating the zfs-load-key@
# unit (which mounts the dataset) when deleteObject is called.  Wait a moment
# to ensure the mount is fully settled before attempting destruction.
sleep 3

ZLC_INSTANCE=$(systemd-escape -p "$ZLC_DS" 2>/dev/null || echo "")
ZLC_UNIT="zfs-load-key@${ZLC_INSTANCE}.service"

assert_rpc "deleteObject — zlc_test (encrypted with auto-unlock)" \
    "Zfs" "deleteObject" \
    "{\"name\":\"$ZLC_DS\",\"mp\":\"/$ZLC_DS\",\"type\":\"Filesystem\"}"

if [ ! -f "$ZLC_CACHE" ] || ! grep -q "^${ZLC_DS}	" "$ZLC_CACHE"; then
    _pass "zfs-list.cache — $ZLC_DS removed from cache after deleteObject"
else
    _fail "zfs-list.cache — $ZLC_DS still present in cache after deleteObject" ""
fi

if [ -n "$ZLC_INSTANCE" ]; then
    ZLC_SVC_STATE=$(systemctl is-active "$ZLC_UNIT" 2>/dev/null || echo "inactive")
    if [ "$ZLC_SVC_STATE" != "active" ]; then
        _pass "systemd — $ZLC_UNIT not active after deleteObject ($ZLC_SVC_STATE)"
    else
        _fail "systemd — $ZLC_UNIT still active after deleteObject" \
            "expected inactive/dead, got: $ZLC_SVC_STATE"
    fi
else
    info "skipping service state check — systemd-escape produced no output"
fi

zfs destroy -rf "$ZLC_DS" 2>/dev/null || true
unset ZLC_DS ZLC_PASS ZLC_ENC_PARAMS ZLC_CACHE ZLC_INSTANCE ZLC_UNIT ZLC_SVC_STATE

# ===========================================================================
section "zfs-list.cache — prompt encryption roots and doDiscover backfill"
# ===========================================================================
# Every pool now has a cache file, so generated .mount units BindsTo= the
# encryption root's zfs-load-key@ unit.  For keylocation=prompt the plugin
# must (a) keep the unlocked dataset mounted across daemon-reload, (b) give
# the load-key unit a no-prompt drop-in so boot does not block on a
# passphrase prompt, and (c) never mask it — a masked unit cannot be started,
# so every unit depending on the dataset fails to (re)start (#120).
# The hyphen in the name exercises systemd-escape (\x2d) in the unit name.

ZP_DS="$POOL/zlc-prompt"
ZP_PASS="ZlcPromptPass321!"
ZP_PARAMS=$(python3 -c "
import json
print(json.dumps({
    'path':           '$POOL',
    'name':           'zlc-prompt',
    'encryptiontype': 'aes-256-gcm',
    'key':            '$ZP_PASS',
    'autounlock':     False,
}))
")
if omv-rpc -u admin "Zfs" "enableEncryption" "$ZP_PARAMS" >/dev/null 2>&1; then
    _pass "zlc-prompt — encrypted dataset created (keylocation=prompt)"
else
    _fail "zlc-prompt — encrypted dataset creation failed" ""
fi
ZP_UNIT=$(loadkey_unit "$ZP_DS")
ZP_MP=$(zfs get -H -o value mountpoint "$ZP_DS" 2>/dev/null || echo "")
assert_noprompt_unit "enableEncryption (prompt)" "$ZP_DS"
systemctl daemon-reload 2>/dev/null || true
sleep 2
if [ "$(zfs get -H -o value mounted "$ZP_DS" 2>/dev/null)" = "yes" ]; then
    _pass "zlc-prompt — still mounted after daemon-reload (BindsTo satisfied)"
else
    _fail "zlc-prompt — unmounted by systemd after daemon-reload" \
        "load-key unit: $(systemctl is-active "$ZP_UNIT" 2>/dev/null)"
fi
assert_dependent_unit_starts "enableEncryption (prompt)" "$ZP_MP"

# A child inheriting the key has no load-key unit of its own; its mount
# unit binds to the root's.  Only encryption roots get a drop-in.
ZP_CHILD="$ZP_DS/child"
assert_rpc "addObject — child of prompt encryption root" "Zfs" "addObject" \
    "{\"type\":\"filesystem\",\"path\":\"$ZP_DS\",\"name\":\"child\",\"mountpoint\":\"\",\"compression\":\"\",\"recordsize\":\"\"}"
assert_no_noprompt_unit "child (not an encryption root)" "$ZP_CHILD"
assert_noprompt_unit "addObject child (root unchanged)" "$ZP_DS"
ZP_CHILD_MP=$(zfs get -H -o value mountpoint "$ZP_CHILD" 2>/dev/null || echo "")
assert_dependent_unit_starts "child of prompt root" "$ZP_CHILD_MP"

# ---- Upgrade path: a mask left by plugin < 8.1.4 is replaced ---------------
# Recreate the pre-8.1.4 state on the unlocked dataset.
info "Simulating a legacy (pre-8.1.4) mask on $ZP_UNIT"
rm -f "$(noprompt_dropin "$ZP_DS")"
systemctl mask --no-reload "$ZP_UNIT" >/dev/null 2>&1 || true
systemctl daemon-reload 2>/dev/null || true
# Sanity check that the dependent-unit test really detects #120.
if ZP_OUT=$(dependent_unit_starts "$ZP_MP"); then
    _fail "legacy mask — dependent unit started despite masked $ZP_UNIT" \
          "the #120 check cannot detect the bug on this system"
else
    _pass "legacy mask — dependent unit fails while $ZP_UNIT is masked (#120 reproduced)"
fi
assert_rpc "doDiscover — repairs legacy mask" "Zfs" "doDiscover" \
    '{"addMissing":false,"deleteStale":false}'
assert_noprompt_unit "doDiscover (legacy mask)" "$ZP_DS"
if [ "$(zfs get -H -o value mounted "$ZP_DS" 2>/dev/null)" = "yes" ]; then
    _pass "doDiscover (legacy mask) — $ZP_DS still mounted"
else
    _fail "doDiscover (legacy mask) — $ZP_DS unmounted" ""
fi
assert_dependent_unit_starts "doDiscover (legacy mask)" "$ZP_MP"

# Same upgrade case, but the first thing the user does is unlock the dataset
# after a reboot: loadEncryptionKey must remove the mask itself.
assert_rpc "unloadEncryptionKey — lock zlc-prompt" "Zfs" "unloadEncryptionKey" \
    "{\"name\":\"$ZP_DS\"}" "unloaded"
rm -f "$(noprompt_dropin "$ZP_DS")"
systemctl mask --no-reload "$ZP_UNIT" >/dev/null 2>&1 || true
systemctl daemon-reload 2>/dev/null || true
ZP_LOAD_PARAMS=$(python3 -c "
import json
print(json.dumps({'name': '$ZP_DS', 'key': '$ZP_PASS'}))
")
assert_rpc "loadEncryptionKey — unlock with legacy mask present" "Zfs" "loadEncryptionKey" \
    "$ZP_LOAD_PARAMS" "loaded"
assert_noprompt_unit "loadEncryptionKey (legacy mask)" "$ZP_DS"
if [ "$(systemctl is-active "$ZP_UNIT" 2>/dev/null)" = "active" ]; then
    _pass "loadEncryptionKey (legacy mask) — $ZP_UNIT active"
else
    _fail "loadEncryptionKey (legacy mask) — $ZP_UNIT not active" \
          "$(systemctl is-active "$ZP_UNIT" 2>/dev/null)"
fi
assert_dependent_unit_starts "loadEncryptionKey (legacy mask)" "$ZP_MP"
assert_dependent_unit_starts "loadEncryptionKey (legacy mask, child)" "$ZP_CHILD_MP"

# ---- Rename: drop-in follows the dataset -----------------------------------
ZP_OLD_DS="$ZP_DS"
assert_rpc "renameObject — zlc-prompt to zlc-prompt2" "Zfs" "renameObject" \
    "{\"oldpath\":\"$ZP_DS\",\"oldname\":\"zlc-prompt\",\"type\":\"Filesystem\",\"newname\":\"zlc-prompt2\"}"
ZP_DS="$POOL/zlc-prompt2"
ZP_UNIT=$(loadkey_unit "$ZP_DS")
ZP_MP=$(zfs get -H -o value mountpoint "$ZP_DS" 2>/dev/null || echo "")
assert_no_noprompt_unit "renameObject (old name)" "$ZP_OLD_DS"
assert_noprompt_unit "renameObject (new name)" "$ZP_DS"
if [ "$(zfs get -H -o value mounted "$ZP_DS" 2>/dev/null)" = "yes" ]; then
    assert_dependent_unit_starts "renameObject" "$ZP_MP"
else
    _fail "renameObject — $ZP_DS not mounted after rename" ""
fi

# ---- Remote HTTPS auto-unlock also uses keylocation=prompt -----------------
# It must get the same drop-in (not a mask): at boot the load-key unit runs
# after zfs-remote-unlock and just confirms the key is loaded.  The URL is
# unreachable; only the unit configuration is checked here.
ZP_REMOTE_PARAMS=$(python3 -c "
import json
print(json.dumps({'name': '$ZP_DS', 'keyloctype': 'remote',
                  'remoteurl': 'https://127.0.0.1:9/omvzfstest.key',
                  'insecure': True, 'network_timeout': 10}))
")
assert_rpc "setAutoUnlock — remote on $ZP_DS" "Zfs" "setAutoUnlock" "$ZP_REMOTE_PARAMS"
if [ "$(zfs get -H -o value keylocation "$ZP_DS" 2>/dev/null)" = "prompt" ]; then
    _pass "setAutoUnlock (remote) — keylocation=prompt"
else
    _fail "setAutoUnlock (remote) — keylocation is not prompt" ""
fi
assert_noprompt_unit "setAutoUnlock (remote)" "$ZP_DS"
if systemctl show -p After --value "$ZP_UNIT" 2>/dev/null | grep -q "zfs-remote-unlock.service"; then
    _pass "setAutoUnlock (remote) — $ZP_UNIT ordered after zfs-remote-unlock.service"
else
    _fail "setAutoUnlock (remote) — $ZP_UNIT not ordered after zfs-remote-unlock.service" ""
fi
assert_dependent_unit_starts "setAutoUnlock (remote)" "$ZP_MP"
assert_rpc "removeAutoUnlock — remote on $ZP_DS" "Zfs" "removeAutoUnlock" \
    "{\"name\":\"$ZP_DS\"}"
assert_noprompt_unit "removeAutoUnlock (remote)" "$ZP_DS"

# ---- deleteObject removes the drop-in --------------------------------------
ZP_CHILD="$ZP_DS/child"
ZP_CHILD_MP=$(zfs get -H -o value mountpoint "$ZP_CHILD" 2>/dev/null || echo "")
assert_rpc "deleteObject — zlc-prompt2/child" "Zfs" "deleteObject" \
    "{\"name\":\"$ZP_CHILD\",\"mp\":\"$ZP_CHILD_MP\",\"type\":\"Filesystem\"}"
assert_noprompt_unit "deleteObject child (root keeps drop-in)" "$ZP_DS"
assert_rpc "deleteObject — zlc-prompt2" "Zfs" "deleteObject" \
    "{\"name\":\"$ZP_DS\",\"mp\":\"$ZP_MP\",\"type\":\"Filesystem\"}"
zfs destroy -rf "$ZP_DS" 2>/dev/null || true
assert_no_noprompt_unit "deleteObject" "$ZP_DS"

# doDiscover backfills a missing cache file (existing installs, issue #119).
cp -p "/etc/zfs/zfs-list.cache/$POOL" "/tmp/zlc_backup_$$" 2>/dev/null || true
rm -f "/etc/zfs/zfs-list.cache/$POOL"
assert_rpc "doDiscover — backfill" "Zfs" "doDiscover" '{"addMissing":false,"deleteStale":false}'
if [ -s "/etc/zfs/zfs-list.cache/$POOL" ] && grep -q "^${POOL}	" "/etc/zfs/zfs-list.cache/$POOL"; then
    _pass "doDiscover — recreated zfs-list.cache/$POOL"
else
    _fail "doDiscover — zfs-list.cache/$POOL not recreated" ""
    cp -p "/tmp/zlc_backup_$$" "/etc/zfs/zfs-list.cache/$POOL" 2>/dev/null || true
fi
rm -f "/tmp/zlc_backup_$$"
unset ZP_DS ZP_PASS ZP_PARAMS ZP_UNIT ZP_MP ZP_CHILD ZP_CHILD_MP ZP_OUT
unset ZP_LOAD_PARAMS ZP_OLD_DS ZP_REMOTE_PARAMS

# ===========================================================================
section "zfs-list.cache — maintained without ZED (issue #119)"
# ===========================================================================
# A child dataset created after addPool was missing from the cache, so no
# .mount unit was generated for it.  Stop ZED so only the plugin can update
# the cache, then check create, rename and doDiscover repair.

ZN_CACHE="/etc/zfs/zfs-list.cache/$POOL"
ZN_ZED_WAS_ACTIVE=$(systemctl is-active zfs-zed 2>/dev/null || echo "inactive")
systemctl stop zfs-zed 2>/dev/null || true

assert_rpc "addObject — zlc_nozed (ZED stopped)" "Zfs" "addObject" \
    "{\"type\":\"filesystem\",\"path\":\"$POOL\",\"name\":\"zlc_nozed\",\"mountpoint\":\"\"}"
if grep -q "^${POOL}/zlc_nozed	" "$ZN_CACHE" 2>/dev/null; then
    _pass "zfs-list.cache — zlc_nozed added by addObject without ZED"
else
    _fail "zfs-list.cache — zlc_nozed missing after addObject without ZED" \
        "$(cut -f1 "$ZN_CACHE" 2>/dev/null)"
fi

assert_rpc "renameObject — zlc_nozed to zlc_nozed2 (ZED stopped)" "Zfs" "renameObject" \
    "{\"oldpath\":\"$POOL/zlc_nozed\",\"oldname\":\"zlc_nozed\",\"type\":\"Filesystem\",\"newname\":\"zlc_nozed2\"}"
if grep -q "^${POOL}/zlc_nozed2	" "$ZN_CACHE" 2>/dev/null \
        && ! grep -q "^${POOL}/zlc_nozed	" "$ZN_CACHE" 2>/dev/null; then
    _pass "zfs-list.cache — rename reflected without ZED"
else
    _fail "zfs-list.cache — rename not reflected without ZED" \
        "$(cut -f1 "$ZN_CACHE" 2>/dev/null)"
fi

# doDiscover must repair an existing cache file that lacks a dataset.
grep -v "^${POOL}/zlc_nozed2	" "$ZN_CACHE" > "/tmp/zn_cache_$$" && cat "/tmp/zn_cache_$$" > "$ZN_CACHE"
rm -f "/tmp/zn_cache_$$"
assert_rpc "doDiscover — refresh stale cache" "Zfs" "doDiscover" '{"addMissing":false,"deleteStale":false}'
if grep -q "^${POOL}/zlc_nozed2	" "$ZN_CACHE" 2>/dev/null; then
    _pass "doDiscover — restored zlc_nozed2 in existing zfs-list.cache"
else
    _fail "doDiscover — did not restore zlc_nozed2 in existing zfs-list.cache" ""
fi

assert_rpc "deleteObject — zlc_nozed2" "Zfs" "deleteObject" \
    "{\"name\":\"$POOL/zlc_nozed2\",\"mp\":\"/$POOL/zlc_nozed2\",\"type\":\"Filesystem\"}"
if [ "$ZN_ZED_WAS_ACTIVE" = "active" ]; then
    systemctl start zfs-zed 2>/dev/null || true
fi
unset ZN_CACHE ZN_ZED_WAS_ACTIVE

# ===========================================================================
section "Error injection — zinject checksum and I/O errors"
# ===========================================================================
# Uses 'zinject' to drive non-zero error counters into the pool and verifies
# that RPC calls which read pool/vdev state handle errors gracefully — no PHP
# exception, no crash, sensible output.
#
# Checksum-error injection is non-destructive: it increments ZFS error counters
# but does not fault the vdev, and is fully cleared by 'zinject -c all'.
# I/O-error injection can fault a vdev; this sub-test is restricted to mirror
# and raidz pools (which survive one faulted member) and is followed by
# 'zpool clear' to restore the pool to ONLINE.
#
# The 'zinject' binary is part of the ZFS debug toolset.  The entire section is
# silently skipped if it is not installed.

if ! command -v zinject >/dev/null 2>&1; then
    info "Skipping zinject tests (zinject not found — install the ZFS debug tools package)"
else
    ZI_DEV=""
    ZI_SKIP=false

    # Find the first physical device path present in the pool's vdev tree.
    ZI_DEV=$(zpool status -P "$POOL" 2>/dev/null \
        | awk '/^[[:space:]]+\//{print $1; exit}')
    if [ -z "$ZI_DEV" ]; then
        info "Skipping zinject tests — could not determine a device path from zpool status"
        ZI_SKIP=true
    fi

    if ! $ZI_SKIP; then
        # Write a small file to give the read path something to trigger errors on.
        zfs create "$POOL/zi_fs" 2>/dev/null || true
        dd if=/dev/urandom of="/$POOL/zi_fs/zi_data" bs=512K count=1 2>/dev/null || true
        sync

        # ---- Checksum error injection ----
        # Safe on any pool type: counters are incremented but the vdev stays UP.
        info "Injecting checksum errors on $ZI_DEV"
        zinject -d "$ZI_DEV" -e checksum "$POOL" 2>/dev/null || true
        # Read the file to trigger the checksum error counters.
        dd if="/$POOL/zi_fs/zi_data" of=/dev/null 2>/dev/null || true
        # Clear all injections immediately; counters persist in pool state.
        zinject -c all 2>/dev/null || true
        sleep 1

        ZI_CS_STATE=$(zpool list -H -o health "$POOL" 2>/dev/null || echo "")
        info "Pool health after checksum injection: $ZI_CS_STATE"

        # getPoolHealth must not crash when error counters are non-zero.
        ZI_HEALTH_OUT=$(omv-rpc -u admin "Zfs" "getPoolHealth" "{}" 2>&1)
        ZI_HEALTH_EC=$?
        if [ $ZI_HEALTH_EC -eq 0 ]; then
            _pass "zinject checksum — getPoolHealth succeeds with non-zero error counters"
        else
            _fail "zinject checksum — getPoolHealth crashed with error counters present" \
                  "${ZI_HEALTH_OUT:0:300}"
        fi
        if echo "$ZI_HEALTH_OUT" | grep -q "\"$POOL\""; then
            _pass "zinject checksum — $POOL present in getPoolHealth output"
        else
            _fail "zinject checksum — $POOL missing from getPoolHealth output" \
                  "${ZI_HEALTH_OUT:0:300}"
        fi

        # getObjectDetails must return usable data.
        assert_rpc "zinject checksum — getObjectDetails (Pool) still works" \
            "Zfs" "getObjectDetails" \
            "{\"name\":\"$POOL\",\"type\":\"Pool\"}" "Pool status"

        # listPools must return the pool.
        ZI_CS_LIST=$(omv-rpc -u admin "Zfs" "listPools" "$LIST_PARAMS" 2>&1)
        ZI_CS_LIST_EC=$?
        if [ $ZI_CS_LIST_EC -eq 0 ] && echo "$ZI_CS_LIST" | grep -q "\"$POOL\""; then
            _pass "zinject checksum — listPools returns pool with error counters"
        else
            _fail "zinject checksum — listPools failed or pool missing" \
                  "${ZI_CS_LIST:0:300}"
        fi

        # getProperties must work.
        assert_rpc "zinject checksum — getProperties (Pool) still works" \
            "Zfs" "getProperties" \
            "{\"name\":\"$POOL\",\"type\":\"Pool\",\"start\":0,\"limit\":null}" \
            "autoexpand"

        # listDatasets must work.
        assert_rpc "zinject checksum — listDatasets still works" \
            "Zfs" "listDatasets" \
            '{"start":0,"limit":null,"sortfield":null,"sortdir":null}' \
            "zi_fs"

        # ---- I/O error injection — mirror/raidz pools only ----
        # I/O errors can fault the injected vdev.  A mirror or raidz pool remains
        # accessible (other members carry the data); the vdev is cleared afterwards
        # with 'zpool clear'.
        case "$POOLTYPE" in
            mirror|raidz1|raidz2|raidz3)
                info "Injecting I/O errors on $ZI_DEV ($POOLTYPE pool survives one faulted member)"
                zinject -d "$ZI_DEV" -e io "$POOL" 2>/dev/null || true
                dd if="/$POOL/zi_fs/zi_data" of=/dev/null 2>/dev/null || true
                zinject -c all 2>/dev/null || true
                sleep 2

                ZI_IO_STATE=$(zpool list -H -o health "$POOL" 2>/dev/null || echo "")
                info "Pool health after I/O injection: $ZI_IO_STATE"

                # RPCs must work regardless of whether the vdev was faulted.
                ZI_IO_LIST=$(omv-rpc -u admin "Zfs" "listPools" "$LIST_PARAMS" 2>&1)
                ZI_IO_LIST_EC=$?
                if [ $ZI_IO_LIST_EC -eq 0 ] && echo "$ZI_IO_LIST" | grep -q "\"$POOL\""; then
                    _pass "zinject I/O — listPools returns pool (state=$ZI_IO_STATE)"
                else
                    _fail "zinject I/O — listPools failed after I/O injection" \
                          "${ZI_IO_LIST:0:300}"
                fi

                assert_rpc "zinject I/O — getObjectDetails (Pool) still works" \
                    "Zfs" "getObjectDetails" \
                    "{\"name\":\"$POOL\",\"type\":\"Pool\"}" "Pool status"

                ZI_IO_HEALTH=$(omv-rpc -u admin "Zfs" "getPoolHealth" "{}" 2>&1)
                ZI_IO_HEALTH_EC=$?
                if [ $ZI_IO_HEALTH_EC -eq 0 ]; then
                    _pass "zinject I/O — getPoolHealth does not crash (state=$ZI_IO_STATE)"
                else
                    _fail "zinject I/O — getPoolHealth crashed" "${ZI_IO_HEALTH:0:300}"
                fi

                # Restore: clear the faulted vdev so the rest of the tests have a
                # healthy pool (resilver will run in the background — that is fine).
                if [ "$ZI_IO_STATE" != "ONLINE" ]; then
                    info "Clearing faulted vdev state with 'zpool clear $POOL'"
                    zpool clear "$POOL" 2>/dev/null || true
                    sleep 2
                    ZI_IO_AFTER=$(zpool list -H -o health "$POOL" 2>/dev/null || echo "")
                    if [ "$ZI_IO_AFTER" = "ONLINE" ]; then
                        _pass "zinject I/O — pool returned to ONLINE after zpool clear"
                    else
                        _pass "zinject I/O — pool state after clear: '$ZI_IO_AFTER' (resilver in progress)"
                    fi
                    unset ZI_IO_AFTER
                fi
                unset ZI_IO_STATE ZI_IO_LIST ZI_IO_LIST_EC ZI_IO_HEALTH ZI_IO_HEALTH_EC
                ;;
            *)
                info "Skipping I/O injection test (pool type $POOLTYPE — a single-disk pool would go FAULTED and be unrecoverable)"
                ;;
        esac

        # Clean up test dataset.
        ZI_MP=$(zfs get -H -o value mountpoint "$POOL/zi_fs" 2>/dev/null || echo "")
        omv-rpc -u admin "Zfs" "deleteObject" \
            "{\"name\":\"$POOL/zi_fs\",\"mp\":\"$ZI_MP\",\"type\":\"Filesystem\"}" \
            >/dev/null 2>&1 \
            || zfs destroy -r "$POOL/zi_fs" 2>/dev/null || true
    fi

    unset ZI_DEV ZI_SKIP ZI_CS_STATE ZI_HEALTH_OUT ZI_HEALTH_EC ZI_CS_LIST ZI_CS_LIST_EC ZI_MP
fi

# ===========================================================================
section "Export and import"
# ===========================================================================

# Destroy child filesystems so the pool can be cleanly exported.
info "Removing child datasets before export test"
assert_rpc "deleteObject — fs1/child" "Zfs" "deleteObject" \
    "{\"name\":\"$POOL/fs1/child\",\"mp\":\"/$POOL/fs1/child\",\"type\":\"Filesystem\"}"

if ! grep -q "^${POOL}/fs1/child	" "/etc/zfs/zfs-list.cache/$POOL" 2>/dev/null; then
    _pass "zfs-list.cache — fs1/child removed from cache after deleteObject"
else
    _fail "zfs-list.cache — fs1/child still present in cache after deleteObject" ""
fi

# The scheduled snapshot job test may have created snapshots on fs1; remove them.
info "Removing any auto-created snapshots on fs1"
zfs list -H -t snapshot -o name -r "$POOL/fs1" 2>/dev/null | while IFS= read -r snap; do
    zfs destroy "$snap" 2>/dev/null || true
done

assert_rpc "deleteObject — fs1" "Zfs" "deleteObject" \
    "{\"name\":\"$POOL/fs1\",\"mp\":\"/$POOL/fs1\",\"type\":\"Filesystem\"}"

if ! grep -q "^${POOL}/fs1	" "/etc/zfs/zfs-list.cache/$POOL" 2>/dev/null; then
    _pass "zfs-list.cache — fs1 removed from cache after deleteObject"
else
    _fail "zfs-list.cache — fs1 still present in cache after deleteObject" ""
fi

assert_rpc "deleteObject — fs2" "Zfs" "deleteObject" \
    "{\"name\":\"$POOL/fs2\",\"mp\":\"/${POOL}_fs2\",\"type\":\"Filesystem\"}"

if ! grep -q "^${POOL}/fs2	" "/etc/zfs/zfs-list.cache/$POOL" 2>/dev/null; then
    _pass "zfs-list.cache — fs2 removed from cache after deleteObject"
else
    _fail "zfs-list.cache — fs2 still present in cache after deleteObject" ""
fi

assert_rpc "exportPool" "Zfs" "exportPool" "{\"name\":\"$POOL\"}"

LIST_OUT=$(omv-rpc -u admin "Zfs" "listPools" "$LIST_PARAMS" 2>/dev/null || echo "")
if ! echo "$LIST_OUT" | grep -q "\"$POOL\""; then
    _pass "Pool absent from listPools after export"
else
    _fail "Pool still visible after export" ""
fi

if [ ! -e "/etc/zfs/zfs-list.cache/$POOL" ]; then
    _pass "exportPool — zfs-list.cache/$POOL removed"
else
    _fail "exportPool — zfs-list.cache/$POOL still present" ""
fi

assert_rpc "importPool — by name" "Zfs" "importPool" \
    "{\"poolname\":\"$POOL\",\"all\":false,\"force\":false}"

LIST_OUT=$(omv-rpc -u admin "Zfs" "listPools" "$LIST_PARAMS" 2>/dev/null || echo "")
if echo "$LIST_OUT" | grep -q "\"$POOL\""; then
    _pass "Pool visible in listPools after import"
else
    _fail "Pool not visible after import" ""
fi

if [ -s "/etc/zfs/zfs-list.cache/$POOL" ] && grep -q "^${POOL}	" "/etc/zfs/zfs-list.cache/$POOL"; then
    _pass "importPool — zfs-list.cache/$POOL recreated"
else
    _fail "importPool — zfs-list.cache/$POOL missing after import" ""
fi

# ===========================================================================
section "ARC settings"
# ===========================================================================

# getSettings — should return arcmax and arcmin keys.
assert_rpc "getSettings — returns settings object" "Zfs" "getSettings" '{}' '"arcmax"'
ARC_GET=$(rpc "Zfs" "getSettings" '{}')

for key in arcmax arcmin extraoptions; do
    if echo "$ARC_GET" | python3 -c \
        "import sys,json; d=json.load(sys.stdin); assert '$key' in d" 2>/dev/null; then
        _pass "getSettings — response contains '$key'"
    else
        _fail "getSettings — response missing '$key'" "${ARC_GET:0:200}"
    fi
done

# setSettings — set a valid limit (8 GiB max, 1 GiB min).
assert_rpc "setSettings — set arcmax=8192 arcmin=1024" \
    "Zfs" "setSettings" '{"arcmax":8192,"arcmin":1024}' '"arcmax"'

# getSettings — verify saved values round-trip correctly.
ARC_AFTER=$(rpc "Zfs" "getSettings" '{}')
if echo "$ARC_AFTER" | python3 -c \
    "import sys,json; d=json.load(sys.stdin); assert d['arcmax']==8192 and d['arcmin']==1024" \
    2>/dev/null; then
    _pass "getSettings — arcmax=8192 arcmin=1024 persisted"
else
    _fail "getSettings — values did not persist" "${ARC_AFTER:0:200}"
fi

# setSettings — negative values should be rejected by the RPC schema.
assert_rpc_fails "setSettings — negative arcmax rejected" \
    "Zfs" "setSettings" '{"arcmax":-1,"arcmin":0}'

# setSettings — set extra module options and verify round-trip.
assert_rpc "setSettings — set extraoptions" \
    "Zfs" "setSettings" \
    '{"arcmax":0,"arcmin":0,"extraoptions":"options zfs l2arc_mfuonly=1"}' \
    '"extraoptions"'

EXTRA_AFTER=$(rpc "Zfs" "getSettings" '{}')
if echo "$EXTRA_AFTER" | python3 -c \
    "import sys,json; d=json.load(sys.stdin); assert d['extraoptions']=='options zfs l2arc_mfuonly=1'" \
    2>/dev/null; then
    _pass "getSettings — extraoptions persisted"
else
    _fail "getSettings — extraoptions did not persist" "${EXTRA_AFTER:0:200}"
fi

# setSettings — reset to 0 (unlimited) and clear extraoptions.
assert_rpc "setSettings — reset to unlimited (0)" \
    "Zfs" "setSettings" '{"arcmax":0,"arcmin":0,"extraoptions":""}' '"arcmax"'

ARC_RESET=$(rpc "Zfs" "getSettings" '{}')
if echo "$ARC_RESET" | python3 -c \
    "import sys,json; d=json.load(sys.stdin); assert d['arcmax']==0 and d['arcmin']==0 and d['extraoptions']==''" \
    2>/dev/null; then
    _pass "getSettings — arcmax=0 arcmin=0 extraoptions='' persisted after reset"
else
    _fail "getSettings — reset to 0 did not persist" "${ARC_RESET:0:200}"
fi

# ===========================================================================
section "Pool — delete"
# ===========================================================================

# Safety net: force-destroy any child datasets that may have survived earlier
# cleanup steps (e.g. a locked encrypted dataset that resisted zfs destroy -r).
info "Force-destroying any remaining child datasets before pool delete"
zfs list -H -o name -r "$POOL" 2>/dev/null | grep -v "^${POOL}$" | sort -r | while IFS= read -r ds; do
    zfs destroy -rf "$ds" 2>/dev/null || true
done

# Plant an orphaned no-prompt drop-in, as left when an encrypted dataset is
# destroyed with plain `zfs destroy`; deleting the pool must remove it.
PD_GHOST="$POOL/ghost-enc"
mkdir -p "$(dirname "$(noprompt_dropin "$PD_GHOST")")"
printf '%s\n' "# dataset=$PD_GHOST" "[Service]" > "$(noprompt_dropin "$PD_GHOST")"

assert_rpc_bg "deleteObjectBg — Pool" "Zfs" "deleteObjectBg" \
    "{\"name\":\"$POOL\",\"mp\":\"/$POOL\",\"type\":\"Pool\"}"

if ! zpool list "$POOL" &>/dev/null; then
    _pass "Pool $POOL destroyed"
else
    _fail "Pool $POOL still exists after deleteObjectBg" ""
fi

if [ ! -f "/etc/zfs/zfs-list.cache/$POOL" ]; then
    _pass "zfs-list.cache — cache file removed after pool deletion"
else
    _fail "zfs-list.cache — cache file still present after pool deletion" ""
fi

# No-prompt drop-ins of the pool's encryption roots must go with the pool.
# The pool must be empty to delete it, so a drop-in of a dataset destroyed
# outside the plugin was planted before the delete (see above).
PD_LEFT=$(grep -lE "^# dataset=${POOL}(/|$)" \
    /etc/systemd/system/zfs-load-key@*.service.d/"$NOPROMPT_DROPIN_NAME" 2>/dev/null || true)
if [ -z "$PD_LEFT" ]; then
    _pass "deleteObject (Pool) — no no-prompt drop-ins left for $POOL"
else
    _fail "deleteObject (Pool) — no-prompt drop-ins left for $POOL" "$PD_LEFT"
fi
unset PD_LEFT PD_GHOST

# ===========================================================================
section "Orphan cleanup"
# ===========================================================================

# Remove stale zfs-list.cache files left by previous test runs whose pools
# have since been destroyed.
find /etc/zfs/zfs-list.cache/ -type f -name "omvzfs*" -ls -delete 2>/dev/null || true

# Remove stale keyfiles left by previous test runs.
find /etc/zfs/keys/ -name "omvzfstest_*.key" -ls -delete 2>/dev/null || true

# Remove zfs-load-key@ masks (older plugin versions) and no-prompt drop-ins
# left by previous test runs whose pools no longer exist.
_ORPHAN_POOLS=$(
    { ls /etc/systemd/system/ | sed -n 's/^zfs-load-key@\(omvzfstest[0-9]*\)[-.].*/\1/p'
      grep -h '^# dataset=omvzfstest' /etc/systemd/system/zfs-load-key@*.service.d/"$NOPROMPT_DROPIN_NAME" 2>/dev/null \
        | sed 's|^# dataset=\([^/]*\).*|\1|'; } | sort -u)
for _p in $_ORPHAN_POOLS; do
    zpool list "$_p" >/dev/null 2>&1 && continue
    info "Removing zfs-load-key@ masks/drop-ins of old test pool $_p"
    remove_loadkey_artifacts "$_p"
done
unset _ORPHAN_POOLS _p

# ===========================================================================
section "Summary"
# ===========================================================================

echo
echo -e "${BOLD}Results: ${GREEN}${PASS} passed${NC}  ${RED}${FAIL} failed${NC}"
if [ "${#FAILED_TESTS[@]}" -gt 0 ]; then
    echo -e "\n${RED}Failed tests:${NC}"
    for t in "${FAILED_TESTS[@]}"; do
        echo -e "  • $t"
    done
fi
echo

systemctl restart monit
# Wait for monit's control socket; otherwise salt's monit calls race the restart.
for _i in $(seq 1 20); do
    monit status >/dev/null 2>&1 && break
    sleep 0.5
done
omv-salt deploy run --quiet collectd fstab monit quota sftp zfscron zfs
echo "[]" > /var/lib/openmediavault/dirtymodules.json

[ "$FAIL" -eq 0 ] && exit 0 || exit 1
