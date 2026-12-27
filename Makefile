# With only the Command Line Tools installed, SwiftPM does not find the
# swift-testing macro plugin on its own (seen with Swift 6.4.2, CLT 27.2).
# Pass its path explicitly when it exists; Xcode toolchains don't need this.
TESTING_PLUGINS := $(shell xcode-select -p)/usr/lib/swift/host/plugins/testing
TEST_FLAGS := $(if $(wildcard $(TESTING_PLUGINS)),-Xswiftc -plugin-path -Xswiftc $(TESTING_PLUGINS))

.PHONY: build test app run release test-update
build:
	swift build

test:
	swift test $(TEST_FLAGS)

# Disc to Plex.app in build/ (signed with the local certificate if present, else ad hoc; see scripts/make-app.sh).
app:
	scripts/make-app.sh

run: app
	open "build/Disc to Plex.app"

# Dry run by default; publish with: make release PUBLISH=1
release:
	scripts/release.sh $(if $(filter 1,$(PUBLISH)),--publish)

test-update:
	scripts/test-update.sh
