# ROCm NIC container — build the clean base image, then example images on top of it.
#
#   make base            # build base.sif  (ROCm 7.14.0 "-full" + the RDMA/build layer)
#   make base-rocm72     # build base-rocm72.sif   (same, on the older ROCm 7.2 "-complete")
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
#   * PROVIDERS picks which userspace RDMA providers get compiled into the base images. The
#     default is none: the example launchers bind the host's own provider into the container at
#     run time (scripts/nic-host-binds.sh), which matches the host's kernel driver by construction
#     and needs no rebuild when that driver moves. Build one in when the image also has to work on
#     a node that has the NIC but not the vendor's userspace package -- common for ionic, where
#     libionic1 ships separately from the ionic_rdma driver. They coexist, so an image can carry
#     both and work on either fabric:
#         make base                        # nothing built in; the host supplies the provider
#         make base PROVIDERS=ionic        # ionic only (AMD Pensando Pollara AI NIC)
#         make base PROVIDERS=bnxt         # bnxt only (Broadcom NetXtreme/Thor2)
#         make base PROVIDERS="ionic bnxt" # both, or `make base PROVIDERS=ionic BNXT=1`
#     ionic is fetched automatically; the Broadcom tarball is proprietary and has to be dropped
#     into providers/ by hand (see README).
#   * Example .def files use `Bootstrap: localimage` / `From: {{ BASE_IMAGE }}`; that path is
#     resolved relative to the build working directory, so every target builds from the repo root.
#     Pick the base with EXAMPLE_BASE=  (default base.sif; use base-rocm72.sif for ROCm 7.2).
#   * ROCm "complete"/"full" images need a large scratch area (~15-25 GB+), and the vLLM/SGLang
#     bases are far bigger (~24-30 GB compressed, so budget 60 GB+). Override APPTAINER_TMPDIR
#     if /tmp is small:  make base APPTAINER_TMPDIR=/path/to/big/fs/apptainer-build

APPTAINER        ?= apptainer
APPTAINER_TMPDIR ?= /tmp/apptainer-build-$(USER)
export APPTAINER_TMPDIR

# Userspace RDMA providers compiled into every base image, "none" by default -- see the note above
# on why the host's own copy is usually the better source. BNXT=1 is sugar for appending bnxt to
# whatever PROVIDERS already names, since that is the common "support both vendors" case; it drops
# the "none" placeholder rather than leaving a contradictory "none bnxt".
#
# `override` so that BNXT=1 still appends when PROVIDERS was given on the command line: a
# command-line variable otherwise wins over every assignment in the makefile, and
# `make base PROVIDERS=ionic BNXT=1` would silently build ionic alone.
PROVIDERS ?= none
ifeq ($(BNXT),1)
  override PROVIDERS := $(strip $(filter-out none bnxt,$(PROVIDERS)) bnxt)
endif

PROVIDER_DIR   := providers

# Provider versions have to match the host's kernel drivers, so they are read off this machine's
# sysfs when it has the NIC in question -- building on a compute node then needs no flags at all.
# A login node usually has neither (or only one) of them, so each falls back to a published
# version that is merely a starting point. Override either explicitly to build for a host you are
# not on, and see `scripts/host-nic-versions.sh` on the target node for what to pass.
HOST_AINIC_BUNDLE := $(shell bash scripts/host-nic-versions.sh --ionic-bundle 2>/dev/null)
HOST_BNXT_VERSION := $(shell bash scripts/host-nic-versions.sh --bnxt-version 2>/dev/null)
AINIC_BUNDLE   ?= $(if $(HOST_AINIC_BUNDLE),$(HOST_AINIC_BUNDLE),1.117.5-a-147)
BNXT_VERSION   ?= $(if $(HOST_BNXT_VERSION),$(HOST_BNXT_VERSION),234.0.154.0)
# The Ubuntu release the prebuilt libionic .debs are built for; noble for every base image here.
AINIC_CODENAME ?= noble

BNXT_TARBALL   := $(PROVIDER_DIR)/libbnxt_re-$(BNXT_VERSION).tar.gz

