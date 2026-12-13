# han-owrt-avm

Flash OpenWrt onto AVM FRITZ! devices from a Linux machine, through a spare wired NIC.

It loads U-Boot into the device over AVM's EVA bootloader, boots the OpenWrt initramfs over
TFTP, backs up the device's whole flash, and then runs the flash steps for that model plus
`sysupgrade`.

For the whole session the flashing NIC is moved into its own network namespace. Your network
manager, firewall and routing never see the device, and the NIC that carries your internet
traffic is never touched.

```
han-owrt-avm run --model 7530
```

Verified on real hardware: FRITZ!Box 7530, OpenWrt 25.12.5, from hn1 (Aurora-dx). The whole
run took about 5 minutes.

---

## Supported devices

| Profile | Device | Status |
|---|---|---|
| `fritzbox-7530` (`7530`) | FRITZ!Box 7530 | verified 2026-12-12, 25.12.5, hn1 |
| `fritzbox-7520` (`7520`) | FRITZ!Box 7520 | unverified — boot and backup work; install needs `--unverified` |

`han-owrt-avm models` prints the current table.

OpenWrt supports about 25 AVM devices, but they install in different ways. A model gets a
profile here once one is at hand to verify it. See
[Adding a device](#adding-a-device).

## Supported releases

The default is the current stable release, read from
`downloads.openwrt.org/.versions.json`.

Any published release from oldstable onward is accepted (24.10.x and 25.12.x as of
December 2026). A profile can set a later minimum.

Older releases and snapshots are refused.

---

## Requirements

**Host:** any Linux machine. Network namespaces are Linux-only.

**Commands:**

| Command | Debian/Ubuntu | Fedora | Arch |
|---|---|---|---|
| `ip` | iproute2 | iproute | iproute2 |
| `setpriv` | util-linux | util-linux | util-linux |
| `dnsmasq` | dnsmasq-base | dnsmasq | dnsmasq |
| `python3` | python3 | python3 | python |
| `ssh`, `scp` | openssh-client | openssh-clients | openssh |
| `curl`, `jq` | curl, jq | curl, jq | curl, jq |
| `sudo` or `doas` | — | — | — |

- On Aurora-dx, dnsmasq comes with the image (it is a libvirt dependency).
- With doas, put `persist` in `doas.conf`. Otherwise you are asked for a password at every
  privileged step.
- `run0` is not supported, for the same reason: it asks for authorisation on every call.

`han-owrt-avm detect` reports anything that is missing.

**Hardware:**
- A second wired NIC, built-in or USB, cabled to one of the device's **LAN** ports (not WAN
  or DSL).
- Physical access to the device's power plug: the procedure power-cycles it.

---

## Quick start

```bash
han-owrt-avm detect              # which NIC would be used — read-only
han-owrt-avm run --model 7530    # guided: fetch → boot → backup → install → teardown
```

`run` asks for anything it can't decide itself (the NIC, the model), shows the plan, and
pauses at each physical step:

1. **Unplug the device's power.** The tool waits until the link goes down.
2. **Plug it back in.** As soon as the link comes up, U-Boot is handed to EVA. U-Boot then
   pulls the OpenWrt initramfs over TFTP, and OpenWrt boots into RAM.
3. **Backup.** Every flash partition and UBI volume is copied and checked against a sha256
   computed on the device.
4. **Confirm.** Type the model number. Nothing is written to flash before this.
5. **Install.** U-Boot is written, the AVM firmware volumes are removed, `sysupgrade` runs,
   the device reboots, and the tool checks that the new release is running from flash.
6. **Teardown.** The NIC goes back to the host.

When it finishes, LuCI is at <http://192.168.1.1/>. Set a root password first.

### One step at a time

```bash
han-owrt-avm fetch   --model 7530             # download + verify; works offline afterwards
han-owrt-avm boot    --model 7530             # OpenWrt in RAM, nothing written
han-owrt-avm backup
han-owrt-avm install                           # irreversible
han-owrt-avm teardown
```

Each command picks up the session left by the previous one. If a step fails, the session
stays in place: fix the cause and re-run that step, or end the session with `teardown`.

---

## Commands

