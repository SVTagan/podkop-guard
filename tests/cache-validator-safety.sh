#!/bin/sh
# Actual validator and refresh functions, synthetic candidates, real children.
set -eu
worker="${1:-./podkop-guard}"
tmp=$(mktemp -d)
lock="$tmp/refresh.lock"
legacy="$tmp/legacy.lock"
state="$tmp/lkg"
export PG_CHILD_PID="$tmp/child"
export PG_ROOT="$tmp"
export PODKOP_GUARD_DIR="$state"
export PODKOP_GUARD_CACHE_TEST_TIMEOUT=3
export PODKOP_GUARD_NICE_LEVEL=0
cleanup() {
    rc=$?
    trap - EXIT INT TERM HUP
    # Only a child holding this fixture's own lease may be killed.
    if [ -s "$PG_CHILD_PID" ]; then
        child=$(cat "$PG_CHILD_PID")
        case "$child" in ''|*[!0-9]*) ;; *)
            if [ "$(readlink "/proc/$child/fd/6" 2>/dev/null || :)" = "$lock/lease" ]; then
                kill -KILL "$child" 2>/dev/null || :
            fi ;;
        esac
    fi
    if [ "$rc" -ne 0 ]; then
        [ ! -f "$tmp/out" ] || cat "$tmp/out" >&2
    fi
    rm -rf "$tmp"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
[ "$(grep -Fxc 'case "${1:-}" in' "$worker")" -eq 1 ]
sed -e "s|^UPDATE_LOCK=.*|UPDATE_LOCK=\"$lock\"|" \
    -e "s|^LEGACY_UPDATE_LOCK=.*|LEGACY_UPDATE_LOCK=\"$legacy\"|" \
    -e '/^case "\${1:-}" in$/,$d' "$worker" > "$tmp/worker"
grep -Fxq "UPDATE_LOCK=\"$lock\"" "$tmp/worker"
grep -Fxq "LEGACY_UPDATE_LOCK=\"$legacy\"" "$tmp/worker"
! grep -Fq 'case "${1:-}" in' "$tmp/worker" || exit 1
mkdir "$tmp/bin"
cat > "$tmp/bin/sing-box" <<'SH'
#!/bin/sh
case "$*" in *' check') exit 0 ;; esac
[ "$1" = run ] || exit 7
printf '%s\n' "$$" > "$PG_CHILD_PID"
case "$PG_MODE" in
    early_exit) exit 7 ;;
    stubborn|timeout_stubborn) trap '' TERM ;;
esac
case "$PG_MODE" in
    stop_request)
        IFS= read -r stat < /proc/self/stat
        set -- ${stat##*) }
        kill -TERM "$2" ;;
    ready|stubborn|signal_fail) printf 'sing-box started\n' ;;
esac
# Bound the failure fixture even if the tested code cannot stop it.
case "$PG_MODE" in signal_fail) exec sleep 15 ;; *) exec sleep 30 ;; esac
SH
chmod 700 "$tmp/bin/sing-box"
export PATH="$tmp/bin:$PATH"
cat >> "$tmp/worker" <<'SH'
check_requirements() { return 0; }
build_ruleset_candidate() {
    printf 'new-srs\n' > "$UPDATE_WORK/lkg.srs"
    printf 'new-subnets\n' > "$UPDATE_WORK/lkg-subnets.lst"
}
build_expected_rulesets_json() { printf '[]\n' > "$1"; }
run_nice() {
    case "$1" in jq) printf '{}\n' ;; *) nice -n "$NICE_LEVEL" "$@" ;; esac
}
build_cache_candidate() {
    printf 'new-cache\n' > "$UPDATE_WORK/cache.db"
    validate_cache_candidate "$UPDATE_WORK/cache.db"
}
sync() { :; }
kill() {
    case "$PG_MODE:$1" in signal_fail:-TERM) return 1 ;; esac
    command kill "$@"
}
case "$1" in
    refresh)
        trap 'STOP_REQUESTED=1' TERM
        refresh_snapshot 1 ;;
    *) exit 9 ;;
esac
SH
passed=0
ok() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }
setup() {
    rm -rf "$lock" "$legacy" "$state"
    rm -f "$PG_CHILD_PID"
    mkdir "$state"
    printf 'old-srs\n' > "$state/lkg.srs"
    printf 'old-subnets\n' > "$state/lkg-subnets.lst"
    printf 'old-cache\n' > "$state/cache.db"
}
run() {
    rc=0
    start=$(date +%s)
    PG_MODE="$1" sh "$tmp/worker" refresh > "$tmp/out" 2>&1 || rc=$?
    elapsed=$(( $(date +%s) - start ))
    [ "$elapsed" -lt 13 ] || { echo "FAIL: validator took ${elapsed}s" >&2; exit 1; }
}
assert_state() {
    [ "$(cat "$state/lkg.srs")" = "$1-srs" ]
    [ "$(cat "$state/lkg-subnets.lst")" = "$1-subnets" ]
    [ "$(cat "$state/cache.db")" = "$1-cache" ]
}
lease_free() { (flock -n 6 2>/dev/null) 6>>"$lock/lease"; }
assert_clean() {
    [ ! -e "$lock/work" ] && [ ! -L "$lock/work" ]
    lease_free
    child=$(cat "$PG_CHILD_PID")
    # PID reuse is not proof of a surviving fixture process.
    [ "$(readlink "/proc/$child/fd/6" 2>/dev/null || :)" != "$lock/lease" ]
}

setup
run ready
[ "$rc" -eq 0 ]
grep -Fq 'candidate cache passed offline cold-start validation' "$tmp/out"
assert_state new; assert_clean; ok normal_validator_stop

for mode in stubborn timeout timeout_stubborn early_exit stop_request; do
    setup
    run "$mode"
    [ "$rc" -ne 0 ]
    ! grep -Fq 'candidate cache passed offline cold-start validation' "$tmp/out" || exit 1
    case "$mode" in
        stubborn|timeout_stubborn) grep -Fq 'cache validator required SIGKILL' "$tmp/out" ;;
        timeout) grep -Fq 'candidate cache validation timed out' "$tmp/out" ;;
        early_exit) grep -Fq 'candidate cache failed offline cold-start validation' "$tmp/out" ;;
        stop_request) grep -Fq 'cache validation interrupted by stop request' "$tmp/out" ;;
    esac
    assert_state old; assert_clean; ok "$mode"
done

setup
run signal_fail
[ "$rc" -ne 0 ]
grep -Fq 'cache validator termination unverified; workspace retained' "$tmp/out"
[ -s "$lock/work/cache-test.db" ]
! lease_free || exit 1
assert_state old; ok unverified_stop_preserves_lease_and_work
child=$(cat "$PG_CHILD_PID")
[ "$(readlink "/proc/$child/fd/6")" = "$lock/lease" ]
kill -KILL "$child"
i=0
until lease_free; do
    [ "$i" -lt 10 ] || exit 1
    sleep 1
    i=$((i + 1))
done
run ready
[ "$rc" -eq 0 ]; assert_state new; assert_clean; ok retained_work_reclaimed_after_child_exit
printf 'PASS: %s cache validator termination scenarios\n' "$passed"