# One def, one ROCm base image per target. base.sif is the current ROCm line (7.14, TheRock-era);
# base-rocm72.sif keeps the previous one available for anything not yet moved over.
BASE_DEF       := base.def
BASE_SIF       := base.sif
ROCM72_SIF     := base-rocm72.sif
VLLM_SIF       := base-vllm.sif
SGLANG_SIF     := base-sglang.sif
BASE_IMAGE     ?= rocm/dev-ubuntu-24.04:7.14.0-full
ROCM72_IMAGE   ?= rocm/dev-ubuntu-24.04:7.2-complete
VLLM_IMAGE     ?= rocm/vllm:rocm7.14.0_cdna_ubuntu24.04_py3.14_pytorch_2.11.0_vllm_0.23.0
SGLANG_IMAGE   ?= rocm/sgl-dev:v0.5.13.post1-ubuntu24.04-py3.14-rocm7.14

# $(call build_base,<docker image>,<output .sif>)
# AINIC_BUNDLE is passed in as well as used for fetching: the image records it so rocm-nic-check
# can compare it against the host's fw_ver later.
build_base = $(APPTAINER) build --build-arg BASE_IMAGE=$(1) --build-arg PROVIDERS="$(PROVIDERS)" \
             --build-arg AINIC_BUNDLE=$(AINIC_BUNDLE) --force $(2) $(BASE_DEF)

# Which base image the example images bootstrap from. Override to stack the examples on the older
# ROCm line instead:  make rccl-tests EXAMPLE_BASE=base-rocm72.sif
EXAMPLE_BASE ?= $(BASE_SIF)

ROCHPL_SIF := examples/rochpl/rochpl.sif
ROCHPL_DEF := examples/rochpl/rochpl.def
TB_SIF     := examples/transferbench/transferbench.sif
TB_DEF     := examples/transferbench/transferbench.def
RCCL_SIF   := examples/rccl-tests/rccl-tests.sif
RCCL_DEF   := examples/rccl-tests/rccl-tests.def
# RCCL and rccl-tests now live in the ROCm/rocm-systems super-repo (the standalone ROCm/rccl and
# ROCm/rccl-tests repos are deprecated and frozen). The ref has to suit the base image's ROCm:
# therock-7.14 is the ROCm 7.14 snapshot, i.e. base.sif. Override alongside EXAMPLE_BASE.
ROCM_SYSTEMS_REF ?= therock-7.14

# The infera example is the one whose workload *is* the engine image: there is nothing of ours to
# layer on top, so infera.sif is built straight from base.def (the same provider/rdma layer as the
# base images) over INFERA_IMAGE, rather than from a .def of its own on EXAMPLE_BASE. Alongside
# it, a tiny etcd image for the service registry the router and workers coordinate through.
INFERA_SIF := examples/infera/infera.sif
INFERA_IMAGE ?= rocm/infera:vllm-v0.1.1
ETCD_SIF   := examples/infera/etcd.sif
ETCD_IMAGE ?= quay.io/coreos/etcd:v3.5.14

.PHONY: all base base-rocm72 base-vllm base-sglang providers examples rochpl transferbench \
        rccl-tests infera infera-etcd clean help

help:
	@echo "Targets: base | base-rocm72 | base-vllm | base-sglang"
	@echo "         rochpl | transferbench | rccl-tests | infera | examples | all | clean"
	@echo "  PROVIDERS=$(PROVIDERS)  (ionic and/or bnxt, or none; BNXT=1 appends bnxt)"
	@echo "    none   nothing built in; the launchers bind the host's own provider at run time"
	@echo "           (scripts/nic-host-binds.sh --report says what this host would supply)"
	@echo "    ionic  AINIC_BUNDLE=$(AINIC_BUNDLE) $(if $(HOST_AINIC_BUNDLE),(detected on this host),(default; no AI NIC here))"
	@echo "           fetched into $(PROVIDER_DIR)/ as a prebuilt .deb for $(AINIC_CODENAME)"
	@echo "    bnxt   BNXT_VERSION=$(BNXT_VERSION) $(if $(HOST_BNXT_VERSION),(detected on this host),(default; no Broadcom NIC here))"
	@echo "           expects $(BNXT_TARBALL) (proprietary, stage it by hand)"
	@echo "  EXAMPLE_BASE=$(EXAMPLE_BASE)  (base image the examples bootstrap from)"
	@echo "  APPTAINER_TMPDIR=$(APPTAINER_TMPDIR)"
	@echo "  base.def image per target:"
	@echo "    base          BASE_IMAGE=$(BASE_IMAGE)"
	@echo "    base-rocm72   ROCM72_IMAGE=$(ROCM72_IMAGE)"
	@echo "    base-vllm     VLLM_IMAGE=$(VLLM_IMAGE)"
	@echo "    base-sglang   SGLANG_IMAGE=$(SGLANG_IMAGE)"
	@echo "    infera        INFERA_IMAGE=$(INFERA_IMAGE)"

