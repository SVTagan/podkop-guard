#!/bin/sh

set -u

INIT="/etc/init.d/podkop-guard"
WORKER="/usr/bin/podkop-guard"
STATE_DIR="/etc/podkop-guard"
RC_DIR="/etc/rc.d"
LIFECYCLE_LOCK="/tmp/podkop-guard.lifecycle.lock"
UPDATE_LOCK="/tmp/podkop-guard-refresh.lock"
LEGACY_UPDATE_LOCK="/tmp/podkop-guard-update.lock"
LKG_SUBNETS="$STATE_DIR/lkg-subnets.lst"
KEEP_LKG="${KEEP_LKG:-0}"

info() {
    printf '[INFO] %s\n' "$*"
}

warn() {
    printf '[WARN] %s\n' "$*" >&2
}

fail() {
    printf '[ERROR] %s\n' "$*" >&2
    exit 1
}

[ "$(id -u)" = "0" ] || {
    printf '[ERROR] Run this uninstaller as root.\n' >&2
    exit 1
}

case "$KEEP_LKG" in 0|1) ;; *) fail "KEEP_LKG must be 0 or 1." ;; esac

# Serialize only cooperating Guard maintenance scripts. Never reclaim a
# lock automatically: an interrupted operation may have left partial state.
release_lifecycle_lock() {
    rmdir "$LIFECYCLE_LOCK" || warn "Could not release Guard maintenance lock: $LIFECYCLE_LOCK"
}
(umask 077; mkdir "$LIFECYCLE_LOCK") 2>/dev/null ||
    fail "Guard maintenance lock unavailable: $LIFECYCLE_LOCK. Check for active or interrupted maintenance; files retained."
trap 'release_lifecycle_lock' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Hold the same stable-inode lease used by refresh and derive. Refuse busy
# writers before package, service or persistent changes. Never unlink the
# lease or explicitly unlock it: children may still inherit the descriptor.
command -v flock >/dev/null 2>&1 || fail "flock is required; files retained."
mkdir -m 700 "$UPDATE_LOCK" 2>/dev/null || :
[ -d "$UPDATE_LOCK" ] && [ ! -L "$UPDATE_LOCK" ] ||
    fail "Invalid LKG lease directory; files retained."
listing=$(LC_ALL=C ls -ldn "$UPDATE_LOCK" 2>/dev/null) ||
    fail "Cannot inspect LKG lease directory; files retained."
uid=$(id -u) || fail "Cannot inspect lease owner; files retained."
# Parse in a subshell without changing the installer's positional arguments.
( set -- $listing; [ "$#" -ge 4 ] && [ "$1" = drwx------ ] && [ "$3" = "$uid" ] ) ||
    fail "Invalid LKG lease directory ownership or mode; files retained."
lease="$UPDATE_LOCK/lease"
[ ! -L "$lease" ] && { [ ! -e "$lease" ] || [ -f "$lease" ]; } ||
    fail "Invalid LKG lease file; files retained."
exec 6>>"$lease"
flock -n 6 2>/dev/null || fail "LKG refresh lease unavailable (busy or error); files retained."
[ ! -e "$LEGACY_UPDATE_LOCK" ] && [ ! -L "$LEGACY_UPDATE_LOCK" ] ||
    fail "Legacy refresh lock exists; files retained."

for cmd in uci ubus jq; do
    command -v "$cmd" >/dev/null 2>&1 || fail "$cmd is required for safe removal."
done

# An absent option is normal; an unreadable section is not proof of
# absence. Never print the user's Podkop configuration.
read_reference() {
    local section values
    section=$(uci -q show podkop.main 2>/dev/null) || return 2
    printf '%s\n' "$section" | grep -q '^podkop\.main=' || return 2
    if ! printf '%s\n' "$section" | grep -q '^podkop\.main\.local_subnet_lists='; then
        return 1
    fi
    values=$(uci -q get podkop.main.local_subnet_lists 2>/dev/null) || return 2
    printf '%s\n' "$values" | tr ' ' '\n' | grep -Fxq "$LKG_SUBNETS"
}
check_reference() {
    pending=$(uci changes podkop 2>/dev/null) ||
        fail "Cannot inspect pending Podkop changes; files retained."
    [ -z "$pending" ] || fail "Pending Podkop changes exist; resolve them first. Files retained."
    reference=0
    read_reference || reference=$?
    [ "$reference" -le 1 ] || fail "Cannot inspect LKG reference; files retained."
}
check_reference

# procd may unregister a service before its process exits. Retain the
# native PIDs and require both registration and these PIDs to disappear.
raw=$(ubus -t 5 call service list '{"name":"podkop-guard"}') ||
    fail "Cannot inspect Guard service; files retained."
