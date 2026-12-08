# LanWhisk Makefile

.PHONY: all build test coverage format lint vendors app app-signed release clean help

# The sources both format and lint operate on, named once so the two cannot drift apart.
FORMAT_PATHS = Package.swift Sources Tests scripts/make-icon.swift

# Default target
all: build

# Build the application
build:
	swift build

# Run the test suite, each test in its own process
test:
	swift test --parallel --explicit-target-dependency-import-check error

# Run the test suite and enforce the coverage floors (what CI runs)
coverage:
	./scripts/coverage.sh

# Format the sources in place
format:
	swift format --in-place --recursive $(FORMAT_PATHS)

# The check CI runs. --strict is what makes a finding fail: plain `lint` reports problems and
# still exits 0. Not every finding is fixable by `make format` — the documentation-comment
# rules need editing by hand.
lint:
	swift format lint --strict --recursive $(FORMAT_PATHS)

# Refresh the bundled IEEE vendor registries (downloads them)
vendors:
	swift run -c release lanwhisk-tool update-vendors

# Build LanWhisk.app for local use (ad-hoc signed)
app:
	./scripts/build-app.sh

# Build LanWhisk.app with a provisioned development signature (needs DEVELOPMENT_TEAM)
app-signed:
	./scripts/build-signed-app.sh

# Build a distributable release and update the Homebrew cask
release:
	./scripts/release.sh

# Clean build artifacts
clean:
	rm -rf .build LanWhisk.app LanWhisk.zip LanWhisk.xcodeproj

# Show help
help:
	@echo "Available targets:"
	@echo "  build       - Build the application"
	@echo "  test        - Run the test suite"
	@echo "  coverage    - Run the test suite and enforce the coverage floors (what CI runs)"
	@echo "  format      - Format the sources in place"
	@echo "  lint        - Check formatting and lint rules (what CI runs)"
	@echo "  vendors     - Refresh the bundled IEEE vendor registries"
	@echo "  app         - Build LanWhisk.app (ad-hoc signed, local use)"
	@echo "  app-signed  - Build LanWhisk.app with a provisioned development signature"
	@echo "  release     - Build a distributable release and update the cask"
	@echo "  clean       - Clean build artifacts"
	@echo "  help        - Show this help"
