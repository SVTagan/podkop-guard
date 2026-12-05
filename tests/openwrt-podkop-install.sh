#!/bin/sh
# B6.3a: genuine upstream package, disposable stock QEMU only.
set -eu
. /mnt/pg-bundle/openwrt-vm-common.sh
[ ! -e /usr/bin/podkop-guard ] && [ ! -L /usr/bin/podkop-guard ] &&
    [ ! -e /etc/podkop-guard ] && [ ! -L /etc/podkop-guard ] || exit 1
case "$PG_VM_PKG" in
    opkg)
        asset=podkop-v0.7.24-r1-all.ipk
        digest=34e8413ccdc3bc843ed6ee943dbe0a646908494a123b4ee342229ab1c79131b2 ;;
    apk)
        asset=podkop-0.7.24-r1.apk
        digest=a444a784a7dc22b2ba17336b773f75b27861daf3fb358fea21b31935a975318e ;;
esac
bundle=/mnt/pg-bundle
printf '%s  %s\n' "$digest" "$bundle/$asset" | sha256sum -c -
deps='sing-box curl jq kmod-nft-tproxy coreutils-base64 bind-dig'
case "${1:-}" in
    dependencies)
        ! vm_pkg_installed podkop || exit 1
        guest_if=br-lan
        ip link show "$guest_if" >/dev/null 2>&1 || guest_if=eth0
        ip link set "$guest_if" up
        ip addr add 10.0.2.15/24 dev "$guest_if" 2>/dev/null || :
        ip route replace default via 10.0.2.2 dev "$guest_if"
        printf 'nameserver 10.0.2.3\n' > /tmp/resolv.conf
        printf 'nameserver 10.0.2.3\n' > /tmp/resolv.conf.d/resolv.conf.auto
        uname -r
        df -k /
        vm_pkg_update
        # Resolve all dependencies through stock signed OpenWrt feeds.
        # No forced dependencies, custom kernel packages or upgrades.
        vm_pkg_install $deps
        for dep in $deps; do
            vm_pkg_installed "$dep"
            vm_pkg_version "$dep"
        done
        sb_version=$(sing-box version)
        printf '%s\n' "$sb_version"
        sb_version=$(printf '%s\n' "$sb_version" | awk 'NR == 1 {print $3}')
        jq_version=$(jq --version)
        printf '%s\n' "$jq_version"
        # Mirror the pinned upstream installer minimum (SB 1.12.4)
        # and runtime jq requirement (1.7.1). Do not replace packages.
        for pair in "$sb_version:1.12.4" "${jq_version#jq-}:1.7.1"; do
            current=${pair%:*}
            required=${pair#*:}
            test -n "$current"
            test "$(printf '%s\n%s\n' "$current" "$required" | sort -V | head -n1)" = "$required" || {
                printf 'FAIL_VM_PODKOP_VERSION current=%s required=%s\n' "$current" "$required" >&2
                exit 1
            }
        done
        base64 --version
        dig -v
        test -x /etc/init.d/sing-box
        # Actual kernel validation; --check does not install these rules.
        nft -c -f - <<'PG_NFT'
add table inet pg_install_check
add chain inet pg_install_check pre { type filter hook prerouting priority mangle; policy accept; }
add rule inet pg_install_check pre meta l4proto tcp tproxy ip to 127.0.0.1:1602
add rule inet pg_install_check pre meta l4proto udp tproxy ip to 127.0.0.1:1602
PG_NFT
        nft list tables > /tmp/pg-install-tables
        ! grep -Fxq 'table inet pg_install_check' /tmp/pg-install-tables || exit 1
        echo PASS_VM_PODKOP_DEPENDENCIES
        ;;
    package)
        for dep in $deps; do vm_pkg_installed "$dep"; done
        ! vm_pkg_installed podkop || exit 1
        # The upstream APK is external to the stock signed feeds. Permit
        # only this SHA256-verified local package, without network resolution.
        case "$PG_VM_PKG" in
            opkg) vm_pkg_install "$bundle/$asset" ;;
            apk) "$PG_VM_REAL_PKG" add --no-network --allow-untrusted "$bundle/$asset" ;;
        esac
        vm_pkg_installed podkop
        vm_pkg_version podkop
        test -x /usr/bin/podkop
        test -x /etc/init.d/podkop
        test -r /etc/config/podkop
        # IPK builds prefix PKG_VERSION with v; APK builds do not.
        # Check the exact upstream value, not just a version substring.
        case "$PG_VM_PKG" in
            opkg) expected_version=v0.7.24 ;;
            apk) expected_version=0.7.24 ;;
        esac
        actual_version=$(/usr/bin/podkop show_version)
        printf 'VM_PODKOP_VERSION expected=%s actual=%s\n' "$expected_version" "$actual_version"
        [ "$actual_version" = "$expected_version" ] || {
            echo 'FAIL_VM_PODKOP_PACKAGE_VERSION' >&2
            exit 1
        }
        test "$(uci -q get podkop.main.connection_type)" = proxy
        test "$(uci -q get podkop.main.proxy_string)" = ""
        # Stock postinst may try to start the service. No test proxy or
        # credentials are configured. Explicitly stop via upstream init.
        /etc/init.d/podkop stop
        /etc/init.d/podkop disable
        /etc/init.d/sing-box stop
        i=0
        while pidof sing-box >/dev/null 2>&1; do
            [ "$i" -lt 10 ] || exit 1
            i=$((i + 1))
            sleep 1
        done
        nft list tables > /tmp/pg-install-tables
        ! grep -Fxq 'table inet PodkopTable' /tmp/pg-install-tables || exit 1
        test ! -e /usr/bin/podkop-guard
        df -k /
        echo PASS_VM_PODKOP_PACKAGE
        ;;
    *) exit 2 ;;
esac
