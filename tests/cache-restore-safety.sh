#!/bin/sh
# Test actual cache-restore entry points with isolated runtime paths and fault injection.
set -eu
worker="${1:-./podkop-guard}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
runtime_dir="$tmp/runtime"
state="$tmp/lkg"
mock="$tmp/bin"
mkdir -p "$mock"
export PG_RUNTIME="$runtime_dir/cache.db" PG_COPY_DONE="$tmp/copy-done"
export PG_REAL_CP="$(command -v cp)" PG_REAL_CHMOD="$(command -v chmod)"
export PG_REAL_MV="$(command -v mv)" PG_REAL_MKTEMP="$(command -v mktemp)"
export PG_REAL_LS="$(command -v ls)" PG_RUNTIME_DIR="$runtime_dir"
export PODKOP_GUARD_DIR="$state"
sed -e "s|^CACHE_RUNTIME=.*|CACHE_RUNTIME=\"$PG_RUNTIME\"|" \
    -e "s|^EXPECTED_CACHE_PATH=.*|EXPECTED_CACHE_PATH=\"$PG_RUNTIME\"|" "$worker" > "$tmp/worker"
grep -Fxq "CACHE_RUNTIME=\"$PG_RUNTIME\"" "$tmp/worker"
grep -Fxq "EXPECTED_CACHE_PATH=\"$PG_RUNTIME\"" "$tmp/worker"
cat > "$mock/uci" <<'SH'
#!/bin/sh
[ "$*" = '-q get podkop.settings.cache_path' ] || exit 9
[ "$PG_MODE" = custom ] || exit 1
printf '%s\n' "$PG_RUNTIME.custom"
SH
cat > "$mock/pidof" <<'SH'
#!/bin/sh
[ "$*" = sing-box ] || exit 9
[ "$PG_MODE" = running ] || { [ "$PG_MODE" = race ] && [ -f "$PG_COPY_DONE" ]; }
SH
cat > "$mock/cp" <<'SH'
#!/bin/sh
if [ "$PG_MODE" = partial ]; then
    printf partial > "$2"
    exit 1
fi
"$PG_REAL_CP" "$@" || exit 1
if [ "$PG_MODE" = race ]; then : > "$PG_COPY_DONE"; fi
SH
cat > "$mock/chmod" <<'SH'
#!/bin/sh
[ "$PG_MODE" != chmod_fail ] || exit 1
exec "$PG_REAL_CHMOD" "$@"
SH
cat > "$mock/mv" <<'SH'
#!/bin/sh
[ "$PG_MODE" != rename_fail ] || exit 1
exec "$PG_REAL_MV" "$@"
SH
cat > "$mock/mktemp" <<'SH'
#!/bin/sh
[ "$PG_MODE" != stage_fail ] || exit 1
exec "$PG_REAL_MKTEMP" "$@"
SH
cat > "$mock/ls" <<'SH'
#!/bin/sh
if [ "$*" = "-ldn $PG_RUNTIME_DIR" ]; then
    case "$PG_MODE" in
        owner_fail)
            # Simulate another numeric owner, not a different file mode.
            listing=$("$PG_REAL_LS" "$@") || exit 1
            printf '%s\n' "$listing" | awk -v uid="$(id -u)" '{$3=uid+1; print}'
            exit $? ;;
        inspect_fail) exit 7 ;;
    esac
