# Pinned source tarballs (see scripts/fetch-all-sources.sh).
.PHONY: sources
sources:
	$(call logged, scripts/fetch-all-sources.sh $(VERSION_FILE))

# Local git mirrors of the repositories the recipes clone by tag (scripts/git-mirror.sh, out/cache/git): melange-build.sh
# makes git in the builds use them. Pins come from the version file. gRPC is mirrored with every submodule its tag
# pins (valkey-search). The repositories fetched by commit (valkey-packaging, valkey-audit, RapidJSON, highwayhash,
# googletest) are small depth-1 fetches and are not mirrored.
.PHONY: git-mirrors
git-mirrors:
	$(call logged, source scripts/lib/common.sh; v() { vars_get $(VERSION_FILE) "$$1"; }; \
	  scripts/git-mirror.sh https://github.com/valkey-io/valkey "$$(v valkey_tag)" "$$(v valkey_commit)" && \
	  scripts/git-mirror.sh https://github.com/valkey-io/valkey-json "$$(v json_tag)" "$$(v json_commit)" && \
	  scripts/git-mirror.sh https://github.com/valkey-io/valkey-bloom "$$(v bloom_tag)" "$$(v bloom_commit)" && \
	  scripts/git-mirror.sh https://github.com/valkey-io/valkey-ldap "$$(v ldap_tag)" "$$(v ldap_commit)" && \
	  scripts/git-mirror.sh https://github.com/valkey-io/valkey-search "$$(v search_tag)" "$$(v search_commit)" && \
	  scripts/git-mirror.sh https://github.com/grpc/grpc "$$(v search_grpc_tag)" "$$(v search_grpc_commit)" && \
	  scripts/git-mirror.sh https://github.com/google/benchmark "$$(v search_benchmark_tag)" "$$(v search_benchmark_commit)")
