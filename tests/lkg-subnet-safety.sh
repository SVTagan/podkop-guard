#!/bin/sh
# Actual LKG candidate/CLI functions, real jq/sort and isolated file fixtures.
# SRS download/codec are substituted with a deterministic JSON round-trip.
set -eu
worker="${1:-./podkop-guard}"
tmp=$(mktemp -d)
cleanup() {
    rc=$?
    trap - EXIT HUP INT TERM
    if [ "$rc" -ne 0 ] && [ -f "$tmp/out" ]; then cat "$tmp/out" >&2; fi
    rm -rf "$tmp"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
[ "$(grep -Fxc 'case "${1:-}" in' "$worker")" -eq 1 ]
sed '/^case "\${1:-}" in$/,$d' "$worker" > "$tmp/functions"
! grep -Fq 'case "${1:-}" in' "$tmp/functions" || exit 1
PODKOP_GUARD_DIR="$tmp/state"
. "$tmp/functions"
UPDATE_WORK="$tmp/work"
UPDATE_LOCK="$tmp/lease-root"
LEGACY_UPDATE_LOCK="$tmp/legacy"
LIFECYCLE_LOCK="$tmp/lifecycle"
PG_FAULT=none
export LC_ALL=C

# The real functions see valid two-CIDR JSON with one duplicate and one
# conditional CIDR. No real network, sing-box, runtime or persistent paths.
cat > "$tmp/source.json" <<'JSON'
{"version":3,"rules":[{"ip_cidr":["203.0.113.0/24","192.0.2.0/24","192.0.2.0/24"]},{"ip_cidr":"198.51.100.0/24","network":"tcp"}]}
JSON
printf '192.0.2.0/24\n203.0.113.0/24\n' > "$tmp/expected"
printf '203.0.114.0/24\n' > "$tmp/old"
printf '{"version":3,"rules":[{"domain_suffix":"example.test"},{"ip_cidr":"198.51.100.0/24","network":"tcp"}]}\n' > "$tmp/empty.json"
need() { [ "$1" = sing-box ] || command -v "$1" >/dev/null; }
community_lists() { printf 'fixture\n'; }
download_srs() { command cp "$STATE_DIR/lkg.srs" "$2"; }
run_nice() {
    case "$1" in
        sing-box)
            [ "$#" -eq 6 ] && [ "$2" = rule-set ] &&
                [ "$4" = --output ] || return 19
            [ "$PG_FAULT" != codec_fail ] || return 7
            command cp "$6" "$5" ;;
        jq) shift; jq "$@" ;;
        *) command "$@" ;;
    esac
}
jq() {
    # Fail after emitting one valid network, or one diagnostic field.
    # All other parsing and canonicalization use actual jq.
    case "$PG_FAULT:${1:-}:${2:-}" in
        partial:-r:*'| .ip_cidr | items'*) printf '192.0.2.0/24\n'; return 7 ;;
        verify_fail:-r:*'"version=" + '*) printf 'version=3\n'; return 7 ;;
        metrics_fail:-r:*'as $bad'*) return 7 ;;
    esac
    command jq "$@"
}
sort() {
    if [ "$PG_FAULT" = sort_fail ]; then printf '192.0.2.0/24\n'; return 8; fi
    command sort "$@"
}
wc() {
    if [ "$PG_FAULT" = count_fail ]; then printf '1\n'; return 9; fi
    command wc "$@"
}
chmod() {
    case "$PG_FAULT:$1:${2:-}" in mode_fail:0644:*/.lkg-subnets.lst.new.*) return 1 ;; esac
    command chmod "$@"
}
mv() {
    case "$PG_FAULT:${1:-}:${3:-}" in publish_fail:-fT:*/lkg-subnets.lst) return 1 ;; esac
    command mv "$@"
}
mktemp() {
    # Keep even temporary CLI fixtures inside this test's private directory.
    case "$*" in
        '-d /tmp/podkop-guard-derive.XXXXXX') command mktemp -d "$tmp/derive.XXXXXX" ;;
        '/tmp/podkop-guard-lkg.XXXXXX') command mktemp "$tmp/verify.XXXXXX" ;;
        *) command mktemp "$@" ;;
    esac
}
build_cache_candidate() { : > "$tmp/cache-called"; }
persist_candidates() { : > "$tmp/persist-called"; }

