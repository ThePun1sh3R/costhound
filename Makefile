VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
LDFLAGS := -s -w -X main.version=$(VERSION)
PLATFORMS := linux/amd64 linux/arm64 darwin/amd64 darwin/arm64 windows/amd64
# The official build includes the paid features (files tagged "pro"); the
# open-source tree builds without them.
TAGS ?= pro

.PHONY: build build-free license-tool test e2e e2e-fast e2e-shard price-audit gcp-schemas release public

build:
	go build -tags "$(TAGS)" -ldflags "$(LDFLAGS)" -o bin/costhound .

build-free:
	go build -ldflags "$(LDFLAGS)" -o bin/costhound-free .

# The seller's license tool (never exported: it signs with the seller's key).
license-tool:
	@test -d cmd/costhound-license || { echo "the seller's license tool isn't part of the open-source tree" >&2; exit 1; }
	go build -tags pro -o bin/costhound-license ./cmd/costhound-license

# Both builds must compile, vet and pass their tests.
test:
	go vet ./...
	go test ./...
	go vet -tags pro ./...
	go test -tags pro ./...

# End-to-end run of the real binary against a local AWS emulator (moto).
# Never touches real AWS.
e2e: build
	scripts/e2e-moto.sh

# The sourced e2e parts in parallel groups, each on its own moto, or only the
# parts for a change: make e2e-fast SHARDS=4, make e2e-fast E2E_CHECKS=idle-efs,
# make e2e-fast E2E_SINCE=main. Skips the base parts, so `make e2e` stays the
# gate before a release. Memory: up to SHARDS x 6G (docs/dev/e2e-fast.md).
e2e-fast e2e-shard: build
	scripts/e2e-shard.sh $(E2E_ARGS)

# Opt-in live price audits: Azure Retail Prices, GCP Cloud Billing Catalog, AWS Price List (network). Not part of test/e2e.
# GCP needs COSTHOUND_GCP_CATALOG_KEY, AWS needs COSTHOUND_AUDIT_AWS_PROFILE; each skips without it.
price-audit:
	COSTHOUND_LIVE_PRICES=1 go test -tags pro -run TestLivePriceAudit -count=1 -v ./internal/azure/
	COSTHOUND_LIVE_PRICES=1 go test -tags pro -run TestLivePriceAudit -count=1 -v ./internal/gcp/
	COSTHOUND_LIVE_PRICES=1 go test -tags pro -run TestLivePriceAudit -count=1 -v -timeout 45m ./internal/pricing/
	COSTHOUND_LIVE_PRICES=1 go test -tags pro -run TestLiveLoaderAudit -count=1 -v -timeout 45m ./internal/inventory/

# Refresh the trimmed Google API schemas in internal/gcp/**/testdata/discovery
# from the live discovery documents (network, no login). The offline schema
# test then checks every Go type costhound decodes Google JSON into against
# them. Not part of test/e2e.
gcp-schemas:
	COSTHOUND_REFRESH_GCP_SCHEMAS=1 go test -tags pro -run TestRefreshDiscoverySchemas -count=1 -v ./internal/gcp/ ./internal/gcp/gcpmonitor/ ./internal/gcp/gcprice/

# Cross-compiled official binaries, a .gz of each (the installer prefers it:
# a much smaller download) + checksums of both in dist/.
# A binary over MAX_BINARY_BYTES fails the release: something turned the
# linker's unused-method pruning off again (docs/dev/binary-size.md).
MAX_BINARY_BYTES ?= 100000000
release: test
	@mkdir -p dist
	@for p in $(PLATFORMS); do \
		os=$${p%%/*}; arch=$${p##*/}; ext=; [ $$os = windows ] && ext=.exe; \
		out=dist/costhound_$(VERSION)_$${os}_$${arch}$$ext; \
		CGO_ENABLED=0 GOOS=$$os GOARCH=$$arch go build -tags "$(TAGS)" -trimpath -ldflags "$(LDFLAGS)" -o $$out . && echo $$out && \
		{ [ $$(wc -c < $$out) -le $(MAX_BINARY_BYTES) ] || { echo "$$out is over $(MAX_BINARY_BYTES) bytes, the release size limit: see docs/dev/binary-size.md" >&2; false; }; } && \
		gzip -9 -n -c $$out > $$out.gz && echo $$out.gz || exit 1; \
	done
	@cd dist && sha256sum costhound_$(VERSION)_* > SHA256SUMS

# Export the open-source tree (no paid code) to PUBLIC_DIR and prove it builds.
PUBLIC_DIR ?= ../costhound-public
public:
	scripts/export-public.sh $(PUBLIC_DIR)
