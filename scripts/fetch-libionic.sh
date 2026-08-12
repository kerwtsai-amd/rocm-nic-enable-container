#!/usr/bin/env bash
# Fetch the AMD Pensando libionic userspace RDMA provider into providers/.
#
# Unlike Broadcom's libbnxt_re, the AI NIC provider is published openly, so the build can obtain it
# itself. AMD releases it inside an "AI NIC bundle" alongside the matching ionic/ionic_rdma kernel
# driver, in two forms:
#
#   ubuntu/<bundle>/  an apt repo with prebuilt libionic1 / libionic-dev .debs  (default here)
#   el9/<bundle>/     RPMs, and for the newest bundles a libionic-<version>.src.rpm  (--source)
#
# The two forms are not interchangeable, and neither is one bundle for another: the provider and
# the kernel module share a private ABI and are released as a pair. Get it wrong and every device
# is rejected at open time with
#
#   libibverbs: Warning: Driver ionic does not support the kernel ABI of 4 (supports 1 to 1)
#
# So pick the bundle that matches the host: `modinfo ionic_rdma | grep ^version` (or `dpkg -l
# ionic-dkms`) names the driver release, and `ibv_devinfo | grep fw_ver` names the bundle. The
# default below is only a fallback for a machine with no AI NIC to detect -- pass --bundle, or
# AINIC_BUNDLE, for the host you are actually building for.
#
# The prebuilt .deb is preferred over building the source because it is the very binary the host
# runs, and because only the newest bundles publish source at all -- that source targets the
# upstreamed in-tree ionic driver (kernel ABI 1), not the out-of-tree DKMS driver (ABI 4) a host
# on one of the older bundles is likely to be running.
#
# Downloads land in <dest>/<bundle>/, so the bundle a provider came from stays attached to it: two
# clusters on different AI NIC releases can be staged side by side, and a stale download can never
# be mistaken for the one the current AINIC_BUNDLE asks for. (libbnxt_re needs no such thing -- its
# version is in the tarball name.)
#
# Usage:
#   scripts/fetch-libionic.sh                          # host-matching bundle, prebuilt .debs
#   scripts/fetch-libionic.sh --bundle 1.125.0-a-187   # a specific bundle
#   scripts/fetch-libionic.sh --codename jammy         # for an Ubuntu 22.04 base image
#   scripts/fetch-libionic.sh --source                 # build-from-source tarball instead
#   scripts/fetch-libionic.sh --list                   # what bundles exist upstream
#   scripts/fetch-libionic.sh --dest /tmp/x --force    # re-download somewhere else

set -euo pipefail

REPO_URL="${REPO_URL:-https://repo.radeon.com/amdainic/pensando}"
BUNDLE="${AINIC_BUNDLE:-1.117.5-a-147}"
CODENAME="${CODENAME:-noble}"
DIST="${DIST:-el9}"          # only used by --source
DEST="providers"
MODE=binary
FORCE=0

while [ $# -gt 0 ]; do
    case "$1" in
        --bundle)   BUNDLE="$2";   shift 2 ;;
        --codename) CODENAME="$2"; shift 2 ;;
        --dest)     DEST="$2";     shift 2 ;;
        --dist)     DIST="$2";     shift 2 ;;
        --source)   MODE=source;   shift ;;
        --force)    FORCE=1;       shift ;;
        --list)
            echo "Bundles under ${REPO_URL}/ubuntu/ (prebuilt .debs):"
            curl -fsSL "${REPO_URL}/ubuntu/" | sed 's/<[^>]*>//g' | grep -oE '^[0-9][^/ ]*/' | sort -Vu
            echo "Bundles under ${REPO_URL}/${DIST}/ (--source builds from these):"
            curl -fsSL "${REPO_URL}/${DIST}/" | sed 's/<[^>]*>//g' | grep -oE '^[0-9][^/ ]*/' | sort -Vu
            exit 0
            ;;
        -h|--help) sed -n '2,36p' "$0" | sed 's/^# \?//'; exit 0 ;;
        *) echo "ERROR: unknown option '$1'" >&2; exit 1 ;;
    esac
done

command -v curl >/dev/null    || { echo "ERROR: curl is required" >&2; exit 1; }
command -v python3 >/dev/null || { echo "ERROR: python3 is required" >&2; exit 1; }

OUT_DIR="${DEST}/${BUNDLE}"
mkdir -p "${OUT_DIR}"

