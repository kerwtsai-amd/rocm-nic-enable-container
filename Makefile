# ROCm bnxt Container — build the clean base image, then example images on top of it.
#
#   make base            # build base.sif  (ROCm 7.2 + libbnxt_re + rdma/ibverbs)
#   make base-therock    # build base-therock.sif  (same, on ROCm 7.14.0 "-full")
#   make base-vllm       # build base-vllm.sif     (same, on the ROCm 7.14 vLLM image)
#   make base-sglang     # build base-sglang.sif   (same, on the ROCm 7.14 SGLang image)
#   make rochpl          # build examples/rochpl/rochpl.sif        (needs base.sif)
#   make transferbench   # build examples/transferbench/transferbench.sif (needs base.sif)
#   make infera          # build examples/infera/{infera,etcd}.sif (opt-in, not in `examples`)
#   make examples        # build every example image
#   make all             # base + examples
#   make clean           # remove built *.sif images
#
# Notes
#   * Example .def files use `Bootstrap: localimage` / `From: {{ BASE_IMAGE }}`; that path is
#     resolved relative to the build working directory, so every target builds from the repo root.
#     Pick the base with EXAMPLE_BASE=  (default base.sif; use base-therock.sif for ROCm 7.14.0).
#   * ROCm "complete"/"full" images need a large scratch area (~15-25 GB+), and the vLLM/SGLang
#     bases are far bigger (~24-30 GB compressed, so budget 60 GB+). Override APPTAINER_TMPDIR
#     if /tmp is small:  make base APPTAINER_TMPDIR=/path/to/big/fs/apptainer-build

APPTAINER        ?= apptainer
BNXT_VERSION     ?= 234.0.154.0
BNXT_TARBALL     := libbnxt_re-$(BNXT_VERSION).tar.gz
APPTAINER_TMPDIR ?= /tmp/apptainer-build-$(USER)
export APPTAINER_TMPDIR

BASE_ARGS := --build-arg BNXT_VERSION=$(BNXT_VERSION) --force

BASE_SIF := base.sif
BASE_DEF := base.def

# base-therock.def is a template: the same provider/rdma layer over a swappable BASE_IMAGE.
THEROCK_DEF    := base-therock.def
THEROCK_SIF    := base-therock.sif
VLLM_SIF       := base-vllm.sif
SGLANG_SIF     := base-sglang.sif
THEROCK_IMAGE  ?= rocm/dev-ubuntu-24.04:7.14.0-full
VLLM_IMAGE     ?= rocm/vllm:rocm7.14.0_cdna_ubuntu24.04_py3.14_pytorch_2.11.0_vllm_0.23.0
SGLANG_IMAGE   ?= rocm/sgl-dev:v0.5.13.post1-ubuntu24.04-py3.14-rocm7.14

# Which base image the example images bootstrap from. Override to stack the examples on the
# TheRock base instead:  make rccl-tests EXAMPLE_BASE=base-therock.sif
EXAMPLE_BASE ?= $(BASE_SIF)

ROCHPL_SIF := examples/rochpl/rochpl.sif
ROCHPL_DEF := examples/rochpl/rochpl.def
TB_SIF     := examples/transferbench/transferbench.sif
TB_DEF     := examples/transferbench/transferbench.def
RCCL_SIF   := examples/rccl-tests/rccl-tests.sif
RCCL_DEF   := examples/rccl-tests/rccl-tests.def

# The infera example is the one whose workload *is* the engine image: there is nothing of ours to
# layer on top, so infera.sif is built straight from base-therock.def (the same provider/rdma
# layer as the base images) over INFERA_IMAGE, rather than from a .def of its own on EXAMPLE_BASE.
# Alongside it, a tiny etcd image for the service registry the router and workers coordinate
# through.
INFERA_SIF := examples/infera/infera.sif
INFERA_IMAGE ?= rocm/infera:vllm-v0.1.1
ETCD_SIF   := examples/infera/etcd.sif
ETCD_IMAGE ?= quay.io/coreos/etcd:v3.5.14

.PHONY: all base base-therock base-vllm base-sglang examples rochpl transferbench \
        rccl-tests infera infera-etcd clean help

