#!/usr/bin/env bash
set -euo pipefail
## ==============================================================================================
### SCRIPT : han-owrt-avm.sh   (installed as: han-owrt-avm)
### SCOPE  : Any Linux host with a spare wired NIC, sudo or doas, dnsmasq, python3, OpenSSH, jq.
### DESC   : Flash OpenWrt onto AVM devices described in the profile table below: U-Boot over EVA
###          FTP, the OpenWrt initramfs over TFTP, a backup of the device's flash, then the
###          profile's flash steps and sysupgrade over ssh. Releases and image names come from
###          downloads.openwrt.org (.versions.json, profiles.json). For the whole session the
###          flashing NIC lives in its own network namespace, so the host's network manager,
###          firewall and routes never see the device and the egress NIC is never touched.
## ==============================================================================================

## --- 1. XDG BASE DIRECTORIES ---
# Reason: no XDG_CONFIG_HOME — the tool has no configuration file.
readonly XDG_DATA_HOME="${XDG_DATA_HOME:-${HOME}/.local/share}"
readonly XDG_CACHE_HOME="${XDG_CACHE_HOME:-${HOME}/.cache}"
readonly XDG_STATE_HOME="${XDG_STATE_HOME:-${HOME}/.local/state}"
readonly XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

## --- 2. CONSTANTS ---
readonly SCRIPT_NAME="${0##*/}"
readonly TOOL="han-owrt-avm"
readonly BUILD_REF="@BUILD_REF@"

readonly CACHE_DIR="${XDG_CACHE_HOME}/${TOOL}"       # release index, images, eva_ramboot.py
readonly STATE_DIR="${XDG_STATE_HOME}/${TOOL}"       # session file, boot logs
readonly BACKUP_ROOT="${XDG_DATA_HOME}/${TOOL}/backup"
readonly XDG_RUN_DIR="${XDG_RUNTIME_DIR}/${TOOL}"    # TFTP root, dnsmasq pid file
readonly SESSION_FILE="${STATE_DIR}/session"

readonly DL_BASE="https://downloads.openwrt.org/releases"
readonly VERSIONS_URL="https://downloads.openwrt.org/.versions.json"

# eva_ramboot.py from the OpenWrt tree, pinned to the v25.12.5 tag commit. The EVA protocol
# script changes rarely and independently of releases, so one pin serves every release.
readonly EVA_REF="f0a60eee2fe051741c643ea6118718aae1ef17fb"
readonly EVA_SHA256="0340d607c839bc8ab7aa6d5a92f2e178973e4bdcb0aa27b8bd948600a03f8085"
readonly EVA_URL="https://raw.githubusercontent.com/openwrt/openwrt/${EVA_REF}/scripts/flashing/eva_ramboot.py"

# Reason: both host addresses go on at once — EVA answers on .178.1 or .1.1 depending on the
# device, U-Boot and OpenWrt use .1.1 and fetch from .1.70. No re-addressing mid-procedure.
readonly NETNS="hanowrtavm"
readonly -a HOST_ADDRS=(192.168.178.10/24 192.168.1.70/24)
readonly -a EVA_IPS=(192.168.178.1 192.168.1.1)
readonly BOX_IP="192.168.1.1"
readonly REMOTE_UBOOT="/tmp/han-uboot.bin"
readonly REMOTE_SYSUPGRADE="/tmp/han-sysupgrade.bin"

# Reason: route lookups only (ip route get) — no packet is sent. Quad9, matching the fleet's
# upstream; any public address works.
readonly PROBE_V4="9.9.9.9"
readonly PROBE_V6="2620:fe::9"

# Timeouts, seconds
readonly LINK_DOWN_WAIT=120
readonly POWER_ON_WAIT=300
readonly EVA_WINDOW=60
readonly TFTP_WAIT=180
readonly SSH_WAIT=240
readonly REACH_WAIT=15
readonly REBOOT_DOWN_WAIT=120
readonly REBOOT_UP_WAIT=420

# Reason: -F /dev/null ignores ~/.ssh/config (YubiKey agent, Match blocks); the initramfs
# makes a new host key on every boot, so host keys are not recorded. OpenWrt's dropbear
# accepts 'none' auth for a blank root password (patch 600-allow-blank-root-password).
# Scoped to BOX_IP inside the namespace — nothing else is reachable from there.
readonly -a SSH_OPTS=(
    -F /dev/null
    -o BatchMode=yes
    -o PubkeyAuthentication=no -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o GlobalKnownHostsFile=/dev/null
    -o LogLevel=ERROR -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=3
)

_ids="$(id -g)"
readonly GID_NUM="${_ids}"
USER_NAME="$(id -un)"; readonly USER_NAME
GROUP_NAME="$(id -gn)"; readonly GROUP_NAME
unset _ids

## --- 3. OUTPUT MODE ---
# Reason: all chatter goes to stderr; stdout carries data only (tables, paths).
VERBOSITY=1
[[ -t 2 ]] && COLORIZE=true || COLORIZE=false
[[ -z "${NO_COLOR:-}" ]] || COLORIZE=false
[[ "${TERM:-}" != "dumb" ]] || COLORIZE=false

## --- 4. LOGGING ---
# Reason: not readonly — --no-color is parsed after initialisation and re-runs _apply_colors.
RED="" GREEN="" YELLOW="" BLUE="" BOLD="" DIM="" RESET=""
_apply_colors() {
    if [[ "${COLORIZE}" == true ]]; then
        RED=$'\033[1;31m' GREEN=$'\033[1;32m' YELLOW=$'\033[1;33m'
        BLUE=$'\033[1;34m' BOLD=$'\033[1m' DIM=$'\033[2m' RESET=$'\033[0m'
    else
        RED="" GREEN="" YELLOW="" BLUE="" BOLD="" DIM="" RESET=""
    fi
}
_apply_colors

_log() {
    local level="$1" color="$2" min="$3" msg="$4"
    [[ "${VERBOSITY}" -ge "${min}" ]] || return 0
    printf '%s%s%s  %s\n' "${color}" "${level}" "${RESET}" "${msg}" >&2
}
log_err()     { _log "[err]"  "${RED}"    0 "$1"; }
log_warn()    { _log "[warn]" "${YELLOW}" 0 "$1"; }
log_success() { _log "[ok]"   "${GREEN}"  1 "$1"; }
log_info()    { _log "[..]"   "${BLUE}"   1 "$1"; }
log_verbose() { _log "[..]"   "${DIM}"    2 "$1"; }
# Physical action for the operator; shown even with --quiet.
_say()        { printf '%s>>%s    %s%s%s\n' "${YELLOW}" "${RESET}" "${BOLD}" "$1" "${RESET}" >&2; }

## --- 5. ERROR TRAP ---
_on_error() {
    local exit_code=$? line_no="${1:-?}"
    log_err "failed at line ${line_no} (exit ${exit_code})"
    exit "${exit_code}"
}
trap '_on_error ${LINENO}' ERR

## --- 6. CLEANUP ---
TEMP_FILES=()
DNSMASQ_PIDFILE=""
SESSION_HINT=false
RUN_DIR=""
PRIV=""

_stop_dnsmasq() {
    [[ -n "${DNSMASQ_PIDFILE}" ]] || return 0
    local pid=""
    if [[ -r "${DNSMASQ_PIDFILE}" ]]; then pid="$(<"${DNSMASQ_PIDFILE}")"; fi
    if [[ "${pid}" =~ ^[0-9]+$ && "$(cat "/proc/${pid}/comm" 2>/dev/null)" == dnsmasq ]]; then
        # Reason: dnsmasq runs as the operator after --user, so a plain kill works; the
        # privileged fallback covers a dnsmasq that could not drop privileges.
        kill -TERM "${pid}" 2>/dev/null || { [[ -n "${PRIV}" ]] && "${PRIV}" -n kill -TERM "${pid}" 2>/dev/null; } || true
        log_verbose "stopped dnsmasq (pid ${pid})"
    fi
    rm -f -- "${DNSMASQ_PIDFILE}"
    DNSMASQ_PIDFILE=""
    return 0
}

_cleanup() {
    local rc=$?
    _stop_dnsmasq
    if [[ ${#TEMP_FILES[@]} -gt 0 ]]; then rm -rf -- "${TEMP_FILES[@]}"; fi
    if [[ "${rc}" -ne 0 && "${SESSION_HINT}" == true && -f "${SESSION_FILE}" ]]; then
        log_warn "session left in place (${NETNS}) — fix the cause, then continue with"
        log_warn "'${SCRIPT_NAME} boot|backup|install', or end it with '${SCRIPT_NAME} teardown'"
    fi
}
trap _cleanup EXIT

## --- 7. VERSION ---
cmd_version() {
    # Reason: prefix glob — the CI sed would also rewrite a literal full-string comparison.
    if [[ "${BUILD_REF}" == '@BUILD_'* ]]; then
        printf '%s %s\n' "${SCRIPT_NAME}" "dev (unpackaged)"
    else
        printf '%s %s\n' "${SCRIPT_NAME}" "${BUILD_REF}"
    fi
}

## --- 8. VALIDATION AND SMALL HELPERS ---
readonly RE_TOKEN='^[A-Za-z0-9_.-]+$'
_valid_iface()   { [[ "$1" =~ ^[A-Za-z0-9_.:][A-Za-z0-9_.:-]{0,14}$ ]]; }
_valid_model()   { [[ "$1" =~ ^[A-Za-z0-9-]{1,32}$ ]]; }
_valid_release() { [[ "$1" =~ ^[0-9]{2}\.[0-9]{2}\.[0-9]+(-rc[0-9]+)?$ ]]; }

_need_val() { [[ $# -ge 2 ]] || { log_err "$1 needs a value"; exit 2; }; }

_in_list() {  # needle items...
    local needle="$1" item; shift
    for item in "$@"; do
        if [[ "${item}" == "${needle}" ]]; then return 0; fi
    done
    return 1
}

# Distro family from /etc/os-release, for install hints only. Read, never sourced.
_os_family() {
    local k v id="" like=""
    if [[ -r /etc/os-release ]]; then
        while IFS='=' read -r k v; do
            v="${v%\"}"; v="${v#\"}"
            case "${k}" in ID) id="${v}" ;; ID_LIKE) like="${v}" ;; *) ;; esac
        done < /etc/os-release
    fi
    case " ${id} ${like} " in
        *" debian "*|*" ubuntu "*) printf 'debian\n' ;;
        *" fedora "*|*" rhel "*)   printf 'fedora\n' ;;
        *" arch "*)                printf 'arch\n' ;;
        *)                         printf '\n' ;;
    esac
}

