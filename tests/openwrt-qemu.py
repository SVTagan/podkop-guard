#!/usr/bin/env python3
"""Boot pinned OpenWrt 24.10.5 or 25.12.6 and test opkg/apk and procd via serial.

No interaction with a router, real UCI or public services; ephemeral QEMU only.
"""
import re
import sys
import time

import pexpect

if (len(sys.argv) not in (3, 4) or sys.argv[2] not in ("24.10.5", "25.12.6")
        or (len(sys.argv) == 4 and sys.argv[3] not in ("resources", "podkop-install", "podkop-runtime"))):
    raise SystemExit("usage: openwrt-qemu.py IMAGE {24.10.5|25.12.6} [resources|podkop-install|podkop-runtime]")
image, release = sys.argv[1:3]
mode = sys.argv[3] if len(sys.argv) == 4 else "functional"
resource_only = mode == "resources"
pkg = {"24.10.5": "opkg", "25.12.6": "apk"}[release]
vm_env = f"PG_DISPOSABLE_VM=1 PG_VM_RELEASE={release}"
child = pexpect.spawn(
    "qemu-system-x86_64",
    [
        "-m", "384", "-smp", "2", "-nographic", "-monitor", "none",
        "-drive", f"file={image},format=raw,if=virtio,snapshot=on",
        # Read-only ext4 fixture bundle made from this exact GitHub checkout.
        "-drive", "file=openwrt-test-bundle.img,format=raw,if=virtio,readonly=on",
        "-nic", "user,model=virtio",
        "-no-reboot",
    ],
    encoding="utf-8", timeout=180, maxread=65536
)
child.logfile = sys.stdout
prompt = re.compile(r"root@OpenWrt:[^\r\n]*#\s*")
try:
    deadline = time.monotonic() + 165
    while time.monotonic() < deadline:
        match = child.expect(
            [prompt, r"Please press Enter to activate this console",
             r"OpenWrt login:", pexpect.TIMEOUT, pexpect.EOF],
            timeout=min(45, max(1, int(deadline - time.monotonic()))),
        )
        if match == 0:
            break
        if match in (1, 2, 3):
            child.sendline("" if match in (1, 3) else "root")
        else:
            raise RuntimeError("OpenWrt QEMU closed during boot")
    else:
        raise RuntimeError("OpenWrt serial login timed out")

    serial = 0

    def run(cmd, timeout=50):
        global serial
        serial += 1
        token = f"__PGVM_{serial:03d}__"
        started = time.monotonic()
        child.sendline(f"{cmd}; x=$?; printf '\\n{token}=%s\\n' \"$x\"")
        try:
            child.expect(re.escape(token) + r"=(\d+)", timeout=timeout)
        except pexpect.TIMEOUT:
            print(
                f"VM_COMMAND_TIMEOUT serial={serial} elapsed_s={time.monotonic() - started:.2f} "
                f"budget_s={timeout} phase=completion_token command={cmd}",
                flush=True,
            )
            raise
        rc = int(child.match.group(1))
        try:
            child.expect(prompt, timeout=30)
        except pexpect.TIMEOUT:
            print(
                f"VM_COMMAND_TIMEOUT serial={serial} elapsed_s={time.monotonic() - started:.2f} "
                f"budget_s=30 phase=prompt command={cmd}",
                flush=True,
            )
            raise
        print(f"VM_COMMAND_TIMING serial={serial} elapsed_s={time.monotonic() - started:.2f} rc={rc}", flush=True)
        if rc:
            raise RuntimeError(f"VM command returned {rc}: {cmd}")
        return rc

    run(f"grep -Fxq \"DISTRIB_RELEASE='{release}'\" /etc/openwrt_release")
    run(f"command -v {pkg} && {pkg} --version")
    for package in ("procd", "busybox"):
        if pkg == "apk":
            run(f"apk info -e {package}")
        else:
            run(f"opkg status {package} | grep -q '^Status: install .* installed$'")
    run("command -v ubus && command -v uci")
    print(f"PASS: real OpenWrt {release} {pkg} package database", flush=True)

    init_script = """#!/bin/sh /etc/rc.common
START=98
USE_PROCD=1
start_service() {
    procd_open_instance first
    procd_set_param command /bin/sleep 120
    procd_set_param respawn 3600 5 5
    procd_close_instance
    procd_open_instance second
    procd_set_param command /bin/sleep 120
    procd_set_param respawn 3600 5 5
    procd_close_instance
}
"""
    # Minimal stock BusyBox has no base64 applet. Use short serial lines
    # instead of a long command that may overflow the tty input buffer.
    child.sendline("cat > /etc/init.d/pg-vm-test <<'PG_VM_INIT_EOF'")
    for line in init_script.rstrip("\n").splitlines():
        child.sendline(line)
    child.sendline("PG_VM_INIT_EOF")
    child.expect(prompt, timeout=30)
    run("chmod +x /etc/init.d/pg-vm-test")
    run("/etc/init.d/pg-vm-test start")
    run("""ubus call service list '{"name":"pg-vm-test"}' | grep -q '"first"'""")
    run("""ubus call service list '{"name":"pg-vm-test"}' | grep -q '"second"'""")
    print("PASS: real procd supports independent named instances", flush=True)
    run("/etc/init.d/pg-vm-test stop")
    run("""! ubus call service list '{"name":"pg-vm-test"}' | grep -q '"first"'""")
    print("PASS: real procd stops both named instances", flush=True)
    print("QEMU_24_10_PASS" if pkg == "opkg" else "QEMU_25_12_PASS", flush=True)

    # A disposable guest is allowed to update its own /usr/bin and init.d.
    # The host machine and user's AX6000 have no connection to these files.
    run("mkdir -p /mnt/pg-bundle")
    run("mount -t ext4 -o ro /dev/vdb /mnt/pg-bundle")
    if mode in ("podkop-install", "podkop-runtime"):
        run(f"{vm_env} sh /mnt/pg-bundle/openwrt-podkop-install.sh dependencies", timeout=240)
        run(f"{vm_env} sh /mnt/pg-bundle/openwrt-podkop-install.sh package", timeout=180)
        print("QEMU_PODKOP_INSTALL_PASS", flush=True)
        if mode == "podkop-runtime":
            run(f"{vm_env} sh /mnt/pg-bundle/openwrt-podkop-runtime.sh", timeout=240)
            print("QEMU_PODKOP_RUNTIME_PASS", flush=True)
        sys.exit(0)
    if resource_only:
        run(f"{vm_env} sh /mnt/pg-bundle/openwrt-resource-setup.sh", timeout=180)
        run(f"{vm_env} PG_VM_RESOURCE_ONLY=1 sh /mnt/pg-bundle/openwrt-real-fakeip-e2e.sh", timeout=240)
        run("sha256sum -c /tmp/pg-worker-b6.sha256")
        # procd service deletion may finish before the process has exited.
        run("(i=0; while pidof sing-box >/dev/null 2>&1; do "
            "test \"$i\" -lt 8 || exit 1; i=$((i + 1)); sleep 1; done; ! pidof sing-box)", timeout=15)
        run("""ubus -t 3 call service list '{"name":"sing-box"}' | jq -e 'type == "object" and length == 0'""")
        run("nft list tables > /tmp/pg-resource-tables && ! grep -Eq '^[[:space:]]*table inet PodkopTable[[:space:]]*$' /tmp/pg-resource-tables")
        run("test ! -e /usr/bin/podkop && test ! -L /usr/bin/podkop && test ! -e /tmp/podkop-guard-probe.lock/active && test ! -e /tmp/podkop-guard-probe.lock/active.abandoned")
        run("flock -n /tmp/podkop-guard-probe.lock/lease true")
        print("QEMU_RESOURCE_BENCHMARK_PASS", flush=True)
        sys.exit(0)
    run("test -r /mnt/pg-bundle/openwrt-installer-e2e.sh")
    run("test -r /mnt/pg-bundle/install.sh")
    run("test -r /mnt/pg-bundle/podkop-guard.init")
    run(f"{vm_env} sh /mnt/pg-bundle/openwrt-installer-e2e.sh", timeout=240)
    print("QEMU_INSTALLER_E2E_PASS", flush=True)
    # Real SRS fixture cache test runs before the worker procd smoke test,
    # while the previous fixture instance is stopped.
    run("test -r /mnt/pg-bundle/openwrt-multi-srs-e2e.sh")
    run(f"{vm_env} sh /mnt/pg-bundle/openwrt-multi-srs-e2e.sh", timeout=240)
    print("QEMU_MULTI_SRS_CACHE_E2E_PASS", flush=True)
    run("test -r /mnt/pg-bundle/podkop-guard")
    run("test -r /mnt/pg-bundle/openwrt-real-worker-e2e.sh")
    # Separate setup/deterministic fixtures from deadline and real lifecycle
    # tests. Preserve the same guest and test order; the standard workflow
    # has a 15-minute outer job budget, independent of the phase timeouts.
    # No test is skipped or retried and all runtime probe deadlines are unchanged.
    run(f"{vm_env} sh /mnt/pg-bundle/openwrt-real-worker-e2e.sh core", timeout=210)
    print("QEMU_REAL_WORKER_FIXTURES_E2E_PASS", flush=True)
    run(f"{vm_env} sh /mnt/pg-bundle/openwrt-real-worker-e2e.sh runtime", timeout=180)
    print("QEMU_REAL_WORKER_CORE_E2E_PASS", flush=True)
    run(f"{vm_env} sh /mnt/pg-bundle/openwrt-real-fakeip-e2e.sh", timeout=180)
    print("QEMU_REAL_B6_E2E_PASS", flush=True)
    run(f"{vm_env} sh /mnt/pg-bundle/openwrt-real-worker-e2e.sh finalize", timeout=30)
    print("QEMU_REAL_WORKER_E2E_PASS", flush=True)
finally:
    child.close(force=True)
