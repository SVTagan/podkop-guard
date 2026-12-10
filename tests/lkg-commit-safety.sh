#!/bin/sh
# Exercise actual commit functions with real files and injected checked errors.
set -eu
worker="${1:-./podkop-guard}"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/pg-commit.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
STATE_DIR="$tmp/state"
UPDATE_WORK="$tmp/work"
CACHE_LKG="$STATE_DIR/cache.db"
backup="$STATE_DIR/.refresh-rollback"
# Extract only the commit helpers, not the worker dispatch or system paths.
awk '/^prepare_persistent_file\(\) \{/ {emit=1} /^refresh_snapshot_inner\(\) \{/ {emit=0} emit {print}' "$worker" > "$tmp/functions"
[ "$(grep -c '^persist_.*() {' "$tmp/functions")" -eq 3 ]
. "$tmp/functions"
# Configuration is constant in this checked-write/rollback fixture.
require_same_community_lists() { [ "$1" = fixture ]; }
STOP_REQUESTED=0
ensure_state_dir() { mkdir -p "$STATE_DIR"; }
log() { printf '%s\n' "$*"; }
warn() { log "$@"; }
err() { log "$@" >&2; }
ln() {
    case "$PG_FAULT:$2" in link_fail:*/old.lkg-subnets.lst) return 1 ;; esac
    command ln "$@"
}
cp() {
    case "$PG_FAULT:$2" in stage_fail:*/.lkg-subnets.lst.new.*) printf partial > "$2"; return 1 ;; esac
    command cp "$@"
}
mv() {
    case "$PG_FAULT:$2:$3" in
        first:*/.lkg.srs.new.*:*/lkg.srs|second:*/.lkg-subnets.lst.new.*:*/lkg-subnets.lst|third:*/.cache.db.new.*:*/cache.db|rollback_fail:*/.cache.db.new.*:*/cache.db|rollback_fail:*/old.lkg.srs:*/lkg.srs) return 1 ;;
    esac
    command mv "$@"
}
touch() {
    if [ "$PG_FAULT" = touch_fail ] && [ "$#" -eq 1 ] && [ "$1" = "$CACHE_LKG" ]; then
        command touch "$1" || return 1
        return 1
    fi
    command touch "$@"
}
sync() {
    sync_count=$((sync_count + 1))
    case "$PG_FAULT:$sync_count" in sync_before:1|sync_after:2) return 1 ;; esac
    return 0
}
passed=0
ok() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }
setup() {
    command rm -rf "$STATE_DIR" "$UPDATE_WORK"
    mkdir -p "$STATE_DIR" "$UPDATE_WORK"
    for name in lkg.srs lkg-subnets.lst cache.db; do
        printf 'old-%s\n' "$name" > "$STATE_DIR/$name"
        printf 'new-%s\n' "$name" > "$UPDATE_WORK/$name"
    done
    chmod 0644 "$STATE_DIR/lkg.srs" "$STATE_DIR/lkg-subnets.lst"
    chmod 0600 "$CACHE_LKG"
    command touch -t 202001010000 "$CACHE_LKG"
    old_age=$(date -r "$CACHE_LKG" +%s)
    printf 'unrelated\n' > "$STATE_DIR/keep"
}
run() {
    PG_FAULT="$1"; sync_count=0; rc=0
    persist_candidates fixture > "$tmp/out" 2>&1 || rc=$?
}
assert_clean() { [ ! -e "$backup" ] && [ ! -L "$backup" ]; }
assert_set() {
    for name in lkg.srs lkg-subnets.lst cache.db; do
        [ "$(cat "$STATE_DIR/$name")" = "$1-$name" ]
    done
    [ "$(cat "$STATE_DIR/keep")" = unrelated ]
}
assert_old() { assert_set old; [ "$(date -r "$CACHE_LKG" +%s)" = "$old_age" ]; assert_clean; }
file_mode() { LC_ALL=C ls -ldn "$1" | awk 'NR==1 {print $1}'; }
inode() { LC_ALL=C ls -id "$1" | awk 'NR==1 {print $1}'; }

setup; run ok; [ "$rc" -eq 0 ]; assert_set new; assert_clean
[ "$(file_mode "$CACHE_LKG")" = '-rw-------' ]; ok complete_commit

