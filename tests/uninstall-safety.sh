#!/bin/sh
# Sandboxed filesystem paths; real jq and exact uninstaller logic.
set -eu
source="${1:-./uninstall.sh}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM
root="$tmp/root"
mock="$tmp/mock"
mkdir -p "$mock"
sed -e "s|^INIT=.*|INIT=\"$root/init\"|" \
    -e "s|^WORKER=.*|WORKER=\"$root/worker\"|" \
    -e "s|^STATE_DIR=.*|STATE_DIR=\"$root/state\"|" \
    -e "s|^RC_DIR=.*|RC_DIR=\"$root/rc\"|" \
    -e "s|^LIFECYCLE_LOCK=.*|LIFECYCLE_LOCK=\"$root/tmp/podkop-guard.lifecycle.lock\"|" \
    -e "s|^UPDATE_LOCK=.*|UPDATE_LOCK=\"$root/tmp/podkop-guard-refresh.lock\"|" \
    -e "s|^LEGACY_UPDATE_LOCK=.*|LEGACY_UPDATE_LOCK=\"$root/tmp/podkop-guard-update.lock\"|" \
    -e 's/^\[ "$(id -u)" = "0" \] || {$/[ "$(id -u)" = "$(id -u)" ] || {/' "$source" > "$tmp/uninstall"
# Refuse to execute if any isolated path substitution was not made.
# Only bypass root admission in this sandbox; keep the actual UID for flock ownership.
grep -Fxq '[ "$(id -u)" = "$(id -u)" ] || {' "$tmp/uninstall"
for pair in "INIT=$root/init" "WORKER=$root/worker" "STATE_DIR=$root/state" "RC_DIR=$root/rc" "LIFECYCLE_LOCK=$root/tmp/podkop-guard.lifecycle.lock" "UPDATE_LOCK=$root/tmp/podkop-guard-refresh.lock" "LEGACY_UPDATE_LOCK=$root/tmp/podkop-guard-update.lock"; do
    grep -Fxq "${pair%%=*}=\"${pair#*=}\"" "$tmp/uninstall"
done
export ROOT="$root" TEST_PID="$$"
cat > "$mock/ubus" <<'SH'
#!/bin/sh
[ "$1 $2 $3 $4 $5" = '-t 5 call service list' ] || exit 9
case "$MODE" in
    rpc_fail) exit 1 ;;
    bad_reply) echo '[]'; exit 0 ;;
    bad_pid) echo '{"podkop-guard":{"instances":{"watchdog":{"running":true,"pid":1}}}}'; exit 0 ;;
esac
if [ -f "$ROOT/running" ]; then
    pid=2147483647
    [ "$MODE" != pid_stays ] || pid=$TEST_PID
    printf '{"podkop-guard":{"instances":{"watchdog":{"running":true,"pid":%s}}}}\n' "$pid"
else
    [ "$MODE" != verify_rpc_fail ] || exit 1
    echo '{}'
fi
SH
cat > "$mock/uci" <<'SH'
#!/bin/sh
[ "$1" != -q ] || shift
case "$1:$2" in
    changes:podkop)
        if [ "$MODE" = pending ]; then echo 'podkop.main.other=1'; fi ;;
    changes:luci) echo 'luci.other.pending=1' ;;
    show:podkop.main)
        [ "$MODE" != read_fail ] || exit 1
        echo 'podkop.main=section'
        if [ -f "$ROOT/ref" ]; then
            printf "podkop.main.local_subnet_lists='%s/state/lkg-subnets.lst' '/unrelated.lst'\n" "$ROOT"
        elif [ "$MODE" != no_option ]; then
            echo "podkop.main.local_subnet_lists='/unrelated.lst'"
        fi ;;
    get:podkop.main.local_subnet_lists)
        [ "$MODE" != get_fail ] || exit 1
        if [ -f "$ROOT/ref" ]; then printf '%s/state/lkg-subnets.lst ' "$ROOT"; fi
        echo /unrelated.lst ;;
    del_list:podkop.main.local_subnet_lists=*)
        [ "$2" = "podkop.main.local_subnet_lists=$ROOT/state/lkg-subnets.lst" ] || exit 9
        [ "$MODE" != del_fail ] || exit 1
        [ "$MODE" = ref_stays ] || rm -f "$ROOT/ref"
        echo del >> "$ROOT/uci.log" ;;
    commit:podkop)
        [ "$MODE" != commit_fail ] || exit 1
        echo commit >> "$ROOT/uci.log" ;;
    *) exit 9 ;;
esac
SH
cat > "$tmp/init" <<'SH'
#!/bin/sh
case "$1" in
    stop)
        [ "$MODE" != stop_fail ] || exit 1
        [ "$MODE" = registration_stays ] || rm -f "$ROOT/running" ;;
    disable)
        [ "$MODE" != disable_fail ] || exit 1
        [ "$MODE" = link_stays ] || rm -f "$ROOT/rc/S98podkop-guard" ;;
    enabled) exit 1 ;;
    *) exit 9 ;;
