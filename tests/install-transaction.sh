#!/bin/sh
# Functional sandbox tests for the transactional OpenWrt installer.
# These tests never use /etc/init.d, actual opkg/apk, UCI or the network.
set -eu

installer="${1:-./install.sh}"
case "$installer" in /*) ;; *) installer="$(pwd)/${installer#./}" ;; esac
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM HUP
root="$tmp/root"
mock="$tmp/mock"
fixture="$tmp/fixture"
mkdir -p "$root" "$mock" "$fixture"

cat > "$mock/opkg" <<'SH'
#!/bin/sh
case "$1" in
    status)
        case "$2" in
            curl|jq)
                if [ "$2" = jq ] && [ "${MOCK_MISSING_JQ:-0}" = 1 ] &&
                   [ ! -f "$MOCK_PKG_DIR/jq" ]; then exit 1; fi
                printf 'Status: install user installed\n'
                exit 0 ;;
            luci-base|luci-app-commands)
                case "$2:${MOCK_LUCI:-0}" in
                    *:1|luci-base:2) printf 'Status: install user installed\n'; exit 0 ;;
                esac
                exit 1 ;;
        esac
        exit 1 ;;
    update) printf 'opkg update\n' >> "$MOCK_PKG_LOG"; exit 0 ;;
    install)
        printf 'opkg install %s\n' "$2" >> "$MOCK_PKG_LOG"
        [ "${MOCK_PKG_INSTALL_FAIL:-0}" = 0 ] || exit 7
        : > "$MOCK_PKG_DIR/$2"
        exit 0 ;;
    *) exit 9 ;;
esac
SH

cat > "$tmp/apk-stub" <<'SH'
#!/bin/sh
case "$1" in
    info)
        [ "$2" = -e ] || exit 9
        case "$3" in
            curl|jq)
                if [ "$3" = jq ] && [ "${MOCK_MISSING_JQ:-0}" = 1 ] &&
                   [ ! -f "$MOCK_PKG_DIR/jq" ]; then exit 1; fi
                exit 0 ;;
            luci-base|luci-app-commands) [ "${MOCK_LUCI:-0}" = 1 ]; exit $? ;;
        esac
        exit 1 ;;
    update) printf 'apk update\n' >> "$MOCK_PKG_LOG"; exit 0 ;;
    add)
        printf 'apk add %s\n' "$2" >> "$MOCK_PKG_LOG"
        : > "$MOCK_PKG_DIR/$2"
        exit 0 ;;
    *) exit 9 ;;
esac
SH

cat > "$mock/curl" <<'SH'
#!/bin/sh
# Require the exact production transport contract, including no redirect flag.
[ "$#" -eq 9 ] && [ "$1" = -q ] && [ "$2" = -fsS ] &&
    [ "$3" = --proto ] && [ "$4" = '=https' ] &&
    [ "$5" = -w ] && [ "$6" = '%{http_code}' ] &&
    [ "$7" = -o ] || exit 9
dst=$8
url=$9
printf '%s\n' "$url" >> "$MOCK_CURL_LOG"
case "$url" in
    "$PODKOP_GUARD_BASE_URL/podkop-guard.init")
        [ "${MOCK_DOWNLOAD_FAIL:-0}" = 0 ] || exit 22
        cp "$MOCK_FIXTURE/new_init" "$dst" || exit 9
        printf '%s' "${MOCK_HTTP_STATUS-200}"
        ;;
    "$PODKOP_GUARD_BASE_URL/podkop-guard")
        cp "$MOCK_FIXTURE/new_worker" "$dst" || exit 9
        printf '200'
        ;;
    *) exit 9 ;;
esac
SH

cat > "$mock/uci" <<'SH'
#!/bin/sh
# Model the UCI CLI contract: private savedir still reads shared deltas.
# Reject accidental shared set/commit/revert, even on failure paths.
case "$*" in
    'changes luci')
        printf 'changes:luci\n' >> "$MOCK_UCI_LOG"
        cat "$MOCK_LUCI_STATE/pending" || exit 7
        [ "${MOCK_LUCI_FAULT:-none}" != read_fail ] || exit 7
        [ ! -e "$MOCK_LUCI_STATE/read-fail" ] || exit 7
        exit 0 ;;
esac
[ "$1" = -t ] || exit 9
private="$2"
case "$private" in /tmp/podkop-guard.install.*/luci-delta) ;; *) exit 9 ;; esac
[ -d "$private" ] && [ ! -L "$private" ] || exit 9
printf '%s\n' "$private" > "$MOCK_LUCI_STATE/private-path"
shift 2
case "$1" in
    -q)
        [ "$2" = get ] || exit 9
        grep -F "$3=" "$MOCK_LUCI_STATE/committed" >/dev/null ;;
    set)
        printf 'set:%s\n' "$2" >> "$MOCK_UCI_LOG"
        printf '%s\n' "$2" >> "$private/luci" || exit 7
        # A failed write may have emitted a partial delta.
        case "${MOCK_LUCI_FAULT:-none}:$2" in
            set_fail:luci.podkop_guard_verify.name=*) exit 7 ;;
            pending_late:luci.podkop_guard_refresh.name=*)
                printf 'luci.other.option=late\n' > "$MOCK_LUCI_STATE/pending" ;;
            read_late:luci.podkop_guard_refresh.name=*)
                : > "$MOCK_LUCI_STATE/read-fail" ;;
        esac
        exit 0 ;;
    commit)
        [ "$2" = luci ] || exit 9
        printf 'commit:%s\n' "$2" >> "$MOCK_UCI_LOG"
        [ "${MOCK_LUCI_COMMIT_FAIL:-0}" = 0 ] || exit 7
        # Model the shared-delta merge: a missed dirty check would commit it.
        cat "$MOCK_LUCI_STATE/pending" "$private/luci" >> "$MOCK_LUCI_STATE/committed" || exit 7
        : > "$private/luci" ;;
    *) exit 9 ;;
