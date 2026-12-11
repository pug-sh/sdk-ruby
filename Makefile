# sdk-ruby developer tasks. Mirrors sdk-node / sdk-go proto vendoring: the gem carries its
# generated code (lib/pug/gen), so consumers just `gem install` with no Buf Schema Registry
# involvement.

.PHONY: sync-protos protos check-codegen proto-latest lint deadcode test build check ci

# `ci` must run `protos` before `check-codegen` diffs lib/pug/gen, and `protos` rewrites files the
# tests load. Keep everything serial even under `make -jN` so a parallel run can't race.
.NOTPARALLEL:

# BSR module + pinned commit that proto/ is vendored from. The pin makes `make sync-protos`
# reproducible and taking newer upstream protos a deliberate, reviewable change: builds and CI
# never touch BSR (proto/ + lib/pug/gen are committed). To bump: run `make proto-latest` for the
# newest commit, set PROTO_COMMIT below, then `make sync-protos && make protos` and review the diff.
PROTO_MODULE  := buf.build/pugsh/pug
PROTO_COMMIT  := e5157e4cd5d14f2cab17959bbf29c899

# The first commit with public/protocol/v1. While PROTO_COMMIT predates it, sync-protos takes that
# package from here; after that this pin goes unused, and the repin deletes it.
PROTOCOL_COMMIT := 469145e8b75c4c4eab9c3632a609848c

# The Ruby generator is built into protoc, so only this exact protoc reproduces lib/pug/gen.
PROTOC_VERSION := 36.1

# Re-vendor proto/ from the pinned BSR commit. `buf export` is a read-only download; --path is an
# allowlist and buf pulls in transitive imports (buf/validate, google WKTs) automatically. Like
# sdk-node and sdk-go, this server SDK also vendors the shared/** services it reads from. Add a
# --path when the SDK starts consuming a new package.
sync-protos:
	@command -v buf >/dev/null || { echo "buf CLI required: https://buf.build/docs/installation"; exit 1; }
	rm -rf proto
	buf export $(PROTO_MODULE):$(PROTO_COMMIT) --output proto \
	  --path sdk \
	  --path common/events/v1 \
	  --path common/v1/property_value.proto \
	  --path public/protocol/v1 \
	  --path shared/activity/v1 \
	  --path shared/insights/v1 \
	  --path shared/profiles/v1
	test -d proto/public/protocol/v1 || \
	  buf export $(PROTO_MODULE):$(PROTOCOL_COMMIT) --output proto --exclude-imports --path public/protocol/v1
	@echo "Synced SDK protos into proto/ at $(PROTO_COMMIT). Run 'make protos' to regenerate lib/pug/gen."

# The version table CheckCompatibility answers from, as vendored.
PROTOCOL_TABLE := proto/public/protocol/v1/table.proto

# Regenerate the committed Ruby code from the vendored proto/ mirror, then fill protocol.json's
# minors from the version table and write them to lib/pug/gen/required_minors.rb. If the
# well-known-event catalog changes, test/fixtures/well_known_events.golden fails the tests until
# it is reviewed and accepted with `UPDATE_GOLDEN=1 bundle exec rake test`.
protos:
	@command -v buf >/dev/null || { echo "buf CLI required: https://buf.build/docs/installation"; exit 1; }
	@protoc --version 2>/dev/null | grep -qx 'libprotoc $(PROTOC_VERSION)' \
	  || { echo "protoc $(PROTOC_VERSION) required, found: $$(protoc --version 2>&1)"; exit 1; }
	buf generate
	ruby scripts/relativize_requires.rb lib/pug/gen
	buf build proto --path $(PROTOCOL_TABLE) --exclude-imports --exclude-source-info -o -#format=json \
	  | ruby scripts/gen_protocol.rb

# CI gate: the committed generated tree and protocol.json must match a fresh generate, new files
# included.
check-codegen:
	@test -z "$$(git status --porcelain -- lib/pug/gen protocol.json)" \
	  || { git status --short -- lib/pug/gen protocol.json; echo "codegen drift: run 'make protos' and commit"; exit 1; }

# Print the newest commit on the module's main branch, to update PROTO_COMMIT above.
proto-latest:
	@buf registry module commit resolve $(PROTO_MODULE):main

lint:
	bundle exec rubocop

# Fails on any method that nothing in lib or test calls. debride itself always exits 0, so the
# target checks its report's total instead.
deadcode:
	bundle exec debride --whitelist .debride_whitelist --exclude lib/pug/gen lib test \
	  | tee /dev/stderr | grep -qx 'Total suspect LOC: 0'

test:
	bundle exec rake test

build:
	gem build pug-sh.gemspec

check: lint deadcode test build

# Strict CI target: regenerate protobufs from scratch, then run every check.
ci: protos check-codegen check
