#!/bin/sh
# B6.3b: actual upstream configuration and local data plane, disposable VM.
set -eu
. /mnt/pg-bundle/openwrt-vm-common.sh
vm_pkg_installed podkop
vm_pkg_installed sing-box
[ ! -e /usr/bin/podkop-guard ] && [ ! -e /etc/podkop-guard ] || exit 1
[ "$(uci -q get podkop.settings.shutdown_correctly)" = 1 ] || exit 1
! pidof sing-box >/dev/null 2>&1 || exit 1
worker=/mnt/pg-bundle/podkop-guard
test -r "$worker"
tmp=$(mktemp -d /tmp/pg-upstream.XXXXXX)
monitor_pid=
maintenance_pid=
cleanup() {
    rc=$?
    trap - EXIT INT TERM
    if [ -n "$monitor_pid" ]; then
        kill -TERM "$monitor_pid" 2>/dev/null || :
        wait "$monitor_pid" 2>/dev/null || :
    fi
    if [ -n "$maintenance_pid" ]; then
        : > "$tmp/lock-release"
        wait "$maintenance_pid" 2>/dev/null || :
    fi
    nft delete table inet pg_lab_peer_fault 2>/dev/null || :
    if [ "$rc" -ne 0 ]; then
        echo "FAIL_VM_PODKOP_RUNTIME phase=$phase rc=$rc" >&2
        test ! -f "$tmp/check" || cat "$tmp/check"
        test ! -f "$tmp/monitor" || cat "$tmp/monitor"
        logread | tail -n 45 || :
    fi
    /etc/init.d/podkop stop >/dev/null 2>&1 || :
    /etc/init.d/podkop disable >/dev/null 2>&1 || :
    rm -rf "$tmp"
    exit "$rc"
}
phase=configure
trap cleanup EXIT
trap 'exit 1' INT TERM
# No community or remote rule sets. The actual upstream startup can still
# contact its own NTP/DNS/GitHub readiness services; do not mock them.
uci -q delete podkop.main.community_lists || :
uci set podkop.settings.dns_type=udp
uci set podkop.settings.dns_server=10.0.2.3
uci set podkop.settings.bootstrap_dns_server=10.0.2.3
uci set podkop.settings.dont_touch_dhcp=0
uci set podkop.main.proxy_config_type=outbound
uci set 'podkop.main.outbound_json={"type":"socks","server":"10.0.2.2","server_port":19080,"version":"5"}'
uci set podkop.main.user_domain_list_type=dynamic
uci add_list podkop.main.user_domains=pg-fixture.example.com
uci commit podkop
config=$(uci -q get podkop.settings.config_path)
[ "$config" = /etc/sing-box/config.json ] || exit 1

phase=start
/etc/init.d/podkop start
# Establish upstream readiness independently of Guard. Monotonic time
# is required because Podkop may synchronize the wall clock on startup.
started=$(cut -d. -f1 /proc/uptime)
while :; do
    if [ "$(uci -q get podkop.settings.shutdown_correctly)" = 0 ] &&
        [ -s "$config" ] && nft list table inet PodkopTable >/dev/null 2>&1 &&
        dig +time=2 +tries=1 +short @127.0.0.42 fakeip.podkop.fyi A > "$tmp/dns" &&
        grep -Eq '^198\.(18|19)\.[0-9]{1,3}\.[0-9]{1,3}$' "$tmp/dns"; then
        break
    fi
    now=$(cut -d. -f1 /proc/uptime)
    [ "$((now - started))" -lt 120 ] || exit 1
    sleep 2
done
echo PASS_VM_PODKOP_UPSTREAM_READY
phase=generated_config
test -s "$config"
sing-box check -c "$config"
jq -e '
    any(.outbounds[]; .type=="socks" and .server=="10.0.2.2" and .server_port==19080)
    and any(.dns.servers[]; .type=="fakeip" and .inet4_range=="198.18.0.0/15")
    and any(.inbounds[]; .tag=="dns-in" and .listen=="127.0.0.42" and .listen_port==53)
    and all(.route.rule_set[]?; .type!="remote")
