#!/bin/sh
# Actual refresh/daemon/commit functions, isolated paths and synthetic candidates.
set -eu
worker="${1:-./podkop-guard}"
tmp=$(mktemp -d)
lock="$tmp/refresh.lock"
legacy="$tmp/legacy.lock"
lifecycle="$tmp/lifecycle.lock"
state="$tmp/lkg"
ready="$tmp/ready"
release="$tmp/release"
owner=
daemon=
cleanup() {
    rc=$?
    trap - EXIT INT TERM HUP
    : > "$release"
    if [ -n "$owner" ]; then wait "$owner" 2>/dev/null || :; fi
    if [ -n "$daemon" ]; then kill -TERM "$daemon" 2>/dev/null || :; wait "$daemon" 2>/dev/null || :; fi
    if [ "$rc" -ne 0 ]; then
        for log in "$tmp"/out "$tmp"/owner.log "$tmp"/daemon.log; do
            [ ! -f "$log" ] || cat "$log" >&2
        done
    fi
    rm -rf "$tmp"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
[ "$(grep -Fxc 'case "${1:-}" in' "$worker")" -eq 1 ]
sed -e "s|^UPDATE_LOCK=.*|UPDATE_LOCK=\"$lock\"|" \
    -e "s|^LEGACY_UPDATE_LOCK=.*|LEGACY_UPDATE_LOCK=\"$legacy\"|" \
    -e "s|^LIFECYCLE_LOCK=.*|LIFECYCLE_LOCK=\"$lifecycle\"|" \
    -e '/^case "\${1:-}" in$/,$d' "$worker" > "$tmp/worker"
grep -Fxq "UPDATE_LOCK=\"$lock\"" "$tmp/worker"
grep -Fxq "LEGACY_UPDATE_LOCK=\"$legacy\"" "$tmp/worker"
grep -Fxq "LIFECYCLE_LOCK=\"$lifecycle\"" "$tmp/worker"
! grep -Fq 'case "${1:-}" in' "$tmp/worker" || exit 1
export PODKOP_GUARD_DIR="$state" PG_READY="$ready" PG_RELEASE="$release"
export PG_HOLD="$tmp/hold"
cat > "$PG_HOLD" <<'SH'
#!/bin/sh
printf '%s\n' "$$" > "$PG_READY"
i=0
while [ ! -e "$PG_RELEASE" ]; do
    [ "$i" -lt 20 ] || exit 19
    sleep 1
    i=$((i + 1))
done
SH
cat >> "$tmp/worker" <<'SH'

# Only candidate generation and side-effect-free fixture dependencies are
# substituted; lock, daemon, refresh, commit and cleanup are the actual code.
check_requirements() { return 0; }
community_lists() { printf 'fixture\n'; }
logger() { printf '%s\n' "$*"; }
sync() { :; }
build_ruleset_candidate() {
    [ ! -e "$UPDATE_WORK/leftover" ] || return 19
    printf 'new-srs\n' > "$UPDATE_WORK/lkg.srs" || return 1
    printf 'new-subnets\n' > "$UPDATE_WORK/lkg-subnets.lst" || return 1
    case "$PG_MODE" in
        hold)
            : > "$UPDATE_WORK/leftover"
            sh "$PG_HOLD" || return 1 ;;
        candidate_fail) return 1 ;;
    esac
    return 0
}
build_cache_candidate() {
    printf 'new-cache\n' > "$UPDATE_WORK/cache.db"
}
cp() {
    case "$PG_MODE:$2" in
        stage_fail:*/.lkg-subnets.lst.new.*)
            printf partial > "$2"
            return 1 ;;
    esac
    command cp "$@"
}
mv() {
    case "$PG_MODE:$3" in
        rename_fail:*/lkg.srs) return 1 ;;
    esac
    command mv "$@"
}
flock() {
    [ "$PG_MODE" != flock_fail ] || return 1
    command flock "$@"
}
# The public derive wrapper and lease are real. Hold only the synthetic
# inner operation, which stands in for decompile/sort/publish.
need() { return 0; }
derive_subnets_inner() {
    [ "$PG_MODE" != hold ] || sh "$PG_HOLD" || return 1
    printf 'derived-subnets\n' > "$LKG_SUBNETS"
}
case "$1" in
    derive-subnets) derive_subnets ;;
    refresh) refresh_snapshot 1 ;;
    refresh-test) refresh_snapshot 0 ;;
    cycle) refresh_snapshot 0 && sh "$PG_HOLD" ;;
    daemon) daemon_loop ;;
    *) exit 9 ;;
