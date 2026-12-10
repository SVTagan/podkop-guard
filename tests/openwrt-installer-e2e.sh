#!/bin/sh
# Executed only inside a disposable x86_64 OpenWrt QEMU VM.
# Real opkg/apk and procd, real installer, genuine candidate init. Podkop and worker
# are harmless local fixtures. NEVER run on a production router.
set -eu
. /mnt/pg-bundle/openwrt-vm-common.sh
[ -r /mnt/pg-bundle/install.sh ]
[ -r /mnt/pg-bundle/podkop-guard.init ]
test ! -e /etc/init.d/podkop-guard
test ! -e /usr/bin/podkop-guard

# Stock x86 image has its only NIC configured as LAN without a route.
# This is disposable QEMU user-mode NAT, never a user-router change.
guest_if=br-lan
ip link show "$guest_if" >/dev/null 2>&1 || guest_if=eth0
ip link set "$guest_if" up
ip addr add 10.0.2.15/24 dev "$guest_if" 2>/dev/null || true
ip route replace default via 10.0.2.2 dev "$guest_if"
mkdir -p /tmp/resolv.conf.d
printf 'nameserver 10.0.2.3\n' > /tmp/resolv.conf
printf 'nameserver 10.0.2.3\n' > /tmp/resolv.conf.d/resolv.conf.auto
echo "VM_NAT_READY interface=$guest_if"

# Provision real tools before installer verification (jq parses real procd replies).
vm_pkg_update >/tmp/pg-installer-deps.log 2>&1 || {
    echo "FAIL: $PG_VM_PKG update inside QEMU" >&2
    cat /tmp/pg-installer-deps.log >&2
    exit 1
}
vm_pkg_install curl jq sing-box uhttpd >>/tmp/pg-installer-deps.log 2>&1 || {
    echo 'FAIL: installing real VM-only tools' >&2
    cat /tmp/pg-installer-deps.log >&2
    exit 1
}
vm_pkg_installed jq
command -v jq >/dev/null
mkdir -p /tmp/pg-e2e/bin /tmp/pg-e2e/fixture /etc/podkop-guard
printf 'unchanged-LKG' > /etc/podkop-guard/lkg-marker
cat > /etc/init.d/podkop <<'SH'
#!/bin/sh
exit 0
SH
chmod 0755 /etc/init.d/podkop

# All required packages are now genuinely installed. Keep the fixture
# package manager's write refusal and optional LuCI presence substitution.
cat > "/tmp/pg-e2e/bin/$PG_VM_PKG" <<'SH'
#!/bin/sh
case "$PG_VM_PKG:$1" in
    apk:info)
        if [ "$2" = -e ]; then
            case "$3" in
                curl|jq) printf '%s\n' "$3"; exit 0 ;;
                luci-base|luci-app-commands) [ "${PG_LUCI_FIXTURE:-0}" != 1 ] || exit 0 ;;
            esac
        fi ;;
    opkg:status)
        case "$2" in
            curl|jq) printf 'Package: %s\nStatus: install ok installed\n' "$2"; exit 0 ;;
            luci-base|luci-app-commands)
                if [ "${PG_LUCI_FIXTURE:-0}" = 1 ]; then
                    printf 'Package: %s\nStatus: install ok installed\n' "$2"; exit 0
                fi ;;
        esac ;;
    *:add|*:install|*:update)
        echo 'UNEXPECTED package write in isolated test' >&2; exit 25 ;;
esac
exec "$PG_VM_REAL_PKG" "$@"
SH
cat > /tmp/pg-e2e/bin/curl <<'SH'
#!/bin/sh
# Require the exact production transport contract, including no redirect flag.
[ "$#" -eq 9 ] && [ "$1" = -q ] && [ "$2" = -fsS ] &&
    [ "$3" = --proto ] && [ "$4" = '=https' ] &&
    [ "$5" = -w ] && [ "$6" = '%{http_code}' ] &&
    [ "$7" = -o ] || exit 9