setup
for name in lkg.srs lkg-subnets.lst cache.db; do command cp "$STATE_DIR/$name" "$UPDATE_WORK/$name"; done
before=$(inode "$CACHE_LKG"); run ok; [ "$rc" -eq 0 ]; assert_set old; assert_clean
[ "$before" = "$(inode "$CACHE_LKG")" ]; [ "$(date -r "$CACHE_LKG" +%s)" -gt "$old_age" ]; ok unchanged_cache_marker

for failure in link_fail stage_fail first second third sync_before sync_after; do
    setup; run "$failure"; [ "$rc" -ne 0 ]; assert_old; ok "$failure"
done

setup
command cp "$CACHE_LKG" "$UPDATE_WORK/cache.db"
run touch_fail; [ "$rc" -ne 0 ]; assert_old; ok touch_failure_restores_timestamp

setup; command rm "$STATE_DIR/lkg.srs" "$STATE_DIR/lkg-subnets.lst"
run third; [ "$rc" -ne 0 ]; assert_clean
[ ! -e "$STATE_DIR/lkg.srs" ] && [ ! -e "$STATE_DIR/lkg-subnets.lst" ]
[ "$(cat "$CACHE_LKG")" = old-cache.db ]; ok previously_absent_files_removed

setup; command rm "$STATE_DIR/lkg.srs" "$STATE_DIR/lkg-subnets.lst" "$CACHE_LKG"
run ok; [ "$rc" -eq 0 ]; assert_set new; assert_clean; ok first_commit

setup; command cp "$CACHE_LKG" "$UPDATE_WORK/cache.db"; chmod 0644 "$CACHE_LKG"
run ok; [ "$rc" -eq 0 ]; assert_clean; [ "$(file_mode "$CACHE_LKG")" = '-rw-------' ]; ok unchanged_bad_mode_corrected

for shape in symlink directory; do
    setup; command rm "$STATE_DIR/lkg-subnets.lst"
    case "$shape" in symlink) command ln -s "$STATE_DIR/keep" "$STATE_DIR/lkg-subnets.lst" ;; directory) mkdir "$STATE_DIR/lkg-subnets.lst" ;; esac
    run ok; [ "$rc" -ne 0 ]; assert_clean
    [ "$(cat "$STATE_DIR/lkg.srs")" = old-lkg.srs ]; [ "$(cat "$STATE_DIR/keep")" = unrelated ]
    case "$shape" in symlink) [ -L "$STATE_DIR/lkg-subnets.lst" ] ;; directory) [ -d "$STATE_DIR/lkg-subnets.lst" ] ;; esac
    ok "target_$shape"
done

setup; run rollback_fail; [ "$rc" -ne 0 ]; grep -Fq 'LKG rollback incomplete' "$tmp/out"
[ "$(cat "$backup/old.lkg.srs")" = old-lkg.srs ]
[ "$(cat "$STATE_DIR/lkg.srs")" = new-lkg.srs ]
[ "$(cat "$STATE_DIR/lkg-subnets.lst")" = old-lkg-subnets.lst ]
[ "$(cat "$CACHE_LKG")" = old-cache.db ]; ok incomplete_rollback_retains_old_inode
run ok; [ "$rc" -ne 0 ]; grep -Fq 'LKG commit staging unavailable' "$tmp/out"
[ "$(cat "$backup/old.lkg.srs")" = old-lkg.srs ]; [ "$(cat "$STATE_DIR/lkg.srs")" = new-lkg.srs ]; ok incomplete_rollback_blocks_next_commit

for shape in directory file symlink; do
    setup
    case "$shape" in directory) mkdir "$backup"; printf 'foreign\n' > "$backup/keep" ;; file) printf 'foreign\n' > "$backup" ;; symlink) command ln -s "$STATE_DIR/keep" "$backup" ;; esac
    run ok; [ "$rc" -ne 0 ]; assert_set old
    case "$shape" in directory) [ "$(cat "$backup/keep")" = foreign ] ;; file) [ "$(cat "$backup")" = foreign ] ;; symlink) [ -L "$backup" ] ;; esac
    ok "existing_marker_$shape"
done
printf 'PASS: %s LKG commit rollback scenarios\n' "$passed"