' "$config" >/dev/null
test "$(uci -q get podkop.settings.shutdown_correctly)" = 0
test "$(uci -q get dhcp.@dnsmasq[0].noresolv)" = 1
test "$(uci -q get dhcp.@dnsmasq[0].server)" = 127.0.0.42
ubus -t 5 call service list '{"name":"sing-box","verbose":true}' > "$tmp/procd"
pid=$(jq -er '[.["sing-box"].instances[] | select(.running==true and (.pid|type=="number"))] |
    if length==1 then .[0].pid else error("expected one running instance") end' "$tmp/procd")
nft -j -t list table inet PodkopTable | jq -e '.nftables|length>1' >/dev/null
printf 'VM_PODKOP_CONFIG_BYTES=%s\n' "$(wc -c < "$config")"
sha256sum "$config" > "$tmp/config.sha"
echo PASS_VM_PODKOP_GENERATED_CONFIG

phase=fakeip
# Stock OpenWrt dnsmasq treats .invalid and .test as local-only zones.
# Use an RFC 6761 documentation name without changing DNS protections.
query_fakeip() {
    local server="$1" domain="$2" rc=0 answer
    dig +time=2 +tries=1 +noall +comments +answer @"$server" "$domain" A > "$tmp/dns" || rc=$?
    printf 'VM_PODKOP_DNS server=%s domain=%s rc=%s\n' "$server" "$domain" "$rc" >&2
    cat "$tmp/dns" >&2
    [ "$rc" -eq 0 ] || return 1
    answer=$(awk '$4=="A" && $5 ~ /^198\.(18|19)\.[0-9]+\.[0-9]+$/ { print $5 }' "$tmp/dns")
    [ -n "$answer" ] && [ "$(printf '%s\n' "$answer" | wc -l)" -eq 1 ] || return 1
    printf '%s\n' "$answer"
}
for server in 127.0.0.42 127.0.0.1; do
    query_fakeip "$server" fakeip.podkop.fyi >/dev/null
done
query_fakeip 127.0.0.42 pg-fixture.example.com >/dev/null
fake=$(query_fakeip 127.0.0.1 pg-fixture.example.com)
echo PASS_VM_PODKOP_NATIVE_FAKEIP
phase=local_data_plane
# Use actual FakeIP obtained through dnsmasq; avoid the runner's inherited
# proxy env and keep the request inside the fixed lab target.
body=$(curl --noproxy '*' --connect-timeout 4 --max-time 10 -fsS \
    --resolve "pg-fixture.example.com:18080:$fake" \
    http://pg-fixture.example.com:18080/pg-probe)
[ "$body" = PG_PODKOP_LAB_PEER_OK ]
echo PASS_VM_PODKOP_LOCAL_PROXY_PATH

phase=guard_readiness
# The real list_update operation may still be in progress. Do not
# overwrite its PID marker, disable it, or bypass Guard's maintenance test.
while :; do
    rc=0
    sh "$worker" watchdog-check > "$tmp/check" 2>&1 || rc=$?
    if [ "$rc" -eq 0 ] &&
        grep -Fq "WATCHDOG state=HEALTHY_SAMPLED pid=$pid dns=fakeip nft=present" "$tmp/check"; then
        break
    fi
    now=$(cut -d. -f1 /proc/uptime)
    [ "$((now - started))" -lt 170 ] || exit 1
    sleep 2
done
cat "$tmp/check"
phase=observe
PODKOP_GUARD_WATCH_GRACE=0 sh "$worker" watchdog-monitor 3 2 > "$tmp/monitor"
cat "$tmp/monitor"
[ "$(grep -c 'state=HEALTHY_SAMPLED phase=HEALTHY' "$tmp/monitor")" -eq 3 ]
grep -Fxq 'MONITOR_END completed=3 confirmations=0 action=none' "$tmp/monitor"
sha256sum -c "$tmp/config.sha"
echo PASS_VM_PODKOP_GUARD_OBSERVE

# B6.3c: genuine lifecycle and failure boundaries, not recovery.
native_pid() {
    ubus -t 5 call service list '{"name":"sing-box","verbose":true}' |
        jq -er '[.["sing-box"].instances[] | select(.running==true and (.pid|type=="number") and .pid>1)] |
            if length==1 then .[0].pid else error("expected one running instance") end'
}
uptime_seconds() { cut -d. -f1 /proc/uptime; }

await_healthy() {
    local since now expected observed rc old_pid="${1:-none}"
    since=$(uptime_seconds)
    while :; do
        expected=$(native_pid 2>/dev/null) || expected=none
        if [ "$expected" != none ] && [ "$expected" != "$old_pid" ]; then
            rc=0
            sh "$worker" watchdog-check > "$tmp/check" 2>&1 || rc=$?
            if [ "$rc" -eq 0 ] &&
                grep -Fq "WATCHDOG state=HEALTHY_SAMPLED pid=$expected dns=fakeip nft=present" "$tmp/check"; then
                observed=$(native_pid 2>/dev/null) || observed=none
                if [ "$observed" = "$expected" ]; then
                    pid=$expected
                    cat "$tmp/check"
                    return 0
                fi
            fi
        fi
        now=$(uptime_seconds)
        [ "$((now - since))" -lt 45 ] || return 1
        sleep 1
    done
}

start_monitor() {
    local since now
    PODKOP_GUARD_WATCH_GRACE=10 PODKOP_GUARD_WATCH_CHANGES_ONLY=0 \
        sh "$worker" watchdog-monitor 8 1 > "$tmp/monitor" 2>&1 &
    monitor_pid=$!
    since=$(uptime_seconds)
    while ! grep -Fxq "MONITOR sample=1/8 state=HEALTHY_SAMPLED phase=HEALTHY pid=$pid streak=0" "$tmp/monitor"; do
        kill -0 "$monitor_pid" 2>/dev/null || return 1
        now=$(uptime_seconds)
        [ "$((now - since))" -lt 12 ] || return 1
        # Stock OpenWrt BusyBox sleep accepts integer seconds only.
        sleep 1
    done
}

finish_monitor() {
    local rc=0
    wait "$monitor_pid" || rc=$?
    monitor_pid=
    cat "$tmp/monitor"
    [ "$rc" -eq 0 ] &&
        grep -Fxq 'MONITOR_END completed=8 confirmations=0 action=none' "$tmp/monitor"
}

for operation in list_update reload restart; do
    phase="native_$operation"
    before=$pid
    start_monitor
    # Use the actual upstream CLI, never manufacture maintenance argv,
    # alter a PID marker or override the procd registration.
    /usr/bin/podkop "$operation"
    finish_monitor
    case "$operation" in
        reload|restart)
            grep -Eq '^MONITOR sample=.* state=TRANSITION phase=TRANSITION .*reason=(podkop_lifecycle|list_update)$' "$tmp/monitor"
            await_healthy "$before"
            ;;
        list_update)
            # A very short operation may fit between samples. Record
            # that limit rather than claim a transition was observed.
            if grep -Eq '^MONITOR sample=.* state=TRANSITION phase=TRANSITION .*reason=list_update$' "$tmp/monitor"; then
                echo VM_PODKOP_LIST_UPDATE_TRANSITION_OBSERVED
            else
                echo VM_PODKOP_LIST_UPDATE_TRANSITION_NOT_SAMPLED
            fi
            await_healthy
            [ "$pid" = "$before" ]
            ;;
    esac
    printf 'PASS_VM_PODKOP_NATIVE_LIFECYCLE operation=%s before=%s after=%s\n' "$operation" "$before" "$pid"