esac
SH

cat > "$mock/ubus" <<'SH'
#!/bin/sh
[ "$*" = '-t 5 call service list {"name":"podkop-guard"}' ] || exit 9
fault=${MOCK_UBUS_FAULT:-none}
case "$fault" in
    after_stop:*)
        if [ -e "$MOCK_STATE/stopped" ]; then fault=${fault#after_stop:}; else fault=none; fi ;;
esac
case "$fault" in
    error) exit 7 ;;
    malformed) printf 'not json\n'; exit 0 ;;
    extra) printf '{}\n{}\n'; exit 0 ;;
    wrong_service) printf '{"other":{}}\n'; exit 0 ;;
    bad_instances) printf '{"podkop-guard":{"instances":[]}}\n'; exit 0 ;;
    bad_pid) printf '{"podkop-guard":{"instances":{"one":{"running":true,"pid":1}}}}\n'; exit 0 ;;
    bad_running) printf '{"podkop-guard":{"instances":{"one":{"running":"false"}}}}\n'; exit 0 ;;
    stopped_pid) printf '{"podkop-guard":{"instances":{"one":{"running":false,"pid":2}}}}\n'; exit 0 ;;
esac
if [ -e "$MOCK_STATE/running" ]; then
    pid=${MOCK_NATIVE_PID:-2147483647}
    if [ "${MOCK_PID_NEW_ONLY:-0}" = 1 ] && ! grep -Fxq 'start:new' "$MOCK_SERVICE_LOG"; then
        pid=2147483647
    fi
    printf '{"podkop-guard":{"instances":{"one":{"running":true,"pid":%s}}}}\n' "$pid"
elif [ -e "$MOCK_STATE/registered" ]; then
    printf '{"podkop-guard":{"instances":{"one":{"running":false}}}}\n'
elif [ -e "$MOCK_STATE/delayed" ]; then
    rm -f "$MOCK_STATE/delayed"
    printf '{"podkop-guard":{"instances":{"one":{"running":false}}}}\n'
else
    printf '{}\n'
fi
SH
export MOCK_REAL_SLEEP="$(command -v sleep)"
cat > "$mock/sleep" <<'SH'
#!/bin/sh
[ "${MOCK_FAST_SLEEP:-0}" != 1 ] || exit 0
exec "$MOCK_REAL_SLEEP" "$@"
SH

cat > "$mock/sing-box" <<'SH'
#!/bin/sh
exit 0
SH
cat > "$mock/podkop" <<'SH'
#!/bin/sh
exit 0
SH

cat > "$fixture/new_worker" <<'SH'
#!/bin/sh
# podkop-guard - persistent Last Known Good protection for Podkop/OpenWrt
VERSION="0.3.0-dev"
# fixture=new-worker
case "${1:-}" in
    status) printf 'new fixture is healthy\n' ;;
    *) exit 0 ;;
esac
SH
cat > "$fixture/old_worker" <<'SH'
#!/bin/sh
# podkop-guard - persistent Last Known Good protection for Podkop/OpenWrt
VERSION="0.2.4"
# fixture=old-worker
case "${1:-}" in
    status) printf 'old fixture is healthy\n' ;;
    *) exit 0 ;;
esac
SH

cat > "$fixture/old_init" <<'SH'
#!/bin/sh
MODE=old
case "${1:-}" in
    running) [ "${MOCK_INIT_RUNNING_ERROR:-none}" != "$MODE" ] && [ -f "$MOCK_STATE/running" ] ;;
    enabled) [ -f "$MOCK_STATE/enabled" ] ;;
    stop)
        printf 'stop:%s\n' "$MODE" >> "$MOCK_SERVICE_LOG"
        [ "${MOCK_INIT_FAIL_STOP:-none}" != "$MODE" ] || exit 7
        rm -f "$MOCK_STATE/running"
        : > "$MOCK_STATE/stopped"
        case "${MOCK_STOP_REGISTRATION:-none}" in
            "$MODE:delayed") : > "$MOCK_STATE/delayed" ;;
            "$MODE:stuck") : > "$MOCK_STATE/registered" ;;
        esac
        ;;
    start)
        printf 'start:%s\n' "$MODE" >> "$MOCK_SERVICE_LOG"
        [ "$MODE" != new ] || [ "${MOCK_INIT_FAIL_START_NEW:-0}" = 0 ] || exit 6
        rm -f "$MOCK_STATE/stopped" "$MOCK_STATE/registered"
        : > "$MOCK_STATE/running"
        ;;
    enable)
        printf 'enable:%s\n' "$MODE" >> "$MOCK_SERVICE_LOG"
        : > "$MOCK_STATE/enabled"
        ;;
    disable)
        printf 'disable:%s\n' "$MODE" >> "$MOCK_SERVICE_LOG"
        rm -f "$MOCK_STATE/enabled"
        ;;
    *) exit 9 ;;
esac
SH
sed 's/^MODE=old$/MODE=new/' "$fixture/old_init" > "$fixture/new_init"
# Fail only the targeted copy, or deliver a real TERM after the
# successful first rename. The installer itself has no new fault hooks.
export MOCK_REAL_CP="$(command -v cp)" MOCK_REAL_MV="$(command -v mv)"
cat > "$mock/cp" <<'SH'
#!/bin/sh
case "${MOCK_COPY_FAIL:-none}:$*" in
    stage:*"/etc/init.d/podkop-guard.stage."*)
        printf partial > "$2"
        exit 1 ;;
    restore:*"/usr/bin/podkop-guard.rollback."*)
        exit 1 ;;