esac
SH
# Accelerate only the bounded poll in negative fixtures.
cat > "$mock/sleep" <<'SH'
#!/bin/sh
[ "$1" = 1 ] || exit 9
exit 0
SH
chmod +x "$mock"/* "$tmp/init"
PATH="$mock:$PATH"
export PATH MODE
passed=0
lifecycle_lock="$root/tmp/podkop-guard.lifecycle.lock"
update_lock="$root/tmp/podkop-guard-refresh.lock"
legacy_lock="$root/tmp/podkop-guard-update.lock"
setup() {
    rm -rf "$root"
    mkdir -p "$root/state" "$root/rc" "$root/tmp"
    cp "$tmp/init" "$root/init"
    chmod +x "$root/init"
    echo worker > "$root/worker"
    echo lkg > "$root/state/lkg-subnets.lst"
    : > "$root/ref"
    : > "$root/running"
    ln -s "$root/init" "$root/rc/S98podkop-guard"
    : > "$root/uci.log"
}
assert_unlocked() {
    [ ! -e "$lifecycle_lock" ] && [ ! -L "$lifecycle_lock" ] || exit 1
}
for shape in directory file symlink; do
    MODE=ok
    setup
    case "$shape" in
        directory) mkdir "$lifecycle_lock" ;;
        file) echo retained > "$lifecycle_lock" ;;
        symlink) ln -s "$root/nonexistent" "$lifecycle_lock" ;;
    esac
    if KEEP_LKG=0 sh "$tmp/uninstall" > "$tmp/out" 2>&1; then
        echo 'FAIL concurrent uninstall accepted'; exit 1
    fi
    grep -Fq 'Guard maintenance lock unavailable' "$tmp/out"
    [ -x "$root/init" ]
    [ "$(cat "$root/worker")" = worker ]
    [ "$(cat "$root/state/lkg-subnets.lst")" = lkg ]
    [ -e "$root/ref" ]
    [ -e "$root/running" ]
    [ -L "$root/rc/S98podkop-guard" ]
    [ ! -s "$root/uci.log" ]
    case "$shape" in
        directory) [ -d "$lifecycle_lock" ] && [ ! -L "$lifecycle_lock" ] || exit 1 ;;
        file) [ "$(cat "$lifecycle_lock")" = retained ] ;;
        symlink) [ -L "$lifecycle_lock" ] && [ "$(readlink "$lifecycle_lock")" = "$root/nonexistent" ] || exit 1 ;;
    esac
    passed=$((passed + 1))
    echo "PASS uninstall_lifecycle_$shape"
done
assert_retained() {
    [ -x "$root/init" ] && [ "$(cat "$root/worker")" = worker ]
    [ "$(cat "$root/state/lkg-subnets.lst")" = lkg ]
    [ -e "$root/ref" ] && [ -e "$root/running" ] && [ -L "$root/rc/S98podkop-guard" ]
    [ ! -s "$root/uci.log" ]
    assert_unlocked
}
MODE=ok
setup
mkdir -m 700 "$update_lock"
(
    flock -n 6
    if KEEP_LKG=0 sh "$tmp/uninstall" > "$tmp/out" 2>&1; then exit 1; fi
    grep -Fq 'LKG refresh lease unavailable' "$tmp/out"
    assert_retained
) 6>>"$update_lock/lease"
(flock -n 6) 6>>"$update_lock/lease"
passed=$((passed + 1)); echo PASS uninstall_busy_refresh
for shape in legacy root_mode lease_symlink; do
    setup
    case "$shape" in
        legacy) mkdir "$legacy_lock" ;;
        root_mode) mkdir -m 755 "$update_lock" ;;
        lease_symlink) mkdir -m 700 "$update_lock"; ln -s "$root/nonexistent" "$update_lock/lease" ;;
    esac
    if KEEP_LKG=0 sh "$tmp/uninstall" > "$tmp/out" 2>&1; then exit 1; fi
    assert_retained
    passed=$((passed + 1)); echo "PASS uninstall_refuses_$shape"
done
for MODE in rpc_fail bad_reply bad_pid stop_fail verify_rpc_fail registration_stays pid_stays disable_fail link_stays pending read_fail get_fail del_fail commit_fail ref_stays; do
    setup
    if KEEP_LKG=0 sh "$tmp/uninstall" > "$tmp/out" 2>&1; then
        cat "$tmp/out"; echo "FAIL $MODE unexpectedly succeeded"; exit 1
    fi
    [ -x "$root/init" ] && [ "$(cat "$root/worker")" = worker ] &&
        [ "$(cat "$root/state/lkg-subnets.lst")" = lkg ] || exit 1
    grep -iq 'files retained' "$tmp/out"
    assert_unlocked
    case "$MODE" in
        registration_stays|pid_stays) grep -Fq 'Guard is still registered or running' "$tmp/out" ;;
    esac
    case "$MODE" in
        commit_fail|ref_stays) ;;
        *) [ ! -s "$root/uci.log" ] ;;
    esac
    passed=$((passed + 1))
    echo "PASS uninstall_$MODE"
done
for keep in 0 1; do
    MODE=ok
    setup
    KEEP_LKG=$keep sh "$tmp/uninstall"
    assert_unlocked
    [ ! -e "$root/init" ] && [ ! -e "$root/worker" ] &&
        [ ! -e "$root/running" ] && [ ! -e "$root/ref" ] &&
        [ ! -L "$root/rc/S98podkop-guard" ] || exit 1
    [ "$(cat "$root/uci.log")" = "$(printf 'del\ncommit')" ]
    if [ "$keep" = 1 ]; then
        [ "$(cat "$root/state/lkg-subnets.lst")" = lkg ]
    else
        [ ! -e "$root/state" ]
    fi
    passed=$((passed + 1))
    echo "PASS uninstall_success_keep_$keep"
done
for MODE in ok no_option; do
    setup
    rm -f "$root/ref"
    KEEP_LKG=0 sh "$tmp/uninstall"
    assert_unlocked
    [ ! -s "$root/uci.log" ] && [ ! -e "$root/state" ] && [ ! -e "$root/init" ] || exit 1
    passed=$((passed + 1))
    echo "PASS uninstall_no_reference_$MODE"
done
printf 'PASS: %s uninstall safety scenarios\n' "$passed"
