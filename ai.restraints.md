---
title: ai.restraints.md
project: han-owrt-avm
extends: ai.restraints.base.md
---

# han-owrt-avm

- Type: Bash CLI, single file (`han-owrt-avm.sh`) with an embedded device-profile table
- Purpose: Convert AVM devices from FRITZ!OS to OpenWrt from a Linux host: U-Boot over EVA,
  initramfs over TFTP, flash backup, the profile's flash steps, sysupgrade.
- Primary user: single operator (handahl), at the machine, with the device cabled to it.

Everything in `ai.restraints.base.md` applies unless narrowed here or suspended under
§ Exceptions.

---

## Node Target

| Node | Role | Runtime | Tier |
|---|---|---|---|
| hn1 (Aurora-dx) | flashing host | host bash; dnsmasq from the -dx image | verified 2026-12-12 |
| any Linux host with the dependencies below | flashing host | host bash | supported, untested |

Linux only (network namespaces). ucore nodes lack dnsmasq on the base image and the tool
needs an operator at the device.

---

## Dependency Floors

| Dependency | Minimum (fail) | Preferred (warn) | Reason |
|---|---|---|---|
| bash | 5.0 | 5.2 | empty-array expansion under `set -u`, `mapfile` |
| iproute2 | netns support | current | namespace, `ip -n`, `ip netns pids`, `ip route get` |
| util-linux `setpriv` | `--reset-env` | current | drop to the operator inside the namespace |
| dnsmasq | TFTP + `--user` | current | TFTP-only server, drops root after binding port 69 |
| python3 | 3.11 | current | `eva_ramboot.py`; `-I` implies safe path from 3.11 |
| OpenSSH client | `scp -O` | current | dropbear in the initramfs has no sftp-server |
| curl | `--proto`, `--tlsv1.2` | current | fetch |
| jq | 1.6 | current | `.versions.json`, `profiles.json` |
| sudo or doas | — | sudo | privileged steps (§ Exceptions) |

Floors are declared, not yet checked at runtime (see Known Gaps).

---

## Scope

### In Scope

- `detect`: list wired NICs, protect the egress NIC(s), pick the flashing NIC
- `models`: list device profiles and their verification status
- `fetch`: release index, target `profiles.json` + `sha256sums`, the device's initramfs and
  sysupgrade images, the profile's U-Boot, `eva_ramboot.py`; sha256 verification
- `boot`: namespace, TFTP, EVA upload, wait for the RAM image
- `backup`: raw MTD partitions (except `ubi`) and UBI volumes, sha256-checked, files 0600
- `install`: preflight, verified-profile gate, typed confirmation, profile steps, sysupgrade,
  post-reboot verification
- `teardown`: return the NIC, delete the namespace
- `run`: the above in order, with prompts at physical steps
- Device profiles for: FRITZ!Box 7530 (verified), FRITZ!Box 7520 (unverified)

### Out of Scope

- Profiles for devices not at hand; a profile is added when hardware is available to verify it
- EVA flows other than `eva_image=uboot` (lantiq/ath79 initramfs-via-EVA, direct EVA flashing)
- Any OpenWrt configuration after flashing (WAN, VDSL, VLAN, modem bridge, Wi-Fi, passwords)
- Upgrading an already-flashed OpenWrt (`sysupgrade`/`owut` on the device)
- Releases older than the current oldstable; snapshots
- Restoring FRITZ!OS (AVM recovery tool)
- Modifying network-manager profiles, firewall zones or host routes
- Running unattended or under systemd

---

## Security Model

### Threat Model

Local, same-user execution on a workstation with sudo or doas. Adversaries considered:
operator error (wrong NIC, wrong device, wrong profile, unplugging mid-flash), corrupted or
substituted downloads, a device on the flashing link that is not the expected one, a
malformed profile entry.

### Failure Posture (narrows base § 3)

- Nothing is written to the device's flash until every preflight check passes and the
  operator types the confirmation: board listed in the release's `supported_devices`, RAM
  image (no overlay), every partition the profile names, upload hashes, `sysupgrade -T`,
  recorded backup, verified profile (or `--unverified`).
- A malformed profile stops the tool before any action and names the defect.
- A step that fails after the flash was written says the device must stay powered and how to
  continue; `install` is safe to re-run (absent volumes are skipped, U-Boot rewritten).
- A failure leaves the session in place and says so; only `teardown` removes it.
- Backup items are reported per item; an incomplete backup is kept on disk but not recorded.

### Secrets

None handled by the tool. Backups contain the FRITZ!OS configuration and are written 0600 in
0700 directories.

### Network Access

| Destination | Purpose | Trigger |
|---|---|---|
| downloads.openwrt.org | `.versions.json`, target `profiles.json` + `sha256sums`, images, U-Boot | explicit `fetch`/`run` |
| raw.githubusercontent.com (openwrt/openwrt) | `eva_ramboot.py` at pinned commit | explicit `fetch`/`run` |
| 192.168.178.1, 192.168.1.1 on the flashing link | EVA FTP, TFTP, ssh to the device | `boot`, `backup`, `install` |