pids=$(printf '%s\n' "$raw" | jq -ers '
    if length != 1 then error("invalid reply") else .[0] end |
    if type != "object" then error("invalid reply")
    elif length == 0 then ""
    elif keys == ["podkop-guard"] and (.["podkop-guard"]|type=="object") then
        .["podkop-guard"] |
        if has("instances")|not then ""
        elif (.instances|type)!="object" then error("invalid instances")
        else [.instances[] |
            if type!="object" or (.running|type)!="boolean" then error("invalid instance")
            elif .running then
                .pid | if type=="number" and .>1 and .<=2147483647 and floor==. then tostring
                else error("invalid pid") end
            elif has("pid") then error("unexpected stopped pid")
            else empty end] | join(" ")
        end
    else error("unexpected service") end
') || fail "Invalid Guard service reply; files retained."

if [ -x "$INIT" ]; then
    info "Stopping and disabling podkop-guard..."
    "$INIT" stop >/dev/null 2>&1 || fail "Guard stop failed; files retained."
else
    [ ! -e "$INIT" ] && [ ! -L "$INIT" ] ||
        fail "Guard init is not executable; files retained."
fi
elapsed=0
while :; do
    raw=$(ubus -t 5 call service list '{"name":"podkop-guard"}') ||
        fail "Cannot verify Guard stop; files retained."
    absent=$(printf '%s\n' "$raw" | jq -ers '
        if length==1 and (.[0]|type=="object") then
            if (.[0]|length)==0 then "yes"
            elif (.[0]|keys)==["podkop-guard"] then "no"
            else error("unexpected service") end
        else error("invalid reply") end
    ') || fail "Invalid Guard stop reply; files retained."
    alive=0
    for pid in $pids; do
        [ ! -d "/proc/$pid" ] || alive=1
    done
    [ "$absent" = yes ] && [ "$alive" -eq 0 ] && break
    [ -x "$INIT" ] && [ "$elapsed" -lt 75 ] ||
        fail "Guard is still registered or running; files retained."
    sleep 1
    elapsed=$((elapsed + 1))
done
if [ -x "$INIT" ]; then
    "$INIT" disable >/dev/null 2>&1 || fail "Guard disable failed; files retained."
    if "$INIT" enabled >/dev/null 2>&1; then
        fail "Guard is still enabled; files retained."
    fi
fi
for link in "$RC_DIR"/[SK][0-9][0-9]podkop-guard; do
    [ ! -e "$link" ] && [ ! -L "$link" ] ||
        fail "Guard boot link remains; files retained."
done

check_reference
if [ "$reference" -eq 0 ]; then
    info "Removing podkop-guard Local Subnet List entry from Podkop..."
    uci -q del_list "podkop.main.local_subnet_lists=$LKG_SUBNETS" >/dev/null 2>&1 ||
        fail "Could not remove LKG reference; files retained."
    uci commit podkop >/dev/null 2>&1 ||
        fail "Could not commit Podkop configuration; files retained."
    check_reference
    [ "$reference" -eq 1 ] || fail "Cannot verify removal of LKG reference; files retained."
    warn "Podkop was not reloaded automatically. Reload it manually when convenient."
fi

# Optional LuCI cleanup must not commit unrelated pending edits.
luci_pending=$(uci changes luci 2>/dev/null) || luci_pending=unknown
if [ -z "$luci_pending" ]; then
    luci_changed=0
    for section in \
        podkop_guard_status \
        podkop_guard_verify \
        podkop_guard_test \
        podkop_guard_refresh; do
        if uci -q get "luci.${section}" >/dev/null 2>&1; then
            uci -q delete "luci.${section}" >/dev/null 2>&1 || \
                warn "Could not remove LuCI section luci.${section}."
            luci_changed=1
        fi
    done

    if [ "$luci_changed" -eq 1 ]; then
        if uci commit luci >/dev/null 2>&1; then
            info "Removed podkop-guard LuCI Custom Commands."
        else
            warn "Could not commit LuCI configuration."
        fi
    fi
else
    warn "LuCI configuration unavailable or has pending changes; optional cleanup skipped."
fi

rm -f "$INIT" "$WORKER" || fail "Could not remove Guard files; LKG retained."

if [ "$KEEP_LKG" = "1" ]; then
    info "Keeping persistent LKG data in ${STATE_DIR}."
else
    rm -rf "$STATE_DIR" || fail "Could not remove all persistent LKG data."
    info "Removed persistent LKG data from ${STATE_DIR}."
fi

# luci-app-commands is intentionally not removed: it may be used by unrelated
# custom commands on the router.
info "podkop-guard uninstalled."