done

phase=native_respawn
# Only the registered, verified sing-box in this disposable guest may be
# terminated. Do not set or change procd's upstream respawn policy.
before=$pid
sha256sum "$config" > "$tmp/config.sha"
start_monitor
ubus -t 5 call service list '{"name":"sing-box","verbose":true}' > "$tmp/procd"
jq -ec --argjson pid "$before" '
    [.["sing-box"].instances[] | select(.running==true and .pid==$pid) | .respawn |
        select(type=="object" and (.timeout|type=="number") and (.retry|type=="number"))] |
    if length==1 then .[0] else error("native respawn policy unavailable") end
' "$tmp/procd"
[ "$(native_pid)" = "$before" ]
[ "$(readlink -f "/proc/$before/exe")" = /usr/bin/sing-box ]
kill -KILL "$before"
finish_monitor
await_healthy "$before"
sha256sum -c "$tmp/config.sha"
printf 'PASS_VM_PODKOP_NATIVE_RESPAWN before=%s after=%s\n' "$before" "$pid"

phase=external_peer_failure
# Reject only the fixture SOCKS endpoint, not WAN, DNS or Podkop rules.
# Prove the path works immediately before and after the controlled fault.
peer_request() {
    local fake
    fake=$(query_fakeip 127.0.0.1 pg-fixture.example.com) || return 1
    curl --noproxy '*' --connect-timeout 4 --max-time 10 -fsS \
        --resolve "pg-fixture.example.com:18080:$fake" \
        http://pg-fixture.example.com:18080/pg-probe
}
[ "$(peer_request)" = PG_PODKOP_LAB_PEER_OK ]
before=$pid
sha256sum "$config" > "$tmp/config.sha"
nft -f - <<'PG_FAULT'
add table inet pg_lab_peer_fault
add chain inet pg_lab_peer_fault output { type filter hook output priority -10; policy accept; }
add rule inet pg_lab_peer_fault output ip daddr 10.0.2.2 tcp dport 19080 counter reject with tcp reset
PG_FAULT
# DNS must remain healthy; an unrelated DNS failure is not proof of
# proxy unavailability. Prove the targeted rejection was exercised.
fake=$(query_fakeip 127.0.0.1 pg-fixture.example.com)
rc=0
curl --noproxy '*' --connect-timeout 4 --max-time 10 -fsS \
    --resolve "pg-fixture.example.com:18080:$fake" \
    http://pg-fixture.example.com:18080/pg-probe > "$tmp/peer-fault" 2>&1 || rc=$?
