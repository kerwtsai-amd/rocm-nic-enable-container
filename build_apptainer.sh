#!/usr/bin/env bash
# Build rochpl-bnxt.sif (libbnxt_re 236.1.155.0 / rdmav57). Apptainer unpacks OCI
# layers under APPTAINER_TMPDIR (default: /tmp).
# ROCm "complete" images need a large scratch area during build (~15–25GB+); a full /tmp causes:
#   short write ... no space left on device
#
# Usage:
#   ./build_apptainer.sh
# Or point temp to a big filesystem (recommended on login/compute nodes with small /tmp):
#   APPTAINER_TMPDIR=/srv/ext_storage/cust_amd/tmp/apptainer-build ./build_apptainer.sh

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# ROCm "complete" needs ~15-25GB+ scratch. Default to a large local fs (/tmp) instead of $HOME,
# whose small shared storage quota truncates the squashfs (corrupt image: missing /etc/passwd, /bin, ...).
DEFAULT_TMPDIR="/tmp/apptainer-build-${USER}"
export APPTAINER_TMPDIR="${APPTAINER_TMPDIR:-${DEFAULT_TMPDIR}}"
mkdir -p "$APPTAINER_TMPDIR"

echo "APPTAINER_TMPDIR=${APPTAINER_TMPDIR}"
df -h "$APPTAINER_TMPDIR" || true
echo ""

exec apptainer build --force rochpl-bnxt.sif rochpl-bnxt.def