dst=$8
url=$9
case "$url" in
    "$PODKOP_GUARD_BASE_URL/podkop-guard")
        if [ "${PG_LOCK_TEST_PAUSE:-0}" = 1 ]; then
            : > /tmp/pg-e2e/lock-ready
            i=0
            while [ ! -e /tmp/pg-e2e/lock-release ]; do
                [ "$i" -lt 20 ] || exit 20
                sleep 1
                i=$((i + 1))
            done
        fi
        cp /tmp/pg-e2e/fixture/new-worker "$dst" || exit 20
        printf '200' ;;
    "$PODKOP_GUARD_BASE_URL/podkop-guard.init")
        cp /mnt/pg-bundle/podkop-guard.init "$dst" || exit 20
        printf '%s' "${MOCK_HTTP_STATUS-200}" ;;
    *) echo "unexpected mocked URL: $url" >&2; exit 20 ;;
esac
SH
cat > /tmp/pg-e2e/bin/podkop <<'SH'
#!/bin/sh
exit 0
SH
cat > /tmp/pg-e2e/bin/sing-box <<'SH'
#!/bin/sh
exit 0
SH
chmod +x /tmp/pg-e2e/bin/*
export PATH="/tmp/pg-e2e/bin:$PATH"
export PODKOP_GUARD_BASE_URL=https://raw.githubusercontent.com/SVTagan/podkop-guard/3600cd9db7c94c173e7287886691b0bd4ff02c40
export PODKOP_GUARD_INSTALL_TEST_ROOT=/

cat > /tmp/pg-e2e/fixture/old-worker <<'SH'
#!/bin/sh
# podkop-guard - persistent Last Known Good protection for Podkop/OpenWrt
VERSION="0.2.4"
# PG_E2E_OLD_WORKER
case "${1:-}" in
    boot-restore) exit 0 ;;
    daemon|watchdog-observe)
        while :; do sleep 30; done ;;
    status) echo "VM fixture: old worker" ;;
    *) exit 0 ;;
esac
SH
cat > /tmp/pg-e2e/fixture/new-worker <<'SH'
#!/bin/sh
# podkop-guard - persistent Last Known Good protection for Podkop/OpenWrt
VERSION="0.3.0-dev"
# PG_E2E_NEW_WORKER
case "${1:-}" in
    boot-restore) printf 'boot-restore\n' >> /tmp/pg-e2e/boot.log; exit 0 ;;
    daemon|watchdog-observe)
        while :; do sleep 30; done ;;
    status) echo "VM fixture: new worker" ;;
    *) exit 0 ;;
esac
SH
cat > /tmp/pg-e2e/fixture/old-init <<'SH'
#!/bin/sh /etc/rc.common
# PG_E2E_OLD_INIT
START=98
USE_PROCD=1
start_service() {
    procd_open_instance
    procd_set_param command /usr/bin/podkop-guard daemon
    procd_set_param respawn 3600 5 5
    procd_close_instance
}
SH
cp /tmp/pg-e2e/fixture/old-worker /usr/bin/podkop-guard
cp /tmp/pg-e2e/fixture/old-init /etc/init.d/podkop-guard
chmod 0755 /usr/bin/podkop-guard /etc/init.d/podkop-guard

assert_old() {
    grep -q PG_E2E_OLD_WORKER /usr/bin/podkop-guard
    grep -q PG_E2E_OLD_INIT /etc/init.d/podkop-guard
    /etc/init.d/podkop-guard enabled
    /etc/init.d/podkop-guard running
    [ "$(cat /etc/podkop-guard/lkg-marker)" = unchanged-LKG ]
}
assert_new() {
    grep -q PG_E2E_NEW_WORKER /usr/bin/podkop-guard
    grep -q 'procd_open_instance watchdog' /etc/init.d/podkop-guard
    /etc/init.d/podkop-guard enabled
    /etc/init.d/podkop-guard running
    [ "$(cat /etc/podkop-guard/lkg-marker)" = unchanged-LKG ]
}

# Real /etc/rc.common, real ubus & procd, no mocked service commands.
/etc/init.d/podkop-guard enable
/etc/init.d/podkop-guard start
assert_old
ubus call service list '{"name":"podkop-guard"}' | grep -q '"instance1"'
echo PASS_VM_OLD_PROCD

# Real procd fixture: a malformed snapshot must leave the live pair untouched.
PG_REAL_UBUS=$(command -v ubus)
export PG_REAL_UBUS
cat > /tmp/pg-e2e/bin/ubus <<'SH'
#!/bin/sh
if [ "$*" = '-t 5 call service list {"name":"podkop-guard"}' ]; then
    printf 'invalid JSON\n'
    exit 0
fi
exec "$PG_REAL_UBUS" "$@"
SH
chmod 0755 /tmp/pg-e2e/bin/ubus
if sh /mnt/pg-bundle/install.sh >/tmp/pg-e2e/stop.log 2>&1; then
    echo 'FAIL: malformed native snapshot accepted' >&2; exit 1
fi
rm -f /tmp/pg-e2e/bin/ubus
grep -Fq 'Invalid Guard service reply' /tmp/pg-e2e/stop.log
assert_old
echo PASS_VM_INSTALL_NATIVE_SNAPSHOT_REFUSAL

# Test source refusal and redirect-body refusal on real procd/ash without
# altering the existing running service or requesting any network access.
if PODKOP_GUARD_BASE_URL=https://raw.githubusercontent.com/SVTagan/podkop-guard/main \
    sh /mnt/pg-bundle/install.sh >/tmp/pg-e2e/source.log 2>&1; then
    echo 'FAIL: floating source accepted' >&2; exit 1
fi
grep -q 'Development source requires a full 40-character commit SHA' /tmp/pg-e2e/source.log
assert_old
echo PASS_VM_INSTALL_PINNED_SOURCE

if MOCK_HTTP_STATUS=302 sh /mnt/pg-bundle/install.sh >/tmp/pg-e2e/source.log 2>&1; then
    echo 'FAIL: redirect response accepted' >&2; exit 1
fi
grep -q 'Init download failed.' /tmp/pg-e2e/source.log
assert_old
echo PASS_VM_INSTALL_REDIRECT_REFUSED

PODKOP_GUARD_PREFLIGHT_ONLY=1 \
    sh /mnt/pg-bundle/install.sh >/tmp/pg-e2e/preflight.log 2>&1
grep -q "PREFLIGHT_PASS pkg_manager=$PG_VM_PKG .*existing=1 running=1 enabled=1" \
    /tmp/pg-e2e/preflight.log
assert_old
echo PASS_VM_PREFLIGHT

# Failure injection is allowed ONLY here because TEST_ROOT=/ is explicitly set.
for stage in after_worker after_init after_start; do
    export PODKOP_GUARD_TEST_FAILURE="$stage"
    if sh /mnt/pg-bundle/install.sh >/tmp/pg-e2e/failure.log 2>&1; then
        echo "FAIL: injected update unexpectedly succeeded: $stage" >&2
        exit 1
    fi
    unset PODKOP_GUARD_TEST_FAILURE
    grep -q 'Original Guard files and service state restored' \
        /tmp/pg-e2e/failure.log || {
        cat /tmp/pg-e2e/failure.log >&2
        exit 1
    }
    assert_old
    test ! -e /tmp/podkop-guard.lifecycle.lock
    ubus call service list '{"name":"podkop-guard"}' | grep -q '"instance1"'
    echo "PASS_VM_ROLLBACK_$stage"
done

# Hold a real installer before staging, not merely a pre-created lock.
# Both competitors must refuse while the old procd worker stays active.
test ! -e /tmp/podkop-guard.lifecycle.lock
old_pid=$(ubus -t 5 call service list '{"name":"podkop-guard"}' | jq -er '.["podkop-guard"].instances.instance1.pid')
test -d "/proc/$old_pid"
PG_LOCK_TEST_PAUSE=1 \
    sh /mnt/pg-bundle/install.sh >/tmp/pg-e2e/held-install.log 2>&1 &
maintenance_pid=$!
i=0
while [ ! -e /tmp/pg-e2e/lock-ready ]; do
    kill -0 "$maintenance_pid" 2>/dev/null || exit 1
    [ "$i" -lt 10 ] || exit 1
    sleep 1
    i=$((i + 1))
done
test -d /tmp/podkop-guard.lifecycle.lock
if sh /mnt/pg-bundle/install.sh >/tmp/pg-e2e/busy.log 2>&1; then
    echo 'FAIL second installer accepted' >&2; exit 1
fi
grep -Fq 'Guard maintenance lock unavailable' /tmp/pg-e2e/busy.log
if KEEP_LKG=0 sh /mnt/pg-bundle/uninstall.sh >/tmp/pg-e2e/busy.log 2>&1; then
    echo 'FAIL uninstaller accepted during installation' >&2; exit 1
fi
grep -Fq 'Guard maintenance lock unavailable' /tmp/pg-e2e/busy.log
test -d /tmp/podkop-guard.lifecycle.lock
test -f /tmp/podkop-guard-refresh.lock/lease
if (flock -n 6) 6>>/tmp/podkop-guard-refresh.lock/lease; then
    echo 'FAIL installer did not hold LKG lease' >&2; exit 1
fi
assert_old
: > /tmp/pg-e2e/lock-release
wait "$maintenance_pid" || { cat /tmp/pg-e2e/held-install.log; exit 1; }
grep -Fq 'Guard files and service state committed successfully' /tmp/pg-e2e/held-install.log
test ! -e /tmp/podkop-guard.lifecycle.lock
assert_new
test ! -d "/proc/$old_pid"
echo PASS_VM_INSTALL_NATIVE_PID_GONE
(flock -n 6) 6>>/tmp/podkop-guard-refresh.lock/lease
echo PASS_VM_INSTALL_LKG_LEASE
echo PASS_VM_INSTALL_LIFECYCLE_LOCK
ubus call service list '{"name":"podkop-guard"}' | grep -q '"instance1"'
if ubus call service list '{"name":"podkop-guard"}' | grep -q '"watchdog"'; then
    echo 'FAIL: watchdog must remain disabled by default' >&2
    exit 1
fi
echo PASS_VM_UPGRADE

# Opt-in under real procd, then opt out. Both runs are VM-local.
# A standalone UCI config file is intentionally absent from stock OpenWrt;
# explicitly create it before trying to set podkop_guard.settings.
: > /etc/config/podkop_guard
uci -q set podkop_guard.settings=guard
uci -q set podkop_guard.settings.watchdog_enabled=1
/etc/init.d/podkop-guard restart
ubus call service list '{"name":"podkop-guard"}' | grep -q '"instance1"'
ubus call service list '{"name":"podkop-guard"}' | grep -q '"watchdog"'
echo PASS_VM_WATCHDOG_OPT_IN

uci -q set podkop_guard.settings.watchdog_enabled=0
/etc/init.d/podkop-guard restart
ubus call service list '{"name":"podkop-guard"}' | grep -q '"instance1"'
if ubus call service list '{"name":"podkop-guard"}' | grep -q '"watchdog"'; then
    echo 'FAIL: watchdog still registered after opt-out' >&2
    exit 1
fi
echo PASS_VM_WATCHDOG_OPT_OUT
# Automatic LKG is independent: watchdog-only must not call boot-restore
# or register the LKG daemon. The real init executes a harmless worker.
assert_instances() {
    local expect_lkg="$1" expect_watch="$2" svc
    svc=$(ubus -t 5 call service list '{"name":"podkop-guard"}')
    if [ "$expect_lkg" = 1 ]; then
        printf '%s\n' "$svc" | grep -q '"instance1"'
        /etc/init.d/podkop-guard running instance1
    else
        ! printf '%s\n' "$svc" | grep -q '"instance1"' || return 1
    fi
    if [ "$expect_watch" = 1 ]; then
        printf '%s\n' "$svc" | grep -q '"watchdog"'
        /etc/init.d/podkop-guard running watchdog
    else
        ! printf '%s\n' "$svc" | grep -q '"watchdog"' || return 1
    fi
    [ "$(cat /etc/podkop-guard/lkg-marker)" = unchanged-LKG ]
}
uci -q set podkop_guard.settings.lkg_enabled=0
uci -q set podkop_guard.settings.watchdog_enabled=1
uci commit podkop_guard
: > /tmp/pg-e2e/boot.log
/etc/init.d/podkop-guard restart
assert_instances 0 1
[ ! -s /tmp/pg-e2e/boot.log ]
sha256sum /etc/config/podkop_guard > /tmp/pg-e2e/flags.sha
echo PASS_VM_WATCHDOG_ONLY

# Current installer preserves explicit switches, running/enabled state,
# and LKG. An old-version download is refused, not silently installed.
sh /mnt/pg-bundle/install.sh >/tmp/pg-e2e/install.log 2>&1 || {
    cat /tmp/pg-e2e/install.log >&2
    exit 1
}
assert_new
assert_instances 0 1
[ ! -s /tmp/pg-e2e/boot.log ]
sha256sum -c /tmp/pg-e2e/flags.sha
echo PASS_VM_FEATURE_REINSTALL

cp /tmp/pg-e2e/fixture/new-worker /tmp/pg-e2e/fixture/saved-new
cp /tmp/pg-e2e/fixture/old-worker /tmp/pg-e2e/fixture/new-worker
if sh /mnt/pg-bundle/install.sh >/tmp/pg-e2e/wrong-version.log 2>&1; then
    echo 'FAIL: mismatched older worker accepted' >&2
    exit 1
fi
mv /tmp/pg-e2e/fixture/saved-new /tmp/pg-e2e/fixture/new-worker
grep -Fq 'Worker version mismatch; expected 0.3.0-dev, got 0.2.4.' /tmp/pg-e2e/wrong-version.log
assert_new
assert_instances 0 1
[ ! -s /tmp/pg-e2e/boot.log ]
sha256sum -c /tmp/pg-e2e/flags.sha
echo PASS_VM_MISMATCHED_DOWNGRADE_REFUSED

# Explicit paired legacy fixture restoration, NOT execution of an old
# release installer. Legacy init cannot honor the new LKG switch.
# Keep the service stopped and disabled through this laboratory rollback.
uci -q set podkop_guard.settings.watchdog_enabled=0
uci commit podkop_guard
sha256sum /etc/config/podkop_guard > /tmp/pg-e2e/flags.sha
/etc/init.d/podkop-guard stop
/etc/init.d/podkop-guard disable
cp /tmp/pg-e2e/fixture/old-worker /usr/bin/podkop-guard
cp /tmp/pg-e2e/fixture/old-init /etc/init.d/podkop-guard
# Restore executable modes as well as file contents. A non-executable
# init must not make the negative enabled/running assertions pass.
chmod 0755 /usr/bin/podkop-guard /etc/init.d/podkop-guard
test -x /usr/bin/podkop-guard
test -x /etc/init.d/podkop-guard
grep -q PG_E2E_OLD_WORKER /usr/bin/podkop-guard
grep -q PG_E2E_OLD_INIT /etc/init.d/podkop-guard
! /etc/init.d/podkop-guard enabled || exit 1
! /etc/init.d/podkop-guard running || exit 1
assert_instances 0 0
sha256sum -c /tmp/pg-e2e/flags.sha
echo PASS_VM_LEGACY_PAIR_RESTORE

# Upgrade again with both switches OFF, retaining stopped/disabled state.
sh /mnt/pg-bundle/install.sh >/tmp/pg-e2e/install.log 2>&1 || {
    cat /tmp/pg-e2e/install.log >&2
    exit 1
}
grep -q PG_E2E_NEW_WORKER /usr/bin/podkop-guard
! /etc/init.d/podkop-guard enabled || exit 1
! /etc/init.d/podkop-guard running || exit 1
assert_instances 0 0
sha256sum -c /tmp/pg-e2e/flags.sha
/etc/init.d/podkop-guard start
assert_instances 0 0
[ ! -s /tmp/pg-e2e/boot.log ]
echo PASS_VM_BOTH_FEATURES_OFF

# Restore the original boundary for the existing real-worker phase.
/etc/init.d/podkop-guard stop
uci -q delete podkop_guard.settings.lkg_enabled
uci commit podkop_guard
/etc/init.d/podkop-guard enable
/etc/init.d/podkop-guard start
assert_new
assert_instances 1 0
grep -Fxq boot-restore /tmp/pg-e2e/boot.log
echo PASS_VM_AUTOMATIC_LKG_DEFAULT_RESTORED
/etc/init.d/podkop-guard stop
test ! -e /tmp/podkop-guard.lifecycle.lock
# Real UCI savedir behavior in the disposable guest. No real LuCI package
# install is needed; only its package-presence query is substituted.
# Save and restore the original config; do not touch unrelated UCI packages.
test ! -s /tmp/.uci/luci
test ! -L /etc/config/luci
test ! -e /etc/config/luci || cp -p /etc/config/luci /tmp/pg-e2e/luci-original
cat > /etc/config/luci <<'UCI'
config core 'other'
    option value 'original'
config command 'podkop_guard_status'
    option description 'custom description'
UCI
cp /etc/config/luci /tmp/pg-e2e/luci-before
uci set luci.other.value=pending
uci changes luci > /tmp/pg-e2e/luci-pending
PG_LUCI_FIXTURE=1 sh /mnt/pg-bundle/install.sh >/tmp/pg-e2e/luci.log 2>&1 || {
    cat /tmp/pg-e2e/luci.log >&2; exit 1
}
grep -Fq 'Pending LuCI changes exist' /tmp/pg-e2e/luci.log
cmp /etc/config/luci /tmp/pg-e2e/luci-before
uci changes luci > /tmp/pg-e2e/luci-after
cmp /tmp/pg-e2e/luci-pending /tmp/pg-e2e/luci-after
# Revert only this laboratory edit, not part of installer behavior.
uci revert luci.other.value

PG_REAL_UCI=$(command -v uci)
export PG_REAL_UCI
cat > /tmp/pg-e2e/bin/uci <<'SH'
#!/bin/sh
if [ "$1" = -t ]; then
    printf '%s\n' "$2" > /tmp/pg-e2e/luci-private
    case "${PG_LUCI_FAIL:-0}:${3:-}:${4:-}" in
        1:set:luci.podkop_guard_verify.name=*)
            "$PG_REAL_UCI" "$@" || exit 7
            : > /tmp/pg-e2e/luci-injected
            exit 7 ;;
    esac
fi
exec "$PG_REAL_UCI" "$@"
SH
chmod 0755 /tmp/pg-e2e/bin/uci
PG_LUCI_FIXTURE=1 PG_LUCI_FAIL=1 sh /mnt/pg-bundle/install.sh >/tmp/pg-e2e/luci.log 2>&1 || {
    cat /tmp/pg-e2e/luci.log >&2; exit 1
}
grep -Fq 'Could not configure LuCI Custom Commands' /tmp/pg-e2e/luci.log
cmp /etc/config/luci /tmp/pg-e2e/luci-before
pending=$(uci changes luci)
test -z "$pending"
test -e /tmp/pg-e2e/luci-injected
test -s /tmp/pg-e2e/luci-private
test ! -e "$(cat /tmp/pg-e2e/luci-private)"
PG_LUCI_FIXTURE=1 sh /mnt/pg-bundle/install.sh >/tmp/pg-e2e/luci.log 2>&1 || {
    cat /tmp/pg-e2e/luci.log >&2; exit 1
}
grep -Fq 'Configured LuCI Custom Commands' /tmp/pg-e2e/luci.log
pending=$(uci changes luci)
test -z "$pending"
test "$(uci get luci.other.value)" = original
test "$(uci get luci.podkop_guard_status.description)" = 'custom description'
for pair in status:status verify:verify-lkg test:refresh-test refresh:refresh; do
    section="luci.podkop_guard_${pair%%:*}"
    test "$(uci get "$section")" = command
    test "$(uci get "$section.command")" = "/usr/bin/podkop-guard ${pair#*:}"
    test "$(uci get "$section.public")" = 0
    test "$(uci get "$section.param")" = 0
done
test ! -e "$(cat /tmp/pg-e2e/luci-private)"
rm -f /tmp/pg-e2e/bin/uci
if [ -f /tmp/pg-e2e/luci-original ]; then
    mv -f /tmp/pg-e2e/luci-original /etc/config/luci
else
    rm -f /etc/config/luci
fi
test ! -e /tmp/podkop-guard.lifecycle.lock
test "$(cat /etc/podkop-guard/lkg-marker)" = unchanged-LKG
! /etc/init.d/podkop-guard running || exit 1
echo PASS_VM_LUCI_PRIVATE_DELTA
echo OPENWRT_INSTALLER_E2E_PASS
