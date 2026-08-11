# ROCm bnxt Container — build the clean base image, then example images on top of it.
#
#   make base            # build base.sif  (ROCm + libbnxt_re + rdma/ibverbs)
#   make rochpl          # build examples/rochpl/rochpl.sif        (needs base.sif)
#   make transferbench   # build examples/transferbench/transferbench.sif (needs base.sif)
#   make examples        # build every example image
#   make all             # base + examples
#   make clean           # remove built *.sif images
#
# Notes
#   * Example .def files use `Bootstrap: localimage` / `From: base.sif`; that path is resolved
#     relative to the build working directory, so every target below builds from the repo root.
#   * ROCm "complete" images need a large scratch area (~15-25 GB+). Override APPTAINER_TMPDIR
#     if /tmp is small:  make base APPTAINER_TMPDIR=/path/to/big/fs/apptainer-build

APPTAINER        ?= apptainer
BNXT_VERSION     ?= 234.0.154.0
BNXT_TARBALL     := libbnxt_re-$(BNXT_VERSION).tar.gz
APPTAINER_TMPDIR ?= /tmp/apptainer-build-$(USER)
export APPTAINER_TMPDIR

BASE_SIF := base.sif
BASE_DEF := base.def

ROCHPL_SIF := examples/rochpl/rochpl.sif
ROCHPL_DEF := examples/rochpl/rochpl.def
TB_SIF     := examples/transferbench/transferbench.sif
TB_DEF     := examples/transferbench/transferbench.def
RCCL_SIF   := examples/rccl-tests/rccl-tests.sif
RCCL_DEF   := examples/rccl-tests/rccl-tests.def

.PHONY: all base examples rochpl transferbench rccl-tests clean help

help:
	@echo "Targets: base | rochpl | transferbench | rccl-tests | examples | all | clean"
	@echo "  BNXT_VERSION=$(BNXT_VERSION)  (expects $(BNXT_TARBALL) next to base.def)"
	@echo "  APPTAINER_TMPDIR=$(APPTAINER_TMPDIR)"

all: base examples

base: $(BASE_SIF)

$(BASE_SIF): $(BASE_DEF) $(BNXT_TARBALL)
	@mkdir -p "$(APPTAINER_TMPDIR)"
	$(APPTAINER) build --build-arg BNXT_VERSION=$(BNXT_VERSION) --force $(BASE_SIF) $(BASE_DEF)

$(BNXT_TARBALL):
	@echo "ERROR: $(BNXT_TARBALL) not found next to base.def."; \
	echo "       Download the Broadcom libbnxt_re source tarball (see README) and place it here,"; \
	echo "       or build another version with:  make base BNXT_VERSION=<x.y.z.w>"; \
	exit 1

examples: rochpl transferbench rccl-tests

rochpl: $(ROCHPL_SIF)

$(ROCHPL_SIF): $(ROCHPL_DEF) $(BASE_SIF)
	@mkdir -p "$(APPTAINER_TMPDIR)"
	$(APPTAINER) build --force $(ROCHPL_SIF) $(ROCHPL_DEF)

transferbench: $(TB_SIF)

$(TB_SIF): $(TB_DEF) $(BASE_SIF)
	@mkdir -p "$(APPTAINER_TMPDIR)"
	$(APPTAINER) build --force $(TB_SIF) $(TB_DEF)

rccl-tests: $(RCCL_SIF)

$(RCCL_SIF): $(RCCL_DEF) $(BASE_SIF)
	@mkdir -p "$(APPTAINER_TMPDIR)"
	$(APPTAINER) build --force $(RCCL_SIF) $(RCCL_DEF)

clean:
	rm -f $(BASE_SIF) $(ROCHPL_SIF) $(TB_SIF) $(RCCL_SIF)