esac
SH
passed=0
ok() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }
setup() {
    rm -rf "$lock" "$legacy" "$state" "$lifecycle"
    rm -f "$ready" "$release"
    mkdir "$state"
    printf 'old-srs\n' > "$state/lkg.srs"
    printf 'old-subnets\n' > "$state/lkg-subnets.lst"
    printf 'old-cache\n' > "$state/cache.db"
    printf 'unrelated\n' > "$state/.other.new"
}
run() {
    rc=0
    PG_MODE="$1" sh "$tmp/worker" "$2" > "$tmp/out" 2>&1 || rc=$?
}
assert_state() {
    [ "$(cat "$state/lkg.srs")" = "$1-srs" ]
    [ "$(cat "$state/lkg-subnets.lst")" = "$1-subnets" ]
    [ "$(cat "$state/cache.db")" = "$1-cache" ]
    [ "$(cat "$state/.other.new")" = unrelated ]
    [ ! -e "$state/.refresh-rollback" ] && [ ! -L "$state/.refresh-rollback" ]
    for file in "$state"/.lkg.srs.new.* "$state"/.lkg-subnets.lst.new.* "$state"/.cache.db.new.*; do
        if [ "$file" = "${2:-}" ]; then
            # A paused derive owns exactly this empty private stage.
            [ -f "$file" ] && [ ! -L "$file" ] && [ ! -s "$file" ] || exit 1
        else
            [ ! -e "$file" ] && [ ! -L "$file" ] || exit 1
        fi
    done
}
lease_free() {
    (flock -n 6 2>/dev/null) 6>>"$lock/lease"
}
assert_clean() {
    [ -f "$lock/lease" ] && [ ! -L "$lock/lease" ]
    [ ! -e "$lock/work" ] && [ ! -L "$lock/work" ]
    lease_free
}
wait_ready() {
    i=0
    while [ ! -s "$ready" ]; do
        kill -0 "$owner" 2>/dev/null || exit 1
        [ "$i" -lt 10 ] || exit 1
        sleep 1
        i=$((i + 1))
    done
    [ -e "$lock/work/leftover" ]
    if lease_free; then echo 'FAIL: lease not held' >&2; exit 1; fi
}
hold_refresh() {
    PG_MODE=hold sh "$tmp/worker" refresh-test > "$tmp/owner.log" 2>&1 &
    owner=$!
    wait_ready
}
finish_refresh() {
    : > "$release"
    wait "$owner"
    owner=
}
assert_blocked() {
    run ok "$1"
    [ "$rc" -ne 0 ]
    grep -Fq 'refresh lease unavailable (busy or error)' "$tmp/out"
    [ -e "$lock/work/leftover" ]
    assert_state old
}
start_idle_daemon() {
    PG_MODE=ok PODKOP_GUARD_STARTUP_GRACE=3 PODKOP_GUARD_CHECK_INTERVAL=1 \
        sh "$tmp/worker" daemon > "$tmp/daemon.log" 2>&1 &
    daemon=$!
    i=0
    while ! grep -Fq 'daemon started;' "$tmp/daemon.log"; do
        kill -0 "$daemon" 2>/dev/null || exit 1
        [ "$i" -lt 5 ] || exit 1
        sleep 1
        i=$((i + 1))
    done
}
stop_idle_daemon() {
    kill -TERM "$daemon"
    wait "$daemon"
    daemon=
    grep -Fq 'daemon stopped' "$tmp/daemon.log"
}

