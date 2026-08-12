#!/usr/bin/env bash
# Report the RDMA driver versions of the host this runs on, and the make flags that pin a matching
# container provider to them.
#
# Everything comes out of sysfs, so it needs no RDMA library, no root, and no working provider --
# which matters, because the case worth catching is exactly the one where libibverbs is already
# refusing the devices. Apptainer bind-mounts /sys, so this reports the host even from inside a
# container.
#
#   /sys/module/ionic_rdma/version         AI NIC kernel driver, e.g. 25.08.4.004
#   /sys/class/infiniband/ionic_0/fw_ver   the AI NIC bundle itself, e.g. 1.117.5-a-147
#   /sys/module/bnxt_re/version            Broadcom driver, e.g. 234.0.154.0 (= tarball version)
#   /sys/class/infiniband_verbs/*/abi_version   the number in libibverbs' "kernel ABI of N" warning
#
# Usage:
#   scripts/host-nic-versions.sh                 # human-readable report
#   scripts/host-nic-versions.sh --make-flags    # AINIC_BUNDLE=... BNXT_VERSION=...
#   scripts/host-nic-versions.sh --ionic-bundle  # just the bundle (empty + rc 1 if no AI NIC)
#   scripts/host-nic-versions.sh --bnxt-version  # just the version (empty + rc 1 if no Broadcom)
#
# The Makefile calls the last two to pin its defaults when built on a node that has the NIC, so
# they must stay quiet and cheap.

set -uo pipefail

SYSFS=/sys/class/infiniband

ionic_bundle() {
    local f
    for f in "${SYSFS}"/ionic_*/fw_ver; do
        [ -r "${f}" ] || continue
        cat "${f}"
        return 0
    done
    return 1
}

ionic_driver() { cat /sys/module/ionic_rdma/version 2>/dev/null; }
bnxt_version() { cat /sys/module/bnxt_re/version 2>/dev/null; }

case "${1:-}" in
    --ionic-bundle) ionic_bundle ;   exit $? ;;
    --bnxt-version) v="$(bnxt_version)"; [ -n "${v}" ] || exit 1; echo "${v}"; exit 0 ;;
    --make-flags)
        flags=""
        b="$(ionic_bundle)" && flags="AINIC_BUNDLE=${b}"
        v="$(bnxt_version)" && flags="${flags}${flags:+ }BNXT_VERSION=${v}"
        [ -n "${flags}" ] || exit 1
        echo "${flags}"
        exit 0
        ;;
    -h|--help) sed -n '2,25p' "$0" | sed 's/^# \?//'; exit 0 ;;
    "") ;;
    *) echo "ERROR: unknown option '$1'" >&2; exit 1 ;;
esac

if [ ! -d "${SYSFS}" ] || [ -z "$(ls -A "${SYSFS}" 2>/dev/null)" ]; then
    echo "No RDMA devices on $(hostname) -- this is probably a login node; run it under srun."
    exit 1
fi

echo "Host: $(hostname)"
echo
printf '%-12s %-10s %-22s %s\n' DEVICE ABI FW_VER LINK
for dev in "${SYSFS}"/*; do
    name="$(basename "${dev}")"
    fw="$(cat "${dev}/fw_ver" 2>/dev/null || echo -)"
    # Each ib device has one or more uverbs char devices; the ABI number is per-device and is what
    # a provider is accepted or rejected against.
    abi=-
    for u in "${dev}"/device/infiniband_verbs/uverbs*/abi_version \
             /sys/class/infiniband_verbs/uverbs*/abi_version; do
        [ -r "${u}" ] || continue
        case "$(readlink -f "$(dirname "${u}")/device" 2>/dev/null)" in
            "$(readlink -f "${dev}/device" 2>/dev/null)") abi="$(cat "${u}")"; break ;;
        esac
    done
    state="$(cat "${dev}"/ports/1/state 2>/dev/null | awk '{print $NF}' || echo -)"
    printf '%-12s %-10s %-22s %s\n' "${name}" "${abi}" "${fw}" "${state}"
done

echo
d="$(ionic_driver)"; [ -n "${d}" ] && echo "ionic_rdma driver: ${d}"
b="$(ionic_bundle)" && echo "AI NIC bundle:     ${b}"
v="$(bnxt_version)"; [ -n "${v}" ] && echo "bnxt_re driver:    ${v}"

echo
if flags="$("$0" --make-flags)"; then
    echo "Build a matching image with:"
    echo "    make base ${flags}"
fi