| Command | Does | Writes to the device |
|---|---|---|
| `detect` | Lists wired NICs and picks the flashing NIC | no |
| `models` | Lists the device profiles | no |
| `fetch` | Downloads the release index, `profiles.json`, `sha256sums`, images, U-Boot and `eva_ramboot.py`, and verifies them | no |
| `boot` | Namespace, TFTP, EVA, boots OpenWrt into RAM | no |
| `backup` | Copies the flash to this machine | no |
| `install` | Runs the profile's flash steps and `sysupgrade` | **yes, irreversible** |
| `teardown` | Returns the NIC and deletes the namespace | no |
| `run` | All of the above, guided | yes, after confirmation |

Common options:
- `--model` takes a profile name or alias.
- `--release` sets the OpenWrt release (default: current stable).
- `--iface` names the flashing NIC.
- `--unverified` allows installing with an unverified profile.
- `--skip-backup` installs without a recorded backup.
- `-v`, `-q`, `--no-color` control output.

`han-owrt-avm <command> --help` has the details. The tldr page is `han-owrt-avm.md`.

---

## How the flashing NIC is chosen

| Role in `detect` | Meaning | Used? |
|---|---|---|
| `egress (kept)` | Carries your internet traffic: the NIC from `ip route get` to a public address, plus the lowest-metric default route | never |
| `has default route` | Has a default route but is not the egress NIC, e.g. a lease from the device's own DHCP | only with `--iface` or the pick in `run` |
| `free` | Wired, physical, no default route | picked automatically if it is the only one |
| `enslaved (skipped)` | Part of a bridge or bond | never |

A NIC is chosen automatically only when the choice is unambiguous. A FRITZ!Box running
FRITZ!OS or OpenWrt hands the cabled NIC a default route, so in practice you name it:

```bash
han-owrt-avm run --model 7530 --iface enp0s13f0u1u4u4
```

---

## Safety model

- **Isolation.** The NIC lives in namespace `hanowrtavm` for the whole session, with
  addresses 192.168.178.10/24 and 192.168.1.70/24. These are the addresses EVA, U-Boot and
  OpenWrt expect, so they work no matter what subnets your LAN uses.
- **Least privilege.** Root (via sudo or doas) is used only to:
  - create and delete the namespace,
  - move and address the NIC,
  - start dnsmasq.

  dnsmasq runs TFTP only (no DNS, no DHCP), is bound to that one NIC, and drops to your user
  right after binding port 69. eva_ramboot, ssh and scp run as you inside the namespace.
- **Verified inputs.** Images and U-Boot are checked against the release's `sha256sums`.
  `eva_ramboot.py` is pinned to an OpenWrt commit and its hash.
- **Preflight before any write.** `install` checks all of these first:
  - the board name is one the release lists for this device,
  - the device runs from RAM,
  - its flash layout matches the profile,
  - the uploaded files match their hashes,
  - `sysupgrade -T` accepts the image,
  - a complete backup exists,
  - the profile is verified.
- **Typed confirmation.** For a verified profile you type the model number; for an
  unverified one, the full profile name.
- **Safe to re-run.** If `install` fails after writing U-Boot, the device keeps running from
  RAM. Keep it powered and run `install` again: volumes that are already gone are skipped.

---

## Files

| Path | Contents |
|---|---|
| `~/.cache/han-owrt-avm/` | `versions.json`, `<release>/<target>/` (images, `profiles.json`, `sha256sums`), `eva_ramboot-<ref>.py` |
| `~/.local/share/han-owrt-avm/backup/<date>-<MAC>/` | Flash backups with `MANIFEST.sha256`. Files are 0600 because they contain the FRITZ!OS configuration (Wi-Fi keys, probably DSL/VoIP credentials). Never deleted by the tool. |
| `~/.local/state/han-owrt-avm/` | Session file, boot logs (dnsmasq, EVA attempts) |
| `$XDG_RUNTIME_DIR/han-owrt-avm/` | TFTP root and dnsmasq pid file during `boot`. Falls back to a private temp directory if there is no runtime dir. |

XDG variables are respected.

The cache from the first version (`~/.cache/han-owrt-avm/<release>/` without a target
subdirectory) is not used any more and can be deleted.

---

## After flashing

Teardown gives the NIC back to the host's network manager. The device now runs OpenWrt's DHCP
server on 192.168.1.0/24, so that connection may pick up a second default route. Check:

```bash
ip route
```

If you see a default route via 192.168.1.1, keep it from competing with your uplink
(NetworkManager):

```bash
nmcli connection modify "<connection>" ipv4.never-default yes ipv6.never-default yes
```

Configuring OpenWrt itself (WAN/VDSL, VLANs, Wi-Fi, modem bridge) is out of scope. Upgrade
later releases on the device with `owut` or LuCI.