setup
run ok refresh-test
[ "$rc" -eq 0 ]; assert_state old; assert_clean; ok refresh_test_cleanup
run ok refresh
[ "$rc" -eq 0 ]; assert_state new; assert_clean; ok refresh_commit_cleanup

for mode in candidate_fail stage_fail rename_fail flock_fail; do
    setup
    run "$mode" refresh
    [ "$rc" -ne 0 ]; assert_state old; assert_clean; ok "$mode"
done

setup
mkdir "$state/.refresh-rollback"
printf 'unresolved\n' > "$state/.refresh-rollback/keep"
run candidate_fail refresh
[ "$rc" -ne 0 ]
grep -Fq 'LKG commit staging unavailable' "$tmp/out"
assert_clean
run ok refresh-test
[ "$rc" -eq 0 ]; assert_clean
[ "$(cat "$state/.refresh-rollback/keep")" = unresolved ]
rm -rf "$state/.refresh-rollback"
assert_state old; ok unresolved_commit_refuses_refresh_but_allows_test

setup
mkdir -m 700 "$lock" "$lock/work"
: > "$lock/work/leftover"
run ok refresh-test
[ "$rc" -eq 0 ]; assert_state old; assert_clean; ok stale_private_workspace_reclaimed

for shape in directory file symlink; do
    setup
    case "$shape" in
        directory) mkdir "$legacy"; printf 'foreign\n' > "$legacy/pid" ;;
        file) printf 'foreign\n' > "$legacy" ;;
        symlink) ln -s "$state/.other.new" "$legacy" ;;
    esac
    run ok refresh
    [ "$rc" -ne 0 ]
    grep -Fq 'legacy refresh lock exists' "$tmp/out"
    case "$shape" in
        directory) [ "$(cat "$legacy/pid")" = foreign ] ;;
        file) [ "$(cat "$legacy")" = foreign ] ;;
        symlink) [ -L "$legacy" ] ;;
    esac
    assert_state old; assert_clean; ok "legacy_$shape"
done

for shape in root_file root_symlink root_mode lease_symlink lease_directory work_symlink work_file; do
    setup
    case "$shape" in
        root_file) printf 'foreign\n' > "$lock" ;;
        root_symlink) ln -s "$state" "$lock" ;;
        root_mode) mkdir -m 755 "$lock" ;;
        lease_symlink) mkdir -m 700 "$lock"; ln -s "$state/.other.new" "$lock/lease" ;;
        lease_directory) mkdir -m 700 "$lock" "$lock/lease" ;;
        work_symlink) mkdir -m 700 "$lock"; ln -s "$state" "$lock/work" ;;
        work_file) mkdir -m 700 "$lock"; printf 'foreign\n' > "$lock/work" ;;
    esac
    run ok refresh
    [ "$rc" -ne 0 ]; assert_state old
    case "$shape" in
        root_file) [ "$(cat "$lock")" = foreign ] ;;
        root_symlink) [ -L "$lock" ] ;;
        root_mode) [ -d "$lock" ] ;;
        lease_symlink) [ -L "$lock/lease" ] ;;
        lease_directory) [ -d "$lock/lease" ] ;;
        work_symlink) [ -L "$lock/work" ] ;;
        work_file) [ "$(cat "$lock/work")" = foreign ] ;;
    esac
    ok "$shape"
done

setup
start_idle_daemon
stop_idle_daemon
[ ! -e "$lock" ]; assert_state old; ok idle_daemon_no_workspace

setup
hold_refresh
assert_blocked refresh
assert_blocked refresh-test
ok concurrent_refresh_refused
assert_blocked derive-subnets
ok derive_refused_during_refresh
start_idle_daemon
stop_idle_daemon
assert_blocked refresh
ok daemon_stop_preserves_foreign_lease
finish_refresh
assert_clean; assert_state old; ok held_refresh_cleanup