printf 'VM_PODKOP_PEER_FAULT curl_rc=%s\n' "$rc"
[ "$rc" -ne 0 ]
nft -j list chain inet pg_lab_peer_fault output |
    jq -e 'any(.nftables[] | .rule.expr[]?; (.counter.packets // 0)>0)' >/dev/null
PODKOP_GUARD_WATCH_GRACE=0 PODKOP_GUARD_WATCH_CHANGES_ONLY=0 \
    sh "$worker" watchdog-monitor 3 2 > "$tmp/monitor"
cat "$tmp/monitor"
[ "$(grep -c "state=HEALTHY_SAMPLED phase=HEALTHY pid=$before streak=0" "$tmp/monitor")" -eq 3 ]
grep -Fxq 'MONITOR_END completed=3 confirmations=0 action=none' "$tmp/monitor"
[ "$(native_pid)" = "$before" ]
sha256sum -c "$tmp/config.sha"
nft delete table inet pg_lab_peer_fault
[ "$(peer_request)" = PG_PODKOP_LAB_PEER_OK ]
await_healthy
[ "$pid" = "$before" ]
echo PASS_VM_PODKOP_EXTERNAL_PEER_INDEPENDENCE

# B6.3d: characterize expected-running evidence, without granting recovery.
# Use native procd policy unchanged, and only the verified guest instance.
phase=respawn_exhaustion
sha256sum "$config" > "$tmp/config.sha"
ubus -t 5 call service list '{"name":"sing-box","verbose":true}' > "$tmp/procd"
policy=$(jq -ec '.["sing-box"].instances["sing-box.main"].respawn |
    select(type=="object" and (.retry|type=="number") and
        (.timeout|type=="number") and (.threshold|type=="number"))' "$tmp/procd")
printf 'VM_PODKOP_NATIVE_POLICY %s\n' "$policy"
# Bound this laboratory fault sequence; do not modify native settings.
# Stock tested policy is 3600/5/5. Other policies require a new review.
[ "$(printf '%s\n' "$policy" | jq -r '[.threshold,.timeout,.retry]|join("/")')" = 3600/5/5 ]
crash_log='Instance sing-box::sing-box.main s in a crash loop'
logread > "$tmp/log-before"
! grep -Fq "$crash_log" "$tmp/log-before" || exit 1

exhausted=0
attempt=0
while [ "$attempt" -lt 6 ]; do
    before=$(native_pid)
    [ "$before" = "$pid" ]
    [ "$(readlink -f "/proc/$before/exe")" = /usr/bin/sing-box ]
    [ "$(uci -q get podkop.settings.shutdown_correctly)" = 0 ]
    kill -KILL "$before"
    attempt=$((attempt + 1))
    since=$(uptime_seconds)
    while :; do
        ubus -t 5 call service list '{"name":"sing-box","verbose":true}' > "$tmp/procd"
        if jq -e '.["sing-box"].instances["sing-box.main"] |
            type=="object" and .running==false and
            (has("pid")|not) and (has("respawn")|not)' "$tmp/procd" >/dev/null; then
            logread > "$tmp/log-after"
            if grep -Fq "$crash_log" "$tmp/log-after"; then
                exhausted=1
                break
            fi
        fi
        next=$(native_pid 2>/dev/null) || next=none
        if [ "$next" != none ] && [ "$next" != "$before" ]; then
            pid=$next
            printf 'VM_PODKOP_EXHAUSTION_STEP attempt=%s before=%s after=%s\n' "$attempt" "$before" "$pid"
            break
        fi
        now=$(uptime_seconds)
        [ "$((now - since))" -lt 12 ] || exit 1
        sleep 1
    done
    [ "$exhausted" -eq 0 ] || break
done
[ "$exhausted" -eq 1 ]
grep -F "$crash_log" "$tmp/log-after" | tail -n 1
printf 'VM_PODKOP_EXHAUSTED attempts=%s\n' "$attempt"
# A stopped instance without respawn is evidence, not proof of intent.
# Observe longer than the original 5s respawn interval.
PODKOP_GUARD_WATCH_GRACE=0 PODKOP_GUARD_WATCH_CHANGES_ONLY=0 \
    sh "$worker" watchdog-monitor 4 2 > "$tmp/monitor"
cat "$tmp/monitor"
[ "$(grep -c 'state=UNKNOWN phase=UNKNOWN pid=none streak=0 reason=procd_stopped$' "$tmp/monitor")" -eq 4 ]
grep -Fxq 'MONITOR_END completed=4 confirmations=0 action=none' "$tmp/monitor"
[ "$(uci -q get podkop.settings.shutdown_correctly)" = 0 ]
! pidof sing-box >/dev/null 2>&1 || exit 1
nft list table inet PodkopTable >/dev/null
sha256sum -c "$tmp/config.sha"
echo PASS_VM_PODKOP_NATIVE_RESPAWN_EXHAUSTED

phase=manual_reload_after_exhaustion
# Only the laboratory operator invokes upstream reload. Guard is passive.
/usr/bin/podkop reload
await_healthy
[ "$(peer_request)" = PG_PODKOP_LAB_PEER_OK ]
echo PASS_VM_PODKOP_MANUAL_RELOAD_AFTER_EXHAUSTION

phase=manual_sing_box_stop
# A direct administrator stop is distinct from a full Podkop stop, yet
# can leave shutdown_correctly=0 and the nft table present.
/etc/init.d/sing-box stop
since=$(uptime_seconds)
while pidof sing-box >/dev/null 2>&1; do
    now=$(uptime_seconds)
    [ "$((now - since))" -lt 12 ] || exit 1
    sleep 1
done
[ "$(uci -q get podkop.settings.shutdown_correctly)" = 0 ]
nft list table inet PodkopTable >/dev/null
sh "$worker" watchdog-procd-snapshot > "$tmp/snapshot"
cat "$tmp/snapshot"
case "$(cat "$tmp/snapshot")" in
    'PROCD_SNAPSHOT state=UNREGISTERED reason=not_listed action=none') reason=procd_unregistered ;;
    'PROCD_SNAPSHOT state=STOPPED '*'action=none') reason=procd_stopped ;;
    *) exit 1 ;;
