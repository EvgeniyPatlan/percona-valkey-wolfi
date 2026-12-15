# Image behaviour tests (tests/image/*.bats): run on the build host against built images (percona-server-wolfi docs/BUILD-HOST.md). Every
# suite pulls its images from the registry in setup_file (a failed pull fails the suite; PS_PULL=0 uses images already
# in the local docker), and scripts/run-bats.sh fails a suite in which every test was skipped. Each test runs the same
# checks against the official image (pinned by digest in the version file) where one exists; every difference is in
# deviations.md.
RUN_BATS = scripts/run-bats.sh $(BATS)
pin = $(shell source scripts/lib/common.sh; vars_get $(VERSION_FILE) $(1))

# Server images (percona-valkey and percona-valkey-distroless): the image config, the /etc/valkey layout and the
# version fields against official_valkey_image / lab_valkey_image, the entrypoint (argument forms, VALKEY_PASSWORD,
# VALKEY_MAXMEMORY, VALKEY_BIND, umask, --user 0 and an arbitrary uid), standalone commands, RDB and AOF persistence
# across a restart (and an RDB written by the official image), replication, a sentinel failover, a three-master
# cluster, TLS (also against the OpenSSL 3 upstream image), ACL; the distroless image serving clients.
# Docker only, no network access beyond the pulls, ~6 min.
VALKEY_IMAGE ?= $(REGISTRY)/percona-valkey:$(call pin,valkey_version)
VALKEY_DISTROLESS ?= $(REGISTRY)/percona-valkey:$(call pin,valkey_version)-distroless
.PHONY: test-valkey
test-valkey: $(BATS)
	$(call logged, VALKEY_IMAGE=$(VALKEY_IMAGE) VALKEY_DISTROLESS=$(VALKEY_DISTROLESS) VERSION_FILE=$(VERSION_FILE) \
	  DOCKER="$(DOCKER)" $(RUN_BATS) tests/image/valkey.bats)

# Bundle image (percona-valkey-bundle): the config against official_bundle_image, MODULE LIST, every module loaded by
# the entrypoint and answering a command (JSON, BF, FT vector + tag search, LDAP AUTH against OpenLDAP pinned in
# versions/tools.yaml, the audit log), a config that loads a module itself, the server tests that matter for the
# bundle entrypoint (VALKEY_PASSWORD, persistence with module data). Docker only, ~4 min.
BUNDLE_IMAGE ?= $(REGISTRY)/percona-valkey-bundle:$(call pin,bundle_version)
.PHONY: test-bundle
test-bundle: $(BATS)
	$(call logged, BUNDLE_IMAGE=$(BUNDLE_IMAGE) VERSION_FILE=$(VERSION_FILE) DOCKER="$(DOCKER)" \
	  $(RUN_BATS) tests/image/bundle.bats)

# Upgrade from the previous series (tests/image/upgrade.bats): only for a series whose version file names one
# (upgrade_from_series), and the previous series' images must be in the registry (build that series first). RDB and AOF
# of our and the official previous-series images, a rolling upgrade through replication, the bundle's module data.
# Docker only, ~3 min.
UPGRADE_FROM = $(shell source scripts/lib/common.sh; vars_get $(VERSION_FILE) upgrade_from_series 2>/dev/null)
.PHONY: test-upgrade
test-upgrade: $(BATS)
	$(call logged, if [ -z "$(UPGRADE_FROM)" ]; then \
	    echo "test-upgrade: series $(SERIES) has no upgrade_from_series - nothing to test"; exit 0; fi; \
	  VERSION_FILE=$(VERSION_FILE) FROM_VERSION_FILE=series/$(UPGRADE_FROM)/versions.yaml REGISTRY=$(REGISTRY) \
	  DOCKER="$(DOCKER)" $(RUN_BATS) tests/image/upgrade.bats)