---

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `EVA did not accept U-Boot` | EVA only listens for a few seconds after power-on. Run `boot` again and power-cycle. If it keeps failing, newer FRITZ!OS releases may block EVA: downgrade with the AVM recovery tool first (see the device's OpenWrt wiki page). Attempt logs: `~/.local/state/han-owrt-avm/boot-*-eva.log.*` |
| `link on … stayed up` | The device is still powered, or the cable is in the wrong NIC. |
| `dnsmasq did not start` | The log is shown. If it says `cannot access` the TFTP root, check for an SELinux/AppArmor denial (`sudo ausearch -m avc -ts recent`). |
| `U-Boot did not fetch the initramfs` | See the dnsmasq log. Power-cycle and run `boot` again. |
| `flash layout differs from profile` | The unit has a different flash chip or layout than the profile expects. Nothing was written. Check the device's wiki page. |
| `profile … has not been verified` | See [Adding a device](#adding-a-device). |
| `candidates: … has a default route` | Name the NIC with `--iface`. |
| `ubus call system sysupgrade … (Connection failed)` | Expected: sysupgrade stops ubus and dropbear before writing. The check after the reboot is the real result. |
| Device silent after `install` | Give it a few more minutes. If it stays silent, recover with the AVM recovery tool. |

To recover FRITZ!OS, use the AVM recovery tool. The backup in
`~/.local/share/han-owrt-avm/backup/` is for reference and manual restores; the tool does
not restore it.

---

## Adding a device

Profiles are data inside the script (`_profiles_data`). Each line is checked against an
allowlist, and the flash steps come from a fixed set of commands that the engine turns into
the remote script. A profile never contains shell code.

```ini
[fritzbox-7530]
title=AVM FRITZ!Box 7530
aliases=7530
target=ipq40xx/generic                  # OpenWrt target/subtarget
device=avm_fritzbox-7530                # device id in profiles.json
eva_image=uboot                         # EVA receives U-Boot, which TFTPs the initramfs
uboot=u-boot-fritz7530/uboot-fritz7530.bin
eva_offset=0x85000000                   # empty for devices that need none (lantiq)
tftp_names=FRITZ7530.bin FRITZ7520.bin  # every name U-Boot may request
mtd=uboot0 uboot1 ubi                   # partitions that must exist before writing
steps=mtd_write:uboot:uboot0 mtd_write:uboot:uboot1 ubi_rmvol:avm_filesys_0 ubi_rmvol:avm_filesys_1 sysupgrade
min_release=24.10
verified=2026-12-12 25.12.5 hn1         # or: no
```

Step commands:
- `mtd_write:uboot:<partition>`
- `ubi_rmvol:<volume>` (skipped if the volume is already gone)
- `sysupgrade` (last step, exactly once)

Only `eva_image=uboot` is implemented. That covers the ipq40xx family: 7530/7520, and per
the release's `u-boot-fritz*` directories probably also the 4040 and the Repeaters 1200 and
3000. The lantiq and ath79 devices load the initramfs through EVA directly and need engine
work first.

**Workflow for a new model:**
1. Read the device's OpenWrt wiki page and write a profile with `verified=no`.
2. Run `han-owrt-avm run --model <new> --iface <nic>`. Without `--unverified` it stops after
   the backup. A successful boot and backup already confirm the EVA, TFTP and board-name
   parts of the profile.
3. Compare `proc-mtd.txt` in the backup with the profile's `mtd` and `steps`.
4. Run `han-owrt-avm install --unverified`. On success the tool prints the `verified=` line
   to record.
5. Commit the profile change as `feat(Extension): …` (change protocol in
   `ai.restraints.base.md`).

---

## Known gaps

- The GPG signature of `sha256sums` is not checked (HTTPS plus hashes only).
- Dependency versions are declared in `ai.restraints.md` but not checked at runtime.
- Hosts other than hn1 have only been exercised in a test setup.
- The 7520 profile is unverified.

The full list and amendment log are in `ai.restraints.md`.

---

## References

- OpenWrt wiki, FRITZ!Box 7530: <https://openwrt.org/toh/avm/avm_fritz_box_7530>
- `eva_ramboot.py`: <https://github.com/openwrt/openwrt/blob/v25.12.5/scripts/flashing/eva_ramboot.py>
- OpenWrt release index: <https://downloads.openwrt.org/.versions.json>
- AVM recovery tool: <https://openwrt.org/docs/guide-user/installation/recovery_methods/avm_recovery_tool>