esac
exec "$MOCK_REAL_CP" "$@"
SH
cat > "$mock/mv" <<'SH'
#!/bin/sh
"$MOCK_REAL_MV" "$@" || exit $?
if [ "${MOCK_INTERRUPT_AFTER_WORKER:-0}" = 1 ]; then
    case "$2" in
        "$PODKOP_GUARD_INSTALL_TEST_ROOT"/usr/bin/podkop-guard.stage.*)
            kill -TERM "$PPID" ;;
    esac
fi
SH
chmod +x "$mock"/* "$fixture"/* "$tmp/apk-stub"

export MOCK_FIXTURE="$fixture"
export MOCK_STATE="$tmp/state"
export MOCK_SERVICE_LOG="$tmp/service.log"
export MOCK_UCI_LOG="$tmp/uci.log"
export MOCK_LUCI_STATE="$tmp/luci-state"
export MOCK_PKG_LOG="$tmp/packages.log"
export MOCK_PKG_DIR="$tmp/pkg"
export MOCK_MISSING_JQ=0
export PODKOP_GUARD_INSTALL_TEST_ROOT="$root"
source_prefix="https://raw.githubusercontent.com/SVTagan/podkop-guard"
source_sha="3600cd9db7c94c173e7287886691b0bd4ff02c40"
pinned_source="$source_prefix/$source_sha"
export PODKOP_GUARD_BASE_URL="$pinned_source"
export MOCK_CURL_LOG="$tmp/curl.log"
export MOCK_INIT_FAIL_START_NEW=0 MOCK_DOWNLOAD_FAIL=0 MOCK_LUCI=0 MOCK_LUCI_COMMIT_FAIL=0
PATH="$mock:$PATH"
export PATH
passed=0
lifecycle_lock="$root/tmp/podkop-guard.lifecycle.lock"
update_lock="$root/tmp/podkop-guard-refresh.lock"
legacy_lock="$root/tmp/podkop-guard-update.lock"

setup() {
    old=$1 running=$2 enabled=$3
    rm -rf "$root" "$MOCK_STATE" "$MOCK_PKG_DIR"
    mkdir -p "$root/etc/init.d" "$root/usr/bin" "$root/tmp" "$MOCK_STATE" "$MOCK_PKG_DIR"
    : > "$MOCK_PKG_LOG"
    : > "$MOCK_CURL_LOG"
    printf 'DISTRIB_ID=OpenWrt\n' > "$root/etc/openwrt_release"
    printf '#!/bin/sh\nexit 0\n' > "$root/etc/init.d/podkop"
    chmod +x "$root/etc/init.d/podkop"
    : > "$MOCK_SERVICE_LOG"
    : > "$MOCK_UCI_LOG"
    rm -rf "$MOCK_LUCI_STATE"
    mkdir "$MOCK_LUCI_STATE"
    : > "$MOCK_LUCI_STATE/pending"
    printf 'luci.other.option=original\n' > "$MOCK_LUCI_STATE/committed"
    if [ "$old" = 1 ]; then
        mkdir -p "$root/etc/podkop-guard"
        printf 'known-good-lkg-marker\n' > "$root/etc/podkop-guard/lkg-untouched.txt"
        cp "$fixture/old_worker" "$root/usr/bin/podkop-guard"
        cp "$fixture/old_init" "$root/etc/init.d/podkop-guard"
        chmod +x "$root/usr/bin/podkop-guard" "$root/etc/init.d/podkop-guard"
    fi
    [ "$running" = 0 ] || : > "$MOCK_STATE/running"
    [ "$enabled" = 0 ] || : > "$MOCK_STATE/enabled"
}

run_install() {
    expect_unlock=0
    if [ ! -e "$lifecycle_lock" ] && [ ! -L "$lifecycle_lock" ]; then expect_unlock=1; fi
    set +e
    output=$(sh "$installer" 2>&1)
    result=$?
    set -e
    if [ "$expect_unlock" = 1 ]; then
        [ ! -e "$lifecycle_lock" ]
        [ ! -L "$lifecycle_lock" ]
    fi
}
assert_files() {
    marker=$1
    grep -q "fixture=$marker-worker" "$root/usr/bin/podkop-guard" || {
        printf 'FAIL: worker marker expected %s\n' "$marker" >&2; exit 1
    }
    grep -q "^MODE=$marker$" "$root/etc/init.d/podkop-guard" || {
        printf 'FAIL: init marker expected %s\n' "$marker" >&2; exit 1
    }
}
assert_state() {
    running=$1 enabled=$2
    if [ "$running" = 1 ]; then [ -f "$MOCK_STATE/running" ]; else [ ! -e "$MOCK_STATE/running" ]; fi
    if [ "$enabled" = 1 ]; then [ -f "$MOCK_STATE/enabled" ]; else [ ! -e "$MOCK_STATE/enabled" ]; fi
}
assert_lkg() {
    [ -r "$root/etc/podkop-guard/lkg-untouched.txt" ] &&
    [ "$(cat "$root/etc/podkop-guard/lkg-untouched.txt")" = 'known-good-lkg-marker' ]
}
assert_no_stage() {
    [ ! -e "$root/usr/bin/podkop-guard.stage" ]
    [ "$(find "$root" -name '*.stage.*' -o -name '*.rollback.*' | wc -l)" -eq 0 ]
}
ok() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }

# Existing objects (including a stale directory and dangling symlink)
# must never be removed or reclaimed by another install or preflight.
for shape in directory file symlink; do
    setup 1 1 1
    case "$shape" in
        directory) mkdir "$lifecycle_lock" ;;
        file) echo retained > "$lifecycle_lock" ;;
        symlink) ln -s "$root/nonexistent" "$lifecycle_lock" ;;
    esac
    for preflight in 0 1; do
        export PODKOP_GUARD_PREFLIGHT_ONLY="$preflight" MOCK_MISSING_JQ=1
        run_install
        [ "$result" -ne 0 ]
        printf '%s\n' "$output" | grep -Fq 'Guard maintenance lock unavailable'
        [ ! -s "$MOCK_PKG_LOG" ]
        [ ! -s "$MOCK_CURL_LOG" ]
        [ ! -s "$MOCK_UCI_LOG" ]
        [ ! -s "$MOCK_SERVICE_LOG" ]
        assert_files old
        assert_state 1 1
        assert_lkg
        assert_no_stage
        case "$shape" in
            directory) [ -d "$lifecycle_lock" ] && [ ! -L "$lifecycle_lock" ] || exit 1 ;;
            file) [ "$(cat "$lifecycle_lock")" = retained ] ;;
            symlink) [ -L "$lifecycle_lock" ] && [ "$(readlink "$lifecycle_lock")" = "$root/nonexistent" ] || exit 1 ;;
        esac
        ok "lifecycle_${shape}_preflight_$preflight"
    done
    export PODKOP_GUARD_PREFLIGHT_ONLY=0 MOCK_MISSING_JQ=0
done

# A real held refresh lease excludes installation and preflight before
# package queries with side effects, downloads, service or UCI writes.
for preflight in 0 1; do
    setup 1 1 1
    export PODKOP_GUARD_PREFLIGHT_ONLY="$preflight"
    mkdir -m 700 "$update_lock"
    (
        flock -n 6
        run_install
        [ "$result" -ne 0 ]
        printf '%s\n' "$output" | grep -Fq 'LKG refresh lease unavailable'
        [ ! -s "$MOCK_PKG_LOG" ] && [ ! -s "$MOCK_CURL_LOG" ]
        [ ! -s "$MOCK_SERVICE_LOG" ] && [ ! -s "$MOCK_UCI_LOG" ]
        assert_files old; assert_state 1 1; assert_lkg; assert_no_stage
    ) 6>>"$update_lock/lease"
    (flock -n 6) 6>>"$update_lock/lease"
    ok "install_busy_refresh_preflight_$preflight"
done
export PODKOP_GUARD_PREFLIGHT_ONLY=0
for shape in legacy root_mode lease_symlink; do
    setup 1 1 1
    case "$shape" in
        legacy) mkdir "$legacy_lock" ;;
        root_mode) mkdir -m 755 "$update_lock" ;;
        lease_symlink) mkdir -m 700 "$update_lock"; ln -s "$root/nonexistent" "$update_lock/lease" ;;
    esac
    run_install
    [ "$result" -ne 0 ]
    [ ! -s "$MOCK_PKG_LOG" ] && [ ! -s "$MOCK_CURL_LOG" ]
    [ ! -s "$MOCK_SERVICE_LOG" ] && [ ! -s "$MOCK_UCI_LOG" ]
    assert_files old; assert_state 1 1; assert_lkg; assert_no_stage
    ok "install_refuses_$shape"
done

# Invalid sources must fail before even attempting package installation,
# downloads or service/UCI changes. Test-root mode must not bypass the check.
for bad_source in '' "$source_prefix/main" "$source_prefix/v0.2.4" \
    "$source_prefix/3600cd9d" \
    "http://raw.githubusercontent.com/SVTagan/podkop-guard/$source_sha" \
    "https://fixtures.example.invalid/SVTagan/podkop-guard/$source_sha" \
    "https://raw.githubusercontent.com/other/podkop-guard/$source_sha" \
    "$pinned_source/" "$pinned_source?x=1" "$pinned_source#frag" \
    "$source_prefix/$(printf '%s' "$source_sha" | tr 'a-f' 'A-F')" \
    "$pinned_source/extra" "$(printf '%s\nx' "$pinned_source")" \
    "$source_prefix/$(printf '%s' "$source_sha" | sed 's/.$/g/')"; do
    setup 1 1 1
    export PODKOP_GUARD_BASE_URL="$bad_source" MOCK_MISSING_JQ=1
    run_install
    export PODKOP_GUARD_BASE_URL="$pinned_source" MOCK_MISSING_JQ=0
    [ "$result" -ne 0 ]
    case "$output" in *'Development source'*) ;; *) printf '%s\n' "$output" >&2; exit 1 ;; esac
    [ ! -s "$MOCK_PKG_LOG" ]
    [ ! -s "$MOCK_CURL_LOG" ]
    [ ! -s "$MOCK_SERVICE_LOG" ]
    [ ! -s "$MOCK_UCI_LOG" ]
    assert_files old
    assert_state 1 1
    assert_lkg
    assert_no_stage
    ok "invalid_source_refused_$passed"
done

# Even a valid-looking init body from a non-200 response is never installed.
for code in 301 302 307 308 204 000 ''; do
    setup 1 1 1
    export MOCK_HTTP_STATUS="$code"
    run_install
    unset MOCK_HTTP_STATUS
    [ "$result" -ne 0 ]
    case "$output" in *'Init download failed.'*) ;; *) printf '%s\n' "$output" >&2; exit 1 ;; esac
    [ "$(wc -l < "$MOCK_CURL_LOG")" -eq 2 ]
    [ ! -s "$MOCK_SERVICE_LOG" ]
    [ ! -s "$MOCK_UCI_LOG" ]
    assert_files old
    assert_state 1 1
    assert_lkg
    assert_no_stage
    ok "http_status_${code:-empty}_refused"
done

# Existing installations: all four running/autostart combinations.
for states in '0 0' '0 1' '1 0' '1 1'; do
    set -- $states
    setup 1 "$1" "$2"
    run_install
    [ "$result" -eq 0 ] || { printf '%s\n' "$output" >&2; exit 1; }
    assert_files new
    assert_state "$1" "$2"
    assert_lkg
    assert_no_stage
    ok "upgrade_running_${1}_enabled_${2}"
done

# First install must not start or enable LKG recovery without a snapshot.
setup 0 0 0
run_install
[ "$result" -eq 0 ] || { printf '%s\n' "$output" >&2; exit 1; }
assert_files new
assert_state 0 0
[ -d "$root/etc/podkop-guard" ]
ok 'first_install_inert'

# Atomic rollback on two partial install stages.
for stage in after_worker after_init after_start; do
    setup 1 1 1
    PODKOP_GUARD_TEST_FAILURE="$stage"
    export PODKOP_GUARD_TEST_FAILURE
    run_install
    unset PODKOP_GUARD_TEST_FAILURE
    [ "$result" -ne 0 ] || { printf 'FAIL injection %s unexpectedly succeeded\n' "$stage" >&2; exit 1; }
    assert_files old
    assert_state 1 1
    assert_lkg
    assert_no_stage
    ok "rollback_${stage}"
done

# New init can fail to restart the worker: restore the old copy and state.
setup 1 1 1
MOCK_INIT_FAIL_START_NEW=1
export MOCK_INIT_FAIL_START_NEW
run_install
MOCK_INIT_FAIL_START_NEW=0
export MOCK_INIT_FAIL_START_NEW
[ "$result" -ne 0 ]
assert_files old
assert_state 1 1
ok 'rollback_when_new_service_fails'

# Negative install/rollback safety. Verify actual preserved backups on
# incomplete rollback, not just error messages. Remove lab backups only.
export MOCK_INIT_FAIL_STOP=none MOCK_COPY_FAIL=none
export MOCK_PKG_INSTALL_FAIL=0 MOCK_INTERRUPT_AFTER_WORKER=0
check_retained_backups() {
    recovery_dir=$(printf '%s\n' "$output" |
        sed -n 's/^.*backups preserved at \(\/tmp\/podkop-guard\.install\.[A-Za-z0-9]*\)\.$/\1/p')
    case "$recovery_dir" in
        /tmp/podkop-guard.install.*) ;;
        *) printf '%s\n' "$output" >&2; exit 1 ;;
    esac
    [ -d "$recovery_dir" ]
    cmp "$fixture/old_worker" "$recovery_dir/worker.previous"
    cmp "$fixture/old_init" "$recovery_dir/init.previous"
    rm -rf "$recovery_dir"
}

setup 1 1 1
MOCK_INIT_FAIL_STOP=old
run_install
MOCK_INIT_FAIL_STOP=none
[ "$result" -ne 0 ]
assert_files old
assert_state 1 1
assert_lkg
assert_no_stage
[ "$(cat "$MOCK_SERVICE_LOG")" = "$(printf 'stop:old\nstop:old')" ]
printf '%s\n' "$output" | grep -Fq 'refusing to replace its files during rollback'
check_retained_backups
ok 'refused_stop_preserves_live_old_pair'

setup 1 1 1
MOCK_INIT_FAIL_STOP=new
export PODKOP_GUARD_TEST_FAILURE=after_start
run_install
unset PODKOP_GUARD_TEST_FAILURE
MOCK_INIT_FAIL_STOP=none
[ "$result" -ne 0 ]
assert_files new
assert_state 1 1
assert_lkg
assert_no_stage
! grep -q '^start:old$' "$MOCK_SERVICE_LOG" || exit 1
printf '%s\n' "$output" | grep -Fq 'refusing to replace its files during rollback'
check_retained_backups
ok 'rollback_refused_stop_preserves_live_new_pair'


# Native service queries must fail closed even if init "running" is false.
for fault in error malformed extra wrong_service bad_instances bad_pid bad_running stopped_pid; do
    setup 1 1 1
    export MOCK_UBUS_FAULT="$fault"
    run_install
    unset MOCK_UBUS_FAULT
    [ "$result" -ne 0 ]
    assert_files old; assert_state 1 1; assert_lkg; assert_no_stage
    [ ! -s "$MOCK_SERVICE_LOG" ]
    ok "native_snapshot_refused_$fault"
done

setup 1 1 1
export MOCK_INIT_RUNNING_ERROR=old
run_install
unset MOCK_INIT_RUNNING_ERROR
[ "$result" -eq 0 ]
assert_files new; assert_state 1 1; assert_lkg; assert_no_stage
ok 'native_running_state_preserved_despite_init_error'

setup 1 1 1
export MOCK_STOP_REGISTRATION=old:delayed MOCK_FAST_SLEEP=1
run_install
unset MOCK_STOP_REGISTRATION MOCK_FAST_SLEEP
[ "$result" -eq 0 ]
assert_files new; assert_state 1 1; assert_lkg; assert_no_stage
[ ! -e "$MOCK_STATE/delayed" ]
ok 'delayed_registration_disappears_before_upgrade'

for fault in error malformed; do
    setup 1 1 1
    export MOCK_UBUS_FAULT="after_stop:$fault"
    run_install
    unset MOCK_UBUS_FAULT
    [ "$result" -ne 0 ]
    assert_files old; assert_state 0 1; assert_lkg; assert_no_stage
    check_retained_backups
    ok "unknown_after_stop_refuses_update_and_rollback_$fault"
done

for mode in old new; do
    setup 1 1 1
    export MOCK_STOP_REGISTRATION="$mode:stuck" MOCK_FAST_SLEEP=1
    if [ "$mode" = new ]; then export PODKOP_GUARD_TEST_FAILURE=after_start; fi
    run_install
    unset MOCK_STOP_REGISTRATION MOCK_FAST_SLEEP PODKOP_GUARD_TEST_FAILURE
    [ "$result" -ne 0 ]
    assert_files "$mode"; assert_state 0 1; assert_lkg; assert_no_stage
    [ -e "$MOCK_STATE/registered" ]
    check_retained_backups
    ok "registered_after_stop_refuses_$mode"
done

# An actual harmless child remains alive after the registration disappears.
# Evidence from the initial stop must survive the EXIT rollback retry.
for mode in old new; do
    setup 1 1 1
    "$MOCK_REAL_SLEEP" 120 >/dev/null 2>&1 &
    child=$!
    export MOCK_NATIVE_PID="$child" MOCK_FAST_SLEEP=1
    if [ "$mode" = new ]; then
        export MOCK_PID_NEW_ONLY=1 PODKOP_GUARD_TEST_FAILURE=after_start
    fi
    run_install
    kill "$child" 2>/dev/null || :
    wait "$child" 2>/dev/null || :
    unset MOCK_NATIVE_PID MOCK_FAST_SLEEP MOCK_PID_NEW_ONLY PODKOP_GUARD_TEST_FAILURE
    [ "$result" -ne 0 ]
    assert_files "$mode"; assert_state 0 1; assert_lkg; assert_no_stage
    check_retained_backups
    ok "unregistered_live_pid_refuses_$mode"
done

setup 0 0 0
: > "$MOCK_STATE/registered"
run_install
[ "$result" -ne 0 ]
[ ! -e "$root/usr/bin/podkop-guard" ] && [ ! -e "$root/etc/init.d/podkop-guard" ]
[ ! -s "$MOCK_SERVICE_LOG" ]
assert_no_stage
ok 'registered_without_init_refuses_first_install'

setup 1 1 1
MOCK_COPY_FAIL=restore
export PODKOP_GUARD_TEST_FAILURE=after_start
run_install
unset PODKOP_GUARD_TEST_FAILURE
MOCK_COPY_FAIL=none
[ "$result" -ne 0 ]
grep -q 'fixture=new-worker' "$root/usr/bin/podkop-guard"
grep -q '^MODE=old$' "$root/etc/init.d/podkop-guard"
assert_state 0 0
assert_lkg
assert_no_stage
! grep -q '^start:old$' "$MOCK_SERVICE_LOG" || exit 1
printf '%s\n' "$output" | grep -Fq 'refusing to restart Guard'
check_retained_backups
ok 'incomplete_restore_never_starts_mixed_pair'

setup 1 1 1
MOCK_COPY_FAIL=stage
run_install
MOCK_COPY_FAIL=none
[ "$result" -ne 0 ]
assert_files old
assert_state 1 1
assert_lkg
assert_no_stage
[ ! -s "$MOCK_SERVICE_LOG" ]
printf '%s\n' "$output" | grep -Fq 'Cannot stage init on target overlay'
ok 'partial_stage_write_leaves_old_service_untouched'

setup 1 1 1
MOCK_MISSING_JQ=1
MOCK_PKG_INSTALL_FAIL=1
run_install
MOCK_MISSING_JQ=0
MOCK_PKG_INSTALL_FAIL=0
[ "$result" -ne 0 ]
assert_files old
assert_state 1 1
assert_lkg
assert_no_stage
[ ! -s "$MOCK_SERVICE_LOG" ]
grep -Fxq 'opkg install jq' "$MOCK_PKG_LOG"
printf '%s\n' "$output" | grep -Fq 'jq installation failed'
ok 'dependency_install_failure_leaves_old_service_untouched'

setup 1 1 1
MOCK_INTERRUPT_AFTER_WORKER=1
run_install
MOCK_INTERRUPT_AFTER_WORKER=0
[ "$result" -eq 143 ]
assert_files old
assert_state 1 1
assert_lkg
assert_no_stage
printf '%s\n' "$output" | grep -Fq 'Original Guard files and service state restored'
ok 'real_term_after_worker_rename_rolls_back'

# Never disturb a functioning old instance on failed download.
setup 1 1 1
MOCK_DOWNLOAD_FAIL=1
export MOCK_DOWNLOAD_FAIL
run_install
MOCK_DOWNLOAD_FAIL=0
export MOCK_DOWNLOAD_FAIL
[ "$result" -ne 0 ]
assert_files old
assert_state 1 1
[ ! -s "$MOCK_SERVICE_LOG" ]
ok 'download_failure_is_preflight_only'

# Refuse a partial old installation without destroying the remaining file.
setup 1 1 1
rm -f "$root/usr/bin/podkop-guard"
run_install
[ "$result" -ne 0 ]
[ -e "$root/etc/init.d/podkop-guard" ]
[ -f "$MOCK_STATE/running" ]
ok 'partial_installation_refused'

# A failing optional LuCI operation must not roll back committed core files.
setup 1 1 1
MOCK_LUCI=1
MOCK_LUCI_COMMIT_FAIL=1
export MOCK_LUCI MOCK_LUCI_COMMIT_FAIL
run_install
MOCK_LUCI=0
MOCK_LUCI_COMMIT_FAIL=0
export MOCK_LUCI MOCK_LUCI_COMMIT_FAIL
[ "$result" -eq 0 ]
assert_files new
assert_state 1 1
# Verify the previous failure case actually reached commit and that the
# private staging tree, not the shared package, was discarded.
grep -Fxq 'commit:luci' "$MOCK_UCI_LOG"
[ "$(cat "$MOCK_LUCI_STATE/committed")" = 'luci.other.option=original' ]
[ ! -s "$MOCK_LUCI_STATE/pending" ]
[ -s "$MOCK_LUCI_STATE/private-path" ]
[ ! -e "$(cat "$MOCK_LUCI_STATE/private-path")" ]
ok 'luci_optional_failure_does_not_rollback'

# B6.5d: check actual installer decisions, original committed state,
# shared pending bytes and private staging cleanup.
export MOCK_LUCI=1 MOCK_LUCI_FAULT=none
assert_luci_core() {
    [ "$result" -eq 0 ] || { printf '%s\n' "$output" >&2; exit 1; }
    assert_files new; assert_state 1 1; assert_lkg; assert_no_stage
    if [ -f "$MOCK_LUCI_STATE/private-path" ]; then
        [ ! -e "$(cat "$MOCK_LUCI_STATE/private-path")" ]
    fi
}
for mode in pending_initial read_fail set_fail pending_late read_late; do
    setup 1 1 1
    MOCK_LUCI_FAULT="$mode"
    case "$mode" in
        pending_initial) printf 'luci.other.option=pending\n' > "$MOCK_LUCI_STATE/pending" ;;
    esac
    run_install
    assert_luci_core
    [ "$(cat "$MOCK_LUCI_STATE/committed")" = 'luci.other.option=original' ]
    ! grep -Fxq 'commit:luci' "$MOCK_UCI_LOG" || exit 1
    case "$mode" in
        pending_initial|read_fail)
            ! grep -q '^set:' "$MOCK_UCI_LOG" || exit 1
            [ ! -e "$MOCK_LUCI_STATE/private-path" ] ;;
        *) [ -s "$MOCK_LUCI_STATE/private-path" ] ;;
    esac
    case "$mode" in
        pending_initial) [ "$(cat "$MOCK_LUCI_STATE/pending")" = 'luci.other.option=pending' ] ;;
        pending_late) [ "$(cat "$MOCK_LUCI_STATE/pending")" = 'luci.other.option=late' ] ;;
        *) [ ! -s "$MOCK_LUCI_STATE/pending" ] ;;
    esac
    printf '%s\n' "$output" | grep -Fq 'LuCI integration: unavailable'
    ok "luci_$mode"
done

setup 1 1 1
MOCK_LUCI_FAULT=none
MOCK_LUCI=2
printf 'luci.other.option=pending\n' > "$MOCK_LUCI_STATE/pending"
run_install
assert_luci_core
[ ! -s "$MOCK_PKG_LOG" ]
[ "$(cat "$MOCK_LUCI_STATE/pending")" = 'luci.other.option=pending' ]
[ "$(cat "$MOCK_LUCI_STATE/committed")" = 'luci.other.option=original' ]
! grep -q '^set:\|^commit:' "$MOCK_UCI_LOG" || exit 1
ok luci_pending_defers_optional_package

setup 1 1 1
MOCK_LUCI=1
printf 'luci.podkop_guard_status.description=custom description\n' >> "$MOCK_LUCI_STATE/committed"
run_install
assert_luci_core
[ ! -s "$MOCK_LUCI_STATE/pending" ]
[ "$(grep -c '^commit:luci$' "$MOCK_UCI_LOG")" -eq 1 ]
[ "$(grep -c '^changes:luci$' "$MOCK_UCI_LOG")" -eq 2 ]
grep -Fxq 'luci.other.option=original' "$MOCK_LUCI_STATE/committed"
[ "$(grep -c '^luci.podkop_guard_status.description=' "$MOCK_LUCI_STATE/committed")" -eq 1 ]
grep -Fxq 'luci.podkop_guard_status.description=custom description' "$MOCK_LUCI_STATE/committed"
for section in status verify test refresh; do
    grep -Fxq "luci.podkop_guard_$section=command" "$MOCK_LUCI_STATE/committed"
    grep -Fxq "luci.podkop_guard_$section.public=0" "$MOCK_LUCI_STATE/committed"
    grep -Fxq "luci.podkop_guard_$section.param=0" "$MOCK_LUCI_STATE/committed"
done
printf '%s\n' "$output" | grep -Fq 'Configured LuCI Custom Commands'
ok luci_clean_commit_preserves_description
MOCK_LUCI=0

# Controlled upgrades must be able to leave every LuCI command and
# the optional luci-app-commands package entirely untouched.
setup 1 1 1
MOCK_LUCI=1
PODKOP_GUARD_SKIP_LUCI=1
export MOCK_LUCI PODKOP_GUARD_SKIP_LUCI
run_install
[ "$result" -eq 0 ] || { printf '%s\n' "$output" >&2; exit 1; }
assert_files new
assert_state 1 1
assert_lkg
[ ! -s "$MOCK_UCI_LOG" ]
if grep -q 'luci-app-commands' "$MOCK_PKG_LOG"; then
    echo 'FAIL: skip_luci triggered package-manager operation' >&2
    exit 1
fi
MOCK_LUCI=0
PODKOP_GUARD_SKIP_LUCI=0
export MOCK_LUCI PODKOP_GUARD_SKIP_LUCI
ok 'skip_luci_no_uci_or_optional_package_mutations'

# Before touching a running worker, wrong version must fail preflight.
setup 1 1 1
cp "$fixture/new_worker" "$tmp/good-worker"
sed 's/VERSION="0.3.0-dev"/VERSION="0.9.9"/' "$tmp/good-worker" > "$fixture/new_worker"
run_install
[ "$result" -ne 0 ]
assert_files old
assert_state 1 1
assert_lkg
[ ! -s "$MOCK_SERVICE_LOG" ]
cp "$tmp/good-worker" "$fixture/new_worker"
ok 'worker_version_mismatch_refused'

# Invalid shell syntax in a downloaded candidate is also a preflight failure.
setup 1 1 1
printf "\nif [ then\n" >> "$fixture/new_worker"
run_install
[ "$result" -ne 0 ]
assert_files old
assert_state 1 1
assert_lkg
[ ! -s "$MOCK_SERVICE_LOG" ]
cp "$tmp/good-worker" "$fixture/new_worker"
ok 'downloaded_script_syntax_invalid'

# The first-install rollback removes its partial worker+init instead of
# leaving a half-working, auto-enabled service.
setup 0 0 0
PODKOP_GUARD_TEST_FAILURE=after_worker
export PODKOP_GUARD_TEST_FAILURE
run_install
unset PODKOP_GUARD_TEST_FAILURE
[ "$result" -ne 0 ]
[ ! -e "$root/usr/bin/podkop-guard" ]
[ ! -e "$root/etc/init.d/podkop-guard" ]
assert_state 0 0
assert_no_stage
ok 'first_install_atomic_rollback'

# Ensure opkg was really selected in the tests above.
setup 1 1 1
run_install
[ "$result" -eq 0 ]
case "$output" in
    *'Detected package manager: opkg'*) ;;
    *) echo 'FAIL: opkg not selected' >&2; exit 1 ;;
esac
ok 'opkg_package_manager'

# If jq is missing, use opkg install and verify it became available.
setup 1 1 1
MOCK_MISSING_JQ=1
export MOCK_MISSING_JQ
run_install
[ "$result" -eq 0 ]
[ -f "$MOCK_PKG_DIR/jq" ]
grep -q '^opkg install jq$' "$MOCK_PKG_LOG"
assert_files new
assert_state 1 1
MOCK_MISSING_JQ=0
export MOCK_MISSING_JQ
ok 'opkg_missing_jq_install'

# Enable the apk fixture only for 25.12-style scenarios.
cp "$tmp/apk-stub" "$mock/apk"
setup 1 1 1
run_install
[ "$result" -eq 0 ]
case "$output" in
    *'Detected package manager: apk'*) ;;
    *) echo 'FAIL: apk not selected' >&2; exit 1 ;;
esac
assert_files new
assert_state 1 1
ok 'apk_package_manager'

setup 1 1 1
MOCK_MISSING_JQ=1
export MOCK_MISSING_JQ
run_install
[ "$result" -eq 0 ]
[ -f "$MOCK_PKG_DIR/jq" ]
grep -q '^apk add jq$' "$MOCK_PKG_LOG"
assert_files new
assert_state 1 1
MOCK_MISSING_JQ=0
export MOCK_MISSING_JQ
ok 'apk_missing_jq_install'

# Non-mutating audit mode must inspect both files and service flags without
# stopping the worker, updating packages, writing LuCI or touching LKG.
setup 1 1 1
PODKOP_GUARD_PREFLIGHT_ONLY=1
export PODKOP_GUARD_PREFLIGHT_ONLY
run_install
[ "$result" -eq 0 ] || { printf '%s\n' "$output" >&2; exit 1; }
case "$output" in
    *'PREFLIGHT_PASS pkg_manager=apk version=0.3.0-dev existing=1 running=1 enabled=1'*) ;;
    *) printf 'FAIL: preflight output:\n%s\n' "$output" >&2; exit 1 ;;
esac
assert_files old
assert_state 1 1
assert_lkg
assert_no_stage
[ ! -s "$MOCK_SERVICE_LOG" ] && [ ! -s "$MOCK_UCI_LOG" ] && [ ! -s "$MOCK_PKG_LOG" ] ||
  { echo 'FAIL: preflight mutated service, UCI or package manager' >&2; exit 1; }
ok 'apk_preflight_existing_no_writes'

setup 0 0 0
run_install
[ "$result" -eq 0 ] || { printf '%s\n' "$output" >&2; exit 1; }
[ ! -e "$root/usr/bin/podkop-guard" ]
[ ! -e "$root/etc/init.d/podkop-guard" ]
[ ! -d "$root/etc/podkop-guard" ]
[ ! -s "$MOCK_SERVICE_LOG" ] && [ ! -s "$MOCK_UCI_LOG" ] && [ ! -s "$MOCK_PKG_LOG" ]
ok 'apk_preflight_first_install_no_writes'

setup 1 1 1
MOCK_DOWNLOAD_FAIL=1
export MOCK_DOWNLOAD_FAIL
run_install
MOCK_DOWNLOAD_FAIL=0
export MOCK_DOWNLOAD_FAIL
[ "$result" -ne 0 ]
assert_files old
assert_state 1 1
assert_lkg
[ ! -s "$MOCK_SERVICE_LOG" ] && [ ! -s "$MOCK_UCI_LOG" ] && [ ! -s "$MOCK_PKG_LOG" ]
ok 'preflight_failed_download_no_mutations'

setup 1 1 1
MOCK_MISSING_JQ=1
export MOCK_MISSING_JQ
run_install
MOCK_MISSING_JQ=0
export MOCK_MISSING_JQ
[ "$result" -ne 0 ]
assert_files old
assert_state 1 1
[ ! -s "$MOCK_SERVICE_LOG" ] && [ ! -s "$MOCK_UCI_LOG" ] && [ ! -s "$MOCK_PKG_LOG" ]
ok 'preflight_missing_jq_no_install'

PODKOP_GUARD_PREFLIGHT_ONLY=0
export PODKOP_GUARD_PREFLIGHT_ONLY

printf 'PASS: %s installer scenarios\n' "$passed"
