#!/bin/sh
# Mock rc.common/procd/UCI; verify independent automatic LKG/Watchdog switches.
set -eu
init="${1:-./podkop-guard.init}"
case "$init" in /*) ;; *) init="$(pwd)/${init#./}" ;; esac
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
mkdir -p "$tmp/bin"

cat > "$tmp/prog" <<'SH'
#!/bin/sh
[ "$1" = boot-restore ] || exit 9
printf 'boot-restore\n' >> "$WATCH_INIT_LOG"
exit 0
SH

cat > "$tmp/bin/uci" <<'SH'
#!/bin/sh
[ "$1 $2" = '-q get' ] || exit 9
case "$3" in
    podkop_guard.settings.watchdog_enabled) value=$WATCH_INIT_ENABLED ;;
    podkop_guard.settings.lkg_enabled) value=$WATCH_INIT_LKG ;;
    *) exit 9 ;;
esac
case "$value" in
    missing) exit 1 ;;
    failed_one) printf '1\n'; exit 1 ;;
    *) printf '%s\n' "$value" ;;
esac
SH
chmod +x "$tmp/prog" "$tmp/bin/uci"

sed "s|^PROG=\"/usr/bin/podkop-guard\"|PROG=\"$tmp/prog\"|" "$init" > "$tmp/init"

procd_open_instance() { printf 'open:%s\n' "${1:-unnamed}" >> "$WATCH_INIT_LOG"; }
procd_close_instance() { printf 'close\n' >> "$WATCH_INIT_LOG"; }
procd_set_param() { printf '%s\n' "param:$*" >> "$WATCH_INIT_LOG"; }
logger() { printf '%s\n' "log:$*" >> "$WATCH_INIT_LOG"; }
export PATH="$tmp/bin:$PATH"

# Sourcing does not run the init script; functions above isolate procd.
. "$tmp/init"
WATCH_INIT_LOG="$tmp/log"
export WATCH_INIT_LOG
export WATCH_INIT_ENABLED WATCH_INIT_LKG
check_case() {
    local name="$1" lkg="$2" watch="$3" expect_lkg="$4" expect_watch="$5" expect_log="$6"
    WATCH_INIT_LKG=$lkg
    WATCH_INIT_ENABLED=$watch
    : > "$WATCH_INIT_LOG"
    start_service
    [ "$(grep -c '^boot-restore$' "$WATCH_INIT_LOG" || :)" -eq "$expect_lkg" ]
    [ "$(grep -c '^open:unnamed$' "$WATCH_INIT_LOG" || :)" -eq "$expect_lkg" ]
    [ "$(grep -c '^param:command .* daemon$' "$WATCH_INIT_LOG" || :)" -eq "$expect_lkg" ]
    [ "$(grep -c '^open:watchdog$' "$WATCH_INIT_LOG" || :)" -eq "$expect_watch" ]
    [ "$(grep -c '^param:command .* watchdog-observe$' "$WATCH_INIT_LOG" || :)" -eq "$expect_watch" ]
    [ "$(grep -c '^close$' "$WATCH_INIT_LOG" || :)" -eq "$((expect_lkg + expect_watch))" ]
    [ "$(grep -c '^log:' "$WATCH_INIT_LOG" || :)" -eq "$expect_log" ]
    if [ "$expect_watch" -eq 1 ]; then
        grep -Fxq 'param:term_timeout 30' "$WATCH_INIT_LOG"
        grep -Fxq 'param:stdout 1' "$WATCH_INIT_LOG"
    fi
    if [ "$expect_lkg" -eq 1 ]; then
        grep -Fxq 'param:term_timeout 70' "$WATCH_INIT_LOG"
    fi
    printf 'PASS %s\n' "$name"
}
check_case missing_defaults missing missing 1 0 0
echo 'PASS: disabled default preserves original LKG worker'
check_case lkg_only 1 0 1 0 0
check_case both_on 1 1 1 1 0
echo 'PASS: opt-in creates isolated observe-only procd instance'
check_case watchdog_only 0 1 0 1 0
check_case both_off 0 0 0 0 0
check_case invalid_lkg true 1 0 1 1
check_case invalid_watch 1 true 1 0 0
check_case failed_watch_read 1 failed_one 1 0 0
check_case missing_lkg_opt_in missing 1 1 1 0
echo 'PASS: 9 independent automatic-feature init cases'
