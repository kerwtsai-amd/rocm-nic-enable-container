#!/usr/bin/env bash
# Print the Apptainer bind flags that put *this host's* userspace RDMA provider into a container,
# shadowing whatever the image was built with.
#
# A provider and its kernel driver are a matched pair sharing a private ABI released under one
# version number, so an image built against another host's driver is refused outright --
#   libibverbs: Warning: Driver bnxt_re does not support the kernel ABI of 8 (supports 1 to 1)
# -- and the NIC is simply absent from ibv_devinfo. Rebuilding the image with the host's version is
# the durable fix (see scripts/host-nic-versions.sh); bind-mounting the host's own copy over the
# image's is the one that needs no rebuild and follows a driver update on the host for free.
#
# Nothing here decides between vendors, and nothing has to: a bind is emitted for a vendor only
# when its kernel driver is loaded on this host *and* the host has that vendor's userspace
# installed. Anything else prints nothing and the container falls back to the provider baked into
# the image. That makes it safe to call unconditionally -- on a Pensando host only ionic is
# emitted, on a Broadcom host only bnxt, on a login node with no NIC nothing at all.
#
# Usage:
#   scripts/nic-host-binds.sh            # -B src:dst -B src:dst   (empty when there is nothing to bind)
#   scripts/nic-host-binds.sh --env      # src:dst,src:dst         (the APPTAINER_BIND format)
#   scripts/nic-host-binds.sh --report   # what was found on this host, and where
#
#   export APPTAINER_BIND="$(scripts/nic-host-binds.sh --env)"   # applies to every apptainer exec
#
# Set ROCM_NIC_BIND=off to suppress all of it -- the "is the bind what broke this?" switch, and the
# way to force a run against the image's own provider without editing anything.
#
# It always exits 0: an empty bind list is the normal answer on a host with no vendor userspace,
# and a caller substituting this into a command line should not have to guard against that.

set -uo pipefail

# Where libibverbs dlopen()s providers from inside the container. The host may keep its copy
# somewhere else entirely -- Broadcom's installer uses /usr/local/lib -- so the destination is
# always this directory regardless of where the source was found.
VERBS_DIR=/usr/lib/x86_64-linux-gnu/libibverbs

# Both the provider and the direct-verbs library are looked up here, /usr/local first. That order
# is not cosmetic: /usr/local is where a vendor tarball's `make install` lands (Broadcom), while the
# multiarch libibverbs dir is also where the distro's *inbox* provider lives -- the upstream build,
# which is precisely the one an out-of-tree kernel driver does not accept. Only when /usr/local has
# nothing does the multiarch dir win, which is the right answer for a vendor that ships .debs
# (AMD's libionic installs there).
SEARCH_DIRS="/usr/local/lib /usr/local/lib64 /usr/lib/x86_64-linux-gnu/libibverbs /usr/lib/x86_64-linux-gnu /usr/lib /usr/lib64"

# vendor | kernel module that must be loaded | provider library base name | direct-verbs library,
# and the path it has to appear at in the container (its SONAME is looked up on the default loader
# path, so this cannot follow the host's layout the way the provider does).
#
# The direct-verbs library is the vendor's own API, next to the ibverbs provider and versioned with
# it: the ANP RCCL plugin links -lionic against it. Nothing in this repo links -lbnxt_re today, but
# it is bound for the same reason -- an image left holding one vendor version and the host's other
# is exactly the silent mismatch this script exists to avoid.
VENDORS="\
ionic:ionic_rdma:ionic:libionic.so.1:/usr/lib/x86_64-linux-gnu/libionic.so.1
bnxt:bnxt_re:bnxt_re:libbnxt_re.so:/usr/local/lib/libbnxt_re.so"

MODE="${1:-flags}"
case "${MODE}" in
    flags|--flags) MODE=flags ;;
    --env)         MODE=env ;;
    --report)      MODE=report ;;
    -h|--help)     sed -n '2,29p' "$0" | sed 's/^# \?//'; exit 0 ;;
    *) echo "ERROR: unknown option '$1' (expected --env, --report or nothing)" >&2; exit 1 ;;
esac

BINDS=()
report() { [ "${MODE}" = report ] && echo "$*"; return 0; }

if [ "${ROCM_NIC_BIND:-on}" = off ]; then
    report "ROCM_NIC_BIND=off: emitting no binds; the container uses the provider in the image"
    exit 0
fi

# First match wins, and the source may be a symlink: Apptainer resolves the bind source on the
# host, so binding libionic-rdmav34.so -> ../libionic.so.1.1.54.0-197 mounts the real file.
# The glob is deliberately outside the quotes; the directory is inside them.
#
# -s, not -e: a host that has had its inbox provider disabled can leave a zero-byte file behind at
# exactly the name being searched for (the compute nodes here keep the real one as *.inbox and
# truncate the original in place, so dpkg still owns a file). Binding an empty .so over the image's
# working provider would take the fabric down with an error pointing nowhere near the cause.
find_first() {
    local name="$1" dir cand
    for dir in ${SEARCH_DIRS}; do
        for cand in "${dir}"/${name}; do
            [ -f "${cand}" ] && [ -s "${cand}" ] && { echo "${cand}"; return 0; }
        done
    done
    return 1
}

for spec in ${VENDORS}; do
    IFS=: read -r vendor module lib dv_name dv_dest <<< "${spec}"

    if [ ! -d "/sys/module/${module}" ]; then
        report "${vendor}: kernel module ${module} not loaded here; nothing to bind"
        continue
    fi
    host_drv="$(cat "/sys/module/${module}/version" 2>/dev/null || echo '?')"

    # lib<name>-rdmav<N>.so: the N is libibverbs' provider ABI, not something to guess at, so the
    # host's own filename is carried over to the destination as-is.
    if ! prov="$(find_first "lib${lib}-rdmav*.so")"; then
        report "${vendor}: driver ${host_drv} loaded, but no lib${lib}-rdmav*.so on this host"
        report "  (the vendor's userspace package is not installed; the image's own provider is used)"
        continue
    fi
    BINDS+=("${prov}:${VERBS_DIR}/$(basename "${prov}")")
    report "${vendor}: driver ${host_drv} -> ${prov}"

    # libibverbs loads a provider only when /etc/libibverbs.d names it, and an image that never had
    # this vendor has no such file: rdma-core 50 ships no ionic provider at all. Without this the
    # provider bind above is inert and ibv_devinfo still reports nothing.
    if [ -f "/etc/libibverbs.d/${lib}.driver" ]; then
        BINDS+=("/etc/libibverbs.d/${lib}.driver:/etc/libibverbs.d/${lib}.driver")
    else
        report "  WARNING: /etc/libibverbs.d/${lib}.driver missing on this host;"
        report "           libibverbs will ignore the provider unless the image supplies it"
    fi

    if dv="$(find_first "${dv_name}")"; then
        BINDS+=("${dv}:${dv_dest}")
        report "  direct-verbs: ${dv} -> ${dv_dest}"
    fi
done

case "${MODE}" in
    report)
        if [ ${#BINDS[@]} -eq 0 ]; then
            echo "Nothing to bind: containers on this host will use the provider built into the image."
        else
            echo
            echo "Bind flags:"
            printf '    -B %s\n' "${BINDS[@]}"
        fi
        ;;
    env)
        [ ${#BINDS[@]} -gt 0 ] && (IFS=,; echo "${BINDS[*]}")
        ;;
    flags)
        [ ${#BINDS[@]} -gt 0 ] && printf -- '-B %s ' "${BINDS[@]}" && echo
        ;;
esac
exit 0