esac
PODKOP_GUARD_WATCH_GRACE=0 PODKOP_GUARD_WATCH_CHANGES_ONLY=0 \
    sh "$worker" watchdog-monitor 4 2 > "$tmp/monitor"
cat "$tmp/monitor"
[ "$(grep -c "state=UNKNOWN phase=UNKNOWN pid=none streak=0 reason=$reason$" "$tmp/monitor")" -eq 4 ]
grep -Fxq 'MONITOR_END completed=4 confirmations=0 action=none' "$tmp/monitor"
! pidof sing-box >/dev/null 2>&1 || exit 1
[ "$(uci -q get podkop.settings.shutdown_correctly)" = 0 ]
nft list table inet PodkopTable >/dev/null
printf 'PASS_VM_PODKOP_MANUAL_SING_BOX_STOP reason=%s\n' "$reason"

phase=manual_reload_after_stop
/usr/bin/podkop reload
await_healthy
[ "$(peer_request)" = PG_PODKOP_LAB_PEER_OK ]
echo PASS_VM_PODKOP_MANUAL_RELOAD_AFTER_STOP

phase=stop
/etc/init.d/podkop stop
/etc/init.d/podkop disable
i=0
while pidof sing-box >/dev/null 2>&1; do
    [ "$i" -lt 10 ] || exit 1
    i=$((i + 1))
    sleep 1