if [ "${MODE}" = binary ]; then
    APT_URL="${REPO_URL}/ubuntu/${BUNDLE}"
    INDEX_URL="${APT_URL}/dists/${CODENAME}/main/binary-amd64/Packages"
    echo "Looking for libionic in ${INDEX_URL}"

    # libionic1 carries the provider itself; libionic-dev adds infiniband/ionic_dv.h, which the
    # ANP RCCL plugin needs to build. Both are a few tens of KB, so take the pair.
    PKGS="$(curl -fsSL "${INDEX_URL}" | awk 'BEGIN { RS = ""; FS = "\n" }
        {
            p = ""; v = ""; f = ""
            for (i = 1; i <= NF; i++) {
                if      ($i ~ /^Package: /)  p = substr($i, 10)
                else if ($i ~ /^Version: /)  v = substr($i, 10)
                else if ($i ~ /^Filename: /) f = substr($i, 11)
            }
            if (p == "libionic1" || p == "libionic-dev") print v, f
        }')" || true

    if [ -z "${PKGS}" ]; then
        echo "ERROR: bundle ${BUNDLE} publishes no libionic .deb for ${CODENAME}" >&2
        echo "       Newer bundles (1.130.x) ship source only; build it with --source, but check" >&2
        echo "       first that its kernel ABI matches the host's ionic_rdma driver." >&2
        echo "       Run '$0 --list' to see the available bundles." >&2
        exit 1
    fi

    echo "${PKGS}" | while read -r version filename; do
        out="${OUT_DIR}/$(basename "${filename}")"
        if [ -f "${out}" ] && [ "${FORCE}" -eq 0 ]; then
            echo "Already present: ${out} (use --force to re-download)"
            continue
        fi
        curl -fsSL -o "${out}" "${APT_URL}/${filename}"
        echo "Fetched ${out} (${version}, from bundle ${BUNDLE})"
    done
    exit 0
fi

INDEX_URL="${REPO_URL}/${DIST}/${BUNDLE}/"
echo "Looking for libionic source in ${INDEX_URL}"
SRPM_NAME="$(curl -fsSL "${INDEX_URL}" \
    | grep -oE "libionic-[0-9][0-9.]*-[0-9]+\.${DIST}\.src\.rpm" \
    | sort -Vu | tail -1)" || true

if [ -z "${SRPM_NAME:-}" ]; then
    echo "ERROR: no libionic source RPM under ${INDEX_URL}" >&2
    echo "       Only the newest bundles publish one; drop --source to take the prebuilt .deb." >&2
    echo "       Run '$0 --list' to see the available bundles." >&2
    exit 1
fi

# libionic-26.07.30.002-1.el9.src.rpm -> 26.07.30.002
VERSION="$(echo "${SRPM_NAME}" | sed -E "s/^libionic-([0-9.]+)-[0-9]+\.${DIST}\.src\.rpm$/\1/")"
TARBALL="${OUT_DIR}/libionic-${VERSION}.tar.gz"

if [ -f "${TARBALL}" ] && [ "${FORCE}" -eq 0 ]; then
    echo "Already present: ${TARBALL} (use --force to re-download)"
    exit 0
fi

TMPDIR_FETCH="$(mktemp -d)"
trap 'rm -rf "${TMPDIR_FETCH}"' EXIT

echo "Downloading ${SRPM_NAME}"
curl -fsSL -o "${TMPDIR_FETCH}/src.rpm" "${INDEX_URL}${SRPM_NAME}"

# Extraction is done in python rather than with rpm2cpio, which Ubuntu images do not ship.
python3 - "${TMPDIR_FETCH}/src.rpm" "${TARBALL}" <<'PY'
import gzip, lzma, struct, sys

rpm_path, out_path = sys.argv[1], sys.argv[2]
blob = open(rpm_path, 'rb').read()

def skip_header(buf, off):
    """Advance past one RPM header section (lead-less), returning the new offset."""
    if buf[off:off + 4] != b'\x8e\xad\xe8\x01':
        raise SystemExit(f'not an RPM header at offset {off}')
    nindex, hsize = struct.unpack('>II', buf[off + 8:off + 16])
    return off + 16 + nindex * 16 + hsize

off = skip_header(blob, 96)          # 96-byte lead, then the signature header,
off += -off % 8                      # which is padded to an 8-byte boundary,
off = skip_header(blob, off)         # then the main header, then the payload.

payload = blob[off:]
if payload[:3] == b'\x1f\x8b\x08':
    payload = gzip.decompress(payload)
elif payload[:6] == b'\xfd7zXZ\x00':
    payload = lzma.decompress(payload)
else:
    raise SystemExit(f'unsupported payload compression {payload[:4].hex()}; install rpm2cpio')

# cpio "newc": 110-byte ASCII header, then the NUL-terminated name and the data, each padded
# to a 4-byte boundary. Only the source tarball is wanted; the spec file is regenerated anyway.
pos = 0
while True:
    if payload[pos:pos + 6] != b'070701':
        raise SystemExit(f'bad cpio header at {pos}')
    fields = [int(payload[pos + 6 + i * 8:pos + 14 + i * 8], 16) for i in range(13)]
    size, namesize = fields[6], fields[11]
    name_off = pos + 110
    name = payload[name_off:name_off + namesize - 1].decode()
    data_off = name_off + namesize
    data_off += -data_off % 4
    if name.lstrip('./') == 'TRAILER!!!':
        raise SystemExit('no .tar.gz member found in the source RPM')
    if name.endswith('.tar.gz'):
        open(out_path, 'wb').write(payload[data_off:data_off + size])
        break
    pos = data_off + size
    pos += -pos % 4
PY

echo "Extracted ${TARBALL} ($(du -h "${TARBALL}" | cut -f1), from bundle ${BUNDLE})"
