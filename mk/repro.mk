# Reproducibility: second build without ccache into a separate workspace/repo, then compare apks by sha256 (signature excluded).
# APKINDEX is signed per run and is excluded from the comparison (only *.apk are compared).
REPRO_A ?= $(OUT)/repo
REPRO_B ?= $(OUT)/repo-repro
A ?= $(REPRO_A)
B ?= $(REPRO_B)

.PHONY: repro-build repro-all verify-repro repro-import clean-workspaces

# Second (no-cache) build of every package, in PACKAGES order, into $(OUT)/repo-repro. Roughly doubles the package build
# time (the first build benefits from ccache, this one does not). Needed before a full verify-repro.
# Each repro build uses the build packages its reference apk in $(REPRO_A) recorded, at the recorded versions
# (melange-build.sh --pin-env-from): Wolfi publishes new revisions all the time, and an apk records its resolved build
# environment, so an unpinned rebuild hours later differs from the reference even when every built file is identical.
repro-all:
	$(call logged, $(foreach p,$(PACKAGES),$(MAKE) --no-print-directory repro-build PKG=$(p) &&) true)

# Remove the per-package workspaces and staging dirs that failed builds leave behind. The build output is root-owned,
# so the removal runs inside the wolfi_sdk container. Keeps $(OUT)/repo, out/cache, $(OUT)/results and $(OUT)/logs.
clean-workspaces:
	$(call logged, source scripts/lib/common.sh; mkdir -p $(OUT); \
	  tool wolfi_sdk -v "$$PWD/$(OUT):/o" --entrypoint sh -- -c 'cd /o && rm -rf workspace ws-repro stage rendered'; \
	  log_info "cleaned $(OUT)/workspace $(OUT)/ws-repro $(OUT)/stage $(OUT)/rendered")

repro-build:
	@test -n "$(PKG)" || { echo "usage: make repro-build PKG=<name>" >&2; exit 2; }
	$(call logged, MIN_GB=$(MIN_GB) scripts/check-disk.sh && \
	  scripts/melange-build.sh $(PKG) --no-cache --workspace-root $(OUT)/ws-repro --out $(REPRO_B) --deps-repo $(REPRO_A) --pin-env-from $(REPRO_A))

# Set SUBSET=1 when $(OUT)/repo-repro holds only some packages (per-package runs): names only in A are then skipped.
verify-repro:
	$(call logged, scripts/verify-repro.sh apks $(if $(SUBSET),--subset-of-b) $(A) $(B))

# laptop: unpack a host repo tarball (tar of the host's $(OUT)/repo) to compare against a laptop repro-build
repro-import:
	@test -n "$(BUNDLE)" -a -f "$(BUNDLE)" || { echo "usage: make repro-import BUNDLE=<repo.tar[.gz]>" >&2; exit 2; }
	rm -rf $(OUT)/repo-host && mkdir -p $(OUT)/repo-host
	tar -xf "$(BUNDLE)" -C $(OUT)/repo-host
	@echo "unpacked into $(OUT)/repo-host. Next (percona-server-wolfi docs/BUILD-HOST.md, laptop procedure): cp -a $(OUT)/repo-host/. $(OUT)/repo/;"
	@echo "make repro-build PKG=<name>; make verify-repro SUBSET=1 A=$(OUT)/repo-host B=$(OUT)/repo-repro"