done
test "$(uci -q get podkop.settings.shutdown_correctly)" = 1
nft list tables > "$tmp/tables"
! grep -Fxq 'table inet PodkopTable' "$tmp/tables" || exit 1
sh "$worker" watchdog-check > "$tmp/check"
cat "$tmp/check"
grep -Fxq 'WATCHDOG state=INACTIVE reason=podkop_stopped nft=absent' "$tmp/check"
[ ! -e /tmp/podkop-guard-probe.lock/active ] &&
    [ ! -e /tmp/podkop-guard-probe.lock/active.abandoned ] &&
    [ ! -e /etc/podkop-guard ] || exit 1
echo PASS_VM_PODKOP_GUARD_INACTIVE
# B6.4b: actual uninstall with real UCI/procd after all previous runtime
# checks. Podkop remains stopped; no route or DNS manipulation.
phase=uninstall
# A short-lived harmless worker avoids waiting for the real LKG daemon.
# The actual init and uninstaller are used, not mocked service commands.
cat > /usr/bin/podkop-guard <<'PG_UNINSTALL_WORKER'
#!/bin/sh
[ "$1" = watchdog-observe ] || exit 9
trap 'exit 0' TERM INT
while :; do sleep 1; done
PG_UNINSTALL_WORKER
cp /mnt/pg-bundle/podkop-guard.init /etc/init.d/podkop-guard
chmod 0755 /usr/bin/podkop-guard /etc/init.d/podkop-guard
mkdir -p /etc/podkop-guard
printf 'unchanged-lkg\n' > /etc/podkop-guard/lkg-subnets.lst
touch /etc/config/podkop_guard
uci set podkop_guard.settings=settings
uci set podkop_guard.settings.lkg_enabled=0
uci set podkop_guard.settings.watchdog_enabled=1
uci commit podkop_guard
uci add_list podkop.main.local_subnet_lists=/etc/podkop-guard/lkg-subnets.lst
uci add_list podkop.main.local_subnet_lists=/tmp/pg-unrelated.lst
uci commit podkop
/etc/init.d/podkop-guard enable
/etc/init.d/podkop-guard start
/etc/init.d/podkop-guard running watchdog
guard_pid=$(ubus -t 5 call service list '{"name":"podkop-guard"}' |
    jq -er '.["podkop-guard"].instances.watchdog | select(.running==true) | .pid')
test "$guard_pid" -gt 1
# Pending UCI edit must abort without stopping the registered instance.
uci set podkop.main.pg_lab_pending=1
if KEEP_LKG=0 sh /mnt/pg-bundle/uninstall.sh > "$tmp/uninstall" 2>&1; then
    echo 'FAIL pending uninstall accepted' >&2
    exit 1
fi
grep -Fq 'Pending Podkop changes exist' "$tmp/uninstall"
test -x /usr/bin/podkop-guard
test -x /etc/init.d/podkop-guard
/etc/init.d/podkop-guard running watchdog
test -d "/proc/$guard_pid"
test "$(cat /etc/podkop-guard/lkg-subnets.lst)" = unchanged-lkg
uci revert podkop.main.pg_lab_pending
test ! -e /tmp/podkop-guard.lifecycle.lock

# Hold the actual uninstaller before its first real UCI query.
mkdir "$tmp/lock-bin"
cat > "$tmp/lock-bin/uci" <<'PG_LOCK_UCI'
#!/bin/sh
if [ "$*" = 'changes podkop' ] && [ -n "${PG_LOCK_PAUSE_DIR:-}" ] &&
    [ ! -e "$PG_LOCK_PAUSE_DIR/lock-ready" ]; then
    : > "$PG_LOCK_PAUSE_DIR/lock-ready"
    i=0
    while [ ! -e "$PG_LOCK_PAUSE_DIR/lock-release" ]; do
        [ "$i" -lt 20 ] || exit 20
        sleep 1
        i=$((i + 1))
    done
fi
exec "$PG_REAL_UCI" "$@"
PG_LOCK_UCI
cat > "$tmp/lock-bin/curl" <<'PG_LOCK_CURL'
#!/bin/sh
# A broken lock must never let this fixture contact a real download source.
exit 20
PG_LOCK_CURL
chmod 0755 "$tmp/lock-bin/"*
export PG_REAL_UCI="$(command -v uci)"
PG_LOCK_PAUSE_DIR="$tmp" PATH="$tmp/lock-bin:$PATH" KEEP_LKG=1 \
    sh /mnt/pg-bundle/uninstall.sh > "$tmp/held-uninstall" 2>&1 &
