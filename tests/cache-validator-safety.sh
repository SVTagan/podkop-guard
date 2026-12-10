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
export PODKOP_GUARD_RELEASE_BASE=https://example.invalid/fixture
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
case "$*" in *' check')
    # The real builder must use the initial two tags, even if UCI changed
    # after SRS preparation. Validate exact tags, URLs and routing references.
    [ "$#" -eq 3 ] && [ "$1" = -c ] || exit 7
    jq -e --arg base "$PODKOP_GUARD_RELEASE_BASE" '
        .route.rule_set as $sets |
        ($sets | map(.tag)) == ["main-fixture-community-ruleset","main-other-community-ruleset"]
        and ($sets | map(.url)) == [($base+"/fixture.srs"),($base+"/other.srs")]
        and .route.rules[0].rule_set == ($sets | map(.tag))
    ' "$2" >/dev/null || exit 7
    : > "$PG_ROOT/config-checked"
    case "$PG_MODE" in
        change_validator) printf 'other changed\n' > "$PG_ROOT/lists" ;;
        late_read_fail) : > "$PG_ROOT/read-fail" ;;
        late_empty) : > "$PG_ROOT/lists" ;;
        reorder) printf 'other fixture\n' > "$PG_ROOT/lists" ;;
        whitespace) printf '  fixture   other  \n' > "$PG_ROOT/lists" ;;
    esac
    exit 0 ;;
esac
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
    ready|stubborn|signal_fail|change_ruleset|change_validator|change_stage|late_read_fail|late_empty|reorder|whitespace) printf 'sing-box started\n' ;;
esac
# Bound the failure fixture even if the tested code cannot stop it.
case "$PG_MODE" in signal_fail) exec sleep 15 ;; *) exec sleep 30 ;; esac
SH
chmod 700 "$tmp/bin/sing-box"
export PATH="$tmp/bin:$PATH"
cat >> "$tmp/worker" <<'SH'
check_requirements() { return 0; }
# Use the genuine community_lists/read helpers. This is the only UCI fixture.
uci() {
    [ "$*" = '-q get podkop.main.community_lists' ] || return 7
    printf 'read\n' >> "$PG_ROOT/reads"
    cat "$PG_ROOT/lists" || return 7
    [ ! -e "$PG_ROOT/read-fail" ] || return 7
}
CACHE_RUNTIME="$PG_ROOT/runtime-cache"
runtime_ready() { [ -s "$CACHE_RUNTIME" ]; }
build_ruleset_candidate() {
    [ "$1" = 'fixture other' ] || return 19
    : > "$PG_ROOT/ruleset-called"
    printf 'new-srs\n' > "$UPDATE_WORK/lkg.srs"
    printf 'new-subnets\n' > "$UPDATE_WORK/lkg-subnets.lst"
    [ "$PG_MODE" != change_ruleset ] || printf 'other changed\n' > "$PG_ROOT/lists"
}
# The real persistent staging code calls sync before the first rename.
sync() {
    if [ "$PG_MODE" = change_stage ]; then
        printf 'other changed\n' > "$PG_ROOT/lists"
    fi
    return 0
}
kill() {
    case "$PG_MODE:$1" in signal_fail:-TERM) return 1 ;; esac
    command kill "$@"
}
case "$1" in
    refresh|refresh-test)
        trap 'STOP_REQUESTED=1' TERM
        case "$1" in refresh) refresh_snapshot 1 ;; *) refresh_snapshot 0 ;; esac ;;
    *) exit 9 ;;