fi
exec "$PG_REAL_LS" "$@"
SH
chmod +x "$mock/"*
passed=0
setup() {
    rm -rf "$runtime_dir" "$state"
    rm -f "$PG_COPY_DONE"
    mkdir -p "$runtime_dir" "$state"
    chmod 0755 "$runtime_dir"
    printf 'previous cache\n' > "$PG_RUNTIME"
    printf 'validated snapshot\n' > "$state/cache.db"
    printf 'unrelated\n' > "$tmp/other"
}
run_restore() {
    rc=0
    PATH="$mock:$PATH" PG_MODE="$1" sh "$tmp/worker" "$command" > "$tmp/out" 2>&1 || rc=$?
    for staged in "$runtime_dir"/.podkop-guard-cache.*; do
        [ ! -e "$staged" ] && [ ! -L "$staged" ] || exit 1
    done
}
ok() { passed=$((passed + 1)); printf 'PASS %s_%s\n' "$command" "$1"; }
assert_snapshot() { [ "$(cat "$state/cache.db")" = 'validated snapshot' ]; }
assert_restored() {
    [ "$rc" -eq 0 ] || { cat "$tmp/out"; exit 1; }
    cmp -s "$state/cache.db" "$PG_RUNTIME"
    [ "$(LC_ALL=C ls -ldn "$PG_RUNTIME" | awk 'NR==1 {print $1}')" = '-rw-------' ]
    assert_snapshot
}
assert_previous() {
    [ "$(cat "$PG_RUNTIME")" = 'previous cache' ]
    assert_snapshot
}
for command in boot-restore cache-restore; do
    setup; run_restore ok; assert_restored
    if grep -Fq 'LKG commit marker present' "$tmp/out"; then exit 1; fi
    ok replace
    setup; rm -f "$PG_RUNTIME"; run_restore ok; assert_restored; ok absent
    setup; rm -rf "$runtime_dir"; run_restore ok; assert_restored
    [ "$(LC_ALL=C ls -ldn "$runtime_dir" | awk 'NR==1 {print $1}')" = drwxr-xr-x ]
    ok parent_created
    setup; chmod 0700 "$runtime_dir"; run_restore ok; assert_restored
    [ "$(LC_ALL=C ls -ldn "$runtime_dir" | awk 'NR==1 {print $1}')" = drwx------ ]
    ok private_parent_preserved
    for mode in group_writable world_writable owner_fail inspect_fail; do
        setup
        case "$mode" in
            group_writable) chmod 0775 "$runtime_dir" ;;
            world_writable) chmod 0757 "$runtime_dir" ;;
        esac
        run_restore "$mode"
        [ "$rc" -ne 0 ]; grep -Fq 'unsafe runtime directory' "$tmp/out"
        assert_previous
        ok "parent_$mode"
    done
    setup; rm -rf "$runtime_dir"; printf 'not a directory\n' > "$runtime_dir"
    run_restore ok; [ "$rc" -ne 0 ]; grep -Fq 'unsafe runtime directory' "$tmp/out"
    [ "$(cat "$runtime_dir")" = 'not a directory' ]; assert_snapshot
    ok parent_regular_file
    for shape in symlink dangling; do
        setup; rm -rf "$runtime_dir" "$tmp/foreign"
        if [ "$shape" = symlink ]; then
            mkdir "$tmp/foreign"
            printf 'foreign cache\n' > "$tmp/foreign/cache.db"
        fi
        ln -s "$tmp/foreign" "$runtime_dir"
        run_restore ok; [ "$rc" -ne 0 ]; grep -Fq 'unsafe runtime directory' "$tmp/out"
        [ -L "$runtime_dir" ] && [ "$(readlink "$runtime_dir")" = "$tmp/foreign" ]
        if [ "$shape" = symlink ]; then
            [ "$(cat "$tmp/foreign/cache.db")" = 'foreign cache' ]
        else
            [ ! -e "$tmp/foreign" ]
        fi
        assert_snapshot; ok "parent_$shape"
    done
    for shape in directory file dangling; do
        setup
        marker="$state/.refresh-rollback"
        case "$shape" in
            directory) mkdir "$marker"; printf 'retained\n' > "$marker/keep" ;;
            file) printf 'retained\n' > "$marker" ;;
            dangling) ln -s "$tmp/no-marker-target" "$marker" ;;
        esac
        run_restore ok; assert_restored
        grep -Fq 'LKG commit marker present; generation may be inconsistent' "$tmp/out"
        case "$shape" in
            directory) [ "$(cat "$marker/keep")" = retained ] ;;
            file) [ "$(cat "$marker")" = retained ] ;;
            dangling) [ -L "$marker" ] && [ "$(readlink "$marker")" = "$tmp/no-marker-target" ] ;;
        esac
        ok "commit_marker_$shape"
    done
    for mode in partial chmod_fail rename_fail stage_fail race; do
        setup; run_restore "$mode"
        [ "$rc" -ne 0 ]
        grep -Fq 'cache restore failed:' "$tmp/out"
        assert_previous
        ok "$mode"
    done
    setup; rm -f "$PG_RUNTIME"; mkdir "$PG_RUNTIME"
    run_restore ok; [ "$rc" -ne 0 ]; [ -d "$PG_RUNTIME" ]
    assert_snapshot; ok directory
    setup; rm -f "$PG_RUNTIME"; ln -s "$tmp/other" "$PG_RUNTIME"
    run_restore ok; [ "$rc" -ne 0 ]; [ -L "$PG_RUNTIME" ]
    [ "$(cat "$tmp/other")" = unrelated ]; assert_snapshot; ok symlink
    setup; run_restore running
    if [ "$command" = boot-restore ]; then [ "$rc" -eq 0 ]; else [ "$rc" -ne 0 ]; fi
    grep -q 'sing-box.*running' "$tmp/out"
    assert_previous; ok running
    for mode in missing empty; do
        setup
        if [ "$mode" = missing ]; then rm -f "$state/cache.db"; else : > "$state/cache.db"; fi
        run_restore ok
        if [ "$command" = boot-restore ]; then [ "$rc" -eq 0 ]; else [ "$rc" -ne 0 ]; fi
        [ "$(cat "$PG_RUNTIME")" = 'previous cache' ]
        if [ "$mode" = missing ]; then [ ! -e "$state/cache.db" ]; else [ ! -s "$state/cache.db" ]; fi
        ok "$mode"
    done
    setup; rm -f "$PG_RUNTIME"; run_restore partial
    [ "$rc" -ne 0 ]; [ ! -e "$PG_RUNTIME" ]; assert_snapshot; ok partial_absent
done
command=boot-restore
setup; run_restore custom; [ "$rc" -eq 0 ]; assert_previous; ok custom_path
command=status
# Status is diagnostic only: no marker is not a proof of integrity.
for shape in absent directory file dangling; do
    setup
    marker="$state/.refresh-rollback"
    expected=present
    case "$shape" in
        absent) expected=absent ;;
        directory) mkdir "$marker"; printf 'retained\n' > "$marker/keep" ;;
        file) printf 'retained\n' > "$marker" ;;
        dangling) ln -s "$tmp/no-marker-target" "$marker" ;;
    esac
    run_restore ok; [ "$rc" -eq 0 ]; grep -Fxq "lkg_commit_marker=$expected" "$tmp/out"
    assert_previous
    case "$shape" in
        absent) [ ! -e "$marker" ] && [ ! -L "$marker" ] ;;
        directory) [ "$(cat "$marker/keep")" = retained ] ;;
        file) [ "$(cat "$marker")" = retained ] ;;
        dangling) [ -L "$marker" ] && [ "$(readlink "$marker")" = "$tmp/no-marker-target" ] ;;
    esac
    ok "commit_marker_$shape"
done
printf 'PASS: %s cache restore safety scenarios\n' "$passed"
