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
cleanup() {
    rc=$?
    trap - EXIT INT TERM
    if [ "$rc" -ne 0 ]; then
        echo "FAIL_VM_PODKOP_RUNTIME phase=$phase rc=$rc" >&2
        test ! -f "$tmp/check" || cat "$tmp/check"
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
phase=complete
trap - EXIT INT TERM
rm -rf "$tmp"
