APP = MyTaskbar.app

# The app must be signed with a certificate-backed identity, and that is a
# requirement rather than a preference. macOS keys the Accessibility grant to
# the bundle's designated requirement. A certificate-backed signature makes
# that requirement the identifier plus the cert chain, which is stable across
# rebuilds; ad-hoc signing (`-`) makes it a per-build cdhash, so every rebuild
# looks like a different binary and the grant is destroyed — the TCC row is
# orphaned outright rather than merely denied, and re-granting by hand is the
# only way back. Leave this empty and the identity is auto-detected below:
# exactly one valid Apple Development identity is used, anything else is an
# error you resolve by passing SIGN_IDENTITY yourself. Ad-hoc stays reachable
# for a throwaway build via `make app SIGN_IDENTITY=-`.
SIGN_IDENTITY ?=

.DEFAULT_GOAL := help

.PHONY: help build app run launch clean check mutate

help:  ## List the targets
	@grep -hE '^[a-z-]+:.*?## ' $(MAKEFILE_LIST) \
	  | awk 'BEGIN {FS = ":.*?## "}; {printf "  make %-8s %s\n", $$1, $$2}'

build:  ## Release build of the binary
	swift build -c release

app: build  ## Build, bundle and sign the .app
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp .build/release/MyTaskbar $(APP)/Contents/MacOS/MyTaskbar
	cp Resources/Info.plist $(APP)/Contents/Info.plist
	@id="$(SIGN_IDENTITY)"; \
	if [ -z "$$id" ]; then \
	  found=$$(security find-identity -v -p codesigning | awk '/"Apple Development/ {print $$2}'); \
	  n=$$(printf '%s' "$$found" | grep -c .); \
	  if [ "$$n" -ne 1 ]; then \
	    echo "make: need exactly one valid Apple Development identity, found $$n." >&2; \
	    echo "  list:   security find-identity -v -p codesigning" >&2; \
	    echo "  choose: make app SIGN_IDENTITY=<SHA1>" >&2; \
	    echo "  none?   create a free one in Xcode > Settings > Accounts > Manage Certificates." >&2; \
	    echo "  ad-hoc: make app SIGN_IDENTITY=- (throwaway, see the warning it prints)" >&2; \
	    exit 1; \
	  fi; \
	  id="$$found"; \
	  echo "codesign: auto-detected the only Apple Development identity"; \
	fi; \
	if [ "$$id" = "-" ]; then \
	  echo "codesign: WARNING signing ad-hoc. macOS keys the Accessibility grant to the" >&2; \
	  echo "codesign: designated requirement, which for ad-hoc is this build's cdhash: you must" >&2; \
	  echo "codesign: re-grant access for this build, and every rebuild revokes it again." >&2; \
	fi; \
	echo "codesign: $(APP) <- $$id"; \
	codesign --force --sign "$$id" $(APP)

run: app  ## Build the bundle, then launch it
	open $(APP)

launch:  ## Launch the bundle that is already built
	@if [ ! -d $(APP) ]; then \
	  echo "make: $(APP) is not built yet, run: make app" >&2; \
	  exit 1; \
	fi
	open $(APP)

clean:  ## Remove the build directory and the bundle
	rm -rf .build $(APP)

check: build  ## Release build + swift test + structural invariant checks
	swift test
	bash scripts/check-invariants.sh

mutate:  ## Inject the known defects, assert each one is caught
	bash scripts/mutate.sh