maintenance_pid=$!
i=0
while [ ! -e "$tmp/lock-ready" ]; do
    kill -0 "$maintenance_pid" 2>/dev/null || exit 1
    [ "$i" -lt 10 ] || exit 1
    sleep 1
    i=$((i + 1))
done
test -d /tmp/podkop-guard.lifecycle.lock
if KEEP_LKG=0 sh /mnt/pg-bundle/uninstall.sh > "$tmp/busy" 2>&1; then
    echo 'FAIL second uninstaller accepted' >&2; exit 1
fi
grep -Fq 'Guard maintenance lock unavailable' "$tmp/busy"
if PATH="$tmp/lock-bin:$PATH" PODKOP_GUARD_SKIP_LUCI=1 \
    PODKOP_GUARD_BASE_URL=https://raw.githubusercontent.com/SVTagan/podkop-guard/3600cd9db7c94c173e7287886691b0bd4ff02c40 \
    sh /mnt/pg-bundle/install.sh > "$tmp/busy" 2>&1; then
    echo 'FAIL installer accepted during uninstall' >&2; exit 1
fi
grep -Fq 'Guard maintenance lock unavailable' "$tmp/busy"
test -d /tmp/podkop-guard.lifecycle.lock
# The installed worker above is deliberately only a harmless procd
# fixture. Invoke the genuine candidate from the read-only bundle here.
# The held uninstaller must own the kernel lease, not merely its marker.
test -f /tmp/podkop-guard-refresh.lock/lease
if (flock -n 6) 6>>/tmp/podkop-guard-refresh.lock/lease; then
    echo 'FAIL uninstaller did not hold LKG lease' >&2; exit 1
fi
for op in refresh refresh-test derive-subnets; do
    if PATH="$tmp/lock-bin:$PATH" sh "$worker" "$op" > "$tmp/busy" 2>&1; then
        cat "$tmp/busy"
        echo "FAIL $op accepted during uninstall" >&2; exit 1
    fi
    grep -Fq 'refresh lease unavailable (busy or error)' "$tmp/busy" || {
        cat "$tmp/busy"; echo "FAIL unexpected refusal for $op" >&2; exit 1
    }
done
test -x /usr/bin/podkop-guard
test -x /etc/init.d/podkop-guard
/etc/init.d/podkop-guard running watchdog
test -d "/proc/$guard_pid"
test "$(cat /etc/podkop-guard/lkg-subnets.lst)" = unchanged-lkg
: > "$tmp/lock-release"
wait "$maintenance_pid" || { cat "$tmp/held-uninstall"; exit 1; }
maintenance_pid=
cat "$tmp/held-uninstall"
test ! -e /tmp/podkop-guard.lifecycle.lock
(flock -n 6) 6>>/tmp/podkop-guard-refresh.lock/lease
echo PASS_VM_UNINSTALL_LKG_LEASE
echo PASS_VM_UNINSTALL_LIFECYCLE_LOCK
test ! -e /usr/bin/podkop-guard
test ! -e /etc/init.d/podkop-guard
test ! -d "/proc/$guard_pid"
ubus -t 5 call service list '{"name":"podkop-guard"}' | jq -e 'type=="object" and length==0' >/dev/null
test "$(cat /etc/podkop-guard/lkg-subnets.lst)" = unchanged-lkg
test "$(uci -q get podkop.main.local_subnet_lists)" = /tmp/pg-unrelated.lst
test "$(uci -q get podkop.settings.shutdown_correctly)" = 1
! pidof sing-box >/dev/null 2>&1 || exit 1
echo PASS_VM_PODKOP_UNINSTALL_KEEP_LKG
# Repeat without installed service, now intentionally remove LKG.
KEEP_LKG=0 sh /mnt/pg-bundle/uninstall.sh
test ! -e /etc/podkop-guard
test "$(uci -q get podkop.main.local_subnet_lists)" = /tmp/pg-unrelated.lst
nft list tables > "$tmp/tables"
! grep -Fxq 'table inet PodkopTable' "$tmp/tables" || exit 1
test ! -e /tmp/podkop-guard.lifecycle.lock
echo PASS_VM_PODKOP_UNINSTALL_REMOVE_LKG
phase=complete
trap - EXIT INT TERM
rm -rf "$tmp"
