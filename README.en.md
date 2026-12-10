# podkop-guard

[Русский](README.md)

A small OpenWrt helper that keeps a validated **Last Known Good (LKG)** snapshot for [Podkop](https://github.com/itdoginfo/podkop) Community Lists and helps survive a bad cold start when GitHub/`raw.githubusercontent.com` is unavailable.

The project originated from a real failure: Podkop could not download part of its lists, required IP subnets were missing from `PodkopTable/podkop_subnets`, and after `/tmp` was lost sing-box could be left without its remote rule-set cache. Some domain-routed services still worked while applications connecting directly to IP addresses failed.

`podkop-guard` does not replace or patch Podkop. It keeps a separately validated safety snapshot and only updates it after the full validation pipeline succeeds.

This is an independent project and is not part of or affiliated with Podkop.

### Diagnostic scope (experimental branch)

Guard evaluates local sing-box/Podkop health independently of external WAN/VPN/DoH reachability. `HEALTHY_SAMPLED` is not proof of client Internet access; `SUSPECT` and `CONFIRMED` authorize no intervention in observe-only mode. The exploratory `watchdog-evidence` and `watchdog-classify` commands have moved to test-only code; `watchdog-procd-follow` has been removed. They are not part of the installed worker. The bounded `watchdog-procd-monitor` remains for compatibility research. Recovery and fail-open are not implemented.

### Stage B4.1: manually bounded local diagnostic

`watchdog-check` (default 8s) and `watchdog-check-bounded [seconds]` share a probe lease and isolation wrapper. The internal diagnosis runs under `setsid` in a verified diagnostic session; there is no unbounded public entry. A deadline of 3–120 seconds kills **only the isolated diagnostic process group** on expiry and returns `UNKNOWN reason=probe_hard_deadline`, never confirmed failure. Temporary files use RAM (`/tmp`). If process isolation cannot be verified, the check fails conservatively with `UNKNOWN` and no unsafe group signal.

**Stage B4.2 (experimental branch):** `watchdog-monitor` and opt-in `watchdog-observe` now use the bounded probe instead of a direct blocking check. Deadline expiry yields only `UNKNOWN` and resets the suspect streak. The resident deadline is restricted to 3–20s relative to procd's 30s stop timeout. The timer is created before releasing the probe and cancelling it reaps its sleep child. Short polling falls back to integer `sleep 1` on BusyBox builds without fractional sleep. B5.1 uses private FIFOs and integer `read -t` where supported by ash for event-driven PID/armed/result waits; marker files and the independent deadline remain authoritative. Unsupported shells retain polling. TERM/KILL scenarios were added to CI and QEMU. Not installed on Redmi AX6000; recovery/fail-open remain absent.

### Stage B3 — local DNS, loopback and conntrack (experimental)

`watchdog-check` accepts FakeIP only for the **exact queried name** `fakeip.podkop.fyi`, and distinguishes real DNS replies `NXDOMAIN`, `SERVFAIL`, `REFUSED` from a DNS timeout. Error responses are not considered a hung sing-box; they yield `UNKNOWN`.

A timeout is evaluated against `nf_conntrack_count/max`: saturated conntrack produces `UNKNOWN reason=conntrack_pressure`, while missing/invalid counters produce `UNKNOWN reason=conntrack_unverified`. Local ICMP to `127.0.0.42` is only a supplemental control: it must previously succeed for the **same sing-box PID** returning FakeIP before a later ICMP failure can suppress DNS-hang suspicion. If ICMP was always filtered, it is not treated as failure; up to five baseline attempts per PID. The control resets across PID transitions. A missing process is reconciled a second time against procd to exclude a fast respawn race.

This remains strictly `observe-only`: no recovery/fail-open, WAN/VPN/DoH external probes or dependency on Failover/NetGuard. The installed AX6000 worker is unchanged. Negative scenarios run in CI and under real OpenWrt BusyBox ash inside QEMU.

### Stage B2: bounded procd event subscription and reconciliation (experimental)

`watchdog-procd-monitor [cycles] [interval]` is a **manual-only, bounded**, read-only event supervisor: it subscribes to `ubus -S subscribe service`, detects `ubusd` changes using PID + process start time, rebinds if the subscriber dies, and independently reads a fresh `watchdog-procd-snapshot` each cycle. A bounded RAM-backed FIFO is created in `/tmp` and removed at exit. Missed events cannot be recovered: **history=INCOMPLETE always**, including after a successful resubscription or healthy snapshot. A PID change without a captured event is logged as `state_change=UNEXPLAINED`, never as a confirmed crash.

Observed respawn/fail events are diagnostics only; when local Podkop maintenance is detected they are marked `diagnosis=MAINTENANCE`. The bounded monitor supports 1–30 cycles with 1–30 second interval. No UCI writes, service signals, restart, VPN switching or fail-open are performed. The subscriber is expected to be terminated on exit. This is still experimental until independent QEMU and hardware acceptance.

### Stage B1: procd event diagnostics without process control

Experimental `watchdog-procd-event` reads **one JSON event line** from `ubus -S subscribe service` on stdin. It recognizes only `sing-box` / `sing-box.main`, mapping `instance.respawn` to `RESPAWN_REPORTED` and `instance.fail` to `CRASH_LOOP_REPORTED`. Routine start/stop and unrelated services are not treated as crashes. Malformed events are `UNKNOWN`, with no raw event echoed to logs; every result is `action=none`.

`watchdog-procd-snapshot` independently reconciles the current procd instance through `ubus service list`: `RUNNING`, `STOPPED`, `UNREGISTERED`, or `UNKNOWN`. Exit codes alone do not establish a crash cause. This **does not yet subscribe continuously** or handle `ubusd` restart/event loss; those steps require further testing. The real `/usr/bin/sing-box` is distinguished from offline validation processes. Nothing is wired to the persistent observer or recovery, and no processes are signalled or restarted.


## Status

Current stable version: **0.2.4**.

> The experimental `feature/watchdog-observe-only` branch includes `podkop-guard watchdog-check` (one-shot read-only probe) and `podkop-guard watchdog-monitor [cycles] [interval_seconds]` (bounded RAM-only observations, default 6 samples every 20s). `CONFIRMED` denotes repeated local evidence, not proof of a network outage cause. No restart, service stop, or persistent fault counters. A **continuous observe-only** `watchdog-observe` command and independent procd instance have been drafted, **disabled by default** unless `podkop_guard.settings.watchdog_enabled=1` is explicitly set. Continuous mode logs only on state changes. Hardware observation was completed on Redmi AX6000/OpenWrt 24.10.5 on 13–20 November 2026. This is still not a v0.3.0 release; other devices require independent backup and a controlled rollout.

> **Experimental installer:** supports `opkg`/`apk` (OpenWrt 24.10/25.12), same-filesystem staging and checked rollback of worker/init files and prior running/enabled state on handled errors. File replacement during upgrade or rollback requires verified disappearance of the procd registration and observed PIDs. Ambiguous state blocks replacement; incomplete rollback retains temporary backups. Tested with shell fixtures and real procd in isolated OpenWrt 24.10.5/25.12.6 QEMU guests using fixture worker processes. This is **not power-failure atomic** or protection against arbitrary concurrent starts. Package installation and optional LuCI changes are outside rollback; persistent LKG is not removed. The stable `v0.2.4` installer targets `opkg`. Use the development installer only for controlled tests with a pinned SHA and independent backup.

Experimental worker and installer report **`0.3.0-dev`** and require an explicit SHA-pinned `PODKOP_GUARD_BASE_URL`. Watchdog is opt-in. The current candidate has passed laboratory CI/QEMU tests, but has not yet been tested on physical hardware. The 13–20 November 2026 AX6000 observe-only pilot used an earlier revision.

**Controlled upgrade:** setting `PODKOP_GUARD_SKIP_LUCI=1` explicitly disables optional `luci-app-commands` installation and any `luci` UCI modifications. It does **not** prevent worker/init replacement or the Guard service restart. Keep a separate persistent backup of the old worker, init, service state and LKG before upgrading; the installer's transactional backups reside in `/tmp` only.

**Safe installer audit:** `PODKOP_GUARD_PREFLIGHT_ONLY=1` validates downloaded worker/init, version, syntax, installed package manager/dependencies and current `running/enabled`. It does not replace binaries, modify UCI, install packages or stop any service. Temporary downloaded files remain under `/tmp` and are removed. The experimental `0.3.0-dev` installer has **no default download URL**; it requires an explicit commit-pinned `PODKOP_GUARD_BASE_URL`. The stable `v0.2.4` installer remains separate. `PREFLIGHT_PASS` validates preconditions only, **not** a subsequent live installation or rollback. The installer requires `flock`, `ubus` and `jq`; `setsid` availability and supported Watchdog probe isolation require separate target-device checks. Temporary maintenance locks do not change installed files.

Validated real-world configurations:

| Device | OpenWrt | Podkop | sing-box | Community Lists | Validated |
| --- | --- | --- | --- | ---: | --- |
| Cudy TR3000 v1 | 24.10.5 | 0.7.21 | 1.12.22 | 14 | full `refresh-test`/`refresh`, Local Subnet LKG, offline cache validation, LuCI, reboot/cold start |
| Cudy TR3000 v1 | 24.10.4 | 0.7.22-r1 | 1.12.22-r1 | 14 | full pipeline, VPN download fallback, orphan-validator fix, two reboots |
| Xiaomi Redmi Router AX6000 (stock layout) | 24.10.5 | 0.7.21-r1 | 1.12.22-r1 | 21 | full pipeline, cache restore, Local Subnet LKG, reboot and controlled WAN bounce |

These results validate the listed configurations, not every OpenWrt, Podkop, or sing-box version. Upstream Community Lists change over time, so CIDR counts, SRS contents, and file sizes are not constants.

## What it does

The project has two independent functions.

### 1. Recovery after reboot/power loss

Podkop/sing-box normally uses:

```text
/tmp/sing-box/cache.db
```

`/tmp` is volatile. `podkop-guard` keeps a validated copy on flash:

```text
/etc/podkop-guard/cache.db
```

Its init service runs at `START=98`, immediately before Podkop (`START=99` on the tested versions), and restores the cache into `/tmp` before Podkop starts.

If sing-box is already running, boot restore does not overwrite the live cache.

### 2. Periodic validated LKG refresh

After boot the same service starts a lightweight procd worker:

- startup grace: 300 seconds;
- state check: once per hour;
- successful LKG refresh: no more than once per 24 hours;
- preparation failures do not publish; handled publication failures trigger checked rollback, with another attempt one hour later unless a commit marker blocks it.

Most of the time the worker sleeps. Heavier `jq`/`sing-box` work runs through `nice -n 10`.

## Persistent state

```text
/etc/podkop-guard/lkg.srs
/etc/podkop-guard/lkg-subnets.lst
/etc/podkop-guard/cache.db
```

- `lkg.srs` — combined validated binary SRS built from current `podkop.main.community_lists`;
- `lkg-subnets.lst` — a normal Podkop Local Subnet List containing only unconditional `ip_cidr` values;
- `cache.db` — validated sing-box remote rule-set cache for cold starts.

The `cache.db` mtime is also the marker of the last fully successful refresh. Snapshot age is read with BusyBox `date -r FILE +%s`; no separate timestamp file or `stat`/coreutils dependency is needed.

## Refresh pipeline

For every current Community List, `podkop-guard` downloads:

```text
https://github.com/itdoginfo/allow-domains/releases/latest/download/<list>.srs
```

It first tries a normal `curl` with strict timeouts. If that fails and the main section is in VPN mode, it retries once through the current `podkop.main.interface` using `curl --interface`. Both `podkop.main.connection_type` and `podkop.main.type` are understood for UCI compatibility.

If any required SRS cannot be downloaded, refresh aborts before publication. All candidates must pass validation.

Before persistent LKG data is replaced, every stage below must succeed:

```text
ALL current Community SRS downloaded
        ↓
each SRS successfully decompiled by installed sing-box
        ↓
all rules combined
        ↓
compile → candidate lkg.srs → decompile
        ↓
canonical JSON before/after matches byte-for-byte
        ↓
candidate lkg-subnets.lst built
        ↓
candidate cache.db copied from live sing-box
        ↓
offline cold-start test with intentionally dead download path
        ↓
only then commit to flash
```

The cache test starts a separate sing-box instance. All expected Community rule-sets are configured as remote while their download detour points to intentionally dead SOCKS `127.0.0.1:9`. Persistent LKG is only replaced after that validator starts successfully.

## Conditional CIDRs

A plain Podkop Local Subnet List can only store IP/CIDR values and cannot preserve conditions such as `network` or `port_range`. `podkop-guard` therefore exports only `ip_cidr` values from unconditional rules. Conditional CIDRs are skipped with a warning instead of being silently broadened.

## Requirements

Required components:

- Podkop;
- sing-box;
- `curl`;
- `jq`;
- OpenWrt with `opkg`;
- standard BusyBox tools: `nice`, `date` with `-r` support, `sort`, `cmp`, `logger`, `mktemp`, `grep`, `tail`, `touch`, `sync`.

If `curl` or `jq` is missing, the installer attempts to install it automatically.

### LuCI

LuCI integration is optional:

- when LuCI is already present, the installer checks `luci-app-commands` and attempts to install it if needed;
- four named Custom Commands are then created;
- failure to install `luci-app-commands` does not fail the core guard installation;
- headless OpenWrt systems do not pull LuCI packages;
- uninstall removes only the guard's UCI command sections and leaves `luci-app-commands` installed.

## Installation

For a stable version, use the installer from the release tag. It installs worker/init files from the same tag, so the installation is reproducible and does not depend on future changes to `main`.

With `curl`:

```sh
curl -fsSL https://raw.githubusercontent.com/SVTagan/podkop-guard/v0.2.4/install.sh \
  -o /tmp/podkop-guard-install.sh && \
sh /tmp/podkop-guard-install.sh
```

Or with `uclient-fetch`:

```sh
uclient-fetch -q -O /tmp/podkop-guard-install.sh \
  https://raw.githubusercontent.com/SVTagan/podkop-guard/v0.2.4/install.sh && \
sh /tmp/podkop-guard-install.sh
```

On first installation the service deliberately remains **STOPPED + DISABLED**. Build and validate the initial LKG first.

For deliberate testing of another branch or mirror, the source can be overridden with `PODKOP_GUARD_BASE_URL`; normal users do not need this.

## First setup

Make sure Podkop and sing-box currently work, then run:

```sh
podkop-guard refresh-test
podkop-guard refresh
```

Add the generated file once to the `main` section as a normal Local Subnet List:

```sh
if ! uci -q get podkop.main.local_subnet_lists 2>/dev/null \
  | tr ' ' '\n' \
  | grep -Fxq '/etc/podkop-guard/lkg-subnets.lst'; then
    cp -p /etc/config/podkop /etc/config/podkop.pre-podkop-guard
    uci add_list podkop.main.local_subnet_lists='/etc/podkop-guard/lkg-subnets.lst'
    uci commit podkop
fi
```

Reload Podkop once:

```sh
/etc/init.d/podkop reload
```

Verify the services you care about, then enable/start the guard:

```sh
/etc/init.d/podkop-guard enable
/etc/init.d/podkop-guard start
```

## Upgrading podkop-guard

Running a newer installer over an existing installation preserves persistent LKG and the current service state. If the guard was enabled/running, the installer restores that state after replacing worker/init.

Useful post-upgrade checks:

```sh
podkop-guard version
podkop-guard status
podkop-guard verify-lkg
```

## CLI

```text
podkop-guard status
podkop-guard verify-lkg
podkop-guard derive-subnets
podkop-guard refresh-test
podkop-guard refresh
podkop-guard cache-restore
podkop-guard boot-restore
podkop-guard version
```

`daemon` is intended for procd and normally should not be started manually.

## LuCI Custom Commands

On a normal LuCI installation the installer creates:

```text
Podkop Guard: Status       → /usr/bin/podkop-guard status
Podkop Guard: Verify LKG   → /usr/bin/podkop-guard verify-lkg
Podkop Guard: Refresh Test → /usr/bin/podkop-guard refresh-test
Podkop Guard: Refresh LKG  → /usr/bin/podkop-guard refresh
```

The sections use stable `podkop_guard_*` names, so reinstalling does not create duplicates. `param=0` and `public=0` are enforced, while an existing user-customized `description` is preserved.

## Podkop cold-start diagnostics

During v0.2.4 validation on Redmi AX6000 we observed a state that **did not indicate guard LKG/cache corruption**, but appeared after cold boot while Podkop's native WAN interface monitoring was enabled.

Observed sequence:

- `podkop.settings.enable_badwan_interface_monitoring='1'`;
- `podkop.settings.badwan_reload_delay='2000'`;
- after reboot Podkop and sing-box were running, Telegram CIDRs were present in `PodkopTable/podkop_subnets`, and persistent/runtime cache checks passed, but Telegram could still fail;
- in one bad state sing-box logged Telegram connections through `direct-out`; during another reboot with a longer delay, early connections through the correct `main-out` returned `network is unreachable` while `awg0` was not ready yet;
- `podkop-guard refresh-test`, executed while the bad state was present, successfully passed offline cold-start validation using the current runtime cache;
- increasing `badwan_reload_delay` to `20000` produced a clean cold boot;
- disabling `enable_badwan_interface_monitoring` also produced a clean cold boot;
- on this specific configuration a controlled `ifdown wan; sleep 10; ifup wan` restored both `wan` and `awg0`, while Podkop kept working without a manual reload.

This observation **does not prove a specific root cause inside Podkop**. It is consistent with the class of behavior described in open upstream issue [itdoginfo/podkop#360](https://github.com/itdoginfo/podkop/issues/360), which discusses a possible race between an unfinished `podkop start` and a `podkop reload` triggered by `WAN up`. We do not claim our case is definitively the same bug.

If Podkop appears to be running after a cold start but only some routed services fail, useful checks are:

```sh
uci -q get podkop.settings.enable_badwan_interface_monitoring
uci -q get podkop.settings.badwan_reload_delay
logread | grep -Ei 'podkop|sing-box' | tail -n 100
```

A practical diagnostic step is to increase `badwan_reload_delay` first and retest. Disable WAN monitoring only if you understand its purpose and have separately verified that your own setup recovers correctly after WAN loss/return without that trigger.

## Logs

```sh
logread | grep podkop-guard
```

No persistent log file is written to flash.

## Runtime cost

In normal operation:

- one sleeping `ash` process under procd;
- one cheap LKG age check per hour;
- roughly once per day, SRS downloads and several seconds of validation;
- heavier work runs with reduced CPU priority (`nice -n 10`);
- candidate flash writes start only after successful validation; handled publication errors trigger checked rollback.

If GitHub is unavailable, the worker makes one direct request and at most one VPN retry for the first required file that fails, then sleeps for another hour.

## What podkop-guard intentionally does NOT do

- does not patch Podkop;
- does not change `community_lists`;
- does not enable Podkop `download_lists_via_proxy`;
- does not switch VPN tunnels;
- does not reload/restart Podkop during refresh;
- does not use cron;
- does not implement NORMAL/FALLBACK modes;
- does not keep the live sing-box cache on flash;
- does not run a local HTTP server.

Podkop remains responsible for normal routing and its own standard list updates.

## Limitations

The current implementation targets `podkop.main.community_lists`.

If the Community List set changes while the current LKG is less than 24 hours old, run `podkop-guard refresh` manually instead of waiting for the next scheduled refresh. The experimental version rechecks the normalized selection before publication but does not lock external UCI writers. An empty selection or no unconditional CIDRs preserves the previous LKG; when deliberately removing networks, separately review the attached Podkop Local Subnet List.

Automatic LKG preserves the historical enabled behavior on a missing or unreadable `lkg_enabled`; explicit `0` or a successfully read invalid value disables it. Watchdog requires a successfully read `watchdog_enabled=1`. Verify the effective procd instances after changing settings. `watchdog-procd-monitor` is a laboratory command, not for use on a production router. A missing sing-box alone yields `UNKNOWN`, not authorization for recovery.

A full LKG refresh uses intermediate SRS/JSON, cache copies and a validator; there is no hard RAM/tmpfs/overlay ceiling. Watchdog resource measurements do not establish full-refresh memory requirements.

VPN download fallback is only used when the `main` section is detected as VPN mode and `podkop.main.interface` is configured.

The `START=98 → Podkop START=99` ordering was verified on the versions listed above. Check init ordering again after major Podkop upgrades.

LKG files are published by separate renames. Checked rollback on handled failures is not a crash-atomic generation guarantee after SIGKILL or power loss. In the experimental version, `status` reports `lkg_commit_marker=present` when `.refresh-rollback` exists (publication is in progress or needs inspection). The marker blocks persistent refresh and derive-subnets and is never removed automatically on an unresolved commit. Cache restore remains best-effort and warns when the marker exists; this is not proof of generation integrity. If the marker exists outside an active refresh, preserve the files and backups for manual inspection before resuming writes.

Restore requires a regular root-owned `/tmp/sing-box` directory without group/world write permission. Before manual restore, stop sing-box and prevent a concurrent start: the final PID check is not a shared lifecycle lock with Podkop.

The project cannot guarantee recovery from a corrupted persistent LKG or future incompatible changes to sing-box cache/rule-set formats.

## Changelog

See [CHANGELOG.md](CHANGELOG.md).

## License

The experimental watchdog branch uses GPLv3 for the combined work; see [LICENSE](LICENSE). The original MIT notice is preserved in [LICENSE.MIT](LICENSE.MIT), and upstream attribution is in [THIRD_PARTY.md](THIRD_PARTY.md).