esac
SH
passed=0
ok() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }
setup() {
    rm -rf "$lock" "$legacy" "$state"
    rm -f "$PG_CHILD_PID" "$tmp/reads" "$tmp/read-fail" "$tmp/ruleset-called" "$tmp/config-checked"
    printf 'fixture other\n' > "$tmp/lists"
    printf 'new-cache\n' > "$tmp/runtime-cache"
    mkdir "$state"
    printf 'old-srs\n' > "$state/lkg.srs"
    printf 'old-subnets\n' > "$state/lkg-subnets.lst"
    printf 'old-cache\n' > "$state/cache.db"
    chmod 0600 "$state/cache.db"
    touch -t 202001010000 "$state/cache.db"
    old_age=$(date -r "$state/cache.db" +%s)
}
run() {
    rc=0
    start=$(date +%s)
    PG_MODE="$1" sh "$tmp/worker" "${2:-refresh}" > "$tmp/out" 2>&1 || rc=$?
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
[ "$passed" -eq 8 ]

# B6.5c: same snapshot at the real cache config builder, and checked
# re-read at the actual publication boundary (or end of refresh-test).
passed=0
assert_old_selection_state() {
    assert_state old
    [ "$(date -r "$state/cache.db" +%s)" = "$old_age" ]
    [ ! -e "$state/.refresh-rollback" ] && [ ! -L "$state/.refresh-rollback" ]
    [ ! -e "$lock/work" ] && [ ! -L "$lock/work" ]
    lease_free
}

for mode in initial_read_fail initial_empty initial_invalid; do
    setup
    case "$mode" in
        initial_read_fail) : > "$tmp/read-fail" ;;
        initial_empty) printf '   \n' > "$tmp/lists" ;;
        initial_invalid) printf 'fixture *\n' > "$tmp/lists" ;;
    esac
    run "$mode"
    [ "$rc" -ne 0 ]
    case "$mode" in
        initial_read_fail) grep -Fq 'cannot read podkop.main.community_lists' "$tmp/out" ;;
        initial_empty) grep -Fq 'podkop.main.community_lists is empty' "$tmp/out" ;;
        initial_invalid) grep -Fq 'invalid Community List tag' "$tmp/out" ;;
    esac
    [ "$(wc -l < "$tmp/reads")" -eq 1 ]
    [ ! -e "$tmp/ruleset-called" ] && [ ! -e "$tmp/config-checked" ] && [ ! -e "$PG_CHILD_PID" ]
    assert_old_selection_state
    ok "$mode"
done

for mode in change_ruleset change_validator change_stage late_read_fail late_empty reorder; do
    setup
    run "$mode"
    [ "$rc" -ne 0 ]
    [ -f "$tmp/ruleset-called" ] && [ -f "$tmp/config-checked" ]
    grep -Fq 'candidate cache passed offline cold-start validation' "$tmp/out"
    case "$mode" in
        late_read_fail) grep -Fq 'cannot read podkop.main.community_lists' "$tmp/out" ;;
        late_empty) grep -Fq 'podkop.main.community_lists is empty' "$tmp/out" ;;
        *) grep -Fq 'Community Lists changed during refresh' "$tmp/out" ;;
    esac
    [ "$(wc -l < "$tmp/reads")" -eq 2 ]
    assert_old_selection_state
    assert_clean
    ok "$mode"
done

setup
run whitespace
[ "$rc" -eq 0 ]
[ "$(wc -l < "$tmp/reads")" -eq 2 ]
assert_state new; assert_clean
ok equivalent_whitespace

setup
run change_ruleset refresh-test
[ "$rc" -ne 0 ]
[ -f "$tmp/config-checked" ]
grep -Fq 'Community Lists changed during refresh' "$tmp/out"
[ "$(wc -l < "$tmp/reads")" -eq 2 ]
assert_old_selection_state; assert_clean
ok test_rejects_changed_selection

setup
run ready refresh-test
[ "$rc" -eq 0 ]
[ -f "$tmp/config-checked" ]
grep -Fq 'refresh test passed; persistent LKG was not changed' "$tmp/out"
[ "$(wc -l < "$tmp/reads")" -eq 2 ]
assert_old_selection_state; assert_clean
ok test_accepts_stable_selection

printf 'PASS: %s Community Lists snapshot consistency scenarios\n' "$passed"
[ "$passed" -eq 12 ]