passed=0
ok() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }
setup() {
    rm -rf "$STATE_DIR" "$UPDATE_WORK" "$UPDATE_LOCK"
    mkdir -p "$STATE_DIR" "$UPDATE_WORK"
    command cp "$tmp/source.json" "$STATE_DIR/lkg.srs"
    command cp "$tmp/old" "$LKG_SUBNETS"
    printf 'old-cache\n' > "$CACHE_LKG"
    command chmod 0644 "$LKG_SUBNETS"
    rm -f "$tmp/cache-called" "$tmp/persist-called"
    PG_FAULT=none
}
run() {
    PG_FAULT="$1"; shift; rc=0
    "$@" > "$tmp/out" 2>&1 || rc=$?
}
assert_state() {
    cmp -s "$LKG_SUBNETS" "$1"
    cmp -s "$STATE_DIR/lkg.srs" "$2"
    [ "$(cat "$CACHE_LKG")" = old-cache ]
    [ "$(LC_ALL=C ls -ldn "$LKG_SUBNETS" | awk 'NR==1 {print $1}')" = '-rw-r--r--' ]
    if [ -f "$UPDATE_LOCK/lease" ]; then (flock -n 6) 6>>"$UPDATE_LOCK/lease"; fi
    for path in "$STATE_DIR"/.lkg-subnets.lst.new.* "$tmp"/derive.* "$tmp"/verify.*; do
        [ ! -e "$path" ] && [ ! -L "$path" ] || exit 1
    done
}
assert_no_commit() { [ ! -e "$tmp/cache-called" ] && [ ! -e "$tmp/persist-called" ]; }

for fault in partial sort_fail count_fail metrics_fail codec_fail; do
    setup
    run "$fault" refresh_snapshot_inner 1
    [ "$rc" -ne 0 ]
    assert_no_commit
    assert_state "$tmp/old" "$tmp/source.json"
    ok "refresh_rejects_$fault"
done
setup
run none build_ruleset_candidate 'snapshot-a snapshot-b'
[ "$rc" -eq 0 ]
[ -s "$UPDATE_WORK/srs/snapshot-a.srs" ]
[ -s "$UPDATE_WORK/srs/snapshot-b.srs" ]
[ ! -e "$UPDATE_WORK/srs/fixture.srs" ]
cmp -s "$UPDATE_WORK/lkg-subnets.lst" "$tmp/expected"
assert_state "$tmp/old" "$tmp/source.json"
ok refresh_sorted_deduplicated
setup
command cp "$tmp/empty.json" "$LKG_SRS"
run none refresh_snapshot_inner 1
[ "$rc" -ne 0 ]
assert_no_commit
assert_state "$tmp/old" "$tmp/empty.json"
ok refresh_rejects_empty

for fault in partial sort_fail count_fail metrics_fail codec_fail mode_fail publish_fail; do
    setup
    run "$fault" derive_subnets
    [ "$rc" -ne 0 ]
    assert_state "$tmp/old" "$tmp/source.json"
    ok "derive_rejects_$fault"
done
setup
command cp "$tmp/empty.json" "$LKG_SRS"
run none derive_subnets
[ "$rc" -ne 0 ]
assert_state "$tmp/old" "$tmp/empty.json"
ok derive_rejects_empty
setup
run none derive_subnets
[ "$rc" -eq 0 ]
assert_state "$tmp/expected" "$tmp/source.json"
ok derive_sorted_deduplicated
run none derive_subnets
[ "$rc" -eq 0 ]
grep -Fq 'subnet LKG unchanged' "$tmp/out"
assert_state "$tmp/expected" "$tmp/source.json"
ok derive_unchanged
setup
run verify_fail verify_lkg
[ "$rc" -eq 7 ]
assert_state "$tmp/old" "$tmp/source.json"
ok verify_propagates_jq_failure
run none verify_lkg
[ "$rc" -eq 0 ]
grep -Fxq 'version=3' "$tmp/out"
grep -Fxq 'cidrs=4' "$tmp/out"
assert_state "$tmp/old" "$tmp/source.json"
ok verify_success
printf 'PASS: %s LKG subnet and CLI safety scenarios\n' "$passed"
[ "$passed" -eq 19 ]