# Verify descriptor scope after a successful refresh in the same shell.
# A subsequent idle child must not inherit the refresh lease.
setup
PG_MODE=ok sh "$tmp/worker" cycle > "$tmp/owner.log" 2>&1 &
owner=$!
i=0
while [ ! -s "$ready" ]; do
    kill -0 "$owner" 2>/dev/null || exit 1
    [ "$i" -lt 10 ] || exit 1
    sleep 1
    i=$((i + 1))
done
assert_clean
run ok refresh
[ "$rc" -eq 0 ]; assert_state new; assert_clean
finish_refresh
ok descriptor_closed_before_idle_child

# Parent death must not release a live child's inherited descriptor. The
# child is bounded and exits on the fixture marker; a later owner may reclaim.
setup
hold_refresh
kill -KILL "$owner"
if wait "$owner"; then echo 'FAIL: owner survived signal' >&2; exit 1; fi
owner=
assert_blocked refresh
ok signal_KILL_child_holds_lease
: > "$release"
i=0
until lease_free; do
    [ "$i" -lt 10 ] || exit 1
    sleep 1
    i=$((i + 1))
done
run ok refresh-test
[ "$rc" -eq 0 ]; assert_clean; assert_state old
ok signal_KILL_workspace_reclaimed

# The reverse ordering: a real derive lease excludes both refresh modes.
setup
PG_MODE=hold sh "$tmp/worker" derive-subnets > "$tmp/owner.log" 2>&1 &
owner=$!
i=0
while [ ! -s "$ready" ]; do
    kill -0 "$owner" 2>/dev/null || exit 1
    [ "$i" -lt 10 ] || exit 1
    sleep 1
    i=$((i + 1))
done
if lease_free; then exit 1; fi
# The real derive wrapper creates its same-directory stage before calling
# the paused inner function. Require exactly one original, untouched stage.
stage=
for file in "$state"/.lkg-subnets.lst.new.*; do
    [ -z "$stage" ] && [ -f "$file" ] && [ ! -L "$file" ] && [ ! -s "$file" ] || exit 1
    stage="$file"
done
stage_identity=$(ls -id "$stage")
assert_state old "$stage"
for op in refresh refresh-test derive-subnets; do
    run ok "$op"
    [ "$rc" -ne 0 ]
    grep -Fq 'refresh lease unavailable (busy or error)' "$tmp/out"
    assert_state old "$stage"
    [ "$(ls -id "$stage")" = "$stage_identity" ]
    if lease_free; then exit 1; fi
done
ok derive_holds_shared_lease
finish_refresh
[ ! -e "$stage" ] && [ ! -L "$stage" ]
[ "$(cat "$state/lkg-subnets.lst")" = derived-subnets ]
assert_clean
run ok refresh
[ "$rc" -eq 0 ]; assert_state new; assert_clean
ok refresh_after_derive

for marker in "$legacy" "$lifecycle" "$state/.refresh-rollback"; do
    setup
    mkdir "$marker"
    printf 'retained\n' > "$marker/keep"
    run ok derive-subnets
    [ "$rc" -ne 0 ]
    [ "$(cat "$marker/keep")" = retained ]
    rm -rf "$marker"
    assert_state old; assert_clean
    ok "derive_refuses_$(basename "$marker")"
done
setup
mkdir "$lifecycle"
for op in refresh refresh-test; do
    run ok "$op"
    [ "$rc" -ne 0 ]
    grep -Fq 'Guard maintenance lock exists' "$tmp/out"
    assert_state old; assert_clean
done
[ -d "$lifecycle" ]
ok maintenance_marker_blocks_refresh
printf 'PASS: %s LKG refresh ownership and cleanup scenarios\n' "$passed"