_pkg_for() {  # family command
    case "$1:$2" in
        debian:ip|arch:ip)            printf 'iproute2\n' ;;
        fedora:ip)                    printf 'iproute\n' ;;
        *:setpriv)                    printf 'util-linux\n' ;;
        debian:dnsmasq)               printf 'dnsmasq-base\n' ;;
        debian:ssh|debian:scp)        printf 'openssh-client\n' ;;
        fedora:ssh|fedora:scp)        printf 'openssh-clients\n' ;;
        arch:ssh|arch:scp)            printf 'openssh\n' ;;
        arch:python3)                 printf 'python\n' ;;
        *:timeout|*:sha256sum|*:stat|*:paste) printf 'coreutils\n' ;;
        *)                            printf '%s\n' "$2" ;;
    esac
}

_require_cmds() {
    local cmd fam
    local -a missing=() pkgs=()
    for cmd in "$@"; do
        command -v "${cmd}" >/dev/null 2>&1 || missing+=("${cmd}")
    done
    [[ ${#missing[@]} -eq 0 ]] && return 0
    log_err "missing commands: ${missing[*]}"
    fam="$(_os_family)"
    if [[ -n "${fam}" ]]; then
        for cmd in "${missing[@]}"; do pkgs+=("$(_pkg_for "${fam}" "${cmd}")"); done
        log_err "packages (${fam}): $(printf '%s\n' "${pkgs[@]}" | sort -u | paste -sd' ' -)"
    fi
    exit 1
}

_require_tty() {
    if [[ ! -t 0 ]]; then
        log_err "${SCRIPT_NAME} ${1} needs an interactive terminal — it waits for you to"
        log_err "power-cycle the device and asks for confirmation"
        exit 1
    fi
}

_ask() {  # prompt → prints the answer
    local ans=""
    printf '%s' "$1" >/dev/tty
    IFS= read -r ans </dev/tty || ans=""
    printf '%s\n' "${ans}"
}

_sha() { sha256sum -- "$1" | awk '{print $1}'; }

## --- 9. DEVICE PROFILES ---
# One section per model. This is data: every line is parsed against an allowlist and the
# flash steps are a fixed vocabulary interpreted by the engine — profiles never carry shell.
#
#   title        display name
#   aliases      names accepted by --model besides the section name
#   target       OpenWrt target/subtarget
#   device       OpenWrt device id in profiles.json (images, supported board names)
#   eva_image    what EVA receives: 'uboot' (U-Boot, which then fetches the initramfs over TFTP)
#   uboot        U-Boot path under the target directory of a release
#   eva_offset   load address for eva_ramboot.py (empty: none, as on lantiq)
#   tftp_names   file names U-Boot may request; all are served
#   mtd          MTD partitions the device must show before anything is written
#   steps        mtd_write:uboot:<partition> | ubi_rmvol:<volume> | sysupgrade (last, once)
#   min_release  first release series the profile supports (on top of the oldstable floor)
#   verified     'no', or '<date> <release> <host>' of a successful install on real hardware;
#                install refuses unverified profiles without --unverified
_profiles_data() {
    cat <<'EOF'
[fritzbox-7530]
title=AVM FRITZ!Box 7530
aliases=7530
target=ipq40xx/generic
device=avm_fritzbox-7530
eva_image=uboot
uboot=u-boot-fritz7530/uboot-fritz7530.bin
eva_offset=0x85000000
tftp_names=FRITZ7530.bin FRITZ7520.bin
mtd=uboot0 uboot1 ubi
steps=mtd_write:uboot:uboot0 mtd_write:uboot:uboot1 ubi_rmvol:avm_filesys_0 ubi_rmvol:avm_filesys_1 sysupgrade
min_release=24.10
verified=2026-12-12 25.12.5 hn1

[fritzbox-7520]
title=AVM FRITZ!Box 7520
aliases=7520
target=ipq40xx/generic
device=avm_fritzbox-7530
eva_image=uboot
uboot=u-boot-fritz7520/uboot-fritz7520.bin
eva_offset=0x85000000
tftp_names=FRITZ7520.bin FRITZ7530.bin
mtd=uboot0 uboot1 ubi
steps=mtd_write:uboot:uboot0 mtd_write:uboot:uboot1 ubi_rmvol:avm_filesys_0 ubi_rmvol:avm_filesys_1 sysupgrade
min_release=24.10
verified=no
EOF
}

P_NAME="" P_TITLE="" P_TARGET="" P_DEVICE="" P_EVA_IMAGE="" P_UBOOT="" P_EVA_OFFSET=""
P_MIN_RELEASE="" P_VERIFIED=""
P_ALIASES=() P_TFTP=() P_MTD=() P_STEPS=()

_profile_names() { _profiles_data | awk '/^\[[a-z0-9-]+\]$/ { gsub(/[][]/, ""); print }'; }

_profile_bad() {  # name reason — a malformed profile is a defect in this file
    log_err "profile '$1': $2 — fix the profile table in ${SCRIPT_NAME}"
    exit 1
}

_tokens_ok() {  # value — every space-separated token matches RE_TOKEN
    local t
    for t in $1; do [[ "${t}" =~ ${RE_TOKEN} ]] || return 1; done
    return 0
}

_profile_load() {  # name — sets P_*; returns 1 if the name has no section
    local want="$1" line key val cur="" found=false step part n_sys=0 i
    local re_title='^[A-Za-z0-9 !().+/-]+$'
    P_NAME="" P_TITLE="" P_TARGET="" P_DEVICE="" P_EVA_IMAGE="" P_UBOOT="" P_EVA_OFFSET=""
    P_MIN_RELEASE="" P_VERIFIED="" P_ALIASES=() P_TFTP=() P_MTD=() P_STEPS=()
    while IFS= read -r line; do
        if [[ -z "${line}" || "${line}" == \#* ]]; then continue; fi
        if [[ "${line}" =~ ^\[([a-z0-9-]+)\]$ ]]; then
            cur="${BASH_REMATCH[1]}"
            if [[ "${cur}" == "${want}" ]]; then found=true; fi
            continue
        fi
        [[ "${cur}" == "${want}" ]] || continue
        key="${line%%=*}" val="${line#*=}"
        case "${key}" in
            title)       [[ "${val}" =~ ${re_title} ]] || _profile_bad "${want}" "bad title"
                         P_TITLE="${val}" ;;
            aliases)     _tokens_ok "${val}" || _profile_bad "${want}" "bad aliases"
                         read -r -a P_ALIASES <<<"${val}" ;;
            target)      [[ "${val}" =~ ^[a-z0-9_-]+/[a-z0-9_-]+$ ]] || _profile_bad "${want}" "bad target"
                         P_TARGET="${val}" ;;
            device)      [[ "${val}" =~ ${RE_TOKEN} ]] || _profile_bad "${want}" "bad device"
                         P_DEVICE="${val}" ;;
            eva_image)   [[ "${val}" == uboot ]] || _profile_bad "${want}" "eva_image '${val}' is not implemented (only 'uboot')"
                         P_EVA_IMAGE="${val}" ;;
            uboot)       [[ "${val}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || _profile_bad "${want}" "bad uboot path"
                         P_UBOOT="${val}" ;;
            eva_offset)  [[ -z "${val}" || "${val}" =~ ^0x[0-9a-fA-F]+$ ]] || _profile_bad "${want}" "bad eva_offset"
                         P_EVA_OFFSET="${val}" ;;
            tftp_names)  _tokens_ok "${val}" || _profile_bad "${want}" "bad tftp_names"
                         read -r -a P_TFTP <<<"${val}" ;;
            mtd)         _tokens_ok "${val}" || _profile_bad "${want}" "bad mtd"
                         read -r -a P_MTD <<<"${val}" ;;
            steps)       read -r -a P_STEPS <<<"${val}" ;;
            min_release) [[ "${val}" =~ ^[0-9]{2}\.[0-9]{2}$ ]] || _profile_bad "${want}" "bad min_release"
                         P_MIN_RELEASE="${val}" ;;
            verified)    [[ "${val}" == no || "${val}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}\.[0-9]{2}\.[0-9]+(-rc[0-9]+)?\ [A-Za-z0-9_.-]+$ ]] \
                             || _profile_bad "${want}" "bad verified"
                         P_VERIFIED="${val}" ;;
            *)           _profile_bad "${want}" "unknown key '${key}'" ;;
        esac
    done < <(_profiles_data)
    [[ "${found}" == true ]] || return 1

    P_NAME="${want}"
    for key in P_TITLE P_TARGET P_DEVICE P_EVA_IMAGE P_UBOOT P_MIN_RELEASE P_VERIFIED; do
        [[ -n "${!key}" ]] || _profile_bad "${want}" "missing ${key#P_}"
    done
    [[ ${#P_TFTP[@]} -gt 0 && ${#P_MTD[@]} -gt 0 && ${#P_STEPS[@]} -gt 0 ]] \
        || _profile_bad "${want}" "tftp_names, mtd and steps are required"
    for i in "${!P_STEPS[@]}"; do
        step="${P_STEPS[$i]}"
        case "${step}" in
            mtd_write:uboot:*)
                part="${step#mtd_write:uboot:}"
                if [[ ! "${part}" =~ ${RE_TOKEN} ]] || ! _in_list "${part}" "${P_MTD[@]}"; then
                    _profile_bad "${want}" "step '${step}' names a partition not listed in mtd"
                fi ;;
            ubi_rmvol:*)
                [[ "${step#ubi_rmvol:}" =~ ${RE_TOKEN} ]] || _profile_bad "${want}" "bad step '${step}'" ;;
            sysupgrade)
                n_sys=$((n_sys + 1))
                [[ "${i}" -eq $((${#P_STEPS[@]} - 1)) ]] || _profile_bad "${want}" "sysupgrade must be the last step" ;;
            *)  _profile_bad "${want}" "unknown step '${step}'" ;;
        esac
    done
    [[ "${n_sys}" -eq 1 ]] || _profile_bad "${want}" "exactly one sysupgrade step is required"
    return 0
}

_profile_needs_ubi() {
    local s
    for s in "${P_STEPS[@]}"; do [[ "${s}" == ubi_rmvol:* ]] && return 0; done
    return 1
}

# Confirmation token: the model number for verified profiles, the full name otherwise.
_profile_confirm_token() {
    if [[ "${P_VERIFIED}" != no && ${#P_ALIASES[@]} -gt 0 ]]; then printf '%s\n' "${P_ALIASES[0]}"
    else printf '%s\n' "${P_NAME}"
    fi
}

# Exact match on section name or alias; none or several → list and fail (base § 8).
_profile_resolve() {  # input
    local input="$1" n
    local -a hits=()
    while IFS= read -r n; do
        _profile_load "${n}"
        if [[ "${input}" == "${n}" ]] || _in_list "${input}" "${P_ALIASES[@]}"; then hits+=("${n}"); fi
    done < <(_profile_names)
    if [[ ${#hits[@]} -eq 1 ]]; then _profile_load "${hits[0]}"; return 0; fi
    if [[ ${#hits[@]} -eq 0 ]]; then
        log_err "no profile for '${input}'"
    else
        log_err "'${input}' matches several profiles: ${hits[*]}"
    fi
    log_err "known profiles: $(_profile_names | paste -sd' ' -) — see '${SCRIPT_NAME} models'"
    return 1
}

## --- 10. RELEASES ---
V_STABLE="" V_OLDSTABLE=""
V_LIST=()

_versions_fetch() {
    mkdir -p -- "${CACHE_DIR}"
    _download "${VERSIONS_URL}" "${CACHE_DIR}/versions.json" || exit 1
}

_versions_load() {
    local f="${CACHE_DIR}/versions.json"
    if [[ ! -f "${f}" ]]; then
        log_err "no release index cached — run '${SCRIPT_NAME} fetch --model <model>' first"
        exit 1
    fi
    V_STABLE="$(jq -r '.stable_version // empty' "${f}")"
    V_OLDSTABLE="$(jq -r '.oldstable_version // empty' "${f}")"
    mapfile -t V_LIST < <(jq -r '.versions_list[]? // empty' "${f}")
    if ! _valid_release "${V_STABLE}" || ! _valid_release "${V_OLDSTABLE}" || [[ ${#V_LIST[@]} -eq 0 ]]; then
        log_err "release index ${f} is not in the expected format — re-run fetch"
        exit 1
    fi
}

_series() {  # 24.10.8 | 24.10 → 2410
    local yy="${1%%.*}" rest="${1#*.}"
    printf '%d\n' "$((10#${yy} * 100 + 10#${rest%%.*}))"
}

# Release must be published, no older than oldstable, and within the profile's floor.
_release_check() {  # release — needs V_* and P_*
    local rel="$1"
    if ! _in_list "${rel}" "${V_LIST[@]}"; then
        log_err "${rel} is not a published release (stable: ${V_STABLE}, oldstable: ${V_OLDSTABLE})"
        exit 1
    fi
    if [[ "$(_series "${rel}")" -lt "$(_series "${V_OLDSTABLE}")" ]]; then
        log_err "${rel} is older than oldstable ${V_OLDSTABLE} — only supported releases are used"
        exit 1
    fi
    if [[ "$(_series "${rel}")" -lt "$(_series "${P_MIN_RELEASE}")" ]]; then
        log_err "${P_NAME} needs release ${P_MIN_RELEASE} or newer"
        exit 1
    fi
}

## --- 11. RELEASE ARTEFACTS ---
A_DIR="" A_INITRAMFS="" A_SYSUPGRADE=""
A_BOARDS=()

_rel_dir()  { printf '%s/%s/%s\n' "${CACHE_DIR}" "$1" "${P_TARGET}"; }
_eva_path() { printf '%s/eva_ramboot-%s.py\n' "${CACHE_DIR}" "${EVA_REF:0:12}"; }

# Reads image names and supported board names for P_DEVICE from the cached profiles.json.
_artifacts_load() {  # release
    local rel="$1" pj b
    A_DIR="$(_rel_dir "${rel}")" A_INITRAMFS="" A_SYSUPGRADE="" A_BOARDS=()
    pj="${A_DIR}/profiles.json"
    [[ -f "${pj}" ]] || return 1
    if [[ "$(jq -r '.version_number // empty' "${pj}")" != "${rel}" ]]; then
        log_err "${pj} is not for release ${rel}"
        return 1
    fi
    A_INITRAMFS="$(jq -r --arg d "${P_DEVICE}" \
        '[.profiles[$d].images[]? | select(.filesystem == "initramfs") | .name] | if length == 1 then .[0] else empty end' "${pj}")"
    A_SYSUPGRADE="$(jq -r --arg d "${P_DEVICE}" \
        '[.profiles[$d].images[]? | select(.type == "sysupgrade" and .filesystem == "squashfs") | .name] | if length == 1 then .[0] else empty end' "${pj}")"
    mapfile -t A_BOARDS < <(jq -r --arg d "${P_DEVICE}" '.profiles[$d].supported_devices[]? // empty' "${pj}")
    if [[ ! "${A_INITRAMFS}" =~ ${RE_TOKEN} || ! "${A_SYSUPGRADE}" =~ ${RE_TOKEN} || ${#A_BOARDS[@]} -eq 0 ]]; then
        log_err "release ${rel} has no single initramfs + sysupgrade image for ${P_DEVICE} on ${P_TARGET}"
        return 1
    fi
    for b in "${A_BOARDS[@]}"; do
        [[ "${b}" =~ ^[A-Za-z0-9,._-]+$ ]] || { log_err "unexpected board name in profiles.json: ${b}"; return 1; }
    done
    return 0
}

_artifact_files() { printf '%s\n' "${A_INITRAMFS}" "${A_SYSUPGRADE}" "${P_UBOOT}"; }

# Prints NAME's hash from DIR/sha256sums; fails when NAME is not listed.
_expected_sha() {
    local dir="$1" name="$2" h=""
    [[ -f "${dir}/sha256sums" ]] || return 1
    h="$(awk -v f="*${name}" -- '$2 == f { print $1 }' "${dir}/sha256sums")"
    [[ "${h}" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s\n' "${h}"
}

_file_ok() {  # dir name
    local want
    [[ -f "$1/$2" ]] || return 1
    want="$(_expected_sha "$1" "$2")" || return 1
    [[ "$(_sha "$1/$2")" == "${want}" ]]
}

_eva_ok() { local p; p="$(_eva_path)"; [[ -f "${p}" && "$(_sha "${p}")" == "${EVA_SHA256}" ]]; }

_require_artifacts() {  # release — also sets A_*
    local rel="$1" name
    local -a bad=()
    if ! _artifacts_load "${rel}"; then
        log_err "run: ${SCRIPT_NAME} fetch --model ${P_NAME} --release ${rel}"
        exit 1
    fi
    while IFS= read -r name; do
        _file_ok "${A_DIR}" "${name}" || bad+=("${name}")
    done < <(_artifact_files)
    _eva_ok || bad+=("eva_ramboot.py")
    if [[ ${#bad[@]} -gt 0 ]]; then
        log_err "missing or unverified for ${rel}: ${bad[*]}"
        log_err "run: ${SCRIPT_NAME} fetch --model ${P_NAME} --release ${rel}"
        exit 1
    fi
}

_download() {  # url dest
    local url="$1" dest="$2" tmp
    tmp="$(mktemp "${dest}.part.XXXXXX")"
    TEMP_FILES+=("${tmp}")
    log_verbose "GET ${url}"
    if ! curl --proto '=https' --tlsv1.2 -fsSL --retry 2 --connect-timeout 15 -o "${tmp}" -- "${url}"; then
        log_err "download failed: ${url}"
        return 1
    fi
    mv -f -- "${tmp}" "${dest}"
}

## --- 12. SESSION STATE ---
# One session at a time. The file records what this tool created, so teardown removes
# only that (base § 7). Parsed line by line against allowlists — never sourced.
S_IFACE="" S_PROFILE="" S_RELEASE="" S_BACKUP=""

_session_load() {
    [[ -f "${SESSION_FILE}" ]] || return 1
    local key val
    S_IFACE="" S_PROFILE="" S_RELEASE="" S_BACKUP=""
    while IFS='=' read -r key val; do
        case "${key}" in
            IFACE)   if _valid_iface "${val}";   then S_IFACE="${val}";   fi ;;
            PROFILE) if [[ "${val}" =~ ^[a-z0-9-]+$ ]]; then S_PROFILE="${val}"; fi ;;
            RELEASE) if _valid_release "${val}"; then S_RELEASE="${val}"; fi ;;
            BACKUP)  if [[ "${val}" == "${BACKUP_ROOT}/"* && -d "${val}" ]]; then S_BACKUP="${val}"; fi ;;
            *) ;;
        esac
    done < "${SESSION_FILE}"
    if [[ -z "${S_IFACE}" || -z "${S_PROFILE}" || -z "${S_RELEASE}" ]] || ! _profile_load "${S_PROFILE}"; then
        log_err "session file is unreadable or names an unknown profile: ${SESSION_FILE}"
        log_err "check 'ip netns list' for ${NETNS}, then remove the file by hand"
        exit 1
    fi
    return 0
}

_session_save() {
    local tmp
    mkdir -p -- "${STATE_DIR}"
    tmp="$(mktemp "${SESSION_FILE}.XXXXXX")"
    TEMP_FILES+=("${tmp}")
    printf 'IFACE=%s\nPROFILE=%s\nRELEASE=%s\nBACKUP=%s\n' \
        "${S_IFACE}" "${S_PROFILE}" "${S_RELEASE}" "${S_BACKUP}" > "${tmp}"
    mv -f -- "${tmp}" "${SESSION_FILE}"
}

_netns_exists() {
    # Reason: awk reads all input — 'grep -q' after a pipe can SIGPIPE ip under pipefail.
    ip netns list 2>/dev/null | awk -v n="${NETNS}" '$1 == n { f = 1 } END { exit !f }'
}

_session_require() {
    if ! _session_load; then
        log_err "no active session — run '${SCRIPT_NAME} boot' first"
        exit 1
    fi
    if ! _netns_exists; then
        log_err "session file exists but namespace ${NETNS} is gone (host rebooted?)"
        log_err "fix: '${SCRIPT_NAME} teardown', then '${SCRIPT_NAME} boot' again"
        exit 1
    fi
}

## --- 13. PRIVILEGE BOUNDARY ---
# Root is used for exactly: creating/removing the namespace, moving the NIC, addressing it,
# and starting dnsmasq (port 69). Everything else inside the namespace runs as the operator.
# Reason: sudo first, then doas — deterministic. run0 is not used: it asks for authorisation
# on every call and this tool makes many.
_priv_init() {  # reason
    if command -v sudo >/dev/null 2>&1; then PRIV=sudo
    elif command -v doas >/dev/null 2>&1; then PRIV=doas
    else
        log_err "neither sudo nor doas found — one is needed for: ${1}"
        exit 1
    fi
    log_info "${PRIV}: ${1}"
    if [[ "${PRIV}" == sudo ]]; then
        sudo -v || { log_err "sudo authentication failed"; exit 1; }
    else
        # Reason: doas has no credential refresh; 'persist' in doas.conf avoids a prompt per call.
        doas true || { log_err "doas authentication failed (add 'persist' to doas.conf)"; exit 1; }
    fi
}
_priv()    { "${PRIV}" -- "$@"; }
_ns_root() { _priv ip netns exec "${NETNS}" "$@"; }
_ns_user() {
    _priv ip netns exec "${NETNS}" \
        setpriv --reuid="${UID}" --regid="${GID_NUM}" --init-groups --reset-env -- "$@"
}
_ssh() { _ns_user ssh "${SSH_OPTS[@]}" "root@${BOX_IP}" "$@"; }
_scp() { _ns_user scp -O "${SSH_OPTS[@]}" "$@"; }

## --- 14. NETWORK ---
_wired_nics() {  # physical, wired, Ethernet — one name per line
    local p n
    for p in /sys/class/net/*; do
        n="${p##*/}"
        if [[ ! -e "${p}/device" ]]; then continue; fi                       # virtual
        if [[ -d "${p}/wireless" || -e "${p}/phy80211" ]]; then continue; fi  # Wi-Fi
        if [[ "$(<"${p}/type")" != 1 ]]; then continue; fi                   # not ARPHRD_ETHER
        printf '%s\n' "${n}"
    done
    return 0
}

_dev_field() { awk '{ for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1) }'; }

# Every NIC with a default route in the main table.
_default_ifaces() {
    # Reason: '|| true' — 'ip -6' fails on hosts with IPv6 disabled.
    { ip -4 route show default 2>/dev/null || true; ip -6 route show default 2>/dev/null || true; } |
        _dev_field | sort -u
}

# The NICs that actually carry internet traffic — protected, never moved. Union of the
# kernel's route lookup (honours policy rules) and the lowest-metric default route of the
# main table per family (catches the physical uplink under a VPN that wins the lookup).
_egress_ifaces() {
    local fam
    # Reason: '|| true' per lookup — a family without a route makes 'ip route get' fail, and
    # under errexit + pipefail that would silently drop the remaining lookups.
    {
        ip -o route get "${PROBE_V4}" 2>/dev/null | _dev_field || true
        ip -o -6 route get "${PROBE_V6}" 2>/dev/null | _dev_field || true
        for fam in -4 -6; do
            ip "${fam}" route show default table main 2>/dev/null | awk '
                { m = 0; d = ""
                  for (i = 1; i < NF; i++) { if ($i == "metric") m = $(i + 1); if ($i == "dev") d = $(i + 1) }
                  if (d != "" && (best == "" || m + 0 < bm)) { best = d; bm = m + 0 } }
                END { if (best != "") print best }' || true
        done
    } | sort -u
}

_print_nics() {  # [selected]
    local sel="${1:-}" n p drv car spd role addr
    local -a egress=() dflt=()
    mapfile -t egress < <(_egress_ifaces)
    mapfile -t dflt < <(_default_ifaces)
    printf '%-16s %-10s %-5s %-7s %-22s %s\n' IFACE DRIVER LINK SPEED ROLE IPV4
    while IFS= read -r n; do
        p="/sys/class/net/${n}"
        drv="$(readlink -f "${p}/device/driver" 2>/dev/null || true)"; drv="${drv##*/}"
        car="$(cat "${p}/carrier" 2>/dev/null || true)"
        case "${car}" in 1) car=up ;; 0) car=down ;; *) car=off ;; esac
        spd="$(cat "${p}/speed" 2>/dev/null || true)"
        if [[ "${spd}" =~ ^[0-9]+$ && "${spd}" -gt 0 ]]; then spd="${spd}M"; else spd="-"; fi
        if _in_list "${n}" "${egress[@]}"; then role="egress (kept)"
        elif [[ -e "${p}/master" ]]; then role="enslaved (skipped)"
        elif [[ "${n}" == "${sel}" ]]; then role="flash target"
        elif _in_list "${n}" "${dflt[@]}"; then role="has default route"
        else role="free"
        fi
        addr="$(ip -o -4 addr show dev "${n}" 2>/dev/null | awk '{print $4}' | paste -sd, -)"
        printf '%-16s %-10s %-5s %-7s %-22s %s\n' "${n}" "${drv:--}" "${car}" "${spd}" "${role}" "${addr:--}"
    done < <(_wired_nics)
}

# Sets SEL_IFACE. Only a single free NIC is picked automatically; a NIC with a default route
# (e.g. a lease from the device's own DHCP) needs --iface or the pick in 'run' (base § 8).
SEL_IFACE=""
_select_iface() {  # explicit interactive(true|false)
    local explicit="$1" interactive="$2" n ans i
    local -a egress=() dflt=() free=() routed=() all=()
    mapfile -t egress < <(_egress_ifaces)
    mapfile -t dflt < <(_default_ifaces)
    while IFS= read -r n; do
        if _in_list "${n}" "${egress[@]}"; then continue; fi
        if [[ -e "/sys/class/net/${n}/master" ]]; then continue; fi
        if _in_list "${n}" "${dflt[@]}"; then routed+=("${n}"); else free+=("${n}"); fi
    done < <(_wired_nics)
    all=("${free[@]}" "${routed[@]}")

    if [[ -n "${explicit}" ]]; then
        if _in_list "${explicit}" "${egress[@]}"; then
            log_err "${explicit} carries the internet traffic — it is never used for flashing"
            return 1
        fi
        if _in_list "${explicit}" "${routed[@]}"; then
            log_warn "${explicit} has a default route; moving it into the namespace drops that route"
        fi
        if _in_list "${explicit}" "${all[@]}"; then SEL_IFACE="${explicit}"; return 0; fi
        log_err "${explicit} is not a usable wired NIC (usable: ${all[*]:-none})"
        return 1
    fi

    if [[ ${#free[@]} -eq 1 && ${#routed[@]} -eq 0 ]]; then SEL_IFACE="${free[0]}"; return 0; fi
    if [[ ${#all[@]} -eq 0 ]]; then
        log_err "no usable wired NIC — the egress NIC (${egress[*]:-none}) is never used"
        log_err "fix: connect the device to a second wired port or USB-Ethernet adapter"
        return 1
    fi
    if [[ "${interactive}" != true ]]; then
        if [[ ${#routed[@]} -gt 0 ]]; then
            log_err "candidates: ${all[*]} — ${routed[*]} has a default route, so nothing is picked"
        else
            log_err "several free wired NICs: ${all[*]}"
        fi
        log_err "name one with --iface"
        return 1
    fi
    for i in "${!all[@]}"; do
        if _in_list "${all[$i]}" "${routed[@]}"; then
            printf '  %d) %s  (has a default route — dropped while flashing)\n' "$((i + 1))" "${all[$i]}" >/dev/tty
        else
            printf '  %d) %s\n' "$((i + 1))" "${all[$i]}" >/dev/tty
        fi
    done
    ans="$(_ask "Which NIC is cabled to the device? [1-${#all[@]}]: ")"
    if [[ "${ans}" =~ ^[0-9]+$ && "${ans}" -ge 1 && "${ans}" -le "${#all[@]}" ]]; then
        SEL_IFACE="${all[$((ans - 1))]}"; return 0
    fi
    log_err "no NIC selected"
    return 1
}

# TFTP root and dnsmasq pid file live in the user runtime dir, or in a private temp dir on
# hosts without one (no logind); the temp dir is removed when the command ends.
_run_dir_init() {
    if [[ -d "${XDG_RUNTIME_DIR}" && -w "${XDG_RUNTIME_DIR}" ]]; then
        RUN_DIR="${XDG_RUN_DIR}"
        mkdir -p -- "${RUN_DIR}"
    else
        RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/${TOOL}.XXXXXX")"
        TEMP_FILES+=("${RUN_DIR}")
        log_verbose "no usable XDG_RUNTIME_DIR — using ${RUN_DIR}"
    fi
}

_netns_up() {  # iface
    local iface="$1" a
    if _netns_exists; then
        log_verbose "namespace ${NETNS} already present"
    else
        _priv ip netns add "${NETNS}"
        log_success "created network namespace ${NETNS}"
    fi
    SESSION_HINT=true
    if [[ -e "/sys/class/net/${iface}" ]]; then
        log_info "moving ${iface} into ${NETNS} — its host connection is down until teardown"
        if ! _priv ip link set dev "${iface}" netns "${NETNS}"; then
            log_err "${iface} cannot be moved into a namespace (its driver may forbid it)"
            log_err "fix: pick another NIC with --iface, e.g. a USB-Ethernet adapter"
            exit 1
        fi
    fi
    if ! _priv ip -n "${NETNS}" link show dev "${iface}" >/dev/null 2>&1; then
        log_err "${iface} is neither on the host nor in ${NETNS}"
        exit 1
    fi
    _priv ip -n "${NETNS}" link set dev lo up
    _priv ip -n "${NETNS}" link set dev "${iface}" up
    for a in "${HOST_ADDRS[@]}"; do
        _priv ip -n "${NETNS}" addr replace "${a}" dev "${iface}"
    done
    log_verbose "${iface} in ${NETNS}: ${HOST_ADDRS[*]}"
}

_carrier_now() {
    _ns_user cat "/sys/class/net/${S_IFACE}/carrier" 2>/dev/null || printf '0\n'
}

# Reason: the polling loops run inside one namespace process instead of one privileged call
# per poll — sudo logs every invocation to the journal.
_wait_carrier() {  # want(0|1) seconds
    _ns_user bash -s -- "${S_IFACE}" "$1" "$2" <<'SH'
iface=$1 want=$2 deadline=$((SECONDS + $3))
while (( SECONDS < deadline )); do
    [[ "$(cat "/sys/class/net/${iface}/carrier" 2>/dev/null)" == "${want}" ]] && exit 0
    sleep 0.2
done
exit 1
SH
}

_wait_tcp() {  # ip port want(open|closed) seconds
    _ns_user bash -s -- "$1" "$2" "$3" "$4" <<'SH'
ip=$1 port=$2 want=$3 deadline=$((SECONDS + $4))
while (( SECONDS < deadline )); do
    if timeout 3 bash -c ': >"/dev/tcp/$1/$2"' _ "${ip}" "${port}" 2>/dev/null; then st=open; else st=closed; fi
    [[ "${st}" == "${want}" ]] && exit 0
    sleep 2
done
exit 1
SH
}

# Tries every EVA address in parallel until one accepts the image; prints that address.
_eva_loop() {  # eva image logprefix
    _ns_user bash -s -- "$1" "$2" "${P_EVA_OFFSET}" "${EVA_WINDOW}" "$3" "${EVA_IPS[@]}" <<'SH'
eva=$1 image=$2 offset=$3 window=$4 log=$5
shift 5
args=()
[[ -n "${offset}" ]] && args=(--offset "${offset}")
deadline=$((SECONDS + window))
while (( SECONDS < deadline )); do
    pids=() ips=()
    for ip in "$@"; do
        timeout 8 python3 -I "${eva}" "${args[@]}" "${ip}" "${image}" \
            </dev/null >>"${log}.${ip}" 2>&1 &
        pids+=("$!") ips+=("${ip}")
    done
    hit=""
    for i in "${!pids[@]}"; do
        if wait "${pids[$i]}"; then hit="${ips[$i]}"; fi
    done
    if [[ -n "${hit}" ]]; then printf '%s\n' "${hit}"; exit 0; fi
    sleep 0.5
done
exit 1
SH
}

_start_dnsmasq() {  # tftp_root logfile
    local root="$1" log="$2" pid=""
    DNSMASQ_PIDFILE="${RUN_DIR}/dnsmasq.pid"
    rm -f -- "${DNSMASQ_PIDFILE}"
    # Reason: --port=0 disables DNS and no --dhcp-range means no DHCP — TFTP only.
    # -C /dev/null ignores /etc/dnsmasq.conf; --user/--group drop to the operator right
    # after binding port 69, so the TFTP root needs no extra permissions.
    _ns_root dnsmasq --keep-in-foreground --conf-file=/dev/null --port=0 \
        --no-hosts --no-resolv --enable-tftp --tftp-root="${root}" \
        --interface="${S_IFACE}" --bind-interfaces \
        --user="${USER_NAME}" --group="${GROUP_NAME}" \
        --pid-file="${DNSMASQ_PIDFILE}" --log-facility=- \
        </dev/null >>"${log}" 2>&1 &
    for _ in {1..25}; do
        if [[ -s "${DNSMASQ_PIDFILE}" ]]; then pid="$(<"${DNSMASQ_PIDFILE}")"; break; fi
        sleep 0.2
    done
    if [[ "${pid}" =~ ^[0-9]+$ && -d "/proc/${pid}" ]]; then
        log_success "TFTP server up on ${HOST_ADDRS[1]%/*} (dnsmasq, TFTP only)"
        return 0
    fi
    log_err "dnsmasq did not start — last lines of ${log}:"
    tail -n 5 -- "${log}" >&2 || true
    log_err "if it reports 'cannot access' the TFTP root, check for an SELinux/AppArmor denial"
    exit 1
}

_wait_tftp() {  # logfile
    local log="$1" deadline=$((SECONDS + TFTP_WAIT)) alt="" n
    for n in "${P_TFTP[@]}"; do alt+="${alt:+|}${n//./\\.}"; done
    while (( SECONDS < deadline )); do
        if grep -Eq -e "sent .*/(${alt}) to ${BOX_IP//./\\.}\$" -- "${log}" 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    return 1
}

_box_mac() {
    _ns_user ip -o neigh show to "${BOX_IP}" 2>/dev/null |
        awk '{ for (i = 1; i < NF; i++) if ($i == "lladdr") print $(i + 1) }' | head -n 1
}

## --- 15. DEVICE FACTS ---
F_BOARD="" F_UBI0=no F_OVERLAY="" F_RELEASE=""
F_MTDS=() F_VOLS=()

_box_facts() {
    local out line v
    F_BOARD="" F_UBI0=no F_OVERLAY="" F_RELEASE="" F_MTDS=() F_VOLS=()
    if ! out="$(_ssh 'sh -s' <<'SH'
printf 'board=%s\n' "$(cat /tmp/sysinfo/board_name 2>/dev/null)"
sed -n 's/^mtd[0-9]*: [0-9a-f]* [0-9a-f]* "\(.*\)"$/mtd=\1/p' /proc/mtd 2>/dev/null
[ -e /dev/ubi0 ] && echo ubi0=yes
for v in /sys/class/ubi/ubi0_*/name; do [ -r "$v" ] && printf 'vol=%s\n' "$(cat "$v")"; done
if grep -q ' /overlay ' /proc/mounts; then echo overlay=yes; else echo overlay=no; fi
[ -r /etc/openwrt_release ] && . /etc/openwrt_release && printf 'release=%s\n' "$DISTRIB_RELEASE"
exit 0
SH
)"; then
        log_err "could not read facts from the device over ssh"
        return 1
    fi
    while IFS= read -r line; do
        v="${line#*=}"
        case "${line}" in
            board=*)   [[ "${v}" =~ ^[A-Za-z0-9,._-]*$ ]] && F_BOARD="${v}" ;;
            mtd=*)     [[ "${v}" =~ ${RE_TOKEN} ]] && F_MTDS+=("${v}") ;;
            ubi0=yes)  F_UBI0=yes ;;
            vol=*)     [[ "${v}" =~ ${RE_TOKEN} ]] && F_VOLS+=("${v}") ;;
            overlay=*) F_OVERLAY="${v}" ;;
            release=*) [[ "${v}" =~ ${RE_TOKEN} ]] && F_RELEASE="${v}" ;;
            *) ;;
        esac
    done <<<"${out}"
    return 0
}

# Exits unless the device is one of the profile's boards, runs the OpenWrt initramfs, and
# shows the flash layout the profile expects. Needs P_* and A_BOARDS.
_require_ram_box() {
    local p
    local -a missing=()
    _box_facts || exit 1
    if ! _in_list "${F_BOARD}" "${A_BOARDS[@]}"; then
        log_err "the device reports board '${F_BOARD:-?}', expected ${A_BOARDS[*]} — nothing written"
        exit 1
    fi
    if [[ "${F_OVERLAY}" != no ]]; then
        log_err "the device runs a flashed OpenWrt, not the RAM image — this tool converts from FRITZ!OS only"
        exit 1
    fi
    for p in "${P_MTD[@]}"; do _in_list "${p}" "${F_MTDS[@]}" || missing+=("${p}"); done
    if [[ ${#missing[@]} -gt 0 ]] || { _profile_needs_ubi && [[ "${F_UBI0}" != yes ]]; }; then
        log_err "flash layout differs from profile ${P_NAME}: missing ${missing[*]:-/dev/ubi0}"
        log_err "units with a changed flash chip may need another image (see the device's OpenWrt"
        log_err "wiki page) — nothing written"
        exit 1
    fi
}

_require_reachable() {
    if ! _wait_tcp "${BOX_IP}" 22 open "${REACH_WAIT}"; then
        log_err "the device does not answer on ${BOX_IP}:22 — run '${SCRIPT_NAME} boot' first"
        exit 1
    fi
}

## ==============================================================================
## --- SUBCOMMANDS ---
## ==============================================================================

## --- detect ---
usage_detect() {
    cat <<EOF
${BLUE}Usage:${RESET} ${SCRIPT_NAME} detect [--iface IF]

List the wired NICs and show which one would be used for flashing. Read-only.
The NIC that carries internet traffic is never used. A single free wired NIC is
picked automatically; a NIC with a default route (e.g. a lease from the device's
own DHCP) or several candidates need --iface.

${BLUE}Options:${RESET}
  --iface IF    Check this NIC instead of picking automatically

${BLUE}Output:${RESET} table on stdout; exit 1 if no flash target can be determined.
EOF
}

cmd_detect() {
    _parse_opts detect usage_detect "--iface" "$@"
    _require_cmds ip awk paste
    local rc=0 c
    local -a missing=()
    if [[ -f "${SESSION_FILE}" ]] && _session_load && _netns_exists; then
        # Reason: during a session the flash NIC is inside the namespace, invisible to the host.
        _print_nics
        log_success "flash target: ${S_IFACE} — in namespace ${NETNS} (${S_PROFILE}, release ${S_RELEASE}${S_BACKUP:+, backup done})"
    else
        _select_iface "${OPT_IFACE}" false || rc=1
        _print_nics "${SEL_IFACE}"
        if [[ "${rc}" -eq 0 ]]; then log_success "flash target: ${SEL_IFACE}"; fi
    fi
    for c in setpriv dnsmasq python3 ssh scp curl jq sha256sum timeout; do
        command -v "${c}" >/dev/null 2>&1 || missing+=("${c}")
    done
    if ! command -v sudo >/dev/null 2>&1 && ! command -v doas >/dev/null 2>&1; then missing+=("sudo|doas"); fi
    if [[ ${#missing[@]} -gt 0 ]]; then
        log_warn "missing for boot/install: ${missing[*]}"
        rc=1
    fi
    # Reason: exit, not return — a non-zero return would fire the ERR trap in main.
    exit "${rc}"
}

## --- models ---
usage_models() {
    cat <<EOF
${BLUE}Usage:${RESET} ${SCRIPT_NAME} models

List the device profiles this tool knows. Unverified profiles can boot and back
up; install refuses them without --unverified.
EOF
}

cmd_models() {
    _parse_opts models usage_models "" "$@"
    local n
    printf '%-16s %-8s %-22s %-16s %-6s %s\n' PROFILE ALIASES MODEL TARGET FROM VERIFIED
    while IFS= read -r n; do
        _profile_load "${n}"
        printf '%-16s %-8s %-22s %-16s %-6s %s\n' "${P_NAME}" "${P_ALIASES[*]:--}" \
            "${P_TITLE}" "${P_TARGET}" "${P_MIN_RELEASE}" "${P_VERIFIED}"
    done < <(_profile_names)
}

## --- fetch ---
usage_fetch() {
    cat <<EOF
${BLUE}Usage:${RESET} ${SCRIPT_NAME} fetch --model MODEL [--release VER]

Download and verify everything one device needs for one release: the release
index, the target's profiles.json and sha256sums, the initramfs and sysupgrade
images named there, the profile's U-Boot, and eva_ramboot.py (pinned to
${EVA_REF:0:12}). Cached files that still match are not downloaded again.

${BLUE}Options:${RESET}
  --model MODEL   Profile name or alias (see '${SCRIPT_NAME} models')
  --release VER   OpenWrt release (default: current stable); oldstable is the floor

${BLUE}Network:${RESET} downloads.openwrt.org, raw.githubusercontent.com (eva_ramboot.py)
${BLUE}Output:${RESET}  the release directory on stdout
EOF
}

_do_fetch() {  # release — needs P_*
    local rel="$1" dir base name eva
    local -a failed=()
    dir="$(_rel_dir "${rel}")"
    base="${DL_BASE}/${rel}/targets/${P_TARGET}"
    mkdir -p -- "${dir}/${P_UBOOT%/*}"
    if ! _download "${base}/sha256sums" "${dir}/sha256sums" || ! _download "${base}/profiles.json" "${dir}/profiles.json"; then
        log_err "could not read ${rel} for target ${P_TARGET}"
        exit 1
    fi
    log_verbose "hashes come from ${rel}'s sha256sums over HTTPS; its GPG signature is not checked"
    _artifacts_load "${rel}" || exit 1
    while IFS= read -r name; do
        if _file_ok "${dir}" "${name}"; then log_verbose "cached: ${name}"; continue; fi
        if ! _expected_sha "${dir}" "${name}" >/dev/null; then
            log_err "${name} is not listed in ${rel}'s sha256sums"
            failed+=("${name}"); continue
        fi
        log_info "downloading ${name}"
        if ! _download "${base}/${name}" "${dir}/${name}"; then failed+=("${name}"); continue; fi
        if _file_ok "${dir}" "${name}"; then
            log_success "verified ${name}"
        else
            log_err "hash mismatch for ${name} — file deleted"
            rm -f -- "${dir:?}/${name}"
            failed+=("${name}")
        fi
    done < <(_artifact_files)

    eva="$(_eva_path)"
    if _eva_ok; then
        log_verbose "cached: eva_ramboot.py"
    elif _download "${EVA_URL}" "${eva}"; then
        if _eva_ok; then
            log_success "verified eva_ramboot.py (${EVA_REF:0:12})"
        else
            log_err "eva_ramboot.py does not match the pinned hash — file deleted"
            rm -f -- "${eva}"
            failed+=("eva_ramboot.py")
        fi
    else
        failed+=("eva_ramboot.py")
    fi

    if [[ ${#failed[@]} -gt 0 ]]; then
        log_err "not ready: ${failed[*]}"
        exit 1
    fi
    log_success "${P_TITLE}, OpenWrt ${rel}: ready"
    printf '%s\n' "${dir}"
}

_resolve_release() {  # optional explicit release → prints the release; needs P_*
    local rel
    _versions_load
    rel="${1:-${V_STABLE}}"
    _release_check "${rel}"
    printf '%s\n' "${rel}"
}

cmd_fetch() {
    _parse_opts fetch usage_fetch "--model --release" "$@"
    _require_cmds curl jq sha256sum awk paste
    [[ -n "${OPT_MODEL}" ]] || { log_err "missing --model (see '${SCRIPT_NAME} models')"; exit 2; }
    _profile_resolve "${OPT_MODEL}" || exit 1
    local rel
    _versions_fetch
    rel="$(_resolve_release "${OPT_RELEASE}")"
    _do_fetch "${rel}"
}

## --- boot ---
usage_boot() {
    cat <<EOF
${BLUE}Usage:${RESET} ${SCRIPT_NAME} boot --model MODEL [--iface IF] [--release VER]

Boot OpenWrt into the device's RAM. Nothing is written to its flash.
  1. moves the flashing NIC into namespace ${NETNS} with ${HOST_ADDRS[*]}
  2. starts a TFTP-only dnsmasq serving the initramfs under the profile's file names
  3. asks you to power-cycle the device, then hands U-Boot to EVA as soon as the link
     comes up, trying ${EVA_IPS[*]} in parallel
  4. waits for U-Boot to fetch the initramfs and for ssh on ${BOX_IP}
Re-running continues an existing session (same NIC, profile and release).

${BLUE}Options:${RESET}
  --model MODEL   Profile name or alias (see '${SCRIPT_NAME} models')
  --iface IF      NIC cabled to one of the device's LAN ports (default: the only free one)
  --release VER   OpenWrt release, must be fetched (default: current stable)

${BLUE}Needs:${RESET} a terminal, sudo or doas, dnsmasq, setpriv, python3, ssh
EOF
}

_do_boot() {  # iface release — needs P_*
    local iface="$1" rel="$2" eva uboot tftp stamp dlog elog hit t0 n
    # Reason: the only EVA flow implemented; the profile loader rejects anything else too.
    [[ "${P_EVA_IMAGE}" == uboot ]] || { log_err "eva_image '${P_EVA_IMAGE}' is not implemented"; exit 1; }
    _require_artifacts "${rel}"
    eva="$(_eva_path)"
    uboot="${A_DIR}/${P_UBOOT}"
    mkdir -p -- "${STATE_DIR}"
    _run_dir_init

    S_IFACE="${iface}" S_PROFILE="${P_NAME}" S_RELEASE="${rel}"
    _session_save
    _priv_init "create namespace ${NETNS}, move the NIC, start dnsmasq on TFTP port 69"
    _netns_up "${iface}"

    tftp="${RUN_DIR}/tftp"
    rm -rf -- "${tftp}"
    mkdir -p -- "${tftp}"
    # Reason: the requested file name varies between units; serving every listed name
    # ends the guessing.
    for n in "${P_TFTP[@]}"; do cp -- "${A_DIR}/${A_INITRAMFS}" "${tftp}/${n}"; done

    stamp="$(date +%Y%m%d-%H%M%S)"
    dlog="${STATE_DIR}/boot-${stamp}-dnsmasq.log"
    elog="${STATE_DIR}/boot-${stamp}-eva.log"
    _start_dnsmasq "${tftp}" "${dlog}"

    # Reason: EVA only listens in the first seconds after power-on; a running FRITZ!OS
    # holds the link and would be mistaken for it.
    if [[ "$(_carrier_now)" == 1 ]]; then
        _say "Unplug the device's power cable now."
        if ! _wait_carrier 0 "${LINK_DOWN_WAIT}"; then
            log_err "link on ${iface} stayed up for ${LINK_DOWN_WAIT}s — is the device really unpowered?"
            exit 1
        fi
        log_success "link down"
    fi
    _say "Plug the power cable in now (cable from ${iface} to a LAN port of the device)."
    if ! _wait_carrier 1 "${POWER_ON_WAIT}"; then
        log_err "no link on ${iface} within ${POWER_ON_WAIT}s"
        log_err "check: cable in a LAN port (not WAN/DSL), the device powered"
        exit 1
    fi
    t0="${SECONDS}"
    log_info "link up — offering U-Boot to EVA on ${EVA_IPS[*]} for up to ${EVA_WINDOW}s"
    if ! hit="$(_eva_loop "${eva}" "${uboot}" "${elog}")"; then
        log_err "EVA did not accept U-Boot within ${EVA_WINDOW}s (logs: ${elog}.*)"
        log_err "retry '${SCRIPT_NAME} boot' — EVA's window right after power-on is short"
        log_err "if it keeps failing: newer FRITZ!OS releases may block this; downgrade with the AVM"
        log_err "recovery tool first (see the device's OpenWrt wiki page)"
        exit 1
    fi
    log_success "U-Boot loaded via EVA at ${hit} ($((SECONDS - t0))s after link)"
    log_info "waiting for U-Boot to fetch the initramfs over TFTP (up to ${TFTP_WAIT}s)"
    if ! _wait_tftp "${dlog}"; then
        log_err "U-Boot did not fetch the initramfs — see ${dlog}"
        log_err "power-cycle the device and run '${SCRIPT_NAME} boot' again"
        exit 1
    fi
    log_success "initramfs sent to ${BOX_IP}"
    _stop_dnsmasq
    log_info "waiting for OpenWrt (RAM) on ${BOX_IP}:22 (up to ${SSH_WAIT}s)"
    if ! _wait_tcp "${BOX_IP}" 22 open "${SSH_WAIT}"; then
        log_err "no ssh on ${BOX_IP} after ${SSH_WAIT}s — power-cycle and run 'boot' again"
        exit 1
    fi
    _require_ram_box
    log_success "${P_TITLE} runs OpenWrt ${rel} from RAM ($((SECONDS - t0))s) — next: ${SCRIPT_NAME} backup"
}

cmd_boot() {
    _parse_opts boot usage_boot "--iface --model --release" "$@"
    _require_tty boot
    _require_cmds ip awk paste setpriv dnsmasq python3 ssh timeout sha256sum jq
    local iface rel want=""
    if [[ -f "${SESSION_FILE}" ]] && _session_load && _netns_exists; then
        if [[ -n "${OPT_MODEL}" ]]; then
            want="${S_PROFILE}"
            _profile_resolve "${OPT_MODEL}" || exit 1
            [[ "${P_NAME}" == "${want}" ]] || { log_err "a session for ${want} is active — '${SCRIPT_NAME} teardown' first"; exit 1; }
        fi
        if [[ -n "${OPT_IFACE}" && "${OPT_IFACE}" != "${S_IFACE}" ]] || [[ -n "${OPT_RELEASE}" && "${OPT_RELEASE}" != "${S_RELEASE}" ]]; then
            log_err "a session (${S_IFACE}, ${S_PROFILE}, ${S_RELEASE}) is active — '${SCRIPT_NAME} teardown' first"
            exit 1
        fi
        log_info "continuing the session on ${S_IFACE} (${S_PROFILE}, ${S_RELEASE})"
        iface="${S_IFACE}" rel="${S_RELEASE}"
    else
        if [[ -f "${SESSION_FILE}" ]]; then
            log_info "removing stale session file (namespace gone)"
            rm -f -- "${SESSION_FILE}"
        fi
        [[ -n "${OPT_MODEL}" ]] || { log_err "missing --model (see '${SCRIPT_NAME} models')"; exit 2; }
        _profile_resolve "${OPT_MODEL}" || exit 1
        _select_iface "${OPT_IFACE}" false || exit 1
        iface="${SEL_IFACE}"
        rel="$(_resolve_release "${OPT_RELEASE}")"
    fi
    S_BACKUP=""
    _do_boot "${iface}" "${rel}"
}

## --- backup ---
usage_backup() {
    cat <<EOF
${BLUE}Usage:${RESET} ${SCRIPT_NAME} backup

Copy the device's flash to this machine while it runs the RAM image: every raw
MTD partition except 'ubi', plus each UBI volume (the AVM firmware and config).
Each copy is checked against a sha256 computed on the device. Read-only for the
device. Files are 0600: they contain the FRITZ!OS configuration.

Saved to ${BACKUP_ROOT}/<date>-<device MAC>/ with MANIFEST.sha256.
A complete backup is recorded in the session; 'install' requires one.

${BLUE}Output:${RESET} the backup directory on stdout
EOF
}

_do_backup() {
    local mac dir line dev label out remote_h local_h re_mtd re_vol total=0 old_umask
    local -a items=() failed=() manifest=()
    _session_require
    _artifacts_load "${S_RELEASE}" || { log_err "run: ${SCRIPT_NAME} fetch --model ${P_NAME} --release ${S_RELEASE}"; exit 1; }
    _priv_init "enter namespace ${NETNS} (commands inside run as you)"
    _require_reachable
    _require_ram_box
    mac="$(_box_mac)"
    [[ "${mac}" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || mac="unknown"
    dir="${BACKUP_ROOT}/$(date +%Y%m%d-%H%M%S)-${mac//:/}"
    # Reason: tffs and the avm_config volume hold the FRITZ!OS configuration (likely Wi-Fi
    # keys, DSL/VoIP credentials); copies to backups keep each file's own mode.
    old_umask="$(umask)"
    umask 077
    mkdir -p -- "${dir}"

    _ssh 'cat /proc/mtd' </dev/null > "${dir}/proc-mtd.txt"
    re_mtd='^mtd([0-9]+): [0-9a-f]+ [0-9a-f]+ "([A-Za-z0-9_.-]+)"$'
    while IFS= read -r line; do
        if [[ "${line}" =~ ${re_mtd} && "${BASH_REMATCH[2]}" != ubi ]]; then
            items+=("/dev/mtd${BASH_REMATCH[1]}|mtd${BASH_REMATCH[1]}-${BASH_REMATCH[2]}")
        fi
    done < "${dir}/proc-mtd.txt"

    re_vol='^(ubi0_[0-9]+) ([A-Za-z0-9_.-]+)$'
    while IFS= read -r line; do
        if [[ "${line}" =~ ${re_vol} ]]; then
            items+=("/dev/${BASH_REMATCH[1]}|${BASH_REMATCH[1]}-${BASH_REMATCH[2]}")
        fi
    done < <(_ssh 'sh -s' <<'SH'
for d in /sys/class/ubi/ubi0_*; do [ -r "$d/name" ] && printf '%s %s\n' "${d##*/}" "$(cat "$d/name")"; done
exit 0
SH
)

    if [[ ${#items[@]} -eq 0 ]]; then
        log_err "found nothing to back up in /proc/mtd or /sys/class/ubi"
        exit 1
    fi
    log_info "backing up ${#items[@]} items to ${dir}"
    for line in "${items[@]}"; do
        dev="${line%%|*}" label="${line#*|}" out="${dir}/${label}.bin"
        log_info "reading ${dev} (${label})"
        # Reason: dev and label passed the allowlists above; nothing else reaches the remote shell.
        if ! _ssh "cat ${dev}" </dev/null > "${out}"; then
            failed+=("${label}: read error"); continue
        fi
        remote_h="$(_ssh "sha256sum ${dev}" </dev/null | awk '{print $1}')" || remote_h=""
        local_h="$(_sha "${out}")"
        if [[ "${remote_h}" =~ ^[0-9a-f]{64}$ && "${remote_h}" == "${local_h}" ]]; then
            manifest+=("${local_h}  ${label}.bin")
            total=$((total + $(stat -c %s -- "${out}")))
        else
            failed+=("${label}: checksum differs from the device")
        fi
    done

    if [[ ${#failed[@]} -gt 0 ]]; then
        for line in "${failed[@]}"; do log_err "${line}"; done
        log_err "backup incomplete — not recorded; the partial copy stays in ${dir}"
        log_err "re-run '${SCRIPT_NAME} backup'; a raw partition that keeps failing may have bad blocks"
        exit 1
    fi
    printf '%s\n' "${manifest[@]}" > "${dir}/MANIFEST.sha256"
    umask "${old_umask}"
    S_BACKUP="${dir}"
    _session_save
    log_success "backup complete: ${#items[@]} items, $((total / 1048576)) MiB — next: ${SCRIPT_NAME} install"
    printf '%s\n' "${dir}"
}

cmd_backup() {
    _parse_opts backup usage_backup "" "$@"
    _require_cmds ip awk paste setpriv ssh timeout sha256sum stat jq
    _do_backup
}

## --- install ---
usage_install() {
    cat <<EOF
${BLUE}Usage:${RESET} ${SCRIPT_NAME} install [--skip-backup] [--unverified]

Make OpenWrt permanent. ${RED}Irreversible${RESET} — FRITZ!OS is gone afterwards; the
way back is the AVM recovery tool.

Checks first, writes nothing until all pass and you type the confirmation:
  the board is one the release lists for this profile, the device runs from RAM,
  its flash layout matches the profile, uploads match their hashes,
  'sysupgrade -T' accepts the image, a complete backup exists in this session,
  the profile is verified on real hardware.
Then the profile's steps (U-Boot writes, UBI volume removal — absent volumes are
skipped, so a re-run is safe) and 'sysupgrade -n'; waits for the reboot and checks
the device now runs the release from flash.

${BLUE}Options:${RESET}
  --skip-backup   Install without a recorded backup
  --unverified    Allow a profile that has not been verified on real hardware;
                  confirm with the profile name. After success, record it in the
                  profile's 'verified' line.

${BLUE}Needs:${RESET} a terminal; a session from 'boot'
EOF
}

# Prints the remote script for every step except sysupgrade. Tokens were validated when
# the profile loaded, so they are safe inside single quotes.
_remote_steps() {
    local s part vol
    printf 'set -e\n'
    for s in "${P_STEPS[@]}"; do
        case "${s}" in
            mtd_write:uboot:*)
                part="${s#mtd_write:uboot:}"
                printf "mtd write '%s' '%s'\n" "${REMOTE_UBOOT}" "${part}" ;;
            ubi_rmvol:*)
                vol="${s#ubi_rmvol:}"
                printf "if grep -qx '%s' /sys/class/ubi/ubi0_*/name 2>/dev/null; then ubirmvol /dev/ubi0 --name='%s'; echo 'removed %s'; else echo 'already absent: %s'; fi\n" \
                    "${vol}" "${vol}" "${vol}" "${vol}" ;;
            *) ;;
        esac
    done
}

_do_install() {  # skip_backup unverified (true|false)
    local skip="$1" unverified="$2" uboot sysup want got answer token s
    local -a uploads=() remotes=()
    _session_require
    if [[ "${P_VERIFIED}" == no && "${unverified}" != true ]]; then
        log_err "profile ${P_NAME} has not been verified on real hardware — nothing written"
        log_err "boot and backup work; to install anyway use --unverified, then record the result"
        log_err "in the profile's 'verified' line"
        exit 1
    fi
    if [[ -z "${S_BACKUP}" && "${skip}" != true ]]; then
        log_err "no complete backup in this session — run '${SCRIPT_NAME} backup' (or --skip-backup)"
        exit 1
    fi
    _require_artifacts "${S_RELEASE}"
    uboot="${A_DIR}/${P_UBOOT}"
    sysup="${A_DIR}/${A_SYSUPGRADE}"
    _priv_init "enter namespace ${NETNS} (commands inside run as you)"
    _require_reachable
    _require_ram_box

    uploads=("${uboot}" "${sysup}") remotes=("${REMOTE_UBOOT}" "${REMOTE_SYSUPGRADE}")
    log_info "uploading U-Boot and the sysupgrade image"
    _scp "${uboot}" "root@${BOX_IP}:${REMOTE_UBOOT}" </dev/null
    _scp "${sysup}" "root@${BOX_IP}:${REMOTE_SYSUPGRADE}" </dev/null
    want="$(_sha "${uploads[0]}") $(_sha "${uploads[1]}")"
    got="$(_ssh "sha256sum ${remotes[*]}" </dev/null | awk '{print $1}' | paste -sd' ' -)"
    if [[ "${got}" != "${want}" ]]; then
        log_err "uploaded files differ from the local ones — nothing written"
        exit 1
    fi
    log_success "uploads verified on the device"
    if ! _ssh "sysupgrade -T ${REMOTE_SYSUPGRADE}" </dev/null >&2; then
        log_err "'sysupgrade -T' rejects the image — nothing written"
        exit 1
    fi
    log_success "sysupgrade accepts the image"

    printf '\n' >&2
    _say "About to write to the ${P_TITLE}'s flash (profile ${P_NAME}):"
    for s in "${P_STEPS[@]}"; do
        case "${s}" in
            mtd_write:uboot:*) printf '        write U-Boot  →  %s\n' "${s#mtd_write:uboot:}" >&2 ;;
            ubi_rmvol:*)
                if _in_list "${s#ubi_rmvol:}" "${F_VOLS[@]}"; then
                    printf '        delete UBI volume %s\n' "${s#ubi_rmvol:}" >&2
                else
                    printf '        delete UBI volume %s (already absent)\n' "${s#ubi_rmvol:}" >&2
                fi ;;
            sysupgrade) printf '        sysupgrade -n  →  OpenWrt %s\n' "${S_RELEASE}" >&2 ;;
            *) ;;
        esac
    done
    printf '        backup: %s\n' "${S_BACKUP:-none (--skip-backup)}" >&2
    if [[ "${P_VERIFIED}" == no ]]; then
        printf '        %sUNVERIFIED profile%s — no successful install on real hardware is recorded\n' "${RED}" "${RESET}" >&2
    fi
    printf '\n' >&2
    token="$(_profile_confirm_token)"
    answer="$(_ask "Type ${token} to proceed: ")"
    if [[ "${answer}" != "${token}" ]]; then
        log_err "confirmation did not match — nothing written"
        exit 1
    fi

    log_info "running the profile's flash steps"
    if ! _ssh 'sh -s' >&2 < <(_remote_steps); then
        log_err "a flash step failed — see the output above"
        log_err "the device still runs from RAM: keep it powered and re-run '${SCRIPT_NAME} install'"
        exit 1
    fi
    log_success "flash steps done"

    _say "Do not unplug the device until this finishes."
    log_info "starting sysupgrade — the ssh connection drops when the device reboots"
    # Reason: sysupgrade stops ubus and dropbear before writing, so the call never returns
    # cleanly; the reboot and the post-check below are the result.
    _ssh "sysupgrade -n ${REMOTE_SYSUPGRADE}" </dev/null >&2 || true
    if ! _wait_tcp "${BOX_IP}" 22 closed "${REBOOT_DOWN_WAIT}"; then
        log_err "the device did not go down for the reboot — sysupgrade may have refused"
        log_err "it still runs from RAM: keep it powered; inspect with"
        log_err "  ${PRIV} ip netns exec ${NETNS} ssh root@${BOX_IP}"
        exit 1
    fi
    log_info "flashing and rebooting (up to ${REBOOT_UP_WAIT}s)"
    if ! _wait_tcp "${BOX_IP}" 22 open "${REBOOT_UP_WAIT}"; then
        log_err "the device did not come back on ${BOX_IP}:22 within ${REBOOT_UP_WAIT}s"
        log_err "give it a few more minutes; if it stays silent, use the AVM recovery tool"
        exit 1
    fi
    _box_facts || exit 1
    if ! _in_list "${F_BOARD}" "${A_BOARDS[@]}" || [[ "${F_OVERLAY}" != yes || "${F_RELEASE}" != "${S_RELEASE}" ]]; then
        log_err "after reboot: board '${F_BOARD:-?}', overlay '${F_OVERLAY:-?}', release '${F_RELEASE:-?}'"
        log_err "expected one of ${A_BOARDS[*]}, overlay yes, release ${S_RELEASE}"
        exit 1
    fi
    log_success "OpenWrt ${S_RELEASE} runs from flash — next: ${SCRIPT_NAME} teardown"
    if [[ "${P_VERIFIED}" == no ]]; then
        log_info "record this run in profile ${P_NAME}: verified=$(date +%Y-%m-%d) ${S_RELEASE} $(hostname -s)"
    fi
}

cmd_install() {
    _parse_opts install usage_install "--skip-backup --unverified" "$@"
    _require_tty install
    _require_cmds ip awk paste setpriv ssh scp timeout sha256sum jq
    _do_install "${OPT_SKIP_BACKUP}" "${OPT_UNVERIFIED}"
}

## --- teardown ---
usage_teardown() {
    cat <<EOF
${BLUE}Usage:${RESET} ${SCRIPT_NAME} teardown

End the session: stop anything still running in namespace ${NETNS}, move the NIC
back to the host, delete the namespace and the session file. Safe to repeat.
Only a namespace recorded in the session file is removed.
EOF
}

_do_teardown() {
    local pids pid have=false
    if [[ -f "${SESSION_FILE}" ]] && _session_load; then have=true; fi
    if ! _netns_exists; then
        rm -f -- "${SESSION_FILE}"
        SESSION_HINT=false
        log_success "nothing to tear down"
        return 0
    fi
    if [[ "${have}" != true ]]; then
        log_err "namespace ${NETNS} exists but no session file records it — not touching it"
        log_err "if it is a leftover of this tool: 'sudo ip netns del ${NETNS}'"
        exit 1
    fi
    _priv_init "stop leftovers in namespace ${NETNS}, return the NIC, delete the namespace"
    pids="$(_priv ip netns pids "${NETNS}" 2>/dev/null || true)"
    for pid in ${pids}; do
        [[ "${pid}" =~ ^[0-9]+$ ]] || continue
        log_info "stopping $(cat "/proc/${pid}/comm" 2>/dev/null || printf '?') (pid ${pid}) in ${NETNS}"
        _priv kill -TERM "${pid}" 2>/dev/null || true
    done
    if _priv ip -n "${NETNS}" link show dev "${S_IFACE}" >/dev/null 2>&1; then
        _priv ip -n "${NETNS}" link set dev "${S_IFACE}" netns 1
    fi
    _priv ip netns del "${NETNS}"
    rm -f -- "${SESSION_FILE}"
    rm -rf -- "${XDG_RUN_DIR}"
    SESSION_HINT=false
    for _ in {1..25}; do
        if [[ -e "/sys/class/net/${S_IFACE}" ]]; then break; fi
        sleep 0.2
    done
    if [[ -e "/sys/class/net/${S_IFACE}" ]]; then
        log_success "${S_IFACE} is back on the host; namespace ${NETNS} removed"
    else
        log_warn "namespace removed, but ${S_IFACE} has not reappeared on the host yet — check 'ip link'"
    fi
    log_info "the host's network manager takes ${S_IFACE} back with its own settings. A device"
    log_info "running OpenWrt serves DHCP on 192.168.1.0/24 (LuCI: http://${BOX_IP}/); if that"
    log_info "connection accepts a default route from it, check 'ip route'"
    log_info "(NetworkManager: ipv4.never-default yes on that connection)"
}

cmd_teardown() {
    _parse_opts teardown usage_teardown "" "$@"
    _require_cmds ip awk
    _do_teardown
}

## --- run ---
usage_run() {
    cat <<EOF
${BLUE}Usage:${RESET} ${SCRIPT_NAME} run [--model MODEL] [--iface IF] [--release VER] [--unverified]

Guided install from start to finish: detect → fetch → boot → backup → install →
teardown. Asks for the NIC (only if it cannot be picked) and the model (unless
given), shows a summary, and pauses at every physical step. If a step fails the
session stays in place, so you can fix the cause and continue with the single
commands. With an unverified profile and no --unverified, it stops after the
backup — booting and backing up a new model is the first step to verifying it.

${BLUE}Options:${RESET}
  --model MODEL   Profile name or alias (default: asks)
  --iface IF      NIC cabled to the device (default: the only free one, else asks)
  --release VER   OpenWrt release (default: current stable)
  --unverified    Pass through to install
EOF
}

cmd_run() {
    _parse_opts run usage_run "--iface --model --release --unverified" "$@"
    _require_tty run
    _require_cmds ip awk paste setpriv dnsmasq python3 ssh scp curl jq timeout sha256sum stat
    local rel ans n i
    local -a names=()
    if [[ -f "${SESSION_FILE}" ]] && _session_load && _netns_exists; then
        log_err "a session on ${S_IFACE} is active — continue with '${SCRIPT_NAME} backup|install',"
        log_err "or end it with '${SCRIPT_NAME} teardown'"
        exit 1
    fi
    rm -f -- "${SESSION_FILE}"

    _select_iface "${OPT_IFACE}" true || { _print_nics >&2; exit 1; }
    _print_nics "${SEL_IFACE}" >&2
    if [[ -n "${OPT_MODEL}" ]]; then
        _profile_resolve "${OPT_MODEL}" || exit 1
    else
        mapfile -t names < <(_profile_names)
        for i in "${!names[@]}"; do
            _profile_load "${names[$i]}"
            printf '  %d) %-16s %s%s\n' "$((i + 1))" "${P_NAME}" "${P_TITLE}" \
                "$([[ "${P_VERIFIED}" == no ]] && printf '  (unverified)')" >/dev/tty
        done
        ans="$(_ask "Which device? [1-${#names[@]}]: ")"
        if [[ ! "${ans}" =~ ^[0-9]+$ || "${ans}" -lt 1 || "${ans}" -gt "${#names[@]}" ]]; then
            log_err "no device selected"; exit 2
        fi
        n="${names[$((ans - 1))]}"
        _profile_load "${n}"
    fi
    log_info "reading the OpenWrt release index"
    _versions_fetch
    rel="$(_resolve_release "${OPT_RELEASE}")"

    printf '\n' >&2
    _say "Plan: flash OpenWrt ${rel} onto a ${P_TITLE} through ${SEL_IFACE}"
    printf '        the device must be cabled to %s via one of its LAN ports\n' "${SEL_IFACE}" >&2
    printf '        install is irreversible and asks for confirmation again\n' >&2
    if [[ "${P_VERIFIED}" == no && "${OPT_UNVERIFIED}" != true ]]; then
        printf '        profile %s is unverified: run stops after the backup\n' "${P_NAME}" >&2
    fi
    printf '\n' >&2
    ans="$(_ask "Continue? [y/N] ")"
    [[ "${ans}" == y || "${ans}" == Y ]] || { log_info "nothing done"; exit 0; }

    _do_fetch "${rel}" >/dev/null
    _do_boot "${SEL_IFACE}" "${rel}"
    _do_backup >/dev/null
    _do_install false "${OPT_UNVERIFIED}"
    _do_teardown
    log_success "done — the device runs OpenWrt ${rel}; LuCI: http://${BOX_IP}/ (set a root password first)"
}

## ==============================================================================
## --- OPTION PARSING AND DISPATCH ---
## ==============================================================================
OPT_IFACE="" OPT_MODEL="" OPT_RELEASE="" OPT_SKIP_BACKUP=false OPT_UNVERIFIED=false

_parse_opts() {  # sub usage_fn "allowed flags" args...
    local sub="$1" usage_fn="$2" allowed=" $3 " flag
    shift 3
    while [[ $# -gt 0 ]]; do
        flag="$1"
        case "${flag}" in
            -h|--help)    "${usage_fn}"; exit 0 ;;
            -v|--verbose) VERBOSITY=2; shift; continue ;;
            -q|--quiet)   VERBOSITY=0; shift; continue ;;
            --no-color)   COLORIZE=false; _apply_colors; shift; continue ;;
            *) ;;
        esac
        if [[ "${flag}" == -* && "${allowed}" != *" ${flag} "* ]]; then
            log_err "unknown option for ${sub}: ${flag}"
            log_err "run '${SCRIPT_NAME} ${sub} --help' for usage"
            exit 2
        fi
        case "${flag}" in
            --iface)
                _need_val "$@"
                _valid_iface "$2" || { log_err "invalid interface name: $2"; exit 2; }
                OPT_IFACE="$2"; shift 2 ;;
            --model)
                _need_val "$@"
                _valid_model "$2" || { log_err "invalid model name: $2"; exit 2; }
                OPT_MODEL="$2"; shift 2 ;;
            --release)
                _need_val "$@"
                _valid_release "$2" || { log_err "invalid release: $2 (e.g. 25.12.6)"; exit 2; }
                OPT_RELEASE="$2"; shift 2 ;;
            --skip-backup) OPT_SKIP_BACKUP=true; shift ;;
            --unverified)  OPT_UNVERIFIED=true; shift ;;
            *)
                log_err "unexpected argument: ${flag}"
                log_err "run '${SCRIPT_NAME} ${sub} --help' for usage"
                exit 2 ;;
        esac
    done
}

usage_short() {
    cat <<EOF
${SCRIPT_NAME} — flash OpenWrt onto AVM devices (see '${SCRIPT_NAME} models')

  ${SCRIPT_NAME} run      guided install, start to finish
  ${SCRIPT_NAME} help     all commands
EOF
}

usage() {
    cat <<EOF
${SCRIPT_NAME} — flash OpenWrt onto AVM devices from this machine

${BLUE}Usage:${RESET} ${SCRIPT_NAME} [-v|-q|--no-color] <command> [OPTIONS]

${BLUE}Commands:${RESET}
  run        Guided install: detect → fetch → boot → backup → install → teardown
  detect     Show the wired NICs and which one would be used (read-only)
  models     List the device profiles and whether they are verified
  fetch      Download and verify the release images, U-Boot and eva_ramboot.py
  boot       Load U-Boot over EVA and boot OpenWrt into the device's RAM
  backup     Copy the device's flash partitions and UBI volumes to this machine
  install    Run the profile's flash steps and sysupgrade (irreversible)
  teardown   Give the NIC back to the host and remove the namespace
  version    Print the build reference
  help       This text; '${SCRIPT_NAME} <command> --help' for options

${BLUE}Global options:${RESET}
  -v, --verbose   More detail (downloads, cache hits)
  -q, --quiet     Errors and operator prompts only
  --no-color      Plain output (also: NO_COLOR, TERM=dumb)

${BLUE}Releases:${RESET} default is the current stable from downloads.openwrt.org; nothing
older than oldstable is used.

${BLUE}Files:${RESET}
  release index, images   ${CACHE_DIR}/
  flash backups           ${BACKUP_ROOT}/
  session, boot logs      ${STATE_DIR}/

${BLUE}Example:${RESET}
  ${SCRIPT_NAME} detect && ${SCRIPT_NAME} run --model 7530
EOF
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -v|--verbose) VERBOSITY=2; shift ;;
            -q|--quiet)   VERBOSITY=0; shift ;;
            --no-color)   COLORIZE=false; _apply_colors; shift ;;
            *) break ;;
        esac
    done
    if [[ "${EUID}" -eq 0 ]]; then
        log_err "run ${SCRIPT_NAME} as your user — it calls sudo/doas only where root is needed"
        exit 1
    fi

    local sub="${1:-}"
    shift || true
    case "${sub}" in
        run)                   cmd_run "$@" ;;
        detect)                cmd_detect "$@" ;;
        models)                cmd_models "$@" ;;
        fetch)                 cmd_fetch "$@" ;;
        boot)                  cmd_boot "$@" ;;
        backup)                cmd_backup "$@" ;;
        install)               cmd_install "$@" ;;
        teardown)              cmd_teardown "$@" ;;
        version|-V|--version)  cmd_version ;;
        help|-h|--help)        usage ;;
        "")                    usage_short ;;
        *)                     log_err "unknown command: ${sub}"
                               log_err "run '${SCRIPT_NAME} help' for usage"
                               exit 2 ;;
    esac
}

main "$@"
