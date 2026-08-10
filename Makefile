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

.PHONY: build app run clean check mutate

build:
	swift build -c release

app: build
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

run: app
	open $(APP)

clean:
	rm -rf .build $(APP)

check: build
	swift test
	bash scripts/check-invariants.sh

mutate:
	bash scripts/mutate.sh