help:
	@echo "Targets: base | base-therock | base-vllm | base-sglang"
	@echo "         rochpl | transferbench | rccl-tests | infera | examples | all | clean"
	@echo "  BNXT_VERSION=$(BNXT_VERSION)  (expects $(BNXT_TARBALL) next to base.def)"
	@echo "  EXAMPLE_BASE=$(EXAMPLE_BASE)  (base image the examples bootstrap from)"
	@echo "  APPTAINER_TMPDIR=$(APPTAINER_TMPDIR)"
	@echo "  base-therock.def BASE_IMAGE per target:"
	@echo "    base-therock  THEROCK_IMAGE=$(THEROCK_IMAGE)"
	@echo "    base-vllm     VLLM_IMAGE=$(VLLM_IMAGE)"
	@echo "    base-sglang   SGLANG_IMAGE=$(SGLANG_IMAGE)"
	@echo "    infera        INFERA_IMAGE=$(INFERA_IMAGE)"

all: base examples

base: $(BASE_SIF)

$(BASE_SIF): $(BASE_DEF) $(BNXT_TARBALL)
	@mkdir -p "$(APPTAINER_TMPDIR)"
	$(APPTAINER) build --build-arg BNXT_VERSION=$(BNXT_VERSION) --force $(BASE_SIF) $(BASE_DEF)

base-therock: $(THEROCK_SIF)
base-vllm:    $(VLLM_SIF)
base-sglang:  $(SGLANG_SIF)

$(THEROCK_SIF): $(THEROCK_DEF) $(BNXT_TARBALL)
	@mkdir -p "$(APPTAINER_TMPDIR)"
	$(APPTAINER) build --build-arg BASE_IMAGE=$(THEROCK_IMAGE) $(BASE_ARGS) $@ $(THEROCK_DEF)

$(VLLM_SIF): $(THEROCK_DEF) $(BNXT_TARBALL)
	@mkdir -p "$(APPTAINER_TMPDIR)"
	$(APPTAINER) build --build-arg BASE_IMAGE=$(VLLM_IMAGE) $(BASE_ARGS) $@ $(THEROCK_DEF)

$(SGLANG_SIF): $(THEROCK_DEF) $(BNXT_TARBALL)
	@mkdir -p "$(APPTAINER_TMPDIR)"
	$(APPTAINER) build --build-arg BASE_IMAGE=$(SGLANG_IMAGE) $(BASE_ARGS) $@ $(THEROCK_DEF)

$(BNXT_TARBALL):
	@echo "ERROR: $(BNXT_TARBALL) not found next to base.def."; \
	echo "       Download the Broadcom libbnxt_re source tarball (see README) and place it here,"; \
	echo "       or build another version with:  make base BNXT_VERSION=<x.y.z.w>"; \
	exit 1

examples: rochpl transferbench rccl-tests

rochpl: $(ROCHPL_SIF)

$(ROCHPL_SIF): $(ROCHPL_DEF) $(EXAMPLE_BASE)
	@mkdir -p "$(APPTAINER_TMPDIR)"
	$(APPTAINER) build --build-arg BASE_IMAGE=$(EXAMPLE_BASE) --force $(ROCHPL_SIF) $(ROCHPL_DEF)

transferbench: $(TB_SIF)

$(TB_SIF): $(TB_DEF) $(EXAMPLE_BASE)
	@mkdir -p "$(APPTAINER_TMPDIR)"
	$(APPTAINER) build --build-arg BASE_IMAGE=$(EXAMPLE_BASE) --force $(TB_SIF) $(TB_DEF)

rccl-tests: $(RCCL_SIF)

$(RCCL_SIF): $(RCCL_DEF) $(EXAMPLE_BASE)
	@mkdir -p "$(APPTAINER_TMPDIR)"
	$(APPTAINER) build --build-arg BASE_IMAGE=$(EXAMPLE_BASE) --force $(RCCL_SIF) $(RCCL_DEF)

# Not part of `make examples`: it pulls its own 12 GB engine image rather than stacking on
# EXAMPLE_BASE, so it is opt-in.
infera: $(INFERA_SIF) infera-etcd

$(INFERA_SIF): $(THEROCK_DEF) $(BNXT_TARBALL)
	@mkdir -p "$(APPTAINER_TMPDIR)"
	$(APPTAINER) build --build-arg BASE_IMAGE=$(INFERA_IMAGE) $(BASE_ARGS) $@ $(THEROCK_DEF)

infera-etcd: $(ETCD_SIF)

$(ETCD_SIF):
	$(APPTAINER) pull -F $@ docker://$(ETCD_IMAGE)

clean:
	rm -f $(BASE_SIF) $(THEROCK_SIF) $(VLLM_SIF) $(SGLANG_SIF) $(INFERA_SIF) \
	      $(ROCHPL_SIF) $(TB_SIF) $(RCCL_SIF) $(ETCD_SIF)