all: base examples

# Order-only prerequisite of every base build: make sure the scratch area exists and that each
# requested provider has its source staged in providers/, fetching the ones that can be fetched.
providers:
	@mkdir -p "$(APPTAINER_TMPDIR)" "$(PROVIDER_DIR)"
	@for p in $(PROVIDERS); do \
	  case "$$p" in \
	    none) ;; \
	    ionic) ls $(PROVIDER_DIR)/$(AINIC_BUNDLE)/libionic1_*.deb >/dev/null 2>&1 \
	             || ls $(PROVIDER_DIR)/$(AINIC_BUNDLE)/libionic-*.tar.gz >/dev/null 2>&1 \
	             || bash scripts/fetch-libionic.sh --bundle $(AINIC_BUNDLE) \
	                     --codename $(AINIC_CODENAME) --dest $(PROVIDER_DIR) ;; \
	    bnxt) test -f $(BNXT_TARBALL) || { \
	            echo "ERROR: $(BNXT_TARBALL) not found."; \
	            echo "       The Broadcom libbnxt_re tarball is proprietary (see README); place it"; \
	            echo "       in $(PROVIDER_DIR)/, pick another version with BNXT_VERSION=<x.y.z.w>,"; \
	            echo "       or build without it (drop BNXT=1 / set PROVIDERS=ionic)."; \
	            exit 1; } ;; \
	    *) echo "ERROR: unknown provider '$$p' (expected: ionic, bnxt, none)"; exit 1 ;; \
	  esac; \
	done

base: $(BASE_SIF)
base-rocm72:  $(ROCM72_SIF)
base-vllm:    $(VLLM_SIF)
base-sglang:  $(SGLANG_SIF)

$(BASE_SIF): $(BASE_DEF) | providers
	$(call build_base,$(BASE_IMAGE),$@)

$(ROCM72_SIF): $(BASE_DEF) | providers
	$(call build_base,$(ROCM72_IMAGE),$@)

$(VLLM_SIF): $(BASE_DEF) | providers
	$(call build_base,$(VLLM_IMAGE),$@)

$(SGLANG_SIF): $(BASE_DEF) | providers
	$(call build_base,$(SGLANG_IMAGE),$@)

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
	$(APPTAINER) build --build-arg BASE_IMAGE=$(EXAMPLE_BASE) \
	    --build-arg ROCM_SYSTEMS_REF=$(ROCM_SYSTEMS_REF) --force $(RCCL_SIF) $(RCCL_DEF)

# Not part of `make examples`: it pulls its own 12 GB engine image rather than stacking on
# EXAMPLE_BASE, so it is opt-in.
infera: $(INFERA_SIF) infera-etcd

$(INFERA_SIF): $(BASE_DEF) | providers
	$(call build_base,$(INFERA_IMAGE),$@)

infera-etcd: $(ETCD_SIF)

$(ETCD_SIF):
	$(APPTAINER) pull -F $@ docker://$(ETCD_IMAGE)

clean:
	rm -f $(BASE_SIF) $(ROCM72_SIF) $(VLLM_SIF) $(SGLANG_SIF) $(INFERA_SIF) \
	      $(ROCHPL_SIF) $(TB_SIF) $(RCCL_SIF) $(ETCD_SIF)