`detect` performs route lookups (`ip route get` to 9.9.9.9 / 2620:fe::9) that send no
traffic. The flashing link exists only inside namespace `hanowrtavm`.

### Authorization and Mutable Set

- `$XDG_CACHE_HOME/han-owrt-avm/` (`versions.json`, `<release>/<target>/…`, `eva_ramboot-<ref>.py`)
- `$XDG_STATE_HOME/han-owrt-avm/` (session file, boot logs)
- `$XDG_DATA_HOME/han-owrt-avm/backup/` (flash backups; never deleted by the tool)
- `$XDG_RUNTIME_DIR/han-owrt-avm/`, or a private `mktemp -d` under `$TMPDIR` when no runtime
  dir exists (removed when the command ends): TFTP root, dnsmasq pid file
- Network namespace `hanowrtavm`, and for its lifetime the selected NIC's namespace
  membership and addresses `192.168.178.10/24`, `192.168.1.70/24`
- The device's flash, limited to the profile's `steps` and the sysupgrade target
- `teardown` removes only a namespace recorded in the session file.

---

## Determinism

- Egress NICs (never moved): the device of `ip route get` for a public v4/v6 address, plus
  the lowest-metric default route of the main table per family.
- Flash NIC: picked automatically only when exactly one free wired NIC exists and no other
  candidate has a default route; otherwise `--iface`, or the numbered pick in `run` (base § 8).
- Profile: exact match on section name or alias; none or several → list and fail.
- Release: default is `stable_version` from `.versions.json`; it must appear in
  `versions_list`, be no older than `oldstable_version`'s series, and meet the profile's
  `min_release`.
- Images: the single `filesystem=initramfs` and the single `type=sysupgrade` +
  `filesystem=squashfs` image of the profile's device in the release's `profiles.json`;
  hashes from the release's `sha256sums`; `eva_ramboot.py` by pinned commit and hash.
- Device identity: `/tmp/sysinfo/board_name` ∈ the release's `supported_devices`.
- Profiles are data: allowlisted keys and values; flash steps from a fixed vocabulary
  (`mtd_write:uboot:<part>`, `ubi_rmvol:<vol>`, `sysupgrade`) rendered by the engine.

---

## Exit Status

As base § 4.

---

## Performance

- `boot`: bounded by the device (EVA window, TFTP, initramfs boot), observed 106 s on a 7530.
- `backup`: 121 MiB on a 7530 over 1 GbE, read twice (copy + on-device hash).
- `install`: 3–7 min including the reboot. Whole `run` on hn1: about 5 min.

---

## Exceptions

| Base clause | Suspended for | Reason | Containment |
|---|---|---|---|
| § 7 user-level only | namespace setup/teardown, NIC move and addressing, dnsmasq start | network namespaces and TFTP port 69 need root | `sudo` or `doas` via `_priv` with argv arrays only; dnsmasq: `--port=0`, no DHCP, `-C /dev/null`, bound to the flashing NIC, `--user` drops to the operator; every other process in the namespace runs as the operator via `setpriv` |
| § 11 interface stability | AVM EVA bootloader protocol | undocumented by AVM; no other way to load U-Boot | only `_eva_loop` calls `eva_ramboot.py`, pinned to commit `f0a60eee` with sha256; breakage surfaces as an EVA timeout with log files |
| § 13 non-interactive by default | `boot`, `install`, `run` | the operator must power-cycle the device and confirm an irreversible write | `_require_tty` at entry; `detect`, `models`, `fetch`, `backup`, `teardown` stay non-interactive |

---

## Known Gaps

| Gap | Status |
|---|---|
| `sha256sums` GPG signature not verified (HTTPS + hashes only) | open |
| Dependency floors not checked at runtime | open |
| `run0` not supported (asks for authorisation on every call) | open |
| FRITZ!Box 7520 profile unverified on real hardware | open — verify when a unit is at hand |
| Hosts other than hn1 untested (Debian-family exercised in a harness only) | open |
| v1 cache layout (`<release>/` without target) is not migrated; old directories stay until removed by hand | open |

---

## Amendment Log

| Date | Class | Sections | Change | Status |
|---|---|---|---|---|
| 2026-12-12 | Extension | all | Initial scope, security model, exceptions | ratified by first real flash (hn1, 7530, 25.12.5) |
| 2026-12-12 | Extension | Node Target, Scope, Network Access, Determinism | Host-agnostic Linux; sudo or doas; runtime-dir fallback; release index and `profiles.json` replace hardcoded release, image names and board name; engine + embedded profiles; `models` | **ratify** |
| 2026-12-12 | Narrowing | Scope, Determinism, Failure Posture | Releases older than oldstable refused; unverified profiles cannot install without `--unverified` (7520 now gated) | **ratify** |
| 2026-12-12 | Fix | Determinism | Egress detection by route lookup + lowest-metric default instead of "any default route" (false refusal when FRITZ!OS DHCP gave the flash NIC a route); per-lookup failure no longer aborts detection | logged |
| 2026-12-12 | Narrowing | Secrets, Mutable Set | Backup files 0600 | **ratify** |
